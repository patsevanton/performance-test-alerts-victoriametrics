# Нагрузочное тестирование VictoriaMetrics: рост числа алертов и поведение vmalert, vmselect и vmstorage

## Цель

Как рост числа правил в `VMRule` нагружает кластер VictoriaMetrics и какие ориентиры по CPU, памяти и параллелизму запросов это даёт для capacity planning.

VictoriaMetrics часто применяют как единый бэкенд для метрик и алертов: `VMCluster` хранит ряды, `vmalert` оценивает правила и пишет состояние алертов обратно в TSDB, а `victoria-metrics-operator` синхронизирует `VMRule` из Kubernetes API в ConfigMap'ы и пересоздаёт Pod'ы `vmalert`. При росте числа правил до десятков тысяч возникают вопросы: сохраняется ли оценка правил и состояние алертов (pending/firing) при restart `vmalert` и какова цена восстановления; где возникают узкие места по CPU и памяти в data plane (`vmalert`, `vmselect`, `vmstorage`, `vminsert`, `vmagent`) и в control plane (`victoria-metrics-operator`, `kube-apiserver`); как растут RPS, latency и CPU `kube-apiserver` при массовом применении `VMRule`.

В фактическом run reliable snapshots удалось получить только до threshold ~15 000 правил: выше `vmselect` упирался в лимит параллельности и отдавал 429, из-за чего скрипт сбора переставал получать метрики (подробности — в разделе «Результаты замеров»). Поэтому статья фиксирует проверяемые результаты на участке ~500–15 000 правил, а целевой уровень для повторного run задан в **40 000 алертов** (800 приложений × 50) — с поднятым лимитом параллельности и увеличенными ресурсами `vmstorage`. Повторный run на 40 000 правил и `concurrency: 4` выполнен, его результаты — в разделе «Повторный run: 40 000 правил и `concurrency: 4`».

## Testbed: Yandex Managed K8s + vmks

Инфраструктура разворачивается Terraform в Yandex Cloud. Кластер Managed Kubernetes (`k8s.tf`) состоит из master (управляемый, вне кластера) и группы из 14 nodes `standard-v3`, 8 vCPU / 16 ГБ каждая, preemptible, с распределением по трём зонам (`ru-central1-a/-d/-e`, 5 / 5 / 4 ноды). Региональный master тоже размещён в трёх зонах: `ru-central1-b` выключена и не принимает новые ресурсы. Зона `ru-central1-e` ограничена по capacity: очередная нода сверх 4 в ней упирается в квоту ядер (`RESOURCE_EXHAUSTED ... for zone "ru-central1-e"`), поэтому группа зафиксирована на 14 nodes (см. комментарии в `k8s.tf` и `net.tf`).

Nodes не имеют публичных IP: `network_interface.nat = false`, исходящий трафик из приватных подсетей идёт через NAT-шлюз и Route Table (`net.tf`). Публичный адрес есть только у балансировщика Traefik, из которого через `sslip.io` формируются FQDN Grafana и vmselect. Исходники инфраструктуры: [`k8s.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/k8s.tf), [`net.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/net.tf), [`ip-dns.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/ip-dns.tf), [`monitoring.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/monitoring.tf).

Перед установкой применяется PriorityClass [`priority-class.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/priority-class.yaml), затем стек мониторинга устанавливается через Helm-чарт `victoria-metrics-k8s-stack` (версия 0.99.1) в namespace `vmks`:

```bash
kubectl apply -f priority-class.yaml

helm upgrade --install vmks oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
  --namespace vmks --create-namespace \
  --version 0.99.1 \
  --wait --values vmks-values.yaml
```

Values генерируются из шаблона [`vmks-values.yaml.tftpl`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/vmks-values.yaml.tftpl) через Terraform `templatefile` (`monitoring.tf`); FQDN Grafana формируется из публичного IP Traefik (`terraform output grafana_url`). Пароль Grafana извлекается из секрета:

```bash
kubectl get secret vmks-grafana -n vmks -o jsonpath='{.data.admin-password}' | base64 --decode; echo
```

Все компоненты vmks (`vmstorage`, `vmselect`, `vminsert`, `vmalert`, `vmagent`, `alertmanager`, `victoria-metrics-operator`, `node-exporter`, `kube-state-metrics`) запускаются с `priorityClassName: vmks-critical`, чтобы не вытесняться apps-load ([`priority-class.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/priority-class.yaml)).

В Yandex Managed K8s control-plane компоненты (`kube-controller-manager`, `kube-scheduler`, `kube-etcd`) недоступны для скрейпинга — master управляемый и вне кластера. В `vmks-values.yaml.tftpl` отключены соответствующие scrape-job и recording-правила (`kubeControllerManager`, `kubeScheduler`, `kubeEtcd`, группы `etcd`, `kubernetes-system-scheduler`, `kubernetes-system-controller-manager`, `kube-scheduler.rules`), иначе `vmagent` плодит `ScrapePoolHasNoTargets`, а `vmalert` — `RecordingRulesNoData`.

### Топология стека

Все многоподные компоненты разложены по зонам `ru-central1-a/-d/-e` через `topologySpreadConstraints` (`maxSkew: 1`, `whenUnsatisfiable: ScheduleAnyway`); CRD `VMAlert` в operator 0.99.x поддерживает это поле, поэтому `vmalert` тоже размещается через него.

- `vmcluster` с `replicationFactor: 3` и тремя `vmstorage` (65 Gi `yc-network-ssd`, PDB `minAvailable: 2`);
- шесть `vmselect` (PDB `minAvailable: 4`);
- два `vminsert` и два `vmagent` (HA-репликация скрейпинга, `dedup.minScrapeInterval: 20s`);
- два `vmalert` (`evaluationInterval: 1m`, PDB `minAvailable: 1`);
- два `alertmanager` в кластерном режиме с persistence для silences (1 Gi, PDB `minAvailable: 1`);
- два `victoria-metrics-operator` с leader election (PDB `minAvailable: 1`).

