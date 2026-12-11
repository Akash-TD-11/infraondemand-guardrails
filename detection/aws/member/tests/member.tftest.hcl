mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/iod-detection-forwarder" }
  }
}

variables {
  central_event_bus_arn = "arn:aws:events:eu-west-1:999999999999:event-bus/iod-shadow-infra"
}

run "forwards_successful_writes_only" {
  command = apply
  assert {
    condition     = jsondecode(aws_cloudwatch_event_rule.writes.event_pattern).detail.readOnly == [false]
    error_message = "Only write calls should be forwarded."
  }
  assert {
    condition     = jsondecode(aws_cloudwatch_event_rule.writes.event_pattern).detail.errorCode == [{ exists = false }]
    error_message = "Failed (denied) calls should not be forwarded."
  }
  assert {
    condition     = contains([for p in jsondecode(aws_cloudwatch_event_rule.writes.event_pattern).detail.eventName : p.prefix], "Create")
    error_message = "Create* calls must be forwarded."
  }
}

run "targets_central_bus" {
  command = apply
  assert {
    condition     = aws_cloudwatch_event_target.central.arn == var.central_event_bus_arn
    error_message = "Events must go to the central security bus."
  }
}
