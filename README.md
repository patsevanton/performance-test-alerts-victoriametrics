# Нагрузочное тестирование VictoriaMetrics: рост числа алертов и поведение vmalert, vmselect и vmstorage

## Введение

Это стенд для одного вопроса: **как рост числа правил в `VMRule` нагружает кластер VictoriaMetrics и какие ориентиры по CPU, памяти и параллелизму запросов это даёт для capacity planning?** Стенд поднимает `victoria-metrics-k8s-stack` в Yandex Managed Kubernetes: `VMCluster` хранит ряды, `vmalert` оценивает правила и пишет состояние алертов обратно в TSDB, а `victoria-metrics-operator` синхронизирует `VMRule` из Kubernetes API в ConfigMap'ы и пересоздаёт Pod'ы `vmalert`.

Нагрузку создают 300 экземпляров приложения, каждый со своими метриками и 50 правилами. Отдельно проверяется устойчивость кластера: отказ зоны `ru-central1-f` сетевой изоляцией узлов ([`chaos/zone-isolation.yaml`](chaos/zone-isolation.yaml)) и отключением зоны на NLB ([`chaos/nlb-zone.sh`](chaos/nlb-zone.sh)), а также drain узла.

Задача — не «уронить», а измерить: как растут CPU, память, RPS и время оценки правил, сохраняется ли запись и чтение при отказе зоны и где возникает узкое место.

Reliable snapshots доступны только до threshold ~15 000 правил: выше `vmselect` упирается в лимит параллельности и отдаёт 429, из-за чего скрипт сбора перестаёт получать метрики (подробности — в разделе «Результаты замеров»). Поэтому статья фиксирует проверяемые результаты на участке ~500–15 000 правил, и этот же уровень задан как целевой профиль стенда — **15 000 правил** (300 приложений × 50).

### Вопросы, на которые отвечает статья

1. **Как рост числа правил влияет на CPU и память** `vmalert`, `vmselect`, `vmstorage`, `vminsert` и `vmagent`?
2. **Где возникает узкое место** при росте числа правил и что меняет `concurrency: 4`?
3. **Как ведут себя очереди и таймауты** `vmselect` и `vmstorage`, когда параллельных запросов становится больше?
4. **Нагружает ли массовое применение `VMRule` control plane** — `kube-apiserver` и `victoria-metrics-operator` — и почему пересоздаётся `vmalert`?
5. **Сохраняется ли оценка правил и состояние алертов** (pending/firing) при restart `vmalert` и какова цена восстановления?
6. **Переживает ли кластер отказ зоны** `ru-central1-f` на кворуме 2/3, и что происходит с Pod'ами и метриками?
7. **Чем `nlb-disable` отличается от сетевой изоляции зоны** и что показывает drain узла?

Ответы — в заключении, после разбора стенда и результатов замеров.

## Testbed: Yandex Managed K8s + vmks

Terraform в Yandex Cloud разворачивает инфраструктуру: кластер Managed Kubernetes (`k8s.tf`), сеть, NAT-шлюз и Traefik. Сам стек мониторинга `victoria-metrics-k8s-stack` в namespace `vmks` Terraform не ставит: `monitoring.tf` только рендерит `vmks-values.yaml` через `local_file`, а стек устанавливается вручную командой `helm upgrade --install` ниже. Факты о размещении стенда (платформа и число узлов, зоны, квоты, публичные адреса) описаны в [`AGENTS.md`](AGENTS.md), раздел «Стенд»: здесь остаются только адреса и версии, нужные читателю.

Публичный адрес есть только у балансировщика Traefik, и из него через `sslip.io` формируются FQDN сервисов: `terraform output grafana_url`, `terraform output vmselect_url`, `terraform output vmalert_url`, `terraform output alertmanager_url`. Исходники инфраструктуры: [`k8s.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/k8s.tf), [`net.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/net.tf), [`ip-dns.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/ip-dns.tf), [`monitoring.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/monitoring.tf).

Перед установкой применяется PriorityClass [`priority-class.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/priority-class.yaml), затем стек мониторинга устанавливается через Helm-чарт `victoria-metrics-k8s-stack` (версия 0.100.2) в namespace `vmks`:

```bash
kubectl apply -f priority-class.yaml

helm upgrade --install vmks oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
  --namespace vmks --create-namespace \
  --version 0.100.2 \
  --wait --values vmks-values.yaml
```

`helm upgrade` не обновляет CRD из каталога `crds/`: при переходе 0.99.1 → 0.100.2 оператор 0.76.0 падает с `VMEstimator is missing at Kubernetes CRDs`, и релиз остаётся в статусе `failed`. Поэтому в [`vmks-values.yaml.tftpl`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/vmks-values.yaml.tftpl) включено штатное обновление CRD через values оператора:

```yaml
victoria-metrics-operator:
  crds:
    upgrade:
      enabled: true
      forceConflicts: true
```

Хук `pre-install,pre-upgrade,pre-rollback` запускает Job `vmks-crds-upgrade-crds`, который распаковывает вшитый в чарт `crd.yaml.bz2` и применяет CRD через `kubectl apply --server-side`. Ключ должен быть с префиксом сабчарта `victoria-metrics-operator`, иначе Helm молча его игнорирует. `forceConflicts: true` обязателен: CRD из каталога `crds/` созданы field manager `helm`, а хук применяет их от `kubectl`, и без флага server-side apply падает с конфликтом `conflict with "helm" ... .spec.versions`, Job уходит в `BackoffLimitExceeded`, а `helm upgrade` откатывается. Ручной `kubectl apply` CRD перед обновлением больше не нужен.

Values генерируются из шаблона [`vmks-values.yaml.tftpl`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/vmks-values.yaml.tftpl) через Terraform `templatefile` (`monitoring.tf`); FQDN Grafana формируется из публичного IP Traefik (`terraform output grafana_url`). Пароль Grafana извлекается из секрета:

```bash
kubectl get secret vmks-grafana -n vmks -o jsonpath='{.data.admin-password}' | base64 --decode; echo
```

Все компоненты vmks (`vmstorage`, `vmselect`, `vminsert`, `vmalert`, `vmagent`, `alertmanager`, `victoria-metrics-operator`, `node-exporter`, `kube-state-metrics`) запускаются с `priorityClassName: vmks-critical`, чтобы не вытесняться apps-load ([`priority-class.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/priority-class.yaml)).

В Yandex Managed K8s control-plane компоненты (`kube-controller-manager`, `kube-scheduler`, `kube-etcd`) недоступны для скрейпинга — master управляемый и вне кластера. В `vmks-values.yaml.tftpl` отключены соответствующие scrape-job и recording-правила (`kubeControllerManager`, `kubeScheduler`, `kubeEtcd`, группы `etcd`, `kubernetes-system-scheduler`, `kubernetes-system-controller-manager`, `kube-scheduler.rules`), иначе `vmagent` плодит `ScrapePoolHasNoTargets`, а `vmalert` — `RecordingRulesNoData`.

### Топология стека

