#!/bin/sh
set -eu

sh ./scripts/ui.sh down
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml --profile full down
k3d cluster stop qt-data
if k3d cluster list --no-headers | awk '{print $1}' | grep -qx qt-management; then
    k3d cluster stop qt-management
fi
