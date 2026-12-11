mock_provider "tfe" {}

variables {
  vcs_oauth_token_id = "ot-test"
}

run "every_catalog_module_is_published" {
  command = apply
  assert {
    condition     = toset(keys(tfe_registry_module.approved)) == toset(keys(local.catalog.approved_modules))
    error_message = "Registry and catalog.json must list the same modules."
  }
}

run "catalog_is_well_formed" {
  command = plan
  assert {
    condition     = endswith(local.catalog.registry_prefix, "/")
    error_message = "registry_prefix must end with / (policy uses it as a prefix)."
  }
  assert {
    condition = alltrue([for k, m in local.catalog.approved_modules :
      can(regex("^[a-z0-9-]+/(aws|azurerm)$", k)) &&
      m.repo == "infraondemand/terraform-${split("/", k)[1]}-${split("/", k)[0]}" &&
      can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", m.min_version))
    ])
    error_message = "Each catalog entry needs key <name>/<provider>, repo terraform-<provider>-<name> and a semver min_version."
  }
  assert {
    condition     = toset(local.catalog.required_tags) == toset(["iod-module", "iod-module-version", "iod-pipeline-run", "owner", "cost-center", "environment"])
    error_message = "required_tags drifted from the contract."
  }
}

run "only_platform_manages_modules" {
  command = apply
  assert {
    condition     = tfe_team.platform.organization_access[0].manage_modules == true
    error_message = "Platform team must manage modules."
  }
}
