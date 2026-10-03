#!/bin/sh
set -eu

printf '%s\n' 'This deletes k3d clusters qt-data and qt-management plus volumes qt-data-platform_localstack-data and qt-data-platform_postgres-data.'
printf 'Type RESET qt-data to continue: '
read -r confirmation
test "$confirmation" = 'RESET qt-data' || { echo 'Reset cancelled.'; exit 1; }
sh ./scripts/ui.sh down
k3d cluster delete qt-data
k3d cluster delete qt-management 2>/dev/null || true
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml --profile full down -v
