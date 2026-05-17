# k8s-central-logging — Mimari Tasarım Belgesi

> **Kapsam:** POC (mevcut durum) → Üretim geçişi için gereksinim analizi, ölçek tahmini ve aksiyon planı.

---

## 1. Genel Bakış

### 1.1 Mimari Özeti

```
┌──────────────────────────────────────────────────────────────┐
│  Kind Cluster (1 CP + 3 Worker)                              │
│                                                              │
│  ┌─────────────┐   ┌──────────┐   ┌───────────────────────┐ │
│  │ fiber-app   │   │   demo   │   │         db            │ │
│  │ Go Fiber    │   │ log-gen  │   │    PostgreSQL 16       │ │
│  │ (1 replica) │   │(1 replica│   │    (StatefulSet)       │ │
│  └──────┬──────┘   └────┬─────┘   └──────────┬────────────┘ │
│         │               │                     │              │
│         └───────────────┼─────────────────────┘             │
│                         │ stdout (container logs)            │
│                         ▼                                    │
│  ┌──────────────────────────────────────────────────────┐   │
│  │  Fluent Bit DaemonSet (logging ns)                   │   │
│  │  4 pod (1/node) · 50m CPU · 100Mi mem (req)          │   │
│  └──────────────────────────┬───────────────────────────┘   │
│                             │ forward:24224                  │
│  ┌──────────────────────────▼───────────────────────────┐   │
│  │  Fluentd Aggregator (logging ns, 1 replica)          │   │
│  │  100m CPU · 200Mi mem (req) · 1 workers thread       │   │
│  └──────────────────────────┬───────────────────────────┘   │
│                             │ HTTP POST /insert/jsonline     │
│  ┌──────────────────────────▼───────────────────────────┐   │
│  │  VictoriaLogs (logging ns, 1 replica)                │   │
│  │  100m CPU · 256Mi mem (req) · 5Gi PVC · 14d ret.    │   │
│  └──────────────────────────────────────────────────────┘   │
│                                                              │
│  ┌──────────────────────────────────────────────────────┐   │
│  │  Traefik Gateway (gateway ns)                        │   │
│  │  HTTPRoute: victorialogs.local → VictoriaLogs:9428   │   │
│  └──────────────────────────────────────────────────────┘   │
└──────────────────────────────────────────────────────────────┘
         ▲
         │ HTTP (port 80, HTTPRoute)
┌────────┴────────────┐
│  Vagrant VM         │
│  Ubuntu 22.04       │
│  IP: 10.10.1.10     │
│  PostgreSQL 16      │
│  Fluent Bit (vm)    │
│  tag: vagrant.**    │
└─────────────────────┘
```

### 1.2 Log Akışı

| Kaynak | Collector | Aggregator | Depolama | Tag |
|--------|-----------|------------|----------|-----|
| K8s pod stdout | Fluent Bit DaemonSet | Fluentd → VictoriaLogs | 5Gi PVC | `kube.**` |
| Vagrant PostgreSQL | Fluent Bit (VM) | HTTPRoute → VictoriaLogs | 5Gi PVC | `vagrant.**` |

---

## 2. Bileşen Envanteri

### 2.1 Çalışan Uygulama Sayısı

> **Not:** `cmd/pg-probe/` dizini kaldırıldı. pg-probe bir K8s iş yükü değil, geliştirme sırasında manuel çalıştırılan CLI aracıydı. Mimari etki yok.

| Namespace | Uygulama | Tür | Replika | Durum |
|-----------|----------|-----|---------|-------|
| `logging` | fluent-bit | DaemonSet | 4 (1/node) | Aktif |
| `logging` | fluentd | Deployment | 1 | Aktif |
| `logging` | victoria-logs | Deployment | 1 | Aktif |
| `db` | postgres | StatefulSet | 1 | Aktif |
| `demo` | log-generator | Deployment | 1 | Aktif |
| `fiber-app` | fiber-app | Deployment | 1 | Aktif |
| `gateway` | traefik | Deployment | 1 | Aktif |
| `graylog` | graylog + opensearch + mongodb | — | — | Alternatif stack (pasif) |
| Vagrant VM | postgresql + fluent-bit | Systemd service | — | Aktif |

**Toplam çalışan pod sayısı (POC):** ~12 pod (logging stack 6 + uygulama 3 + gateway 1 + system pods)

### 2.2 Kaynak Özeti (Mevcut POC)

