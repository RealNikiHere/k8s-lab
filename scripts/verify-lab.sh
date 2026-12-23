#!/usr/bin/env bash
# Прогон всех проверок лаборатории на сервере. Запуск: bash scripts/verify-lab.sh
set -u
export PATH="$HOME/.local/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

section() { printf '\n===== %s =====\n' "$1"; }
app_code() { curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: lab.local' http://127.0.0.1:8088/; }

section "0. cluster"
kubectl get nodes
kubectl get ns

section "1. RBAC"
kubectl apply -f manifests/rbac/reader.yaml
kubectl auth can-i list pods --as=system:serviceaccount:app:reader -n app
kubectl auth can-i delete pods --as=system:serviceaccount:app:reader -n app
kubectl auth can-i list pods --as=system:serviceaccount:app:reader -n default
kubectl auth can-i list pods --as=system:serviceaccount:app:reader --all-namespaces

section "2. NetworkPolicy"
echo -n "before: "; app_code
kubectl apply -f manifests/network/networkpolicy.yaml
sleep 2
echo -n "deny:   "; app_code
kubectl delete -f manifests/network/networkpolicy.yaml
sleep 2
echo -n "after:  "; app_code

section "3. ConfigMap + Secret"
kubectl apply -f manifests/config/namespace.yaml
kubectl apply -f manifests/config/config.yaml
kubectl -n config wait --for=condition=Available deploy/config-demo --timeout=90s
echo "--- logs (greeting=hello, api_key_len=15)"
kubectl -n config logs deploy/config-demo
RAW=$(kubectl -n config get secret app-secret -o jsonpath='{.data.API_KEY}')
echo "--- secret raw=$RAW decoded=$(printf '%s' "$RAW" | base64 -d)"
kubectl -n config patch configmap app-config -p '{"data":{"APP_GREETING":"bye"}}'
kubectl -n config rollout restart deploy/config-demo
kubectl -n config rollout status deploy/config-demo --timeout=90s
echo "--- logs after patch (greeting=bye)"
kubectl -n config logs deploy/config-demo

section "4. StatefulSet + PVC"
kubectl apply -f manifests/storage/namespace.yaml
kubectl apply -f manifests/storage/postgres.yaml
kubectl -n storage rollout status statefulset/postgres --timeout=240s
kubectl -n storage get pods,pvc
kubectl -n storage exec postgres-0 -- psql -U postgres -c "create table t(x int); insert into t values (1);"
kubectl -n storage delete pod postgres-0
kubectl -n storage wait --for=condition=Ready pod/postgres-0 --timeout=180s
echo "--- должно остаться (1)"
kubectl -n storage exec postgres-0 -- psql -U postgres -c "select * from t;"
kubectl -n storage get pvc

section "5. PDB + drain"
kubectl apply -f manifests/app/pdb.yaml
kubectl -n app get pdb
NODE=$(kubectl get nodes --no-headers | awk '$2=="Ready" {print $1; exit}')
echo "--- drain $NODE"
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=150s
kubectl uncordon "$NODE"
kubectl get nodes
kubectl -n app get pods -o wide

section "6. HPA"
helm upgrade demo charts/whoami -n demo --reuse-values --set hpa.enabled=true
kubectl -n demo get hpa
kubectl -n demo run load --rm --restart=Never --image=busybox:1.36 -- \
  sh -c 'for i in $(seq 1 400); do wget -q -O- http://demo-whoami.demo.svc.cluster.local >/dev/null 2>&1; done'
kubectl -n demo get hpa,deploy,pods
helm upgrade demo charts/whoami -n demo --reuse-values --set hpa.enabled=false

section "7. Loki + Promtail + Grafana"
helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update grafana >/dev/null 2>&1 || true
helm upgrade --install loki grafana/loki -n monitoring \
  -f manifests/logging/values-loki.yaml --wait --timeout 10m
helm upgrade --install promtail grafana/promtail -n monitoring \
  -f manifests/logging/values-promtail.yaml --wait --timeout 10m
helm upgrade --install grafana grafana/grafana -n monitoring \
  -f manifests/logging/values-grafana.yaml --wait --timeout 10m
kubectl -n monitoring get pods
echo -n "grafana /api/health: "
curl -s -H 'Host: grafana.local' http://127.0.0.1:8088/api/health
echo
kubectl -n monitoring port-forward svc/loki 13100:3100 >/dev/null 2>&1 &
PF=$!
sleep 3
echo -n "loki /ready: "; curl -s http://127.0.0.1:13100/ready; echo
echo "loki namespace labels:"
curl -s 'http://127.0.0.1:13100/loki/api/v1/label/namespace/values'; echo
kill "$PF" 2>/dev/null || true
