# Unit tests for the Azure guardrails. Mocked providers: no tenant needed.
mock_provider "azurerm" {
  mock_resource "azurerm_storage_account" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-iod-tfstate/providers/Microsoft.Storage/storageAccounts/stiodtfstate" }
  }
  mock_resource "azurerm_storage_container" {
    defaults = { id = "https://stiodtfstate.blob.core.windows.net/tfstate-team" }
  }
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-iod-tfstate" }
  }
  mock_resource "azurerm_policy_definition" {
    defaults = { id = "/providers/Microsoft.Management/managementGroups/mg-business/providers/Microsoft.Authorization/policyDefinitions/iod-require-tags" }
  }
}
mock_provider "azuread" {
  mock_resource "azuread_application" {
    defaults = { id = "/applications/00000000-0000-0000-0000-0000000000aa", client_id = "00000000-0000-0000-0000-0000000000bb" }
  }
  mock_resource "azuread_service_principal" {
    defaults = { object_id = "00000000-0000-0000-0000-0000000000cc" }
  }
}

variables {
  platform_subscription_id = "00000000-0000-0000-0000-000000000000"
  management_group_id      = "/providers/Microsoft.Management/managementGroups/mg-business"
  teams = {
    payments = {
      repos                  = ["payments-infra", "payments-data"]
      subscription_ids       = ["11111111-1111-1111-1111-111111111111"]
      reader_group_object_id = "22222222-2222-2222-2222-222222222222"
    }
    orders = {
      repos                  = ["orders-infra"]
      subscription_ids       = ["33333333-3333-3333-3333-333333333333", "44444444-4444-4444-4444-444444444444"]
      reader_group_object_id = "55555555-5555-5555-5555-555555555555"
    }
  }
}

run "one_identity_pair_per_team" {
  command = apply
  assert {
    condition     = length(azuread_application.plan) == 2 && length(azuread_application.apply) == 2
    error_message = "Each team needs its own plan and apply identity."
  }
}

run "federated_credentials_pin_workflow" {
  command = apply
  assert {
    condition     = length(local.plan_creds) == 6 && length(local.apply_creds) == 9 # (2+1 repos) x 2 contexts / x 3 envs
    error_message = "Unexpected number of federated credentials."
  }
  assert {
    condition = alltrue([for c in concat(values(local.plan_creds), values(local.apply_creds)) :
    endswith(c.subject, ":job_workflow_ref:infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main")])
    error_message = "Every credential must trust only the approved workflow."
  }
  assert {
    condition     = local.apply_creds["payments/payments-infra/prod"].subject == "repo:infraondemand/payments-infra:environment:prod:job_workflow_ref:infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main"
    error_message = "Apply subject format is wrong."
  }
  assert {
    condition     = alltrue([for c in values(local.apply_creds) : strcontains(c.subject, ":environment:")])
    error_message = "Apply credentials must require a GitHub environment."
  }
}

run "teams_are_isolated" {
  command = apply
  assert {
    condition     = local.team_subs["payments/11111111-1111-1111-1111-111111111111"].team == "payments" && !contains(keys(local.team_subs), "payments/33333333-3333-3333-3333-333333333333")
    error_message = "A team must only get access to its own subscriptions."
  }
  assert {
    condition     = alltrue([for k, c in azurerm_storage_container.state : c.name == "tfstate-${k}"])
    error_message = "Each team needs its own state container (named as init.sh expects)."
  }
}

run "humans_read_pipeline_writes" {
  command = apply
  assert {
    condition     = alltrue([for r in azurerm_role_assignment.humans_reader : r.role_definition_name == "Reader"])
    error_message = "Humans must only get Reader."
  }
  assert {
    condition     = alltrue([for r in azurerm_role_assignment.apply_contributor : r.role_definition_name == "Contributor"]) && length(azurerm_role_assignment.apply_contributor) == 3
    error_message = "Apply identity needs Contributor on each team subscription."
  }
  assert {
    condition     = alltrue([for r in azurerm_role_assignment.plan_reader : r.role_definition_name == "Reader"])
    error_message = "Plan identity must be read-only."
  }
}

run "tag_policy_denies_missing_tags" {
  command = apply
  assert {
    condition     = jsondecode(azurerm_management_group_policy_assignment.require_tags.parameters).effect.value == "Deny"
    error_message = "Tag policy must be assigned with Deny."
  }
  assert {
    condition     = toset(jsondecode(azurerm_management_group_policy_assignment.require_tags.parameters).tagNames.value) == toset(["iod-module", "iod-module-version", "iod-pipeline-run", "owner", "cost-center", "environment"])
    error_message = "Tag policy must require all provenance and cost tags."
  }
  assert {
    condition     = jsondecode(azurerm_policy_definition.require_tags.policy_rule)["if"].count.where.exists == "false"
    error_message = "Policy rule must fire when a required tag does not exist."
  }
}

run "state_has_no_shared_keys" {
  command = apply
  assert {
    condition     = azurerm_storage_account.state.shared_access_key_enabled == false && azurerm_storage_account.state.min_tls_version == "TLS1_2"
    error_message = "State account must be Entra-only and TLS 1.2+."
  }
}
