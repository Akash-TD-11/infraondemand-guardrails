# Run: make tfpolicy-test  (setup stage: module policies run before init)

policytest {
  targets = ["../../policies/setup/modules.policy.hcl"]
}

module "s3" "approved_pinned" {
  meta = {
    source  = "app.terraform.io/infraondemand/s3-bucket/aws"
    version = "1.5.0"
    address = "module.data"
  }
}

module "s3" "exact_pin_with_equals" {
  meta = {
    source  = "app.terraform.io/infraondemand/s3-bucket/aws"
    version = "= 1.5.0"
    address = "module.data"
  }
}

module "s3" "minimum_boundary" {
  meta = {
    source  = "app.terraform.io/infraondemand/s3-bucket/aws"
    version = "1.4.0"
    address = "module.data"
  }
}

module "s3" "public_registry" {
  expect_failure = true
  meta = {
    source  = "terraform-aws-modules/s3-bucket/aws"
    version = "4.1.0"
    address = "module.data"
  }
}

module "s3" "git_fork" {
  expect_failure = true
  meta = {
    source  = "git::https://github.com/someone/fork.git?ref=main"
    version = null
    address = "module.data"
  }
}

module "exp" "uncatalogued" {
  expect_failure = true
  meta = {
    source  = "app.terraform.io/infraondemand/experimental/aws"
    version = "0.1.0"
    address = "module.exp"
  }
}

module "s3" "unpinned" {
  expect_failure = true
  meta = {
    source  = "app.terraform.io/infraondemand/s3-bucket/aws"
    version = "~> 1.5"
    address = "module.data"
  }
}

module "s3" "no_version" {
  expect_failure = true
  meta = {
    source  = "app.terraform.io/infraondemand/s3-bucket/aws"
    version = null
    address = "module.data"
  }
}

module "s3" "below_minimum" {
  expect_failure = true
  meta = {
    source  = "app.terraform.io/infraondemand/s3-bucket/aws"
    version = "1.3.9"
    address = "module.data"
  }
}

module "s3" "blocked" {
  expect_failure = true
  meta = {
    source  = "app.terraform.io/infraondemand/s3-bucket/aws"
    version = "= 1.4.1"
    address = "module.data"
  }
}

# Nested inside an approved module: not the team's call, so not checked here.
module "inner" "nested_local_module" {
  meta = {
    source  = "./modules/inner"
    version = null
    address = "module.data.module.inner"
  }
}
