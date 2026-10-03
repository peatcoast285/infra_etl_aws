# terraform/foundation — environment foundation root (task #12).
#
# Scope: one minimal direct-resource Terraform root per environment
# (dev/prod contracts, no Terragrunt, no module framework, no EKS/RDS
# emulation). Files:
#   locals.tf    derived per-environment contracts
#   network.tf   VPC, subnets, IGW/EIP/NAT, routes, S3 gateway endpoint
#   storage.tf   foundation KMS key + exactly two buckets per environment
#   audit.tf     CloudTrail (management events; prod adds S3 write/delete
#                data events, read data events excluded)
#   artifacts.tf ECR registry for immutable release images
#   budgets.tf   AWS Budgets (disabled for local apply via the explicit
#                enable_budgets_api capability flag)
#   logging.tf   foundation log group + KMS key policy, VPC flow log to
#                CloudWatch Logs, CloudTrail CloudWatch Logs copy, and the
#                two service-scoped log roles
#
# Current phase is LocalStack-only for dev; prod is validated statically
# and through native mocked tests. Everything applied locally is
# AWS-runtime-unverified. The shared Terraform state bucket stays owned by
# terraform/bootstrap, and the pre-existing airflow-lab lab data stays
# untouched.
#
# Known scan result (intentional, reported — not silenced): Trivy 0.74.0
# (full severity, embedded checks only, no ignores) exits 1 with exactly two
# LOW AWS-0089 (S3 bucket logging) findings on the warehouse and platform
# buckets and zero MEDIUM/HIGH/CRITICAL. The scan is NOT clean. Both findings
# are intentional: the exactly-two-buckets contract forbids a dedicated
# server-access-logging bucket, so no self-logging loop or third bucket is
# introduced to silence them. The earlier MEDIUM AWS-0178 (VPC Flow Logs) and
# LOW AWS-0162 (CloudTrail to CloudWatch) findings were resolved by
# logging.tf.
