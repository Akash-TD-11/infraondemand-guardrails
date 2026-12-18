# Layer 3 - Per workload account (roll out with StackSets or an account-vending pipeline).
#
# iod-terraform-plan      read-only, assumable from any run of the approved workflow
# iod-terraform-pipeline  write, assumable only from the approved workflow in a
#                         GitHub *environment* (so reviewers gate it), on main.
# The trust policy pins `job_workflow_ref` to the platform's reusable workflow,
# so a team's own workflow, a fork or a laptop cannot assume either role.
#
# Prerequisite (once per GitHub org): set the OIDC subject template to include
# job_workflow_ref - see ../../github/oidc-subject.tf.

terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}

variable "github_org" {
  type    = string
  default = "infraondemand"
}

variable "allowed_repos" {
  description = "Business repos that may deploy into this account, e.g. [\"payments-infra\"]."
  type        = list(string)
}

variable "allowed_environments" {
  type    = list(string)
  default = ["dev", "test", "prod"]
}

variable "approved_workflow" {
  type    = string
  default = "infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main"
}

variable "apply_policy_arns" {
  description = "Service permissions for the apply role. PowerUserAccess excludes IAM, Organizations and Account; IAM is granted separately below, capped by the boundary."
  type        = list(string)
  default     = ["arn:aws:iam::aws:policy/PowerUserAccess"]
}

variable "admin_role_arns" {
  description = "Break-glass role and the role that deploys this stack (e.g. stacksets-exec-*)."
  type        = list(string)
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  oidc_host    = "token.actions.githubusercontent.com"
  plan_subs    = [for r in var.allowed_repos : "repo:${var.github_org}/${r}:*:job_workflow_ref:${var.approved_workflow}"]
  apply_subs   = flatten([for r in var.allowed_repos : [for e in var.allowed_environments : "repo:${var.github_org}/${r}:environment:${e}:job_workflow_ref:${var.approved_workflow}"]])
  state_bucket = "iod-tfstate-${local.account_id}"
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://${local.oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "trust_plan" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "${local.oidc_host}:sub"
      values   = local.plan_subs
    }
  }
}

data "aws_iam_policy_document" "trust_apply" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = local.apply_subs
    }
  }
}

locals {
  protected_iam = [
    "arn:aws:iam::${local.account_id}:role/iod-terraform-*",
    "arn:aws:iam::${local.account_id}:role/iod-break-glass",
    "arn:aws:iam::${local.account_id}:role/iod-detection-*",
    "arn:aws:iam::${local.account_id}:role/iod-shadow-*",
    "arn:aws:iam::${local.account_id}:policy/iod/*",
    "arn:aws:iam::${local.account_id}:oidc-provider/*",
  ]
  boundary_arn = "arn:aws:iam::${local.account_id}:policy/iod/iod-workload-boundary"
  workload_ns  = "iod-workload" # IAM path for every role/policy the pipeline creates
}

# =============================================================================
# Plan identity: can read configuration (to refresh state) but not data.
# A PR plan runs code from the PR, so it must not be able to read
# secrets or object contents and print them in the plan output.
# =============================================================================

resource "aws_iam_role" "plan" {
  name                 = "iod-terraform-plan"
  assume_role_policy   = data.aws_iam_policy_document.trust_plan.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_readonly" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "plan_state" {
  name = "iod-state-access"
  role = aws_iam_role.plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.state.arn },
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = "${aws_s3_bucket.state.arn}/*" },
      { Effect = "Allow", Action = ["s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.state.arn}/*.tflock" },
    ]
  })
}

