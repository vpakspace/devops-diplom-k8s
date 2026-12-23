# Конфигурация кластера диплома

Ingress-контроллер, мониторинг и права для CI приложения. Часть дипломного проекта, общее описание и
инфраструктура: [devops-diplom-infra](https://github.com/vpakspace/devops-diplom-infra).

Grafana: <http://89.169.133.214/grafana/>, логин `viewer` (только просмотр), пароль в комментарии к сдаче.

## Что ставится

| Что | Версия | Как |
|---|---|---|
| Traefik | chart 43.3.1 | Helm, DaemonSet на control plane, порт 80 ноды ([values](traefik/values.yaml)) |
| Prometheus Operator, Prometheus, Alertmanager, Grafana, node_exporter, kube-state-metrics | kube-prometheus v0.19.0 | kustomize: удалённая база и патчи ([monitoring/](monitoring)) |
| namespace `app` и аккаунт `deployer` | | [app-access/](app-access) |

```bash
./deploy.sh                                   # повторный запуск безопасен
INGRESS_IP=89.169.133.214 ./verify.sh
scripts/ci-kubeconfig.sh                      # kubeconfig для CI приложения
```

Пароли Grafana `deploy.sh` генерирует один раз и кладёт в `~/.yc/diplom/`, в репозитории их нет. Если
установка оборвётся на `etcdserver: request timed out`, скрипт можно запустить ещё раз.

## Дашборды

Кластер:

![Kubernetes / Compute Resources / Cluster](img/grafana_cluster.png)

Поды на ноде:

![Kubernetes / Compute Resources / Node (Pods)](img/grafana_node_pods.png)

Ноды (node_exporter):

![Node Exporter / Nodes](img/grafana_nodes.png)

## Отличия от kube-prometheus по умолчанию

- По одной реплике Prometheus, Alertmanager и adapter (worker'ы небольшие), их PodDisruptionBudget убраны.
- Grafana доступна по пути `/grafana/`, пароль администратора берётся из Secret.
- Учётную запись `viewer` заводит sidecar: пользователи Grafana лежат в `emptyDir` и пропадают вместе с подом.
- `/grafana/metrics` закрыт паролем: он доступен из интернета вместе с остальной Grafana.
- Отключена предустановка плагинов. Grafana 13.2.2 при старте обновляла встроенный плагин Prometheus,
  не могла удалить старый на read-only файловой системе и оставалась без него: дашборды были пустыми.
- Лимиты Grafana подняты до 1 ГиБ и 1 CPU: с 512 МиБ она убивалась по памяти (`OOMKilled`) при открытии
  тяжёлых дашбордов.
- Добавлены headless-сервисы для метрик controller-manager и scheduler.
- В NetworkPolicy Grafana разрешён трафик от Traefik. flannel политики не применяет, это задел на другой CNI.

## Проверка

[verify.sh](verify.sh) проверяет ноды и поды, цели Prometheus, доступ по порту 80, что Grafana получает
данные под учёткой `viewer`, что из пода на control plane не читается metadata ВМ, и права аккаунта
`deployer`. Полный вывод: [logs/02_verify.log](logs/02_verify.log), вывод установки: [logs/01_deploy.log](logs/01_deploy.log).

```text
OK    нод Ready: 3
OK    все поды во всех namespace запущены и готовы
OK    все цели Prometheus доступны: 33
OK    Grafana /api/health: 200
OK    Grafana без пароля: 401
OK    учётка viewer для проверяющего, роль: Viewer
OK    Grafana получает данные из Prometheus: count(up) = 30
OK    приложение /: 200
OK    из пода на control plane metadata недоступна
```
