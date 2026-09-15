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
