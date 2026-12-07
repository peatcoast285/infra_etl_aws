#!/bin/sh
set -eu

test -f local/.env || { echo 'Create local/.env from local/.env.example first.' >&2; exit 1; }
./scripts/postgres_up.sh
ICEBERG_JDBC_USER=$(./scripts/pg_secret.sh iceberg username)
ICEBERG_JDBC_PASSWORD=$(./scripts/pg_secret.sh iceberg password)
export ICEBERG_JDBC_USER ICEBERG_JDBC_PASSWORD
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml up -d --wait trino
if k3d cluster list --no-headers | awk '{print $1}' | grep -qx qt-data; then
    k3d cluster start qt-data
else
    k3d cluster create qt-data --servers 1 --agents 1 --network qt-data --wait
fi
k3d kubeconfig merge qt-data --kubeconfig-merge-default --kubeconfig-switch-context
kubectl --context k3d-qt-data get nodes
./scripts/checks/health.sh
TRINO_ENDPOINT=${TRINO_ENDPOINT:-http://trino.:8080} ./scripts/deploy_airflow.sh
