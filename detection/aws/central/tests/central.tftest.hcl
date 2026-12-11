mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::999999999999:role/iod-shadow-detector" }
  }
  mock_resource "aws_cloudwatch_event_bus" {
    defaults = { arn = "arn:aws:events:eu-west-1:999999999999:event-bus/iod-shadow-infra" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:eu-west-1:999999999999:iod-shadow-infra-alerts" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:eu-west-1:999999999999:function:iod-shadow-detector" }
  }
  mock_resource "aws_cloudwatch_event_rule" {
    defaults = { arn = "arn:aws:events:eu-west-1:999999999999:rule/iod-shadow-infra/iod-evaluate-writes" }
  }
}

variables {
  organization_id = "o-abc123defg"
  alert_emails    = ["secops@example.com"]
}

run "bus_accepts_only_own_org" {
  command = apply
  assert {
    condition     = jsondecode(aws_cloudwatch_event_bus_policy.org.policy).Statement[0].Condition.StringEquals["aws:PrincipalOrgID"] == "o-abc123defg"
    error_message = "Event bus must only accept events from the organization."
  }
}

run "detector_allows_pipeline_only" {
  command = apply
  assert {
    condition     = contains(split(",", aws_lambda_function.detector.environment[0].variables.ALLOWED_ROLE_NAMES), "iod-terraform-pipeline")
    error_message = "Pipeline role must be allow-listed."
  }
  assert {
    condition     = !contains(split(",", aws_lambda_function.detector.environment[0].variables.ALLOWED_ROLE_NAMES), "iod-terraform-plan")
    error_message = "Writes by the read-only plan role are suspicious and must alert."
  }
}

run "config_rule_checks_all_tags" {
  command = apply
  assert {
    condition     = length(jsondecode(aws_config_organization_managed_rule.provenance_tags[0].input_parameters)) == 6
    error_message = "Config rule must check all 6 required tags."
  }
}

run "config_rule_optional" {
  command = apply
  variables {
    enable_config_rule = false
  }
  assert {
    condition     = length(aws_config_organization_managed_rule.provenance_tags) == 0
    error_message = "Config rule must be skippable when Config is not recording."
  }
}
