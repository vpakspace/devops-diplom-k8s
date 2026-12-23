#!/usr/bin/env bash
# Проверка кластера, мониторинга и доступа снаружи.
#   INGRESS_IP=<адрес входа по HTTP> ./verify.sh
# Код возврата 1, если хоть одна проверка не прошла.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

ctx="${KUBE_CONTEXT:-diplom}"
ip="${INGRESS_IP:?укажите INGRESS_IP: terraform output -raw ingress_ip}"
viewer_file="${GRAFANA_VIEWER_PASSWORD_FILE:-$HOME/.yc/diplom/grafana-viewer-password}"
k() { kubectl --context "$ctx" "$@"; }

fail=0
ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
info() { printf '      %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then ok "$1: $2"; else bad "$1: $2 (ожидалось $3)"; fi; }
py() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }

echo "== Ноды и поды"
check "нод Ready" "$(k get nodes --no-headers | awk '$2=="Ready"' | wc -l)" 3
# Без ответа kubectl пустой список проблем не должен читаться как «всё хорошо».
if pods=$(k get pods -A -o json) && [ -n "$pods" ]; then
  if ! problems=$(printf '%s' "$pods" | py '
for p in d["items"]:
    s = p["status"]
    ready = all(c["ready"] for c in s.get("containerStatuses", [])) and s.get("containerStatuses")
    if s["phase"] != "Succeeded" and not (s["phase"] == "Running" and ready):
        print(p["metadata"]["namespace"], p["metadata"]["name"], s["phase"])'); then bad "список подов не разобран"
  elif [ -z "$problems" ]; then ok "все поды во всех namespace запущены и готовы"
  else bad "неготовые поды:"; info "$problems"; fi
  if ! oom=$(printf '%s' "$pods" | py '
for p in d["items"]:
    for s in p["status"].get("containerStatuses", []):
        if s.get("lastState", {}).get("terminated", {}).get("reason") == "OOMKilled":
            print(p["metadata"]["namespace"], p["metadata"]["name"], s["name"], "перезапусков:", s["restartCount"])'); then bad "список подов не разобран"
  elif [ -z "$oom" ]; then ok "ни один контейнер не убивался по памяти"
  else bad "убиты по памяти (OOMKilled):"; info "$oom"; fi
else
  bad "kubectl get pods не отвечает"
fi

ds_ready() { k -n "$1" get daemonset "$2" -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null; }
check "Traefik на control plane" "$(ds_ready traefik traefik)" 1/1
check "node-exporter на всех нодах" "$(ds_ready monitoring node-exporter)" 3/3

echo "== Мониторинг"
api=/api/v1/namespaces/monitoring/services/prometheus-k8s:9090/proxy/api/v1
targets=$(k get --raw "$api/targets?state=active" 2>/dev/null)
if [ -z "$targets" ]; then
  bad "Prometheus не отвечает"
else
  if ! down=$(printf '%s' "$targets" | py '
for t in d["data"]["activeTargets"]:
    if t["health"] != "up":
        print(t["labels"].get("job"), t["scrapeUrl"], t.get("lastError", "")[:120])'); then bad "ответ Prometheus не разобран"
  elif total=$(printf '%s' "$targets" | py 'print(len(d["data"]["activeTargets"]))'); [ -z "$down" ]; then
    ok "все цели Prometheus доступны: $total"
  else bad "недоступные цели (из $total):"; info "$down"; fi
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
check "Grafana /metrics без пароля" "$(http "http://$ip/grafana/metrics")" 401
# Вход только под viewer: по HTTP пароль идёт открытым текстом, пароль admin так не передаётся.
if [ -s "$viewer_file" ]; then
  # пароль передаётся curl через stdin, а не аргументом командной строки
  as_viewer() { printf 'user = "viewer:%s"\n' "$(cat "$viewer_file")" | curl -s -K - --max-time 15 "$@"; }
  role=$(as_viewer "http://$ip/grafana/api/user/orgs" | py 'print(d[0]["role"])' 2>/dev/null)
  check "учётка viewer для проверяющего, роль" "${role:-вход не удался}" Viewer
  check "viewer не видит настройки сервера" "$(as_viewer -o /dev/null -w '%{http_code}' "http://$ip/grafana/api/admin/settings")" 403
  n=$(as_viewer "http://$ip/grafana/api/search?type=dash-db&limit=500" | py 'print(len(d) if isinstance(d, list) else 0)' 2>/dev/null)
  if [ "${n:-0}" -ge 10 ]; then ok "viewer видит дашбордов: $n"; else bad "дашбордов мало или вход не удался: ${n:-0}"; fi
  # Дашборды в списке ещё не значат, что на них есть данные: запрос идёт через
  # тот же API и тот же источник данных, что и панели.
  uid=$(as_viewer "http://$ip/grafana/api/datasources" |
    py 'print(next(s["uid"] for s in d if s["type"] == "prometheus"))' 2>/dev/null)
  query=$(printf '{"queries":[{"refId":"A","datasource":{"type":"prometheus","uid":"%s"},"expr":"count(up)","instant":true}],"from":"now-5m","to":"now"}' "$uid")
  series=$(as_viewer -H 'content-type: application/json' -d "$query" "http://$ip/grafana/api/ds/query" |
    py 'print(int(d["results"]["A"]["frames"][0]["data"]["values"][1][0]))' 2>/dev/null)
  if [ "${series:-0}" -gt 0 ]; then ok "Grafana получает данные из Prometheus: count(up) = $series"; else bad "запрос данных через Grafana не работает"; fi
else
  bad "нет файла с паролем viewer ($viewer_file): вход и данные не проверены"
fi
check "приложение /" "$(http "http://$ip/")" 200
info "версия приложения: $(curl -s --max-time 15 "http://$ip/version" | head -c 40 | tr -d '\r\n')"

echo "== Метаданные ВМ"
# К control plane подключён сервисный аккаунт (таймер запускает остановленные ВМ),
# а на нём же стоит открытый в интернет Traefik. Токен из metadata поды получать не должны.
in_traefik() { k -n traefik exec daemonset/traefik -- "$@" 2>&1; }
# Таймаут что-то значит, только если из того же пода вообще есть выход наружу.
egress_url="${EGRESS_CHECK_URL:-http://example.com/}"
if ! egress=$(in_traefik wget -qO /dev/null -T 10 "$egress_url"); then
  bad "из пода Traefik нет выхода наружу ($egress_url), доступ к metadata не проверен: $(printf '%.60s' "$egress")"
else
  meta=$(in_traefik wget -qO- -T 3 --header 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/id)
  case $meta in
    *"timed out"*) ok "из пода на control plane metadata недоступна" ;;
    *) bad "из пода на control plane доступна metadata (ответ: $(printf '%.40s' "$meta"))" ;;
  esac
fi

echo "== Права деплоера CI"
can() { k auth can-i --as=system:serviceaccount:app:deployer "$@" 2>/dev/null; }
check "обновлять deployments в app" "$(can -n app patch deployments)" yes
check "удалять deployments в app" "$(can -n app delete deployments)" no
check "читать secrets в app" "$(can -n app get secrets)" no
check "видеть поды kube-system" "$(can -n kube-system get pods)" no

exit $fail
