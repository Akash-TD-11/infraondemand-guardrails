mock_provider "azurerm" {
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-iod-detection" }
  }
  mock_resource "azurerm_log_analytics_workspace" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-iod-detection/providers/Microsoft.OperationalInsights/workspaces/law-iod-security" }
  }
  mock_resource "azurerm_monitor_action_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-iod-detection/providers/Microsoft.Insights/actionGroups/ag-iod-shadow-infra" }
  }
}

variables {
  platform_subscription_id  = "00000000-0000-0000-0000-000000000000"
  business_subscription_ids = ["11111111-1111-1111-1111-111111111111", "33333333-3333-3333-3333-333333333333"]
  pipeline_client_ids       = ["AAAAAAAA-0000-0000-0000-000000000001"]
  extra_allowed_callers     = ["breakglass@example.com"]
  alert_emails              = ["secops@example.com"]
}

run "activity_log_from_every_business_subscription" {
  command = apply
  assert {
    condition     = length(azurerm_monitor_diagnostic_setting.activity_log) == 2
    error_message = "Every business subscription must ship its Activity Log."
  }
}

run "query_excludes_only_pipeline_callers" {
  command = apply
  assert {
    condition     = strcontains(local.shadow_query, "aaaaaaaa-0000-0000-0000-000000000001") && strcontains(local.shadow_query, "breakglass@example.com")
    error_message = "Allowed callers must appear lower-cased in the query."
  }
  assert {
    condition     = strcontains(local.shadow_query, "!in (allowed)") && strcontains(local.shadow_query, "/WRITE") && strcontains(local.shadow_query, "/DELETE")
    error_message = "Query must alert on writes and deletes by non-allowed callers."
  }
}

run "alert_fires_on_any_hit" {
  command = apply
  assert {
    condition     = azurerm_monitor_scheduled_query_rules_alert_v2.shadow_infra.criteria[0].threshold == 0 && azurerm_monitor_scheduled_query_rules_alert_v2.shadow_infra.criteria[0].operator == "GreaterThan"
    error_message = "A single shadow write must trigger the alert."
  }
  assert {
    condition     = azurerm_monitor_scheduled_query_rules_alert_v2.shadow_infra.severity <= 1
    error_message = "Shadow infra alerts must be high severity."
  }
}