resource "aws_iam_role_policy" "plan_no_data_reads" {
  name = "iod-deny-data-plane-reads"
  role = aws_iam_role.plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid         = "NoObjectReadsExceptState"
        Effect      = "Deny"
        Action      = ["s3:GetObject", "s3:GetObjectVersion"]
        NotResource = ["${aws_s3_bucket.state.arn}/*"]
      },
      {
        # Blocks SecureString parameters, encrypted objects and every other
        # decrypt, except decrypting state through S3.
        Sid       = "NoDecryptExceptStateViaS3"
        Effect    = "Deny"
        Action    = ["kms:Decrypt", "kms:GenerateDataKey*"]
        Resource  = "*"
        Condition = { StringNotEquals = { "kms:ViaService" = "s3.${data.aws_region.current.name}.amazonaws.com" } }
      },
      {
        Sid    = "NoDataPlaneReads"
        Effect = "Deny"
        Action = [
          "secretsmanager:GetSecretValue", "ssm:GetParameterHistory",
          "dynamodb:GetItem", "dynamodb:BatchGetItem", "dynamodb:Query", "dynamodb:Scan", "dynamodb:GetRecords",
          "sqs:ReceiveMessage", "kinesis:GetRecords", "kinesis:GetShardIterator",
          "logs:GetLogEvents", "logs:FilterLogEvents", "logs:StartQuery", "logs:GetQueryResults",
          "ec2:GetPasswordData", "ec2:GetConsoleOutput", "ec2:GetConsoleScreenshot",
          "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "athena:GetQueryResults", "rds-data:*",
          "glacier:GetJobOutput", "codecommit:GetBlob", "codecommit:GetFile",
          "appconfig:GetConfiguration", "appconfig:GetLatestConfiguration", "cognito-idp:ListUsers",
        ]
        Resource = "*"
      },
    ]
  })
}

# =============================================================================
# Workload permissions boundary: the maximum any pipeline-created role, and
# the pipeline role itself, can ever do, whatever policies are attached.
# This closes the "create an admin role and assume it" escalation path.
# =============================================================================

resource "aws_iam_policy" "workload_boundary" {
  name        = "iod-workload-boundary"
  path        = "/iod/"
  description = "Permissions boundary for the infraondemand pipeline and all roles it creates."
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "AllowWithinBoundary", Effect = "Allow", Action = "*", Resource = "*" },
      {
        Sid    = "NoLongLivedCredentialsOrIdentityProviders"
        Effect = "Deny"
        Action = [
          "iam:CreateUser", "iam:CreateAccessKey", "iam:CreateLoginProfile", "iam:UpdateLoginProfile",
          "iam:CreateServiceSpecificCredential", "iam:UploadSSHPublicKey",
          "iam:CreateOpenIDConnectProvider", "iam:UpdateOpenIDConnectProviderThumbprint", "iam:CreateSAMLProvider",
          "organizations:*", "account:*", "sso:*", "identitystore:*",
        ]
        Resource = "*"
      },
      {
        Sid       = "ProtectPlatformIdentities"
        Effect    = "Deny"
        NotAction = ["iam:Get*", "iam:List*"] # the pipeline may still read them
        Resource  = local.protected_iam
      },
      {
        Sid      = "BoundaryCannotBeRemoved"
        Effect   = "Deny"
        Action   = ["iam:DeleteRolePermissionsBoundary", "iam:DeleteUserPermissionsBoundary"]
        Resource = "*"
      },
      {
        Sid       = "NewRolesMustCarryThisBoundary"
        Effect    = "Deny"
        Action    = ["iam:CreateRole", "iam:PutRolePermissionsBoundary"]
        Resource  = "*"
        Condition = { StringNotEquals = { "iam:PermissionsBoundary" = local.boundary_arn } }
      },
      {
        Sid    = "ProtectAuditAndDetection"
        Effect = "Deny"
        Action = [
          "cloudtrail:StopLogging", "cloudtrail:DeleteTrail", "cloudtrail:UpdateTrail", "cloudtrail:PutEventSelectors",
          "config:StopConfigurationRecorder", "config:DeleteConfigurationRecorder", "config:DeleteDeliveryChannel",
          "config:DeleteConfigRule", "config:DeleteOrganizationConfigRule",
          "guardduty:DeleteDetector", "guardduty:DisassociateFromMasterAccount", "guardduty:UpdateDetector",
          "securityhub:DisableSecurityHub", "securityhub:DisassociateFromMasterAccount",
          "access-analyzer:DeleteAnalyzer",
        ]
        Resource = "*"
      },
      {
        Sid      = "ProtectDetectionForwarding"
        Effect   = "Deny"
        Action   = ["events:DeleteRule", "events:DisableRule", "events:PutRule", "events:RemoveTargets", "events:PutTargets"]
        Resource = "arn:aws:events:*:${local.account_id}:rule/iod-*"
      },
      {
        Sid      = "ProtectState"
        Effect   = "Deny"
        Action   = ["s3:PutBucketPolicy", "s3:DeleteBucketPolicy", "s3:DeleteBucket", "s3:PutBucketVersioning", "s3:PutLifecycleConfiguration"]
        Resource = aws_s3_bucket.state.arn
      },
    ]
  })
}

