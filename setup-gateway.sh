#!/usr/bin/env bash
# setup-gateway.sh — Traefik + Gateway API + VictoriaLogs HTTPRoute
#
# setup-victorialogs.sh çalıştırıldıktan SONRA çalıştırın.
#
# Sonuç:
#   http://victorialogs.local/insert/jsonline  — log ingestion (Vagrant Fluent Bit)
#   http://victorialogs.local/select/vmui      — VictoriaLogs UI
#   http://graylog.local                        — Graylog (full stack kurulduysa)
#
# Host /etc/hosts'a eklenecekler:
#   127.0.0.1  victorialogs.local   (Windows: C:\Windows\System32\drivers\etc\hosts)
#   127.0.0.1  graylog.local
#
# Vagrant VM /etc/hosts (provision script otomatik ekler):
#   10.10.1.1  victorialogs.local

set -euo pipefail

IS_WINDOWS=false
case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=true ;; esac
np() { $IS_WINDOWS && command -v cygpath &>/dev/null && cygpath -w "$1" || echo "$1"; }
kube_apply() { kubectl apply -f "$(np "$1")"; }

GREEN='\033[0;32m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
log()  { echo -e "${BOLD}${BLUE}[•]${RESET} $*"; }
ok()   { echo -e "${GREEN}[✓]${RESET} $*"; }
step() { echo -e "\n${BOLD}${CYAN}══ $* ══${RESET}"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S_DIR="$SCRIPT_DIR/k8s"

# ─── 1. Gateway API CRD'leri ──────────────────────────────────────────────────
step "1/4 — Gateway API CRD'leri"
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.0/standard-install.yaml
log "CRD'ler hazır olana kadar bekleniyor..."
kubectl wait --for=condition=Established crd/gateways.gateway.networking.k8s.io --timeout=60s
ok "Gateway API CRD'leri kuruldu"

# ─── 2. Traefik ───────────────────────────────────────────────────────────────
step "2/4 — Traefik (Gateway API provider)"
kube_apply "$K8S_DIR/gateway/namespace.yaml"

helm repo add traefik https://traefik.github.io/charts 2>/dev/null || true
helm repo update >/dev/null

helm upgrade --install traefik traefik/traefik \
  -n gateway \
  -f "$(np "$K8S_DIR/gateway/traefik-values.yaml")" \
  --wait --timeout=120s
ok "Traefik çalışıyor"

# ─── 3. Gateway objesi ────────────────────────────────────────────────────────
step "3/4 — Central Gateway (*.local)"
kube_apply "$K8S_DIR/gateway/gateway.yaml"
log "Gateway hazır olana kadar bekleniyor..."
kubectl wait -n gateway gateway/central-gateway \
  --for=condition=Programmed --timeout=60s 2>/dev/null || true
ok "Gateway hazır"

# ─── 4. VictoriaLogs HTTPRoute ────────────────────────────────────────────────
step "4/4 — VictoriaLogs HTTPRoute (victorialogs.local)"
kube_apply "$K8S_DIR/victoria-logs/victoria-logs-httproute.yaml"
ok "HTTPRoute apply edildi"

# ─── Özet ─────────────────────────────────────────────────────────────────────
step "Kurulum Tamamlandı"
cat <<'EOF'

Erişim URL'leri:
  http://victorialogs.local/select/vmui   — VictoriaLogs UI
  http://victorialogs.local/health        — health check

Host /etc/hosts'a ekleyin (bir kez):
  Windows:  C:\Windows\System32\drivers\etc\hosts
  Linux/Mac: /etc/hosts

  127.0.0.1  victorialogs.local

Vagrant VM /etc/hosts (vagrant provision otomatik ekler):
  10.10.1.1  victorialogs.local

Doğrulama:
  curl http://victorialogs.local/health
  curl -s "http://victorialogs.local/select/logsql/query?query=*&limit=3"

EOF
