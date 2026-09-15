#!/bin/sh
set -eu

printf '%s\n' 'This deletes k3d cluster qt-data and volumes qt-data-platform_localstack-data and qt-data-platform_postgres-data.'
printf 'Type RESET qt-data to continue: '
read -r confirmation
test "$confirmation" = 'RESET qt-data' || { echo 'Reset cancelled.'; exit 1; }
k3d cluster delete qt-data
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml down -v