# =============================================================================
# Apply identity
# =============================================================================

resource "aws_iam_role" "apply" {
  name                 = "iod-terraform-pipeline"
  assume_role_policy   = data.aws_iam_policy_document.trust_apply.json
  max_session_duration = 3600
  permissions_boundary = aws_iam_policy.workload_boundary.arn
}

resource "aws_iam_role_policy_attachment" "apply" {
  for_each   = toset(var.apply_policy_arns)
  role       = aws_iam_role.apply.name
  policy_arn = each.value
}

# IAM for workloads: only under /iod-workload/, only with the boundary.
resource "aws_iam_role_policy" "apply_workload_iam" {
  name = "iod-workload-iam"
  role = aws_iam_role.apply.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "CreateBoundedRoles"
        Effect    = "Allow"
        Action    = ["iam:CreateRole", "iam:PutRolePermissionsBoundary"]
        Resource  = "arn:aws:iam::${local.account_id}:role/${local.workload_ns}/*"
        Condition = { StringEquals = { "iam:PermissionsBoundary" = aws_iam_policy.workload_boundary.arn } }
      },
      {
        Sid    = "ManageWorkloadRoles"
        Effect = "Allow"
        Action = [
          "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateRoleDescription", "iam:UpdateAssumeRolePolicy",
          "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:AttachRolePolicy", "iam:DetachRolePolicy",
          "iam:TagRole", "iam:UntagRole", "iam:PassRole",
        ]
        Resource = "arn:aws:iam::${local.account_id}:role/${local.workload_ns}/*"
      },
      {
        Sid    = "ManageWorkloadPolicies"
        Effect = "Allow"
        Action = [
          "iam:CreatePolicy", "iam:DeletePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicyVersion",
          "iam:SetDefaultPolicyVersion", "iam:TagPolicy", "iam:UntagPolicy",
        ]
        Resource = "arn:aws:iam::${local.account_id}:policy/${local.workload_ns}/*"
      },
      {
        Sid    = "ManageWorkloadInstanceProfiles"
        Effect = "Allow"
        Action = [
          "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:AddRoleToInstanceProfile",
          "iam:RemoveRoleFromInstanceProfile", "iam:TagInstanceProfile", "iam:UntagInstanceProfile",
        ]
        Resource = "arn:aws:iam::${local.account_id}:instance-profile/${local.workload_ns}/*"
      },
      { Sid = "ServiceLinkedRoles", Effect = "Allow", Action = "iam:CreateServiceLinkedRole", Resource = "*" },
      { Sid = "ReadIam", Effect = "Allow", Action = ["iam:Get*", "iam:List*"], Resource = "*" },
    ]
  })
}

# ---- State: only pipeline identities can touch it, so local applies fail. ----

resource "aws_s3_bucket" "state" {
  bucket = local.state_bucket
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "aws:kms" }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "OnlyPipelineCanAccessState"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
      Condition = {
        ArnNotLike = {
          "aws:PrincipalArn" = concat([aws_iam_role.plan.arn, aws_iam_role.apply.arn], var.admin_role_arns)
        }
      }
      }, {
      Sid       = "TLSOnly"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

output "plan_role_arn" { value = aws_iam_role.plan.arn }
output "apply_role_arn" { value = aws_iam_role.apply.arn }
output "workload_boundary_arn" {
  description = "Modules that create IAM roles must set permissions_boundary to this and path = \"/iod-workload/\"."
  value       = aws_iam_policy.workload_boundary.arn
}
output "state_bucket" { value = aws_s3_bucket.state.bucket }
