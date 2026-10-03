# QT data platform — local operations

This repository owns infrastructure, local startup, GitOps, monitoring, and
operational runbooks. Pipeline DAGs, Python/Spark code, tests, and source fixtures
belong in the sibling `poc_airflow` checkout (GitHub repository `poc_qt_spark`).

This guide describes the **implemented local environment**, not verified AWS
infrastructure. See the [platform contract](docs/platform-contract.md), the
[governing specification](../poc_airflow/docs/specs/qt-data-platform.md), and
[architecture decisions](docs/ADR/README.md).

## Contents

- [Start, check, and stop](#start-check-and-stop)
- [Service map and endpoints](#service-map-and-endpoints)
- [Login accounts and credential retrieval](#login-accounts-and-credential-retrieval)
- [Data Platform operations](#data-platform-operations)
- [Infrastructure and Argo CD](#infrastructure-and-argo-cd)
- [Logs and monitoring](#logs-and-monitoring)
- [Troubleshooting and verification](#troubleshooting-and-verification)
- [Terraform state bootstrap](#terraform-state-bootstrap)
- [Terraform foundation (LocalStack only)](#terraform-foundation-localstack-only)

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
if delivered, would be task #12 scope). Task #12 is accepted as a
LocalStack-only local phase (2026-10-03); see
[ADR 0010](docs/ADR/0010-local-foundation-acceptance.md). See
[ADR 0009](docs/ADR/0009-local-terraform-acceptance.md) for the acceptance
decision, [ADR 0008](docs/ADR/0008-bootstrap-terraform-state.md) for the
bootstrap design, and the
[bootstrap, migration, and recovery runbook](docs/runbooks/terraform-state-bootstrap.md)
for the detailed procedure.

With the local platform running (`make up` or `make core-up`), the normal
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

## Terraform foundation (LocalStack only)

The direct-resource [`terraform/foundation`](terraform/foundation/) root is
accepted as a **LocalStack-only** local phase (task #12, 2026-10-03): dev is
applied locally through the guarded wrapper; prod is checked only statically
and with native mocked tests. Targets, in order:

```sh
make terraform-foundation-local-guard     # offline wrapper guard tests
make terraform-foundation-local-check     # LocalStack endpoint + fixed account
make terraform-foundation-local-init      # init with the shared bootstrap bucket
make terraform-foundation-local-validate  # fmt -check + validate
make terraform-foundation-local-test      # native mock tests
make terraform-foundation-local-plan      # saved plan: inspected + SHA-256 digest
make terraform-foundation-local-apply     # apply the reviewed saved plan
make terraform-foundation-local-plan-check # zero-change plan; must exit 0
```

Dev apply creates 44 resources: VPC 10.10.0.0/16 with 4 subnets, NAT gateway,
and S3 Gateway endpoint; the warehouse and platform buckets (versioned,
SSE-KMS, all public-access blocks, lifecycle rules, no current-object
expiration on the warehouse); CloudTrail `qt-data-dev-trail` with log-file
validation and a CloudWatch Logs copy; ECR `qt-data-dev-airflow` (immutable,
scan-on-push, KMS); the `/qt-data/dev/foundation` log group (retention 30)
with its KMS key; a REJECT-traffic VPC flow log to CloudWatch Logs; and the
service-scoped log roles. State uses the shared bootstrap bucket under the
separate key `dev/foundation/terraform.tfstate`.

Limits: this is emulator API metadata only — it does NOT prove AWS routing,
isolation, IAM/KMS enforcement, log delivery, CloudTrail delivery, image
scanning, or budget alerts. The pinned LocalStack does not support AWS
Budgets, so `enable_budgets_api` stays false locally and the budget contract
is covered by mocked tests. Prod was never applied. The LocalStack pin is
2026.9.0 (a 2026.3.0 persistence bug rejected new keys on restored versioned
buckets; see [ADR 0010](docs/ADR/0010-local-foundation-acceptance.md)).

## Terraform data platform (LocalStack only)

The [`terraform/data-platform`](terraform/data-platform/) root (task #13)
follows the same LocalStack-only confinement. Locally it applies only the
Terraform-generated, KMS-encrypted application credentials in Secrets Manager;
the RDS PostgreSQL 17.11 contract (parameter group with forced SSL, backups,
Multi-AZ in prod, monitoring, connection alarm, deletion protection) cannot
run on LocalStack and is covered by native mocked dev and prod tests only.
Same ordered targets, `terraform-data-platform-local-{guard,check,init,validate,test,plan,apply,plan-check}`;
`make up` / `make core-up` run init, plan, and apply automatically before the
PostgreSQL bootstrap. Requires the applied foundation root. See
[ADR 0011](docs/ADR/0011-local-postgres-recovery-controls.md).

## Start, check, and stop

Run all commands from this repository's root. Docker Desktop must be running
with at least 16 GiB allocated for the full profile's three k3d nodes. Required
host tools: Docker Compose, k3d, kubectl, Helm 3, Python 3, openssl, curl, nc,
and lsof. Airflow bootstrap uses `/opt/homebrew/opt/helm@3/bin/helm` by default;
set `HELM` to the Helm 3 executable if installed elsewhere. Keep the pipeline
checkout at `../poc_airflow`, or set `POC_AIRFLOW_DIR`; its runtime Dockerfile,
DAGs, and generated `data/source_a/` fixtures are bootstrap inputs.

For first setup, copy `local/.env.example` to `local/.env` **only if the file
does not already exist**, then fill these inputs:

| Input | Where it comes from / purpose |
|---|---|
| `LOCALSTACK_AUTH_TOKEN` | Your LocalStack Pro account token; this repository runs the Pro image. It is not an AWS credential or a DataHub password. |
| `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` | Local PostgreSQL **master** values you choose at first initialization; bootstrap-only (applications use their own roles). Changing the file later does not change an existing database password. |
| `DATAHUB_SYSTEM_CLIENT_SECRET` | Generate locally with `openssl rand -base64 32` and keep the value. It is an internal DataHub service secret, **not a UI login or purchased license key**. |

Keep `local/.env`, generated credentials, and runtime files out of Git.

```sh
make up
```

This starts the full profile, bootstraps/reconciles services, runs the GitOps
acceptance test, and opens all seven UI endpoints below in the background.
It can rebuild/import the Airflow image, restart workloads, and trigger a DAG;
it is more than a lightweight container resume. Wait for successful completion
and the endpoint readiness output. No individual port-forward terminals are needed.

| Command | Effect |
|---|---|
| `make up` / `make full-up` | Same full startup workflow, including acceptance and UI exposure. |
| `make core-up` | Smaller development profile: LocalStack, PostgreSQL, data cluster, Airflow, and Compose Trino. Does not tear down a previously started management cluster. |
| `make ui-up` | Restore all full-profile UI forwards on an already-running system; no deployment or DAG run. |
| `make ui-check` | Check managed UI ownership/HTTP responses, LocalStack HTTP, and PostgreSQL TCP. |
| `make ui-down` | Stop only managed host UI forwards; services keep running. |
| `make down` | Stop forwards, Compose services, and both clusters; retain persistent data. |
| `make validate` | Static repository/configuration checks. |
| `make health` | Core service checks; includes a temporary Kubernetes network-check pod. |
| `make gitops-check` | Full acceptance: Argo state, a DAG run, Trino data, logs, and a temporary Trino selector change to test self-heal. |
| `make ui-test` | Live lifecycle regression test; briefly closes UIs, then restores them. |
| `make reset` | **Destructive:** requires typed confirmation; deletes both clusters and local database/object-storage volumes. |

Normal shutdown preserves LocalStack objects, PostgreSQL data, and cluster
secrets. Do not reset merely to reopen a UI or change Docker memory allocation.
See [state persistence](docs/ADR/0006-persist-localstack-state.md) and
[managed UI lifecycle](docs/ADR/0007-manage-local-ui-lifecycle.md).

## Service map and endpoints

After `make up`, open these URLs on the same computer running Docker.
Core mode exposes only the core services.

| Area | Service | Runs in | Host endpoint | Login |
|---|---|---|---|---|
| Data Platform | Airflow | `qt-data / airflow` | [Airflow](http://localhost:8082) | [Airflow account](#airflow) |
| Data Platform | Trino | Full: `qt-data / trino`; core: Compose | [Trino](http://localhost:8081) | Username such as `admin`; no password authentication configured locally. |
| Data Platform | DataHub | `qt-data / datahub`, full only | [DataHub](http://localhost:9002) | [DataHub account](#datahub) |
| Shared infrastructure | LocalStack S3/Glue/CloudWatch APIs | Compose | `http://localhost:4566` | Emulator API credentials `test/test`; no application UI here. |
| Shared infrastructure | PostgreSQL | Compose | `localhost:5433` (TCP) | [Database credentials](#postgresql-and-localstack) |
| Infrastructure / GitOps | Argo CD | `qt-management / argocd` | [Argo CD](http://localhost:8083) | [Argo admin Secret](#argo-cd) |
| Logs / monitoring | Grafana | `qt-management / monitoring` | [Grafana](http://localhost:3000) | [Grafana admin Secret](#grafana) |
| Logs / monitoring | Prometheus, management | `qt-management / monitoring` | [Management metrics](http://localhost:9090) | No login configured locally. |
| Logs / monitoring | Prometheus, data | `qt-data / monitoring` | [Data metrics](http://localhost:9091) | No login configured locally. |
| Logs / monitoring | Loki | `qt-management / monitoring` | [Grafana Explore](http://localhost:3000/explore), datasource `loki` | Uses the Grafana login; no separate Loki UI. |
| Logs / monitoring | Fluent Bit | Both clusters, `monitoring` | Kubernetes logs / commands below | No browser login. |
| Internal dependency | OpenSearch | `qt-data / datahub` | No host endpoint; backs DataHub search. | Not a user-facing entry point. |
| Internal monitoring | Alertmanager | Both clusters, `monitoring` | No host endpoint | Default no-op notification receiver; external notifications are not configured. |

Full startup switches port 8081 from Compose Trino to Kubernetes Trino
automatically. Managed forwards bind to loopback. Compose currently publishes
4566/5433 (and core Trino 8081) on host interfaces; this local lab is not hardened
for public exposure.

## Login accounts and credential retrieval

Run these commands locally; they intentionally display credentials in your
terminal. Do not paste their output into Git, issues, or shared logs.
Base64 decoding reads a Secret; it does not change the password.

### Airflow

Initial local account: **username `admin`, password `admin`**.
This comes from the Airflow Helm chart's `createUserJob.defaultUser`, verified
against the installed release. To read its configured bootstrap credentials:

```sh
helm --kube-context k3d-qt-data -n airflow get values airflow --all -o json |
  python3 -c 'import json,sys; u=json.load(sys.stdin)["createUserJob"]["defaultUser"]; print("username:",u["username"]); print("bootstrap password:",u["password"])'
```

List actual user accounts:

```sh
kubectl --context k3d-qt-data -n airflow exec deployment/airflow-scheduler -c scheduler -- airflow users list
```

If someone changed the password, Helm still shows the bootstrap value, not
the current password. Airflow stores a password hash, so the current plaintext
cannot be retrieved. To deliberately reset it, run this interactive command
and enter a new password when prompted:

```sh
kubectl --context k3d-qt-data -n airflow exec -it deployment/airflow-scheduler -c scheduler -- airflow users reset-password --username admin
```

The `airflow-local-keys` Secret contains API/JWT/Fernet keys, not this login
password. Startup preserves those keys across normal restarts.

### DataHub

The current bundled local account is **username `datahub`, password `datahub`**.
The frontend's JAAS configuration reads a custom properties file first, then
the bundled properties file. Inspect the actual login sources:

```sh
kubectl --context k3d-qt-data -n datahub exec deployment/datahub-datahub-frontend -- sh -c '
  if test -f /etc/datahub/plugins/frontend/auth/user.props; then
    echo "Custom login entries:"
    cat /etc/datahub/plugins/frontend/auth/user.props
  fi
  echo "Bundled login entries:"
  cat /datahub-frontend/conf/user.props
'
```

The current deployment has no custom login file. These frontend credentials
are distinct from `datahub-auth-secrets` (system client/token keys) and
`datahub-postgres` (database credentials). None is a DataHub license key.
DataHub GMS authentication is disabled in this local configuration; that does
not remove the frontend sign-in page.

### Argo CD

Username: **`admin`**. Retrieve the initial password:

```sh
kubectl --context k3d-qt-management -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 --decode
echo
```

Open [Argo CD](http://localhost:8083) using **HTTP**; the local Helm values set
`server.insecure: true`. The initial Secret exists in the verified setup.
If it was deleted or the account password was changed, this command cannot
recover the current password; use the current administrator credential or a
deliberate account-recovery procedure. Do not reset the cluster for a login issue.

### Grafana

Read both values from the persistent admin Secret:

```sh
kubectl --context k3d-qt-management -n monitoring get secret observability-grafana-admin -o jsonpath='{.data.admin-user}' | base64 --decode
echo
kubectl --context k3d-qt-management -n monitoring get secret observability-grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode
echo
```

Startup creates this Secret once (initial username `admin`) and preserves it.
If the password was subsequently changed inside Grafana, use that current
password; the provisioning Secret may still contain the initial value.

### PostgreSQL and LocalStack

PostgreSQL 17 requires TLS. Airflow, DataHub, and the Iceberg catalog each
have their own database and role (`airflow`, `datahub`, `iceberg_catalog`; no
superuser). Terraform (`terraform/data-platform`) generates their passwords
into LocalStack Secrets Manager (`qt-data/dev/postgres/<role>`), and
`make up` / `make core-up` apply that root and run the idempotent bootstrap
before anything connects. It needs the bootstrap and foundation Terraform
roots applied once first. Read a credential (not the master one):

```sh
./scripts/pg_secret.sh iceberg password   # roles: airflow datahub iceberg exporter
```

For a host database client use host `localhost`, port `5433`, SSL mode
`verify-full`, and root certificate `local/.runtime/postgres-tls/ca.crt`
(generated by `scripts/postgres_tls.sh`, git-ignored). To open psql as the
master user without copying the password into a command:

```sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec postgres sh -c 'exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
```

DataHub's database password is the `datahub` secret above (also stored as
the Kubernetes Secret `datahub-postgres`), not the DataHub UI password.

Use `awslocal` inside LocalStack for S3/Glue/log APIs; it already targets the
emulator. Host AWS clients use endpoint `http://localhost:4566`, region
`us-east-1`, access key `test`, and secret key `test`.
`LOCALSTACK_AUTH_TOKEN` is the Pro runtime token, not either of those API keys.

## Data Platform operations

All Kubernetes examples pin the context explicitly; they do not depend on
whatever context another script selected.

```sh
kubectl --context k3d-qt-data -n airflow get deployments,pods,services
kubectl --context k3d-qt-data -n trino get deployments,pods,services
kubectl --context k3d-qt-data -n datahub get deployments,statefulsets,pods,jobs,services
```

In Airflow, open `retail_iceberg_etl` to inspect runs, task states, and task logs.
List its runs from the CLI:

```sh
kubectl --context k3d-qt-data -n airflow exec deployment/airflow-scheduler -c scheduler -- airflow dags list-runs retail_iceberg_etl
```

Query the full-profile Iceberg table through Trino (read-only):

```sh
kubectl --context k3d-qt-data -n trino exec deployment/trino -- trino --execute 'SELECT count(*) FROM iceberg.gold.daily_sales'
```

In core mode, use the Compose Trino container instead:

```sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec trino trino --execute 'SELECT 1'
```

Inspect emulator storage and Glue catalog:

```sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec localstack awslocal s3 ls s3://airflow-lab/
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec localstack awslocal glue get-databases
```

In DataHub, search for `daily_sales` and inspect metadata/lineage. DataHub is
the discovery catalog; Iceberg's authoritative table catalog is PostgreSQL
JDBC. Trino metadata ingestion is a GitOps-managed job; Airflow publishes
OpenLineage to GMS. Managed ingestion scheduling, actions, and CDC are disabled.
See [DataHub architecture](docs/ADR/0003-local-datahub-pgqueue-catalog.md).

## Infrastructure and Argo CD

### Cluster and repository ownership

| Context / location | Responsibility | Relevant namespaces |
|---|---|---|
| `k3d-qt-data` | Data workloads, metadata/search, data-cluster monitoring | `airflow`, `trino`, `datahub`, `monitoring` |
| `k3d-qt-management` | Argo CD, Grafana, Loki, management-cluster monitoring | `argocd`, `monitoring` |
| Docker Compose | LocalStack, PostgreSQL, local read-only Git server; Trino in core mode | Not Kubernetes namespaces |

```sh
kubectl config get-contexts
kubectl --context k3d-qt-data get nodes
kubectl --context k3d-qt-management get nodes
kubectl --context k3d-qt-management -n argocd get pods
```

Argo CD is installed by Helm in `scripts/full-up.sh`; it does not manage its
own installation. Bootstrap also registers the data cluster and provisions
runtime secrets. Application definitions are in
[`applications.yaml`](gitops/dev/bootstrap/applications.yaml), and permissions
are in [`projects.yaml`](gitops/dev/bootstrap/projects.yaml).

| Argo applications | What they manage |
|---|---|
| `airflow`, `trino` | Orchestration and SQL workloads in the data cluster |
| `datahub-prerequisites`, `datahub`, `datahub-ingestion` | Search, metadata services, and ingestion job |
| `observability-data`, `observability-management` | Per-cluster metrics/alerts; management Grafana |
| `fluent-bit-data`, `fluent-bit-management`, `loki` | Log collection and query storage |
| `observability-dashboards`, `observability-exporters` | Dashboard configuration and PostgreSQL exporter |

### Inspect and use Argo CD

1. Open [Argo CD](http://localhost:8083) and sign in using the Secret above.
2. In **Applications**, expect all 12 applications to show **Synced** and **Healthy**.
3. Open an application such as `trino`. Inspect its resource tree, events,
   desired/live manifests, and diff before deciding whether a change is needed.
4. Use **Refresh** to re-read desired/live state. **Sync** applies the desired
   revision; it is an operation, not a status refresh. Dev applications have
   automated sync, self-heal, and prune enabled, so removals in Git can delete
   managed resources.

Equivalent status checks need only kubectl; installing the Argo CLI is optional:

```sh
kubectl --context k3d-qt-management -n argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
kubectl --context k3d-qt-management -n argocd describe application trino
kubectl --context k3d-qt-management -n argocd get application trino -o yaml
kubectl --context k3d-qt-management -n argocd wait application/trino --for=jsonpath='{.status.sync.status}'=Synced --timeout=120s
kubectl --context k3d-qt-management -n argocd wait application/trino --for=jsonpath='{.status.health.status}'=Healthy --timeout=120s
```

To explicitly request a hard refresh of one application:

```sh
kubectl --context k3d-qt-management -n argocd annotate application trino argocd.argoproj.io/refresh=hard --overwrite
```

### How a local configuration change reaches the cluster

Argo reads **committed revisions on the local `dev` branch** through
`git://git-server/infra_qt_data`. Helm charts come from their declared chart
repositories. Saving a file or committing only to another branch does not
change the `dev` revision Argo is watching.

Review and validate a change, then commit/merge it into local `dev` when you
intend to deploy it. Automatic sync picks it up; Refresh can request a new
comparison. No GitHub push is required for this local Git server. Application
and AppProject bootstrap manifests themselves are applied by `make up`;
there is no Argo root application watching them. Run startup to apply changes
to those bootstrap definitions.

Check the source revision without changing it:

```sh
git rev-parse dev
kubectl --context k3d-qt-management -n argocd get application trino -o jsonpath='{.status.sync.revision}'
echo
```

Do not use ad hoc kubectl edits as permanent configuration for Argo-managed
resources: self-heal may revert them. Roll back workload configuration by
reverting the relevant Git change on the watched branch and letting Argo sync.
Review a revert before committing because auto-prune is enabled.

## Logs and monitoring

### Grafana, Prometheus, and Loki

Sign in to Grafana and open the provisioned **Platform health** dashboard.
Use datasource `management-prometheus` for management metrics and
`data-prometheus` for data-cluster metrics. The two direct Prometheus UIs are
useful for query/target inspection; Grafana is the shared dashboard.

For a failed Airflow task, open **Explore**, select datasource `loki`, choose a
time range containing the failed run, and execute:

```logql
{cluster="qt-data", namespace="airflow"} |= "Task failed with exception"
```

Broaden to `{cluster="qt-data", namespace="airflow"}` if the exact message is
absent. Filter by the returned `pod` and `container` labels to isolate a task:
KubernetesExecutor task pods are named `<dag>-<task>-<suffix>` with container
`base`, so `{cluster="qt-data", namespace="airflow", container="base"}` selects
task logs, and a run id (for example `|= "local-failed-1791020053"`) narrows
the lookup to one run. `make gitops-check` proves this lookup end to end: it
fails a real `retail_iceberg_etl` task (`validate_with_trino`, by drifting the
Trino Service selector with Argo auto-sync paused on that application, then
restored) and queries Loki for that run's failure. Manual equivalent: pause
auto-sync, drift the Service, `airflow dags trigger`, run the LogQL above,
then restore auto-sync.
An empty query result outside the run's time range does not prove logging is broken.

### Direct Kubernetes logs

```sh
kubectl --context k3d-qt-data -n airflow logs deployment/airflow-scheduler -c scheduler --tail=100
kubectl --context k3d-qt-data -n datahub logs deployment/datahub-datahub-gms --tail=100
kubectl --context k3d-qt-management -n argocd logs deployment/argocd-repo-server --tail=100
make fluent-bit-data-logs
```

Streaming commands keep running until Ctrl-C. Run `make fluent-bit-management-logs`
separately for the management collector. For a failing individual pod, use its
actual name from `kubectl get pods`; add `--previous` to read the last terminated
container instance when available.

### LocalStack CloudWatch Logs

Fluent Bit sends logs to both Loki and the LocalStack CloudWatch Logs emulator.
The four log groups are:

- `/qt-data/qt-data/workloads`
- `/qt-data/qt-data/platform`
- `/qt-data/qt-management/workloads`
- `/qt-data/qt-management/platform`

```sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec localstack awslocal logs describe-log-groups
make cloudwatch-logs
```

The default stream is data-cluster workloads. For a different group:

```sh
LOG_GROUP=/qt-data/qt-management/platform make cloudwatch-logs
```

Airflow also enables remote task logs under `s3://airflow-lab/airflow-logs`.
These are distinct from the Fluent Bit container logs searchable in Loki.
CloudWatch retention is seven days locally. Alertmanager's notification receiver
remains unconfigured; a dashboard alert does not imply an email or chat was sent.
See [observability](docs/ADR/0004-local-observability-topology.md) and
[local log search](docs/ADR/0005-local-loki-log-search.md).

## Troubleshooting and verification

| Symptom | First action |
|---|---|
| Browser connection refused | Run `make ui-check`, then `make ui-up` if the full cluster is already running. Inspect `local/.runtime/<service>.log`. |
| Port already occupied | Inspect `lsof -nP -iTCP:8082 -sTCP:LISTEN` (replace the port). Stop the specific old forward/application; startup will not kill unrelated processes. |
| Login rejected | Use the credential section for that service. Internal service tokens are not UI passwords; initial credentials may differ after a password change. |
| Argo OutOfSync / Degraded | Inspect the application diff/events and target-namespace pods. Verify the watched `dev` commit and repository-server logs. |
| Pod Pending / restart failures | Inspect nodes, pod events, and Docker resources using the commands below. Old completed/evicted pods alone do not describe the current deployment's health. |
| No failed-task logs | Widen Explore's time range, check the `loki` datasource and labels, then check Fluent Bit logs. |
| Iceberg metadata references missing S3 files | Check persistent LocalStack state before writing more data. Reset deletes the lab; it is not a password or port-forward recovery step. |

```sh
kubectl --context k3d-qt-data get pods -A
kubectl --context k3d-qt-data get events -A --sort-by=.lastTimestamp
kubectl --context k3d-qt-management get pods -A
kubectl --context k3d-qt-management get events -A --sort-by=.lastTimestamp
make validate
make ui-check
```

Individual `make airflow-ui`, `make grafana-ui`, `make datahub-ui`, and
Prometheus `*-ui` targets are foreground debugging tools. Use them only after
`make ui-down` releases the managed ports; normal startup needs none of them.

For a manual Argo CD connection during troubleshooting:

```sh
make ui-down
kubectl --context k3d-qt-management -n argocd port-forward --address 127.0.0.1 service/argocd-server 8083:80
```

Leave that terminal running and open `http://localhost:8083`. When finished,
press Ctrl-C and run `make ui-up` to restore every managed UI endpoint.

### Local verification status

**Local verified 2026-10-03 — full profile (`make up`).** Evidence: five
consecutive `make gitops-check` runs exited 0 (Argo apps Synced/Healthy,
`retail_iceberg_etl` run succeeded, `iceberg.gold.daily_sales` non-empty, Loki
and CloudWatch log delivery, Loki lookup of a deliberately failed task, Argo
self-heal of Trino Service drift). This is local-emulator evidence only
(LocalStack, k3d, Compose); it is not AWS-runtime verification. The `core`
profile is the same stack without the management cluster, GitOps and
observability, and was not separately re-verified on that date.

Argo CD's default self-heal backoff grows 2 s, 6 s, 18 s, ... up to 300 s
after repeated drift, which previously made `make gitops-check` fail
intermittently. `gitops/local/argocd-values.yaml` caps it at 10 s
(`controller.self.heal.backoff.cap.seconds`); an existing cluster needs
`make up` (or the `helm upgrade` in `scripts/full-up.sh`) to pick that up.

### Recovery after a restart or reset

- `make reset` deletes the clusters and volumes. Afterwards run `make up`; it
  recreates the CloudWatch log groups with seven-day retention, redeploys
  everything, and reruns the acceptance check. Do not hand-recreate pieces.
- After a LocalStack-only restart or recreate, the four CloudWatch log groups
  were observed reporting no retention policy (cause not isolated), which
  fails the retention check in `make gitops-check`. Re-apply the policy:

```sh
for g in /qt-data/qt-data/workloads /qt-data/qt-data/platform /qt-data/qt-management/workloads /qt-data/qt-management/platform; do
  docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal logs put-retention-policy --log-group-name "$g" --retention-in-days 7
done
```

Credential sources, context/resource names, and the Trino query were checked
against the local deployment on 2026-09-24. Argo reported 12 Synced/Healthy
applications and `iceberg.gold.daily_sales` contained 562 rows at that check.
Passwords were not rotated. Only the documented local default accounts appear
here; generated secrets and machine-specific credential values are not included.
