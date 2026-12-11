# Unit tests for the pipeline identities. Mocked provider: no AWS account needed.
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }
  mock_data "aws_region" {
    defaults = { name = "eu-west-1" }
  }
  # Computed values must look real, because the provider still validates them.
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::111122223333:oidc-provider/token.actions.githubusercontent.com" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::111122223333:policy/iod/iod-workload-boundary" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::iod-tfstate-111122223333" }
  }
}

# Roles get distinct ARNs so the state-bucket test can tell them apart.
override_resource {
  target = aws_iam_role.plan
  values = { arn = "arn:aws:iam::111122223333:role/iod-terraform-plan" }
}
override_resource {
  target = aws_iam_role.apply
  values = { arn = "arn:aws:iam::111122223333:role/iod-terraform-pipeline" }
}

variables {
  allowed_repos   = ["payments-infra", "orders-infra"]
  admin_role_arns = ["arn:aws:iam::111122223333:role/iod-break-glass"]
}

run "plan_trust_only_approved_workflow" {
  command = apply
  assert {
    condition     = length(local.plan_subs) == 2
    error_message = "One plan subject per allowed repo expected."
  }
  assert {
    condition = alltrue([for s in local.plan_subs :
    endswith(s, ":job_workflow_ref:infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main")])
    error_message = "Plan role must only trust the approved reusable workflow on main."
  }
  assert {
    condition     = contains(local.plan_subs, "repo:infraondemand/payments-infra:*:job_workflow_ref:infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main")
    error_message = "Plan subject format is wrong."
  }
}

run "apply_trust_requires_environment" {
  command = apply
  assert {
    condition     = length(local.apply_subs) == 6 # 2 repos x 3 environments
    error_message = "One apply subject per repo and environment expected."
  }
  assert {
    condition     = alltrue([for s in local.apply_subs : strcontains(s, ":environment:") && !strcontains(s, "*")])
    error_message = "Apply subjects must name a GitHub environment and contain no wildcards."
  }
}

run "apply_role_is_bounded" {
  command = apply
  assert {
    condition     = aws_iam_role.apply.permissions_boundary == aws_iam_policy.workload_boundary.arn
    error_message = "Apply role must carry the workload permissions boundary."
  }
  assert {
    condition     = !contains(var.apply_policy_arns, "arn:aws:iam::aws:policy/IAMFullAccess") && !contains(var.apply_policy_arns, "arn:aws:iam::aws:policy/AdministratorAccess")
    error_message = "Apply role must not get IAMFullAccess or AdministratorAccess."
  }
}

run "boundary_blocks_escalation" {
  command = apply
  assert {
    condition = contains(
      [for s in jsondecode(aws_iam_policy.workload_boundary.policy).Statement : s.Sid if s.Effect == "Deny"],
      "NewRolesMustCarryThisBoundary"
    )
    error_message = "Boundary must force the boundary onto new roles."
  }
  assert {
    condition = alltrue([for a in ["iam:CreateUser", "iam:CreateAccessKey", "iam:CreateOpenIDConnectProvider"] :
      contains(one([for s in jsondecode(aws_iam_policy.workload_boundary.policy).Statement : s.Action if s.Sid == "NoLongLivedCredentialsOrIdentityProviders"]), a)
    ])
    error_message = "Boundary must deny long-lived credentials and new identity providers."
  }
  assert {
    condition     = contains([for s in jsondecode(aws_iam_policy.workload_boundary.policy).Statement : s.Sid], "ProtectAuditAndDetection")
    error_message = "Boundary must protect audit and detection services."
  }
}

run "workload_iam_scoped_to_namespace" {
  command = apply
  assert {
    condition = alltrue([for s in jsondecode(aws_iam_role_policy.apply_workload_iam.policy).Statement :
      s.Resource == "*" ? contains(["ServiceLinkedRoles", "ReadIam"], s.Sid) : strcontains(s.Resource, "/iod-workload/")
    ])
    error_message = "Apply role IAM write access must be limited to /iod-workload/."
  }
  assert {
    condition = one([for s in jsondecode(aws_iam_role_policy.apply_workload_iam.policy).Statement :
    s.Condition["StringEquals"]["iam:PermissionsBoundary"] if s.Sid == "CreateBoundedRoles"]) == aws_iam_policy.workload_boundary.arn
    error_message = "CreateRole must require the workload boundary."
  }
}

run "plan_role_cannot_read_data" {
  command = apply
  assert {
    condition = alltrue([for a in ["secretsmanager:GetSecretValue", "dynamodb:Scan", "ec2:GetPasswordData", "logs:GetLogEvents"] :
      contains(one([for s in jsondecode(aws_iam_role_policy.plan_no_data_reads.policy).Statement : s.Action if s.Sid == "NoDataPlaneReads"]), a)
    ])
    error_message = "Plan role must be denied data-plane reads."
  }
  assert {
    condition = one([for s in jsondecode(aws_iam_role_policy.plan_no_data_reads.policy).Statement :
    s.Condition.StringNotEquals["kms:ViaService"] if s.Sid == "NoDecryptExceptStateViaS3"]) == "s3.eu-west-1.amazonaws.com"
    error_message = "Plan role may only decrypt through S3 (state)."
  }
}

run "state_bucket_locked_to_pipeline" {
  command = apply
  assert {
    condition = toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement :
      s.Condition.ArnNotLike["aws:PrincipalArn"] if s.Sid == "OnlyPipelineCanAccessState"])) == toset([
      aws_iam_role.plan.arn, aws_iam_role.apply.arn, "arn:aws:iam::111122223333:role/iod-break-glass"
    ])
    error_message = "Only plan, apply and admin roles may access state."
  }
  assert {
    condition     = aws_s3_bucket_versioning.state.versioning_configuration[0].status == "Enabled"
    error_message = "State bucket must be versioned."
  }
  assert {
    condition     = aws_s3_bucket.state.bucket == "iod-tfstate-111122223333"
    error_message = "State bucket name must match what pipeline/scripts/init.sh expects."
  }
}
