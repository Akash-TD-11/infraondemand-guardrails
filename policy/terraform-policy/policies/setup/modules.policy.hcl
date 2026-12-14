# Layer 2 - Pipeline policy (Terraform Policy / tfpolicy): only approved, pinned
# infraondemand modules. Module policies run at the setup stage, before
# `terraform init` downloads anything, so an unapproved module is never fetched.
#
# The catalog below must match registry/catalog.json. Edit catalog.json and copy
# the change here; policy/terraform-policy/tests/test_catalog_sync.py fails CI if they drift.

locals {
  registry_prefix = "app.terraform.io/infraondemand/"

  # BEGIN CATALOG (generated from registry/catalog.json; keep in sync)
  approved_modules = {
    "s3-bucket/aws" = {
      min_version      = "1.4.0"
      blocked_versions = ["1.4.1"]
    }
    "vpc/aws" = {
      min_version      = "2.0.0"
      blocked_versions = []
    }
    "storage-account/azurerm" = {
      min_version      = "1.2.0"
      blocked_versions = []
    }
    "vnet/azurerm" = {
      min_version      = "1.0.0"
      blocked_versions = []
    }
  }
  # END CATALOG

  exact_version = "^=?\\s*\\d+\\.\\d+\\.\\d+$"
}

# Only module calls in the team's root module. Modules nested inside an
# approved module are that module's business (and come from its release).
module_policy "*" "approved_modules_only" {
  enforcement_level = "mandatory"
  filter            = core::can(core::regex("^module\\.[^.\\[]+(\\[[^\\]]*\\])?$", meta.address))

  locals {
    from_registry = core::startswith(meta.source, local.registry_prefix)
    module_key    = core::trimprefix(meta.source, local.registry_prefix)
    entry         = core::try(local.approved_modules[local.module_key], null)
    pinned        = meta.version != null && core::can(core::regex(local.exact_version, meta.version))
    version       = local.pinned ? core::trimspace(core::trimprefix(meta.version, "=")) : "0.0.0"
    # HCL does not short-circuit ||, so never index a null entry directly.
    min_version = core::try(local.entry.min_version, "0.0.0")
    blocked     = core::try(local.entry.blocked_versions, [])
  }

  # 3. Every module comes from the infraondemand private registry.
  enforce {
    condition     = local.from_registry
    error_message = "${meta.address}: source '${meta.source}' is not the infraondemand registry (${local.registry_prefix}...)"
  }

  # 4. ...and is in the approved catalog (not just any module in the org).
  enforce {
    condition     = !local.from_registry || local.entry != null
    error_message = "${meta.address}: '${local.module_key}' is not in the approved module catalog"
  }

  # 5. Version pinned exactly, so every resource maps to one version.
  enforce {
    condition     = !local.from_registry || local.pinned
    error_message = "${meta.address}: version must be pinned exactly (e.g. version = \"1.5.0\"), got '${meta.version == null ? "<none>" : meta.version}'"
  }

  # 6a. At or above the minimum approved version.
  enforce {
    condition     = !local.pinned || core::semverconstraint(local.version, ">= ${local.min_version}")
    error_message = "${meta.address}: version ${local.version} is below the minimum approved version ${local.min_version}"
  }

  # 6b. Not a blocked version.
  enforce {
    condition     = !local.pinned || !core::contains(local.blocked, local.version)
    error_message = "${meta.address}: version ${local.version} is blocked (known defect or vulnerability)"
  }
}