| Bileşen | CPU req | CPU limit | Mem req | Mem limit | Storage |
|---------|---------|-----------|---------|-----------|---------|
| fluent-bit ×4 | 200m | 800m | 400Mi | 1024Mi | filesystem buffer |
| fluentd ×1 | 100m | 1000m | 200Mi | 500Mi | memory buffer |
| victoria-logs ×1 | 100m | 1000m | 256Mi | 1Gi | 5Gi PVC |
| postgres (K8s) ×1 | 100m | 500m | 128Mi | 512Mi | 5Gi PVC |
| log-generator ×1 | 50m | 200m | 32Mi | 64Mi | — |
| fiber-app ×1 | — | — | — | — | — |
| **Toplam** | **~550m** | **~3500m** | **~1016Mi** | **~3100Mi** | **10Gi PVC** |

**Sonuç:** 3 worker node'un tamamı aktif olarak kullanılıyor. Her worker'a düşen ortalama yük:
- CPU: ~183m request / ~1167m limit
- Memory: ~339Mi request / ~1033Mi limit

---

## 3. Gereksinim Analizi

### 3.1 Fonksiyonel Gereksinimler

| # | Gereksinim | Mevcut Durum | Boşluk |
|---|-----------|--------------|--------|
| F1 | K8s pod loglarını merkezi toplayıcıya ilet | ✅ Fluent Bit DaemonSet | — |
| F2 | Dış VM loglarını toplayıcıya ilet | ✅ Vagrant → HTTPRoute | — |
| F3 | Severity normalizasyonu (INFO/WARN/ERROR) | ✅ Fluentd record_transformer | — |
| F4 | PostgreSQL log parse (K8s + VM) | ✅ regex filter + parser | — |
| F5 | Log depolama ve sorgulama | ✅ VictoriaLogs + LogsQL | — |
| F6 | Web UI üzerinden log görüntüleme | ✅ vmui (port-forward) | Dış erişim yok |
| F7 | Log kaybı olmadan buffer | ✅ disk buffer (Fluent Bit) | Fluentd memory-only |
| F8 | Dış kaynak ekleme (N VM) | ⚠️ Sadece 1 VM tanımlı | Çoklu VM şablonu yok |
| F9 | Alert/notification | ❌ Tanımlı değil | Eklenmeli |
| F10 | Log arşivleme (>14 gün) | ❌ Sadece 14d retention | S3/object storage yok |

### 3.2 Non-Fonksiyonel Gereksinimler

| # | Gereksinim | POC Değeri | Üretim Hedefi | Sonuç |
|---|-----------|-----------|---------------|-------|
| NF1 | Log gecikmesi (uçtan uca) | ~5-10s (flush=5s) | <30s | ✅ Yeterli |
| NF2 | Veri kaybı toleransı | Fluentd buffer=memory | Sıfır kayıp | ⚠️ Fluentd disk buffer'a geçmeli |
| NF3 | Depolama süresi | 14 gün | 30-90 gün | ⚠️ Retention + PVC artırılmalı |
| NF4 | Yüksek erişilebilirlik | Single replica her bileşen | >99.9% | ❌ HA konfigürasyonu yok |
| NF5 | Gözlemlenebilirlik (metrik) | ❌ serviceMonitor=false | Prometheus entegrasyonu | ❌ Eklenmeli |
| NF6 | TLS (log transit) | ❌ tls=off | Zorunlu (üretim) | ❌ mTLS gerekli |
| NF7 | Kimlik doğrulama (UI) | ❌ Auth yok | Basic/SSO | ❌ Eklenmeli |

---

## 4. Ölçek Tahmini

### 4.1 Log Hacmi Hesabı

**Varsayımlar (POC):**
- 4 node × ortalama 5 pod/node = ~20 aktif pod
- Her pod: ortalama 100 satır/dakika log üretimi
- Ortalama log satır boyutu: 500 byte

```
Saniyede satır     : 20 pod × 100 satır/60s ≈ 33 satır/s
Saniyede veri      : 33 × 500B ≈ 16.5 KB/s ≈ 1 MB/dakika
Günlük ham log     : 1 MB/dk × 1440 dk ≈ 1.4 GB/gün
14 günlük toplam   : 1.4 GB × 14 ≈ 20 GB ham
VictoriaLogs sıkış.: ~4:1 oranı → ~5 GB depolama (mevcut 5Gi PVC sınırda!)
```

**Mevcut 5Gi PVC yeterli ama sıkışık.** Kısa vadede 20Gi'ye çıkarılmalı.

### 4.2 Fluent Bit Kapasite Analizi

```
Mevcut: 4 node × (50m CPU req, 10MB mem buffer/pod)
Toplam mem buffer kapasitesi: 4 × 10MB = 40MB
Flush interval: 5s
5 saniyede üretilen log: 16.5 KB/s × 5s = 82.5 KB << 40MB buffer
```

**Sonuç:** Fluent Bit kaynak konfigürasyonu mevcut yük için fazlasıyla yeterli.  
`Mem_Buf_Limit=10MB` → `5MB`'ye düşürülebilir (disk buffer zaten aktif).

