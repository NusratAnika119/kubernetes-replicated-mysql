#!/usr/bin/env bash
# Builds the whole lab from zero: kind cluster, replicated MySQL, task app,
# monitoring, logging and backup. Safe to run again: every step checks or updates.
#
#   ./scripts/up.sh          (or: make up)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CLUSTER="mysql-lab"
APP_IMAGE="taskapp:0.2"
VELERO_IMAGE="velero/velero:v1.19.0"
VELERO_PLUGIN="velero/velero-plugin-for-aws:v1.15.0"
S3_URL="http://s3.backup.svc:8333"

step() { printf '\n\033[1m==> [%3ss] %s\033[0m\n' "$SECONDS" "$1"; }
fail() { printf '\033[31mERROR: %s\033[0m\n' "$1" >&2; exit 1; }

# ---------------------------------------------------------------- 0. checks
step "Checking tools"
for tool in docker kind kubectl helm velero openssl; do
  command -v "$tool" >/dev/null || fail "$tool is not installed (see README: Requirements)"
done
docker info >/dev/null 2>&1 || fail "Docker is not running. Start Docker Desktop first."

# ---------------------------------------------------------------- 1. secrets file
if [[ ! -f .env ]]; then
  step "Creating .env with new random passwords (kept out of Git)"
  cat > .env << ENV
MYSQL_ROOT_PASSWORD=$(openssl rand -hex 12)
MYSQL_REPL_PASSWORD=$(openssl rand -hex 12)
MYSQL_DATABASE=taskdb
MYSQL_USER=taskapp
MYSQL_PASSWORD=$(openssl rand -hex 12)
MYSQL_EXPORTER_PASSWORD=$(openssl rand -hex 12)
GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 8)
MINIO_ROOT_USER=backupadmin
MINIO_ROOT_PASSWORD=$(openssl rand -hex 16)
ENV
fi
set -a; source .env; set +a

# ---------------------------------------------------------------- 2. cluster
step "Kind cluster '$CLUSTER' (1 control plane + 3 workers)"
if ! kind get clusters 2>/dev/null | grep -x "$CLUSTER" >/dev/null; then
  kind create cluster --config kind-config.yaml
fi
kubectl config use-context "kind-$CLUSTER" >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=180s

# ---------------------------------------------------------------- 3. namespaces + secrets
step "Namespaces and Kubernetes Secrets"
kubectl apply -f k8s/00-namespace.yaml -f backup/00-namespace.yaml

apply_secret() { kubectl create secret generic "$@" --dry-run=client -o yaml | kubectl apply -f -; }

apply_secret mysql-secret -n taskapp \
  --from-literal=MYSQL_ROOT_PASSWORD="$MYSQL_ROOT_PASSWORD" \
  --from-literal=MYSQL_REPL_PASSWORD="$MYSQL_REPL_PASSWORD" \
  --from-literal=MYSQL_DATABASE="$MYSQL_DATABASE" \
  --from-literal=MYSQL_USER="$MYSQL_USER" \
  --from-literal=MYSQL_PASSWORD="$MYSQL_PASSWORD" \
  --from-literal=MYSQL_EXPORTER_PASSWORD="$MYSQL_EXPORTER_PASSWORD"

apply_secret mysql-backup-s3 -n taskapp \
  --from-literal=AWS_ACCESS_KEY_ID="$MINIO_ROOT_USER" \
  --from-literal=AWS_SECRET_ACCESS_KEY="$MINIO_ROOT_PASSWORD"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf '{"identities":[{"name":"admin","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin","Read","Write","List","Tagging"]}]}\n' \
  "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" > "$tmp/s3.json"
apply_secret s3-credentials -n backup \
  --from-literal=AWS_ACCESS_KEY_ID="$MINIO_ROOT_USER" \
  --from-literal=AWS_SECRET_ACCESS_KEY="$MINIO_ROOT_PASSWORD" \
  --from-file=s3.json="$tmp/s3.json"

# ---------------------------------------------------------------- 4. app image
step "Building the app image $APP_IMAGE and loading it into kind"
docker build -q -t "$APP_IMAGE" ./app
kind load docker-image "$APP_IMAGE" --name "$CLUSTER"

# ---------------------------------------------------------------- 5. MySQL + app
step "Replicated MySQL and the task app"
kubectl apply -f k8s/
kubectl rollout status statefulset/mysql -n taskapp --timeout=10m
kubectl rollout status deployment/taskapp -n taskapp --timeout=5m

# ---------------------------------------------------------------- 6. monitoring
step "Monitoring: Prometheus + Grafana"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  -n monitoring --create-namespace \
  -f monitoring/kube-prometheus-stack-values.yaml \
  --set grafana.adminPassword="$GRAFANA_ADMIN_PASSWORD" \
  --wait --timeout 10m
kubectl apply -f monitoring/mysql-podmonitor.yaml -f monitoring/grafana-dashboard-taskapp.yaml

# ---------------------------------------------------------------- 7. logging
step "Logging: Loki + Alloy"
helm upgrade --install loki grafana/loki -n logging --create-namespace \
  -f logging/loki-values.yaml --wait --timeout 10m
helm upgrade --install alloy grafana/alloy -n logging \
  -f logging/alloy-values.yaml --wait --timeout 5m

# ---------------------------------------------------------------- 8. backup
step "Backup: S3 storage, buckets and nightly mysqldump"
kubectl apply -f backup/
kubectl rollout status deployment/s3 -n backup --timeout=5m
kubectl wait --for=condition=complete job/s3-buckets -n backup --timeout=5m

step "Backup: Velero"
if ! kubectl get deployment velero -n velero >/dev/null 2>&1; then
  printf '[default]\naws_access_key_id=%s\naws_secret_access_key=%s\n' \
    "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" > "$tmp/credentials-velero"
  velero install \
    --provider aws \
    --image "$VELERO_IMAGE" \
    --plugins "$VELERO_PLUGIN" \
    --bucket velero \
    --secret-file "$tmp/credentials-velero" \
    --use-volume-snapshots=false \
    --backup-location-config "region=us-east-1,s3ForcePathStyle=true,s3Url=$S3_URL,checksumAlgorithm=" \
    --wait
fi
if ! velero schedule get taskapp-daily >/dev/null 2>&1; then
  velero schedule create taskapp-daily \
    --schedule="30 2 * * *" \
    --include-namespaces taskapp \
    --exclude-resources jobs,persistentvolumeclaims,persistentvolumes \
    --ttl 168h
fi

# ---------------------------------------------------------------- 9. test
step "Smoke test"
"$ROOT/scripts/smoke-test.sh"

printf '\n\033[32mDone in %s seconds (%dm %ds).\033[0m\n' "$SECONDS" $((SECONDS/60)) $((SECONDS%60))
cat << INFO

Open the app:      kubectl port-forward -n taskapp svc/taskapp 8080:80              -> http://localhost:8080
Open Grafana:      kubectl port-forward -n monitoring svc/monitoring-grafana 3000:80 -> http://localhost:3000 (admin / see .env)
Open Prometheus:   kubectl port-forward -n monitoring svc/monitoring-kube-prometheus-prometheus 9090:9090
INFO
