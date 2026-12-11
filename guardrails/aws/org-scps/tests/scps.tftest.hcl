# Unit tests for the org SCPs. Mocked provider: no AWS Organization needed.
mock_provider "aws" {}

variables {
  target_ou_ids = ["ou-aaaa-11111111", "ou-aaaa-22222222"]
}

run "scps_fit_aws_size_limit" {
  command = plan
  assert {
    condition     = length(jsonencode(local.deny_shadow_provisioning)) <= 5120
    error_message = "deny_shadow_provisioning exceeds the 5120-character SCP limit."
  }
  assert {
    condition     = length(jsonencode(local.require_tags)) <= 5120
    error_message = "require_tags exceeds the 5120-character SCP limit."
  }
}

run "only_pipeline_may_provision" {
  command = plan
  assert {
    condition     = local.deny_shadow_provisioning.Statement[0].Effect == "Deny"
    error_message = "Provisioning SCP must be a Deny."
  }
  assert {
    condition     = contains(local.deny_shadow_provisioning.Statement[0].Condition.ArnNotLike["aws:PrincipalArn"], "arn:aws:iam::*:role/iod-terraform-pipeline")
    error_message = "Pipeline role must be exempt."
  }
  assert {
    condition     = !contains(local.deny_shadow_provisioning.Statement[0].Condition.ArnNotLike["aws:PrincipalArn"], "arn:aws:iam::*:role/iod-terraform-plan")
    error_message = "The read-only plan role must NOT be allowed to provision."
  }
  assert {
    condition     = alltrue([for a in ["ec2:RunInstances", "s3:CreateBucket", "rds:CreateDBInstance", "iam:CreateRole", "iam:CreateAccessKey"] : contains(var.provisioning_actions, a)])
    error_message = "Core create actions must be covered."
  }
  assert {
    condition     = local.deny_shadow_provisioning.Statement[0].Condition.BoolIfExists["aws:ViaAWSService"] == "false"
    error_message = "Calls AWS services make on the pipeline's behalf must not be blocked."
  }
}

run "provenance_tags_required_and_protected" {
  command = plan
  assert {
    condition = toset([for s in local.require_tags.Statement : keys(s.Condition.Null)[0] if s.Sid != "ProtectProvenanceTags"]) == toset([
      "aws:RequestTag/iod-module", "aws:RequestTag/iod-module-version", "aws:RequestTag/iod-pipeline-run",
      "aws:RequestTag/cost-center", "aws:RequestTag/owner",
    ])
    error_message = "Each required tag needs its own Deny statement (Null conditions are ANDed)."
  }
  assert {
    condition     = one([for s in local.require_tags.Statement : s.Condition["ForAnyValue:StringLike"]["aws:TagKeys"] if s.Sid == "ProtectProvenanceTags"]) == ["iod-*"]
    error_message = "iod-* tags must be protected from non-pipeline principals."
  }
}

run "attached_to_every_target_ou" {
  command = plan
  assert {
    condition     = length(aws_organizations_policy_attachment.deny_shadow_provisioning) == 2 && length(aws_organizations_policy_attachment.require_tags) == 2 && length(aws_organizations_policy_attachment.tag_policy) == 2
    error_message = "Every SCP and the tag policy must be attached to every target OU."
  }
  assert {
    condition     = aws_organizations_policy.deny_shadow_provisioning.type == "SERVICE_CONTROL_POLICY" && aws_organizations_policy.tag_policy.type == "TAG_POLICY"
    error_message = "Wrong Organizations policy types."
  }
}
