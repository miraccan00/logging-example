# k8s-central-logging — Implementation Plan

Tarih: 2026-05-02

## Genel Mimari Seçimler (onayını istiyorum)

1. **GELF transport: GELF TCP (TLS olmadan)**
   - UDP fragmentation ve loss riski yerine TCP. Production'da TLS eklenebilir.
   - Alternatif: stdout'a JSON yazıp Fluent Bit DaemonSet ile toplamak (decoupled, daha "cloud native"). İstersen bu yöne dönelim — biraz daha boilerplate var ama uygulama Graylog'u tanımıyor.

2. **Gateway API implementation: Traefik v3**
   - ingress-nginx yerine, kind ile çalışan, Gateway API GA destekleyen, HelmChart'ı stabil olan bir seçenek.
   - Alternatif: Envoy Gateway (resmi K8s projesi) — daha "official" ama biraz daha kompleks. Traefik'i tercih ediyorum, onaylar mısın?

3. **Storage: Longhorn (sen istedin)**
   - Kind cluster'da Longhorn için worker node'larda `open-iscsi` + `nfs-common` lazım. Kind node imajı bunları default olarak içermez → custom node image veya `extraMounts` + DaemonSet preflight gerek.
   - Kind için en temiz yol: `longhornio/longhorn-engine` ile uyumlu bir kind imajı kullanmak. Setup adımlarını README'ye yazacağım. Yine de `storageClassName: longhorn` üzerinden gideceğiz.

