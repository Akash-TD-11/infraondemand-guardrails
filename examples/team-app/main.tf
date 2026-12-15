# What a business team's repo looks like: modules only, pinned, no backend.
# HCP Terraform workspace payments-prod (guardrails/hcp) runs it from Bitbucket;
# the workspace owns state and supplies AWS credentials for each run phase.

terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "eu-west-1"
}

# Set by the HCP workspace (hcp/<org>/<workspace>). Policy rejects any other value.
variable "iod_pipeline_run" {
  type = string
}

locals {
  iod = {
    pipeline_run = var.iod_pipeline_run
    owner        = "payments"
    cost_center  = "cc-1234"
    environment  = "prod"
  }
}

module "invoices_bucket" {
  source  = "app.terraform.io/infraondemand/s3-bucket/aws"
  version = "1.5.0"

  name = "acme-payments-invoices-prod"
  iod  = local.iod
}
