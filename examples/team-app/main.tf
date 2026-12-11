# What a business team's repo looks like: modules only, pinned, empty backend.

terraform {
  required_version = ">= 1.6"
  backend "s3" {} # the pipeline supplies bucket/key/region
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

# Set by the pipeline (TF_VAR_iod_pipeline_run). Policy rejects any other value.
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
