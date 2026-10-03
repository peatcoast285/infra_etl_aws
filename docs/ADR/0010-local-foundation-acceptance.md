---
status: accepted
date: 2026-10-03
deciders: [platform-owner]
related: [https://github.com/peatcoast285/poc_qt_spark/issues/12]
---

# 0010 — Accept the Terraform foundation root on LocalStack only

## Context and problem

[ADR 0009](0009-local-terraform-acceptance.md) accepted the
`terraform/bootstrap` root as a LocalStack-only local phase and left task #12
open. Task #12 delivers the environment foundation root. No real AWS account
or credentials are authorized, so acceptance follows the same LOCAL-ONLY
scope: LocalStack runtime evidence for dev, static and mocked evidence for
prod, and no AWS-runtime claims.

## Decision

Accept task #12 on LocalStack-only verification:

- One direct-resource foundation root `terraform/foundation` (no module
  framework). Dev is applied locally; prod is a contract checked only
  statically and with native mocked tests, and is never applied.
- Execution stays confined through the guarded wrapper
  [scripts/terraform_local.sh](../../scripts/terraform_local.sh) (`foundation` root)
  and Makefile targets, in order: `terraform-foundation-local-guard`,
  `-check`, `-init`, `-validate`, `-test`, `-plan`, `-apply`, `-plan-check`.
  Confinement: pinned `hashicorp/terraform:1.16.1` image, account
  `000000000000`, dummy test credentials, nine explicit LocalStack endpoints,
  only `terraform/foundation` mounted; no destroy, import, state-push, or
  force-unlock actions. Backend: the shared bootstrap bucket with the
  separate state key `dev/foundation/terraform.tfstate`; the KMS key ARN
  comes from the accepted bootstrap backend config.
- Plan safety: the saved plan is inspected for fixed dev identity, budgets
  disabled, the sole provider, the endpoints, and no delete actions; a
  SHA-256 digest is required before apply.
  Amended 2026-10-03: the plan digest was removed; Terraform already rejects stale saved plans and the saved-plan inspection still runs before apply.
- LocalStack pin upgraded 2026.3.0 -> 2026.9.0 in `local/compose.yaml`, and
  `SERVICES` gained `ec2,cloudtrail,ecr`.
- Logging hardening lives in `logging.tf`: one KMS-encrypted log group
  `/qt-data/<env>/foundation` (retention 30 days dev / 90 days prod); a
  REJECT-traffic VPC flow log to CloudWatch Logs (S3 deliberately not used
  because the flow-log API overwrites the bucket policy); the CloudTrail
  CloudWatch Logs copy; two service-scoped IAM roles with no Delete
  permissions. The KMS key policy lets the regional logs principal use the
  key only under `ArnEquals kms:EncryptionContext:aws:logs:arn`, following
  the AWS CloudWatch Logs KMS guide; DescribeKey is a separate statement.

## LocalStack 2026.9.0 upgrade evidence

LocalStack Pro 2026.3.0 bug: after a container restart with `PERSISTENCE=1`,
a versioned bucket restored from persistence rejects every `PutObject` of a
NEW key with HTTP 500 (internal KeyError); existing keys still work. Effect:
the shared state bucket could not create the `dev/foundation` lock or state,
blocking the foundation plan. The bug was reproduced on a copy of the real
volume and on a freshly created versioned bucket after a restart; 2026.9.0
accepts new keys in both cases on the same volume copy. After the real
switch: the bootstrap zero-change plan passed; the `airflow-lab` object
digest was unchanged; `make gitops-check` exited 0; log-group retention
settings were intact.

## Budgets capability gap

The pinned emulator does not support AWS Budgets (`DescribeBudgets`: "the
budgets service is not currently supported by LocalStack").
`enable_budgets_api` therefore stays false for local apply, and the budget
contract is covered by native mocked tests instead of a local runtime apply.

## Validation

Executed by the controller on 2026-10-03 (all LocalStack-local):

- Terraform 1.16.1 + AWS provider 6.66.0: `fmt -check` and `validate` pass.
- Native tests 14/14: `tests/foundation.tftest.hcl` 12 runs (4 positive +
  8 budget-input negatives); `tests/logging.tftest.hcl` 2 runs.
- `tests/invalid_inputs.sh`: 6/6 CLI cases (missing or nonnumeric budget
  amount/email, dev and prod).
- Guard suites: foundation wrapper guard 23/23 (offline); existing bootstrap
  guard 57/57.
- TFLint 0.64.0 passes.
- Trivy 0.74.0, full severity, embedded checks only (the remote check bundle
  was unavailable), no ignores: exit 1 with exactly two LOW AWS-0089 (S3
  bucket logging) findings on the warehouse and platform buckets and zero
  MEDIUM/HIGH/CRITICAL. The scan is NOT clean; both findings are intentional
  because the contract allows exactly two buckets per environment, so there
  is no dedicated access-log bucket. The earlier MEDIUM AWS-0178 (VPC Flow
  Logs) and LOW AWS-0162 (CloudTrail to CloudWatch) findings were resolved
  by `logging.tf`.
- Runtime (dev, LocalStack): saved plan 44 to add / 0 change / 0 destroy;
  apply complete, 44 added. Zero-change `plan-check` passed after apply, and
  after a further LocalStack restart both the foundation and bootstrap
  zero-change plan-checks passed again. `airflow-lab` contents were unchanged
  by the apply.
- LocalStack API metadata observed: VPC 10.10.0.0/16 with 4 subnets in
  us-east-1a/1b, 1 NAT gateway, S3 Gateway endpoint; REJECT flow log to
  cloud-watch-logs; buckets `qt-data-dev-000000000000-warehouse` and
  `-platform`, each versioning Enabled, SSE aws:kms, all four public-access
  blocks; warehouse single lifecycle rule (noncurrent 30 days, abort multipart
  7 days, NO current-object expiration); platform 6 rules (noncurrent 30;
  glue/tmp/ 14; spark-ui/ 14; airflow/logs/ 30; glue/jobs/ 365; releases/
  365); trail `qt-data-dev-trail` with prefix `audit`, log-file validation on,
  CloudWatch Logs group ARN, 1 (management) event selector; ECR
  `qt-data-dev-airflow` IMMUTABLE, scan-on-push, KMS; log group
  `/qt-data/dev/foundation` retention 30; KMS alias
  `alias/qt-data-dev-foundation`.

## Consequences

- All acceptance claims are LocalStack-only. The runtime evidence is emulator
  API metadata: it does NOT prove AWS routing, isolation, IAM/KMS
  enforcement, log delivery, CloudTrail delivery, image scanning, or budget
  alerts. Prod was never applied.
- The Trivy scan is not clean; the two LOW AWS-0089 findings stand as
  intentional consequences of the two-bucket contract.
- Budget alerts are untestable locally; the budget contract relies on the
  native mocked tests until a real-AWS phase is authorized.
- Reverting the LocalStack pin to 2026.3.0 would reintroduce the
  new-key-on-restored-versioned-bucket failure that blocks the shared state
  bucket.
- Known gaps: no real-AWS runtime verification (out of scope by this
  decision); Trivy remote check bundle unavailable (embedded checks only);
  AWS Budgets unsupported by the pinned emulator; prod validated only
  statically and with mocks.
