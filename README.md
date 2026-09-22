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

```sh
make up      # starts LocalStack, PostgreSQL, and the qt-data k3d cluster
make health
make down    # preserves cluster and database state
make reset   # asks for an explicit destructive confirmation
```

## Local full GitOps profile

The full profile keeps Argo CD on a separate management cluster and lets it
reconcile Airflow and Trino on `qt-data` from the committed `dev` branch:

```sh
make full-up
make gitops-check
```

The full profile needs Docker Desktop configured with at least 16 GiB memory;
its three k3d nodes share that allocation. After changing it, run `make reset`
and then `make full-up`.

Argo CD itself is installed by Helm in `scripts/full-up.sh`; no Argo
Application manages or removes that installation. This is local GitOps
verification, not AWS runtime verification.

The full profile also installs Prometheus and Fluent Bit in both clusters.
Grafana runs only in `qt-management`, with datasources for each cluster;
logs go to the local LocalStack CloudWatch Logs emulator. Alertmanager retains
its default no-op receiver until a notification channel is configured. See
[ADR 0004](docs/ADR/0004-local-observability-topology.md) for the local
topology and its intentionally limited Argo permissions.

## Local observability and metadata interfaces

Start the full profile first, then keep each port-forward command running in
its own terminal. All URLs below are local-only.

### Grafana

```sh
kubectl --context k3d-qt-management -n monitoring port-forward \
  service/observability-management-grafana 3000:80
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

### Prometheus

Use a separate port for each cluster when both UIs are needed:

```sh
kubectl --context k3d-qt-management -n monitoring port-forward \
  service/observability-management-k-prometheus 9090:9090
kubectl --context k3d-qt-data -n monitoring port-forward \
  service/observability-data-kube-pr-prometheus 9091:9090
```

Open <http://localhost:9090> for management metrics or
<http://localhost:9091> for data-cluster metrics. Grafana is the preferred
place to compare both datasources.

### DataHub

Check that the frontend is ready, then port-forward it:

```sh
kubectl --context k3d-qt-data -n datahub get deployment datahub-datahub-frontend
kubectl --context k3d-qt-data -n datahub port-forward \
  service/datahub-datahub-frontend 9002:9002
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
kubectl --context k3d-qt-data -n monitoring logs daemonset/fluent-bit-data --tail=100 -f
```

It writes to four LocalStack CloudWatch groups: `qt-data` and
`qt-management`, each with `workloads` and `platform` suffixes. List groups or
follow a stream through the LocalStack CLI:

```sh
docker compose -f local/compose.yaml exec localstack awslocal logs describe-log-groups
docker compose -f local/compose.yaml exec localstack awslocal logs tail \
  /qt-data/qt-data/workloads --follow
```