### 4.3 Fluentd Kapasite Analizi

```
Mevcut: 1 replica, 1 worker thread, memory buffer
Gelen: ~16.5 KB/s = ~0.99 MB/dakika
Buffer chunk_limit: 1MB, flush: 5s, thread: 2

Bottleneck senaryosu: Spike anında 10× yük → 165 KB/s
Memory buffer toplam: chunk 1MB × (workers 2) → ~2MB aktif buffer
Spike süresince: 165KB/s × 30s = ~5MB → buffer overflow riski!
```

**Sonuç:** Fluentd'in `@type memory` buffer'ı spike senaryosunda `drop_oldest_chunk` tetikler.  
**Aksiyon:** `@type file` buffer'a geçilmeli (disk-backed, persistent).

### 4.4 VictoriaLogs Kapasite Analizi

```
Mevcut: 1 replica, 256Mi mem req, 1Gi mem limit, 5Gi PVC
İngestion hızı: ~16.5 KB/s (normal) → ~165 KB/s (spike)

VictoriaLogs önerilen minimum: 1 GB RAM / 1M satır/gün
Günlük satır: 33/s × 86400s ≈ 2.85M satır/gün

RAM yeterliliği: 256Mi req → 1Gi limit: Sınırda ama çalışır.
```

**Sonuç:** 14 günlük retention + mevcut yük için 1Gi limit yeterli.  
Üretim için: 2Gi mem + 50Gi PVC + 30-90 gün retention hedeflenmeli.

---

## 5. Mimari Kararlar ve Gerekçeler

### 5.1 Neden Fluent Bit → Fluentd → VictoriaLogs (2 katmanlı)?

**Karar:** Doğrudan Fluent Bit → VictoriaLogs yerine aggregator katmanı (Fluentd) kullanıldı.

| Kriter | Doğrudan (1 katman) | Aggregator (2 katman) |
|--------|--------------------|-----------------------|
| Gecikme | Daha düşük | +5s buffer |
| Kayıp güvencesi | Zayıf (her node retry bağımsız) | Güçlü (merkezi buffer) |
| Dönüşüm (severity norm.) | Sınırlı | Tam (Ruby Fluentd) |
| VictoriaLogs bağlantı sayısı | N node (4) | 1 bağlantı |
| Karmaşıklık | Düşük | Orta |

**Sonuç:** Aggregator katmanı, veri dönüşüm ve güvenilirlik için doğru seçim.

### 5.2 Neden VictoriaLogs (Graylog/OpenSearch değil)?

| Kriter | VictoriaLogs | Graylog + OpenSearch |
|--------|-------------|----------------------|
| RAM ihtiyacı | 256Mi-1Gi | 4-8 Gi (OpenSearch min.) |
| Kurulum karmaşıklığı | Tek pod | 3 bileşen (Graylog+OS+Mongo) |
| LogsQL expresif güç | Orta-iyi | Graylog QL + Elasticsearch DSL |
| Üretim HA | Cluster mode var | Sharding + replication |
| Maliyet (cloud) | Çok düşük | Yüksek (OS için büyük node) |

**Sonuç:** POC ve orta ölçek için VictoriaLogs doğru seçim. Graylog stack dosyaları alternatif olarak repoda tutulmalı.

### 5.3 Neden Kind (üretim değil)?

Kind, `localhost` geliştirme ve CI test ortamları için seçildi.  
**Üretim geçişi için:** EKS / GKE / k3s (edge) önerilir. Kind'ın NodePort kısıtlaması (`extraPortMappings` sadece oluşturma anında) gerçek üretimde sorun yaratmaz.

---

## 6. Tespit Edilen Riskler

| Risk | Olasılık | Etki | Önlem |
|------|----------|------|-------|
| Fluentd memory buffer → log kaybı | Orta | Yüksek | `@type file` buffer'a geçiş |
| VictoriaLogs PVC dolması (5Gi) | Yüksek (14 gün içinde) | Yüksek | PVC 20Gi'ye büyüt |
| Fluentd single replica → downtime | Düşük (POC) | Orta | Üretimde 2+ replica + PodDisruptionBudget |
| TLS yok (Fluent Bit → Fluentd) | Yüksek | Orta (iç ağ) | mTLS veya cluster-internal cert |
| VictoriaLogs auth yok | Yüksek | Yüksek (dış erişimde) | BasicAuth veya VictoriaLogs entgrasyon |
| Graylog stack boşta kaynak tüketiyor | Düşük | Düşük | `kubectl delete` veya namespace disable |

---

## 7. Üretim Geçiş Aksiyon Planı

### Faz 1 — Acil (POC stabilizasyonu)

