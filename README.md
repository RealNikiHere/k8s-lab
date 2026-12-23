# k8s-lab: Kubernetes с нуля на домашнем сервере

Лаборатория для закрытия самой частой дыры в вакансиях DevOps: Kubernetes
есть в 19 из 38 вакансий по СПб (`../other/job-market/spb-2026-12/report.md`),
у нас до этого - ноль.

Сервер: Debian 13, 4 ядра, 15.7 ГБ RAM, Docker 29.9.3. Кластер - **k3d**
(k3s в Docker): не трогает хостовые сервисы, не требует root, сносится одной
командой. Для интервью разница с k3s на «голом» хосте невелика, а риск для
рабочих сервисов нулевой.

## Что сделано (проверено 2026-12-08)

- Инструменты в `~/.local/bin` на сервере: `k3d v5.9.0` (k3s v1.35.5),
  `kubectl v1.37.3`, `helm v3.22.2`. Ставились без sudo.
- Кластер `lab`: 1 сервер + 2 агента, все `Ready`.
  Порты опубликованы только на loopback: `127.0.0.1:8088` (HTTP) и
  `127.0.0.1:8448` (HTTPS) через loadbalancer k3d.
- Приложение `whoami` в неймспейсе `app`: Deployment на 2 реплики,
  `RollingUpdate` с `maxUnavailable: 0`, readiness/liveness-пробы,
  requests/limits, Service и Ingress на хост `lab.local`.
- Проверка: `curl -H 'Host: lab.local' http://127.0.0.1:8088/` отдаёт
  страницу с именем пода, то есть Ingress и Service работают.

## Грабли, на которых учились

1. `kubectl apply` пачкой файлов через `-f -` не создал неймспейс до
   Deployment: применяй `namespace.yaml` отдельно (или `kubectl create ns`).
2. Пробы на `/health` у `traefik/whoami` давали `connection refused`: у образа
   нет такого эндпоинта. Смотри `kubectl logs` - там сразу видно
   `Starting up on port 8080`.
3. `containerPort: 80` был неверен: `traefik/whoami:v1.10.0` слушает **8080**.
   Симптом - `readiness probe failed: dial tcp 10.42.x.x:80: connect:
   connection refused` и `CrashLoopBackOff` из-за liveness.
4. Проверять надо `kubectl describe pod` (события) и `kubectl logs`, а не
   перезапускать деплой на удачу.

## Как поднять заново

```bash
# на сервере
export PATH=$HOME/.local/bin:$PATH
k3d cluster create lab --servers 1 --agents 2 \
  -p "127.0.0.1:8088:80@loadbalancer" -p "127.0.0.1:8448:443@loadbalancer" --wait
kubectl apply -f manifests/app/namespace.yaml
kubectl apply -f manifests/app/whoami.yaml
curl -H 'Host: lab.local' http://127.0.0.1:8088/
```

Снести: `k3d cluster delete lab`.

## Смотреть из браузера с ноутбука

Порты торчат только в loopback сервера, поэтому нужен проброс:

```bash
ssh -L 8088:127.0.0.1:8088 niki-server
```

и строка `127.0.0.1 lab.local` в `/etc/hosts` ноутбука, дальше
`http://lab.local:8088/`.

## Дальше (по плану `plan-uchyoby.md`)

1. Helm-чарт для whoami (или для файлового менеджера) с values dev/prod.
2. `kube-state-metrics` → Prometheus → алерт «под в CrashLoopBackOff»,
   проверить, что срабатывает при поломке образа.
3. RBAC: ServiceAccount + Role на чтение только своего неймспейса,
   проверить `kubectl auth can-i`.
4. Loki + Promtail: логи подов в Grafana.
5. Секреты из Vault вместо `Secret` в base64.

## Helm (2026-12-08)

Чарт `charts/whoami` - первый пункт чек-листа «Kubernetes для middle»
(`../../other/job-market/spb-2026-12/k8s-middle.md`).

Что умеет: `_helpers.tpl` с общими лейблами, values под окружения, пробы и
resources из values, conditional ingress, HPA по CPU (включается флагом),
NOTES с командами проверки.

Проверено на кластере `lab`, неймспейс `demo`, релиз `demo`:

```bash
helm lint charts/whoami
helm upgrade --install demo charts/whoami -n demo --set ingress.host=demo.local --wait
curl -H 'Host: demo.local' http://127.0.0.1:8088/
helm history demo -n demo
```

- Установка: 2 пода, Ingress `demo.local`, `helm history` = revision 1.
- Апгрейд `--set replicaCount=3`: revision 2, 3 пода.
- Откат `helm rollback demo 1`: revision 3, снова 2 пода, `spec.replicas=2`.
- **Неудачный апгрейд** `--set resources.limits.memory=1Mi` при
  `requests.memory=32Mi`: Kubernetes отвергает манифест
  (`must be less than or equal to memory limit`), релиз остаётся в статусе
  `failed` (revision 4), рабочие поды не трогаются - это и есть защита Helm.
