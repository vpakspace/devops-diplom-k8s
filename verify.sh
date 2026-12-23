#!/usr/bin/env bash
# Проверка кластера, мониторинга и доступа снаружи.
#   INGRESS_IP=<адрес балансировщика> ./verify.sh
# Код возврата 1, если хоть одна проверка не прошла.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

ctx="${KUBE_CONTEXT:-diplom}"
ip="${INGRESS_IP:?укажите INGRESS_IP: terraform output -raw ingress_ip}"
pw_file="${GRAFANA_PASSWORD_FILE:-$HOME/.yc/diplom/grafana-admin-password}"
k() { kubectl --context "$ctx" "$@"; }

fail=0
ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
info() { printf '      %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then ok "$1: $2"; else bad "$1: $2 (ожидалось $3)"; fi; }
py() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }

echo "== Ноды и поды"
check "нод Ready" "$(k get nodes --no-headers | awk '$2=="Ready"' | wc -l)" 3
problems=$(k get pods -A -o json | py '
for p in d["items"]:
    s = p["status"]
    ready = all(c["ready"] for c in s.get("containerStatuses", [])) and s.get("containerStatuses")
    if s["phase"] != "Succeeded" and not (s["phase"] == "Running" and ready):
        print(p["metadata"]["namespace"], p["metadata"]["name"], s["phase"])')
if [ -z "$problems" ]; then ok "все поды во всех namespace запущены и готовы"; else bad "неготовые поды:"; info "$problems"; fi

ds_ready() { k -n "$1" get daemonset "$2" -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null; }
check "Traefik на worker-нодах" "$(ds_ready traefik traefik)" 2/2
check "node-exporter на всех нодах" "$(ds_ready monitoring node-exporter)" 3/3

echo "== Мониторинг"
api=/api/v1/namespaces/monitoring/services/prometheus-k8s:9090/proxy/api/v1
targets=$(k get --raw "$api/targets?state=active" 2>/dev/null)
if [ -z "$targets" ]; then
  bad "Prometheus не отвечает"
else
  down=$(printf '%s' "$targets" | py '
for t in d["data"]["activeTargets"]:
    if t["health"] != "up":
        print(t["labels"].get("job"), t["scrapeUrl"], t.get("lastError", "")[:120])')
  total=$(printf '%s' "$targets" | py 'print(len(d["data"]["activeTargets"]))')
  if [ -z "$down" ]; then ok "все цели Prometheus доступны: $total"; else bad "недоступные цели (из $total):"; info "$down"; fi
  jobs=$(printf '%s' "$targets" | py 'print(*sorted({t["labels"].get("job") for t in d["data"]["activeTargets"]}), sep=", ")')
  info "jobs: $jobs"
  # CoreDNS в kube-prometheus проходит под именем job=kube-dns
  for job in node-exporter kube-state-metrics kubelet apiserver kube-controller-manager kube-scheduler kube-dns; do
    case ", $jobs, " in *", $job, "*) ;; *) bad "нет метрик job=$job" ;; esac
  done
  firing=$(k get --raw "$api/alerts" | py '
print(*sorted({a["labels"]["alertname"] for a in d["data"]["alerts"] if a["state"] == "firing"}), sep=", ")')
  info "активные алерты: ${firing:-нет} (Watchdog горит всегда — проверка самого алертинга)"
fi

echo "== Доступ снаружи (порт 80)"
http() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$@"; }
check "Grafana /api/health" "$(http "http://$ip/grafana/api/health")" 200
check "Grafana без пароля" "$(http "http://$ip/grafana/api/search")" 401
if [ -s "$pw_file" ]; then
  # пароль передаётся curl через stdin, а не аргументом командной строки
  dashboards=$(printf 'user = "admin:%s"\n' "$(cat "$pw_file")" |
    curl -s -K - --max-time 15 "http://$ip/grafana/api/search?type=dash-db&limit=500")
  n=$(printf '%s' "$dashboards" | py 'print(len(d) if isinstance(d, list) else 0)' 2>/dev/null)
  if [ "${n:-0}" -ge 10 ]; then ok "вход admin, дашбордов: $n"; else bad "вход admin не удался или дашбордов мало: ${n:-0}"; fi
else
  info "файла с паролем нет ($pw_file), вход не проверялся"
fi
check "Grafana /metrics без пароля" "$(http "http://$ip/grafana/metrics")" 401
viewer_file="$(dirname "$pw_file")/grafana-viewer-password"
if [ -s "$viewer_file" ]; then
  as_viewer() { printf 'user = "viewer:%s"\n' "$(cat "$viewer_file")" | curl -s -K - --max-time 15 "$@"; }
  role=$(as_viewer "http://$ip/grafana/api/user/orgs" | py 'print(d[0]["role"])' 2>/dev/null)
  check "учётка viewer для проверяющего, роль" "${role:-вход не удался}" Viewer
  check "viewer не видит настройки сервера" "$(as_viewer -o /dev/null -w '%{http_code}' "http://$ip/grafana/api/admin/settings")" 403
fi
check "приложение /" "$(http "http://$ip/")" 200
info "версия приложения: $(curl -s --max-time 15 "http://$ip/version" | head -c 40 | tr -d '\r\n')"

echo "== Права деплоера CI"
can() { k auth can-i --as=system:serviceaccount:app:deployer "$@" 2>/dev/null; }
check "обновлять deployments в app" "$(can -n app patch deployments)" yes
check "удалять deployments в app" "$(can -n app delete deployments)" no
check "читать secrets в app" "$(can -n app get secrets)" no
check "видеть поды kube-system" "$(can -n kube-system get pods)" no

exit $fail
