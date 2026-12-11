# Org-wide GitHub OIDC subject template. With it, every token's `sub` names the
# workflow file that requested it:
#   repo:infraondemand/payments-infra:environment:prod:job_workflow_ref:infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main
# The AWS and Azure trust policies match on this, so only the approved
# reusable workflow can obtain cloud credentials.
#
# Also protect platform-guardrails/main with branch protection and CODEOWNERS
# (platform team): whoever can change that workflow controls provisioning.

terraform {
  required_providers {
    github = {
      source  = "integrations/github"
      version = "~> 6.0"
    }
  }
}

provider "github" {
  owner = "infraondemand"
}

resource "github_actions_organization_oidc_subject_claim_customization_template" "iod" {
  include_claim_keys = ["repo", "context", "job_workflow_ref"]
}

variable "platform_team_id" {
  description = "Numeric ID of the iod-platform GitHub team (allowed to bypass rulesets)."
  type        = number
}

# Whoever can change platform-guardrails/main controls all provisioning, so
# merging to it needs two reviews, code owners and green CI.
resource "github_repository_ruleset" "platform_main" {
  name        = "iod-platform-main"
  repository  = "platform-guardrails"
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    deletion         = true
    non_fast_forward = true
    pull_request {
      required_approving_review_count   = 2
      require_code_owner_review         = true
      dismiss_stale_reviews_on_push     = true
      require_last_push_approval        = true
      required_review_thread_resolution = true
    }
    required_status_checks {
      strict_required_status_checks_policy = true
      required_check {
        context = "test"
      }
    }
  }
}

# The registry publishes a module version when a v* tag appears in its repo.
# Only the platform team can create, move or delete those tags.
resource "github_organization_ruleset" "module_release_tags" {
  name        = "iod-module-release-tags"
  target      = "tag"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["refs/tags/v*"]
      exclude = []
    }
    repository_name {
      include = ["terraform-*"]
      exclude = []
    }
  }

  bypass_actors {
    actor_id    = var.platform_team_id
    actor_type  = "Team"
    bypass_mode = "always"
  }

  rules {
    creation = true
    update   = true
    deletion = true
  }
}

# Module code reaches main only through reviewed PRs that pass module CI.
resource "github_organization_ruleset" "module_main" {
  name        = "iod-module-main"
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
    repository_name {
      include = ["terraform-*"]
      exclude = []
    }
  }

  rules {
    deletion         = true
    non_fast_forward = true
    pull_request {
      required_approving_review_count = 1
      require_code_owner_review       = true
      dismiss_stale_reviews_on_push   = true
    }
    required_status_checks {
      required_check {
        context = "verify / verify"
      }
    }
  }
}