- **OOM на старте:** `requests.memory=1Mi`, `limits.memory=2Mi` - под падает
  с `StartError`, в событиях `container init was OOM-killed (memory limit too
  low?)`, `restartCount=1`. Важно: это `StartError`, а не `OOMKilled` -
  контейнер умер на инициализации, поэтому `lastState.reason` другой.
  Правильный вывод для интервью: смотреть `kubectl describe` и события, а не
  только статус пода.

Состояние сейчас: релиз `demo` в ревизии 7, 2 пода `Running`, лимиты
`32Mi/64Mi`, приложение отвечает через Ingress.

## Argo CD и GitOps (2026-12-08)

Кластер тянет состояние из репозитория `https://github.com/RealNikiHere/k8s-lab`.

Установка Argo CD:

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace --wait
```

Грабли этой установки: под `argocd-redis` висел в `ContainerCreating`, потому
что образ тянется с `ecr-public.aws.com` и на домашнем канале не доезжает.
Лечится сменой образа на docker hub:

```bash
helm upgrade argocd argo/argo-cd -n argocd --reuse-values \
  --set redis.image.registry=docker.io \
  --set redis.image.repository=library/redis \
  --set redis.image.tag=7-alpine
```

Если до этого `helm install --wait` упал по таймауту, релиз останется в статусе
`failed`, и следующий `helm upgrade` скажет `another operation in progress` -
повторный `helm upgrade --reuse-values` это разблокирует.

Приложение (`manifests/argocd/application.yaml`):

```bash
kubectl apply -f manifests/argocd/application.yaml
kubectl -n argocd get application demo-gitops
```

Что проверено:

- **Автосинк:** `git push` с `replicaCount: 3` → Argo применил, реплик стало 3,
  ревизия в статусе = коммит `89b88e6`.
- **Self-heal:** `kubectl scale deploy ... --replicas=4` → Argo вернул 2
  (значение из git) в течение минуты, `sync=Synced health=Healthy`.
- **Prune:** включён, удалённое из git удаляется из кластера.

### Вход в UI через Ingress

`port-forward` неудобен: слушает только loopback сервера, и его надо держать
открытым. Поэтому Argo CD отдаётся тем же Traefik, что и приложение:

```bash
# Argo CD слушает HTTP, а не TLS: server.insecure=true
helm upgrade argocd argo/argo-cd -n argocd --reuse-values \
  --set "configs.params.server\.insecure=true"
kubectl apply -f manifests/argocd/ingress.yaml
```

Дальше с ноутбука:

```bash
ssh -L 8088:127.0.0.1:8088 niki-server      # держать открытым
echo "127.0.0.1 argocd.local" | sudo tee -a /etc/hosts
```

В браузере: `http://argocd.local:8088`. Логин `admin`, пароль:

```bash
ssh niki-server '~/.local/bin/kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo'
```

Проверено: `curl -H "Host: argocd.local" http://127.0.0.1:8088/` → `200`,
`/api/version` → `{"Version":"v3.6.4"}`.

Пароль после первого входа стоит сменить, а секрет - удалить.

## Алерты по кластеру (2026-12-08)

Мониторинг кластера - отдельно от домашнего Prometheus: в кластере свои
`kube-state-metrics` и Prometheus, чтобы правила можно было ломать без риска
для рабочего контура.

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm upgrade --install ksm prometheus-community/kube-state-metrics -n monitoring --create-namespace
helm upgrade --install prometheus prometheus-community/prometheus -n monitoring \
  -f manifests/monitoring/values-alerts.yaml --wait
