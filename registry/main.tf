# Layer 1 - Registry
# Publishes every module in catalog.json to the infraondemand private registry.
# catalog.json is the single source of truth: the same file is fed to the
# pipeline policy (iod_policy.py --catalog), so "published" and "allowed" never drift.

terraform {
  required_version = ">= 1.6"
  required_providers {
    tfe = {
      source  = "hashicorp/tfe"
      version = "~> 0.60"
    }
  }
}

variable "tfe_organization" {
  type    = string
  default = "infraondemand"
}

variable "vcs_oauth_token_id" {
  description = "OAuth token ID of the VCS connection that holds the module repos."
  type        = string
}

locals {
  catalog = jsondecode(file("${path.module}/catalog.json")).iod
}

resource "tfe_registry_module" "approved" {
  for_each     = local.catalog.approved_modules
  organization = var.tfe_organization

  vcs_repo {
    display_identifier = each.value.repo
    identifier         = each.value.repo
    oauth_token_id     = var.vcs_oauth_token_id
  }
}

# Only the platform team may publish or delete modules. Business teams are
# ordinary org members: they can read and consume the registry, nothing more.
resource "tfe_team" "platform" {
  name         = "iod-platform"
  organization = var.tfe_organization
  organization_access {
    manage_modules  = true
    manage_policies = true
  }
}

output "published_modules" {
  value = { for k, m in tfe_registry_module.approved : k => m.id }
}
