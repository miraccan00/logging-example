# k8s-central-logging — Claude Code Kılavuzu

## Proje Özeti
Kind (Kubernetes in Docker) üzerinde çalışan merkezi log toplama altyapısı.
**Log akışı:** Uygulama stdout → Fluent Bit (DaemonSet) → Fluentd (aggregator) → VictoriaLogs

## Mimari

```
[K8s Podlar]          [Dış VM'ler (Vagrant)]
    │                        │
Fluent Bit              Fluent Bit
(DaemonSet)          (VM'de kurulu)
    │                        │
    └──────── Fluentd ────────┘
           (logging ns, port 24224)
                  │
            VictoriaLogs
           (logging ns, port 9428)
                  │
            vmui + LogsQL
```

## Namespace Haritası

| Namespace  | İçerik |
|------------|--------|
| `logging`  | Fluent Bit, Fluentd, VictoriaLogs |
| `db`       | PostgreSQL (K8s içi) |
| `fiber-app`| Go Fiber test uygulaması |
| `demo`     | log-generator (test log üretici) |
| `gateway`  | Traefik (Gateway API) |
| `graylog`  | Graylog + OpenSearch + MongoDB (alternatif stack) |

## Kritik Servis Endpoint'leri

| Servis | FQDN | Port | Protokol |
|--------|------|------|----------|
| Fluentd | `fluentd.logging.svc.cluster.local` | 24224 | forward (tcp) |
| VictoriaLogs | `victoria-logs.logging.svc.cluster.local` | 9428 | HTTP |
| VictoriaLogs UI | port-forward ile | 9428 | `/select/vmui` |

## Sık Kullanılan Komutlar

```bash
# Cluster kurulumu (ilk defa)
bash init.sh

# Yalnızca VictoriaLogs stack'i (Graylog olmadan)
bash setup-victorialogs.sh

# VictoriaLogs UI'a eriş
kubectl port-forward -n logging svc/victoria-logs 9428:9428
# → http://localhost:9428/select/vmui

# Fluentd'i dış kaynaklara aç (Vagrant VM için)
kubectl port-forward --address 0.0.0.0 -n logging svc/fluentd 24224:24224

# Log akışını takip et
kubectl logs -n logging -l app.kubernetes.io/name=fluentd -f
kubectl logs -n logging -l app.kubernetes.io/name=fluent-bit -f

# Fluentd config reload (pod yeniden başlatır)
kubectl rollout restart -n logging deployment/fluentd

# VictoriaLogs'ta log sorgula
curl -G "http://localhost:9428/select/logsql/query" \
  --data-urlencode 'query=_stream:{severity="ERROR"}' \
  --data-urlencode 'limit=20'
```

## Dosya Yapısı

```
k8s/
├── kind-cluster-config.yaml   # Kind cluster: 1 cp + 3 worker, port mappings
├── fluent-bit/
│   └── fluent-bit-values.yaml # Helm DaemonSet values (tag: kube.<ns>.<pod>.<container>)
├── fluentd/
│   ├── fluentd-deployment.yaml
│   ├── fluentd-config.yaml    # fluent.conf: kube.** ve vagrant.** routing
│   └── fluentd-nodeport.yaml  # Dış erişim için NodePort (nodePort: 31224)
├── victoria-logs/
│   └── victoria-logs.yaml     # Deployment + PVC(5Gi) + ClusterIP Service
├── db/
│   └── postgres.yaml          # PostgreSQL 16-alpine StatefulSet
└── ...

vagrant/
├── Vagrantfile                # ubuntu/jammy64, IP: 10.10.1.10
└── provision/
    └── setup.sh               # PostgreSQL 16 + Fluent Bit kurulumu
```

## Fluentd Log Tag Kuralları

| Tag Pattern | Kaynak | VictoriaLogs Stream Fields |
|-------------|--------|---------------------------|
| `kube.**` | K8s pod'ları (Fluent Bit DaemonSet) | `kubernetes.namespace_name`, `kubernetes.container_name`, `severity` |
| `vagrant.**` | Dış VM'ler (Fluent Bit on VM) | `host`, `app`, `severity` |
| `**` (diğer) | Stdout'a düşer, VictoriaLogs'a gitmez | — |

## Vagrant VM (Dış Log Kaynağı)

**IP:** 10.10.1.10  
**Fluentd hedef:** 10.10.1.1:24224 (VirtualBox host adapter)

```bash
# VM'yi başlatmadan önce host'ta:
kubectl port-forward --address 0.0.0.0 -n logging svc/fluentd 24224:24224 &

# VM'yi başlat
cd vagrant && vagrant up

# VM içinde log kontrolü
vagrant ssh -c "journalctl -u fluent-bit -f"
vagrant ssh -c "tail -f /var/log/postgresql/*.log"
```

## VictoriaLogs LogsQL Örnek Sorgular

```
# Tüm ERROR seviyesi loglar
_stream:{severity="ERROR"}

# Vagrant PostgreSQL logları
_stream:{app="postgresql",host="vagrant-postgresql"}

# K8s namespace bazlı
_stream:{kubernetes.namespace_name="fiber-app"}

# Son 1 saatin ERROR'ları
_stream:{severity="ERROR"} | last 1h

# Belirli metni içerenler
_stream:{} "connection refused"
```

## Bilinen Kısıtlamalar / Gotcha'lar

- **Kind + NodePort:** `extraPortMappings` sadece cluster oluşturulurken etkili olur. Mevcut cluster için `kubectl port-forward` kullan.
- **VictoriaLogs PVC:** `ReadWriteOnce` + `Recreate` strategy — pod güncellemesi sırasında kısa downtime yaşanır.
- **Fluentd kube.** filter:** Yalnızca `kube.**` tag'li kayıtlara uygulanır; vagrant logları ayrı filtreye sahip.
- **MongoDB auth:** `init.sh` secrets'ı idempotent yönetir — mevcut K8s secret varsa şifreyi yeniden üretme.
- **PostgreSQL log erişimi:** Fluent Bit kullanıcısı `adm` grubunda olmalı (`/var/log/postgresql/` izni için).

## Geliştirme Akışı

1. K8s manifest değiştir → `kubectl apply -f k8s/<component>/`
2. Fluentd config değiştir → `kubectl apply -f k8s/fluentd/fluentd-config.yaml && kubectl rollout restart -n logging deployment/fluentd`
3. Yeni dış kaynak ekle → `vagrant/` altında yeni dizin, aynı Fluent Bit pattern'ini kullan (tag: `vagrant.<app>`)