- [ ] **VictoriaLogs PVC:** 5Gi → 20Gi (retention 14d korunacaksa zorunlu)
- [ ] **Fluentd buffer:** `@type memory` → `@type file` (disk-backed, pod restart'ta kayıp olmaz)
- [ ] **Fluentd retention:** `retentionPeriod=14d` → `30d` güncelle
- [ ] **Vagrant Fluent Bit doğrulama:** `vagrant up` sonrası `vmui`'de `vagrant.**` stream kontrol

### Faz 2 — Kısa Vadeli (İzlenebilirlik)

- [ ] **Fluent Bit serviceMonitor:** `enabled: true` → Prometheus + Grafana ile scrape
- [ ] **Fluentd monitor_agent (24220):** Grafana dashboard ekle (buffer doluluk, retry sayısı)
- [ ] **VictoriaLogs `/metrics`:** Prometheus hedef olarak ekle
- [ ] **Alert:** Fluentd buffer doluluk >80% → Slack/PagerDuty bildirimi

### Faz 3 — Orta Vadeli (Güvenlik ve HA)

- [ ] **TLS:** Fluent Bit → Fluentd arası cert-manager ile iç CA sertifikası
- [ ] **VictoriaLogs BasicAuth:** `--httpAuth.username` / `--httpAuth.password` flag ekle
- [ ] **Fluentd HA:** 2 replica + HPA (CPU %70 eşiği)
- [ ] **VictoriaLogs Cluster Mode:** Üretim trafik hacminde ingester + storage ayrımı
- [ ] **Log arşivleme:** S3-compatible storage (MinIO veya AWS S3) → 90+ gün soğuk tier

### Faz 4 — Uzun Vadeli (Üretim Hazırlık)

- [ ] **Multi-VM şablon:** Yeni dış kaynak için `vagrant/<app>/` dizin şablonu (Ansible/Terraform)
- [ ] **CI/CD:** Helm chart değişikliklerini otomatik apply eden pipeline
- [ ] **Disaster Recovery:** VictoriaLogs snapshot (vmbackup) cron job
- [ ] **Log sampling:** Yüksek hacimli noise logları için Fluentd `sampling` filter

---

## 8. Üretim Ölçeği Tahmini

### 8.1 Küçük Üretim (10-50 node, 200-1000 pod)

```
Fluent Bit    : DaemonSet, 100m CPU / 256Mi mem per node (yeterli)
Fluentd       : 2 replica, 500m CPU / 1Gi mem each
VictoriaLogs  : 1 replica (veya cluster), 2Gi mem / 100Gi PVC / 30d ret.
Log hacmi     : ~150 KB/s → 13 GB/gün → 400 GB/30gün (sıkıştırma sonrası ~100 GB)
```

### 8.2 Orta Üretim (50-200 node, 1000-5000 pod)

```
Fluent Bit    : DaemonSet, 200m CPU / 512Mi mem per node
Fluentd       : 3-5 replica (HPA), 1 CPU / 2Gi mem each, file buffer 10Gi per pod
VictoriaLogs  : Cluster mode, 4-8Gi mem / 500Gi PVC / 60d ret. + S3 arşiv
Ayrı node pool: Logging workload için taint/toleration (diğer workload'dan izole)
Log hacmi     : ~750 KB/s → 65 GB/gün → sıkıştırma ~16 GB/gün
```

### 8.3 Büyük Üretim (200+ node, 5000+ pod)

```
Fluent Bit    → Kafka / Pulsar     (güvenilir kuyruk katmanı)
Kafka         → Fluentd / Flink    (stream processing)
Fluentd/Flink → VictoriaLogs Cluster + S3 (hot/cold tier)
Ayrı logging cluster gerekli (kind değil, managed K8s)
```

---

## 9. Namespace Mimarisi (Üretim Önerisi)

```
logging/          → Fluent Bit, Fluentd, VictoriaLogs (değişmez)
logging-system/   → Cert-manager certs, monitoring secrets
monitoring/       → Prometheus, Grafana (ayrı namespace)
db/               → PostgreSQL (değişmez)
<app-namespace>/  → Her uygulama kendi namespace'inde
infra/            → Traefik, cert-manager
```

**Kural:** `logging` namespace hiçbir uygulama workload'u barındırmaz (ayrışım).  
**Fluent Bit filter:** `^(logging|kube-system|monitoring)$` exclude → log loop riski sıfır.

---

## 10. Referans Boyutlar

| Bileşen | POC | Küçük Üretim | Orta Üretim |
|---------|-----|-------------|-------------|
| Fluent Bit (CPU req/node) | 50m | 100m | 200m |
| Fluent Bit (Mem/node) | 100Mi | 256Mi | 512Mi |
| Fluentd replicas | 1 | 2 | 3-5 |
| Fluentd CPU limit | 1000m | 2000m | 4000m |
| Fluentd Mem limit | 500Mi | 2Gi | 4Gi |
| VictoriaLogs Mem limit | 1Gi | 4Gi | 8-16Gi |
| VictoriaLogs PVC | 5Gi | 100Gi | 500Gi+ |
| Retention | 14 gün | 30 gün | 60-90 gün |
| Toplam node sayısı (Kind) | 4 | — (managed) | — (managed) |

---

## 11. VictoriaLogs İç Depolama Mimarisi

### 11.1 Indexer ve Data Dizini

VictoriaLogs, Elasticsearch/OpenSearch'ten farklı olarak **indexer ayrı bir servis değildir** — tek binary içinde iki iç katman bulunur:

```
/vlogs/                           ← --storageDataPath
├── indexdb/                      ← Ters index (inverted index)
│   ├── current/                  ← Aktif yazılan segment
│   │   ├── items.bin             ← Stream label → partition mapping
│   │   └── lens.bin              ← Bloom filter (stream field lookup hızlandırır)
│   └── <frozen-segment-id>/      ← Merge tamamlanmış, salt okunur
└── data/
    ├── small/                    ← Yeni gelen bloklar (<1s zaman aralığı)
    │   └── <timestamp>_<id>.bin  ← Ham sıkıştırılmış log chunks
    └── big/                      ← Merge edilmiş bloklar (>1s zaman aralığı)
        └── <day-partition>/      ← Günlük partition (retention ile silinir)
```

### 11.2 Yazma Yolu (Ingestion Path)

```
HTTP POST /insert/jsonline
        │
        ▼
  in-memory ring buffer       ← fsync öncesi geçici tutma (veri kaybı riski burası)
        │
        ▼ (flush: ~1-2s)
  small/ blokları             ← her log satırı zstd ile sıkıştırılır
        │
        ▼ (background merge)
  big/ partition              ← bloklar merge → daha iyi sıkıştırma oranı
        │
        ▼ (indexdb güncelleme)
  inverted index              ← stream field → partition pointer
```

**Kritik:** VictoriaLogs'un in-memory ring buffer'ı fsync edilmeden önce pod restart → son birkaç saniyelik log kaybı. Fluentd → `retry_max_times: 17` (exponential backoff, ~1 gün) bu kaybı en aza indirir.

### 11.3 Indexer'ın İşlevi

`indexdb/` bir SQL indexi gibi değil, **stream-label tabanlı ters indeks**tir:

- Sorgu: `_stream:{severity="ERROR", kubernetes.namespace_name="fiber-app"}`  
- indexdb bu label kombinasyonunun hangi `big/` partition'larında olduğunu bulur  
- Yalnızca o partition'lar okunur → full scan olmaz

**Önerilen indexdb konumu:** VictoriaLogs data PVC ile aynı disk, ayrımlamaya gerek yok (yazma oranı düşük, okuma dominant).

---

## 12. Fluent Bit — Agent (DaemonSet) Pattern

### 12.1 Neden DaemonSet?

Fluent Bit'in DaemonSet olarak çalışması, Kubernetes'in **node-level agent** pattern'idir:

```
Node A                        Node B
├── Pod: fiber-app            ├── Pod: postgres
├── Pod: log-generator        ├── Pod: demo-app
└── Pod: fluent-bit ←──┐     └── Pod: fluent-bit ←──┐
    (logging ns)        │         (logging ns)        │
                        │                             │
    /var/log/containers/ ←─── container runtime symlinks
    /var/log/pods/        ←─── actual log files
```

**Garantiler:**
- Toleration `Exists` → control-plane dahil tüm node'lar kapsanır
- Her node kendi loglarını okur → ağ gecikmesi sıfır (local file read)
- Node başına 1 pod → log kaynağına olan mesafe minimum

### 12.2 Offset Veritabanı (Restart Güvenliği)

```
storage.type = filesystem          → chunk'lar diske yazılır
/var/log/flb-storage/              → Fluent Bit'in disk buffer dizini
    └── tail.db                    → SQLite: her dosya için inode + offset
```

Pod restart'ta Fluent Bit `tail.db`'yi okur, kaldığı yerden devam eder. **İkili okuma yok, log kaybı yok.**

### 12.3 Log Dosyası Yolu Haritası

```
/var/log/containers/<pod>_<ns>_<container>-<id>.log  ← symlink (container runtime)
    │
    └──► /var/log/pods/<ns>_<pod>_<uid>/<container>/
             ├── 0.log       ← aktif dosya
             ├── 1.log       ← rotated
             └── 2.log       ← rotated (max: container-log-max-files)
```

Fluent Bit `Path=/var/log/containers/*.log` ile symlink'leri takip eder. Rotation sonrası inode değişir → yeni dosya otomatik algılanır.

---

## 13. Fluentd Disk Buffer Geçişi

### 13.1 Memory Buffer Problemi (Mevcut)

```yaml
<buffer>
  @type memory           # ← pod restart'ta içerik silinir
  chunk_limit_size 1MB
  overflow_action drop_oldest_chunk  # ← spike'da log düşürür
</buffer>
```

### 13.2 File Buffer Hedef Konfigürasyonu

```yaml
<buffer>
  @type file
  path /var/log/fluentd/buffer/vlogs     # ← PVC veya emptyDir
  chunk_limit_size 8MB
  total_limit_size 4GB                   # ← disk alanı üst sınırı
  flush_interval 5s
  flush_thread_count 4
  retry_type exponential_backoff
  retry_wait 1s
  retry_max_interval 1h
  retry_max_times 17                     # ≈ 24 saat (üstel artış)
  overflow_action block                  # ← drop yerine Fluent Bit'i yavaşlat
</buffer>
```

### 13.3 Buffer Disk Alanı Gereksinimi

```
Normal yük    : 16.5 KB/s × 5s flush = 82.5 KB/chunk → günlük 1.4 GB ham
Flush başarılı: chunk silinir → disk kullanımı: ~5-50 MB (sadece in-flight)
VictoriaLogs down (1 saat): 16.5 KB/s × 3600s = ~59 MB buffer
VictoriaLogs down (24 saat): ~1.4 GB buffer → total_limit_size içinde kalır

Öneri: total_limit_size = 4GB (24 saatlik VictoriaLogs kesintisine dayanır)
```

### 13.4 Buffer PVC vs emptyDir Kararı

| | emptyDir | PVC |
|---|---------|-----|
| Pod restart sonrası | Buffer silinir (kayıp) | Buffer kalır (kayıp yok) |
| Node arızası | Buffer silinir | PVC'ye bağlı (RWO → aynı node) |
| Maliyet | Sıfır | Düşük (birkaç GB yeterli) |
| Üretim tercihi | ❌ | ✅ |

**Sonuç:** Fluentd deployment'ına ayrı 10Gi PVC bağla, buffer path bu PVC'ye mount et.

---

## 14. Storage Sistemi Karşılaştırması

### 14.1 Gereksinim Matrisi (Bu Proje için)

| İhtiyaç | VictoriaLogs data | Fluentd buffer | Log arşiv (90d+) |
|---------|------------------|----------------|-----------------|
| Erişim modu | RWO (block) | RWO (block/file) | Object (S3) |
| Performans | Yüksek (sıralı yazma) | Orta | Düşük (soğuk) |
| HA ihtiyacı | Üretimde kritik | Orta | Orta |
| Sıkıştırma | VictoriaLogs yapar | Fluentd yapar | S3-level |

### 14.2 Seçenek Karşılaştırması

#### Local PV / hostPath (standard StorageClass — mevcut POC)
```
Artılar  : Maksimum disk performansı, sıfır overhead, Kind için hazır
Eksiler  : Node-bound (pod o node'a sabitlenir), node ölürse data gider, HA yok
Kullanım : POC / geliştirme / single-node
VictoriaLogs: ✅ (POC)   Fluentd buffer: ✅ (POC)   Arşiv: ❌
```

#### NFS (nfs-subdir-external-provisioner)
```
Artılar  : RWX, merkezi sunucu, kolay kurulum, mevcut NAS entegrasyonu
Eksiler  : POSIX lock semantiği → VictoriaLogs ile UYUMSUZ (fsync davranışı)
           Network latency (~1-5ms) → time-series DB için ağır
           Single point of failure (NFS sunucusu)
Kullanım : Fluentd buffer için kısmen OK, VictoriaLogs data için KULLANMA
VictoriaLogs: ❌ (POSIX uyumsuzluk)   Fluentd buffer: ⚠️   Arşiv: ❌
```

> **NFS + VictoriaLogs neden çalışmaz?** VictoriaLogs, `data/small/` dizinine sık fsync yapar. NFS'in `close-to-open` consistency modeli bu fsync'leri garanti etmez → veri bozulması riski.

#### Longhorn (Rancher)
```
Artılar  : K8s-native CRD, kolay Helm kurulumu, snapshot + S3 backup dahil
           3 replica → node arızasında veri güvenli
           RWX (NFS gateway üzerinden, experimental)
Eksiler  : Performans: local'den %20-30 yavaş (ağ replikasyonu)
           Mayastor gibi ultra-performans yok
           Kind ile çalışır ama loop device gerektir
Minimum  : 3 worker node (replica için)
Kullanım : Orta ölçek üretim
VictoriaLogs: ✅   Fluentd buffer: ✅   Arşiv: ⚠️ (S3 backup ile)
```

#### Rook-Ceph
```
Artılar  : En olgun dağıtık storage (RBD block, CephFS file, RGW S3 object)
           RBD → VictoriaLogs: Block device, POSIX tam uyumlu, fsync güvenli
           CephFS → Fluentd: RWX, yüksek performans
           RGW (S3) → log arşiv: MinIO alternatifi, dahili
           Self-healing, auto-rebalance
Eksiler  : Kaynak yoğun: minimum 3 OSD node, ~4-6 GB RAM overhead
           Karmaşık kurulum (Rook operator + CephCluster CRD)
           Kind ile: loopback block device gerekir, üretim simülasyonu zor
Minimum  : 3 node × 1 OSD (dedicated disk/loopback her node'da)
Kullanım : Büyük üretim cluster, bare-metal
VictoriaLogs: ✅✅ (RBD)   Fluentd buffer: ✅ (CephFS)   Arşiv: ✅✅ (RGW S3)
```

#### OpenEBS — LocalPV Hostpath
```
Artılar  : local PV'nin StorageClass sürümü, dinamik provisioning
           Helm ile kurulumu kolay, Kind için ideal
           LocalPV-LVM: volume grubu yönetimi (thin provisioning)
Eksiler  : Node-bound (local PV gibi), HA yok
Kullanım : LocalPV → POC/geliştirme   LocalPV-LVM → single-node üretim
VictoriaLogs: ✅ (POC/single-node)   Fluentd buffer: ✅   Arşiv: ❌
```

#### MinIO (Object Storage)
```
Artılar  : S3-compatible, K8s içinde çalışır, Helm ile kolay
           VictoriaLogs vmbackup → MinIO → 90d+ arşiv
           Erasure coding ile veri güvenliği
Eksiler  : Object storage ≠ block storage → VictoriaLogs/Fluentd data için DEĞİL
           Minimum: 4 node (erasure coding için)
Kullanım : Sadece log arşivleme (soğuk tier) ve vmbackup hedefi
VictoriaLogs data: ❌   Arşiv: ✅✅
```

### 14.3 Bu Proje için Öneri

```
POC (mevcut)      : Local PV (standard StorageClass) — yeterli, değişiklik gerek yok

Küçük Üretim      : Longhorn (3 node, Helm kurulumu 15 dk)
  VictoriaLogs    → Longhorn RWO PVC (10Gi→100Gi)
  Fluentd buffer  → Longhorn RWO PVC (10Gi)
  Log arşiv       → MinIO (Longhorn PVC üzerinde) veya harici S3

Orta/Büyük Üretim : Rook-Ceph
  VictoriaLogs    → Ceph RBD StorageClass (RWO, SSD-backed)
  Fluentd buffer  → Ceph RBD veya CephFS (RWO)
  Log arşiv       → Ceph RGW (dahili S3) veya AWS S3
  Yedekleme       → vmbackup → Ceph RGW bucket
```

---

## 15. Log Rotation Yönetimi

### 15.1 K8s Container Runtime Seviyesi

Kubernetes'te log rotation container runtime (containerd/CRI-O) tarafından yönetilir — dış bir araç gerekmez:

```
kubelet parametreleri (varsayılan):
  --container-log-max-size=10Mi    ← tek dosya üst sınırı
  --container-log-max-files=5      ← container başına max dosya sayısı
  Toplam per container: 10Mi × 5 = 50Mi
```

Rotation sonucu:
```
/var/log/pods/fiber-app_fiber-xxx_uid/fiber/
    ├── 0.log          ← aktif (containerd yazıyor)
    ├── 1.log          ← rotated (en son)
    ├── 2.log          ← rotated
    ├── 3.log          ← rotated
    └── 4.log          ← rotated (en eski, silinecek)

0.log dolunca: 4.log silinir, 3→4, 2→3, 1→2, 0→1, yeni 0.log açılır
```

### 15.2 Fluent Bit Rotation Yönetimi

Fluent Bit, rotation'ı `inotify` event + SQLite offset DB ile güvenli şekilde izler:

```
1. 0.log yazılıyor → Fluent Bit okur, offset = 8742 byte → tail.db kaydeder
2. Rotation: 0.log → 1.log (inode değişir)
3. Fluent Bit: inotify IN_MOVE_SELF event alır
4. Rotate_Wait=5 → 5 saniye bekler (rotation tamamlansın)
5. Yeni 0.log açılır, inode farklı → tail.db yeni inode ile sıfırdan okur
6. 1.log'un kalan kısmı da okunur (kayıp yok)
```

**Kritik konfigürasyon:**
```ini
[INPUT]
    Name              tail
    Rotate_Wait       5          ← rotation bekleme süresi (s)
    storage.type      filesystem ← offset DB disk'e yazılır
    DB                /var/log/flb-storage/tail.db
```

### 15.3 Fluent Bit Disk Buffer Rotation (Kendi Kendine)

```
/var/log/flb-storage/        ← storage.path
    ├── tail.db               ← offset SQLite
    └── <input-tag>.*.flb     ← buffer chunk dosyaları (flush sonrası silinir)
```

Chunk dosyaları: Fluentd'e başarıyla forward edilen chunk'lar Fluent Bit tarafından **otomatik silinir**. Buffer dolunca (`Mem_Buf_Limit`) en eski chunk'lar düşürülür (drop) — bu yüzden `Mem_Buf_Limit` makul tutulmalı.

### 15.4 Fluentd Buffer Chunk Yaşam Döngüsü

```
1. Fluent Bit'ten veri gelir → Fluentd memory/file buffer'a chunk yazar
2. flush_interval (5s) → chunk VictoriaLogs'a HTTP POST
3. HTTP 200 alınır → chunk dosyası silinir (otomatik, Fluentd tarafından)
4. HTTP başarısız → retry kuyruğuna alınır, exponential backoff
5. retry_max_times (17) tükenir → chunk drop edilir veya DLQ'ya yönlendirilir
```

---

## 16. Retention Yönetimi — 90 Gün Sonra Kim Temizler?

### 16.1 VictoriaLogs Otomatik Temizleme

VictoriaLogs'ta retention temizleme **dış bir cron job gerektirmez**:

```
--retentionPeriod=90d flag → VictoriaLogs başlangıçta okur

İç mekanizma:
  Background goroutine → her saat çalışır
  /vlogs/data/big/<YYYYMMDD>/ → partition tarihi kontrol edilir
  Bugün - 90 gün öncesi partition → os.RemoveAll() ile silinir
  indexdb → silinen partition'a ait index entry'leri de temizlenir
```

**Kimse müdahale etmez.** VictoriaLogs kendi yaşam döngüsünü yönetir.

### 16.2 PVC Boyutlandırma (90 Gün için)

Retention silme filesystem alanını serbest bırakır, PVC boyutu değişmez:

```
90 günlük sıkıştırılmış veri (POC yükünde):
  1.4 GB/gün × 90 gün ÷ 4 (sıkıştırma) ≈ 31.5 GB

Güvenlik marjı (%20): 31.5 × 1.2 ≈ 38 GB

Öneri: 50Gi PVC (küçük üretim, 90d retention için minimum)
```

Eğer PVC dolma tehlikesi varsa VictoriaLogs **yazma işlemini durdurur** (disk full → ingestion hata), retention silme işlemi yer açar ama PVC yetersizse açılan yer anlık dolar.

### 16.3 Container Log Dosyaları (Node Seviyesi)

Container log dosyaları **container runtime tarafından** otomatik rotate & silinir:

```
Node /var/log/pods/: container runtime yönetir (max 50Mi/container)
Kimse manuel temizlik yapması gerekmez.

Uyarı: Pod silinince /var/log/pods/<pod-uid>/ → runtime siler
       Fluent Bit bu dosyayı okumayı tamamlamış olmalı (Rotate_Wait + tail.db)
```

### 16.4 Fluentd Buffer Dosyaları

```
Normal durum    : Flush → HTTP 200 → chunk silinir (Fluentd otomatik)
VictoriaLogs down: Buffer birikir → total_limit_size dolana kadar
total_limit_size aşılınca: overflow_action=block → Fluent Bit'e backpressure
VictoriaLogs geri gelince: Biriken chunk'lar gönderilir → silinir
```

Manuel müdahale gerekmez. Yalnızca **total_limit_size** disk kotasını doğru ayarlamak kritiktir.

### 16.5 Arşiv (Soğuk Tier) — Opsiyonel

90 gün sonrası için S3/MinIO arşiv:

```bash
# vmbackup — VictoriaLogs dahili yedekleme aracı
# CronJob olarak çalışır, günlük snapshot alır

apiVersion: batch/v1
kind: CronJob
metadata:
  name: victorialogs-backup
  namespace: logging
spec:
  schedule: "0 2 * * *"    # her gece 02:00
  jobTemplate:
    spec:
      template:
        spec:
          containers:
          - name: vmbackup
            image: victoriametrics/vmbackup:latest
            args:
            - -storageDataPath=/vlogs
            - -snapshot.createURL=http://victoria-logs:9428/snapshot/create
            - -dst=s3://my-bucket/vlogs-backup/$(date +%Y/%m/%d)
```

**Kim siler?** S3 bucket lifecycle policy — örn. 1 yıl sonra Glacier, 3 yıl sonra sil. Kubernetes'in haberi olmaz.
