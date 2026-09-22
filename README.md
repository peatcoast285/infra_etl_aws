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
port-forward `service/observability-management-grafana` in its `monitoring`
namespace to view the committed platform-health dashboard. Logs go to the
local LocalStack CloudWatch Logs emulator. Alertmanager retains its default
no-op receiver until a notification channel is configured. See
[ADR 0004](docs/ADR/0004-local-observability-topology.md) for the local
topology and its intentionally limited Argo permissions.
