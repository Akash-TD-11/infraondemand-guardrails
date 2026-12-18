# Layer 3 - AWS cloud guardrails (deploy in the Organizations management account).
#
# SCP 1: only the pipeline apply role (plus break-glass and AWS service roles)
#        may create or modify infrastructure. This blocks console clicks, local
#        `terraform apply` and ad-hoc CLI in business accounts.
# SCP 2: resources must carry provenance tags at creation, and only the
#        pipeline may change or remove iod-* tags.

terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}

variable "target_ou_ids" {
  description = "OUs that hold business-team workload accounts."
  type        = list(string)
}

variable "allowed_principal_arns" {
  description = "Principals still allowed to provision. Keep this list short."
  type        = list(string)
  default = [
    "arn:aws:iam::*:role/iod-terraform-pipeline",
    "arn:aws:iam::*:role/iod-break-glass",
    "arn:aws:iam::*:role/aws-service-role/*",
    "arn:aws:iam::*:role/AWSControlTowerExecution",
    "arn:aws:iam::*:role/stacksets-exec-*",
  ]
}

variable "provisioning_actions" {
  description = "Create/modify actions reserved for the pipeline. Extend as new services are onboarded."
  type        = list(string)
  default = [
    "ec2:RunInstances", "ec2:CreateVpc", "ec2:CreateSubnet", "ec2:CreateSecurityGroup",
    "ec2:AuthorizeSecurityGroupIngress", "ec2:AuthorizeSecurityGroupEgress", "ec2:CreateVolume",
    "ec2:CreateNatGateway", "ec2:CreateInternetGateway", "ec2:CreateTransitGateway*",
    "ec2:CreateVpcPeeringConnection", "ec2:CreateRoute", "ec2:ModifyInstanceAttribute",
    "s3:CreateBucket", "s3:PutBucketPolicy", "s3:PutBucketAcl", "s3:PutBucketPublicAccessBlock",
    "s3:PutEncryptionConfiguration", "s3:DeleteBucketPolicy",
    "rds:CreateDBInstance", "rds:CreateDBCluster", "rds:ModifyDBInstance", "rds:ModifyDBCluster",
    "dynamodb:CreateTable", "dynamodb:UpdateTable",
    "lambda:CreateFunction", "lambda:UpdateFunctionConfiguration", "lambda:AddPermission",
    "lambda:CreateFunctionUrlConfig",
    "ecs:CreateCluster", "ecs:CreateService", "eks:CreateCluster", "eks:CreateNodegroup",
    "elasticloadbalancing:CreateLoadBalancer", "elasticache:CreateCacheCluster",
    "elasticache:CreateReplicationGroup", "es:CreateDomain", "opensearch:CreateDomain",
    "sqs:CreateQueue", "sns:CreateTopic", "kms:CreateKey", "kms:PutKeyPolicy",
    "secretsmanager:CreateSecret", "apigateway:POST", "cloudfront:CreateDistribution",
    "iam:CreateRole", "iam:PutRolePolicy", "iam:AttachRolePolicy", "iam:CreateUser",
    "iam:CreateAccessKey", "iam:CreatePolicy", "iam:CreatePolicyVersion",
  ]
}

locals {
  deny_shadow_provisioning = {
    Version = "2012-10-17"
    Statement = [{
      Sid      = "DenyProvisioningOutsidePipeline"
      Effect   = "Deny"
      Action   = var.provisioning_actions
      Resource = "*"
      Condition = {
        ArnNotLike = { "aws:PrincipalArn" = var.allowed_principal_arns }
        # Calls AWS services make on the pipeline's behalf (e.g. CloudFormation, ASG).
        BoolIfExists = { "aws:ViaAWSService" = "false" }
      }
    }]
  }

  require_tags = {
    Version = "2012-10-17"
    Statement = concat(
      [for tag in ["iod-module", "iod-module-version", "iod-pipeline-run", "cost-center", "owner"] : {
        Sid    = "RequireTag${replace(title(replace(tag, "-", " ")), " ", "")}"
        Effect = "Deny"
        Action = ["ec2:RunInstances", "ec2:CreateVolume", "rds:CreateDBInstance", "rds:CreateDBCluster",
        "elasticloadbalancing:CreateLoadBalancer", "dynamodb:CreateTable", "lambda:CreateFunction"]
        Resource = [
          "arn:aws:ec2:*:*:instance/*", "arn:aws:ec2:*:*:volume/*", "arn:aws:rds:*:*:db:*",
          "arn:aws:rds:*:*:cluster:*", "arn:aws:elasticloadbalancing:*:*:loadbalancer/*",
          "arn:aws:dynamodb:*:*:table/*", "arn:aws:lambda:*:*:function:*",
        ]
        Condition = { Null = { "aws:RequestTag/${tag}" = "true" } }
      }],
      [{
        Sid      = "ProtectProvenanceTags"
        Effect   = "Deny"
        Action   = ["ec2:CreateTags", "ec2:DeleteTags", "tag:TagResources", "tag:UntagResources", "s3:PutBucketTagging", "rds:AddTagsToResource", "rds:RemoveTagsFromResource"]
        Resource = "*"
        Condition = {
          "ForAnyValue:StringLike" = { "aws:TagKeys" = ["iod-*"] }
          ArnNotLike               = { "aws:PrincipalArn" = var.allowed_principal_arns }
        }
      }]
    )
  }
}

output "scp_sizes" {
  description = "SCPs are capped at 5120 characters."
  value = {
    deny_shadow_provisioning = length(jsonencode(local.deny_shadow_provisioning))
    require_tags             = length(jsonencode(local.require_tags))
  }
}

resource "aws_organizations_policy" "deny_shadow_provisioning" {
  name        = "iod-deny-provisioning-outside-pipeline"
  description = "Only the infraondemand Terraform pipeline may create or modify infrastructure."
  type        = "SERVICE_CONTROL_POLICY"
  content     = jsonencode(local.deny_shadow_provisioning)
}

resource "aws_organizations_policy" "require_tags" {
  name        = "iod-require-provenance-tags"
  description = "Require provenance and cost tags on creation and protect iod-* tags."
  type        = "SERVICE_CONTROL_POLICY"
  content     = jsonencode(local.require_tags)
}

resource "aws_organizations_policy_attachment" "deny_shadow_provisioning" {
  for_each  = toset(var.target_ou_ids)
  policy_id = aws_organizations_policy.deny_shadow_provisioning.id
  target_id = each.value
}

resource "aws_organizations_policy_attachment" "require_tags" {
  for_each  = toset(var.target_ou_ids)
  policy_id = aws_organizations_policy.require_tags.id
  target_id = each.value
}

# Tag policy: consistent key casing for cost reporting.
resource "aws_organizations_policy" "tag_policy" {
  name = "iod-tag-policy"
  type = "TAG_POLICY"
  content = jsonencode({
    tags = {
      for k in ["cost-center", "owner", "environment", "iod-module", "iod-module-version", "iod-pipeline-run"] :
      k => { tag_key = { "@@assign" = k } }
    }
  })
}

resource "aws_organizations_policy_attachment" "tag_policy" {
  for_each  = toset(var.target_ou_ids)
  policy_id = aws_organizations_policy.tag_policy.id
  target_id = each.value
}
