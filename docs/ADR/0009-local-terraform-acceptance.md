---
status: accepted
date: 2026-10-03
deciders: [platform-owner]
related: [https://github.com/peatcoast285/poc_qt_spark/issues/11]
---

# 0009 — Accept the Terraform bootstrap on LocalStack only

## Context and problem

[ADR 0008](0008-bootstrap-terraform-state.md) recorded the isolated
`terraform/bootstrap` root and gated task #11 acceptance on real-AWS evidence:
an AWS plan/apply, actual backend migration, native lock contention, an
exact-version S3 recovery, and a confirmed account CloudTrail prerequisite.
That prerequisite is external to this repository, its existence is unverified,
and no real AWS account or credentials are authorized for this work. Holding
task #11 open on real-AWS gates blocks the local platform indefinitely without
reducing any local risk: the bootstrap root only ever ran against the existing
LocalStack Pro service in `local/compose.yaml`.

The owner corrected the acceptance scope: task #11 is a LOCAL-ONLY phase. Its
gates are LocalStack runtime evidence, not AWS runtime evidence. ADR 0008
remains the isolated-bootstrap decision; this record amends only its
acceptance scope and records the local results.

## Decision

Accept task #11 on LocalStack-only verification:

- Real-AWS apply, real-AWS migration, real AWS lock/recovery behavior, and the
  account CloudTrail prerequisite are NOT task #11 or task #12 gates. They
  remain future work for a separately authorized real-AWS phase.
- The current local foundation roots may use minimal direct resources under
  the governing specification; the bootstrap root's direct AWS resources are
  the recorded ADR 0008 exception for this scope. The general
  upstream-module composition policy applies to the FUTURE AWS environment
  roots and is unchanged; AWS CloudTrail for the pre-existing real AWS
  account and real deployment are future work, not local gates. A current
  LocalStack audit configuration, if delivered, is task #12 work.
- All execution stays confined to LocalStack: pinned `hashicorp/terraform:1.16.1`
  image, fixed account `000000000000`, dummy `test/test` credentials, container
  endpoints `http://localstack:4566`, no host AWS credentials, no arbitrary
  passthrough, no `destroy`, no `state push`.
- No claim of real-AWS runtime verification is made anywhere for task #11.

## Solution

A guarded wrapper, [scripts/terraform_local.sh](../../scripts/terraform_local.sh),
exposes an explicit action allowlist (`check`, `init-local`, `validate`, `test`,
`plan`, `apply`, `migrate-state`, `plan-check`) through Makefile targets
`terraform-local-*`. It mounts only `terraform/bootstrap` into the pinned
container, materializes git-ignored local overrides from trusted examples
(byte-identical or kms-normalized comparisons), clears host cloud credential
environment at the boundary, and verifies the migration with pre/post state
snapshots. Guard behavior is covered by
[tests/scripts/test_terraform_local.sh](../../tests/scripts/test_terraform_local.sh),
which runs offline against a fake `docker`/`curl`.

The migration contract: the destination key must be provably empty; the local
state is backed up first; both snapshots must be valid state v4 JSON with a
non-empty lineage and a nonnegative integer serial; canonical contents must
match with ONLY lineage and serial excluded; a lineage/serial change is
recorded and warned explicitly, never silently accepted, and the
post-migration snapshot becomes the recovery baseline.

## Implementation details

Executed and verified on 2026-10-03 (all changes remain UNCOMMITTED and
unpublished on the working checkout):

- Provider lock: AWS provider 6.66.0 under the `~> 6.62` constraint; the
  signed Linux ARM64 hash was added alongside the existing Darwin hash in
  `terraform/bootstrap/.terraform.lock.hcl` so the pinned Docker image and the
  host share one lock file.
- LocalStack service: `iam,s3control` added to `SERVICES` and a
  `000000000000.localstack` network alias added in `local/compose.yaml`. The
  alias fixes the first-apply DNS failure where AWS provider 6.66.0 S3 Control
  addresses `http://000000000000.localstack:4566`. Pre-existing services, the
  auth token, persistence, and the `localstack-data` volume are unchanged.
- Controller applied 10 local bootstrap resources from the reviewed saved
  plan. During the failed first apply a partial state was backed up and the
  created bucket verified untainted; one bounded controller repair (outside
  the wrapper, which has no such action) preceded a fresh plan showing
  7 creates / 3 unchanged / 0 destroys, then a successful apply. No
  `airflow-lab` object was changed.
- Native S3 state migration to `bootstrap/terraform.tfstate` succeeded but
  changed lineage/serial (source serial 13 / lineage A -> destination serial 1
  / lineage B); every other snapshot field was canonically identical. The
  upstream cause is not known and pre/post metadata are NOT equal; the
  post-migration snapshot is the recovery baseline.
- Exact runtime-snapshot replay through the guard with fake Docker/curl exits
  0. That replay validates the guard against the actual snapshots; it is not a
  second remote migration.
- Native conditional S3 lock verified: a second `PutObject` is rejected with
  `PreconditionFailed`, and an actual Terraform plan-check failed lock
  acquisition while a controller-owned lock was held; the tester verified its
  own lock ID before removing it.
- Exact known-good S3 version recovery verified: restored with an SDK
  `copy_object` request whose version is pinned inside the `CopySource`
  dictionary (`CopySource={"Bucket": bucket, "Key": key, "VersionId":
  good_version}`; `CopySourceVersionId` is NOT a request argument) and
  SSE-KMS using the actual key ARN; lineage/serial preserved relative to the
  known-good remote version; plan-check exit 0 after migration and after
  recovery. Recovery ran under controller ownership; the wrapper deliberately
  has no lock or recovery action.
- Existing 151 `airflow-lab` objects had identical metadata digests before and
  after all runs. No DAG or pipeline code changed. No AWS resources, no AWS
  apply.
- QA independently re-ran the source-level checks: guard suite 57/57, shell
  syntax, and `git diff --check`, covering the final P1 shared-backend-override
  fix (an untrusted inline real-AWS backend override is now rejected on every
  action, including `init-local`, before any Docker invocation), and
  inspected controller logs. The actual current-backend `init`, zero-change
  plan, migration, recovery, and apply runs were performed by the controller,
  not by QA.

Intentionally unchanged: `terraform/bootstrap` resources, policies,
`prevent_destroy` guards, and the native mock test; ADR 0008's original
rationale and its historical 2026-09-30 / early-2026-10-03 evidence.

## Alternatives considered

- **Keep real-AWS gates (ADR 0008 as written):** no authorized account, no
  credentials, and an unverified external CloudTrail prerequisite; task #11
  would stay open indefinitely without local benefit.
- **Simulate everything with mocks only:** static/mocked checks cannot show
  migration, lock contention, or version recovery behavior even locally; the
  LocalStack runtime exercises them for real at zero AWS risk.
- **Add lock/recovery actions to the wrapper:** recovery needs version
  selection and incident judgment; keeping it controller-owned preserves the
  wrapper's minimal, auditable allowlist.

## Consequences

- Task #11 acceptance claims are LocalStack-only. LocalStack enforces the
  TLS/encryption bucket policies only nominally over plain HTTP, so local
  policy semantics are not AWS semantics.
- The migration changed lineage/serial; recovery baselines and any future
  zero-change expectations must use the post-migration metadata, and no claim
  of pre/post metadata equality may be made.
- Generated local artifacts (state, plans, snapshots, backups) are plaintext,
  owner-only via `umask 077`, and git-ignored — restricted permissions, NOT
  encryption.
- `init-local` does not implement a guided fresh-checkout reattach. If remote
  LocalStack state already exists, do NOT rerun a fresh bootstrap; stop,
  preserve the backend configuration and snapshots, and reuse the verified
  current checkout with an ordinary `make terraform-local-init`. A fresh clone
  reattach was not tested.
- Task #12 is authorized and its resource implementation has started in a
  separately tracked isolated job. It is not yet accepted; no task #12
  results exist or may be assumed here.

## Validation

Evidence recorded on 2026-10-03, all LocalStack-local; host Terraform/TFLint/
Trivy binaries were absent, and the pinned Docker image provided Terraform:

- Local `fmt -check`, `validate`, and the native mock test (1/1) passed
  through the pinned image; TFLint 0.64 passed.
- Trivy 0.74, full severity, embedded checks only, no ignores and no severity
  filter: exit 1 with exactly one LOW finding (`AWS-0089`, S3 Bucket Logging)
  and zero MEDIUM/HIGH/CRITICAL. The scan is not clean and proves no AWS
  audit coverage; bootstrap intentionally adds no logging bucket.
- Guard suite 57/57 passed; shell syntax checks passed; `git diff --check`
  passed.
- Runtime (controller-performed): 10-resource local apply from a reviewed
  saved plan; native lock contention rejected a concurrent writer; migration
  plus zero-change plan-check exit 0; exact-version recovery plus zero-change
  plan-check exit 0; the final current-backend `init` and zero-change plan
  passed. 151 pre-existing `airflow-lab` objects unchanged (metadata
  digests).
- QA independently re-ran the guard suite (57/57), shell syntax checks, and
  `git diff --check` (covering the P1 override fix) and inspected controller
  logs. QA did not independently run the current-backend init or the
  zero-change plan; those were controller executions.

Known gaps: no real-AWS runtime verification (out of scope by this decision);
no fresh-clone reattach test; upstream cause of the lineage/serial change
unknown; Trivy remote check bundle unavailable (embedded checks only).

## Suggestions and enhancements

- Task #12 (next authorized local phase) may build on this accepted local
  foundation; record its own acceptance separately.
- If a real-AWS phase is ever authorized, reinstate the ADR 0008 AWS
  prerequisites (CloudTrail confirmation, saved-plan review, encrypted
  off-host backups) and re-verify migration/lock/recovery behavior against
  real S3 semantics; treat the LocalStack results as non-transferable.
- Consider a guided fresh-checkout reattach action for `init-local` only if a
  fresh-clone workflow becomes an actual requirement.