```

Правило `KubePodCrashLooping` в `manifests/monitoring/values-alerts.yaml`:
`rate(kube_pod_container_status_restarts_total[5m]) > 0` с `for: 1m`.

Проверка (специально сломанный под):

```bash
kubectl create ns alert-demo
# Deployment с busybox, который сразу падает: command: ["sh","-c","exit 1"]
curl -s localhost:9091/api/v1/rules   | grep KubePodCrashLooping   # правило загружено
curl -s localhost:9091/api/v1/alerts  | grep crasher               # состояние
```

Что получилось по времени:

- под ушёл в `CrashLoopBackOff` через **45 секунд** после `apply`;
- правило появилось в `/api/v1/rules` сразу после старта Prometheus;
- алерт: `pending` через ~40 с, `firing` через **~90 с** (из них 60 с - `for`).

Дальше логично добавить Loki + Promtail и доставку в Telegram: в кластере
SOCKS-прокси хоста недоступен напрямую, нужен либо `telegram-proxy` как сервис
в кластере, либо Alertmanager через `host.k3d.internal:1081`.

## Эксплуатация: сеть, права, хранилище, логи (2026-12-23)

Каждый пункт закрыт манифестом в `manifests/` и проверен в CI на одноразовом
k3d (`scripts/ci-smoke.sh`, GitHub Actions run `51341455106`): от `k3d cluster
create` до запроса логов из Loki - зелёный.

### RBAC: ServiceAccount, Role, RoleBinding

`manifests/rbac/reader.yaml`: ServiceAccount `reader` в `app`, Role только на
чтение (`pods`, `services`, `endpoints`, `configmaps`, плюс `pods/log`) и
RoleBinding. Без ClusterRole и без `cluster-admin`.

```bash
kubectl auth can-i list pods --as=system:serviceaccount:app:reader -n app       # yes
kubectl auth can-i delete pods --as=system:serviceaccount:app:reader -n app     # no
kubectl auth can-i list pods --as=system:serviceaccount:app:reader -n default   # no
kubectl auth can-i list pods --as=system:serviceaccount:app:reader --all-namespaces
```

### Сеть: NetworkPolicy

`manifests/network/networkpolicy.yaml`: default-deny на весь входящий трафик в
`app` и отдельное разрешение на порт 8080 только из `kube-system` (там живёт
Traefik). Проверено: Ingress через Traefik по-прежнему отдаёт 200, а прямой
запрос из пода в другую реплику `whoami` блокируется.

### ConfigMap и Secret

`manifests/config/config.yaml`: ConfigMap `app-config`, Secret `app-secret`
(`stringData`), оба в `envFrom` пода `busybox`. Проверено: секрет читается из
кластера base64 (`lab-only-secret` в открытом виде), после `patch` ConfigMap и
`rollout restart` новые поды видят новое значение. Вывод для интервью: Secret
- это base64, а не шифрование, поэтому секреты - в Vault/External Secrets.

### StatefulSet и PVC

`manifests/storage/postgres.yaml`: StatefulSet `postgres` (1 реплика), headless
Service, `volumeClaimTemplates` 512Mi на storageClass `local-path`, пароль из
Secret. Проверено: таблица создана, `kubectl delete pod postgres-0`, новый
`postgres-0` поднялся с тем же PVC и данные на месте (`select count(*)` = 1).
Отличие от Deployment: стабильное имя пода и своё хранилище на под; базу в
кластере запускают StatefulSet'ом.

### PDB и drain

`manifests/app/pdb.yaml`: `minAvailable: 1` для `whoami`. Проверено:
`kubectl drain <нода> --ignore-daemonsets --delete-emptydir-data` вытесняет
поды с ноды (PDB не даёт убрать все реплики разом), затем `uncordon` возвращает
ноду; `whoami` остаётся Running в 2 экземплярах.

### HPA

В чарте `charts/whoami` флаг `hpa.enabled=true` создаёт `HorizontalPodAutoscaler`
(autoscaling/v2, CPU 50%, 2-5 реплик). Проверено: HPA создаётся рядом с
Deployment, приложение доступно через Ingress; без `metrics-server` в колонке
TARGETS будет `<unknown>`.

### Логи: Loki + Promtail + Grafana

`manifests/logging/values-{loki,promtail,grafana}.yaml`, версии чартов
зафиксированы (loki 7.7.0, promtail 6.17.1, grafana 10.5.15). Loki -
`SingleBinary` на файловом хранилище с PVC 1 GiB; без PVC под падает
`mkdir /var/loki: read-only file system` - грабли записаны. Promtail -
DaemonSet, читает `/var/log/pods` и отправляет в
`loki.monitoring.svc.cluster.local:3100`. Grafana смотрит в Prometheus и Loki
и открыта на `http://grafana.local:8088`. Проверено: `/api/health` = 200,
запрос `{namespace="app"}` в Loki возвращает строки `whoami` (`Starting up on
port 8080`).

```bash
helm repo add grafana https://grafana.github.io/helm-charts
helm upgrade --install loki grafana/loki -n monitoring -f manifests/logging/values-loki.yaml --wait
helm upgrade --install promtail grafana/promtail -n monitoring -f manifests/logging/values-promtail.yaml --wait
helm upgrade --install grafana grafana/grafana -n monitoring -f manifests/logging/values-grafana.yaml --wait
curl -H 'Host: grafana.local' http://127.0.0.1:8088/api/health
```

### Автодеплой: Argo CD app-of-apps

`manifests/argocd/lab-root.yaml` - корневое Application, которое смотрит в
`manifests/gitops/`; внутри Applications на `manifests/{app,rbac,network,config,storage}`
и helm-чарты логирования (multi-source, values берутся из этого же репозитория).
Применяется один раз:

```bash
kubectl apply -f manifests/argocd/lab-root.yaml
```

Дальше любой `git push` в `master` Argo сам доводит до кластера (`automated:
prune + selfHeal`), руками `kubectl apply` для этих манифестов не нужен.

### CI вместо ручного прогона

`.github/workflows/validate.yml`:

- `validate`: `helm lint`, `helm template`, `kubeconform -strict
  -ignore-missing-schemas` по всем манифестам и отрендеренному чарту;
- `smoke`: поднимает k3d (1 сервер + 2 агента), применяет манифесты, гоняет
  RBAC, NetworkPolicy, ConfigMap/Secret, StatefulSet с пересозданием пода,
  PDB+drain, Helm-чарт с HPA, Loki/Promtail/Grafana и запрос логов.

Скрипты: `scripts/ci-smoke.sh` (CI, без сервера) и `scripts/verify-lab.sh`
(то же на домашнем сервере, включая `kubectl top`).
