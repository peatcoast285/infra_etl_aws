# Platform contract

## Repository boundary

The rationale for this boundary is recorded in
[ADR 0001](ADR/0001-separate-pipeline-and-infrastructure-ownership.md).

| Data pipeline repository | Infrastructure repository |
|---|---|
| DAGs, pipeline contracts, reusable Python, Glue scripts, tests, runtime image | Environment configuration, local orchestration, Terraform, GitOps, release records, runbooks |

Infrastructure does not copy DAGs, Spark transformations, or business data
contracts. Pipeline code does not contain endpoints, capacity values, IAM
identities, credentials, or cluster configuration.

## Architecture and ownership

Each AWS environment has a data cluster and a management cluster. PostgreSQL
holds the Iceberg JDBC catalog; Iceberg data and metadata remain in S3. Glue is
the only Iceberg writer, and Trino is read-only.

Terraform owns cloud foundations, cluster bootstrap, Argo CD installation,
identities, networking, storage, and Argo bootstrap objects. Argo owns
application releases after bootstrap. Local development uses k3d instead of
EKS and external PostgreSQL instead of RDS; it is not AWS-runtime verification.

The local core profile is LocalStack Pro, PostgreSQL, one data k3d cluster,
Airflow, and Trino. The full profile adds a management cluster, DataHub,
OpenSearch, observability, and Argo CD. DataHub and OpenSearch are
Argo-managed in the local data cluster; DataHub uses PostgreSQL `pgqueue` with
seven-day retention, while a one-shot Kubernetes Job ingests Trino metadata.
Managed ingestion scheduling, DataHub actions, and CDC remain disabled.
`make up` starts the full profile and its host UI endpoints; `make core-up`
selects the smaller profile. Managed UI forwards stop with `make down`.
See [ADR 0007](ADR/0007-manage-local-ui-lifecycle.md).
The local profile gives DataHub its own disposable `datahub` PostgreSQL
database and role; Airflow and the Iceberg catalog remain in the configured
platform database.

## Local verification status

**Local verified 2026-10-03 — full profile.** Five consecutive
`make gitops-check` runs exited 0 against the local k3d/LocalStack stack:
Argo applications Synced/Healthy, a successful `retail_iceberg_etl` run,
non-empty `iceberg.gold.daily_sales`, Loki and CloudWatch log delivery, Loki
lookup of a deliberately failed Airflow task by Kubernetes labels, and Argo
self-heal of Trino Service drift (local Argo self-heal backoff capped at 10 s
in `gitops/local/argocd-values.yaml`). This is local-emulator verification
only, not AWS-runtime verification. The `core` profile is a subset of the same
stack and was not separately re-verified on that date.

## Terraform bootstrap boundary

The isolated `terraform/bootstrap` root owns only the shared state bucket,
its KMS key, and associated controls. It starts with local state and migrates
to `bootstrap/terraform.tfstate` using native S3 lock files. Under the
governing specification, current local foundation roots may use minimal
direct resources; the bootstrap-only direct resources are the recorded
exception in [ADR 0008](ADR/0008-bootstrap-terraform-state.md), and the
general upstream-module composition policy applies to the FUTURE AWS
environment roots. Bootstrap adds no logging bucket or lock database.

Current phase (task #11, accepted 2026-10-03): the bootstrap is verified
**LocalStack-only** through the guarded `make terraform-local-*` surface —
pinned Terraform 1.16.1 image, fixed account `000000000000`, dummy
credentials, no host AWS credentials, no destroy/state-push. Local runtime
evidence covers apply, native S3 lock contention, state migration, zero-change
plan, and exact-version recovery; see
[ADR 0009](ADR/0009-local-terraform-acceptance.md) and the
[runbook](runbooks/terraform-state-bootstrap.md). This is not AWS-runtime
verification. Upstream module composition for FUTURE AWS environment roots,
real AWS deployment, and auditing of the pre-existing real AWS account
(CloudTrail) remain future work, separately authorized, and are not task
#11/#12 gates; a current LocalStack audit configuration, if delivered, may
be task #12 work. Task #12 is accepted as a LocalStack-only local phase
(2026-10-03): the `terraform/foundation` root is applied for dev on
LocalStack, while prod remains a contract checked only statically and with
native mocked tests; no task #12 result may be read as AWS-runtime
verification. See [ADR 0010](ADR/0010-local-foundation-acceptance.md).

## Release contract

An environment release records an immutable Airflow image digest, source
revision, DAG revision, and each Glue script URI plus SHA256. Mutable image
tags are rejected. Promotion reuses the same artifact identities from dev to
prod.

## Version matrix

| Component | Decision | Status |
|---|---|---|
| Airflow | 3.3.1 on Python 3.12 | pinned |
| Kubernetes | EKS 1.35; local k3d stays close | pinned policy |
| Glue | 5.1, Spark 3.5.6, Python 3.11, Java 17, Iceberg 1.10.0 | pinned |
| Terraform | 1.16.1 | pinned |
| AWS provider | `~> 6.62` | pinned constraint |
| Helm | 3.22.0 | local verified 2026-09-16 |
| k3d / k3s | 5.9.0 / 1.35.5-k3s1 | local verified 2026-09-16 |
| Argo CD chart / app | 10.9.1 / 3.5.3 | local verified 2026-09-16 |
| Airflow chart | 1.22.0 | local verified 2026-09-16 |
| Loki chart | 7.3.0 | local verified 2026-09-24 |
| Terraform modules | select after rendering and local validation | pending |

## Local inputs

`local/.env` is ignored and holds only machine-local secrets. The committed
example has blank values. Normal shutdown preserves state; a reset must name
and confirm each target before deletion. LocalStack state persists on a named
volume alongside the PostgreSQL catalog; see
[ADR 0006](ADR/0006-persist-localstack-state.md).
