# Layer 4 - Detection, deployed once in the security/audit account.
#  - Central event bus that receives write events from every workload account.
#  - Lambda that flags writes not made by the pipeline (console, CLI, local
#    terraform, unknown roles) and alerts via SNS + Security Hub.
#  - Org-wide AWS Config rule that marks resources missing provenance tags as
#    NON_COMPLIANT, which also covers resources that existed before this epic.

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

variable "organization_id" { type = string }
variable "alert_emails" {
  type    = list(string)
  default = []
}
variable "allowed_role_names" {
  description = "Role names whose writes are expected."
  type        = list(string)
  default     = ["iod-terraform-pipeline", "iod-break-glass", "AWSControlTowerExecution", "iod-detection-forwarder"]
}
variable "enable_config_rule" {
  description = "Requires AWS Config to be recording in all member accounts."
  type        = bool
  default     = true
}

data "aws_region" "current" {}

resource "aws_cloudwatch_event_bus" "security" {
  name = "iod-shadow-infra"
}

resource "aws_cloudwatch_event_bus_policy" "org" {
  event_bus_name = aws_cloudwatch_event_bus.security.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowOrgAccounts"
      Effect    = "Allow"
      Principal = "*"
      Action    = "events:PutEvents"
      Resource  = aws_cloudwatch_event_bus.security.arn
      Condition = { StringEquals = { "aws:PrincipalOrgID" = var.organization_id } }
    }]
  })
}

resource "aws_sns_topic" "alerts" {
  name              = "iod-shadow-infra-alerts"
  kms_master_key_id = "alias/aws/sns"
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = toset(var.alert_emails)
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = each.value
}

data "archive_file" "detector" {
  type        = "zip"
  source_file = "${path.module}/../../lambda/shadow_detector.py"
  output_path = "${path.module}/.build/shadow_detector.zip"
}

data "aws_iam_policy_document" "assume_lambda" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "detector" {
  name               = "iod-shadow-detector"
  assume_role_policy = data.aws_iam_policy_document.assume_lambda.json
}

resource "aws_iam_role_policy_attachment" "detector_logs" {
  role       = aws_iam_role.detector.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "detector" {
  role = aws_iam_role.detector.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.alerts.arn },
      { Effect = "Allow", Action = "securityhub:BatchImportFindings", Resource = "*" },
    ]
  })
}

resource "aws_lambda_function" "detector" {
  function_name    = "iod-shadow-detector"
  role             = aws_iam_role.detector.arn
  runtime          = "python3.12"
  handler          = "shadow_detector.handler"
  filename         = data.archive_file.detector.output_path
  source_code_hash = data.archive_file.detector.output_base64sha256
  timeout          = 30
  environment {
    variables = {
      ALLOWED_ROLE_NAMES = join(",", var.allowed_role_names)
      SNS_TOPIC_ARN      = aws_sns_topic.alerts.arn
      SECURITY_HUB       = "true"
    }
  }
}

resource "aws_cloudwatch_event_rule" "all_writes" {
  name           = "iod-evaluate-writes"
  event_bus_name = aws_cloudwatch_event_bus.security.name
  event_pattern  = jsonencode({ "detail-type" = ["AWS API Call via CloudTrail"] })
}

resource "aws_cloudwatch_event_target" "detector" {
  rule           = aws_cloudwatch_event_rule.all_writes.name
  event_bus_name = aws_cloudwatch_event_bus.security.name
  arn            = aws_lambda_function.detector.arn
}

resource "aws_lambda_permission" "events" {
  statement_id  = "AllowEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.detector.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.all_writes.arn
}

# Continuous compliance: finds untagged (that is, un-moduled) resources,
# including ones created before this epic.
resource "aws_config_organization_managed_rule" "provenance_tags" {
  count           = var.enable_config_rule ? 1 : 0
  name            = "iod-required-provenance-tags"
  rule_identifier = "REQUIRED_TAGS"
  input_parameters = jsonencode({
    tag1Key = "iod-module"
    tag2Key = "iod-module-version"
    tag3Key = "iod-pipeline-run"
    tag4Key = "owner"
    tag5Key = "cost-center"
    tag6Key = "environment"
  })
}

output "central_event_bus_arn" { value = aws_cloudwatch_event_bus.security.arn }
output "alerts_topic_arn" { value = aws_sns_topic.alerts.arn }
