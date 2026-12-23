#!/usr/bin/env bash
# Прогон в CI на одноразовом кластере k3d: все манифесты и чарты проверяются живьём.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

section() { printf '\n===== %s =====\n' "$1"; }
http_code() {
  local host=$1 path=${2:-/} code=000
  for i in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $host" "http://127.0.0.1:8088$path" || true)
    [ "$code" = "200" ] && break
    sleep 2
  done
  echo "$code"
}
http_app() { http_code lab.local /; }

section "1. app + Ingress"
kubectl apply -f manifests/app/namespace.yaml
kubectl apply -f manifests/app/whoami.yaml
kubectl -n app rollout status deploy/whoami --timeout=180s
code=$(http_app); echo "http=$code"; [ "$code" = "200" ]

section "2. RBAC"
kubectl apply -f manifests/rbac/reader.yaml
[ "$(kubectl auth can-i list pods --as=system:serviceaccount:app:reader -n app)" = "yes" ]
[ "$(kubectl auth can-i delete pods --as=system:serviceaccount:app:reader -n app)" = "no" ]
[ "$(kubectl auth can-i list pods --as=system:serviceaccount:app:reader -n default)" = "no" ]
[ "$(kubectl auth can-i list pods --as=system:serviceaccount:app:reader --all-namespaces)" = "no" ]
echo "rbac ok"

section "3. NetworkPolicy"
kubectl apply -f manifests/network/networkpolicy.yaml
sleep 5
code=$(http_app); echo "ingress through traefik: $code"; [ "$code" = "200" ]
if kubectl -n default run netpol-test --rm --restart=Never --image=busybox:1.36 -- \
  wget -T 3 -q -O- http://whoami.app.svc.cluster.local:8080/ >/dev/null 2>&1; then
  echo "direct pod->pod traffic is NOT blocked"; exit 1
fi
echo "direct pod->pod traffic blocked"
kubectl -n app get pods -o wide

section "4. ConfigMap + Secret"
kubectl apply -f manifests/config/namespace.yaml
kubectl apply -f manifests/config/config.yaml
kubectl -n config rollout status deploy/config-demo --timeout=120s
kubectl -n config logs deploy/config-demo > /tmp/config-logs.txt
grep -q 'greeting=hello log_level=info api_key_len=15' /tmp/config-logs.txt
raw=$(kubectl -n config get secret app-secret -o jsonpath='{.data.API_KEY}')
decoded=$(printf '%s' "$raw" | base64 -d)
echo "secret raw=$raw decoded=$decoded"; [ "$decoded" = "lab-only-secret" ]
kubectl -n config patch configmap app-config -p '{"data":{"APP_GREETING":"bye"}}'
kubectl -n config rollout restart deploy/config-demo
kubectl -n config rollout status deploy/config-demo --timeout=120s
for i in $(seq 1 20); do
  kubectl -n config logs -l app=config-demo --tail=-1 2>/dev/null > /tmp/config-logs.txt || true
  if grep -q 'greeting=bye' /tmp/config-logs.txt; then break; fi
  sleep 2
done
grep -q 'greeting=bye' /tmp/config-logs.txt
echo "config ok"

section "5. StatefulSet + PVC"
kubectl apply -f manifests/storage/namespace.yaml
kubectl apply -f manifests/storage/postgres.yaml
kubectl -n storage rollout status statefulset/postgres --timeout=240s
kubectl -n storage exec postgres-0 -- psql -U postgres -c "create table t(x int); insert into t values (1);"
kubectl -n storage delete pod postgres-0
kubectl -n storage wait --for=condition=Ready pod/postgres-0 --timeout=180s
row=$(kubectl -n storage exec postgres-0 -- psql -U postgres -tAc "select count(*) from t;")
echo "rows after pod recreate: $row"; [ "$row" = "1" ]
kubectl -n storage get pods,pvc

section "6. PDB + drain"
kubectl apply -f manifests/app/pdb.yaml
kubectl -n app get pdb
NODE=$(kubectl get nodes --no-headers | awk '$2=="Ready" {print $1; exit}')
echo "drain $NODE"
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=150s
kubectl uncordon "$NODE"
kubectl -n app rollout status deploy/whoami --timeout=180s
kubectl get nodes

section "7. Helm-чарт + HPA"
helm lint charts/whoami
helm upgrade --install demo charts/whoami -n demo --create-namespace \
  --set hpa.enabled=true --set ingress.host=demo.local --wait --timeout 5m
kubectl -n demo get hpa,deploy,pods
code=$(http_code demo.local /); echo "chart ingress: $code"; [ "$code" = "200" ]
helm upgrade demo charts/whoami -n demo --reuse-values --set hpa.enabled=false

section "8. Loki + Promtail + Grafana"
helm repo add grafana https://grafana.github.io/helm-charts >/dev/null
helm repo update grafana >/dev/null
helm upgrade --install loki grafana/loki -n monitoring --create-namespace \
  -f manifests/logging/values-loki.yaml --wait --timeout 10m
helm upgrade --install promtail grafana/promtail -n monitoring \
  -f manifests/logging/values-promtail.yaml --wait --timeout 10m
helm upgrade --install grafana grafana/grafana -n monitoring \
  -f manifests/logging/values-grafana.yaml --wait --timeout 10m
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: grafana.local' http://127.0.0.1:8088/api/health)
echo "grafana /api/health: $code"; [ "$code" = "200" ]
kubectl -n monitoring port-forward svc/loki 13100:3100 >/dev/null 2>&1 &
PF=$!
trap 'kill "$PF" 2>/dev/null || true' EXIT
sleep 5
found=""
for i in $(seq 1 20); do
  found=$(curl -s -G 'http://127.0.0.1:13100/loki/api/v1/query_range' \
    --data-urlencode 'query={namespace="app"}' --data-urlencode 'limit=3' || true)
  if [[ "$found" == *'"streams"'* ]]; then break; fi
  sleep 3
done
echo "${found:0:600}"
[[ "$found" == *'"streams"'* ]]
echo "logs from app namespace reached Loki"

section "ALL OK"
