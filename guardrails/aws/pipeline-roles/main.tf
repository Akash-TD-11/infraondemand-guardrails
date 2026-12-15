# Layer 3 - Per workload account (roll out with StackSets or an account-vending pipeline).
#
# iod-terraform-plan      read-only, assumable only by the PLAN phase of the
#                         HCP Terraform workspaces listed in hcp_workspaces
# iod-terraform-pipeline  write, assumable only by the APPLY phase of those
#                         workspaces (an approver confirms every apply in HCP)
# HCP Terraform signs a workload identity token per run whose `sub` names the
# organization, project, workspace and run phase. Nothing else - a laptop, a
# Bitbucket pipeline, another HCP workspace - can assume either role.
# State lives in HCP Terraform, so there is no state bucket here.

terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

variable "hcp_hostname" {
  type    = string
  default = "app.terraform.io"
}

variable "tfe_organization" {
  type    = string
  default = "infraondemand"
}

variable "hcp_workspaces" {
  description = "HCP Terraform workspaces that deploy into this account (output workload_identity_subjects of guardrails/hcp)."
  type = list(object({
    project   = string # e.g. iod-payments
    workspace = string # e.g. payments-prod
  }))
  validation {
    condition     = length(var.hcp_workspaces) > 0 && alltrue([for w in var.hcp_workspaces : !strcontains("${w.project}${w.workspace}", "*")])
    error_message = "List at least one workspace, with no wildcards."
  }
}

variable "apply_policy_arns" {
  description = "Service permissions for the apply role. PowerUserAccess excludes IAM, Organizations and Account; IAM is granted separately below, capped by the boundary."
  type        = list(string)
  default     = ["arn:aws:iam::aws:policy/PowerUserAccess"]
}

data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  oidc_host  = var.hcp_hostname
  audience   = "aws.workload.identity" # HCP Terraform's default for AWS
  sub        = [for w in var.hcp_workspaces : "organization:${var.tfe_organization}:project:${w.project}:workspace:${w.workspace}"]
  plan_subs  = [for s in local.sub : "${s}:run_phase:plan"]
  apply_subs = [for s in local.sub : "${s}:run_phase:apply"]
}

resource "aws_iam_openid_connect_provider" "hcp" {
  url            = "https://${local.oidc_host}"
  client_id_list = [local.audience]
}

data "aws_iam_policy_document" "trust_plan" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.hcp.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = [local.audience]
    }
    condition {
      test     = "StringEquals"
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
      identifiers = [aws_iam_openid_connect_provider.hcp.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = [local.audience]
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
# A speculative plan runs code from a pull request, so it must not be able to
# read secrets or object contents and print them in the plan output.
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

resource "aws_iam_role_policy" "plan_no_data_reads" {
  name = "iod-deny-data-plane-reads"
  role = aws_iam_role.plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "NoObjectReads"
        Effect   = "Deny"
        Action   = ["s3:GetObject", "s3:GetObjectVersion"]
        Resource = "*"
      },
      {
        # Blocks SecureString parameters, encrypted objects and every other decrypt.
        Sid      = "NoDecrypt"
        Effect   = "Deny"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey*"]
        Resource = "*"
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

output "plan_role_arn" { value = aws_iam_role.plan.arn }
output "apply_role_arn" { value = aws_iam_role.apply.arn }
output "workload_boundary_arn" {
  description = "Modules that create IAM roles must set permissions_boundary to this and path = \"/iod-workload/\"."
  value       = aws_iam_policy.workload_boundary.arn
}
output "oidc_provider_arn" { value = aws_iam_openid_connect_provider.hcp.arn }
