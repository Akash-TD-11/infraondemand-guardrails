# Unit tests for the Azure guardrails. Mocked providers: no tenant needed.
mock_provider "azurerm" {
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
      workspaces             = ["payments-dev", "payments-prod"]
      subscription_ids       = ["11111111-1111-1111-1111-111111111111"]
      reader_group_object_id = "22222222-2222-2222-2222-222222222222"
    }
    orders = {
      workspaces             = ["orders-prod"]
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

run "credentials_trust_hcp_workspace_and_phase" {
  command = apply
  assert {
    condition     = length(local.plan_creds) == 3 && length(local.apply_creds) == 3
    error_message = "One plan and one apply credential per workspace expected."
  }
  assert {
    condition     = local.plan_creds["payments/payments-prod/plan"].subject == "organization:infraondemand:project:iod-payments:workspace:payments-prod:run_phase:plan"
    error_message = "Plan credential subject format is wrong."
  }
  assert {
    condition     = alltrue([for c in values(local.plan_creds) : endswith(c.subject, ":run_phase:plan")]) && alltrue([for c in values(local.apply_creds) : endswith(c.subject, ":run_phase:apply")])
    error_message = "Plan identities trust only plan runs; apply identities only apply runs."
  }
  assert {
    condition = alltrue([for c in concat(values(azuread_application_federated_identity_credential.plan), values(azuread_application_federated_identity_credential.apply)) :
    c.issuer == "https://app.terraform.io" && toset(c.audiences) == toset(["api://AzureADTokenExchange"])])
    error_message = "Credentials must trust HCP Terraform with the Azure token-exchange audience."
  }
}

run "teams_are_isolated" {
  command = apply
  assert {
    condition     = local.team_subs["payments/11111111-1111-1111-1111-111111111111"].team == "payments" && !contains(keys(local.team_subs), "payments/33333333-3333-3333-3333-333333333333")
    error_message = "A team must only get access to its own subscriptions."
  }
  assert {
    condition     = alltrue([for k, c in local.apply_creds : strcontains(c.subject, ":project:iod-${c.team}:")])
    error_message = "A team's identity must only trust its own project's workspaces."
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

run "rejects_too_many_workspaces" {
  command = plan
  variables {
    teams = {
      big = {
        workspaces             = [for i in range(21) : "big-${i}"]
        subscription_ids       = ["11111111-1111-1111-1111-111111111111"]
        reader_group_object_id = "22222222-2222-2222-2222-222222222222"
      }
    }
  }
  expect_failures = [var.teams]
}
