#!/bin/sh
set -eu

test -f docs/platform-contract.md
test -f local/.env.example
grep -qi 'sha256' docs/platform-contract.md
docker compose -p qt-data-platform -f local/compose.yaml config --no-interpolate >/dev/null
