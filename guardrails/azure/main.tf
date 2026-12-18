# Layer 3 - Azure cloud guardrails (deploy with platform admin rights).
#
# - Per team: a plan identity (Reader) and an apply identity (Contributor on the
#   team's subscriptions only), federated to the approved GitHub workflow.
# - Humans get Reader. Only the pipeline can write, so the portal and local
#   applies cannot create resources.
# - Azure Policy denies resources without provenance and cost tags.
# - Terraform state lives in a storage account with key auth disabled; each
#   team's container is reachable only by that team's pipeline identities.

terraform {
  required_version = ">= 1.6"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.16"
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
variable "location" {
  type    = string
  default = "westeurope"
}
variable "github_org" {
  type    = string
  default = "infraondemand"
}
variable "approved_workflow" {
  type    = string
  default = "infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main"
}
variable "environments" {
  type    = list(string)
  default = ["dev", "test", "prod"]
}
variable "required_tags" {
  type    = list(string)
  default = ["iod-module", "iod-module-version", "iod-pipeline-run", "owner", "cost-center", "environment"]
}
variable "teams" {
  description = "Business teams. Max ~6 repos per team, because each app has a 20-credential limit."
  type = map(object({
    repos                  = list(string)
    subscription_ids       = list(string)
    reader_group_object_id = string
  }))
}

locals {
  issuer   = "https://token.actions.githubusercontent.com"
  audience = "api://AzureADTokenExchange"

  plan_creds = merge([for team, t in var.teams : {
    for pair in setproduct(t.repos, ["pull_request", "ref:refs/heads/main"]) :
    "${team}/${pair[0]}/${pair[1]}" => { team = team, subject = "repo:${var.github_org}/${pair[0]}:${pair[1]}:job_workflow_ref:${var.approved_workflow}" }
  }]...)

  apply_creds = merge([for team, t in var.teams : {
    for pair in setproduct(t.repos, var.environments) :
    "${team}/${pair[0]}/${pair[1]}" => { team = team, subject = "repo:${var.github_org}/${pair[0]}:environment:${pair[1]}:job_workflow_ref:${var.approved_workflow}" }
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

# ---------------- Terraform state ----------------

resource "azurerm_resource_group" "state" {
  name     = "rg-iod-tfstate"
  location = var.location
}

resource "azurerm_storage_account" "state" {
  name                            = "stiodtfstate"
  resource_group_name             = azurerm_resource_group.state.name
  location                        = azurerm_resource_group.state.location
  account_tier                    = "Standard"
  account_replication_type        = "GRS"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false # Entra ID only: no account keys to leak
  allow_nested_items_to_be_public = false
  blob_properties {
    versioning_enabled = true
    delete_retention_policy { days = 30 }
  }
}

resource "azurerm_storage_container" "state" {
  for_each           = var.teams
  name               = "tfstate-${each.key}"
  storage_account_id = azurerm_storage_account.state.id
}

resource "azurerm_role_assignment" "state_plan" {
  for_each             = var.teams
  scope                = azurerm_storage_container.state[each.key].id
  role_definition_name = "Storage Blob Data Contributor" # plan must take the blob lease lock
  principal_id         = azuread_service_principal.plan[each.key].object_id
}

resource "azurerm_role_assignment" "state_apply" {
  for_each             = var.teams
  scope                = azurerm_storage_container.state[each.key].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azuread_service_principal.apply[each.key].object_id
}

output "team_identities" {
  description = "Values for the business repo's workflow inputs."
  value = {
    for team, _ in var.teams : team => {
      azure-team            = team
      azure-plan-client-id  = azuread_application.plan[team].client_id
      azure-apply-client-id = azuread_application.apply[team].client_id
    }
  }
}

output "pipeline_principal_ids" {
  description = "Client IDs of all apply identities. Feed them to detection/azure."
  value       = [for a in azuread_application.apply : a.client_id]
}
