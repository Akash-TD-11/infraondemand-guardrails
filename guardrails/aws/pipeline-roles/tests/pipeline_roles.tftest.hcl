# Unit tests for the pipeline identities. Mocked provider: no AWS account needed.
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }
  # Computed values must look real, because the provider still validates them.
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::111122223333:oidc-provider/app.terraform.io" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::111122223333:policy/iod/iod-workload-boundary" }
  }
}

variables {
  hcp_workspaces = [
    { project = "iod-payments", workspace = "payments-prod" },
    { project = "iod-orders", workspace = "orders-prod" },
  ]
}

run "plan_trust_only_plan_phase_of_listed_workspaces" {
  command = apply
  assert {
    condition     = length(local.plan_subs) == 2
    error_message = "One plan subject per workspace expected."
  }
  assert {
    condition     = contains(local.plan_subs, "organization:infraondemand:project:iod-payments:workspace:payments-prod:run_phase:plan")
    error_message = "Plan subject format is wrong."
  }
  assert {
    condition     = alltrue([for s in local.plan_subs : endswith(s, ":run_phase:plan") && !strcontains(s, "*")])
    error_message = "Plan role must only trust the plan phase, with no wildcards."
  }
}

run "apply_trust_only_apply_phase" {
  command = apply
  assert {
    condition     = alltrue([for s in local.apply_subs : endswith(s, ":run_phase:apply") && !strcontains(s, "*")])
    error_message = "Apply role must only trust the apply phase, with no wildcards."
  }
  assert {
    condition     = length(setintersection(local.plan_subs, local.apply_subs)) == 0
    error_message = "No subject may be trusted by both roles."
  }
}

run "trusts_hcp_terraform_issuer_and_audience" {
  command = apply
  assert {
    condition     = aws_iam_openid_connect_provider.hcp.url == "https://app.terraform.io" && toset(aws_iam_openid_connect_provider.hcp.client_id_list) == toset(["aws.workload.identity"])
    error_message = "OIDC provider must be HCP Terraform with the aws.workload.identity audience."
  }
}

run "rejects_wildcard_workspace" {
  command = plan
  variables {
    hcp_workspaces = [{ project = "iod-payments", workspace = "*" }]
  }
  expect_failures = [var.hcp_workspaces]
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
    s.Resource if s.Sid == "NoDecrypt"]) == "*"
    error_message = "Plan role may not decrypt anything."
  }
}
