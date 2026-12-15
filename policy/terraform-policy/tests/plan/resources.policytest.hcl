# Run: make tfpolicy-test  (plan stage)

policytest {
  targets = ["../../policies/plan/resources.policy.hcl"]
}

inputs {
  organization = "acme"
}

locals {
  good_tags = {
    "iod-module"         = "s3-bucket/aws"
    "iod-module-version" = "1.5.0"
    "iod-pipeline-run"   = "hcp/acme/payments-prod"
    "owner"              = "payments"
    "cost-center"        = "cc-1234"
    "environment"        = "prod"
  }
}

resource "aws_s3_bucket" "compliant" {
  meta = {
    module_path = "data"
    operation   = "create"
    tfe_workspace = {
      tags = { "iod-workspace" = "payments-prod" }
    }
  }
  attrs = {
    bucket   = "x"
    tags     = local.good_tags
    tags_all = local.good_tags
  }
}

resource "azurerm_storage_account" "azure_without_tags_all" {
  meta = {
    module_path = "st"
    operation   = "create"
  }
  attrs = {
    name = "x"
    tags = {
      "iod-module"         = "storage-account/azurerm"
      "iod-module-version" = "1.2.0"
      "iod-pipeline-run"   = "hcp/acme/payments-prod"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
  }
}

resource "aws_s3_bucket_policy" "untaggable_ignored" {
  meta = {
    module_path = "data"
    operation   = "create"
    tfe_workspace = {
      tags = { "iod-workspace" = "payments-prod" }
    }
  }
  attrs = {
    bucket = "x"
    policy = "{}"
  }
}

resource "aws_s3_bucket" "raw_at_root" {
  expect_failure = true
  meta = {
    module_path = "."
    operation   = "create"
  }
  attrs = {
    bucket   = "x"
    tags     = local.good_tags
    tags_all = local.good_tags
  }
}

resource "aws_s3_bucket" "raw_update" {
  expect_failure = true
  meta = {
    module_path = "."
    operation   = "update"
  }
  prior_attrs = {
    bucket = "legacy"
  }
  attrs = {
    bucket   = "legacy"
    tags     = local.good_tags
    tags_all = local.good_tags
  }
}

resource "aws_s3_bucket" "raw_delete_allowed" {
  meta = {
    module_path = "."
    operation   = "delete"
  }
  prior_attrs = {
    bucket = "legacy"
  }
  attrs = {}
}

resource "aws_s3_bucket" "missing_tags" {
  expect_failure = true
  meta = {
    module_path = "data"
    operation   = "create"
    tfe_workspace = {
      tags = { "iod-workspace" = "payments-prod" }
    }
  }
  attrs = {
    bucket = "x"
    tags = {
      "iod-module"         = "s3-bucket/aws"
      "iod-module-version" = "1.5.0"
      "iod-pipeline-run"   = "hcp/acme/payments-prod"
      "environment"        = "prod"
    }
  }
}

resource "aws_s3_bucket" "wrong_pipeline_run" {
  expect_failure = true
  meta = {
    module_path = "data"
    operation   = "create"
    tfe_workspace = {
      tags = { "iod-workspace" = "payments-prod" }
    }
  }
  attrs = {
    bucket   = "x"
    tags = {
      "iod-module"         = "s3-bucket/aws"
      "iod-module-version" = "1.5.0"
      "iod-pipeline-run"   = "local"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
    tags_all = {
      "iod-module"         = "s3-bucket/aws"
      "iod-module-version" = "1.5.0"
      "iod-pipeline-run"   = "local"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
  }
}

resource "aws_s3_bucket" "unknown_module_tag" {
  expect_failure = true
  meta = {
    module_path = "data"
    operation   = "create"
    tfe_workspace = {
      tags = { "iod-workspace" = "payments-prod" }
    }
  }
  attrs = {
    bucket   = "x"
    tags = {
      "iod-module"         = "made-up/aws"
      "iod-module-version" = "1.5.0"
      "iod-pipeline-run"   = "hcp/acme/payments-prod"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
    tags_all = {
      "iod-module"         = "made-up/aws"
      "iod-module-version" = "1.5.0"
      "iod-pipeline-run"   = "hcp/acme/payments-prod"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
  }
}

resource "aws_s3_bucket" "loose_version_tag" {
  expect_failure = true
  meta = {
    module_path = "data"
    operation   = "create"
    tfe_workspace = {
      tags = { "iod-workspace" = "payments-prod" }
    }
  }
  attrs = {
    bucket   = "x"
    tags = {
      "iod-module"         = "s3-bucket/aws"
      "iod-module-version" = "~> 1.5"
      "iod-pipeline-run"   = "hcp/acme/payments-prod"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
    tags_all = {
      "iod-module"         = "s3-bucket/aws"
      "iod-module-version" = "~> 1.5"
      "iod-pipeline-run"   = "hcp/acme/payments-prod"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
  }
}

# Same tags, but running in another team's workspace: the provenance is copied.
resource "aws_s3_bucket" "provenance_from_other_workspace" {
  expect_failure = true
  meta = {
    module_path = "data"
    operation   = "create"
    tfe_workspace = {
      tags = { "iod-workspace" = "orders-prod" }
    }
  }
  attrs = {
    bucket   = "x"
    tags     = local.good_tags
    tags_all = local.good_tags
  }
}

# Outside HCP Terraform (no workspace tag) the run-tag check is skipped.
resource "aws_s3_bucket" "no_workspace_context" {
  meta = {
    module_path = "data"
    operation   = "create"
  }
  attrs = {
    bucket = "x"
    tags = {
      "iod-module"         = "s3-bucket/aws"
      "iod-module-version" = "1.5.0"
      "iod-pipeline-run"   = "local"
      "owner"              = "payments"
      "cost-center"        = "cc-1234"
      "environment"        = "prod"
    }
  }
}
