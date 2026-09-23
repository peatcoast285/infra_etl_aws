#!/bin/sh
set -eu

test -f local/.env || { echo 'Create local/.env from local/.env.example first.' >&2; exit 1; }
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml up -d localstack postgres
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml run --rm catalog-bootstrap
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml up -d --wait trino
if k3d cluster list --no-headers | awk '{print $1}' | grep -qx qt-data; then
    k3d cluster start qt-data
else
    k3d cluster create qt-data --servers 1 --agents 1 --network qt-data --wait
fi
k3d kubeconfig merge qt-data --kubeconfig-merge-default --kubeconfig-switch-context
kubectl --context k3d-qt-data get nodes
./scripts/health.sh
TRINO_ENDPOINT=${TRINO_ENDPOINT:-http://host.k3d.internal:8081} ./scripts/deploy_airflow.sh
