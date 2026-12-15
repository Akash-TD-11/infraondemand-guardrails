# Layer 2/3 - HCP Terraform: the one place business-team Terraform runs.
#
# Every team environment is an HCP Terraform workspace, created here by the
# platform team and connected to the team's Bitbucket Cloud repo:
#   - Pull requests get speculative plans; merges queue a run on the branch.
#   - Apply always needs a human confirm by the team's approvers (auto_apply off).
#   - Cloud credentials are HCP dynamic credentials (workload identity): AWS and
#     Azure trust only tokens HCP issues for *these* workspaces, separately for
#     the plan and apply phase (see guardrails/aws/pipeline-roles, guardrails/azure).
#   - Teams can queue plans/applies but cannot edit variables, settings or state,
#     so they cannot swap the credentials, the VCS branch or the policy sets.
#   - Two Terraform Policy sets from this repo are enforced on every team project:
#     module rules at the setup stage, resource and tag rules at the plan stage.

terraform {
  required_version = ">= 1.6"
  required_providers {
    tfe = {
      source  = "hashicorp/tfe"
      version = "~> 0.84"
    }
  }
}

variable "tfe_organization" {
  type    = string
  default = "infraondemand"
}

variable "bitbucket_oauth_token_id" {
  description = "OAuth token ID of the org's Bitbucket Cloud VCS connection (Settings > Providers in HCP Terraform)."
  type        = string
}

variable "platform_repo" {
  description = "Bitbucket Cloud repo (workspace/repo) holding this code and the policy sets."
  type        = string
  default     = "infraondemand/platform-guardrails"
}

variable "platform_branch" {
  type    = string
  default = "main"
}

variable "terraform_version" {
  description = "Terraform version for team workspaces. Terraform Policy needs 1.16 or later."
  type        = string
  default     = "~> 1.17.0"
  validation {
    condition     = can(regex("^(~> )?1\\.(1[6-9]|[2-9][0-9])\\.", var.terraform_version))
    error_message = "Terraform Policy needs Terraform 1.16 or later in every team workspace."
  }
}

variable "assessments_enabled" {
  description = "Drift detection: HCP re-plans daily and flags changes made outside Terraform (console, CLI)."
  type        = bool
  default     = true
}

variable "azure_tenant_id" {
  type    = string
  default = ""
}

variable "teams" {
  description = "Business teams. Each environment becomes workspace <team>-<env> in project iod-<team>."
  type = map(object({
    cloud = string # aws | azure
    repo  = string # Bitbucket Cloud repo, workspace/repo
    environments = map(object({
      branch                = optional(string, "main")
      working_directory     = optional(string, "")
      aws_account_id        = optional(string, "")
      aws_region            = optional(string, "eu-west-1")
      azure_subscription_id = optional(string, "")
      azure_plan_client_id  = optional(string, "") # outputs of guardrails/azure
      azure_apply_client_id = optional(string, "")
    }))
  }))

  validation {
    condition     = alltrue([for t in values(var.teams) : contains(["aws", "azure"], t.cloud)])
    error_message = "cloud must be aws or azure."
  }
  validation {
    condition = alltrue(flatten([for t in values(var.teams) : [for e in values(t.environments) :
      t.cloud == "aws" ? can(regex("^[0-9]{12}$", e.aws_account_id)) : (e.azure_subscription_id != "" && e.azure_plan_client_id != "" && e.azure_apply_client_id != "")
    ]]))
    error_message = "AWS environments need a 12-digit aws_account_id; Azure environments need subscription and plan/apply client IDs."
  }
  validation {
    condition     = alltrue([for k in keys(var.teams) : can(regex("^[a-z0-9-]+$", k))])
    error_message = "Team keys must be lowercase letters, digits and hyphens (they become project and workspace names)."
  }
}

locals {
  workspaces = merge([for team, t in var.teams : {
    for env, e in t.environments : "${team}-${env}" => merge(e, {
      team = team, env = env, cloud = t.cloud, repo = t.repo
    })
  }]...)

  # Provenance value every resource must carry in iod-pipeline-run. The
  # plan-stage policy recomputes it from the workspace tag and compares.
  pipeline_run = { for ws, _ in local.workspaces : ws => "hcp/${var.tfe_organization}/${ws}" }

  # Dynamic provider credentials, per workspace. Teams get variables = read,
  # so they cannot point a run at another role or identity.
  aws_env = merge([for ws, w in local.workspaces : {
    "${ws}/TFC_AWS_PROVIDER_AUTH"  = { ws = ws, value = "true" }
    "${ws}/TFC_AWS_PLAN_ROLE_ARN"  = { ws = ws, value = "arn:aws:iam::${w.aws_account_id}:role/iod-terraform-plan" }
    "${ws}/TFC_AWS_APPLY_ROLE_ARN" = { ws = ws, value = "arn:aws:iam::${w.aws_account_id}:role/iod-terraform-pipeline" }
    "${ws}/AWS_REGION"             = { ws = ws, value = w.aws_region }
  } if w.cloud == "aws"]...)

  azure_env = merge([for ws, w in local.workspaces : {
    "${ws}/TFC_AZURE_PROVIDER_AUTH"   = { ws = ws, value = "true" }
    "${ws}/TFC_AZURE_PLAN_CLIENT_ID"  = { ws = ws, value = w.azure_plan_client_id }
    "${ws}/TFC_AZURE_APPLY_CLIENT_ID" = { ws = ws, value = w.azure_apply_client_id }
    "${ws}/ARM_SUBSCRIPTION_ID"       = { ws = ws, value = w.azure_subscription_id }
    "${ws}/ARM_TENANT_ID"             = { ws = ws, value = var.azure_tenant_id }
  } if w.cloud == "azure"]...)

  env_vars = merge(local.aws_env, local.azure_env)

  # What a team member may do in their own project. No variable, state or
  # settings write: those are the levers that would bypass the guardrails.
  team_roles = {
    developers = "plan"  # speculative plans and queueing runs
    approvers  = "apply" # confirm applies
  }
  team_access = merge([for team, _ in var.teams : {
    for role, runs in local.team_roles : "${team}/${role}" => { team = team, role = role, runs = runs }
  }]...)
}

