# Kubernetes: 10 вопросов с ответами

Шпаргалка к лаборатории `k8s-lab`. Ответы короткие - как отвечать вслух, а не
как в учебнике.

## 1. Pod и Deployment

`Pod` - один запущенный контейнер (или группа, живущая вместе). Созданный
руками Pod не перезапускается после падения. `Deployment` - надзиратель:
«должно быть N копий вот такого Pod», создаёт Podы, перезапускает упавшие,
заменяет их при обновлении. Цепочка: Deployment → ReplicaSet → Pod.
Руками Podы создают только для отладки.

## 2. replicas и HPA

`replicas: 2` - фиксированное число копий. HPA - авторегулятор: держит
диапазон (`minReplicas`-`maxReplicas`) и добавляет копии при росте CPU или
своей метрики. HPA требует metrics-server и `requests.cpu`: процент считается
от requests, без него HPA не работает.

## 3. Readiness и liveness

- readiness: «готов принимать трафик?» - нет, значит под убирают из Service,
  но **не перезапускают**;
- liveness: «жив?» - нет, значит **перезапускают** контейнер;
- startup: «успел запуститься?» - защищает медленный старт от liveness.

Проверка базы в liveness - ошибка: база моргнула, все поды разом
перезапустились, и пока они поднимаются, трафик теряется. Зависимости - только
в readiness.

## 4. Под в Pending

Планировщик не нашёл, куда поставить:

- нет ресурсов - в `kubectl describe pod` событие `Insufficient cpu/memory`;
- taints или affinity - событие `had untolerated taint`, `didn't match node affinity`;
- PVC не привязан - событие `pod has unbound immediate PersistentVolumeClaims`.

Команды: `describe pod`, `get events --sort-by=.lastTimestamp`, `describe node`.

## 5. CrashLoopBackOff

Контейнер стартует и падает, Kubernetes ждёт и пробует снова с растущей паузой.
Смотреть: `kubectl logs <pod>`, `kubectl logs <pod> --previous` (логи прошлого
запуска - если текущий уже перезапустился и пуст), `kubectl describe pod`
(секции `Last State`, `Reason`, `Exit Code`), `kubectl get events`.

## 6. OOM

`describe` → `Last State: Terminated, Reason: OOMKilled, Exit Code: 137`.
Падает по памяти - поднимать `limits.memory`. Висит в Pending с
`Insufficient memory` - править `requests.memory`. `requests` ≤ `limits`.
Отдельный случай из лаборатории: при лимите 2Mi под умер на старте, статус
`StartError`, в событиях `container init was OOM-killed` - это не `OOMKilled`,
потому что контейнер не успел инициализироваться.

## 7. Service и Ingress

IP пода меняется при перезапуске, поэтому ходят через `Service`: постоянное
имя и IP, находит поды по `labels`. Типы: `ClusterIP` (внутри),
`NodePort` (наружу через порт ноды), `LoadBalancer` (внешний балансировщик от
облака). `Ingress` - HTTP-маршрутизация по именам и путям через общий
контроллер: «demo.local → сервис demo-whoami». Один контроллер обслуживает
много приложений на одном 80/443.

## 8. Namespace и labels

`namespace` - папка с изоляцией: свои имена, квоты, права. `labels` - метки
для выборки и связей (Service находит поды по labels). Namespace отвечает на
«где лежит», labels - на «к чему относится».

## 9. Откат

- без Helm: `kubectl rollout history deploy/x`, `kubectl rollout undo deploy/x`,
  `--to-revision=N` - Kubernetes хранит старые ReplicaSet;
- с Helm: `helm history demo`, `helm rollback demo 3` - Helm возвращает и
  манифест, и values (то есть и образ, и настройки).

## 10. Зачем Helm

`kubectl apply` не даёт параметров, окружений и истории релизов. Helm даёт
шаблоны (один манифест на много окружений), `values.yaml` (реплики, образ,
лимиты, хост в одном файле) и релизы с ревизиями: установил, обновил,
откатил - всё записано. Плюс `helm lint` и `helm template` для проверки до
применения.

## Как отвечать на «расскажи про свой опыт с k8s»

Не перечислять инструменты. Сказать по схеме: что разворачивал, на чём
(k3s/k3d), что настроил (Helm-чарт, пробы, ресурсы, Ingress), что сломалось и
как разобрал (OOM на старте, `StartError`, `describe` и события), как
обновлял и откатывал (`helm history`, `rollback`). Одна такая история весит
больше списка из двадцати технологий.
