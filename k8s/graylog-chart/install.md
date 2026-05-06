# Graylog HA Stack — Install Guide

Sıralama önemli: **Longhorn → MongoDB → OpenSearch → Graylog → HTTPRoute**.
Graylog ayağa kalkmadan önce MongoDB ve OpenSearch READY olmalı.

## 0) Prereq — Longhorn StorageClass

Eğer Longhorn yoksa kur:

```bash
helm repo add longhorn https://charts.longhorn.io
helm repo update
kubectl create namespace longhorn-system
helm install longhorn longhorn/longhorn \
  --namespace longhorn-system \
  --set defaultSettings.defaultDataPath="/var/lib/longhorn"

# Doğrula
kubectl -n longhorn-system get pods
kubectl get sc longhorn
```

> **Not:** Kind cluster'ında Longhorn için worker node'larda `open-iscsi` paketi
> ve `iscsi_tcp` modül yüklü olmalı. Yoksa `local-path` storage class'ına geç:
> her values.yaml'da `storageClass: longhorn` → `storageClass: standard` yap.

## 1) Namespace + Secrets

```bash
kubectl apply -f namespace.yaml

# Secret'ları gerçek değerlerle güncelle (secrets.yaml içindeki yorumlara bak)
# Sonra apply et:
kubectl apply -f secrets.yaml
```

## 2) MongoDB (3-replica replicaset)

```bash
helm repo add bitnami https://charts.bitnami.com/bitnami
helm repo update

helm install mongodb bitnami/mongodb \
  -n graylog \
  -f mongodb-values.yaml \
  --version 16.x.x

# Bekle — 3 replica STS Ready olmalı
kubectl -n graylog rollout status statefulset/mongodb --timeout=300s
```

## 3) OpenSearch (3 unified node)

```bash
helm repo add opensearch https://opensearch-project.github.io/helm-charts/
helm repo update

helm install opensearch opensearch/opensearch \
  -n graylog \
  -f opensearch-values.yaml

kubectl -n graylog rollout status statefulset/opensearch-cluster-master --timeout=600s

# Cluster health — green olmalı (sarı da OK, replica yok demek)
kubectl -n graylog exec opensearch-cluster-master-0 -- \
  curl -s -k -u admin:Admin@1234! https://localhost:9200/_cluster/health?pretty
```

## 4) Graylog (3 replica)

```bash
helm repo add graylog https://charts.graylog2.org
helm repo update

helm install graylog graylog/graylog \
  -n graylog \
  -f graylog-values.yaml

# Graylog ilk açılışta migrasyonlar koşturur, 2-3 dakika sürebilir
kubectl -n graylog rollout status statefulset/graylog --timeout=600s
```

## 5) HTTPRoute (Gateway üzerinden UI erişimi)

Gateway namespace'i ve `central-gateway` Gateway'i kurulu olmalı (bkz. `k8s/gateway/`).

```bash
kubectl apply -f httproute.yaml

# /etc/hosts (Windows: C:\Windows\System32\drivers\etc\hosts) ekle:
# 127.0.0.1 graylog.local fiber.local

# Test
curl -I http://graylog.local/
# 200 / 302 dönmesi beklenir
```

## 6) GELF Input'u Aç

Graylog UI ilk girişte:

1. Login: `admin` / `<root_password>` (secrets.yaml'da hash ettiğin password)
2. **System → Inputs → Select input: "GELF TCP" → Launch new input**
3. Title: `fluent-bit-gelf-tcp`, Bind: `0.0.0.0`, Port: `12201`, **Save**

> Otomatize etmek için: bir `ContentPack` JSON yazıp `graylog/graylog` chart'ının
> `bootstrap` job'una pass et. Bu örnek manuel UI açar.

## Doğrulama

```bash
# Fluent Bit'in mesajları forward ettiğini gör
kubectl -n logging logs -l app.kubernetes.io/name=fluent-bit --tail=20

# Graylog journal'da mesaj sayısı artmalı
kubectl -n graylog logs graylog-0 | grep -i "journal"

# UI'da Search → Last 5 minutes → fiber-test-app loglarını gör
```

## Production Sertleştirme TODO

- [ ] cert-manager + Let's Encrypt → Graylog UI HTTPS
- [ ] OpenSearch transport TLS sertifikalarını kendi CA'nla üret (demo certs YOK)
- [ ] MongoDB TLS
- [ ] NetworkPolicy: sadece graylog → mongodb / opensearch
- [ ] PrometheusRule + Grafana dashboard
- [ ] Sealed-secrets / external-secrets ile credentials
- [ ] Backup: Velero veya OpenSearch snapshot repository (S3)
- [ ] Index rotation: Graylog default'tan agresif tutma
