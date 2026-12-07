# infra_etl_aws — infrastructure for the ETL lab

This repository owns infrastructure, local startup, GitOps, monitoring, and
operational runbooks. Pipeline DAGs, Python/Spark code, tests, and source
fixtures live in the sibling [etl_aws](https://github.com/peatcoast285/etl_aws) checkout.

This guide covers the **local environment only**, not AWS. See the
[platform contract](docs/platform-contract.md),
[specification](https://github.com/peatcoast285/etl_aws/blob/main/docs/specs/qt-data-platform.md),
[ADRs](docs/ADR/README.md), and [runbooks](docs/runbooks/).

## Checkout layout

Clone the two repositories side by side:

```sh
git clone https://github.com/peatcoast285/etl_aws.git
git clone https://github.com/peatcoast285/infra_etl_aws.git
cd infra_etl_aws
git branch --track dev origin/dev
```

`main` is the published baseline; local Argo CD reads the committed local
`dev` branch. Keep that branch available even when working on `main`.
Existing checkouts can keep their directory names by setting
`POC_AIRFLOW_DIR` to the pipeline checkout before startup. For an existing
checkout, update the local deployment branch with `git switch dev` and
`git pull --ff-only origin dev` before starting the full profile.

## Start, check, and stop

Run everything from this repository's root. Docker Desktop must be running
with at least 16 GiB for the full profile. Host tools: Docker Compose, k3d,
kubectl, Helm 3, Python 3, openssl, curl, nc, lsof. Airflow bootstrap uses
`/opt/homebrew/opt/helm@3/bin/helm` unless `HELM` is set. Keep the pipeline
checkout at `../etl_aws` (or set the existing `POC_AIRFLOW_DIR` override).

First setup: copy `local/.env.example` to `local/.env` **only if it does not
exist**, then fill in:

| Input | Purpose |
|---|---|
| `LOCALSTACK_AUTH_TOKEN` | Your LocalStack Pro token (not an AWS credential). |
| `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` | PostgreSQL **master** values chosen at first init; bootstrap-only (apps use their own roles). Editing later does not change an existing password. |
| `DATAHUB_SYSTEM_CLIENT_SECRET` | `openssl rand -base64 32`; internal DataHub secret, not a UI login. |

Keep `local/.env`, generated credentials, and `local/.runtime/` out of Git.

For a fresh environment, initialize and apply Terraform in the order
bootstrap → foundation → data-platform, following the
[bootstrap runbook](docs/runbooks/terraform-state-bootstrap.md) and
[Terraform commands](#terraform-localstack-only) below. Start LocalStack
first with:

```sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml up -d --wait localstack
```

Once those roots are initialized, use `make core-up` for the smaller
Airflow/Glue/Iceberg/Trino workflow or `make up` for the full profile.
LocalStack Pro is required for the Glue/EKS emulation. Default UI accounts
and emulator keys below are for this local lab; keep it on a trusted machine.

| Command | Effect |
|---|---|
| `make up` / `make full-up` | Full profile: bootstraps services, runs the GitOps acceptance test, opens all UI forwards. More than a resume: may rebuild the Airflow image and trigger a DAG. |
| `make core-up` | Smaller profile: LocalStack, PostgreSQL, data cluster, Airflow, Compose Trino. |
| `make ui-up` / `make ui-down` | Restore / stop the managed host UI forwards only. |
| `make ui-check` | Check UI ownership/HTTP, LocalStack HTTP, PostgreSQL TCP. |
| `make health` | Core service checks. |
| `make gitops-check` | Full acceptance: Argo state, a DAG run, Trino data, logs, self-heal. |
| `make validate` | Static repository checks (includes the offline Terraform guard tests). |
| `make ui-test` | Live UI-lifecycle regression test. |
| `make down` | Stop forwards, Compose services, and clusters; data is retained. |
| `make reset` | **Destructive**, typed confirmation: deletes clusters and volumes. |

Do not reset just to reopen a UI or change Docker memory
([ADR 0006](docs/ADR/0006-persist-localstack-state.md),
[0007](docs/ADR/0007-manage-local-ui-lifecycle.md)).

## Service map and endpoints

Open on the machine running Docker. Core mode exposes only core services.

| Service | Runs in | Host endpoint | Login |
|---|---|---|---|
| Airflow | `qt-data / airflow` | <http://localhost:8082> | [Airflow](#airflow) |
| Trino | full: `qt-data / trino`; core: Compose | <http://localhost:8081> | any username; no password |
| DataHub | `qt-data / datahub`, full only | <http://localhost:9002> | [DataHub](#datahub) |
| Argo CD | `qt-management / argocd` | <http://localhost:8083> (HTTP) | [Argo CD](#argo-cd) |
| Grafana (+ Loki via Explore) | `qt-management / monitoring` | <http://localhost:3000> | [Grafana](#grafana) |
| Prometheus, management / data | `monitoring` in each cluster | <http://localhost:9090> / <http://localhost:9091> | none |
| LocalStack APIs | Compose | `http://localhost:4566` | `test` / `test` |
| PostgreSQL | Compose | `localhost:5433` (TCP, TLS) | [PostgreSQL](#postgresql-and-localstack) |

OpenSearch, Fluent Bit, and Alertmanager have no host endpoint. Full startup
moves port 8081 from Compose Trino to Kubernetes Trino. Compose publishes
4566/5433 on host interfaces; this lab is not hardened for public exposure.

## Login accounts and credential retrieval

These commands print credentials; keep the output out of Git and shared logs.

### Airflow

Initial account: **`admin` / `admin`** (chart `createUserJob.defaultUser`).
A changed password is not recoverable; reset it:

```sh
kubectl --context k3d-qt-data -n airflow exec -it deployment/airflow-scheduler -c scheduler -- airflow users reset-password --username admin
```

### DataHub

Bundled local account: **`datahub` / `datahub`**. `datahub-auth-secrets` and
`datahub-postgres` are service secrets, not UI logins or license keys.

### Argo CD

Username `admin`; initial password (use HTTP; `server.insecure: true`):

```sh
kubectl --context k3d-qt-management -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 --decode; echo
```

This cannot recover a changed password; do not reset the cluster for a login issue.

### Grafana

```sh
kubectl --context k3d-qt-management -n monitoring get secret observability-grafana-admin -o jsonpath='{.data.admin-user}' | base64 --decode; echo
kubectl --context k3d-qt-management -n monitoring get secret observability-grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode; echo
```

(Initial values; a password changed inside Grafana wins.)

### PostgreSQL and LocalStack

PostgreSQL 17 requires TLS. Airflow, DataHub, and the Iceberg catalog each
have their own database and role (`airflow`, `datahub`, `iceberg_catalog`; no
superuser). `terraform/data-platform` generates the passwords into LocalStack
Secrets Manager (`qt-data/dev/postgres/<role>`); `make up` / `make core-up`
apply it and run the idempotent bootstrap (the bootstrap and foundation
Terraform roots must be applied once first; see below).

```sh
./scripts/pg_secret.sh iceberg password   # roles: airflow datahub iceberg exporter
```

Host client: `localhost:5433`, SSL mode `verify-full`, root certificate
`local/.runtime/postgres-tls/ca.crt`. Master-user psql without copying the
password:

```sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec postgres sh -c 'exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
```

LocalStack: `awslocal` inside the container already targets the emulator;
host clients use `http://localhost:4566`, region `us-east-1`, keys
`test`/`test` (`LOCALSTACK_AUTH_TOKEN` is the Pro runtime token, not these).

## Data Platform operations

Examples pin the kube context explicitly.

```sh
kubectl --context k3d-qt-data -n airflow get deployments,pods,services
kubectl --context k3d-qt-data -n airflow exec deployment/airflow-scheduler -c scheduler -- airflow dags list-runs retail_iceberg_etl
kubectl --context k3d-qt-data -n trino exec deployment/trino -- trino --execute 'SELECT count(*) FROM iceberg.gold.daily_sales'
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec trino trino --execute 'SELECT 1'   # core mode
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec localstack awslocal s3 ls s3://airflow-lab/
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec localstack awslocal glue get-databases
```

Trino is read-only; PostgreSQL JDBC is the authoritative Iceberg catalog and
DataHub the discovery catalog ([ADR 0003](docs/ADR/0003-local-datahub-pgqueue-catalog.md)).

## Clusters, Argo CD, and the namespace baseline

| Context / location | Responsibility | Namespaces |
|---|---|---|
| `k3d-qt-data` | Data workloads, metadata/search, data monitoring | `airflow`, `trino`, `datahub`, `monitoring` |
| `k3d-qt-management` | Argo CD, Grafana, Loki, management monitoring | `argocd`, `monitoring` |
| Docker Compose | LocalStack, PostgreSQL, read-only Git server; Trino in core mode | none |
| `qt-data-dev-data-*` (k3d) | LocalStack-emulated EKS cluster from `terraform/data-platform`; hosts no workloads | none |

The `qt-data-dev-data-*` cluster appears in `k3d cluster list` after the
data-platform apply and costs about 0.85 GB RAM; do not delete it by hand.
LocalStack removes it when it stops and restores it (CREATING, then ACTIVE after about a
minute) when it starts; `make reset` deletes any leftover one. Port
4510 is not published, so for a kubeconfig use `k3d kubeconfig get qt-data-dev-data-<id>`, set
the server to `https://127.0.0.1:<port from docker ps>` and
`kubectl config set-cluster <name> --tls-server-name=host.docker.internal`.
Details and emulator limits: [ADR 0012](docs/ADR/0012-local-eks-and-namespace-baseline.md).

Argo CD is Helm-installed by `scripts/full-up.sh`; applications are in
[`applications.yaml`](gitops/dev/bootstrap/applications.yaml) and permissions
in [`projects.yaml`](gitops/dev/bootstrap/projects.yaml). The
`platform-baseline` application (Pod Security, default-deny NetworkPolicies,
LimitRanges, PDBs for `airflow`, `trino`, `datahub`, `monitoring`) syncs
first; if a workload cannot reach a peer, check its NetworkPolicies before
anything else.

```sh
kubectl --context k3d-qt-management -n argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
kubectl --context k3d-qt-management -n argocd describe application trino
kubectl --context k3d-qt-management -n argocd annotate application trino argocd.argoproj.io/refresh=hard --overwrite
```

Argo reads **committed revisions of the local `dev` branch** through
`git://git-server/infra_etl_aws`; saving a file or committing to another
branch changes nothing. Commit to `dev` to deploy (no GitHub push needed);
auto-sync, self-heal, and prune are on, so ad hoc `kubectl edit` is reverted
and removals in Git delete resources. Roll back by reverting the commit.
Bootstrap manifests (`gitops/dev/bootstrap/`) are applied by `make up`, not
by Argo. Check the revision Argo sees:

```sh
git rev-parse dev
kubectl --context k3d-qt-management -n argocd get application trino -o jsonpath='{.status.sync.revision}'; echo
```

## Logs and monitoring

Grafana's **Platform health** dashboard uses datasources `management-prometheus`
and `data-prometheus`. For a failed Airflow task, open Explore, datasource
`loki`, and run:

```logql
{cluster="qt-data", namespace="airflow"} |= "Task failed with exception"
```

Narrow with the `pod`/`container` labels (task pods use container `base`);
`make gitops-check` proves this lookup end to end.

```sh
kubectl --context k3d-qt-data -n airflow logs deployment/airflow-scheduler -c scheduler --tail=100
kubectl --context k3d-qt-data -n datahub logs deployment/datahub-datahub-gms --tail=100
make fluent-bit-data-logs          # or fluent-bit-management-logs; Ctrl-C to stop
make cloudwatch-logs               # LOG_GROUP=/qt-data/qt-management/platform make cloudwatch-logs
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec localstack awslocal logs describe-log-groups
```

Fluent Bit sends to Loki and to four LocalStack log groups
(`/qt-data/{qt-data,qt-management}/{workloads,platform}`, seven-day
retention); Airflow task logs go to `s3://airflow-lab/airflow-logs`
([ADR 0004](docs/ADR/0004-local-observability-topology.md),
[0005](docs/ADR/0005-local-loki-log-search.md)).

## Terraform (LocalStack only)

Three guarded roots, all run through `scripts/terraform_local.sh` with the
pinned Terraform 1.16.1 image against LocalStack (fixed account
`000000000000`, dummy credentials, no destroy). They are **not** AWS-runtime
verification. Start the platform first. Each root follows the same ordered
targets; `<root>` is `local` (bootstrap), `foundation-local`, or
`data-platform-local`:

```sh
make terraform-<root>-guard       # offline wrapper tests (bootstrap: terraform-local-guard)
make terraform-<root>-check       # endpoint + account guard
make terraform-<root>-init        # bootstrap: terraform-local-init
make terraform-<root>-validate    # fmt -check + validate
make terraform-<root>-test        # native mocked tests
make terraform-<root>-plan        # saved, inspected plan
make terraform-<root>-apply       # applies only the saved plan
make terraform-<root>-plan-check  # must report no changes
```

Apply order is bootstrap, foundation, data-platform. Bootstrap also has
`make terraform-local-migrate-state` between apply and plan-check. `make up` /
`make core-up` run the data-platform init/plan/apply for you. Do not rerun a
fresh bootstrap if the LocalStack bucket already holds remote state: follow
the [runbook](docs/runbooks/terraform-state-bootstrap.md). Design and
evidence: ADRs [0008](docs/ADR/0008-bootstrap-terraform-state.md) to
[0012](docs/ADR/0012-local-eks-and-namespace-baseline.md).

## Troubleshooting

| Symptom | First action |
|---|---|
| Browser connection refused | `make ui-check`, then `make ui-up`; inspect `local/.runtime/<service>.log`. |
| Port already occupied | `lsof -nP -iTCP:8082 -sTCP:LISTEN` (change the port); stop the old forward yourself. |
| Login rejected | Use the credential section for that service; service tokens are not UI passwords. |
| Argo OutOfSync / Degraded | Inspect the application diff/events and pods; verify the `dev` commit. |
| Pod Pending / restarts | `kubectl --context k3d-qt-data get pods -A` and `get events -A --sort-by=.lastTimestamp` (same for `k3d-qt-management`). |
| Pods cannot reach each other | Check the namespace NetworkPolicies from `platform-baseline`. |
| No failed-task logs | Widen Explore's time range, check the `loki` datasource, then Fluent Bit logs. |
| Iceberg metadata points at missing S3 files | Check persistent LocalStack state before writing more data; reset deletes the lab. |
| Terraform plan-check shows drift after a LocalStack recreate | See the runbook section "After a LocalStack container recreate". |

`make airflow-ui`, `grafana-ui`, `datahub-ui`, and the Prometheus `*-ui`
targets are foreground debugging forwards; run `make ui-down` first, and
`make ui-up` afterwards.

### Recovery after a restart or reset

- `make reset` deletes clusters and volumes. Afterwards run `make up`, which
  recreates log groups, redeploys, and reruns acceptance. Do not hand-recreate
  pieces.
- After a LocalStack-only restart the four Fluent Bit log groups may report no
  retention, which fails the check in `make gitops-check`. Re-apply it:

```sh
for g in /qt-data/qt-data/workloads /qt-data/qt-data/platform /qt-data/qt-management/workloads /qt-data/qt-management/platform; do
  docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal logs put-retention-policy --log-group-name "$g" --retention-in-days 7
done
```
