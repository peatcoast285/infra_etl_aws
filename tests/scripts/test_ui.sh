#!/bin/sh
# Live regression check: requires a running full profile; briefly closes its UIs.
set -eu
cd "$(dirname "$0")/../.."
trap 'sh scripts/ui.sh up full >/dev/null' 0

sh scripts/ui.sh up full >/dev/null
before=$(cksum local/.runtime/*.pid)
for name in airflow trino argocd grafana prometheus-management prometheus-data datahub; do
    pid=$(cat "local/.runtime/$name.pid")
    test "$(ps -p "$pid" -o pgid= | tr -d ' ')" = "$pid"
done
sh scripts/ui.sh up full >/dev/null
test "$(cksum local/.runtime/*.pid)" = "$before"
echo 'PASS detached startup and idempotent reuse'

supervisor=$(cat local/.runtime/airflow.pid)
child=$(cat local/.runtime/airflow.child.pid)
test "$(ps -p "$child" -o ppid= | tr -d ' ')" = "$supervisor"
kill -TERM "$child"
sh scripts/ui.sh up full >/dev/null
test "$(cat local/.runtime/airflow.pid)" = "$supervisor"
test "$(cat local/.runtime/airflow.child.pid)" != "$child"
echo 'PASS reconnect after forwarding process exit'

sh scripts/ui.sh down
for port in 8082 8081 8083 3000 9090 9091 9002; do
    if nc -z 127.0.0.1 "$port" >/dev/null 2>&1; then
        echo "FAIL port $port still open after shutdown" >&2
        exit 1
    fi
done
if sh scripts/ui.sh check full >/dev/null; then exit 1; fi
echo 'PASS shutdown releases all managed ports and health check detects closure'
sh scripts/ui.sh up full
trap - 0
