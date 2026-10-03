# AWS Budgets per environment: alerts at 50% ACTUAL, 80% FORECASTED,
# 100% ACTUAL, 120% ACTUAL. Budgets never stop resources automatically.
#
# EMULATOR CAPABILITY LIMITATION: the pinned LocalStack (2026.3.0 and
# 2026.9.0) does not support the AWS Budgets API (DescribeBudgets is
# explicitly unsupported). The budget resource is therefore created ONLY
# when the explicit capability flag var.enable_budgets_api is true. Local
# applies must keep the flag false; this is not a waiver of the budget input
# contract — amount and email are mandatory validated variables without
# defaults, and the full budget configuration (dev and prod, positive and
# negative inputs) is covered by the native mocked contract tests in
# tests/foundation.tftest.hcl plus the CLI-level missing-variable check in
# tests/invalid_inputs.sh.
#
# Committed examples carry dummy amount/email values; no real recipient is
# configured and no alert delivery is claimed from local runs.

resource "aws_budgets_budget" "main" {
  count = var.enable_budgets_api ? 1 : 0

  name         = "${local.name_prefix}-monthly-cost"
  budget_type  = "COST"
  time_unit    = "MONTHLY"
  limit_amount = tostring(var.budget_amount)
  limit_unit   = "USD"

  # Mandatory tag set, identical to every other taggable resource. The
  # AWS provider aws_budgets_budget resource supports tags (verified in
  # the 6.66 schema by the primary agent), so mocked enabled budgets also
  # carry project/environment/owner/classification.
  tags = local.tags

  dynamic "notification" {
    for_each = local.budget_notifications
    content {
      comparison_operator        = notification.value.comparison_operator
      notification_type          = notification.value.notification_type
      threshold                  = notification.value.threshold
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = [var.budget_notification_email]
    }
  }
}
