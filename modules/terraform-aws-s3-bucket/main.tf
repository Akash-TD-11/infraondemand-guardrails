# Reference approved module: shows the contract every infraondemand module follows.
#  1. Secure by default, with no inputs to switch the baseline off.
#  2. Stamps provenance tags (module, version, pipeline run) plus cost tags on
#     every taggable resource. The pipeline policy checks them against the plan.
#  3. MODULE_VERSION must equal the release tag (checked in the module's CI).

terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
  }
}

locals {
  module_name    = "s3-bucket/aws"
  module_version = "1.5.0" # MODULE_VERSION - bump with each release

  tags = merge(var.tags, {
    "iod-module"         = local.module_name
    "iod-module-version" = local.module_version
    "iod-pipeline-run"   = var.iod.pipeline_run
    "owner"              = var.iod.owner
    "cost-center"        = var.iod.cost_center
    "environment"        = var.iod.environment
  })
}

variable "name" {
  description = "Globally unique bucket name."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{2,62}$", var.name))
    error_message = "Bucket name must be 3-63 lowercase letters, digits or hyphens."
  }
}

variable "iod" {
  description = "Provenance and cost context. pipeline_run must be var.iod_pipeline_run."
  type = object({
    pipeline_run = string
    owner        = string
    cost_center  = string
    environment  = string
  })
  validation {
    condition     = contains(["dev", "test", "prod"], var.iod.environment)
    error_message = "environment must be dev, test or prod."
  }
}

variable "tags" {
  description = "Extra tags. The iod-* and cost tags cannot be overridden."
  type        = map(string)
  default     = {}
}

variable "kms_key_arn" {
  description = "Customer-managed KMS key. Defaults to the AWS-managed S3 key."
  type        = string
  default     = null
}

resource "aws_s3_bucket" "this" {
  bucket = var.name
  tags   = local.tags
}

resource "aws_s3_bucket_public_access_block" "this" {
  bucket                  = aws_s3_bucket.this.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "this" {
  bucket = aws_s3_bucket.this.id
  rule { object_ownership = "BucketOwnerEnforced" }
}

resource "aws_s3_bucket_versioning" "this" {
  bucket = aws_s3_bucket.this.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  bucket = aws_s3_bucket.this.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_policy" "tls_only" {
  bucket = aws_s3_bucket.this.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.this.arn, "${aws_s3_bucket.this.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.this]
}

output "bucket_id" {
  description = "Bucket name."
  value       = aws_s3_bucket.this.id
}
output "bucket_arn" {
  description = "Bucket ARN."
  value       = aws_s3_bucket.this.arn
}
