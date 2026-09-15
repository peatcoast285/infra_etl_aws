#!/bin/sh
set -eu

docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml down
k3d cluster stop qt-data
