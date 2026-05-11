#!/usr/bin/env bash
# init.sh — central-logging stack'ini sıfırdan ayağa kaldırır.
#
# Kullanım:
#   chmod +x init.sh && ./init.sh
#
# Önkoşullar: kind, kubectl, helm, docker, openssl
# Platform: Windows (Docker Desktop + Git Bash), Linux, macOS

set -euo pipefail

# ─── Platform tespiti ─────────────────────────────────────────────────────────
# Git Bash / MSYS2 altında kubectl, helm, kind, docker Windows binary'leridir.
# Bunlar POSIX path'i (/c/Users/...) anlamaz — cygpath ile çevrilmeli.
IS_WINDOWS=false
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=true ;;
esac

# Windows binary'lerine verilecek her dosya/klasör path'ini dönüştür.
np() {
  if $IS_WINDOWS && command -v cygpath &>/dev/null; then
    cygpath -w "$1"
  else
    echo "$1"
  fi
}

# kubectl apply -f <path> — path dönüşümü dahil
kube_apply() { kubectl apply -f "$(np "$1")"; }

# ─── Renkler ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

log()  { echo -e "${BOLD}${BLUE}[•]${RESET} $*"; }
ok()   { echo -e "${GREEN}[✓]${RESET} $*"; }
warn() { echo -e "${YELLOW}[!]${RESET} $*"; }
err()  { echo -e "${RED}[✗]${RESET} $*" >&2; }
step() {
  echo -e "\n${BOLD}${CYAN}══════════════════════════════════════${RESET}"
  echo -e "${BOLD}${CYAN}  $*${RESET}"
  echo -e "${BOLD}${CYAN}══════════════════════════════════════${RESET}"
}

