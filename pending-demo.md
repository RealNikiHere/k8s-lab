# Pending: три причины, воспроизведённые вживую

Демо 2026-12-08 в кластере `lab`. Каждый случай воспроизведён, снят текст
событий, потом убран. Неймспейс `pending-demo` удалён полностью.

## 1. Не хватает ресурсов

Запрос памяти больше, чем есть на любой ноде:

```yaml
resources: {requests: {memory: 100Gi}}
```

Событие:

```
Warning FailedScheduling  0/3 nodes are available: 3 Insufficient memory.
```

Что делать: уменьшить `requests.memory`, либо добавить ноду/ресурсы. Помнить:
планировщик смотрит именно на `requests`, а не на реальное потребление.

## 2. Taints на нодах (или affinity не сошёлся)

Taint - метка на ноде «не размещай здесь поды без явного разрешения».
Toleration у пода - это разрешение. Обратная история - `nodeSelector`/affinity:
под сам требует конкретную ноду.

Демо: пометил все три ноды `dedicated=pending-demo:NoSchedule`, под без
toleration:

```
Warning FailedScheduling  0/3 nodes are available: 3 node(s) had untolerated taint(s).
```

Что делать: либо toleration в поде, либо снять taint:

```bash
kubectl taint node <нода> dedicated-           # снять
kubectl taint node <нода> key=value:NoSchedule  # поставить
```

Если причина в affinity - событие будет `didn't match node affinity` или
`didn't match Pod's node affinity/selector`.

## 3. Не привязался диск (PVC)

PVC - заявка на диск, StorageClass - «кто его выдаст», PV - сам том.
Пока PVC не привязан, под ждёт.

Демо: PVC со ссылкой на несуществующий класс:

```yaml
storageClassName: nonexistent-class
```

```
Warning FailedScheduling  0/3 nodes are available: pod has unbound immediate PersistentVolumeClaims.
NAME        STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS
need-disk   Pending                                      nonexistent-class
```

Что делать: посмотреть `kubectl get pvc` (статус `Pending`), проверить имя
класса `kubectl get storageclass`, наличие провижионера и квоты.

## Алгоритм диагностики (порядок)

```bash
kubectl -n <ns> get pod <pod> -o wide          # на какой ноде, или <none>
kubectl -n <ns> describe pod <pod>             # секция Events - главный источник
kubectl get events --sort-by=.lastTimestamp    # общий поток событий
kubectl describe node <нода>                   # Allocatable vs Allocated, taints
kubectl get pvc -n <ns>                        # если под с диском
```

Читать события сверху вниз: `FailedScheduling` даёт причину одной фразой
(`Insufficient memory`, `untolerated taint`, `unbound ... PersistentVolumeClaims`),
дальше `describe node`/`get pvc` уточняет.

## Почему это спрашивают

`Pending` - единственный статус, где под **никогда не запускался**, и по
событию сразу видно, виноват ли размер заявки, правила размещения или диск.
Кто отвечает «нет ресурсов» и останавливается - знает одну треть.
