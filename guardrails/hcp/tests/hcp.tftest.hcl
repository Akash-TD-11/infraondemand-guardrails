# Unit tests for the HCP Terraform layer. Mocked provider: no HCP account needed.
# IDs must look real: the provider validates their format even when mocked.
mock_provider "tfe" {
  mock_resource "tfe_workspace" {
    defaults = { id = "ws-AbCdEfGh12345678" }
  }
  mock_resource "tfe_project" {
    defaults = { id = "prj-AbCdEfGh12345678" }
  }
  mock_resource "tfe_team" {
    defaults = { id = "team-AbCdEfGh12345678" }
  }
  mock_resource "tfe_policy_set" {
    defaults = { id = "polset-AbCdEfGh12345678" }
  }
}

variables {
  bitbucket_oauth_token_id = "ot-test"
  azure_tenant_id          = "00000000-0000-0000-0000-000000000000"
  teams = {
    payments = {
      cloud = "aws"
      repo  = "acme/payments-infra"
      environments = {
        dev  = { aws_account_id = "111122223333", branch = "develop" }
        prod = { aws_account_id = "444455556666" }
      }
    }
    orders = {
      cloud = "azure"
      repo  = "acme/orders-infra"
      environments = {
        prod = {
          azure_subscription_id = "sub-1"
          azure_plan_client_id  = "plan-client"
          azure_apply_client_id = "apply-client"
        }
      }
    }
  }
}

run "one_workspace_per_team_environment" {
  command = apply
  assert {
    condition     = toset(keys(tfe_workspace.team)) == toset(["payments-dev", "payments-prod", "orders-prod"])
    error_message = "Expected workspaces <team>-<env>."
  }
  assert {
    condition     = tfe_workspace.team["payments-dev"].vcs_repo[0].branch == "develop" && tfe_workspace.team["payments-prod"].vcs_repo[0].branch == "main"
    error_message = "Branch must come from the environment, default main."
  }
  assert {
    condition     = alltrue([for w in tfe_workspace.team : w.vcs_repo[0].oauth_token_id == "ot-test"])
    error_message = "Every workspace must use the Bitbucket Cloud VCS connection."
  }
}

run "applies_always_need_a_human" {
  command = apply
  assert {
    condition     = alltrue([for w in tfe_workspace.team : w.auto_apply == false && w.allow_destroy_plan == false])
    error_message = "No workspace may auto-apply or allow destroy plans."
  }
  assert {
    condition     = alltrue([for w in tfe_workspace.team : w.speculative_enabled])
    error_message = "Pull requests must get speculative plans."
  }
}

run "teams_cannot_touch_the_levers" {
  command = apply
  assert {
    condition     = tfe_team_project_access.team["payments/developers"].workspace_access[0].runs == "plan"
    error_message = "Developers may plan, not apply."
  }
  assert {
    condition     = tfe_team_project_access.team["payments/approvers"].workspace_access[0].runs == "apply"
    error_message = "Approvers confirm applies."
  }
  assert {
    condition = alltrue([for a in tfe_team_project_access.team :
      a.workspace_access[0].variables == "read" && a.workspace_access[0].state_versions != "write" &&
      !a.workspace_access[0].policy_overrides && !a.workspace_access[0].create && !a.workspace_access[0].delete &&
      a.project_access[0].settings == "read"
    ])
    error_message = "Teams must not write variables or state, override policy, or change settings."
  }
}

run "dynamic_credentials_split_by_phase" {
  command = apply
  assert {
    condition     = tfe_variable.credentials["payments-prod/TFC_AWS_PLAN_ROLE_ARN"].value == "arn:aws:iam::444455556666:role/iod-terraform-plan"
    error_message = "Plan phase must use the read-only plan role in the environment's account."
  }
  assert {
    condition     = tfe_variable.credentials["payments-prod/TFC_AWS_APPLY_ROLE_ARN"].value == "arn:aws:iam::444455556666:role/iod-terraform-pipeline"
    error_message = "Apply phase must use the pipeline role."
  }
  assert {
    condition     = tfe_variable.credentials["orders-prod/TFC_AZURE_PLAN_CLIENT_ID"].value == "plan-client" && tfe_variable.credentials["orders-prod/TFC_AZURE_APPLY_CLIENT_ID"].value == "apply-client"
    error_message = "Azure plan and apply identities must be separate."
  }
  assert {
    condition     = alltrue([for k, v in tfe_variable.credentials : v.category == "env"])
    error_message = "Credential settings are environment variables."
  }
  assert {
    condition     = !contains(keys(tfe_variable.credentials), "orders-prod/TFC_AWS_PROVIDER_AUTH")
    error_message = "Azure workspaces get no AWS credentials."
  }
}

run "provenance_value_matches_workspace_tag" {
  command = apply
  assert {
    condition     = tfe_variable.pipeline_run["payments-prod"].value == "hcp/infraondemand/payments-prod"
    error_message = "iod_pipeline_run must be hcp/<org>/<workspace>."
  }
  assert {
    condition     = alltrue([for k, w in tfe_workspace.team : w.tags["iod-workspace"] == k])
    error_message = "The policy reads the iod-workspace tag; it must equal the workspace name."
  }
}

run "policy_sets_enforced_on_every_team" {
  command = apply
  assert {
    condition     = tfe_policy_set.setup.kind == "tfpolicy" && tfe_policy_set.plan.kind == "tfpolicy"
    error_message = "Policy sets must be Terraform Policy."
  }
  assert {
    condition     = tfe_policy_set.setup.policies_path == "policy/terraform-policy/policies/setup" && tfe_policy_set.plan.policies_path == "policy/terraform-policy/policies/plan"
    error_message = "Policy sets must point at the policy folders in this repo."
  }
  assert {
    condition     = toset(keys(tfe_project_policy_set.setup)) == toset(keys(var.teams)) && toset(keys(tfe_project_policy_set.plan)) == toset(keys(var.teams))
    error_message = "Both policy sets must be attached to every team project."
  }
  assert {
    condition     = tfe_policy_set_parameter.organization.key == "organization" && tfe_policy_set_parameter.organization.value == "infraondemand"
    error_message = "The plan policy set needs the organization input."
  }
}

run "rejects_terraform_too_old_for_policy" {
  command = plan
  variables {
    terraform_version = "1.9.8"
  }
  expect_failures = [var.terraform_version]
}

run "rejects_aws_environment_without_account" {
  command = plan
  variables {
    teams = {
      bad = { cloud = "aws", repo = "acme/bad", environments = { dev = {} } }
    }
  }
  expect_failures = [var.teams]
}
