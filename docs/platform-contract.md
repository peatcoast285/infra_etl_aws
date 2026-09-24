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
The local profile gives DataHub its own disposable `datahub` PostgreSQL
database and role; Airflow and the Iceberg catalog remain in the configured
platform database.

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