`replicationFactor: 3` при трёх `vmstorage` в разных зонах означает, что потеря одной зоны оставляет кворум записи 2/3. Потеря двух зон кворум не оставляет. Важно: `yc-network-ssd` — зональный диск ([Yandex Cloud: диски](https://yandex.cloud/ru/docs/compute/concepts/disk)), поэтому Pod `vmstorage` из потерянной зоны не переедет в другую зону до её восстановления, и кластер продолжит работать на кворуме 2/3.

### Версии компонентов

Версии зафиксированы в нескольких файлах; таблица ниже — сводка, по ней удобно проверять отставание:

| Компонент | Версия | Где зафиксирована |
| --- | --- | --- |
| Kubernetes master и worker nodes | 1.35 | [`k8s.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/k8s.tf) |
| Terraform provider `yandex-cloud/yandex` | `~> 0.260` | [`versions.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/versions.tf) |
| Terraform providers `hashicorp/helm`, `time`, `local` | 3.3.0, 0.14.2, 2.9.1 | [`versions.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/versions.tf) |
| Traefik chart | 43.2.0 | [`k8s.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/k8s.tf) |
| `victoria-metrics-k8s-stack` | 0.99.1 | команда установки в этом разделе |
| Go и образ сборки | 1.27, `golang:1.27-trixie` | [`app/go.mod`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/go.mod), [`app/Dockerfile`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/Dockerfile) |
| `prometheus/client_golang` | 1.25.0 | [`app/go.mod`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/go.mod) |
| GitHub Actions | `actions/checkout@v7.0.1`, `docker/login-action@v4.8.0`, `docker/build-push-action@v7.4.0`, `huggingface/semver-release-action@v1.1.1` | [`.github/workflows/docker.yml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/.github/workflows/docker.yml) |

Версии `victoria-metrics-operator`, `kube-state-metrics` и `prometheus-node-exporter` приходят как зависимости чарта `victoria-metrics-k8s-stack` и обновляются вместе с ним.


## Что генерирует load

Load — 800 экземпляров приложения Golden Signal App (целевой уровень повторного run, 40 000 алертов), каждый в своём namespace как отдельный Helm release. Приложение ([`app/main.go`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/main.go)) экспонирует метрики через `prometheus/client_golang`. Тяжёлые алерты на кардинальные метрики PromQL всегда активны и параметризуются через `app.cardinality.*` и `alerts.extra.count` в [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml).

### Метрики и лейбл-пространства

Базовые метрики переведены в высококардинальные варианты с полным набором лейблов:

- `app_requests_total{method,endpoint,status_code,route,tenant_id,region,version}` (CounterVec);
- `app_errors_total{method,endpoint,status_code,route,tenant_id,region,version}` (CounterVec);
- `app_request_latency_seconds` (HistogramVec, кастомные `ExponentialBuckets(0.005, 1.15, APP_HIST_BUCKETS)`, по умолчанию 5 бакетов);
- `app_request_duration_seconds` (HistogramVec, альтернатива с тем же набором бакетов — для тяжёлых алертов по высококардинальной оси);
- `app_goroutines` (gauge без лейблов — служебная);
- `app_inflight_requests{route,tenant_id}` (GaugeVec);
- `app_cache_operations_total{cache_hit,route,tenant_id}` (CounterVec, `cache_hit` = `hit`/`miss`);
- `app_queue_size{queue,tenant_id}` (GaugeVec).

Лейбл-пространства ([`app/main.go`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/main.go)):

- `method` — `GET`, `POST`, `PUT`, `DELETE`, `PATCH` (5);
- `endpoint` — `/work`, `/healthz`, `/metrics`, `/api/v1`, `/api/v2` (5);
- `status_code` — `200`, `429`, `500`, `503`, `504` (5); вероятности: `500` — 20 %, `429`/`503`/`504` — по 5 % каждая, иначе `200`;
- `route` — `route-0` … `route-(APP_ROUTES-1)` (по умолчанию 10);
- `tenant_id` — `tenant-0` … `tenant-(APP_TENANTS-1)` (по умолчанию 5);
- `region` — из env `APP_REGION`; по умолчанию не задан, приложение подставляет `unknown`, то есть одна варианта. Шаблон Deployment не ставит на Pod лейбл зоны, поэтому автоматически зона не подхватывается. Три варианты получаются только при явном `--set app.cardinality.region`;
- `version` — из env `APP_VERSION`; по умолчанию `appVersion` чарта (1.9.3), одну варианту можно переопределить через `app.cardinality.version`.

Каждые 2 секунды приложение само отправляет фоновый запрос на `/work`, который выбирает случайные `tenant`/`route`/`method` и инкрементит все высококардинальные метрики с полным набором лейблов. Эндпоинт `/metrics` отдаёт метрики в формате Prometheus.

### Оценка кардинальности

Формула числа рядов на `app_requests_total`: `APP_TENANTS × APP_ROUTES × 5 method × 5 endpoint × 5 status_code × (число region) × (число version)`.

- «Средняя» ступень (`APP_TENANTS=5`, `APP_ROUTES=10`, один `region`): 5 × 10 × 5 × 5 × 5 × 1 × 1 = **6 250 рядов на приложение** (~5 млн рядов на 800 apps по одному counter'у).
- Та же ступень с тремя `region`: **18 750 рядов на приложение** (~15 млн рядов на 800 apps).
- «Высокая» ступень (`APP_TENANTS=50`, `APP_ROUTES=10`, один `region`): **62 500 рядов на приложение** (~50 млн рядов на 800 apps); с тремя `region` — 187 500 (~150 млн).

**Фактический run выполнялся на «средней» ступени с одним `region`**: дефолтные `app.cardinality.tenants=5`, `app.cardinality.routes=10` из [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml) не переопределялись, а `APP_REGION` не переопределялся и оставался пустым (проверено по env реальных Pod'ов: `APP_TENANTS=5`, `APP_ROUTES=10`, `APP_HIST_BUCKETS=5`). То есть на приложение приходилось ~6 250 рядов по `app_requests_total`, а не 18 750.

Передавать параметры кардинальности при деплое можно через env в `scripts/deploy_and_snapshot.py` или напрямую `--set app.cardinality.tenants=50,app.cardinality.routes=10`.

### Профиль правил

На каждый release через Helm chart ([`chart`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/tree/main/chart)) создаются `Service`, `VMServiceScrape` (автосбор метрик `vmagent`'ом) и `VMRule` с правилами. `VMRule` ([`chart/templates/vmrule.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/templates/vmrule.yaml)) содержит 10 базовых алертов (`HighErrorRate`, `CriticalErrorRate`, `HighLatency`, `HighLatencyP99`, `HighAverageLatency`, `HighGoroutineCount`, `CriticalGoroutineCount`, `LowTraffic`, `TrafficSpike`, `ErrorBurst`) и 40 дополнительных `ExtraAlert0xx`, итого 50 на приложение. Все выражения фильтруются по `job` label, равному имени release, поэтому каждый `VMRule` работает только со своими рядами, и ряды реально существуют в TSDB.

Из 40 `ExtraAlert0xx` **20 правил — тяжёлый PromQL** (помечены `heavy: "true"`), 20 — простой профиль. Распределение классов по 20 тяжёлым (при `alerts.extra.count=40`):

| Класс                          | Правил | Шаблоны (ExtraAlert0xx) |
| ------------------------------ | ------ | ----------------------- |
| Subqueries                     | 6      | 001–006 (`max_over_time(rate(...)[5m:1m])`, `changes(...[10m])`, `deriv`) |
| Joins                          | 5      | 007–011 (`* on(route,tenant_id) group_left(region) ...`, `or on(...)`, `and on(...)`) |
| `label_replace`/`label_join`   | 3      | 012–014 (склейка `tenant_id` и `route` → `tenant_route`) |
| `histogram_quantile` по high-card оси | 3 | 015–017 (`sum by (le, tenant_id, route[, status_code])`) |
| `*_over_time` + `predict_linear` | 3    | 018–020 (`quantile_over_time`, `stddev_over_time`, `predict_linear`) |

Часть тяжёлых правил ссылается на высококардинальные метрики `app_inflight_requests`, `app_cache_operations_total`, `app_queue_size`, `app_request_duration_seconds`. Все тяжёлые правила фильтруются по `job="{{ appName }}"`.

Группа `VMRule` создаётся с `concurrency: 4` (`alerts.concurrency` в [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml)): по умолчанию `vmalert` оценивает правила внутри группы последовательно, и 50 правил в группе не укладываются в `evaluationInterval: 1m` (issue #3). Параллельная оценка четырёх правил ускоряет цикл и остаётся в пределах `search.maxConcurrentRequests: 128` на реплику `vmselect`.

**Итого при 800 экземплярах:** 800 Deployment, 800 Service, 800 `VMServiceScrape`, 800 `VMRule`, 40 000 правил (16 000 тяжёлых + 24 000 простых).

### Ресурсные требования генератора load

При 800 экземплярах (requests/limits из [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml)):

| Ресурс          | На 1 Pod | На 800 Pods        |
| --------------- | -------- | ------------------ |
| CPU requests    | 10m      | 8 000m (8 cores)   |
| CPU limits      | 20m      | 16 000m (16 cores) |
| Memory requests | 16Mi     | ~12.5 GiB          |
| Memory limits   | 50Mi     | ~39.1 GiB          |

## Как разворачивался testbed

### PriorityClass

```bash
kubectl apply -f priority-class.yaml
```

### victoria-metrics-k8s-stack

Команда установки vmks вместе с применением PriorityClass приведена в разделе «Testbed» выше.

### Генерация имён и развёртывание приложений

Шаг 1 — генерация случайных имён вида `app-{adjective}-{noun}-{number}` в `app-names.txt`:

```bash
scripts/generate-app-names.sh 800
```

Шаг 2 — развёртывание и сбор snapshots Capacity Planning одним скриптом [`scripts/deploy_and_snapshot.py`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/scripts/deploy_and_snapshot.py). Каждый app устанавливается как отдельный Helm release в отдельный namespace (имя namespace = имя приложения) через `helm upgrade --install --wait --timeout 2m` с ретраями до 3 раз при ошибке:

```bash
python3 scripts/deploy_and_snapshot.py
```

Логика работы:

- Читает `app-names.txt`, формирует список `apps[START_INDEX-1 : START_INDEX-1+TARGET_APPS]`.
- Устанавливает app по одному; счётчик `installed` — это номер завершённого релиза в цикле (детерминирован, не зависит от `kubectl get pod`).
- После каждого успешного `helm install` получает VMRule через Kubernetes API и считает число алертов как `количество VMRule × количество rules внутри VMRule`. Считаются только `VMRule` в namespace'ах `app-*` (системные `VMRule` самого стека vmks не относятся к load и иначе давали бы постоянное смещение +243). Для неодинаковых VMRule используется точная сумма rules по объектам.
- Важно различать количество настроенных rules и фактически созданных временных рядов `ALERTS`: один rule может создать несколько series в зависимости от результата его выражения и набора labels. Для thresholds используется только количество настроенных rules.
- При `alerts_count >= TARGETS[next_idx]` делает instant-запрос всех метрик из `QUERIES` через Prometheus API vmselect (CPU, память Pod'ов `vmks`, load на `kube-apiserver`, `vm_http_requests_total` компонент, `vmalert_iteration_duration_seconds`, `vm_concurrent_select_current`, `scrape_samples_scraped`) через `ThreadPoolExecutor(max_workers=16)`. В snapshot записываются расчётное число правил, `alerts_count_estimated=False`, `installed`. **Ограничение:** при десятках тысяч правил `vmselect` упирается в `search.maxConcurrentRequests` и отвечает 429, из-за чего snapshots с ~15 000 теряются (подробнее — в разделе «Результаты замеров»).
- После последнего threshold выжидает `SETTLE_WAIT` (по умолчанию 600 с) и делает финальный snapshot «после через 10 мин установки N app».
- `MIN_SNAPSHOT_GAP` сохранён как env для совместимости, но не применяется при последовательном деплое.

Результаты — `capacity_snapshots.json` (сырые значения + число `VMRule` и rules) и `capacity_snapshots.txt` (форматированная таблица). Thresholds скрипта: 500, 5000, 10000, 15000, 20000, 25000, 30000, 35000, 40000 (последний равен `TARGET_APPS * ALERTS_PER_APP` = 800 × 50). Скрипт использует только стандартную библиотеку Python 3. Для досрочной остановки — Ctrl-C: собранные snapshots будут выгружены.

После run можно дособрать пропущенные значения историческими запросами через [`scripts/backfill_snapshots.py`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/scripts/backfill_snapshots.py) (по одному `query_range` на метрику по всему окну теста). Он перезаписывает `capacity_snapshots.json`/`.txt`, заполняя `null`-ячейки ближайшим отсчётом. На практике это восстанавливает данные только там, где метрики реально скрейпились: выше ~15 000 значения недостоверны из-за пропусков скрейпа и restart Pod'ов.

Шаг 3 — проверка статуса (число Helm releases, статусы Pod'ов, потребление ресурсов, количество `VMRule` и `VMServiceScrape`):

```bash
scripts/status-apps.sh
```

Шаг 4 — удаление приложений (параметры `NAMES_FILE`, `TARGET_APPS`, `PARALLEL`, `DELETE_NAMESPACES`):

```bash
scripts/delete-apps.sh
```

## Как устроены оценка правил и восстановление состояния

### Хранение правил в ConfigMap'ах

`victoria-metrics-operator` собирает все `VMRule` из подходящих namespace'ов и упаковывает в ConfigMap'ы вида `vm-<vmalert-name>-rulefiles-<i>`:

```
vm-vmks-victoria-metrics-k8s-stack-rulefiles-0
vm-vmks-victoria-metrics-k8s-stack-rulefiles-1
...
```

Размер одного объекта ограничен Kubernetes — 1 MiB (`The data stored in a ConfigMap cannot exceed 1 MiB`). Operator не заполняет бакеты под самый лимит: он хранит правила gzip-сжатыми (ключ `rules.yaml` в `binaryData`) и режет их по внутреннему бюджету `ConfigDataBudgetBytes`, который по умолчанию равен 524 288 байт (512 KiB) — это даёт ~50% запас под JSON-метаданные объекта и возможные инъекции меток/аннотаций (например, от Kyverno). Бюджет можно менять через env `VM_CONFIG_DATA_BUDGET_BYTES`. При превышении бюджета `build.PackItems` рекурсивно делит группы на бакеты, дополнительно `packRuleGroups` гарантирует, что внутри одного бакета нет групп с одинаковым именем (требование vmalert).

Reconcile-цикл operator'а (порядка 60 с) собирает все `VMRule`, упаковывает в `vm-...-rulefiles-0`, при превышении `ConfigDataBudgetBytes` разбивает на несколько ConfigMap. `vmalert` монтирует эти ConfigMap как `volume`/`volumeMount`. Появление нового ConfigMap с правилами меняет спецификацию Pod'а `vmalert`, и operator пересоздаёт Pod (rolling restart). Если число ConfigMap'ов не меняется, обновления правил подхватываются через SIGHUP без restart. При массовом поэтапном apply новые ConfigMap могут вызывать recreation Pod'а `vmalert`, поэтому для будущих изменений стоит использовать батчи или GitOps с контролируемым темпом.

### Сохранение состояния: remoteRead/remoteWrite и ALERTS_FOR_STATE

`vmalert` настроен на запись и чтение состояния из `VMCluster` (поля `remoteWrite` и `remoteRead` в CR `VMAlert`, их проставляет чарт vmks):

- `remoteWrite` — при каждой оценке `vmalert` пишет ряды `ALERTS` и `ALERTS_FOR_STATE` в `VMCluster` (через `vminsert`);
- `remoteRead` — при старте процесса `vmalert` однократно восстанавливает состояние, запрашивая ряды `ALERTS_FOR_STATE` (через `vmselect`).

`ALERTS_FOR_STATE` содержит полную информацию о состоянии каждого алерта (`ActiveAt`, `for` duration и т.д.), необходимую для восстановления после restart. Две реплики `vmalert`, remoteRead/remoteWrite и Alertmanager в кластерном режиме восстанавливают состояние без потерь: после restart `vmalert` читает `ALERTS_FOR_STATE` один раз и продолжает оценку.

## Результаты замеров

### Что удалось измерить, а что — нет

**Reliable snapshots есть только до threshold ~15 000 правил**. Дальше сбор ломался по трём причинам:

1. **429 от vmselect на snapshots.** Скрипт снимает ~30 метрик через `ThreadPoolExecutor(max_workers=16)` параллельно. Когда `vmalert` начинает оценивать десятки тысяч правил, `vmselect` упирается в `search.maxConcurrentRequests` и отвечает 429/таймаутами (`couldn't start executing in 60s`). Одна упавшая ошибка в `fetch_snapshot` роняла весь snapshot — с threshold ~20 000 в JSON остались `null` (в логе: `snapshot fetch failed: HTTP Error 429: Too Many Requests`).
2. **Пропуски скрейпа kubelet-метрик.** С threshold ~30 000 `vmagent` не успевал доставлять kubelet-метрики (`pod_cpu_usage_seconds_total`, `pod_memory_working_set_bytes`): raw-запросы по историческим timestamp возвращают пустой вектор. `rate()` при пропуске даёт 0.
3. **Restart Pod'ов.** Ближе к концу run (после 8-го часа) `vmstorage-*` и `vmalert` были recreated: `vmstorage` — из-за eviction по memory pressure на preemptible nodes (`The node was low on resource: memory`), `vmalert` — при изменении набора ConfigMap с правилами. Счётчики `rate()` после restart обнуляются, что делает поздние CPU-значения бессмысленными.

Попытка досбора пропущенных значений через backfill по сохранённым в TSDB данным (`scripts/backfill_snapshots.py`) заполнила часть ячеек, но выше ~15 000 они недостоверны: метрики `vm_rows_scanned_total`, `vmalert_evaluation_duration_seconds`, `vmalert_evaluations_total`, `vm_search_latency_seconds` **вообще не экспортируются** используемой версией VictoriaMetrics (instant-запросы всегда пусты), поэтому колонка `HEAVY` осталась частично пустой. Чем их заменить — в разделе «Куда делись метрики».

Вывод: **таблицы ниже reliable для ~500–~15 000 правил** и должны трактоваться как «рост на старте».

Замеры получены при `search.maxConcurrentRequests=32` и `vmstorage.limits.memory: 6Gi`. Текущая конфигурация в `vmks-values.yaml.tftpl` другая (128, 12Gi и `memory.allowedPercent: 40`), поэтому таблицы описывают условия run, а не текущий профиль. Повторный run на 40 000 правил и `concurrency: 4` разобран отдельно ниже.

### CPU (в среднем на Pod, millicores)

| RULES  | vmalert | vmstorage | vmselect | vminsert | vmagent | operator |
| ------ | ------- | --------- | -------- | -------- | ------- | -------- |
| ~500   | 10m     | 72m       | 11m      | 38m      | 76m     | 4m       |
| ~5000  | 415m    | 629m      | 295m     | 88m      | 275m    | 25m      |
| ~10000 | 1835m   | 2481m     | 805m     | 186m     | 676m    | 52m      |
| ~15000 | 1177m   | 3354m     | 361m     | 137m     | 1327m   | 73m      |

Рост CPU сосредоточен в `vmalert`, `vmstorage` и `vmagent`: `vmalert` выполняет оценку правил и порождает параллельные подзапросы к `vmstorage`, а `vmagent` скрейпит `vmalert`. Скачок на ~10 000 (`vmalert` 1835m, `vmstorage` 2481m) совпадает с первым массовым пересбором ConfigMap и restart `vmalert` при росте числа бакетов правил, после чего значения частично откатываются. `vmselect` и `vminsert` остаются заметно ниже.

### Memory (в среднем на Pod, MiB working set)

| RULES  | vmalert | vmstorage | vmselect | vminsert | vmagent | operator |
| ------ | ------- | --------- | -------- | -------- | ------- | -------- |
| ~500   | 54Mi    | 651Mi     | 62Mi     | 75Mi     | 157Mi   | 42Mi     |
| ~5000  | 420Mi   | 1594Mi    | 89Mi     | 110Mi    | 217Mi   | 92Mi     |
| ~10000 | 1521Mi  | 4541Mi    | 859Mi    | 170Mi    | 334Mi   | 178Mi    |
| ~15000 | 2353Mi  | 5348Mi    | 1081Mi   | 451Mi    | 401Mi   | 238Mi    |

`vmstorage` растёт быстрее всех: на участке ~500–~15 000 `working_set` вырос с ~651 MiB до ~5348 MiB. На момент run лимит был 6 Gi, и `vmstorage` уже на ~15000 приблизился к нему. Память `vmalert` также растёт заметно (~54 → ~2353 MiB) — за счёт состояния тысяч алертов в памяти и рядов `ALERTS`/`ALERTS_FOR_STATE`.

### RPS и операционные метрики

| RULES  | API Server RPS | API Server p99 lat | API Server CPU | vmselect HTTP RPS | vmstorage HTTP RPS | vminsert HTTP RPS |
| ------ | -------------- | ------------------ | -------------- | ----------------- | ------------------ | ----------------- |
| ~500   | 17.8           | 45 ms              | 88m            | 6.9               | 0.3                | 13.6              |
| ~5000  | 20.5           | 50 ms              | 103m           | 148.9             | 0.3                | 17.6              |
| ~10000 | 19.6           | 51 ms              | 105m           | 288.0             | 0.3                | 27.2              |
| ~15000 | 22.1           | 96 ms              | 119m           | 94.6              | 0.3                | 25.8              |

RPS API server почти не зависит от числа правил (~18–22 req/s), p99 остаётся в пределах 45–96 ms, CPU `kube-apiserver` — 88–119m: control plane не является узким местом относительно data plane. HTTP RPS `vmselect` растёт с ~6.9 до ~288 на участке ~500–~10 000 — поток запросов от `vmalert` (restore `ALERTS_FOR_STATE` + eval). Падение `vmselect` RPS на ~15 000 (94.6) — артефакт: в этот момент начинаются пропуски скрейпа и частичная деградация доставки метрик `vm_http_requests_total`.

### Метрики компонентов, выросшие при load

| RULES  | vmalert_iteration_duration (max) | vm_concurrent_select_current | vmagent scrape_samples (vmalert) |
| ------ | -------------------------------- | ---------------------------- | -------------------------------- |
| ~500   | 0.96s                            | 0                            | 2987                             |
| ~5000  | 2.15s                            | 1                            | 26700                            |
| ~10000 | 52.08s                           | 32                           | 52712                            |
| ~15000 | 298.83s                          | 32                           | 76469                            |

`max(vmalert_iteration_duration_seconds)` — длительность одного цикла оценки всех правил. Уже на ~10 000 правил цикл eval достиг 52.08 с, а на ~15 000 — 298.83 с, то есть **впятеро превысил `evaluationInterval: 1m`**. Параллелизм `vm_concurrent_select_current` упирается в лимит 32 (`search.maxConcurrentRequests` в run), а `scrape_samples_scraped` (self-scrape `vmalert`) растёт вместе с числом правил.

### Повторный run: 40 000 правил и `concurrency: 4`

Повторный run шёл на 800 приложениях (40 000 правил) и 14 узлах (5 / 5 / 4 в зонах a / d / e), `victoria-metrics-k8s-stack` 0.99.1, `replicationFactor: 3`, у каждой группы правил `concurrency: 4`. Пороги снимков — 500, 5 000, 10 000, 15 000, 20 000, 25 000, 30 000, 35 000, 40 000 правил плюс финальный снимок через 10 минут после установки.

Сравнение с первым run (`concurrency: 1`, лимит 32) по `max(vmalert_iteration_duration_seconds)`:

| RULES  | `concurrency: 1` (первый run) | `concurrency: 4` (этот run) | `vm_concurrent_select_current` | `scrape_samples_scraped` (vmalert) |
| ------ | ----------------------------- | --------------------------- | ------------------------------ | ---------------------------------- |
| ~500   | 0.96s                         | 0.59s                       | 0                              | 3 515                              |
| ~5000  | 2.15s                         | 0.80s                       | 2                              | 27 195                             |
| ~10000 | 52.08s                        | 3.78s                       | 7                              | 53 794                             |
| ~15000 | 298.83s                       | 107.29s                     | 128                            | 79 751                             |
| ~20000 | —                             | 347.65s                     | 128                            | 101 233                            |
| ~25000 | —                             | нет данных (429)            | —                              | —                                  |
| ~30000 | —                             | нет данных (429)            | —                              | —                                  |
| ~35000 | —                             | 847.34s                     | —                              | —                                  |
| ~40000 | —                             | 344.46s                     | —                              | —                                  |

`concurrency: 4` даёт выигрыш там, где группа ещё успевает: на ~10 000 правил цикл оценки группы сократился с 52.08 до 3.78 с (в 13.8 раза), на ~15 000 — с 298.83 до 107.29 с (в 2.8 раза). Дальше рост упирается не в `vmalert`, а в data plane: `vm_concurrent_select_current` залипает на лимите 128 (по реплике `vmselect`), время цикла уходит в сотни секунд, а снимать метрики на 25 000–30 000 не удалось — `vmselect` отвечал 429 на snapshots.

Одновременно вылезли два ресурсных ограничения, которых не было на первом run:

- **`vmstorage` падал с OOMKilled (exit 137).** При 40 000 правил и ~5 млн рядов кэши (`tsid`, `indexdb/dataBlocks`, `metricIDs`) при дефолтном `memory.allowedPercent: 60` занимали около 7 GiB из 12Gi лимита, и Pod перезапускался 1–2 раза. После `memory.allowedPercent: 40` кэш `tsid` сжался с 2.9 до 1.9 GiB, и за 40+ минут на 40 000 правил рестартов не было; working set держался 8.5–10.9 GiB.
- **Подъём `search.maxConcurrentRequests` у `vmselect` до 256 сделал хуже.** При 128 запросы стоят в очереди, но цикл группы завершается за ~200–350 с; при 256 (1536 слотов на шесть реплик) `vmalert` отправил тысячи одновременных запросов, и они стали падать по 5-минутному таймауту (`context deadline exceeded`, `vmalert_execution_errors_total` рос тысячами). Лимит возвращён на 128; сам `vmstorage` при 40 000 правил работает на пределе и при 128 (~7.8 ядра из 8), поэтому запас параллелизма без запаса CPU не помогает. В `vmks-values.yaml.tftpl` оставлен комментарий, почему 256 здесь не подходит.

Итог по нагрузке: при 800 apps метрики снимаются с 800 Pod'ов, `vmagent` тянет 34 МБ `/metrics` с каждой реплики `vmalert` (40 000 правил дают по 5 per-rule рядов на правило — `vmalert_alerts_pending`, `vmalert_alerts_firing`, `vmalert_alerting_rules_*`), поэтому self-scrape `vmalert` на 40 000 правил — это ~200 000 рядов на реплику (колонка `scrape_samples_scraped` в таблице выше: 101 233 уже на 20 000 правил). Значения CPU/памяти в `capacity_snapshots.txt` для ~20 000+ пустые: в скрипте сбор шёл по несуществующим `pod_cpu_usage_seconds_total`/`pod_memory_working_set_bytes` (cAdvisor отдаёт `container_*`), а на 25 000–30 000 вдобавок срабатывал 429. Запросы в `QUERIES` исправлены на `container_cpu_usage_seconds_total`/`container_memory_working_set_bytes` с агрегацией по Pod'у, но перезапустить полный прогон на стенде уже не успели.

Точечный снимок `kubectl top` на 40 000 правил (128 запросов на реплику, `memory.allowedPercent: 40`):

| Компонент | CPU на Pod | Memory на Pod |
| --- | --- | --- |
| `vmalert` (2 реплики) | 70–80m | ~1.8 GiB |
| `vmstorage` (3) | ~7.8 ядра (лимит 8) | 9.0–10.1 GiB (лимит 12Gi) |
| `vmselect` (6) | 110–180m | ~2.0 GiB |
| `vminsert` (2) | ~75m | ~0.85 GiB |
| `vmagent` (2) | 2.3–2.7 ядра | 0.7–1.0 GiB |
| `victoria-metrics-operator` (2) | 2m и 127m (leader/пассивный) | 0.1–0.4 GiB |

### Параметры очередей и таймаутов

Поиск выполняется и на `vmstorage`, и на `vmselect`. Дефолт `search.maxConcurrentRequests = 2` даёт на параллельной load от `vmalert` ответ 429 (vmselect) / 503 (vmstorage) и сообщение `couldn't start executing in 10s` (таймаут ожидания в очереди). Текущие значения в testbed (см. [`vmks-values.yaml.tftpl`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/vmks-values.yaml.tftpl)):

| Параметр                                    | Значение | Комментарий                                                                                                                            |
| ------------------------------------------- | -------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `search.maxConcurrentRequests` (дефолт)     | 2        | При параллельной load — 429 (vmselect) / 503 (vmstorage) и сообщение `couldn't start executing in 10s`                                 |
| `search.maxConcurrentRequests` (testbed)    | 128 (vmstorage и vmselect) | В первом run было 32 на каждом компоненте, и этот лимит стал узким местом на ~15 000 правил. На повторном run 256 у vmselect только ухудшили картину (см. раздел про 40 000 правил)                     |
| `search.maxQueueDuration` (testbed)         | 60s      | Максимальное ожидание в очереди перед стартом выполнения запроса                                                                        |
| `search.maxQueryDuration` (vmselect, testbed) | 300s   | Согласовано с `queryTimeout` datasource Grafana (300s), иначе обрезка раньше клиента                                                    |
| `memory.allowedPercent` (vmstorage, testbed) | 40      | На 40 000 правил кэши (`tsid`, `indexdb/dataBlocks`, `metricIDs`) при дефолтных 60 % занимали около 7 GiB из 12Gi, и `vmstorage` падал с OOMKilled (exit 137); 40 % сжимают `tsid` с 2.9 до 1.9 GiB и оставляют запас под merge частей и ingestion |

### Chaos-тест: отказ зоны `ru-central1-e`

Тезис «при `replicationFactor: 3` потеря одной зоны оставляет кворум 2/3» проверен на живом стенде. На узлах зоны `ru-central1-e` запускался привилегированный DaemonSet с `hostNetwork` ([`chaos/zone-isolation.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chaos/zone-isolation.yaml)), который через `iptables` отбрасывал `INPUT`, `OUTPUT` и `FORWARD` в сетевом namespace узла (петлевой интерфейс оставался доступен), а через 180 с сам снимал правила — без обращения к сети. Pod попал на 3 из 4 узлов зоны (на четвёртом не хватило памяти), то есть изолированными оказались `vmstorage-1`, `vmselect-1`, `vmselect-5`, один из двух `vmagent`, Grafana, node-exporter'ы и 86 Pod'ов приложений.

Результаты окна 17:45:20–17:48:30 UTC:

| Проверка | Результат |
| --- | --- |
| Запись через vminsert (`POST /insert/0/prometheus/api/v1/import/prometheus`) | 23 из 23 опросов вернули 204, ошибок не было |
| Чтение через vmselect (`count(up)` на историческом timestamp) | запросы продолжали возвращать данные: 824–884 ряда |
| Узлы зоны | 3 узла ушли в `NotReady`, 116 событий `NodeNotReady`, после снятия изоляции все 14 узлов снова `Ready` |
| Taint-eviction | контроллер успел инициировать удаление 93 Pod'ов, но после возврата сети все они были отменены (`Cancelling deletion`) |
| Контейнеры на изолированных узлах | перезапустились из-за провала liveness/readiness-проб (kubelet не мог достучаться до Pod IP): например, 5 рестартов у `app-141` и `app-205`, 2 у `vmselect-1`/`vmselect-5`, 5 у `vmagent` |
| `vmstorage-1` в зоне e | оставался `Running`, после снятия изоляции вернулся в строй без рестарта |

Запись и чтение не прервались, потому что кворум 2/3 обеспечен `vmstorage` в зонах a и d, а `vminsert`/`vmselect`/`vmalert` продолжали работать на узлах вне зоны e. Побочный эффект `hostNetwork`-изоляции — провал проб kubelet ко всем Pod'ам узла и их рестарт; при реальном отказе зоны то же произойдёт с Pod'ами на потерянных узлах, а taint-eviction сработает, если отказ продлится дольше `tolerationSeconds` (по умолчанию 300 с).

## Важная оговорка: структура выражений и интерпретация результатов

Тяжёлая часть (высококардинальные метрики и 20 тяжёлых `ExtraAlert0xx`) **всегда активна** — отдельного «второго режима» нет. Параметризация кардинальности — через `app.cardinality.*` в [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml) или env в `scripts/deploy_and_snapshot.py` (`APP_TENANTS`, `APP_ROUTES`, `APP_HIST_BUCKETS`, `APP_REGION`, `APP_VERSION`); число тяжёлых правил — `alerts.extra.count` (по умолчанию 40, из них 20 тяжёлых).

Фактический run шёл на «средней» кардинальности `APP_TENANTS=5`, `APP_ROUTES=10` с одним `region` (~6 250 рядов/app по `app_requests_total`), поэтому измеренное потребление CPU/RAM отражает стоимость оценки правил на **низкокардинальных** метриках с `job`-фильтром до одного release. Для трёх `region` и для «высокой» ступени (`APP_TENANTS=50`) результаты следует перепроверять отдельно — load на query engine будет существенно выше.

Все 40 000 правил построены по единому шаблону — прямое сравнение результата PromQL-выражения с threshold (`expr > N`). В шаблоне чарта ([`chart/templates/vmrule.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/templates/vmrule.yaml)) 20 из 40 `ExtraAlert0xx` используют тяжёлые классы PromQL: subqueries (`[5m:1m]`), joins (`group_left`/`on(...)`), `label_join`/`label_replace`, `histogram_quantile` по высококардинальной оси (`sum by (le, tenant_id, route[, status_code])`), `quantile_over_time`/`stddev_over_time`/`predict_linear`. Распределение функций по правилам:

| Характеристика                              | Значение                       |
| ------------------------------------------- | ------------------------------ |
| Всего правил                                | 40 000                         |
| Правил на одно приложение                   | 50 (10 базовых + 40 `ExtraAlert`) |
| из них тяжёлых `ExtraAlert` на приложение   | 20 (subqueries/joins/`label_*`/histogram_quantile high-card/`*_over_time`+`predict_linear`) |
| `rate()`                                    | ~24 800 (62%)                  |
| `histogram_quantile`                        | 8 000 (20%)                    |
| `increase()`                                | 7 200 (18%)                    |
| `max_over_time` / `avg_over_time`           | 6 400 (16%)                    |
| Прямые сравнения gauge (`app_goroutines > N`) | 4 000 (10%)                  |
| `clamp_min` (обёртка делителя)              | 11 200 (28%)                   |
| Subqueries (`[5m:1m]`)                      | ~4 800 (12%, тяжёлая часть)    |
| Joins (`group_left`/`on(...)`)              | ~4 000 (10%, тяжёлая часть)    |
| `label_replace`/`label_join`                | ~2 400 (6%, тяжёлая часть)     |
| `histogram_quantile` по high-card оси       | ~2 400 (6%, тяжёлая часть)     |
| `quantile_over_time`/`stddev_over_time`/`predict_linear` | ~2 400 (6%, тяжёлая часть) |

> Проценты в сумме превышают 100%, так как одно правило может содержать несколько функций (например, `histogram_quantile(..., sum(rate(...)))`).

Что это означает для интерпретации результатов:

- Измеренное потребление CPU и RAM компонентами `vmselect` и `vmstorage` отражает стоимость оценки правил с базовыми функциями (`rate`, `histogram_quantile`, `increase`, `*_over_time`) на низкокардинальных метриках: каждое приложение экспонирует ограниченное число рядов на метрику, а `job`-фильтр сужает выборку до одного release.
- В production-окружении с высокой кардинальностью (тысячи Pod'ов, контейнеров, сервисов в одном `job` или без фильтра) те же `rate()` и `histogram_quantile` будут сканировать значительно больше рядов, а добавление subqueries, joins и `label_*` дополнительно увеличит load на query engine.
- Тест фиксирует ориентир для профиля «много алертов на низкокардинальных метриках»; для тяжёлых PromQL-выражений и высокой кардинальности результаты следует перепроверять отдельно.

## Выводы

Выводы первого run основаны на reliable участке ~500–~15 000 правил; повторный run на 40 000 правил и `concurrency: 4` уточняет картину выше этого участка. Это рабочий сигнал для capacity planning на старте, а не жёсткие универсальные лимиты.

- **`concurrency: 4` помогает до ~15 000 правил:** цикл оценки группы на ~10 000 сократился с 52.08 до 3.78 с, на ~15 000 — с 298.83 до 107.29 с. Начиная с ~20 000 цикл уходит в сотни секунд (347.65 с на 20 000, до 847 с на 35 000), то есть группа оценивается в 3–14 раз дольше `evaluationInterval: 1m`.
- **На 40 000 правил узкое место смещается в `vmstorage`:** `vm_concurrent_select_current` залипает на 128, CPU `vmstorage` работает на пределе ~7.8 ядра из 8, а подъём `search.maxConcurrentRequests` у `vmselect` до 256 приводит к 5-минутным таймаутам запросов. Увеличивать параллелизм без запаса CPU на `vmstorage` бессмысленно.
- **Память `vmstorage` — вторая стена:** с ~651 MiB (500 правил) до ~5348 MiB (15 000) в первом run и до OOMKilled (exit 137) при 40 000 правил и лимите 12Gi. `memory.allowedPercent: 40` останавливает OOM, но уменьшает кэши; на 40 000 правил это компромисс, а не решение.
- **Control plane не является узким местом:** RPS API server стабилен (~18–22 req/s), p99 в пределах 45–96 ms, CPU `kube-apiserver` 88–119m — и на 800 приложениях, и на 40 000 правил.
- **Отказ зоны переживается на кворуме 2/3:** изоляция трёх узлов `ru-central1-e` на 180 с (включая `vmstorage-1`) не прервала запись (23/23 ответа 204) и чтение; после возврата сети taint-eviction для 93 Pod'ов была отменена, Pod'ы вернулись на узлы.
- **Метрики тяжёлого профиля не экспортируются — заменены доступными аналогами** (см. «Куда делись метрики»). В `QUERIES` скриптов замены внесены.
- **Поведение `VMRule`/ConfigMap стабильно:** operator предсказуемо дробит правила около `ConfigDataBudgetBytes`; при росте числа правил число `vm-...-rulefiles-*` ConfigMap растёт ступенчато, и новые ConfigMap могут вызывать recreation Pod'а `vmalert`. Для будущих изменений стоит использовать батчи или GitOps с контролируемым темпом.

### Куда делись метрики (`vm_rows_scanned_total`, `vmalert_evaluation_duration_seconds`, `vmalert_evaluations_total`)

Этих рядов нет в экспорте используемой версии VictoriaMetrics — instant-запросы по ним всегда возвращают пустой вектор. Проверка списка экспортируемых метрик и исходников `vmalert` (`app/vmalert/rule/group.go`, `alerting.go`) показывает фактическую картину:

- `vm_rows_scanned_total` — такого названия нет. VictoriaMetrics экспортирует счётчики сканирования как histogram `vm_rows_scanned_per_query{_sum,_count,_bucket}`; есть также `vm_rows_read_per_query`, `vm_rows_read_per_series`, `vm_rows_merged_total`, `vm_rows_added_to_storage_total`, `vm_rows_inserted_total`. Замена: `sum(rate(vm_rows_scanned_per_query_sum{...}[5m]))`.
- `vmalert_evaluation_duration_seconds` и `vmalert_evaluations_total` — таких метрик нет. Длительность и число оценок экспортируются **на уровне группы правил**, а не отдельного правила: `vmalert_iteration_duration_seconds` (Summary: `_sum`/`_count`, квантили), `vmalert_iteration_total`, `vmalert_iteration_missed_total`, `vmalert_iteration_reset_total`; на уровне процесса — `vmalert_execution_total` и `vmalert_execution_errors_total`. Замена: `max(vmalert_iteration_duration_seconds{...})` и `sum(rate(vmalert_execution_total{...}[5m]))`.
- `vm_search_latency_seconds` — такого названия нет; длительность запросов экспортируется как Summary `vm_request_duration_seconds` (квантили, `_sum`/`_count`) на vmselect/vmstorage. Замена: `max(vm_request_duration_seconds{...})`.

Для диагностики насыщения vmselect доступны `vm_concurrent_select_current`, `vm_concurrent_select_capacity`, `vm_concurrent_select_limit_reached_total`, `vm_concurrent_select_limit_timeout_total`, а счётчики кэшей — `vm_cache_requests_total`/`vm_cache_misses_total`.

### Почему пересоздавался vmalert

`vmalert` пересоздавался не сам по себе, а по вине `victoria-metrics-operator`. Reconcile-цикл operator'а собирает все `VMRule` и упаковывает их в ConfigMap'ы `vm-<vmalert-name>-rulefiles-<i>`; при росте количества правил объём сжатых правил превышает `ConfigDataBudgetBytes` (по умолчанию 512 KiB), и operator **добавляет новый ConfigMap**. Эти ConfigMap монтируются в Pod `vmalert` как `volume`/`volumeMount`, поэтому появление нового ConfigMap меняет спецификацию Pod'а — operator делает rolling restart `vmalert`. Если число ConfigMap'ов не меняется, обновления подхватываются через SIGHUP без restart.

То есть при росте числа правил restarts `vmalert` — штатное следствие ступенчатого добавления `rulefiles-*`, а не сбой. Это же объясняет сброс счётчиков `rate()` и временные всплески CPU/memory `vmalert` (после restart он заново читает `ALERTS_FOR_STATE` и восстанавливает состояние). Митигация — контролируемый темп apply (батчи) или GitOps, а также увеличение `ConfigDataBudgetBytes`, чтобы бакеты менялись реже.

## Итог

На участке ~500–~15 000 правил профиль «много алертов на низкокардинальных метриках» упирается в параллелизм `vmselect` и быстро растущую память `vmstorage`; `concurrency: 4` откладывает насыщение примерно втрое (на ~15 000 цикл 107 с вместо 299 с), но не отменяет его. На 40 000 правил узким местом становится CPU `vmstorage` (8 ядер на реплику): цикл оценки группы растягивается до 200–850 с при интервале 1m, а кэши при дефолтных 60 % памяти приводят к OOMKilled — `memory.allowedPercent: 40` убирает падения ценой меньших кэшей. Control plane (`kube-apiserver`, `operator`) остаётся в рамках и на 800 приложениях. Отказ зоны `ru-central1-e` переживается на кворуме 2/3 без потери записи и чтения. Полученные ориентиры следует перепроверять на своей кардинальности и своём профиле PromQL.
