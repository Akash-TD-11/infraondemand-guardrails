# Layer 4 - Azure detection.
#  - Ship each business subscription's Activity Log to a central workspace.
#  - Alert on successful writes/deletes by any caller that is not a pipeline
#    identity (portal users, local az/terraform, rogue service principals).
#  - Azure Policy compliance (guardrails/azure, Audit/Deny) covers the
#    "untagged resource" view, including resources that predate this epic.

terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.16"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.platform_subscription_id
}

variable "platform_subscription_id" { type = string }
variable "business_subscription_ids" { type = list(string) }
variable "pipeline_client_ids" {
  description = "guardrails/azure output pipeline_principal_ids (apply identities)."
  type        = list(string)
}
variable "extra_allowed_callers" {
  description = "Break-glass accounts, platform automation, etc."
  type        = list(string)
  default     = []
}
variable "alert_emails" { type = list(string) }
variable "location" {
  type    = string
  default = "westeurope"
}

resource "azurerm_resource_group" "detection" {
  name     = "rg-iod-detection"
  location = var.location
}

resource "azurerm_log_analytics_workspace" "security" {
  name                = "law-iod-security"
  resource_group_name = azurerm_resource_group.detection.name
  location            = azurerm_resource_group.detection.location
  sku                 = "PerGB2018"
  retention_in_days   = 365
}

resource "azurerm_monitor_diagnostic_setting" "activity_log" {
  for_each                   = toset(var.business_subscription_ids)
  name                       = "iod-activity-to-security"
  target_resource_id         = "/subscriptions/${each.value}"
  log_analytics_workspace_id = azurerm_log_analytics_workspace.security.id
  enabled_log { category = "Administrative" }
  enabled_log { category = "Policy" }
}

resource "azurerm_monitor_action_group" "security" {
  name                = "ag-iod-shadow-infra"
  resource_group_name = azurerm_resource_group.detection.name
  short_name          = "iodshadow"
  dynamic "email_receiver" {
    for_each = var.alert_emails
    content {
      name          = "email-${email_receiver.key}"
      email_address = email_receiver.value
    }
  }
}

locals {
  allowed = jsonencode([for id in concat(var.pipeline_client_ids, var.extra_allowed_callers) : lower(id)])

  shadow_query = <<-KQL
    let allowed = dynamic(${local.allowed});
    AzureActivity
    | where CategoryValue == "Administrative"
    | where ActivityStatusValue in ("Success", "Succeeded")
    | where OperationNameValue endswith "/WRITE" or OperationNameValue endswith "/DELETE"
    // Deployment bookkeeping and tag-only operations by Azure itself
    | where OperationNameValue !startswith "MICROSOFT.RESOURCES/DEPLOYMENTS"
    | extend appid = tostring(parse_json(Claims).appid)
    | where tolower(Caller) !in (allowed) and tolower(appid) !in (allowed)
    | extend Channel = case(
        tostring(parse_json(HTTPRequest).clientIpAddress) == "", "azure-internal",
        appid == "c44b4083-3bb0-49c1-b47d-974e53cbdf3c", "portal",
        appid == "04b07795-8ddb-461a-bbee-02f9e1bf7b46", "azure-cli / local terraform",
        appid == "1950a258-227b-4e31-a9cf-717495945fc2", "azure-powershell",
        "other")
    | summarize Operations = make_set(OperationNameValue, 20), Count = count(), Resources = make_set(_ResourceId, 20)
        by Caller, Channel, SubscriptionId
  KQL
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "shadow_infra" {
  name                 = "iod-shadow-infrastructure"
  resource_group_name  = azurerm_resource_group.detection.name
  location             = azurerm_resource_group.detection.location
  description          = "Resource writes in business subscriptions by anyone other than the infraondemand pipeline."
  severity             = 1
  scopes               = [azurerm_log_analytics_workspace.security.id]
  evaluation_frequency = "PT15M"
  window_duration      = "PT15M"

  criteria {
    query                   = local.shadow_query
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    dimension {
      name     = "Caller"
      operator = "Include"
      values   = ["*"]
    }
    dimension {
      name     = "SubscriptionId"
      operator = "Include"
      values   = ["*"]
    }
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  action {
    action_groups = [azurerm_monitor_action_group.security.id]
  }
}

output "shadow_query" {
  description = "Run this in Log Analytics for an ad-hoc shadow-infrastructure report."
  value       = local.shadow_query
}
