#!/usr/bin/env bash
# Устанавливает в кластер ingress-контроллер, права для CI приложения и мониторинг.
# Повторный запуск безопасен. Контекст kubectl — KUBE_CONTEXT (по умолчанию diplom).
set -euo pipefail
cd "$(dirname "$0")"

ctx="${KUBE_CONTEXT:-diplom}"
pw_file="${GRAFANA_PASSWORD_FILE:-$HOME/.yc/diplom/grafana-admin-password}"
k() { kubectl --context "$ctx" "$@"; }
step() { printf '\n=== %s\n' "$*"; }

step "Traefik"
helm upgrade --install traefik traefik --repo https://traefik.github.io/charts --version 43.3.1 \
  --kube-context "$ctx" --namespace traefik --create-namespace \
  --values traefik/values.yaml --wait --timeout 10m

step "Namespace app и права деплоера"
k apply -f app-access/namespace.yaml
k apply -f app-access/

step "CRD мониторинга"
k apply --server-side -k monitoring/crds
k wait --for=condition=Established --timeout=180s \
  crd/prometheuses.monitoring.coreos.com crd/alertmanagers.monitoring.coreos.com \
  crd/servicemonitors.monitoring.coreos.com crd/prometheusrules.monitoring.coreos.com

step "Пароли Grafana"
# grafana_secret ИМЯ КЛЮЧ_ЛОГИНА ЛОГИН КЛЮЧ_ПАРОЛЯ ФАЙЛ — пароль создаётся один раз и лежит вне репозитория
grafana_secret() {
  if [ ! -s "$5" ]; then
    (umask 077 && mkdir -p "$(dirname "$5")" && openssl rand -base64 18 | tr -d '\n' > "$5")
    echo "пароль для $3 сгенерирован и сохранён в $5"
  fi
  k -n monitoring create secret generic "$1" --from-literal="$2=$3" \
    --from-file="$4=$5" --dry-run=client -o yaml | k apply -f -
}
grafana_secret grafana-admin admin-user admin admin-password "$pw_file"
grafana_secret grafana-viewer username viewer password "$(dirname "$pw_file")/grafana-viewer-password"
grafana_secret grafana-metrics username prometheus password "$(dirname "$pw_file")/grafana-metrics-password"

step "kube-prometheus"
k apply --server-side -k monitoring

step "Ждём готовности"
k -n monitoring rollout status deployment/prometheus-operator --timeout=10m
k -n monitoring rollout status deployment/grafana --timeout=10m
k -n monitoring rollout status deployment/kube-state-metrics --timeout=10m
k -n monitoring rollout status daemonset/node-exporter --timeout=10m
# StatefulSet'ы создаёт оператор, поэтому сначала дожидаемся их появления
for sts in prometheus-k8s alertmanager-main; do
  k -n monitoring wait --for=create "statefulset/$sts" --timeout=5m
  k -n monitoring rollout status "statefulset/$sts" --timeout=10m
done
k get pods -A
