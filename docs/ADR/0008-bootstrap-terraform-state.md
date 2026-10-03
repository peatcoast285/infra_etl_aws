---
status: accepted
date: 2026-09-26
deciders: [platform-owner, dev_lead]
related: [https://github.com/peatcoast285/poc_qt_spark/issues/11]
---

# 0008 — Bootstrap Terraform state in an isolated root

> **Current scope (2026-10-03):** this record remains the isolated-bootstrap
> decision and its original rationale and historical evidence are unchanged.
> Its real-AWS acceptance gates were replaced by a LocalStack-only scope in
> [ADR 0009](0009-local-terraform-acceptance.md); read that record for the
> current acceptance boundary. Statements below that task #11 "remains OPEN"
> pending AWS evidence are historical and superseded by ADR 0009.

## Context and problem

Terraform needs a recoverable backend before the environment foundations
exist. The shared state bucket must remain independent of pipeline data and
of the existing local `airflow-lab` bucket. The governing design requires
local-state bootstrap followed by migration into that same bucket.

## Decision

Use one small [bootstrap root](../../terraform/bootstrap/main.tf) with direct
AWS resources. This is a bootstrap-only exception to the general policy of
composing upstream modules: a wrapper and a storage module would add another
dependency to the recovery path without reducing this root's responsibility.
Environment roots retain the general module policy.

Start with local state and explicitly activate the S3 backend through an
ignored override. Store bootstrap state at `bootstrap/terraform.tfstate`,
with native S3 lock files. Use only the default workspace; future environment
layers require separate keys and permissions.

## Solution

The shared bucket uses versioning, the dedicated rotating KMS key, public
access blocking, bucket-owner object ownership, and mandatory tags. Its
policy enforces TLS and the selected KMS key. Expire noncurrent versions
after 365 days and abort incomplete multipart uploads after seven days;
never expire current state. Protect the bucket and key with `prevent_destroy`.

The bootstrap access policy separates state read/write from lock-file
read/write/delete. Account IAM delegation remains in the key policy so an
administrator can recover access. Backend access alone does not grant the
permissions required to manage the bootstrap resources or recover versions.

## Implementation details

- [Terraform root](../../terraform/bootstrap/) contains configuration,
  external-input examples, backend activation examples, and native mock tests.
- The [runbook](../runbooks/terraform-state-bootstrap.md) covers first
  bootstrap, saved-plan review, migration, reuse from a fresh checkout, and
  recovery of one exact S3 version after stopping writers.
- Terraform is pinned to 1.16.1 and the AWS provider constraint is `~> 6.62`.
- No pipeline code, LocalStack data layout, AWS foundation, execution role,
  DynamoDB table, or extra logging bucket is introduced.
- Retained account CloudTrail auditing is an AWS-operation prerequisite;
  foundation delivery owns the lasting audit destination and event coverage.
  Bootstrap does not log the state bucket to itself. The pre-existing
  account CloudTrail baseline is external to this repository: the platform
  owner must provide or confirm it before the first authorized bootstrap
  AWS apply. Its existence is currently unverified. Task #12 owns the
  lasting platform auditing and has not started; it cannot be treated as
  already existing to satisfy task #11.

## Alternatives considered

- **Permanent local state:** simpler initially, but no shared locking or S3
  version recovery.
- **Separate lock database:** unnecessary with Terraform's native S3 locks.
- **Upstream storage module:** appropriate for the later environment roots;
  unnecessary dependency for this narrowly scoped recovery root.

## Consequences

The backend holds its own bootstrap state, so losing bucket/key access can
also block infrastructure maintenance. Retain encrypted off-host bootstrap
backups and the exact backend identity. `prevent_destroy` is a Terraform
guard, not protection against console actions, removing configuration, or
changing policy. Version retention bounds the recovery window.

## Validation

Static checks and provider-mocked plans cannot prove AWS permissions,
migration, lock contention, version recovery, or repeated-plan idempotence.
On 2026-09-30, with checksum-verified Terraform 1.16.1,
TFLint 0.64.0 and Trivy 0.74.0 against AWS provider 6.66.0:

- `make TERRAFORM=/path/to/terraform-1.16.1 terraform-validate` passed
  (fmt + validate + native mock apply test 1/1).
- `tflint --chdir=terraform/bootstrap --recursive` reported no issues.
- `trivy config` (full severity, embedded checks only) reported exactly one
  LOW finding, `AWS-0089` (S3 Bucket Logging), and zero MEDIUM/HIGH/
  CRITICAL findings; it exited `1`. Account auditing remains a prerequisite
  as documented above; bootstrap adds no logging bucket. The scan was limited by the remote check bundle being
  unavailable; it does not prove the account CloudTrail prerequisite
  exists.
- `make validate` and `git diff --check` passed.

No AWS plan, apply, actual backend migration, native lock contention
exercise, zero-change post-migration plan, exact-version recovery, or
account CloudTrail verification was performed. Static readiness is not
AWS deployment readiness; task #11 remains OPEN pending that evidence.
See the runbook for the validation procedure and AWS acceptance evidence.

### 2026-10-03 review note

The 2026-09-30 results above remain historical claims and were not rerun.
An independent Codex review accepted the existing bootstrap policy
implementation under the pinned Terraform 1.16.1. During that review,
`make validate` and `git diff --check` passed on the original infra
checkout; Terraform, TFLint, and Trivy were not found in the inspected
executable locations, so the historical tool outcomes were not re-executed.
Source inspection against Terraform 1.16.1 confirms that lock acquisition
sends `IfNoneMatch: *` and sets `SSEKMSKeyId`/`ServerSideEncryption: aws:kms`
when the backend is configured with `encrypt = true` and `kms_key_id`
([client.go lines 327–353](https://raw.githubusercontent.com/hashicorp/terraform/v1.16.1/internal/backend/remote-state/s3/client.go)),
and that a default-workspace `AccessDenied` on the `env:/` listing falls
back to the default workspace with no error
([backend_state.go lines 24–70](https://raw.githubusercontent.com/hashicorp/terraform/v1.16.1/internal/backend/remote-state/s3/backend_state.go)).
This is source-inspection evidence only, not a runtime AWS guarantee. The
existing LOW `AWS-0089` finding remains a historical non-clean scan. Full
task #11 acceptance is still pending; task #12 has not started.

## Suggestions and enhancements

Before the first AWS use, confirm retained CloudTrail coverage, authorize the
bootstrap separately, and record migration lineage/serial, KMS-encrypted
state and lock writes, and a zero-change plan. Exercise exact-version recovery
with writers stopped. Add environment-specific backend policies only when
those roots are implemented; do not broaden the bootstrap policy.
