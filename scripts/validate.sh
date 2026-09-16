#!/bin/sh
set -eu

test -f docs/platform-contract.md
test -f local/.env.example
grep -qi 'sha256' docs/platform-contract.md
docker compose -p qt-data-platform -f local/compose.yaml config --no-interpolate >/dev/null
grep -q 'create configmap airflow-source-a' scripts/deploy_airflow.sh
grep -q 'mountPath: /opt/airflow/data/source_a' airflow/values.yaml
grep -q 'GLUE_ENDPOINT_URL=http://host.docker.internal:4566' scripts/deploy_airflow.sh
! grep -q -- '--ignore-not-found' scripts/deploy_airflow.sh
test -f local/postgres/bootstrap.sql
test -f local/trino/etc/catalog/iceberg.properties
grep -q 'iceberg.jdbc-catalog.schema-version=V1' local/trino/etc/catalog/iceberg.properties
grep -q 'iceberg.security=READ_ONLY' local/trino/etc/catalog/iceberg.properties
