# Committed base provider configuration.
#
# This root is LOCALSTACK-ONLY in the current phase. Every actual run is
# confined to the emulator by the materialized provider_override.tf (see
# provider_override.tf.example): dummy test/test credentials, explicit local
# endpoints for every service used here, s3_use_path_style, and
# allowed_account_ids pinned to the fixed local account. There is no real
# AWS route or credential fallback in the local configuration.
#
# Prod is never applied in this phase: the prod contract is exercised only
# through native mocked tests and static checks.
provider "aws" {
  region              = var.aws_region
  allowed_account_ids = [var.account_id]
}