# ─── Önkoşul kontrolleri ──────────────────────────────────────────────────────
check_prereqs() {
  step "Önkoşul Kontrolü"
  local missing=()
  for cmd in kind kubectl helm docker openssl; do
    if command -v "$cmd" &>/dev/null; then
      ok "$cmd bulundu"
    else
      err "$cmd bulunamadı"
      missing+=("$cmd")
    fi
  done

  # sha256sum (Linux/Windows Git Bash) veya shasum (macOS)
  SHA256_CMD=""
  if command -v sha256sum &>/dev/null; then
    SHA256_CMD="sha256sum"
    ok "sha256sum bulundu"
  elif command -v shasum &>/dev/null; then
    SHA256_CMD="shasum -a 256"
    ok "shasum bulundu (macOS modu)"
  else
    missing+=("sha256sum / shasum")
  fi

  if [[ ${#missing[@]} -gt 0 ]]; then
    err "Eksik araçlar: ${missing[*]}"
    exit 1
  fi
}

# ─── Bekleme fonksiyonları ────────────────────────────────────────────────────
wait_rollout() {
  local ns="$1" type="$2" name="$3" timeout="${4:-600}"
  log "Rollout bekleniyor: $type/$name ($ns, max ${timeout}s)..."
  # Pod durumunu göster, sonra rollout status'ı bekle
  kubectl -n "$ns" get pods -l "app.kubernetes.io/instance=$name" 2>/dev/null || true
  kubectl -n "$ns" rollout status "$type/$name" --timeout="${timeout}s"
  ok "$type/$name hazır"
}

# Bir release'in tüm pod'ları Ready mi kontrol eder
# app.kubernetes.io/instance=<release> standart Helm label'ı kullanılır
release_pods_ready() {
  local release="$1" ns="$2"
  local total ready
  total=$(kubectl -n "$ns" get pods -l "app.kubernetes.io/instance=$release" \
    --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [[ "${total:-0}" -eq 0 ]]; then
    return 1
  fi
  ready=$(kubectl -n "$ns" get pods -l "app.kubernetes.io/instance=$release" \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
    2>/dev/null | grep -c "^True" || true)
  [[ "${ready:-0}" -eq "${total:-0}" && "${total:-0}" -gt 0 ]]
}

# Helm release'in mevcut chart versiyonunu döner (örn: traefik-39.0.8)
release_chart_version() {
  local release="$1" ns="$2"
  helm list -n "$ns" -o json 2>/dev/null \
    | grep -o "\"name\":\"$release\"[^}]*\"chart\":\"[^\"]*\"" \
    | grep -o '"chart":"[^"]*"' \
    | cut -d'"' -f4 || true
}

# Akıllı install/upgrade:
#   - failed/pending-upgrade   → rollback son sağlıklı revisyona; yoksa uninstall+reinstall
#   - pending-install          → uninstall + reinstall
#   - deployed + tüm pod ready → atlanır (FORCE_UPGRADE=1 ile zorlanabilir)
#   - deployed + pod sorunlu   → upgrade dene
#   - release yok              → install
helm_install_or_upgrade() {
  local release="$1" chart="$2" ns="$3"; shift 3
  local status
  status=$(helm status "$release" -n "$ns" 2>/dev/null \
    | grep -i "^STATUS:" | awk '{print $2}' || true)

  case "$status" in
    failed|pending-upgrade|pending-rollback)
      warn "$release '$status' durumda — rollback deneniyor..."
      if helm rollback "$release" -n "$ns" --wait --timeout 90s 2>&1 \
         | tee /tmp/.helm-rollback.log | grep -q "successfully\|Rollback was a success"; then
        ok "Rollback başarılı; release son sağlıklı revisyona döndü"
        # k8s'in başarısız RS'i scale-down etmesi için kısa bekleme
        local waited=0
        while [[ $waited -lt 30 ]]; do
          release_pods_ready "$release" "$ns" && break
          sleep 3; waited=$((waited + 3))
        done
        rm -f /tmp/.helm-rollback.log
        status="deployed"
      else
        warn "Rollback yapılamadı — uninstall + reinstall"
        cat /tmp/.helm-rollback.log 2>/dev/null | tail -5
        rm -f /tmp/.helm-rollback.log
        helm uninstall "$release" -n "$ns" 2>/dev/null || true
        sleep 5
        helm install "$release" "$chart" -n "$ns" "$@"
        return $?
      fi
      ;;
    pending-install)
      warn "$release pending-install — uninstall + reinstall"
      helm uninstall "$release" -n "$ns" 2>/dev/null || true
      sleep 3
      helm install "$release" "$chart" -n "$ns" "$@"
      return $?
      ;;
  esac

  if [[ "$status" == "deployed" ]]; then
    if release_pods_ready "$release" "$ns"; then
      if [[ "${FORCE_UPGRADE:-0}" == "1" ]]; then
        warn "$release sağlıklı ama FORCE_UPGRADE=1 — upgrade ediliyor..."
        helm upgrade "$release" "$chart" -n "$ns" "$@"
      else
        ok "$release zaten kurulu ve sağlıklı ($(release_chart_version "$release" "$ns")) — atlanıyor"
        log "  Force etmek için: FORCE_UPGRADE=1 ./init.sh"
      fi
    else
      warn "$release deployed ama tüm pod'lar Ready değil — upgrade ile düzeltiliyor..."
      helm upgrade "$release" "$chart" -n "$ns" "$@"
    fi
    return 0
  fi

  # Release yok
  helm install "$release" "$chart" -n "$ns" "$@"
}

# ─── Yapılandırma ─────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_NAME="central-logging"
K8S_DIR="$SCRIPT_DIR/k8s"
APP_DIR="$SCRIPT_DIR/cookiecutter-fiber-test-app"
STORAGE_CLASS="standard"   # default; gather_inputs değiştirebilir

# patch_storage_class tarafından set edilecek geçici dosyalar
MONGO_VALUES=""
OPENSEARCH_VALUES=""
GRAYLOG_VALUES=""

# ─── Kullanıcı girişleri ──────────────────────────────────────────────────────
gather_inputs() {
  step "Yapılandırma"

  echo ""
  if $IS_WINDOWS; then
    warn "Windows + Docker Desktop tespit edildi."
    warn "Longhorn Linux kernel gerektirir → Storage class otomatik 'standard' seçildi."
    STORAGE_CLASS="standard"
  else
    echo "  1) longhorn  — production (Linux, kind worker'da open-iscsi gerekli)"
    echo "  2) standard  — local-path provisioner (Mac/WSL2 için önerilen)"
    read -rp "Storage seçimi [1/2, default=2]: " _sc
    [[ "${_sc:-2}" == "1" ]] && STORAGE_CLASS="longhorn" || STORAGE_CLASS="standard"
  fi
  ok "Storage class: $STORAGE_CLASS"

  echo ""
  echo -e "${BOLD}Graylog admin şifresi${RESET} (boş = 'Admin1234!'):"
  read -rsp "Şifre: " GRAYLOG_ROOT_PASSWORD; echo ""
  GRAYLOG_ROOT_PASSWORD="${GRAYLOG_ROOT_PASSWORD:-Admin1234!}"

  echo ""
  warn "OpenSearch şifresi (≥1 büyük, ≥1 küçük, ≥1 rakam, ≥1 özel karakter):"
  read -rsp "Şifre (boş = 'Admin@1234!'): " OPENSEARCH_PASSWORD; echo ""
  OPENSEARCH_PASSWORD="${OPENSEARCH_PASSWORD:-Admin@1234!}"

  FIBER_IMAGE="miraccan/hellofiber:latest"

  echo ""
  echo "  Storage class  : $STORAGE_CLASS"
  echo "  Fiber image    : $FIBER_IMAGE"
  echo ""
  read -rp "Devam? [y/N]: " _yn
  [[ "${_yn,,}" == "y" ]] || { warn "İptal."; exit 0; }
}

# ─── Şifre üretimi ────────────────────────────────────────────────────────────
# İdempotent: k8s'de secret zaten varsa mevcut değerleri kullan.
# Sıfırdan başlamak için: kubectl -n graylog delete secret mongodb-credentials graylog-secrets
generate_secrets() {
  step "Şifre Üretimi"

  GRAYLOG_ROOT_SHA256=$(echo -n "$GRAYLOG_ROOT_PASSWORD" | $SHA256_CMD | cut -d' ' -f1)

  # k8s'de mongodb-credentials secret'ı varsa şifreleri oradan al — MongoDB'yi kırma
  if kubectl -n graylog get secret mongodb-credentials &>/dev/null 2>&1; then
    ok "mongodb-credentials secret mevcut — mevcut şifreler korunuyor"
    MONGODB_ROOT_PASSWORD=$(kubectl -n graylog get secret mongodb-credentials \
      -o jsonpath='{.data.mongodb-root-password}' | base64 -d)
    MONGODB_GRAYLOG_PASSWORD=$(kubectl -n graylog get secret mongodb-credentials \
      -o jsonpath='{.data.mongodb-passwords}' | base64 -d)
    MONGODB_REPLICA_KEY=$(kubectl -n graylog get secret mongodb-credentials \
      -o jsonpath='{.data.mongodb-replica-set-key}' | base64 -d)
  else
    log "Yeni MongoDB şifreleri üretiliyor..."
    # +, /, = → URI'de encoding gerektiren karakterler; çıkar
    MONGODB_ROOT_PASSWORD=$(openssl rand -base64 24 | tr -d '\n=/+')
    MONGODB_GRAYLOG_PASSWORD=$(openssl rand -base64 24 | tr -d '\n=/+')
    MONGODB_REPLICA_KEY=$(openssl rand -base64 32 | tr -d '\n=/+')
  fi

  # graylog-secrets varsa password_secret'ı oradan al
  if kubectl -n graylog get secret graylog-secrets &>/dev/null 2>&1; then
    ok "graylog-secrets secret mevcut — mevcut password_secret korunuyor"
    GRAYLOG_PASSWORD_SECRET=$(kubectl -n graylog get secret graylog-secrets \
      -o jsonpath='{.data.password_secret}' | base64 -d)
  else
    log "Yeni Graylog password_secret üretiliyor..."
    GRAYLOG_PASSWORD_SECRET=$(openssl rand -base64 32 | tr -d '\n=+/')
  fi

  # Referans dosyası — git commit etme!
  cat > "$SCRIPT_DIR/.secrets.env" <<EOF
# Otomatik üretildi — $(date)
# BU DOSYAYI GIT'E COMMIT ETME!
GRAYLOG_ROOT_PASSWORD="${GRAYLOG_ROOT_PASSWORD}"
GRAYLOG_ROOT_SHA256="${GRAYLOG_ROOT_SHA256}"
GRAYLOG_PASSWORD_SECRET="${GRAYLOG_PASSWORD_SECRET}"
MONGODB_ROOT_PASSWORD="${MONGODB_ROOT_PASSWORD}"
MONGODB_GRAYLOG_PASSWORD="${MONGODB_GRAYLOG_PASSWORD}"
MONGODB_REPLICA_KEY="${MONGODB_REPLICA_KEY}"
OPENSEARCH_PASSWORD="${OPENSEARCH_PASSWORD}"
EOF
  chmod 600 "$SCRIPT_DIR/.secrets.env"
  warn "Şifreler .secrets.env dosyasına kaydedildi — commit etme!"

  grep -qxF '.secrets.env' "$SCRIPT_DIR/.gitignore" 2>/dev/null \
    || echo ".secrets.env" >> "$SCRIPT_DIR/.gitignore"

  ok "Şifreler hazır."
}

# ─── Storage class patch (geçici dosyalar) ────────────────────────────────────
patch_storage_class() {
  [[ "$STORAGE_CLASS" == "longhorn" ]] && return 0

  log "Values dosyalarında storageClass patch'leniyor: longhorn → $STORAGE_CLASS"

  # mktemp: Git Bash'te /tmp/... döner; np() ile Windows path'e çevrilecek
  MONGO_VALUES=$(mktemp --suffix=.yaml)
  OPENSEARCH_VALUES=$(mktemp --suffix=.yaml)
  GRAYLOG_VALUES=$(mktemp --suffix=.yaml)

  sed "s/storageClass: longhorn/storageClass: $STORAGE_CLASS/g" \
    "$K8S_DIR/graylog-chart/mongodb-values.yaml"    > "$MONGO_VALUES"
  sed "s/storageClass: longhorn/storageClass: $STORAGE_CLASS/g" \
    "$K8S_DIR/graylog-chart/opensearch-values.yaml" > "$OPENSEARCH_VALUES"
  sed "s/storageClass: longhorn/storageClass: $STORAGE_CLASS/g" \
    "$K8S_DIR/graylog-chart/graylog-values.yaml"    > "$GRAYLOG_VALUES"
}

cleanup_temp_values() {
  [[ -n "$MONGO_VALUES" ]]      && rm -f "$MONGO_VALUES"
  [[ -n "$OPENSEARCH_VALUES" ]] && rm -f "$OPENSEARCH_VALUES"
  [[ -n "$GRAYLOG_VALUES" ]]    && rm -f "$GRAYLOG_VALUES"
}
trap cleanup_temp_values EXIT

# ─── 1) Kind cluster ──────────────────────────────────────────────────────────
create_cluster() {
  step "1/8 — Kind Cluster"

  if kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
    warn "Cluster '$CLUSTER_NAME' zaten var, atlanıyor."
    kubectl config use-context "kind-${CLUSTER_NAME}"
    return 0
  fi

  log "Cluster oluşturuluyor: $CLUSTER_NAME"
  kind create cluster \
    --name "$CLUSTER_NAME" \
    --config "$(np "$K8S_DIR/kind-cluster-config.yaml")"

  ok "Cluster hazır."
}

# ─── 2) Gateway API CRDs ──────────────────────────────────────────────────────
install_gateway_crds() {
  step "2/8 — Gateway API CRDs"

  if kubectl get crd gateways.gateway.networking.k8s.io &>/dev/null 2>&1; then
    warn "Gateway API CRDs zaten kurulu, atlanıyor."
    return 0
  fi

  log "Gateway API CRDs kuruluyor..."
  # URL olduğu için np() gerekmez
  kubectl apply -f \
    https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.0/standard-install.yaml

  ok "Gateway API CRDs kuruldu."
}

# ─── 3) Longhorn (sadece Linux) ───────────────────────────────────────────────
install_longhorn() {
  if [[ "$STORAGE_CLASS" != "longhorn" ]]; then
    log "Storage=standard — Longhorn atlanıyor."
    return 0
  fi

  step "3/8 — Longhorn"

  helm repo add longhorn https://charts.longhorn.io 2>/dev/null || true
  helm repo update

  kubectl create namespace longhorn-system --dry-run=client -o yaml | kubectl apply -f -

  helm_install_or_upgrade longhorn longhorn/longhorn longhorn-system \
    --set defaultSettings.defaultDataPath="/var/lib/longhorn" \
    --wait --timeout=300s

  ok "Longhorn kuruldu."
}

# ─── 4) Traefik (Gateway API) ─────────────────────────────────────────────────
install_traefik() {
  step "4/8 — Traefik (Gateway API)"

  helm repo add traefik https://traefik.github.io/charts 2>/dev/null || true
  helm repo update

  kube_apply "$K8S_DIR/gateway/namespace.yaml"

  # --skip-crds: Gateway API CRD'lerini biz kubectl ile kurduk;
  # Traefik'in aynı CRD'leri tekrar kurmasını engelle (field manager conflict).
  # --version "~39.0.0": chart 40.x'te breaking change var (Traefik v3.7),
  # 39.x içinde patch güncellemelerine izin ver, ama 40.x'e otomatik atlama.
  helm_install_or_upgrade traefik traefik/traefik gateway \
    --version "~39.0.0" \
    -f "$(np "$K8S_DIR/gateway/traefik-values.yaml")" \
    --skip-crds \
    --wait --timeout=180s

  kube_apply "$K8S_DIR/gateway/gateway.yaml"

  wait_rollout gateway deployment traefik 180
  ok "Traefik ve Gateway hazır."
}

# ─── 5) Graylog namespace + secrets ──────────────────────────────────────────
create_graylog_secrets() {
  step "5/8 — Graylog Namespace ve Secrets"

  kube_apply "$K8S_DIR/graylog-chart/namespace.yaml"

  kubectl -n graylog create secret generic graylog-secrets \
    --from-literal=password_secret="$GRAYLOG_PASSWORD_SECRET" \
    --from-literal=root_password_sha2="$GRAYLOG_ROOT_SHA256" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl -n graylog create secret generic mongodb-credentials \
    --from-literal=mongodb-root-password="$MONGODB_ROOT_PASSWORD" \
    --from-literal=mongodb-passwords="$MONGODB_GRAYLOG_PASSWORD" \
    --from-literal=mongodb-replica-set-key="$MONGODB_REPLICA_KEY" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl -n graylog create secret generic opensearch-credentials \
    --from-literal=username="admin" \
    --from-literal=password="$OPENSEARCH_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f -

  ok "Secretlar oluşturuldu."
}

# ─── 6a) MongoDB ──────────────────────────────────────────────────────────────
install_mongodb() {
  step "6a/8 — MongoDB (mongo:8.0.21, no-auth POC)"

  # MongoDB zaten sağlıklı ve RS init tamamlandıysa atla
  local ready rs_done
  ready=$(kubectl -n graylog get statefulset mongodb \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
  rs_done=$(kubectl -n graylog get job mongodb-rs-init \
    -o jsonpath='{.status.succeeded}' 2>/dev/null || echo "0")
  if [[ "${ready:-0}" -gt 0 && "${rs_done:-0}" -gt 0 ]]; then
    ok "MongoDB çalışıyor ve replica set hazır — atlanıyor"
    return 0
  fi

  # StatefulSet broken (ready=0) ama PVC varsa: dirty state → temizle
  if [[ "${ready:-0}" -eq 0 ]] && kubectl -n graylog get pvc datadir-mongodb-0 &>/dev/null 2>&1; then
    warn "MongoDB broken state — PVC temizleniyor (veri kaybı!)..."
    kubectl -n graylog delete statefulset mongodb --ignore-not-found=true 2>/dev/null || true
    kubectl -n graylog wait pod -l app.kubernetes.io/name=mongodb \
      --for=delete --timeout=60s 2>/dev/null || true
    kubectl -n graylog delete pvc datadir-mongodb-0 --ignore-not-found=true 2>/dev/null || true
  fi

  # Manifest'teki storage class placeholder'ını değiştir
  local manifest_tmp
  manifest_tmp=$(mktemp --suffix=.yaml)
  sed "s/STORAGE_CLASS_PLACEHOLDER/$STORAGE_CLASS/g" \
    "$K8S_DIR/graylog-chart/mongodb-manifest.yaml" > "$manifest_tmp"

  # RS init Job varsa sil (yeniden çalışsın)
  kubectl -n graylog delete job mongodb-rs-init --ignore-not-found=true 2>/dev/null || true

  kubectl apply -f "$(np "$manifest_tmp")"
  rm -f "$manifest_tmp"

  # StatefulSet pod hazır olana kadar bekle
  kubectl -n graylog rollout status statefulset/mongodb --timeout=300s

  # RS init Job tamamlanana kadar bekle
  log "RS init Job (replica set başlatma) bekleniyor..."
  kubectl -n graylog wait job/mongodb-rs-init \
    --for=condition=complete --timeout=180s
  ok "MongoDB ve replica set hazır."
}

# ─── 6b) OpenSearch ───────────────────────────────────────────────────────────
install_opensearch() {
  step "6b/8 — OpenSearch (3 node)"

  helm repo add opensearch https://opensearch-project.github.io/helm-charts/ 2>/dev/null || true
  helm repo update

  local values="${OPENSEARCH_VALUES:-$K8S_DIR/graylog-chart/opensearch-values.yaml}"

  # chart 2.x → OpenSearch 2.x (Graylog 6.x uyumlu); 3.x'de security API değişti
  helm_install_or_upgrade opensearch opensearch/opensearch graylog \
    --version "2.x" \
    -f "$(np "$values")"

  wait_rollout graylog statefulset opensearch-cluster-master 900
  ok "OpenSearch hazır."
}

# ─── 6c) Graylog ──────────────────────────────────────────────────────────────
install_graylog() {
  step "6c/8 — Graylog (3 replica)"

  helm repo add graylog https://charts.graylog2.org 2>/dev/null || true
  helm repo update

  local values="${GRAYLOG_VALUES:-$K8S_DIR/graylog-chart/graylog-values.yaml}"
  local mongo_uri opensearch_url
  # MongoDB auth yok (POC) — replSet gerekli, authSource gerekmiyor
  mongo_uri="mongodb://mongodb-0.mongodb-headless.graylog.svc.cluster.local:27017/graylog?replicaSet=rs0"
  # OpenSearch security plugin kapalı → auth yok
  opensearch_url="http://opensearch-cluster-master.graylog.svc.cluster.local:9200"

  helm_install_or_upgrade graylog graylog/graylog graylog \
    -f "$(np "$values")" \
    --set "graylog.mongodb.uri=${mongo_uri}" \
    --set "graylog.elasticsearch.hosts=${opensearch_url}"

  wait_rollout graylog statefulset graylog 900

  kube_apply "$K8S_DIR/graylog-chart/httproute.yaml"
  ok "Graylog hazır."
}

# ─── 7) Fluent Bit ────────────────────────────────────────────────────────────
install_fluent_bit() {
  step "7/11 — Fluent Bit (DaemonSet → Fluentd forward)"

  helm repo add fluent https://fluent.github.io/helm-charts 2>/dev/null || true
  helm repo update

  kube_apply "$K8S_DIR/fluent-bit/namespace.yaml"

  helm_install_or_upgrade fluent-bit fluent/fluent-bit logging \
    -f "$(np "$K8S_DIR/fluent-bit/fluent-bit-values.yaml")" \
    --wait --timeout=120s

  ok "Fluent Bit hazır."
}

# ─── 9) VictoriaLogs ──────────────────────────────────────────────────────────
install_victoria_logs() {
  step "9/11 — VictoriaLogs (single-node POC)"

  # logging namespace fluent-bit/namespace.yaml ile zaten oluşturuldu
  kube_apply "$K8S_DIR/fluent-bit/namespace.yaml"

  local manifest_tmp
  manifest_tmp=$(mktemp --suffix=.yaml)
  sed "s/STORAGE_CLASS_PLACEHOLDER/$STORAGE_CLASS/g" \
    "$K8S_DIR/victoria-logs/victoria-logs.yaml" > "$manifest_tmp"
  kubectl apply -f "$(np "$manifest_tmp")"
  rm -f "$manifest_tmp"

  wait_rollout logging deployment victoria-logs 180
  ok "VictoriaLogs hazır."
}

# ─── 10) Fluentd Aggregator ───────────────────────────────────────────────────
install_fluentd_aggregator() {
  step "10/11 — Fluentd Aggregator (forward → VictoriaLogs)"

  kube_apply "$K8S_DIR/fluentd/fluentd-config.yaml"
  kube_apply "$K8S_DIR/fluentd/fluentd-deployment.yaml"

  wait_rollout logging deployment fluentd 120
  ok "Fluentd hazır."
}

# ─── 11) Demo Log Generator ──────────────────────────────────────────────────
deploy_log_generator() {
  step "11/11 — Demo Log Generator (demo ns)"

  log "Docker imajı build ediliyor: log-generator:local"
  docker build -t log-generator:local "$(np "$SCRIPT_DIR/cmd/log-generator")"

  log "İmaj kind cluster'a yükleniyor..."
  kind load docker-image log-generator:local --name "$CLUSTER_NAME"

  kube_apply "$K8S_DIR/demo-app/namespace.yaml"
  kube_apply "$K8S_DIR/demo-app/deployment.yaml"

  wait_rollout demo deployment log-generator 120
  ok "Demo log-generator hazır."
}

# ─── 12) PostgreSQL (db namespace) ───────────────────────────────────────────
deploy_postgres() {
  step "12/12 — PostgreSQL (db namespace)"

  local ready
  ready=$(kubectl -n db get statefulset postgres \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
  if [[ "${ready:-0}" -gt 0 ]]; then
    ok "PostgreSQL zaten çalışıyor — atlanıyor"
    return 0
  fi

  kube_apply "$K8S_DIR/db/namespace.yaml"
  kube_apply "$K8S_DIR/db/postgres.yaml"

  kubectl -n db rollout status statefulset/postgres --timeout=180s
  ok "PostgreSQL hazır — loglar otomatik olarak VictoriaLogs'a akar."
}

# ─── 8) Fiber App ─────────────────────────────────────────────────────────────
deploy_fiber_app() {
  step "8/8 — Fiber Test App (miraccan/hellofiber)"

  # Sağlıklıysa atla
  local ready
  ready=$(kubectl -n fiber-app get deployment fiber-test-app \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
  if [[ "${ready:-0}" -gt 0 ]] && [[ "${FORCE_UPGRADE:-0}" != "1" ]]; then
    ok "fiber-test-app zaten çalışıyor — atlanıyor (FORCE_UPGRADE=1 ile zorla)"
    return 0
  fi

  kube_apply "$K8S_DIR/fiber-app/namespace.yaml"
  kube_apply "$K8S_DIR/fiber-app/configmap.yaml"
  kube_apply "$K8S_DIR/fiber-app/deployment.yaml"
  kube_apply "$K8S_DIR/fiber-app/service.yaml"
  kube_apply "$K8S_DIR/fiber-app/httproute.yaml"

  wait_rollout fiber-app deployment fiber-test-app 180
  ok "Fiber app hazır."
}

# ─── Özet ─────────────────────────────────────────────────────────────────────
print_summary() {
  step "Kurulum Tamamlandı!"
  echo ""
  echo -e "${BOLD}Hosts dosyasına ekle:${RESET}"
  echo -e "  Windows : ${YELLOW}C:\\Windows\\System32\\drivers\\etc\\hosts${RESET}"
  echo -e "  Linux   : ${YELLOW}/etc/hosts${RESET}"
  echo ""
  echo "    127.0.0.1  graylog.local"
  echo "    127.0.0.1  fiber.local"
  echo ""
  echo -e "${BOLD}Servisler:${RESET}"
  echo "  Graylog UI    → http://graylog.local  (admin / $GRAYLOG_ROOT_PASSWORD)"
  echo "  Fiber App     → http://fiber.local/hello"
  echo "  Notes API     → http://fiber.local/api/v1/notes  (POST/GET/DELETE)"
  echo ""
  echo -e "${BOLD}VictoriaLogs UI (port-forward gerekli):${RESET}"
  echo "  kubectl -n logging port-forward svc/victoria-logs 9428:9428"
  echo "  Tarayıcı: http://localhost:9428/select/vmui"
  echo ""
  echo -e "${BOLD}Örnek LogsQL sorguları:${RESET}"
  echo "  kubernetes.namespace_name:demo"
  echo "  kubernetes.namespace_name:demo level:error"
  echo "  app.msg:\"periodic heartbeat\""
  echo ""
  echo -e "${BOLD}Son adım — Graylog UI'dan GELF TCP Input aç:${RESET}"
  echo "  System → Inputs → GELF TCP → Launch new input"
  echo "  Bind: 0.0.0.0  Port: 12201  → Save"
  echo ""
  echo -e "${BOLD}Doğrulama:${RESET}"
  echo "  curl http://fiber.local/hello?name=mirac"
  echo "  kubectl -n demo port-forward svc/log-generator 8080:80"
  echo "  curl 'http://localhost:8080/log?level=error&msg=test'"
  echo "  kubectl -n logging logs -l app.kubernetes.io/name=fluent-bit --tail=20"
  echo ""
  ok "Tüm adımlar tamamlandı."
}

# ─── Ana akış ─────────────────────────────────────────────────────────────────
main() {
  echo -e "${BOLD}${CYAN}"
  echo "╔══════════════════════════════════════╗"
  echo "║   k8s-central-logging  init.sh       ║"
  echo "║   Kind + Graylog + Fluent Bit        ║"
  echo "╚══════════════════════════════════════╝"
  echo -e "${RESET}"

  check_prereqs
  gather_inputs
  generate_secrets
  patch_storage_class

  create_cluster
  install_gateway_crds
  install_longhorn
  install_traefik
  create_graylog_secrets
  install_mongodb
  install_opensearch
  install_graylog
  install_fluent_bit
  install_victoria_logs
  install_fluentd_aggregator
  deploy_log_generator
  deploy_postgres
  deploy_fiber_app
  print_summary
}

main "$@"
