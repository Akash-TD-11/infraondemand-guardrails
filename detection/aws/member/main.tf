# Layer 4 - Detection, deployed in every workload account (via StackSets).
# Forwards successful write API calls to the central security event bus.

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}

variable "central_event_bus_arn" { type = string }

resource "aws_cloudwatch_event_rule" "writes" {
  name        = "iod-forward-write-api-calls"
  description = "Forward mutating CloudTrail management events for shadow-infra detection."
  event_pattern = jsonencode({
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      readOnly  = [false]
      errorCode = [{ exists = false }]
      eventName = [for p in ["Create", "Run", "Put", "Modify", "Update", "Attach", "Authorize", "Delete", "Remove", "Untag"] : { prefix = p }]
    }
  })
}

data "aws_iam_policy_document" "assume_events" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "forwarder" {
  name               = "iod-detection-forwarder"
  assume_role_policy = data.aws_iam_policy_document.assume_events.json
}

resource "aws_iam_role_policy" "forwarder" {
  role = aws_iam_role.forwarder.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "events:PutEvents", Resource = var.central_event_bus_arn }]
  })
}

resource "aws_cloudwatch_event_target" "central" {
  rule     = aws_cloudwatch_event_rule.writes.name
  arn      = var.central_event_bus_arn
  role_arn = aws_iam_role.forwarder.arn
}
