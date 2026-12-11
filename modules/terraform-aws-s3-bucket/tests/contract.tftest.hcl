# Contract tests every approved module must have. They run with a mocked
# provider, so no cloud credentials are needed:  terraform test
mock_provider "aws" {}

variables {
  name = "acme-contract-test"
  iod = {
    pipeline_run = "https://github.com/infraondemand/x/actions/runs/1/attempts/1"
    owner        = "platform"
    cost_center  = "cc-0000"
    environment  = "dev"
  }
}

run "stamps_provenance_and_cost_tags" {
  command = plan
  assert {
    condition = alltrue([
      aws_s3_bucket.this.tags["iod-module"] == "s3-bucket/aws",
      aws_s3_bucket.this.tags["iod-module-version"] == local.module_version,
      aws_s3_bucket.this.tags["iod-pipeline-run"] == var.iod.pipeline_run,
      aws_s3_bucket.this.tags["owner"] == "platform",
      aws_s3_bucket.this.tags["cost-center"] == "cc-0000",
      aws_s3_bucket.this.tags["environment"] == "dev",
    ])
    error_message = "Provenance or cost tags are missing or wrong."
  }
}

run "caller_cannot_override_provenance" {
  command = plan
  variables {
    tags = { "iod-module" = "spoofed", "iod-pipeline-run" = "local", "app" = "invoices" }
  }
  assert {
    condition     = aws_s3_bucket.this.tags["iod-module"] == "s3-bucket/aws" && aws_s3_bucket.this.tags["iod-pipeline-run"] == var.iod.pipeline_run
    error_message = "Caller-supplied tags must not override iod-* tags."
  }
  assert {
    condition     = aws_s3_bucket.this.tags["app"] == "invoices"
    error_message = "Extra caller tags should be kept."
  }
}

run "secure_baseline" {
  command = plan
  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.this.block_public_acls,
      aws_s3_bucket_public_access_block.this.block_public_policy,
      aws_s3_bucket_public_access_block.this.ignore_public_acls,
      aws_s3_bucket_public_access_block.this.restrict_public_buckets,
    ])
    error_message = "Public access must be fully blocked."
  }
  assert {
    condition     = aws_s3_bucket_versioning.this.versioning_configuration[0].status == "Enabled"
    error_message = "Versioning must be enabled."
  }
  assert {
    condition     = one([for r in aws_s3_bucket_server_side_encryption_configuration.this.rule : one(r.apply_server_side_encryption_by_default).sse_algorithm]) == "aws:kms"
    error_message = "Buckets must be KMS-encrypted."
  }
}

run "rejects_unknown_environment" {
  command = plan
  variables {
    iod = {
      pipeline_run = "x"
      owner        = "platform"
      cost_center  = "cc-0000"
      environment  = "qa"
    }
  }
  expect_failures = [var.iod]
}
