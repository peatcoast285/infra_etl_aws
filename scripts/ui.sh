#!/bin/sh
set -eu

ROOT=$(CDPATH= cd "$(dirname "$0")/.." && pwd -P)
SCRIPT=$ROOT/scripts/ui.sh
RUNTIME=$ROOT/local/.runtime

usage() { echo "Usage: $0 {up [full|core]|down|check [full|core]}" >&2; exit 2; }

profile=${2:-full}
case ${1:-} in
    up|check) case $profile in full|core) ;; *) usage ;; esac ;;
    down) ;;
    supervise) ;;
    *) usage ;;
esac

endpoint() {
    case $1 in
        airflow) echo 'k3d-qt-data airflow airflow-api-server 8082 8080 http://127.0.0.1:8082/' ;;
        trino) echo 'k3d-qt-data trino trino 8081 8080 http://127.0.0.1:8081/' ;;
        argocd) echo 'k3d-qt-management argocd argocd-server 8083 80 http://127.0.0.1:8083/' ;;
        grafana) echo 'k3d-qt-management monitoring observability-management-grafana 3000 80 http://127.0.0.1:3000/' ;;
        prometheus-management) echo 'k3d-qt-management monitoring observability-management-k-prometheus 9090 9090 http://127.0.0.1:9090/' ;;
        prometheus-data) echo 'k3d-qt-data monitoring observability-data-kube-pr-prometheus 9091 9090 http://127.0.0.1:9091/' ;;
        datahub) echo 'k3d-qt-data datahub datahub-datahub-frontend 9002 9002 http://127.0.0.1:9002/' ;;
    esac
}

owned_supervisor() {
    name=$1
    pid_file=$RUNTIME/$1.pid
    test -f "$pid_file" || return 1
    pid=$(cat "$pid_file")
    case $pid in ''|*[!0-9]*) return 1 ;; esac
    test "$pid" -gt 1 2>/dev/null || return 1
    command=$(ps -p "$pid" -o command= 2>/dev/null || true)
    set -- $(endpoint "$name")
    expected="sh $SCRIPT supervise $name $1 $2 $3 $4 $5"
    test "$command" = "$expected"
}

http_ready() {
    code=$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' --max-time 5 "$1" 2>/dev/null || true)
    case $code in 2??|3??) return 0 ;; *) return 1 ;; esac
}

forward_ready() {
    name=$1 port=$2
    owned_supervisor "$name" || return 1
    set -- $(endpoint "$name")
    child_file=$RUNTIME/$name.child.pid
    test -f "$child_file" || return 1
    child=$(cat "$child_file")
    case $child in ''|*[!0-9]*) return 1 ;; esac
    test "$child" -gt 1 2>/dev/null || return 1
    command=$(ps -p "$child" -o command= 2>/dev/null || true)
    test "$command" = "kubectl --context $1 -n $2 port-forward --address 127.0.0.1 service/$3 $4:$5" || return 1
    parent=$(ps -p "$child" -o ppid= | tr -d ' ')
    test "$parent" = "$pid" || return 1
    lsof -nP -a -p "$child" -iTCP:"$port" -sTCP:LISTEN -t >/dev/null 2>&1
}

stop_one() {
    name=$1
    pid_file=$RUNTIME/$name.pid
    if owned_supervisor "$name"; then
        pid=$(cat "$pid_file")
        kill -TERM "$pid" 2>/dev/null || true
        attempts=0
        while owned_supervisor "$name" && [ "$attempts" -lt 5 ]; do sleep 1; attempts=$((attempts + 1)); done
        if owned_supervisor "$name"; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    rm -f "$pid_file"
    rm -f "$RUNTIME/$name.child.pid"
}

supervise() {
    name=$2 context=$3 namespace=$4 service=$5 local_port=$6 remote_port=$7
    child=
    stop_child() {
        trap - TERM INT HUP
        if [ -n "$child" ]; then kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fi
        exit 0
    }
    trap stop_child TERM INT HUP
    while :; do
        kubectl --context "$context" -n "$namespace" port-forward --address 127.0.0.1 "service/$service" "$local_port:$remote_port" &
        child=$!
        echo "$child" >"$RUNTIME/$name.child.pid"
        wait "$child" || true
        child=
        rm -f "$RUNTIME/$name.child.pid"
        sleep 2
    done
}

