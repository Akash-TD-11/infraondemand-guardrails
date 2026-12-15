# Layer 3 - Azure cloud guardrails (deploy with platform admin rights).
#
# - Per team: a plan identity (Reader) and an apply identity (Contributor on the
#   team's subscriptions only), federated to the team's HCP Terraform workspaces:
#   the plan identity trusts only the plan phase, the apply identity only the
#   apply phase (see guardrails/hcp).
# - Humans get Reader. Only HCP Terraform runs can write, so the portal and
#   local applies cannot create resources.
# - Azure Policy denies resources without provenance and cost tags.
# - Terraform state lives in HCP Terraform.

terraform {
  required_version = ">= 1.6"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.platform_subscription_id
}

variable "platform_subscription_id" { type = string }
variable "management_group_id" {
  description = "Resource ID of the management group above all business subscriptions."
  type        = string
}
variable "hcp_hostname" {
  type    = string
  default = "app.terraform.io"
}
variable "tfe_organization" {
  type    = string
  default = "infraondemand"
}
variable "required_tags" {
  type    = list(string)
  default = ["iod-module", "iod-module-version", "iod-pipeline-run", "owner", "cost-center", "environment"]
}
variable "teams" {
  description = "Business teams. workspaces = the team's HCP workspace names (project iod-<team>). Max 20 per team: each app has a 20-credential limit."
  type = map(object({
    workspaces             = list(string)
    subscription_ids       = list(string)
    reader_group_object_id = string
  }))
  validation {
    condition     = alltrue([for t in values(var.teams) : length(t.workspaces) > 0 && length(t.workspaces) <= 20])
    error_message = "Each team needs 1-20 workspaces (Entra ID allows 20 federated credentials per app)."
  }
}

locals {
  issuer   = "https://${var.hcp_hostname}"
  audience = "api://AzureADTokenExchange" # HCP Terraform's default for Azure

  subject = { for team, t in var.teams : team => {
    for ws in t.workspaces : ws => "organization:${var.tfe_organization}:project:iod-${team}:workspace:${ws}"
  } }

  plan_creds = merge([for team, subs in local.subject : {
    for ws, sub in subs : "${team}/${ws}/plan" => { team = team, subject = "${sub}:run_phase:plan" }
  }]...)

  apply_creds = merge([for team, subs in local.subject : {
    for ws, sub in subs : "${team}/${ws}/apply" => { team = team, subject = "${sub}:run_phase:apply" }
  }]...)

  team_subs = merge([for team, t in var.teams : {
    for s in t.subscription_ids : "${team}/${s}" => { team = team, scope = "/subscriptions/${s}", readers = t.reader_group_object_id }
  }]...)
}

# ---------------- Pipeline identities ----------------

resource "azuread_application" "plan" {
  for_each     = var.teams
  display_name = "iod-terraform-plan-${each.key}"
}

resource "azuread_service_principal" "plan" {
  for_each  = var.teams
  client_id = azuread_application.plan[each.key].client_id
}

resource "azuread_application" "apply" {
  for_each     = var.teams
  display_name = "iod-terraform-pipeline-${each.key}"
}

resource "azuread_service_principal" "apply" {
  for_each  = var.teams
  client_id = azuread_application.apply[each.key].client_id
}

resource "azuread_application_federated_identity_credential" "plan" {
  for_each       = local.plan_creds
  application_id = azuread_application.plan[each.value.team].id
  display_name   = substr(replace(each.key, "/[^A-Za-z0-9-]/", "-"), 0, 120)
  issuer         = local.issuer
  audiences      = [local.audience]
  subject        = each.value.subject
}

resource "azuread_application_federated_identity_credential" "apply" {
  for_each       = local.apply_creds
  application_id = azuread_application.apply[each.value.team].id
  display_name   = substr(replace(each.key, "/[^A-Za-z0-9-]/", "-"), 0, 120)
  issuer         = local.issuer
  audiences      = [local.audience]
  subject        = each.value.subject
}

# ---------------- RBAC: pipeline writes, humans read ----------------

resource "azurerm_role_assignment" "plan_reader" {
  for_each             = local.team_subs
  scope                = each.value.scope
  role_definition_name = "Reader"
  principal_id         = azuread_service_principal.plan[each.value.team].object_id
}

resource "azurerm_role_assignment" "apply_contributor" {
  for_each             = local.team_subs
  scope                = each.value.scope
  role_definition_name = "Contributor"
  principal_id         = azuread_service_principal.apply[each.value.team].object_id
}

resource "azurerm_role_assignment" "humans_reader" {
  for_each             = local.team_subs
  scope                = each.value.scope
  role_definition_name = "Reader"
  principal_id         = each.value.readers
}

# ---------------- Azure Policy: required tags ----------------

resource "azurerm_policy_definition" "require_tags" {
  name                = "iod-require-tags"
  display_name        = "infraondemand: require provenance and cost tags"
  policy_type         = "Custom"
  mode                = "Indexed"
  management_group_id = var.management_group_id

  parameters = jsonencode({
    tagNames = { type = "Array", metadata = { displayName = "Required tag names" } }
    effect   = { type = "String", allowedValues = ["Audit", "Deny", "Disabled"], defaultValue = "Deny" }
  })

  policy_rule = jsonencode({
    if = {
      count = {
        value = "[parameters('tagNames')]"
        name  = "tagName"
        where = { field = "[concat('tags[', current('tagName'), ']')]", exists = "false" }
      }
      greater = 0
    }
    then = { effect = "[parameters('effect')]" }
  })
}

resource "azurerm_management_group_policy_assignment" "require_tags" {
  name                 = "iod-require-tags"
  display_name         = "infraondemand: require provenance and cost tags"
  management_group_id  = var.management_group_id
  policy_definition_id = azurerm_policy_definition.require_tags.id
  parameters = jsonencode({
    tagNames = { value = var.required_tags }
    effect   = { value = "Deny" }
  })
  non_compliance_message {
    content = "Provision through the infraondemand pipeline with an approved module. Required tags: ${join(", ", var.required_tags)}."
  }
}

output "team_identities" {
  description = "Plan/apply client IDs per team. Feed them to guardrails/hcp (teams.<team>.environments.<env>.azure_*_client_id)."
  value = {
    for team, _ in var.teams : team => {
      azure_plan_client_id  = azuread_application.plan[team].client_id
      azure_apply_client_id = azuread_application.apply[team].client_id
    }
  }
}

output "pipeline_principal_ids" {
  description = "Client IDs of all apply identities. Feed them to detection/azure."
  value       = [for a in azuread_application.apply : a.client_id]
}
