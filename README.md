# QT data platform infrastructure

This repository owns environment configuration, local-platform orchestration,
Terraform, GitOps, release contracts, and operational runbooks. Pipeline code
belongs in `poc_qt_spark`.

Read [the platform contract](docs/platform-contract.md) before adding an
environment or workload.

## Validate

```sh
make validate
```

Copy `local/.env.example` to `local/.env` and fill it locally when a command
requires secrets. Never commit that file or generated cluster state.

## Local foundation

The core profile starts LocalStack, PostgreSQL, Trino, the data cluster, and
Airflow through one command:

```sh
make up
make health
make down    # preserves cluster and database state
make reset   # asks for an explicit destructive confirmation
```

## Local full GitOps profile

The full profile keeps Argo CD on a separate management cluster and lets it
reconcile Airflow and Trino on `qt-data` from the committed `dev` branch:

```sh
make full-up      # starts the full profile and runs the acceptance check
make gitops-check # reruns the acceptance check without rebuilding
```

The full profile needs Docker Desktop configured with at least 16 GiB memory;
its three k3d nodes share that allocation. After changing it, run `make reset`
and then `make full-up`.

Before starting it, set a persistent local `DATAHUB_SYSTEM_CLIENT_SECRET` in
`local/.env` (for example, `openssl rand -base64 32`). It is used only to
bootstrap DataHub; never commit it. The startup script creates
`datahub-auth-secrets` with that value and persistent generated token keys,
including any keys missing from an older local Secret. Argo does not provision
this Secret.

The startup script also creates `airflow-local-keys` once in the data cluster
and reuses its API, JWT, and Fernet keys on later starts. Normal shutdown keeps
these secrets; `make reset` removes them with the cluster.

LocalStack persists S3 and log state in its named volume so Iceberg files stay
aligned with the PostgreSQL catalog across normal restarts. Older local stacks
that ran without persistence may already have catalog entries pointing to
missing S3 metadata; rebuilding disposable local state requires the explicitly
destructive `make reset`, not an automatic cleanup during `make full-up`.
See [ADR 0006](docs/ADR/0006-persist-localstack-state.md) for the persistence
decision and the verified restart check.

Argo CD itself is installed by Helm in `scripts/full-up.sh`; no Argo
Application manages or removes that installation. This is local GitOps
verification, not AWS runtime verification.

The full profile also installs Prometheus and Fluent Bit in both clusters.
Grafana runs only in `qt-management`, with datasources for each cluster;
logs go to both local Loki and the LocalStack CloudWatch Logs emulator.
Alertmanager retains its default no-op receiver until a notification channel is
configured. See [ADR 0004](docs/ADR/0004-local-observability-topology.md) for
the metrics topology and limited Argo permissions, and
[ADR 0005](docs/ADR/0005-local-loki-log-search.md) for local log search.

## Local observability and metadata interfaces

Start the full profile first. Each `*-ui` target is a foreground
port-forward, so run it in its own terminal and stop it with `Ctrl-C`. All
URLs below are local-only. Trino is exposed directly at
<http://localhost:8081>.

### Grafana

```sh
make grafana-ui
```

Open <http://localhost:3000>, sign in as `admin`, then open the provisioned
**Platform health** dashboard. Retrieve the generated local password without
placing it in a file:

```sh
kubectl --context k3d-qt-management -n monitoring get secret \
  observability-grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode
echo
```

Grafana provides `management-prometheus` and `data-prometheus` datasources.
It also provides `loki`. In **Explore**, select `loki` and start with
`{cluster="qt-data", namespace="airflow"} |= "Task failed with exception"`;
narrow a failed task by its `pod` and `container` labels. These labels cover
the Kubernetes pod logs, while CloudWatch remains available through the CLI.

### Prometheus

Use a separate port for each cluster when both UIs are needed:

```sh
make prometheus-management-ui
make prometheus-data-ui
```

Open <http://localhost:9090> for management metrics or
<http://localhost:9091> for data-cluster metrics. Grafana is the preferred
place to compare both datasources.

### DataHub

Check that the frontend is ready, then port-forward it:

```sh
kubectl --context k3d-qt-data -n datahub get deployment datahub-datahub-frontend
make datahub-ui
```

Open <http://localhost:9002>. If the deployment is not ready, follow the
DataHub bootstrap task in [issue #10](https://github.com/peatcoast285/poc_qt_spark/issues/10);
do not treat the observability dashboard as proof that DataHub itself is
healthy.

### Fluent Bit and local CloudWatch Logs

Fluent Bit has no browser UI. Confirm both DaemonSets and inspect their logs:

```sh
kubectl --context k3d-qt-data -n monitoring get daemonset fluent-bit-data
kubectl --context k3d-qt-management -n monitoring get daemonset fluent-bit-management
make fluent-bit-data-logs
make fluent-bit-management-logs
```

It writes to four LocalStack CloudWatch groups: `qt-data` and
`qt-management`, each with `workloads` and `platform` suffixes. List groups or
follow a stream through the LocalStack CLI:

```sh
docker compose -f local/compose.yaml exec localstack awslocal logs describe-log-groups
make cloudwatch-logs
LOG_GROUP=/qt-data/qt-management/platform make cloudwatch-logs
```

### Airflow

```sh
make airflow-ui
```

Open <http://localhost:8082>. This avoids Trino's direct local port at 8081.

## Terraform state bootstrap

The isolated [`terraform/bootstrap`](terraform/bootstrap/) root prepares the
encrypted, versioned Terraform state backend. It is accepted as a
**LocalStack-only** local phase (task #11, 2026-10-03): the pinned
`hashicorp/terraform:1.16.1` Docker image runs against the existing local
LocalStack service with the fixed dummy account `000000000000`, no host AWS
credentials, and no destroy/state-push actions. This is not real-AWS runtime
verification. Under the governing specification, current local foundation
roots may use minimal direct resources; the general upstream-module
composition policy applies to the FUTURE AWS environment roots, and auditing
of the pre-existing real AWS account (CloudTrail) plus real deployment remain
future, separately authorized work (a current LocalStack audit configuration,
if delivered, would be task #12 scope). See
[ADR 0009](docs/ADR/0009-local-terraform-acceptance.md) for the acceptance
decision, [ADR 0008](docs/ADR/0008-bootstrap-terraform-state.md) for the
bootstrap design, and the
[bootstrap, migration, and recovery runbook](docs/runbooks/terraform-state-bootstrap.md)
for the detailed procedure.

With the local platform running (`make up`), the normal
sequence from the repository root is:

```sh
make terraform-local-guard          # offline wrapper guard tests
make terraform-local-check          # LocalStack endpoint + fixed local account
make terraform-local-init           # init with the default local state
make terraform-local-validate       # fmt -check + validate
make terraform-local-test           # native mock tests
make terraform-local-plan           # saved plan: bootstrap-local.tfplan
```

Review the saved plan (10 creates, bootstrap root only), then:

```sh
make terraform-local-apply          # apply the reviewed saved plan
make terraform-local-migrate-state  # verified migration to LocalStack S3
make terraform-local-plan-check     # zero-change plan; must exit 0
```

If the LocalStack bucket already holds remote state, do not rerun a fresh
bootstrap; follow the runbook's stop-and-preserve and
existing-checkout-reuse steps. Generated state/plan/snapshot files are
owner-only (`umask 077`) and git-ignored — plaintext with restricted
permissions, not encrypted.
