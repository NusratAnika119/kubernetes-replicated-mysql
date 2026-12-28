#!/usr/bin/env bash
# Checks that every part of the lab works. Exit code 0 = all checks passed.
#
#   ./scripts/smoke-test.sh   (or: make test)
set -uo pipefail

passed=0; failed=0
ok()  { printf '  \033[32mPASS\033[0m  %s\n' "$1"; passed=$((passed+1)); }
bad() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; failed=$((failed+1)); }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }

# Retry a check for up to $1 seconds (some things need a moment after deploy)
retry() { local secs="$1"; shift; local end=$((SECONDS+secs)); until "$@"; do (( SECONDS >= end )) && return 1; sleep 5; done; }

mysql_q() { kubectl exec -n taskapp "$1" -c mysql -- bash -c "mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -N -e \"$2\"" 2>/dev/null; }
prom()    { kubectl get --raw "/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1/query?query=$1" 2>/dev/null; }

# Both replication threads (receiver and applier) must be ON
replica_ok() {
  local on
  on=$(mysql_q "$1" "SELECT COUNT(*) FROM performance_schema.replication_connection_status c JOIN performance_schema.replication_applier_status a USING (CHANNEL_NAME) WHERE c.SERVICE_STATE='ON' AND a.SERVICE_STATE='ON'")
  [[ "$on" == "1" ]]
}
app_roundtrip() {
  kubectl run "smoke-$RANDOM" -n taskapp --rm -i --restart=Never --quiet --image=curlimages/curl -- \
    sh -c 'curl -sf -X POST -H Content-Type:application/json -d "{\"title\":\"smoke-test\"}" http://taskapp/api/tasks >/dev/null && sleep 1 && curl -sf http://taskapp/api/tasks' \
    | grep '"smoke-test"' >/dev/null
}
three_mysql_up() { prom 'sum(mysql_up)' | grep '"3"\]' >/dev/null; }
loki_ready()     { kubectl get --raw "/api/v1/namespaces/logging/services/loki:3100/proxy/ready" 2>/dev/null | grep ready >/dev/null; }
velero_ok()      { velero backup-location get 2>/dev/null | grep Available >/dev/null; }

echo "Smoke test"
check "3 MySQL pods ready"                  kubectl wait --for=condition=Ready pod -l app=mysql -n taskapp --timeout=10s
check "2 app pods ready"                    kubectl wait --for=condition=Ready pod -l app=taskapp -n taskapp --timeout=10s
check "mysql-1 replicating from mysql-0"    replica_ok mysql-1
check "mysql-2 replicating from mysql-0"    replica_ok mysql-2
check "app writes and reads a task"         app_roundtrip
check "Prometheus sees 3 MySQL exporters"   retry 90 three_mysql_up
check "Loki is ready"                       retry 60 loki_ready
check "Velero backup location available"    retry 60 velero_ok
check "Nightly mysqldump CronJob exists"    kubectl get cronjob mysql-backup -n taskapp
check "Velero daily schedule exists"        velero schedule get taskapp-daily

# Clean up the test row so it does not pile up
mysql_q mysql-0 "DELETE FROM taskdb.tasks WHERE title='smoke-test'" >/dev/null || true

echo "  $passed passed, $failed failed"
(( failed == 0 ))
