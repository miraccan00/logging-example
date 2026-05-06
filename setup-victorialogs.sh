#!/usr/bin/env bash
# setup-victorialogs.sh — POC: Fluent Bit → Fluentd → VictoriaLogs
#
# Önkoşullar:
#   - kind cluster (central-logging) çalışıyor olmalı
#   - kubectl context: kind-central-logging
#   - kind, kubectl, helm, docker yüklü
#
# Kullanım:
#   chmod +x setup-victorialogs.sh
#   ./setup-victorialogs.sh
#
# Env override:
#   STORAGE_CLASS=longhorn ./setup-victorialogs.sh   # Linux için
#   CLUSTER_NAME=other-cluster ./setup-victorialogs.sh

set -euo pipefail

# ─── Platform tespiti ─────────────────────────────────────────────────────────
IS_WINDOWS=false
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=true ;;
esac
np() {
  if $IS_WINDOWS && command -v cygpath &>/dev/null; then
    cygpath -w "$1"
  else
    echo "$1"
  fi
}
kube_apply() { kubectl apply -f "$(np "$1")"; }

# ─── Renkler ──────────────────────────────────────────────────────────────────
GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'
BOLD='\033[1m'; RESET='\033[0m'
log()  { echo -e "${BOLD}${BLUE}[•]${RESET} $*"; }
ok()   { echo -e "${GREEN}[✓]${RESET} $*"; }
warn() { echo -e "${YELLOW}[!]${RESET} $*"; }
step() {
  echo -e "\n${BOLD}${CYAN}══════════════════════════════════════${RESET}"
  echo -e "${BOLD}${CYAN}  $*${RESET}"
  echo -e "${BOLD}${CYAN}══════════════════════════════════════${RESET}"
}

# ─── Yapılandırma ─────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S_DIR="$SCRIPT_DIR/k8s"
APP_DIR="$SCRIPT_DIR/cmd/log-generator"
CLUSTER_NAME="${CLUSTER_NAME:-central-logging}"
STORAGE_CLASS="${STORAGE_CLASS:-standard}"

# ─── Önkoşul kontrolü ─────────────────────────────────────────────────────────
step "Önkoşul Kontrolü"
for cmd in kind kubectl helm docker; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "[✗] $cmd bulunamadı" >&2
    exit 1
  fi
done
ok "Tüm araçlar mevcut"

CTX=$(kubectl config current-context)
log "Aktif context: $CTX"
if [[ "$CTX" != "kind-${CLUSTER_NAME}" ]]; then
  warn "Beklenen context: kind-${CLUSTER_NAME}"
  read -rp "Yine de devam? [y/N]: " _yn
  [[ "${_yn,,}" == "y" ]] || exit 0
fi

# ─── 1) Logging namespace ─────────────────────────────────────────────────────
step "1/5 — Logging Namespace"
kube_apply "$K8S_DIR/fluent-bit/namespace.yaml"
ok "logging namespace hazır"

# ─── 2) VictoriaLogs ──────────────────────────────────────────────────────────
step "2/5 — VictoriaLogs (single-node)"
manifest_tmp=$(mktemp --suffix=.yaml)
sed "s/STORAGE_CLASS_PLACEHOLDER/$STORAGE_CLASS/g" \
  "$K8S_DIR/victoria-logs/victoria-logs.yaml" > "$manifest_tmp"
kubectl apply -f "$(np "$manifest_tmp")"
rm -f "$manifest_tmp"
log "Rollout bekleniyor..."
kubectl -n logging rollout status deployment/victoria-logs --timeout=180s
ok "VictoriaLogs çalışıyor"

# ─── 3) Fluentd Aggregator ────────────────────────────────────────────────────
step "3/5 — Fluentd Aggregator"
kube_apply "$K8S_DIR/fluentd/fluentd-config.yaml"
kube_apply "$K8S_DIR/fluentd/fluentd-deployment.yaml"
log "Rollout bekleniyor..."
kubectl -n logging rollout status deployment/fluentd --timeout=120s
ok "Fluentd çalışıyor"

# ─── 4) Fluent Bit DaemonSet ──────────────────────────────────────────────────
step "4/5 — Fluent Bit DaemonSet"
helm repo add fluent https://fluent.github.io/helm-charts 2>/dev/null || true
helm repo update >/dev/null

helm upgrade --install fluent-bit fluent/fluent-bit -n logging \
  -f "$(np "$K8S_DIR/fluent-bit/fluent-bit-values.yaml")" \
  --wait --timeout=120s
ok "Fluent Bit çalışıyor"

# ─── 5) Demo Log Generator ────────────────────────────────────────────────────
step "5/5 — Demo Log Generator"
log "Docker imajı build ediliyor..."
docker build -t log-generator:local "$(np "$APP_DIR")"

log "İmaj kind'a yükleniyor..."
kind load docker-image log-generator:local --name "$CLUSTER_NAME"

kube_apply "$K8S_DIR/demo-app/namespace.yaml"
kube_apply "$K8S_DIR/demo-app/deployment.yaml"
log "Rollout bekleniyor..."
kubectl -n demo rollout status deployment/log-generator --timeout=120s
ok "Demo log-generator çalışıyor"

# ─── Özet ─────────────────────────────────────────────────────────────────────
step "POC Hazır!"
cat <<'EOF'

VictoriaLogs UI:
  kubectl -n logging port-forward svc/victoria-logs 9428:9428
  Tarayıcı: http://localhost:9428/select/vmui

Örnek LogsQL sorguları (UI'dan):
  kubernetes.namespace_name:demo
  kubernetes.namespace_name:demo level:error
  _time:5m kubernetes.container_name:log-generator

Manuel log üretme (port-forward ayrı terminal):
  kubectl -n demo port-forward svc/log-generator 8080:80
  curl 'http://localhost:8080/log?level=info&msg=hello'
  curl 'http://localhost:8080/log?level=error&msg=oops'

Pipeline kontrolü:
  kubectl -n demo    logs deploy/log-generator --tail=10
  kubectl -n logging logs ds/fluent-bit         --tail=20
  kubectl -n logging logs deploy/fluentd        --tail=20
  kubectl -n logging logs deploy/victoria-logs  --tail=20

Direkt VL'e curl ile sorgu (port-forward sonrası):
  curl -G 'http://localhost:9428/select/logsql/query' \
    --data-urlencode 'query=kubernetes.namespace_name:demo' \
    --data-urlencode 'limit=10'

EOF