case ${1:-} in
    supervise) supervise "$@" ;;
    down)
        mkdir -p "$RUNTIME"
        for name in airflow trino argocd grafana prometheus-management prometheus-data datahub; do stop_one "$name"; done
        ;;
    up)
        command -v kubectl >/dev/null 2>&1 || { echo 'kubectl is required for UI port forwards.' >&2; exit 1; }
        command -v curl >/dev/null 2>&1 || { echo 'curl is required for UI readiness checks.' >&2; exit 1; }
        command -v nc >/dev/null 2>&1 || { echo 'nc is required to check local port availability.' >&2; exit 1; }
        command -v lsof >/dev/null 2>&1 || { echo 'lsof is required to verify UI port ownership.' >&2; exit 1; }
        command -v python3 >/dev/null 2>&1 || { echo 'python3 is required to detach UI forwards.' >&2; exit 1; }
        mkdir -p "$RUNTIME"
        if [ "$profile" = core ]; then names=airflow; else names='airflow trino argocd grafana prometheus-management prometheus-data datahub'; fi
        started=
        cleanup_up() {
            status=$?
            trap - 0
            if [ "$status" -ne 0 ]; then for owned in $started; do stop_one "$owned"; done; fi
            exit "$status"
        }
        trap cleanup_up 0
        trap 'exit 130' INT
        trap 'exit 143' TERM HUP
        for name in $names; do
            set -- $(endpoint "$name")
            context=$1 namespace=$2 service=$3 local_port=$4 remote_port=$5 url=$6
            if ! owned_supervisor "$name"; then
                if nc -z 127.0.0.1 "$local_port" >/dev/null 2>&1; then
                    echo "Cannot start $name: 127.0.0.1:$local_port is already occupied by another process." >&2
                    exit 1
                fi
                python3 - "$SCRIPT" supervise "$name" "$context" "$namespace" "$service" "$local_port" "$remote_port" "$RUNTIME/$name.log" >"$RUNTIME/$name.pid" <<'PY'
import subprocess
import sys

with open(sys.argv[-1], "w") as log:
    process = subprocess.Popen(
        ["sh", *sys.argv[1:-1]], stdin=subprocess.DEVNULL,
        stdout=log, stderr=subprocess.STDOUT, start_new_session=True,
    )
print(process.pid)
PY
                started="$started $name"
            fi
        done
        for name in $names; do
            set -- $(endpoint "$name")
            local_port=$4 url=$6
            ready=no
            attempt=0
            while [ "$attempt" -lt 60 ]; do
                if forward_ready "$name" "$local_port" && http_ready "$url"; then ready=yes; break; fi
                sleep 1
                attempt=$((attempt + 1))
            done
            if [ "$ready" != yes ]; then
                echo "UI not ready at $url; see $RUNTIME/$name.log and confirm its Kubernetes service is available." >&2
                exit 1
            fi
            echo "$name ready: $url"
        done
        sh "$SCRIPT" check "$profile"
        trap - 0 INT TERM HUP
        ;;
    check)
        command -v curl >/dev/null 2>&1 || { echo 'curl is required for UI checks.' >&2; exit 1; }
        command -v nc >/dev/null 2>&1 || { echo 'nc is required for the PostgreSQL TCP check.' >&2; exit 1; }
        command -v lsof >/dev/null 2>&1 || { echo 'lsof is required to verify UI port ownership.' >&2; exit 1; }
        failed=0
        if [ "$profile" = full ]; then names='airflow trino argocd grafana prometheus-management prometheus-data datahub'; else names=airflow; fi
        for name in $names; do
            set -- $(endpoint "$name")
            url=$6
            if forward_ready "$name" "$4" && http_ready "$url"; then echo "OK $url"; else echo "FAIL $url"; failed=1; fi
        done
        if [ "$profile" = core ]; then
            if http_ready http://127.0.0.1:8081/v1/info; then echo 'OK http://127.0.0.1:8081/v1/info'; else echo 'FAIL http://127.0.0.1:8081/v1/info'; failed=1; fi
        fi
        url=http://127.0.0.1:4566/_localstack/health
        if http_ready "$url"; then echo "OK $url"; else echo "FAIL $url"; failed=1; fi
        if nc -z 127.0.0.1 5433 >/dev/null 2>&1; then echo 'OK PostgreSQL TCP 127.0.0.1:5433'; else echo 'FAIL PostgreSQL TCP 127.0.0.1:5433'; failed=1; fi
        exit "$failed"
        ;;
esac