Все многоподные компоненты разложены по зонам `ru-central1-a/-d/-f` через `topologySpreadConstraints` (`maxSkew: 1`); CRD `VMAlert` поддерживает это поле, поэтому `vmalert` тоже размещается через него. У компонентов `VMCluster` (`vmstorage`, `vmselect`, `vminsert`) и у `alertmanager` зональный spread строгий — `whenUnsatisfiable: DoNotSchedule` (issue #14, #23): при `ScheduleAnyway` планировщик вправе собрать реплики в одной зоне, и потеря зоны уносит их вместе. Зональные PV при этом не мешают: storage class `yc-network-ssd` в Yandex Managed K8s создаётся с `volumeBindingMode: WaitForFirstConsumer`, поэтому диск создаётся в зоне уже выбранного Pod'а. У `vmalert`, `vmagent`, `victoria-metrics-operator` и `kube-state-metrics` остаётся `ScheduleAnyway`: дисков у них нет, а capacity зоны f ограничена (см. [`AGENTS.md`](AGENTS.md), раздел «Стенд»), и `Pending` там дороже риска.

- `vmcluster` с `replicationFactor: 3` и шестью `vmstorage` — по одному на узел (65 Gi `yc-network-ssd`, PDB `minAvailable: 4`, limits 8 CPU / 8Gi);
- шесть `vmselect` (PDB `minAvailable: 4`, limits 4 CPU / 4Gi);
- два `vminsert` и два `vmagent` (HA-репликация скрейпинга, `dedup.minScrapeInterval: 20s`);
- два `vmalert` (`evaluationInterval: 1m`, PDB `minAvailable: 1`);
- три `alertmanager` в кластерном режиме — по одной реплике в каждой зоне, с persistence для silences (1 Gi, PDB `minAvailable: 2`);
- два `victoria-metrics-operator` с leader election (PDB `minAvailable: 1`);
- два `kube-state-metrics` (PDB `minAvailable: 1`, `labeldrop` на `instance` и упрощение `pod` в `VMServiceScrape`), чтобы рестарт одного Pod'а не оставлял пробел в `kube_*` (issue #16, #21);
- два Pod'а Traefik в разных зонах (PDB `minAvailable: 1`), чтобы отключение зоны на балансировщике не убирало весь внешний доступ (issue #17, #24).

![Стенд: Managed Kubernetes в трёх зонах и стек vmks](docs/stand.svg)

`replicationFactor: 3` при трёх `vmstorage` означает, что шардирования нет: каждая серия пишется на все три узла, и ёмкость записи равна ёмкости одного узла. На профиле 15 000 правил (300 приложений) три узла упираются в CPU: ~6.5 млн активных серий на узел, 57 % строк вставляются медленно (`vm_slow_row_inserts_total`), merge не успевает, очередь `vmagent` переполняется и данные теряются. Поэтому `vmstorage` шесть при том же `replicationFactor: 3`: серии делятся на шесть узлов, на каждый приходится ~половина записи — ~116k samples/s и ~0.1 % медленных вставок. Потеря одной зоны (два узла) оставляет 4/6 узлов и кворум записи 2/3. Важно: `yc-network-ssd` — зональный диск ([Yandex Cloud: диски](https://yandex.cloud/ru/docs/compute/concepts/disk)), поэтому Pod `vmstorage` из потерянной зоны не переезжает в другую зону до её восстановления.

![Два потока: запись метрик и оценка правил](docs/data-flow.svg)

### Версии компонентов

Версии зафиксированы в нескольких файлах; таблица ниже — сводка, по ней удобно проверять отставание:

| Компонент | Версия | Где зафиксирована |
| --- | --- | --- |
| Kubernetes master и worker nodes | 1.35 | [`k8s.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/k8s.tf) |
| Terraform provider `yandex-cloud/yandex` | `~> 0.260` | [`versions.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/versions.tf) |
| Terraform providers `hashicorp/helm`, `time`, `local` | 3.3.0, 0.14.2, 2.9.1 | [`versions.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/versions.tf) |
| Traefik chart | 43.2.0 | [`k8s.tf`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/k8s.tf) |
| `victoria-metrics-k8s-stack` | 0.100.2 | команда установки в этом разделе |
| Go и образ сборки | 1.26, `golang:1.26-trixie` | [`app/go.mod`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/go.mod), [`app/Dockerfile`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/Dockerfile) |
| `prometheus/client_golang` | 1.25.0 | [`app/go.mod`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/go.mod) |
| GitHub Actions | `actions/checkout@v7.0.1`, `docker/login-action@v4.8.0`, `docker/build-push-action@v7.4.0`, `huggingface/semver-release-action@v1.1.1` | [`.github/workflows/docker.yml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/.github/workflows/docker.yml) |

Версии `victoria-metrics-operator`, `kube-state-metrics` и `prometheus-node-exporter` приходят как зависимости чарта `victoria-metrics-k8s-stack` и обновляются вместе с ним.

### Проверка манифестов

Шаблоны чарта и манифесты проверяются без кластера — локально и в CI ([`.github/workflows/checks.yml`](.github/workflows/checks.yml)):

```bash
scripts/validate-manifests.sh
```

Скрипт делает `helm lint`/`helm template chart`, затем `kubeconform -strict` (схемы `VMRule` и `VMServiceScrape` берутся из [datreeio/CRDs-catalog](https://github.com/datreeio/CRDs-catalog)) и `yamllint` по `priority-class.yaml`, `chaos/zone-isolation.yaml` и `chart/values.yaml`. Нужны `helm` 3.8+, `kubeconform` 0.8.x и `yamllint`.


## Что генерирует load

Load — 300 экземпляров приложения Golden Signal App (целевой профиль, 15 000 алертов), каждый в своём namespace как отдельный Helm release. Приложение ([`app/main.go`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/app/main.go)) экспонирует метрики через `prometheus/client_golang`. Тяжёлые алерты на кардинальные метрики PromQL всегда активны и параметризуются через `app.cardinality.*` и `alerts.extra.count` в [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml).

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

- `method` — в коде перечислены `GET`, `POST`, `PUT`, `DELETE`, `PATCH`, но фактический трафик даёт только `GET`: фоновый клиент вызывает `client.Get("http://localhost:8080/work")` (`app/main.go`), а проба `/healthz` не инкрементит `app_requests_total`. В рядах одна варианта — `GET` (1);
- `endpoint` — `/work`, `/healthz`, `/metrics`, `/api/v1`, `/api/v2` (5);
- `status_code` — `200`, `429`, `500`, `503`, `504` (5); вероятности: `500` — 20 %, `429`/`503`/`504` — по 5 % каждая, иначе `200`;
- `route` — `route-0` … `route-(APP_ROUTES-1)` (по умолчанию 10);
- `tenant_id` — `tenant-0` … `tenant-(APP_TENANTS-1)` (по умолчанию 5);
- `region` — из env `APP_REGION`; по умолчанию не задан, приложение подставляет `unknown`, то есть одна варианта. Шаблон Deployment не ставит на Pod лейбл зоны, поэтому автоматически зона не подхватывается. Три варианты получаются только при явном `--set app.cardinality.region`;
- `version` — из env `APP_VERSION`; по умолчанию `appVersion` чарта (1.9.3), одну варианту можно переопределить через `app.cardinality.version`.

Каждые 2 секунды приложение само отправляет фоновый запрос на `/work`, который выбирает случайные `tenant`/`route`/`endpoint`/`status_code`; HTTP-метод при этом всегда `GET` (клиент вызывает `client.Get`). Запрос инкрементит все высококардинальные метрики с полным набором лейблов. Эндпоинт `/metrics` отдаёт метрики в формате Prometheus.

### Оценка кардинальности

Формула числа рядов на `app_requests_total`: `APP_TENANTS × APP_ROUTES × 1 method × 5 endpoint × 5 status_code × (число region) × (число version)`, где `method` всегда `GET`.

- «Средняя» ступень (`APP_TENANTS=5`, `APP_ROUTES=10`, один `region`): 5 × 10 × 5 × 5 × 1 × 1 = **1 250 рядов на приложение** (~375 тыс. рядов на 300 apps по одному counter'у).
- Та же ступень с тремя `region`: **3 750 рядов на приложение** (~1.1 млн рядов на 300 apps).
- «Высокая» ступень (`APP_TENANTS=50`, `APP_ROUTES=10`, один `region`): **12 500 рядов на приложение** (~3.75 млн рядов на 300 apps); с тремя `region` — 37 500 (~11.25 млн).

**Стенд работает на «средней» ступени с одним `region`**: дефолтные `app.cardinality.tenants=5`, `app.cardinality.routes=10` из [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml) не переопределяются, а `APP_REGION` остаётся пустым (env реальных Pod'ов: `APP_TENANTS=5`, `APP_ROUTES=10`, `APP_HIST_BUCKETS=5`). То есть на приложение приходится ~1 250 рядов по `app_requests_total` (с тремя `region` было бы 3 750).

![Кардинальность: сколько рядов даёт одно приложение](docs/cardinality.svg)

Передавать параметры кардинальности при деплое можно через env в `scripts/deploy_and_snapshot.py` или напрямую `--set app.cardinality.tenants=50,app.cardinality.routes=10`.

### Профиль правил

На каждый release через Helm chart ([`chart`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/tree/main/chart)) создаются `Service`, `VMServiceScrape` (автосбор метрик `vmagent`'ом) и `VMRule` с правилами. `VMRule` ([`chart/templates/vmrule.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/templates/vmrule.yaml)) содержит 10 базовых алертов (`HighErrorRate`, `CriticalErrorRate`, `HighLatency`, `HighLatencyP99`, `HighAverageLatency`, `HighGoroutineCount`, `CriticalGoroutineCount`, `LowTraffic`, `TrafficSpike`, `ErrorBurst`) и 40 дополнительных `ExtraAlert0xx`, итого 50 на приложение. Все выражения фильтруются по `job` label, равному имени release, поэтому каждый `VMRule` работает только со своими рядами, и ряды реально существуют в TSDB.

Из 40 `ExtraAlert0xx` **20 правил — тяжёлый PromQL** (помечены `heavy: "true"`), 20 — простой профиль. Распределение классов по 20 тяжёлым (при `alerts.extra.count=40`):

| Класс                          | Правил | Шаблоны (ExtraAlert0xx) |
| ------------------------------ | ------ | ----------------------- |
| Subqueries                     | 4      | 001, 003, 005 (`max_over_time(rate(...)[5m:1m])`), 019 (`stddev_over_time(rate(...)[10m:1m])`) |
| `changes(...[10m])`            | 3      | 002, 004, 006 |
| Joins                          | 5      | 007–011 (`* on(route,tenant_id) group_left(region) ...`, `or on(...)`, `and on(...)`) |
| `label_replace`/`label_join`   | 3      | 012–014 (012 — `label_replace` → `tenant_route`, 013 — `label_join` → `tenant_route`, 014 — `label_replace` → `tenant_group`) |
| `histogram_quantile` по high-card оси | 3 | 015–017 (`sum by (le, tenant_id, route[, status_code])`) |
| `*_over_time` + `predict_linear` | 3    | 018–020 (`quantile_over_time`, `stddev_over_time`, `predict_linear`) |

Функции `deriv` в шаблоне нет; `[5m:1m]` есть только у `ExtraAlert001/003/005`, у `ExtraAlert002/004/006` — `changes(...[10m])`, ещё одна subquery `[10m:1m]` — у `ExtraAlert019`. `ExtraAlert014` строит `tenant_group`, а не `tenant_route`.

Часть тяжёлых правил ссылается на высококардинальные метрики `app_inflight_requests`, `app_cache_operations_total`, `app_queue_size`, `app_request_duration_seconds`. Все тяжёлые правила фильтруются по `job="{{ appName }}"`.

Группа `VMRule` создаётся с `concurrency: 4` (`alerts.concurrency` в [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml)): по умолчанию `vmalert` оценивает правила внутри группы последовательно, и 50 правил в группе не укладываются в `evaluationInterval: 1m` (issue #3). Параллельная оценка четырёх правил ускоряет цикл и остаётся в пределах `search.maxConcurrentRequests: 128` на реплику `vmselect`.

**Итого при 300 экземплярах:** 300 Deployment, 300 Service, 300 `VMServiceScrape`, 300 `VMRule`, 15 000 правил (6 000 тяжёлых + 9 000 простых).

![Профиль правил: 15 000 правил на 300 приложений](docs/rule-profile.svg)

### Ресурсные требования генератора load

При 300 экземплярах (requests/limits из [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml)):

| Ресурс          | На 1 Pod | На 300 Pods        |
| --------------- | -------- | ------------------ |
| CPU requests    | 10m      | 3 000m (3 cores)   |
| CPU limits      | 20m      | 6 000m (6 cores)   |
| Memory requests | 16Mi     | ~4.7 GiB           |
| Memory limits   | 50Mi     | ~14.6 GiB          |

## Как разворачивается testbed

### PriorityClass

```bash
kubectl apply -f priority-class.yaml
```

### victoria-metrics-k8s-stack

Команда установки vmks вместе с применением PriorityClass приведена в разделе «Testbed» выше.

### Генерация имён и развёртывание приложений

Шаг 1 — генерация имён `app-1` … `app-N` в `app-names.txt` (скрипт пишет последовательные `app-1` … `app-N`, без случайных слов):

```bash
scripts/generate-app-names.sh 300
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
- При `alerts_count >= TARGETS[next_idx]` делает instant-запрос всех метрик из `QUERIES` через Prometheus API vmselect (CPU, память Pod'ов `vmks`, load на `kube-apiserver`, `vm_http_requests_total` компонент, `vmalert_iteration_duration_seconds`, `vm_concurrent_select_current`, `scrape_samples_scraped`) через `ThreadPoolExecutor(max_workers=16)`. В snapshot записываются расчётное число правил, `alerts_count_estimated=False`, `installed`. **Ограничение:** при десятках тысяч правил `vmselect` упирается в `search.maxConcurrentRequests` и часть метрик после трёх ретраев остаётся `None` (подробнее — в разделе «Результаты замеров»).
- После последнего threshold выжидает `SETTLE_WAIT` (по умолчанию 600 с) и делает финальный snapshot «после через 10 мин установки N app».
- `MIN_SNAPSHOT_GAP` сохранён как env для совместимости, но не применяется при последовательном деплое.

Результаты — `capacity_snapshots.json` (сырые значения + число `VMRule` и rules) и `capacity_snapshots.txt` (форматированная таблица). Thresholds скрипта заданы литералом `TARGETS = [500, 5000, 10000, 15000]`; при дефолтных `TARGET_APPS=300` и `ALERTS_PER_APP=50` последний совпадает с `EXPECTED_MAX_ALERTS = TARGET_APPS * ALERTS_PER_APP` = 300 × 50 = 15 000. `EXPECTED_MAX_ALERTS` используется только в заголовке таблицы и в пороги не подставляется. Скрипт использует только стандартную библиотеку Python 3. Для досрочной остановки — Ctrl-C: собранные snapshots будут выгружены.

После прогона можно дособрать пропущенные значения историческими запросами через [`scripts/backfill_snapshots.py`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/scripts/backfill_snapshots.py) (по одному `query_range` на метрику по всему окну теста). Он перезаписывает `capacity_snapshots.json`/`.txt`, заполняя `null`-ячейки ближайшим отсчётом, в том числе CPU/MEM по `container_cpu_usage_seconds_total`/`container_memory_working_set_bytes` (запросы совпадают с `deploy_and_snapshot.py`). На практике это восстанавливает данные только там, где метрики реально скрейпились: выше ~15 000 значения недостоверны из-за пропусков скрейпа и restart Pod'ов.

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

![Почему пересоздаётся vmalert](docs/rules-restart.svg)

### Сохранение состояния: remoteRead/remoteWrite и ALERTS_FOR_STATE

`vmalert` настроен на запись и чтение состояния из `VMCluster` (поля `remoteWrite` и `remoteRead` в CR `VMAlert`, их проставляет чарт vmks):

- `remoteWrite` — при каждой оценке `vmalert` пишет ряды `ALERTS` и `ALERTS_FOR_STATE` в `VMCluster` (через `vminsert`);
- `remoteRead` — при старте процесса `vmalert` однократно восстанавливает состояние, запрашивая ряды `ALERTS_FOR_STATE` (через `vmselect`).

`ALERTS_FOR_STATE` содержит полную информацию о состоянии каждого алерта (`ActiveAt`, `for` duration и т.д.), необходимую для восстановления после restart. Две реплики `vmalert`, remoteRead/remoteWrite и Alertmanager в кластерном режиме восстанавливают состояние без потерь: после restart `vmalert` читает `ALERTS_FOR_STATE` один раз и продолжает оценку.

![Состояние алертов: запись и восстановление при restart vmalert](docs/alert-state.svg)

## Результаты замеров

### Что измеряется достоверно, а что — нет

**Reliable snapshots есть только до threshold ~15 000 правил**. Ниже два прогона с разными условиями:

- **Первый прогон** (таблицы CPU/MEM/RPS/метрик компонентов ниже): 1699 приложений и 84 950 правил, 32 узла, `victoria-metrics-k8s-stack` 0.90.2, `search.maxConcurrentRequests=32`, `vmstorage.limits.memory: 6Gi`, `concurrency: 1`. Reliable участок ~500–~15 000 правил, дальше сбор деградировал по трём причинам:
  1. **429 от vmselect на snapshots.** Скрипт снимает ~30 метрик через `ThreadPoolExecutor(max_workers=16)` параллельно. Когда `vmalert` начинает оценивать десятки тысяч правил, `vmselect` упирается в `search.maxConcurrentRequests=32` и отвечает 429/таймаутами (`couldn't start executing in 60s`). В тогдашней версии скрипта одна ошибка в `fetch_snapshot` роняла весь snapshot — на порогах ~20 000 и ~30 000 в JSON попали `null` (в логе: `snapshot fetch failed: HTTP Error 429: Too Many Requests`). Сейчас это поведение изменено: `fetch_one_retry` делает 3 попытки со сдвигом времени запроса на `SNAPSHOT_LOOKBACK` назад, ловит `HTTPError`/исключения и по исчерпании попыток возвращает `None` только для одной метрики, а в лог пишет `fetch failed after 3 attempts: <query>... -> <ошибка>` (см. `scripts/deploy_and_snapshot.py`).
  2. **Пропуски скрейпа kubelet-метрик.** В том прогоне с порога ~30 000 `vmagent` не успевал доставлять kubelet-метрики: запросы шли по `pod_cpu_usage_seconds_total`/`pod_memory_working_set_bytes`, которых cAdvisor не экспортирует, поэтому CPU/MEM в снимках оставались пустыми. С коммита `683fd6f` оба скрипта используют `container_cpu_usage_seconds_total`/`container_memory_working_set_bytes` с агрегацией `sum by (pod)` и фильтрами `container!=""`, `image!=""`.
  3. **Restart Pod'ов.** Ближе к концу длительного прогона (после 8-го часа) `vmstorage-*` и `vmalert` пересоздавались: `vmstorage` — из-за eviction по memory pressure на узлах стенда (`The node was low on resource: memory`), `vmalert` — при изменении набора ConfigMap с правилами. Счётчики `rate()` после restart обнуляются, что делает поздние CPU-значения бессмысленными.
- **Второй прогон** (сравнение `concurrency: 4` в заключении): 800 приложений (40 000 правил), 14 узлов (5 / 5 / 4 в зонах a / d / e), `victoria-metrics-k8s-stack` 0.99.1, `search.maxConcurrentRequests=128` (пробовали 256), `concurrency: 4`. На ~20 000 правил цикл оценки группы — 347.65 с, на ~25 000–30 000 снимки снять не удалось из-за 429, а CPU/MEM для ~20 000+ остались пустыми, потому что `QUERIES` тогда ещё ходили по `pod_*`. Полного надёжного прогона выше ~15 000 правил нет и в этом прогоне.

Досбор пропущенных значений через backfill по сохранённым в TSDB данным (`scripts/backfill_snapshots.py`) заполняет часть ячеек, но выше ~15 000 они недостоверны: метрики `vm_rows_scanned_total`, `vmalert_evaluation_duration_seconds`, `vmalert_evaluations_total`, `vm_search_latency_seconds` **вообще не экспортируются** используемой версией VictoriaMetrics (instant-запросы всегда пусты), поэтому колонка `HEAVY` остаётся частично пустой. Чем их заменить — в разделе «Куда делись метрики».

Вывод: **таблицы ниже reliable для ~500–~15 000 правил** первого прогона и должны трактоваться как «рост на старте».

Таблицы ниже описывают условия первого прогона (`search.maxConcurrentRequests=32`, `vmstorage.limits.memory: 6Gi`, 1699 приложений, 32 узла, chart 0.90.2, `concurrency: 1`); действующая конфигурация стенда в `vmks-values.yaml.tftpl` — 128, 8Gi и `memory.allowedPercent: 40`.

### CPU (в среднем на Pod, millicores)

| RULES  | vmalert | vmstorage | vmselect | vminsert | vmagent | operator |
| ------ | ------- | --------- | -------- | -------- | ------- | -------- |
| ~500   | 10m     | 72m       | 11m      | 38m      | 76m     | 4m       |
| ~5000  | 415m    | 629m      | 295m     | 88m      | 275m    | 25m      |
| ~10000 | 1835m   | 2481m     | 805m     | 186m     | 676m    | 52m      |
| ~15000 | 1177m   | 3354m     | 361m     | 137m     | 1327m   | 73m      |

Рост CPU сосредоточен в `vmalert`, `vmstorage` и `vmagent`: `vmalert` выполняет оценку правил и порождает параллельные подзапросы к `vmstorage`, а `vmagent` скрейпит `vmalert`. Скачок на ~10 000 (`vmalert` 1835m, `vmstorage` 2481m) совпадает с первым массовым пересбором ConfigMap и restart `vmalert` при росте числа бакетов правил, после чего значения частично откатываются. `vmselect` и `vminsert` остаются заметно ниже.

![CPU компонентов по мере роста числа правил](docs/cpu.svg)

### Memory (в среднем на Pod, MiB working set)

| RULES  | vmalert | vmstorage | vmselect | vminsert | vmagent | operator |
| ------ | ------- | --------- | -------- | -------- | ------- | -------- |
| ~500   | 54Mi    | 651Mi     | 62Mi     | 75Mi     | 157Mi   | 42Mi     |
| ~5000  | 420Mi   | 1594Mi    | 89Mi     | 110Mi    | 217Mi   | 92Mi     |
| ~10000 | 1521Mi  | 4541Mi    | 859Mi    | 170Mi    | 334Mi   | 178Mi    |
| ~15000 | 2353Mi  | 5348Mi    | 1081Mi   | 451Mi    | 401Mi   | 238Mi    |

`vmstorage` растёт быстрее всех: на участке ~500–~15 000 `working_set` растёт с ~651 MiB до ~5348 MiB. При лимите 6 Gi `vmstorage` на ~15 000 подходит вплотную к нему. Память `vmalert` также растёт заметно (~54 → ~2353 MiB) — за счёт состояния тысяч алертов в памяти и рядов `ALERTS`/`ALERTS_FOR_STATE`.

![Память компонентов по мере роста числа правил](docs/memory.svg)

### RPS и операционные метрики

| RULES  | API Server RPS | API Server p99 lat | API Server CPU | vmselect HTTP RPS | vmstorage HTTP RPS | vminsert HTTP RPS |
| ------ | -------------- | ------------------ | -------------- | ----------------- | ------------------ | ----------------- |
| ~500   | 17.8           | 45 ms              | 88m            | 6.9               | 0.3                | 13.6              |
| ~5000  | 20.5           | 50 ms              | 103m           | 148.9             | 0.3                | 17.6              |
| ~10000 | 19.6           | 51 ms              | 105m           | 288.0             | 0.3                | 27.2              |
| ~15000 | 22.1           | 96 ms              | 119m           | 94.6              | 0.3                | 25.8              |

RPS API server почти не зависит от числа правил (~18–22 req/s), p99 остаётся в пределах 45–96 ms, CPU `kube-apiserver` — 88–119m: control plane не является узким местом относительно data plane. HTTP RPS `vmselect` растёт с ~6.9 до ~288 на участке ~500–~10 000 — поток запросов от `vmalert` (restore `ALERTS_FOR_STATE` + eval). Падение `vmselect` RPS на ~15 000 (94.6) — артефакт: в этот момент начинаются пропуски скрейпа и частичная деградация доставки метрик `vm_http_requests_total`.

![Control plane и data plane: RPS по порогам числа правил](docs/control-plane.svg)

### Метрики компонентов, выросшие при load

| RULES  | vmalert_iteration_duration (max) | vm_concurrent_select_current | vmagent scrape_samples (vmalert) |
| ------ | -------------------------------- | ---------------------------- | -------------------------------- |
| ~500   | 0.96s                            | 0                            | 2987                             |
| ~5000  | 2.15s                            | 1                            | 26700                            |
| ~10000 | 52.08s                           | 32                           | 52712                            |
| ~15000 | 298.83s                          | 32                           | 76469                            |

`max(vmalert_iteration_duration_seconds)` — длительность одного цикла оценки всех правил в первом прогоне (1699 приложений, 32 узла, chart 0.90.2, `search.maxConcurrentRequests=32`, `concurrency: 1`). Уже на ~10 000 правил цикл eval достигает 52.08 с, а на ~15 000 — 298.83 с, то есть **впятеро превышает `evaluationInterval: 1m`**. Параллелизм `vm_concurrent_select_current` упирается в лимит 32 (`search.maxConcurrentRequests` профиля), а `scrape_samples_scraped` (self-scrape `vmalert`) растёт вместе с числом правил.

![Цикл оценки правил: длительность и потолок параллелизма](docs/eval-cycle.svg)

### Параметры очередей и таймаутов

Поиск выполняется и на `vmstorage`, и на `vmselect`. Дефолт `search.maxConcurrentRequests = 2` даёт на параллельной load от `vmalert` ответ 429 (vmselect) / 503 (vmstorage) и сообщение `couldn't start executing in 10s` (таймаут ожидания в очереди). Текущие значения в testbed (см. [`vmks-values.yaml.tftpl`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/vmks-values.yaml.tftpl)):

| Параметр                                    | Значение | Комментарий                                                                                                                            |
| ------------------------------------------- | -------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `search.maxConcurrentRequests` (дефолт)     | 2        | При параллельной load — 429 (vmselect) / 503 (vmstorage) и сообщение `couldn't start executing in 10s`                                 |
| `search.maxConcurrentRequests` (testbed)    | 128 (vmstorage и vmselect) | В первом прогоне было 32 на каждом компоненте, и этот лимит стал узким местом на ~15 000 правил. Во втором прогоне 128 (пробовали 256) без запаса CPU на `vmstorage` подъём до 256 только ухудшает картину: запросы `vmalert` падают по 5-минутному таймауту (`context deadline exceeded`) |
| `search.maxQueueDuration` (testbed)         | 60s      | Максимальное ожидание в очереди перед стартом выполнения запроса                                                                        |
| `search.maxQueryDuration` (vmselect, testbed) | 300s   | Согласовано с `queryTimeout` datasource Grafana (300s), иначе обрезка раньше клиента                                                    |
| `memory.allowedPercent` (vmstorage, testbed) | 40      | Кэши (`tsid`, `indexdb/dataBlocks`, `metricIDs`) при дефолтных 60 % занимают около 7 GiB, и `vmstorage` падает с OOMKilled (exit 137). При лимите 8Gi 40 % сжимают `tsid` и оставляют запас под merge частей и ingestion |

### Chaos-тест: отказ зоны (замер на прежней топологии)

> **Важно:** все числа в этом подразделе — замер на прежней топологии стенда: 3 `vmstorage` / 4 `vmselect`, зона называлась `ru-central1-e` (коммит [`922543e`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/commit/922543e), 13.12.2026), 6 worker nodes по 2 в зонах `a/d/e`. Сейчас в стенде 6 `vmstorage` / 6 `vmselect` и зоны `a/d/f`, повторного прогона `chaos/zone-isolation.yaml` на нынешней топологии не было: переименование `e` → `f` в `64ee006` было текстовым.

Тезис «при `replicationFactor: 3` потеря одной зоны оставляет кворум 2/3» проверен на живом стенде с чартом 0.100.2 и шестью worker nodes (размещение узлов — в [`AGENTS.md`](AGENTS.md), раздел «Стенд»). На обоих узлах зоны `ru-central1-e` запускался привилегированный DaemonSet с `hostNetwork` ([`chaos/zone-isolation.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chaos/zone-isolation.yaml)), который через `iptables` отбрасывал `INPUT`, `OUTPUT` и `FORWARD` в сетевом namespace узла (петлевой интерфейс оставался доступен), а через 180 с сам снимал правила — без обращения к сети.

На момент теста в зоне `ru-central1-e` было 29 Pod'ов: `vmstorage-2`, `vmselect-0`, `vmselect-3`, `vmalert`, `vmagent`, `vminsert`, Grafana, `victoria-metrics-operator`, node-exporter'ы, часть Pod'ов kube-system и 9 Pod'ов приложений.

Результаты изоляции (180 с):

| Проверка | Результат |
| --- | --- |
| Запись через vminsert (`POST /insert/0/prometheus/api/v1/import/prometheus`, пробник внутри кластера в зоне a) | первые ~60–80 с запросы к Service получают таймаут: endpoints ещё включают Pod'ы изолированной зоны, `NodeNotReady` наступает через ~44 с. После удаления endpoints — 204 до конца окна и после него |
| Чтение через vmselect (`count(up)`) | после того же окна стабильно 72 ряда, 5xx нет |
| Узлы зоны | оба узла уходят в `NotReady`, после снятия изоляции возвращаются в `Ready` |
| Контейнеры на изолированных узлах | 116 рестартов на 29 Pod'ах из-за провала liveness/readiness-проб (kubelet не может достучаться до Pod IP): 9 приложений по 7–8 рестартов, `vmagent` и `vmalert` по 11, `vminsert`/`vmselect` по 4 |
| Taint-eviction | контроллер taint-eviction в `kube-controller-manager` инициирует удаление 5 Pod'ов, после возврата сети удаления отменяются (`Cancelling deletion`) |
| `vmstorage-2` в зоне e | остаётся `Running`, `restartCount` = 0, после снятия изоляции продолжает работу |

Запись и чтение не прерываются, потому что кворум 2/3 обеспечен `vmstorage` в зонах a и d, а `vminsert`/`vmselect`/`vmalert` продолжают работать на узлах вне зоны e. Побочный эффект `hostNetwork`-изоляции — провал проб kubelet ко всем Pod'ам узла и их рестарт; при реальном отказе зоны то же происходит с Pod'ами на потерянных узлах, а taint-eviction срабатывает, если отказ длится дольше `tolerationSeconds` (по умолчанию 300 с).

![Отказ зоны: сетевая изоляция и отключение на балансировщике](docs/zone-failure.svg)

Ограничение раскладки Alertmanager: зональные PV из `volumeClaimTemplate` привязывают Pod'ы к зоне, а `topologySpreadConstraints` со `ScheduleAnyway` этому не противостоит, поэтому обе реплики могут оказаться в одной зоне `ru-central1-d`. Причина не только в `ScheduleAnyway`: `labelSelector` указывает на `app.kubernetes.io/name: alertmanager`, а Pod'ы оператор помечает `app.kubernetes.io/name: vmalertmanager`, поэтому ограничение не применяется вообще. Конфигурация из [issue #14](https://github.com/patsevanton/performance-test-alerts-victoriametrics/issues/14): селектор указывает на `app.kubernetes.io/name: vmalertmanager`, spread строгий (`DoNotSchedule`), реплик три — по одной в каждой зоне. `WaitForFirstConsumer` у `yc-network-ssd` гарантирует, что диск создаётся в зоне уже выбранного Pod'а, и `Pending` из-за привязки PV не возникает. На стенде `vmalertmanager-0/1/2` в зонах a/f/d, PDB `minAvailable: 2`.

При обновлении уже работающего стенда одной правки values недостаточно: существующий PVC остаётся привязанным к старой зоне, и новый Pod с `DoNotSchedule` остаётся `Pending` с `didn't match PersistentVolume's node affinity`. В этом случае нужно удалить PVC реплики, которая не встаёт (`kubectl delete pvc -n vmks <claim>`), — оператор создаст его заново в зоне выбранного Pod'а. На чистой установке этого шага нет.

#### Два метода отказа зоны

В стенде два независимых сценария, и они проверяют разное:

| Метод | Что делает | Что проверяет | Побочные эффекты |
| --- | --- | --- | --- |
| [`chaos/zone-isolation.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chaos/zone-isolation.yaml) | привилегированный DaemonSet с `hostNetwork` на узлах зоны отбрасывает `INPUT`/`OUTPUT`/`FORWARD` через `iptables` | внутрикластерный трафик: кворум `vmstorage`, поведение `vmalert`/`vmagent` при недоступности `vminsert`/`vmselect` в зоне | kubelet не достучится до Pod IP: узлы уходят в `NotReady`, пробы падают, контейнеры рестартуют, срабатывает taint-eviction |
| [`chaos/nlb-zone.sh`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chaos/nlb-zone.sh) | `yc load-balancer nlb disable-zones` — зона выключается на Network Load Balancer Traefik | только внешний маршрут: идёт ли трафик через живую зону, отвечает ли Traefik, остаются ли Pod'ы и узлы зоны `Running`/`Ready` | нет: узлы и Pod'ы не трогаются, `NodeNotReady` и рестартов нет |

```bash
# отказ зоны на балансировщике: зона возвращается на EXIT/INT/TERM
chaos/nlb-zone.sh --zone ru-central1-f --yes
```

Скрипт определяет id балансировщика по публичному IP Traefik (`terraform output ingress_public_ip`; поиск идёт по каталогу кластера, потому что профиль `yc` может смотреть в другой), держит зону отключённой `--nlb-hold` секунд (по умолчанию 180) и возвращает её обратно, соблюдая ограничение YC «не чаще раза в две минуты». `ru-central1-d` запрещена: там master. Через NLB выходят только Grafana, vmselect/vmui, vmalert и alertmanager — трафика метрик там нет, поэтому `nlb-zone.sh` не заменяет `zone-isolation.yaml`, а дополняет его (issue #17).

#### Проверка `nlb-disable`

Стенд с чартом 0.100.2 и двумя репликами Traefik в зонах `ru-central1-a` и `ru-central1-f`. Зона `ru-central1-f` отключается на балансировщике на 3 минуты (`disable_zone_statuses`), четыре внешних FQDN опрашиваются каждые 10 с:

| Проверка | Результат |
| --- | --- |
| `grafana_url`, `vmselect_url`, `vmalert_url`, `alertmanager_url` | 48 из 48 ответов `200`, 70–150 ms; после возврата зоны — тоже `200` |
| Узлы зоны f | оба `Ready` всё окно, `NotReady` не возникает |
| Pod'ы Traefik в зонах a и f | `Running`, `restartCount` = 0 |
| Pod'ы `vmks` | 32 `Running`, рестартов и eviction нет |
| Состояние отключения | только в `disable_zone_statuses` (`allocation_policy` у балансировщика, созданного cloud-controller-manager, остаётся пустым) |

Вывод: с двумя репликами Traefik отключение зоны на балансировщике не убирает весь внешний доступ — трафик уходит в живую зону. Но на метрики это по-прежнему не влияет: запись через `vminsert`, скрейпинг и оценка правил идут внутри кластера, через NLB проходит только UI/API. Поэтому `nlb-zone.sh` — проверка внешнего маршрута, а не замена `zone-isolation.yaml`. С одной репликой Traefik отключение зоны с её Pod'ом ломает и сбор снапшотов через `vmselect_url` — поэтому метод без второй реплики не даёт полезного сигнала (issue #24).

Ограничение YC срабатывает жёстче, чем «раз в две минуты»: повторный `disable-zones` через 92 с возвращает `ResourceExhausted: Rate limit exceeded`, поэтому пауза 130 с в скрипте — минимальная, а не гарантированная.

#### kube-state-metrics: две реплики и дедупликация

Две реплики KSM дают по одной серии `kube_*` на Pod коллектора, и наборы лейблов различаются: адрес цели попадает в `instance`, а scrape-target добавляет ещё `pod` (имя Pod'а KSM). `dedup.minScrapeInterval: 20s` схлопывает только ряды с одинаковым набором лейблов, поэтому в `VMServiceScrape` для KSM добавлены `labeldrop` на `instance` и очистка `pod`, когда он равен имени Pod'а коллектора (у `kube_pod_*` лейбл `pod` — имя наблюдаемого Pod'а, его трогать нельзя).

На стенде `count(kube_node_info)` = 6 при шести узлах (без правил — 12, `max(count by (node))` = 2), `avg(count_over_time(kube_node_info[1m]))` = 3, то есть по одному отсчёту на 20 с; `count(kube_pod_info)` = число Pod'ов без удвоения. Рестарт одного Pod'а KSM при двух репликах не даёт пропуска: на каждом узле по 5 отсчётов за 2 минуты, как и до рестарта. С одной репликой получается 4 отсчёта вместо 5 — пропуск около одного интервала скрейпа, ради которого вторая реплика и нужна (issue #16, #21).

#### Drain узла: что переезжает, а что ждёт возврата

Отдельная проверка requests (issue #20) — drain одного worker-узла: `kubectl drain --ignore-daemonsets --delete-emptydir-data` на узле зоны `ru-central1-d`, где работают `vmstorage-5` и `vmselect-1`.

| Что происходит | Результат |
| --- | --- |
| Eviction | PDB разрешают вытеснение: `vmselect`/`vmstorage` — `ALLOWED DISRUPTIONS 2`, у остальных — `1` |
| Stateless-компоненты (`vmagent`, `vmalert`, `vmalertmanager`, `kube-state-metrics`, оператор) | переезжают, `Running` в течение минуты; PDB `minAvailable: 1` по KSM не нарушается |
| `vmselect-1`, `vmstorage-5` | остаются `Pending`: `didn't match pod topology spread constraints` / `PersistentVolume's node affinity` |
| Свободные ресурсы на остальных узлах | 48–57 % CPU requests, 26–31 % memory requests — места хватает, дело не в capacity |
| После `kubectl uncordon` | все 32 Pod'а возвращаются в `Running` за ~20 с, `vmcluster` переходит из `expanding` в `operational` |

Причина `Pending` не в requests: диск `vmstorage`/`vmselect` — зональный `yc-network-ssd`/`yc-network-hdd`, он пускает Pod только в свою зону, а строгий spread по `kubernetes.io/hostname` (`DoNotSchedule`) требует по одному Pod'у на узел. В зоне d два узла, второй уже занят такой же репликой, поэтому новой Pod'у некуда встать до возврата узла. Это цена `DoNotSchedule` из issue #23: drain узла с `vmstorage`/`vmselect` не переносит данные, а ждёт возврата узла, и планировать ёмкость нужно как «+1 узел в зоне», а не «+1 Pod».

![Drain узла: что переезжает, а что ждёт возврата](docs/drain.svg)

## Важная оговорка: структура выражений и интерпретация результатов

Тяжёлая часть (высококардинальные метрики и 20 тяжёлых `ExtraAlert0xx`) **всегда активна** — отдельного «второго режима» нет. Параметризация кардинальности — через `app.cardinality.*` в [`chart/values.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/values.yaml) или env в `scripts/deploy_and_snapshot.py` (`APP_TENANTS`, `APP_ROUTES`, `APP_HIST_BUCKETS`, `APP_REGION`, `APP_VERSION`); число тяжёлых правил — `alerts.extra.count` (по умолчанию 40, из них 20 тяжёлых).

Замеры идут на «средней» кардинальности `APP_TENANTS=5`, `APP_ROUTES=10` с одним `region` (~1 250 рядов/app по `app_requests_total`), поэтому измеренное потребление CPU/RAM отражает стоимость оценки правил на **низкокардинальных** метриках с `job`-фильтром до одного release. Для трёх `region` и для «высокой» ступени (`APP_TENANTS=50`) результаты следует перепроверять отдельно — load на query engine будет существенно выше.

Не все 15 000 правил сводятся к шаблону `expr > N`: 3 правила из 50 на приложение (900 из 15 000) сравнивают иначе — `LowTraffic` использует `< 0.05`, `ExtraAlert008` — `or on(route,tenant_id)` без сравнения, `ExtraAlert010` — `and on(...)`. В шаблоне чарта ([`chart/templates/vmrule.yaml`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/blob/main/chart/templates/vmrule.yaml)) 20 из 40 `ExtraAlert0xx` используют тяжёлые классы PromQL: subqueries (`[5m:1m]` и `[10m:1m]`), `changes(...[10m])`, joins (`group_left`/`on(...)`), `label_join`/`label_replace`, `histogram_quantile` по высококардинальной оси (`sum by (le, tenant_id, route[, status_code])`), `quantile_over_time`/`stddev_over_time`/`predict_linear`. Распределение функций по правилам (правило считается один раз, даже если функция встречается в нём несколько раз):

| Характеристика                              | Значение                       |
| ------------------------------------------- | ------------------------------ |
| Всего правил                                | 15 000                         |
| Правил на одно приложение                   | 50 (10 базовых + 40 `ExtraAlert`) |
| из них тяжёлых `ExtraAlert` на приложение   | 20 (subqueries/joins/`label_*`/histogram_quantile high-card/`*_over_time`+`predict_linear`) |
| `rate()`                                    | 9 600 (64%)                    |
| `histogram_quantile`                        | 2 700 (18%)                    |
| `increase()`                                | 1 500 (10%)                    |
| `max_over_time` / `avg_over_time`           | 2 100 (14%)                    |
| Прямые сравнения gauge (`app_goroutines > N`) | 1 200 (8%)                   |
| `clamp_min` (обёртка делителя)              | 2 400 (16%)                    |
| Subqueries (`[5m:1m]`)                      | 900 (6%, тяжёлая часть)        |
| Subqueries (`[10m:1m]`)                     | 300 (2%, тяжёлая часть — `ExtraAlert019`) |
| `changes(...[10m])`                         | 900 (6%, тяжёлая часть — `ExtraAlert002/004/006`) |
| Joins (`group_left`/`on(...)`)              | 1 500 (10%, тяжёлая часть)     |
| `label_replace`/`label_join`                | 900 (6%, тяжёлая часть)        |
| `histogram_quantile` по high-card оси       | 900 (6%, тяжёлая часть)        |
| `quantile_over_time`/`stddev_over_time`/`predict_linear` | 900 (6%, тяжёлая часть) |

> Проценты в сумме превышают 100%, так как одно правило может содержать несколько функций (например, `histogram_quantile(..., sum(rate(...)))`).

Что это означает для интерпретации результатов:

- Измеренное потребление CPU и RAM компонентами `vmselect` и `vmstorage` отражает стоимость оценки правил с базовыми функциями (`rate`, `histogram_quantile`, `increase`, `*_over_time`) на низкокардинальных метриках: каждое приложение экспонирует ограниченное число рядов на метрику, а `job`-фильтр сужает выборку до одного release.
- В production-окружении с высокой кардинальностью (тысячи Pod'ов, контейнеров, сервисов в одном `job` или без фильтра) те же `rate()` и `histogram_quantile` будут сканировать значительно больше рядов, а добавление subqueries, joins и `label_*` дополнительно увеличит load на query engine.
- Тест фиксирует ориентир для профиля «много алертов на низкокардинальных метриках»; для тяжёлых PromQL-выражений и высокой кардинальности результаты следует перепроверять отдельно.

## Заключение: ответы на вопросы

Выводы основаны на reliable участке ~500–~15 000 правил. Это рабочий сигнал для capacity planning на старте, а не жёсткие универсальные лимиты. Числа относятся к двум разным прогонам, условия которых различаются:

- **Первый прогон** — 1699 приложений (84 950 правил), 32 узла, `victoria-metrics-k8s-stack` 0.90.2, `search.maxConcurrentRequests=32`, `concurrency: 1`, `vmstorage.limits.memory: 6Gi`. Это таблицы CPU/MEM/RPS выше и выводы 1, 4; на нём же reliable участок ~500–~15 000.
- **Второй прогон** — 800 приложений (40 000 правил), 14 узлов (5 / 5 / 4 в зонах a/d/e), `victoria-metrics-k8s-stack` 0.99.1, `search.maxConcurrentRequests=128` (пробовали 256), `concurrency: 4`. Это сравнение в выводе 2; полного прогона выше ~15 000 правил нет и здесь (подробности — в разделе «Что измеряется достоверно»).

**1. Как рост числа правил влияет на CPU и память** `vmalert`, `vmselect`, `vmstorage`, `vminsert` и `vmagent`**?**

Первый прогон (1699 приложений, 32 узла, chart 0.90.2, `maxConcurrentRequests=32`, `concurrency: 1`): потребление растёт во всех компонентах data plane. На участке ~500–15 000 правил CPU `vmstorage` растёт с 72m до 3354m, `vmalert` — с 10m до 1177m (пик 1835m на ~10 000), `vmagent` — с 76m до 1327m; `vmselect` и `vminsert` остаются заметно ниже. Память `vmstorage` растёт с ~651 MiB до ~5348 MiB при лимите 6 Gi, `vmalert` — с ~54 MiB до ~2353 MiB. Рост `vmalert` на ~10 000 совпадает с первым массовым пересбором ConfigMap и restart `vmalert`.

**2. Где возникает узкое место и что меняет** `concurrency: 4`**?**

Узкое место смещается от `vmalert` к data plane. В первом прогоне (1699 приложений, 32 узла, chart 0.90.2, `maxConcurrentRequests=32`, `concurrency: 1`) цикл оценки группы на ~10 000 правил — 52.08 с, на ~15 000 — 298.83 с. Во втором прогоне (800 приложений, 14 узлов 5/5/4, chart 0.99.1, `maxConcurrentRequests=128`, `concurrency: 4`) на ~10 000 — 3.78 с, на ~15 000 — 107.29 с, а выше ~15 000 `vm_concurrent_select_current` залипает на 128, CPU `vmstorage` работает на пределе, и подъём `search.maxConcurrentRequests` до 256 приводит к 5-минутным таймаутам запросов. Увеличивать параллелизм без запаса CPU на `vmstorage` бессмысленно.

**3. Как ведут себя очереди и таймауты?**

При дефолтном `search.maxConcurrentRequests = 2` параллельная нагрузка от `vmalert` даёт 429 (vmselect) / 503 (vmstorage) и `couldn't start executing in 10s`. В первом прогоне (chart 0.90.2) лимит был 32 на обоих компонентах, во втором (chart 0.99.1) — 128; действующая конфигурация стенда в `vmks-values.yaml.tftpl` — 128. `search.maxQueueDuration` — 60s, `search.maxQueryDuration` — 300s. `memory.allowedPercent: 40` останавливает OOMKilled у `vmstorage`, но уменьшает кэши; это компромисс, а не решение.

**4. Нагружает ли `VMRule` control plane и почему пересоздаётся `vmalert`?**

Control plane не является узким местом: в первом прогоне (1699 приложений, 32 узла, chart 0.90.2, `maxConcurrentRequests=32`, `concurrency: 1`) RPS API server стабилен (~18–22 req/s), p99 в пределах 45–96 ms, CPU `kube-apiserver` — 88–119m. Operator предсказуемо дробит правила около `ConfigDataBudgetBytes` (512 KiB): появление нового ConfigMap `vm-...-rulefiles-*` меняет спецификацию Pod'а `vmalert`, и operator делает rolling restart. Если число ConfigMap не меняется, правила подхватываются через SIGHUP без restart.

**5. Сохраняется ли состояние алертов при restart `vmalert`?**

Да. `vmalert` пишет `ALERTS` и `ALERTS_FOR_STATE` в `VMCluster` через `remoteWrite`, а при старте один раз читает `ALERTS_FOR_STATE` через `remoteRead` и продолжает оценку. Две реплики `vmalert`, remoteRead/remoteWrite и Alertmanager в кластерном режиме восстанавливают состояние без потерь. Restart из-за нового ConfigMap — штатное следствие роста числа правил, а не сбой; он же обнуляет счётчики `rate()` и даёт временные всплески CPU/memory.

**6. Переживает ли кластер отказ зоны `ru-central1-f`?**

Да, на кворуме 2/3: замер на прежней топологии (3 `vmstorage` / 4 `vmselect`, зона `ru-central1-e`, коммит `922543e`) — изоляция обоих узлов зоны на 180 с (включая `vmstorage-2`) не прерывает запись и чтение после удаления endpoints. Pod'ы на изолированных узлах рестартуют из-за проб — 116 рестартов на 29 Pod'ах, — но `vmstorage-2` переживает изоляцию без рестарта (`restartCount` = 0). На нынешней топологии (6 `vmstorage` / 6 `vmselect`, зона `f`) повторного прогона не было. Alertmanager развёрнут тремя репликами по зонам ([issue #14](https://github.com/patsevanton/performance-test-alerts-victoriametrics/issues/14)), поэтому раскладка обеих реплик в одной зоне исключена.

**7. Чем `nlb-disable` отличается от сетевой изоляции и что показывает drain?**

`nlb-disable` проверяет только внешний маршрут: отключение зоны `ru-central1-f` на NLB Traefik на 3 минуты при двух репликах Traefik (стенд с чартом 0.100.2) не даёт ни одного 5xx (48 из 48 ответов `200`, 70–150 ms), узлы и Pod'ы остаются `Ready`/`Running`, рестартов нет. Кворум `vmstorage` проверяется только сетевой изоляцией. Drain узла (стенд с чартом 0.100.2): stateless-компоненты переезжают за минуту, а `vmselect`/`vmstorage` остаются `Pending` из-за зонального диска и строгого spread по узлам; после `uncordon` все 32 Pod'а возвращаются за ~20 с. Планировать ёмкость нужно как «+1 узел в зоне», а не «+1 Pod».

### Что не проверено

- Полного надёжного прогона выше ~15 000 правил нет: во втором прогоне (800 приложений, 40 000 правил) снимки выше ~20 000 снять не удалось из-за 429, а CPU/MEM для ~20 000+ остались пустыми из-за старых `pod_*`-запросов. Нужен повтор с исправленными `QUERIES` и запасом CPU на `vmstorage` — см. [TODO.md](TODO.md).
- `memory.allowedPercent: 40` — компромисс; сравнения с `memory.allowedBytes` и большим лимитом нет.
- Целевой профиль — 15 000 алертов; параметры и ресурсы стоит пересмотреть в сторону уменьшения.
- Метрики тяжёлого профиля не экспортируются используемой версией VictoriaMetrics, вместо них используются аналоги — см. «Куда делись метрики».

### Куда делись метрики (`vm_rows_scanned_total`, `vmalert_evaluation_duration_seconds`, `vmalert_evaluations_total`)

Этих рядов нет в экспорте используемой версии VictoriaMetrics — instant-запросы по ним всегда возвращают пустой вектор. Проверка списка экспортируемых метрик и исходников `vmalert` (`app/vmalert/rule/group.go`, `alerting.go`) показывает фактическую картину:

- `vm_rows_scanned_total` — такого названия нет. VictoriaMetrics экспортирует счётчики сканирования как histogram `vm_rows_scanned_per_query{_sum,_count,_bucket}`; есть также `vm_rows_read_per_query`, `vm_rows_read_per_series`, `vm_rows_merged_total`, `vm_rows_added_to_storage_total`, `vm_rows_inserted_total`. Замена: `sum(rate(vm_rows_scanned_per_query_sum{...}[5m]))`.
- `vmalert_evaluation_duration_seconds` и `vmalert_evaluations_total` — таких метрик нет. Длительность и число оценок экспортируются **на уровне группы правил**, а не отдельного правила: `vmalert_iteration_duration_seconds` (Summary: `_sum`/`_count`, квантили), `vmalert_iteration_total`, `vmalert_iteration_missed_total`, `vmalert_iteration_reset_total`; на уровне процесса — `vmalert_execution_total` и `vmalert_execution_errors_total`. Замена: `max(vmalert_iteration_duration_seconds{...})` и `sum(rate(vmalert_execution_total{...}[5m]))`.
- `vm_search_latency_seconds` — такого названия нет; длительность запросов экспортируется как Summary `vm_request_duration_seconds` (квантили, `_sum`/`_count`) на vmselect/vmstorage. Замена: `max(vm_request_duration_seconds{...})`.

Для диагностики насыщения vmselect доступны `vm_concurrent_select_current`, `vm_concurrent_select_capacity`, `vm_concurrent_select_limit_reached_total`, `vm_concurrent_select_limit_timeout_total`, а счётчики кэшей — `vm_cache_requests_total`/`vm_cache_misses_total`.

### Почему пересоздаётся vmalert

`vmalert` пересоздаётся не сам по себе, а по вине `victoria-metrics-operator`. Reconcile-цикл operator'а собирает все `VMRule` и упаковывает их в ConfigMap'ы `vm-<vmalert-name>-rulefiles-<i>`; при росте количества правил объём сжатых правил превышает `ConfigDataBudgetBytes` (по умолчанию 512 KiB), и operator **добавляет новый ConfigMap**. Эти ConfigMap монтируются в Pod `vmalert` как `volume`/`volumeMount`, поэтому появление нового ConfigMap меняет спецификацию Pod'а — operator делает rolling restart `vmalert`. Если число ConfigMap'ов не меняется, обновления подхватываются через SIGHUP без restart.

То есть при росте числа правил restarts `vmalert` — штатное следствие ступенчатого добавления `rulefiles-*`, а не сбой. Это же объясняет сброс счётчиков `rate()` и временные всплески CPU/memory `vmalert` (после restart он заново читает `ALERTS_FOR_STATE` и восстанавливает состояние). Митигация — контролируемый темп apply (батчи) или GitOps, а также увеличение `ConfigDataBudgetBytes`, чтобы бакеты менялись реже.