# ---------------- Projects, teams, access ----------------

resource "tfe_project" "team" {
  for_each     = var.teams
  organization = var.tfe_organization
  name         = "iod-${each.key}"
  description  = "infraondemand workspaces for ${each.key}. Managed by guardrails/hcp; do not edit by hand."
}

resource "tfe_team" "team" {
  for_each     = local.team_access
  organization = var.tfe_organization
  name         = "${each.value.team}-${each.value.role}"
  visibility   = "organization"
}

resource "tfe_team_project_access" "team" {
  for_each   = local.team_access
  project_id = tfe_project.team[each.value.team].id
  team_id    = tfe_team.team[each.key].id
  access     = "custom"

  project_access {
    settings      = "read"
    teams         = "none"
    variable_sets = "read"
  }

  workspace_access {
    runs             = each.value.runs
    variables        = "read"
    state_versions   = "read-outputs"
    sentinel_mocks   = "none"
    run_tasks        = false
    locking          = false
    create           = false
    delete           = false
    move             = false
    policy_overrides = false
  }
}

# ---------------- Workspaces ----------------

resource "tfe_workspace" "team" {
  for_each     = local.workspaces
  organization = var.tfe_organization
  project_id   = tfe_project.team[each.value.team].id
  name         = each.key
  description  = "${each.value.team} ${each.value.env} (${each.value.cloud}). Managed by guardrails/hcp."

  terraform_version     = var.terraform_version
  working_directory     = each.value.working_directory
  auto_apply            = false # a team approver confirms every apply
  queue_all_runs        = false
  speculative_enabled   = true # plans on pull requests
  file_triggers_enabled = true
  allow_destroy_plan    = false # destroy plans go through the platform team
  assessments_enabled   = var.assessments_enabled

  # Read by the plan-stage policy (meta.tfe_workspace.tags) to check iod-pipeline-run.
  tags = {
    iod-workspace = each.key
    iod-team      = each.value.team
    iod-env       = each.value.env
  }

  vcs_repo {
    identifier     = each.value.repo
    branch         = each.value.branch
    oauth_token_id = var.bitbucket_oauth_token_id
  }
}

resource "tfe_variable" "pipeline_run" {
  for_each     = local.workspaces
  workspace_id = tfe_workspace.team[each.key].id
  category     = "terraform"
  key          = "iod_pipeline_run"
  value        = local.pipeline_run[each.key]
  description  = "Provenance tag value. The plan-stage policy rejects any other value."
}

resource "tfe_variable" "credentials" {
  for_each     = local.env_vars
  workspace_id = tfe_workspace.team[each.value.ws].id
  category     = "env"
  key          = split("/", each.key)[1]
  value        = each.value.value
}

# ---------------- Terraform Policy sets (from this repo) ----------------

resource "tfe_policy_set" "setup" {
  organization        = var.tfe_organization
  name                = "iod-approved-modules"
  description         = "Setup stage: only approved, pinned infraondemand modules (before init downloads anything)."
  kind                = "tfpolicy"
  policy_tool_version = "managed"
  policies_path       = "policy/terraform-policy/policies/setup"

  vcs_repo {
    identifier     = var.platform_repo
    branch         = var.platform_branch
    oauth_token_id = var.bitbucket_oauth_token_id
  }
}

resource "tfe_policy_set" "plan" {
  organization        = var.tfe_organization
  name                = "iod-resources-and-tags"
  description         = "Plan stage: no raw resources, required provenance and cost tags."
  kind                = "tfpolicy"
  policy_tool_version = "managed"
  policies_path       = "policy/terraform-policy/policies/plan"

  vcs_repo {
    identifier     = var.platform_repo
    branch         = var.platform_branch
    oauth_token_id = var.bitbucket_oauth_token_id
  }
}

resource "tfe_policy_set_parameter" "organization" {
  policy_set_id = tfe_policy_set.plan.id
  key           = "organization"
  value         = var.tfe_organization
}

resource "tfe_project_policy_set" "setup" {
  for_each      = var.teams
  project_id    = tfe_project.team[each.key].id
  policy_set_id = tfe_policy_set.setup.id
}

resource "tfe_project_policy_set" "plan" {
  for_each      = var.teams
  project_id    = tfe_project.team[each.key].id
  policy_set_id = tfe_policy_set.plan.id
}

# ---------------- Outputs ----------------

output "workload_identity_subjects" {
  description = "HCP workload identity subjects per cloud account/subscription. Feed them to guardrails/aws/pipeline-roles (hcp_workspaces) and guardrails/azure (teams.*.workspaces)."
  value = {
    for ws, w in local.workspaces : ws => {
      project = tfe_project.team[w.team].name
      plan    = "organization:${var.tfe_organization}:project:${tfe_project.team[w.team].name}:workspace:${ws}:run_phase:plan"
      apply   = "organization:${var.tfe_organization}:project:${tfe_project.team[w.team].name}:workspace:${ws}:run_phase:apply"
    }
  }
}

output "workspace_ids" {
  value = { for ws, w in tfe_workspace.team : ws => w.id }
}
