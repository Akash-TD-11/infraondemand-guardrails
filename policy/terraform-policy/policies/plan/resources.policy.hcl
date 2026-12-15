# Layer 2 - Pipeline policy (Terraform Policy / tfpolicy): no raw resources, and
# provenance + cost tags on every taggable resource. Evaluated at the plan stage.

policy {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0.0, < 6.0.0"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.0.0, < 5.0.0"
    }
  }
}

# HCP Terraform organization, set as a policy set parameter by guardrails/hcp.
# Every resource must carry iod-pipeline-run = "hcp/<organization>/<workspace>"
# of the workspace that is running (read from its iod-workspace tag), so a team
# cannot stamp another workspace's provenance. Empty skips the check.
input "organization" {
  type        = string
  description = "HCP Terraform organization; empty to skip the run-tag check"
  default     = ""
}

locals {
  required_tags = ["iod-module", "iod-module-version", "iod-pipeline-run", "owner", "cost-center", "environment"]

  # Keys of approved_modules in ../setup/modules.policy.hcl (locals are per file).
  approved_module_keys = ["s3-bucket/aws", "vpc/aws", "storage-account/azurerm", "vnet/azurerm"]
}

# 1. No managed resources outside a module. Deletes are not in `operations`, so
#    teams can still migrate existing raw resources into modules. This also
#    covers null_resource and terraform_data at root (rule 2, managed half).
resource_policy "*" "no_raw_resources" {
  operations        = ["create", "update"]
  enforcement_level = "mandatory"

  enforce {
    condition     = !core::contains([".", ""], meta.module_path)
    error_message = "resource at root module: raw resources are not allowed; provision through an approved infraondemand module"
  }
}

# 7-9. Tags on everything being created or updated that has a `tags` attribute.
resource_policy "*" "provenance_tags" {
  operations        = ["create", "update"]
  enforcement_level = "mandatory"
  filter            = core::can(attrs.tags)

  locals {
    # AWS merges provider default_tags into tags_all; Azure only has tags.
    tags    = core::try(attrs.tags_all, attrs.tags, {})
    missing = core::sort(core::setsubtract(local.required_tags, core::keys(local.tags)))
    # "" when the tag is absent (absence is reported by the missing-tags rule)
    run_tag     = core::try(local.tags["iod-pipeline-run"], "")
    module_tag  = core::try(local.tags["iod-module"], "")
    version_tag = core::try(local.tags["iod-module-version"], "")
    workspace   = core::try(meta.tfe_workspace.tags["iod-workspace"], "")
    expected    = "hcp/${input.organization}/${local.workspace}"
  }

  enforce {
    condition     = core::length(local.missing) == 0
    error_message = "resource in module.${meta.module_path}: missing required tags ${core::jsonencode(local.missing)}"
  }

  enforce {
    condition     = input.organization == "" || local.workspace == "" || local.run_tag == "" || local.run_tag == local.expected
    error_message = "resource in module.${meta.module_path}: iod-pipeline-run is '${local.run_tag}' but this workspace is '${local.expected}'"
  }

  # A resource policy cannot see its module call's source, so it cannot prove
  # iod-module matches the module that made the resource (the Python validator
  # can). It can at least require an approved catalog key.
  enforce {
    condition     = local.module_tag == "" || core::contains(local.approved_module_keys, local.module_tag)
    error_message = "resource in module.${meta.module_path}: iod-module tag '${local.module_tag}' is not an approved module"
  }

  enforce {
    condition     = local.version_tag == "" || core::can(core::regex("^\\d+\\.\\d+\\.\\d+$", local.version_tag))
    error_message = "resource in module.${meta.module_path}: iod-module-version tag '${local.version_tag}' is not an exact version"
  }
}