4. **HA topology** (production-ready, kaynak yoğun — kind'da çalıştırmak için RAM/CPU lazım):
   - MongoDB: 3-replica replicaset
   - OpenSearch: 3 master + 3 data (HA için min). Hafif tutmak istersek 3 birleşik node de olur.
   - Graylog: 3 replica
   - Toplam ~9 stateful pod. Kind'da en az 8GB RAM ayır.

---

## Görev 1 — fiber-test-app: Graylog'a log gönderme

- [ ] `cookiecutter-fiber-test-app/go.mod` → `github.com/Graylog2/go-gelf/v2/gelf` ve `log/slog` (built-in) kullan
- [ ] `internal/logger/logger.go` — yeni paket:
  - `slog.Handler` implementation; aynı anda stdout (JSON) + GELF TCP'ye yazar
  - Env vars: `GRAYLOG_HOST`, `GRAYLOG_PORT`, `LOG_LEVEL`, `SERVICE_NAME`, `ENVIRONMENT`
  - GRAYLOG_HOST boşsa graceful degrade (sadece stdout)
- [ ] `internal/handler/hello.go` — slog ile structured log
- [ ] `cmd/main.go` — logger init, fiber middleware ile request logging, graceful shutdown
- [ ] `Dockerfile` — değişiklik gerekmiyor (multi-stage)

## Görev 2 — kind cluster + Gateway API (Traefik)

- [ ] `k8s/kind-cluster-config.yaml`:
  - 1 control-plane + 2 workers
  - control-plane'de `extraPortMappings`: 80 → 80, 443 → 443
  - Worker'larda `extraMounts` for longhorn data
  - `kubeadmConfigPatches` ile control-plane'e ingress-ready label
- [ ] `k8s/gateway/` — Traefik install:
  - `traefik-values.yaml` (ports, providers.kubernetesGateway enabled)
  - `gatewayclass.yaml` + `gateway.yaml` (HTTP listener :80, host bazlı routing)
- [ ] `k8s/gateway/httproutes/`:
  - `graylog-httproute.yaml` → host `graylog.local` → graylog svc :9000
  - `fiber-httproute.yaml` → host `fiber.local` → fiber svc :8080
- [ ] README'de `/etc/hosts` örneği

## Görev 3 — graylog-chart values (HA + Longhorn)

- [ ] `k8s/graylog-chart/`:
  - [ ] `secrets.yaml` (template) — root password sha2, password secret, MongoDB users, OpenSearch admin
  - [ ] `mongodb-values.yaml` — Bitnami MongoDB chart, architecture: replicaset, replicaCount: 3, persistence Longhorn 20Gi, resources limits, podAntiAffinity
  - [ ] `opensearch-values.yaml` — opensearch-project/opensearch chart, masters 3 + data 3 (veya 3 unified), persistence Longhorn 50Gi, security plugin enabled, podAntiAffinity, JVM heap = pod memory / 2
  - [ ] `graylog-values.yaml` — Graylog2/graylog chart, replicaCount: 3, externalUri, mongodb.uri (replicaset connection string), opensearch.host, podDisruptionBudget, podAntiAffinity, GELF TCP input via journal/init plugin or post-install ContentPack
  - [ ] `install.md` — sırayla helm repo add + install adımları, longhorn install, secret oluşturma, host dosya örneği

## Görev 4 — Top-level README

- [ ] `README.md`:
  - Mimari şeması (fiber-app → GELF TCP → graylog → opensearch / mongodb)
  - Adım adım kurulum (kind → longhorn → mongodb → opensearch → graylog → gateway → fiber-app)
  - Smoke test (curl fiber.local/hello → graylog UI'da görünmeli)
  - Troubleshoot bölümü

---

## Doğrulama (Görev 4 bitince)

- [ ] `helm template` ile values.yaml syntax kontrolü
- [ ] `kubeval` veya `kubeconform` ile manifestler valid mi
- [ ] `go build` fiber app derleniyor mu
- [ ] Tüm yamlları `yamllint` ile geçir

---

## Açık sorular

1. Graylog için TLS aktif mi olsun? (cert-manager + self-signed) Yoksa local için HTTP yeterli mi?
2. Fiber app loglarını GELF TCP **direkt** mi gönderelim, yoksa stdout → Fluent Bit DaemonSet → Graylog GELF input mü? Direkt daha basit, DaemonSet daha "production".
3. OpenSearch 3 master + 3 data ayrı mı, yoksa 3 unified node mu (kind'da kaynak tasarrufu)?
4. Replicacount: production-ready dedin ama HA + kind kaynak ihtiyacı çok. Helm values'larda comment olarak `dev` ve `prod` toggle'lar koyayım mı?

---

## Review Notes

### Verilen Kararlar (kullanıcı onayı sonrası)

- **Log path**: stdout JSON → Fluent Bit DaemonSet → Graylog GELF TCP. App, Graylog'u tanımıyor.
- **Gateway**: Traefik v3 (Gateway API GA)
- **Storage**: Longhorn (`storageClass: longhorn`), kind worker'larında open-iscsi gerekli
- **TLS**: kapalı (local dev), production sertleştirme `install.md`'de TODO
- **OpenSearch**: 3 unified node (kind kaynak tasarrufu, hâlâ HA)
- **Dev/prod toggle**: her values.yaml'ın altında `DEV TOGGLE` yorum bloğu

### Ne Yapıldı

| # | Görev | Dosyalar |
|---|---|---|
| 1 | Fiber app structured logging | `cookiecutter-fiber-test-app/{cmd/main.go, internal/logger/logger.go, internal/middleware/logging.go, internal/handler/hello.go, go.mod, Dockerfile}` |
| 2 | Fiber app k8s manifests | `k8s/fiber-app/{namespace, configmap, deployment, service, httproute}.yaml` |
| 3 | Kind cluster config | `k8s/kind-cluster-config.yaml` (1 control + 3 worker, port 80/443) |
| 4 | Traefik Gateway API | `k8s/gateway/{namespace.yaml, traefik-values.yaml, gateway.yaml}` |
| 5 | Fluent Bit DaemonSet | `k8s/fluent-bit/{namespace.yaml, fluent-bit-values.yaml}` |
| 6 | Graylog HA stack | `k8s/graylog-chart/{namespace, secrets}.yaml + {mongodb, opensearch, graylog}-values.yaml + httproute.yaml + install.md` |
| 7 | Top-level README | `README.md` |

### Dikkat Edilmesi Gerekenler (Kullanıcı için)

1. **Imaj adını değiştir**: `k8s/fiber-app/deployment.yaml` içinde `miraccan00/hellofiber:latest` var → kendi Dockerhub kullanıcına göre güncelle veya kind'a load et.
2. **Secrets**: `k8s/graylog-chart/secrets.yaml`'daki `REPLACE_ME_*` placeholder'larını gerçek değerlerle güncelle.
3. **Longhorn Linux only**: Windows host'tan kind içine `/dev` mount edilse de, Longhorn'un iSCSI gereksinimi kind node imajında yok. WSL2/Linux'ta veya custom kind imajıyla çalışır. Çalışmazsa `storageClass: longhorn` → `standard` (local-path) yap.
4. **Graylog GELF TCP input** Helm chart kurulumda otomatik açılmıyor — UI'dan manuel açman gerekiyor (install.md adım 6).
5. **Service adı**: Graylog official chart `graylog` veya `graylog-web` adlı service yaratabiliyor; HTTPRoute apply etmeden önce `kubectl -n graylog get svc` ile doğrula, gerekirse `httproute.yaml` içinde `backendRefs.name` güncelle.
6. **Kaynak**: HA mode ~14Gi RAM ister, kind çalıştırdığın host'ta yeterli olmazsa values.yaml'lardaki DEV TOGGLE bloğunu uygula.

### Doğrulanmadı (yapılması gereken)

- [ ] `go build ./...` fiber app derleniyor mu
- [ ] `helm template` ile values syntax kontrolü
- [ ] Gerçek kind cluster'da end-to-end smoke test
- [ ] IDE Dockerfile CVE uyarısı `golang:1.23-alpine` + `distroless/static-debian12` ile büyük ölçüde çözüldü (kullanıcı `docker scout` ile doğrulayabilir)

---

# POC 2 — Fluent Bit → Fluentd → VictoriaLogs

Tarih: 2026-05-06

## Amaç
Mevcut `graylog` ns'deki Graylog stack'i (MongoDB+OpenSearch+Graylog) ile karşılaştırmak için
ikinci bir log backend'i (VictoriaLogs) kurmak. POC sonunda hangisinin tutulacağına karar verilecek.

## Mimari
```
[ demo-app pod ]                           [ logging ns                              ]
   stdout JSON                                  ┌──────────┐    forward
       ↓                                        │ fluentd  │ ←──────────────┐
[ /var/log/containers/*.log ]                   │  :24224  │                │
                                                └────┬─────┘                │
                                                     │ HTTP POST            │
                                                     │ /insert/jsonline     │
                                                     ↓                      │
                                                ┌──────────┐                │
                                                │ victoria │                │
                                                │  -logs   │                │
                                                │  :9428   │                │
                                                └──────────┘                │
                                                                            │
[ kube-system, logging exclude ] ← her node'da: fluent-bit DaemonSet ───────┤
                                              dual output:                  │
                                              1) GELF → graylog (mevcut)    │
                                              2) forward → fluentd ─────────┘
```

## Namespace Stratejisi
- `graylog` (mevcut): Graylog stack — değişmiyor, karşılaştırma için ayakta kalsın
- `logging` (mevcut): Fluent Bit DaemonSet zaten orada → VictoriaLogs + Fluentd ekleyeceğiz
- `demo` (yeni): basit Go app, log üreteci

## Görevler

- [ ] `k8s/victoria-logs/victoria-logs.yaml` — Deployment + PVC (5Gi) + Service `:9428`
- [ ] `k8s/fluentd/fluentd-config.yaml` — ConfigMap: forward input :24224, http output → VL `/insert/jsonline?_stream_fields=kubernetes_namespace,kubernetes_container&_msg_field=log&_time_field=time`
- [ ] `k8s/fluentd/fluentd-deployment.yaml` — Deployment + Service `:24224` + ServiceAccount + RBAC (kubernetes metadata için)
- [ ] `k8s/fluent-bit/fluent-bit-values.yaml` — `[OUTPUT] Name forward` ekle (hedef: `fluentd.logging.svc.cluster.local:24224`); GELF output dursun (dual)
- [ ] `k8s/demo-app/namespace.yaml` + `deployment.yaml` — `demo` ns
- [ ] `cmd/log-generator/main.go` — `slog.NewJSONHandler(os.Stdout, ...)`, her 5 sn bir log + HTTP `/log?msg=...` endpoint
- [ ] `cmd/log-generator/Dockerfile` — distroless/static
- [ ] `init.sh` — `install_victoria_logs()`, `install_fluentd_aggregator()`, `deploy_demo_app()` fonksiyonları + main akışına ekle

## Doğrulama Adımları

- [ ] `kubectl -n logging get pods` → fluent-bit, fluentd, victoria-logs hepsi Running
- [ ] `kubectl -n logging port-forward svc/victoria-logs 9428:9428` + tarayıcıdan `http://localhost:9428/select/vmui` → UI açılıyor
- [ ] `kubectl -n logging logs deploy/fluentd | grep -i error` → boş olmalı
- [ ] Demo app log üretiyor: `kubectl -n demo logs deploy/log-generator --tail=10`
- [ ] VL'de log görünüyor: VMUI'dan `kubernetes_namespace:demo` query
- [ ] Graylog'da da aynı log var mı (dual output sağlamı): Graylog UI

## Açık Karar

Demo app olarak mevcut `fiber-test-app` yeterli — yine slog JSON yazıyor, fakat
"basit bir go app" istediğin için yeni minimal bir tane yazacağım (fiber gerek yok, std lib).
Karşılaştırma kolaylığı için `demo-app` adıyla `demo` namespace'inde olacak.
