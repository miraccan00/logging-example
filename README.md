# k8s-central-logging

Kind cluster üzerinde HA Graylog log toplama stack'i + örnek bir Go Fiber uygulaması.

## Mimari

```
┌──────────────────┐  stdout JSON   ┌──────────────────┐  GELF TCP  ┌──────────────────┐
│   fiber-test-app │ ─────────────► │   Fluent Bit     │ ─────────► │     Graylog      │
│  (slog + fiber)  │  /var/log/...  │   (DaemonSet)    │   :12201   │   (3 replica)    │
└──────────────────┘                └──────────────────┘            └────────┬─────────┘
                                                                             │
                                                            ┌────────────────┼────────────────┐
                                                            ▼                                 ▼
                                                  ┌──────────────────┐              ┌──────────────────┐
                                                  │     MongoDB      │              │    OpenSearch    │
                                                  │  (3-rs replicaset)│              │   (3 nodes)      │
                                                  └──────────────────┘              └──────────────────┘

                                  ┌──────────────────┐
                          host -> │  Traefik Gateway │ -> http://graylog.local
                          80/443  │  (Gateway API)   │ -> http://fiber.local
                                  └──────────────────┘
```

## Repo Yapısı

```
.
├── cookiecutter-fiber-test-app/   # Go Fiber app (slog → stdout JSON)
└── k8s/
    ├── kind-cluster-config.yaml   # 1 control + 3 worker, port 80/443 expose
    ├── fiber-app/                 # Deployment, Service, HTTPRoute
    ├── gateway/                   # Traefik values + Gateway + GatewayClass
    ├── fluent-bit/                # DaemonSet (logları → Graylog GELF)
    └── graylog-chart/             # MongoDB + OpenSearch + Graylog values (HA, Longhorn)
```

## Hızlı Kurulum

```bash
# 1) Kind cluster'ı ayağa kaldır
kind create cluster --name central-logging --config k8s/kind-cluster-config.yaml

# 2) Gateway API CRD'leri (Traefik bunlara bağımlı)
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.0/standard-install.yaml

# 3) Longhorn (storage)
helm repo add longhorn https://charts.longhorn.io
kubectl create namespace longhorn-system
helm install longhorn longhorn/longhorn -n longhorn-system

# 4) Traefik (Gateway)
kubectl apply -f k8s/gateway/namespace.yaml
helm repo add traefik https://traefik.github.io/charts
helm install traefik traefik/traefik -n gateway -f k8s/gateway/traefik-values.yaml
kubectl apply -f k8s/gateway/gateway.yaml

# 5) Graylog stack (sıralama önemli — bkz. k8s/graylog-chart/install.md)
kubectl apply -f k8s/graylog-chart/namespace.yaml
kubectl apply -f k8s/graylog-chart/secrets.yaml   # GERÇEK değerlerle güncelle!

helm repo add bitnami https://charts.bitnami.com/bitnami
helm install mongodb bitnami/mongodb -n graylog -f k8s/graylog-chart/mongodb-values.yaml

helm repo add opensearch https://opensearch-project.github.io/helm-charts/
helm install opensearch opensearch/opensearch -n graylog -f k8s/graylog-chart/opensearch-values.yaml

helm repo add graylog https://charts.graylog2.org
helm install graylog graylog/graylog -n graylog -f k8s/graylog-chart/graylog-values.yaml

kubectl apply -f k8s/graylog-chart/httproute.yaml

# 6) Fluent Bit
kubectl apply -f k8s/fluent-bit/namespace.yaml
helm repo add fluent https://fluent.github.io/helm-charts
helm install fluent-bit fluent/fluent-bit -n logging -f k8s/fluent-bit/fluent-bit-values.yaml

# 7) Fiber app (önce imajı build/push etmen veya kind load yapman lazım)
docker build -t miraccan00/hellofiber:latest cookiecutter-fiber-test-app/
kind load docker-image miraccan00/hellofiber:latest --name central-logging

kubectl apply -f k8s/fiber-app/namespace.yaml
kubectl apply -f k8s/fiber-app/configmap.yaml
kubectl apply -f k8s/fiber-app/deployment.yaml
kubectl apply -f k8s/fiber-app/service.yaml
kubectl apply -f k8s/fiber-app/httproute.yaml
```

## Host Dosyası

Windows: `C:\Windows\System32\drivers\etc\hosts`
Linux/Mac: `/etc/hosts`

```
127.0.0.1 graylog.local
127.0.0.1 fiber.local
```

## Doğrulama

```bash
# Fiber app'a istek at — log üret
curl http://fiber.local/hello?name=mirac

# Fluent Bit toplandı mı?
kubectl -n logging logs -l app.kubernetes.io/name=fluent-bit --tail=20

# Graylog UI
# http://graylog.local → admin / <root password>
# Sol menüden "Search" → son 5 dakikayı seç → fiber-test-app loglarını gör
```

## Kaynak Gereksinimi (HA modunda)

| Bileşen      | Replicas | RAM/req | CPU/req |
|--------------|----------|---------|---------|
| Graylog      | 3        | 2Gi     | 500m    |
| MongoDB      | 3        | 512Mi   | 250m    |
| OpenSearch   | 3        | 2Gi     | 500m    |
| Fluent Bit   | DS       | 100Mi   | 50m     |
| Traefik      | 1        | 128Mi   | 100m    |
| **Toplam**   | **~14**  | ~14Gi   | ~4 vCPU |

Kind için min **16GB RAM** öneririm. Daha azı varsa her values.yaml'daki
`DEV TOGGLE` yorumlarını uygulayıp single-replica moda geç.

## Sorun Giderme

- **Graylog `/healthz` 503**: MongoDB veya OpenSearch'e bağlanamıyor.
  `kubectl -n graylog logs graylog-0` ile bağlantı hatasına bak.
- **OpenSearch master election fail**: `minimumMasterNodes: 2`, 3 pod READY olana
  kadar bekler. `kubectl -n graylog get pods -w`.
- **Longhorn pod'lar pending**: Worker'larda `open-iscsi` yok demektir.
  `local-path` storage class'a geç.
- **Fluent Bit log akmıyor**: `kubectl -n graylog get svc graylog | grep 12201`
  → port açık mı? Graylog UI'da GELF TCP input launch ettin mi?
- **Gateway API HTTPRoute attached değil**: Gateway'in `allowedRoutes.namespaces.from: All`
  olduğunu doğrula; Traefik chart'ında `providers.kubernetesGateway.enabled: true` mu?

## Yol Haritası

- [ ] cert-manager + TLS (graylog.local için self-signed)
- [ ] OpenSearch ISM policy → index rotation/retention
- [ ] Graylog content pack ile GELF input + stream + dashboard otomasyonu
- [ ] Prometheus + Grafana dashboard'ları
- [ ] Velero backup (MongoDB + OpenSearch snapshot)
