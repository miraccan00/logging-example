#!/usr/bin/env bash
# Vagrant provision script: PostgreSQL 16 + Fluent Bit
# Ubuntu 22.04 (jammy) üzerinde çalışır, root olarak execution
set -euo pipefail

# VirtualBox host-only adapter'ın host IP'si.
# Farklıysa değiştirin: ip route show | grep "10.10.1" (VM içinden)
HOST_IP="10.10.1.1"
FLUENTD_PORT="24224"

log() { echo "==> $*"; }

# ─── 1. PostgreSQL 16 ──────────────────────────────────────────────────────
log "[1/4] PostgreSQL 16 kurulumu"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates gnupg lsb-release

# Ubuntu 22.04 varsayılan repolarda PG16 yok — PGDG reposu gerekli
install -d /usr/share/postgresql-common/pgdg
curl -sSfL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
  -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc

echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] \
https://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
  > /etc/apt/sources.list.d/pgdg.list

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq postgresql-16

PG_CONF="/etc/postgresql/16/main/postgresql.conf"

# Fluent Bit ile parse edilebilir tek tip log formatı:
#   2024-01-01 12:00:00.000 UTC [12345] LOG:  message
cat >> "$PG_CONF" << 'PGEOF'

# --- central-logging pipeline için logging ayarları ---
log_line_prefix = '%m [%p] '
log_min_messages = info
log_min_error_statement = error
log_connections = on
log_disconnections = on
log_statement = 'all'
log_duration = on
log_min_duration_statement = 0

# Dış bağlantılara izin ver (pg-probe test app için)
listen_addresses = '*'
PGEOF

# pg_hba.conf: host ağından logdemo kullanıcısına izin ver (idempotent)
HBA="/etc/postgresql/16/main/pg_hba.conf"
grep -q "10.10.1.0/24" "$HBA" || \
  echo "host    logdemo    logdemo    10.10.1.0/24    scram-sha-256" >> "$HBA"

systemctl restart postgresql
log "  PostgreSQL durumu: $(systemctl is-active postgresql)"

# logdemo kullanıcısı ve veritabanı oluştur (idempotent)
sudo -u postgres psql -tc "SELECT 1 FROM pg_roles WHERE rolname='logdemo'" \
  | grep -q 1 \
  || sudo -u postgres psql -c "CREATE USER logdemo WITH PASSWORD 'logdemo123';"

sudo -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname='logdemo'" \
  | grep -q 1 \
  || sudo -u postgres psql -c "CREATE DATABASE logdemo OWNER logdemo;"

log "  logdemo user/db hazır (host: 10.10.1.10:5432)"

# victorialogs.local → host Traefik gateway'e işaret eder (port-forward'sız erişim)
grep -q "victorialogs.local" /etc/hosts || \
  echo "${HOST_IP} victorialogs.local" >> /etc/hosts
log "  /etc/hosts: ${HOST_IP} victorialogs.local"

# ─── 2. Fluent Bit (official repo) ────────────────────────────────────────
log "[2/4] Fluent Bit kurulumu"
apt-get install -y -qq gnupg curl ca-certificates

curl -sSfL https://packages.fluentbit.io/fluentbit.key -o /tmp/fluentbit.key
gpg --batch --yes --dearmor -o /usr/share/keyrings/fluentbit-keyring.gpg /tmp/fluentbit.key
rm -f /tmp/fluentbit.key

echo "deb [signed-by=/usr/share/keyrings/fluentbit-keyring.gpg] \
https://packages.fluentbit.io/ubuntu/jammy jammy main" \
  > /etc/apt/sources.list.d/fluent-bit.list

apt-get update -qq
apt-get install -y -qq fluent-bit
# Resmi paket root olarak çalışır; /var/log/postgresql/ erişimi için ek izin gerekmez

mkdir -p /var/lib/fluent-bit

# ─── 3. Fluent Bit yapılandırması ─────────────────────────────────────────
log "[3/4] Fluent Bit config yazılıyor"

# Ana config — değişken genişletmesi için EOF (tırnaksız)
cat > /etc/fluent-bit/fluent-bit.conf << EOF
[SERVICE]
    Flush           5
    Daemon          Off
    Log_Level       info
    Parsers_File    /etc/fluent-bit/parsers.conf
    storage.path    /var/lib/fluent-bit/
    storage.sync    normal
    storage.backlog.mem_limit 5M

[INPUT]
    Name             tail
    Path             /var/log/postgresql/*.log
    Tag              vagrant.postgresql
    Parser           postgresql
    DB               /var/lib/fluent-bit/postgresql.db
    Refresh_Interval 10
    Mem_Buf_Limit    5MB
    Skip_Long_Lines  On

[FILTER]
    Name    record_modifier
    Match   *
    Record  host  vagrant-postgresql
    Record  app   postgresql

# VictoriaLogs — Traefik HTTPRoute üzerinden (port-forward'sız kalıcı çözüm)
# Gereksinim: cluster port 80'i 0.0.0.0'a bağlamış + victorialogs-httproute.yaml apply edilmiş olmalı
# Hostname /etc/hosts'a eklendi: ${HOST_IP} victorialogs.local
[OUTPUT]
    Name             http
    Match            *
    Host             victorialogs.local
    Port             80
    URI              /insert/jsonline?_msg_field=log&_stream_fields=host,app,severity
    http_method      POST
    format           json_lines
    Json_date_key    _time
    Json_date_format iso8601
    header           Content-Type application/stream+json
    Retry_Limit      5
EOF

# Parsers — değişken genişletmesi istemiyoruz (tırnaklı EOF)
cat > /etc/fluent-bit/parsers.conf << 'PARSEOF'
# PostgreSQL log format: "%m [%p] "
# Örnek: 2024-01-01 12:00:00.000 UTC [12345] LOG:  database system is ready
[PARSER]
    Name        postgresql
    Format      regex
    Regex       ^(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} \w+) \[(?<pid>\d+)\] (?<severity>LOG|ERROR|WARN(?:ING)?|FATAL|PANIC|NOTICE|INFO|DEBUG|DETAIL|HINT|STATEMENT|CONTEXT):\s+(?<log>.+)$
    Time_Key    time
    Time_Format %Y-%m-%d %H:%M:%S.%L %Z
    Time_Keep   On

[PARSER]
    Name        json
    Format      json
    Time_Key    time
    Time_Format %Y-%m-%dT%H:%M:%S.%L%z
PARSEOF

# ─── 4. Servisleri başlat ─────────────────────────────────────────────────
log "[4/4] Servisler başlatılıyor"
systemctl enable fluent-bit
systemctl restart fluent-bit
log "  Fluent Bit durumu: $(systemctl is-active fluent-bit)"

echo ""
echo "════════════════════════════════════════════════════"
echo " Kurulum tamamlandı!"
echo "────────────────────────────────────────────────────"
echo " VM IP         : 10.10.1.10"
echo " PostgreSQL    : 5432"
echo " Fluentd hedef : ${HOST_IP}:${FLUENTD_PORT}"
echo ""
echo " Host'ta port-forward başlatın (eğer çalışmıyorsa):"
echo "   kubectl port-forward --address 0.0.0.0 \\"
echo "     -n logging svc/fluentd 24224:24224"
echo ""
echo " Log akışını kontrol edin:"
echo "   journalctl -u fluent-bit -f"
echo "   tail -f /var/log/postgresql/*.log"
echo "════════════════════════════════════════════════════"
