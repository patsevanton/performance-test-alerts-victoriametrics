# Профиль нагрузки: метрики, кардинальность и правила

Приложение к [основной статье](../README.md). Здесь описано, что именно создаёт нагрузку на кластер.

## Генератор нагрузки

Load создают 300 экземпляров приложения Golden Signal App, целевой профиль составляет 15 000 алертов. Каждый экземпляр устанавливается в свой namespace отдельным Helm release. Приложение ([`app/main.go`](../app/main.go)) экспонирует метрики через `prometheus/client_golang`.

Тяжёлые алерты на кардинальные метрики PromQL всегда активны. Они параметризуются через `app.cardinality.*` и `alerts.extra.count` в [`chart/values.yaml`](../chart/values.yaml).

Базовые метрики переведены в высококардинальные варианты с полным набором лейблов:

- `app_requests_total{method,endpoint,status_code,route,tenant_id,region,version}` (CounterVec);
- `app_errors_total{method,endpoint,status_code,route,tenant_id,region,version}` (CounterVec);
- `app_request_latency_seconds` (HistogramVec, кастомные `ExponentialBuckets(0.005, 1.15, APP_HIST_BUCKETS)`, по умолчанию 5 бакетов);
- `app_request_duration_seconds` (HistogramVec, альтернатива с тем же набором бакетов для тяжёлых алертов по высококардинальной оси);
- `app_goroutines` (gauge без лейблов, служебная);
- `app_inflight_requests{route,tenant_id}` (GaugeVec);
- `app_cache_operations_total{cache_hit,route,tenant_id}` (CounterVec), `cache_hit` = `hit`/`miss`;
- `app_queue_size{queue,tenant_id}` (GaugeVec).

## Лейбл-пространства

Параметры перечислены в [`app/main.go`](../app/main.go):

- `method`: в коде перечислены `GET`, `POST`, `PUT`, `DELETE`, `PATCH`, но фактический трафик даёт только `GET`. Фоновый клиент вызывает `client.Get("http://localhost:8080/work")`, а проба `/healthz` не инкрементит `app_requests_total`. В рядах одна варианта: `GET` (1).
- `endpoint`: `/work`, `/healthz`, `/metrics`, `/api/v1`, `/api/v2` (5).
- `status_code`: `200`, `429`, `500`, `503`, `504` (5). Вероятности: `500` — 20 %, `429`/`503`/`504` — по 5 % каждая, иначе `200`.
- `route`: `route-0` … `route-(APP_ROUTES-1)`, по умолчанию 10.
- `tenant_id`: `tenant-0` … `tenant-(APP_TENANTS-1)`, по умолчанию 5.
- `region`: из env `APP_REGION`; по умолчанию не задан, приложение подставляет `unknown`, то есть одна варианта. Шаблон Deployment не ставит на Pod лейбл зоны, поэтому автоматически зона не подхватывается. Приложение читает `APP_REGION` как одно значение, поэтому три варианты через `app.cardinality.region` не получить. Для высококардинального профиля чарт поддерживает список `app.cardinality.regions`: на каждый регион создаётся отдельный Deployment (`APP_REGION` = элемент списка) с общим Service и `VMServiceScrape`, поэтому `job` остаётся один, а лейбл `region` получает N значений.
- `version`: из env `APP_VERSION`; по умолчанию `appVersion` чарта (1.9.3). Одну варианту можно переопределить через `app.cardinality.version`.

Каждые 2 секунды приложение само отправляет фоновый запрос на `/work`, который выбирает случайные `tenant`/`route`/`endpoint`/`status_code`; HTTP-метод при этом всегда `GET`, потому что клиент вызывает `client.Get`. Запрос инкрементит все высококардинальные метрики с полным набором лейблов. Эндпоинт `/metrics` отдаёт метрики в формате Prometheus.

## Кардинальность

Формула числа рядов на `app_requests_total`:

```text
APP_TENANTS × APP_ROUTES × 1 method × 5 endpoint × 5 status_code
× число region × число version
```

`method` всегда `GET`.

- «Средняя» ступень (`APP_TENANTS=5`, `APP_ROUTES=10`, один `region`): 5 × 10 × 5 × 5 × 1 × 1 = **1 250 рядов на приложение**, ~375 тыс. рядов на 300 apps по одному counter'у.
- Та же ступень с тремя `region`: **3 750 рядов на приложение**, ~1.1 млн рядов на 300 apps.
- «Высокая» ступень (`APP_TENANTS=50`, `APP_ROUTES=10`, один `region`): **12 500 рядов на приложение**, ~3.75 млн рядов на 300 apps; с тремя `region` — 37 500, ~11.25 млн.

![Кардинальность: сколько рядов даёт одно приложение](cardinality.svg)

**Стенд работает на «средней» ступени с одним `region`**: дефолтные `app.cardinality.tenants=5`, `app.cardinality.routes=10` из [`chart/values.yaml`](../chart/values.yaml) не переопределяются, а `APP_REGION` остаётся пустым. Env реальных Pod'ов: `APP_TENANTS=5`, `APP_ROUTES=10`, `APP_HIST_BUCKETS=5`. На приложение приходится ~1 250 рядов по `app_requests_total`; с тремя `region` было бы 3 750.

Передавать параметры кардинальности при деплое можно через env в [`scripts/deploy_and_snapshot.py`](../scripts/deploy_and_snapshot.py) или напрямую:

```bash
--set app.cardinality.tenants=50,app.cardinality.routes=10
```

Для трёх регионов:

```bash
--set app.cardinality.tenants=5,app.cardinality.routes=10 \
--set 'app.cardinality.regions={ru-central1-a,ru-central1-d,ru-central1-f}'
```

В скрипте это задаётся переменной `APP_REGIONS=ru-central1-a,ru-central1-d,ru-central1-f`.

## Профиль правил

На каждый release через Helm chart ([`chart`](../chart)) создаются `Service`, `VMServiceScrape` (автосбор метрик `vmagent`'ом) и `VMRule` с правилами.

`VMRule` ([`chart/templates/vmrule.yaml`](../chart/templates/vmrule.yaml)) содержит 10 базовых алертов: `HighErrorRate`, `CriticalErrorRate`, `HighLatency`, `HighLatencyP99`, `HighAverageLatency`, `HighGoroutineCount`, `CriticalGoroutineCount`, `LowTraffic`, `TrafficSpike`, `ErrorBurst`. Ещё 40 дополнительных `ExtraAlert0xx` дают 50 правил на приложение. Все выражения фильтруются по `job` label, равному имени release, поэтому каждый `VMRule` работает только со своими рядами, и ряды реально существуют в TSDB.

Из 40 `ExtraAlert0xx` **20 правил — тяжёлый PromQL** (помечены `heavy: "true"`), 20 — простой профиль. Распределение классов по 20 тяжёлым при `alerts.extra.count=40`:

| Класс | Правил | Шаблоны (ExtraAlert0xx) |
| --- | ---: | --- |
| Subqueries | 4 | 001, 003, 005 (`max_over_time(rate(...)[5m:1m])`), 019 (`stddev_over_time(rate(...)[10m:1m])`) |
| `changes(...[10m])` | 3 | 002, 004, 006 |
| Joins | 5 | 007–011 (`* on(route,tenant_id) group_left(region) ...`, `or on(...)`, `and on(...)`) |
| `label_replace`/`label_join` | 3 | 012–014 (012 — `label_replace` → `tenant_route`, 013 — `label_join` → `tenant_route`, 014 — `label_replace` → `tenant_group`) |
| `histogram_quantile` по high-card оси | 3 | 015–017 (`sum by (le, tenant_id, route[, status_code])`) |
| `*_over_time` + `predict_linear` | 3 | 018–020 (`quantile_over_time`, `stddev_over_time`, `predict_linear`) |

Классы пересекаются: `ExtraAlert019` входит и в subqueries, и в `*_over_time`. Поэтому сумма по строкам таблицы — 21, а уникальных тяжёлых правил на приложение — 20.

Функции `deriv` в шаблоне нет. `[5m:1m]` есть только у `ExtraAlert001/003/005`, у `ExtraAlert002/004/006` — `changes(...[10m])`, ещё одна subquery `[10m:1m]` — у `ExtraAlert019`. `ExtraAlert014` строит `tenant_group`, а не `tenant_route`.

Часть тяжёлых правил ссылается на высококардинальные метрики `app_inflight_requests`, `app_cache_operations_total`, `app_queue_size`, `app_request_duration_seconds`. Все тяжёлые правила фильтруются по `job="{{ appName }}"`.

Группа `VMRule` создаётся с `concurrency: 4` (`alerts.concurrency` в [`chart/values.yaml`](../chart/values.yaml)). По умолчанию `vmalert` оценивает правила внутри группы последовательно, и 50 правил в группе не укладываются в `evaluationInterval: 1m` (issue #3). Параллельная оценка четырёх правил ускоряет цикл; в действующей конфигурации `search.maxConcurrentRequests: 48` и `search.maxWorkersPerQuery: 4` на реплику `vmselect` (выбрано в #42).

**Итого при 300 экземплярах:** 300 Deployment, 300 Service, 300 `VMServiceScrape`, 300 `VMRule`, 15 000 правил: 6 000 тяжёлых + 9 000 остальных (3 000 базовых + 6 000 простых `ExtraAlert`).

![Профиль правил: 15 000 правил на 300 приложений](rule-profile.svg)

График содержит распределение функций и классов выражений. Правило считается один раз в каждой строке и может входить в несколько строк, поэтому проценты в сумме превышают 100 %.

Не все правила сводятся к шаблону `expr > N`: 3 правила из 50 на приложение (900 из 15 000) сравнивают иначе. `LowTraffic` использует `< 0.05`, `ExtraAlert008` — `or on(route,tenant_id)` без сравнения, `ExtraAlert010` — `and on(...)`.

## Ресурсные требования генератора

При 300 экземплярах requests/limits из [`chart/values.yaml`](../chart/values.yaml):

| Ресурс | На 1 Pod | На 300 Pods |
| --- | ---: | ---: |
| CPU requests | 10m | 3 000m (3 cores) |
| CPU limits | 20m | 6 000m (6 cores) |
| Memory requests | 16Mi | ~4.7 GiB |
| Memory limits | 50Mi | ~14.6 GiB |

## Как интерпретировать профиль

Замеры идут на «средней» кардинальности `APP_TENANTS=5`, `APP_ROUTES=10` с одним `region` (~1 250 рядов/app по `app_requests_total`). Измеренное потребление CPU/RAM отражает стоимость оценки правил на низкокардинальных метриках с `job`-фильтром до одного release.

В production с высокой кардинальностью (тысячи Pod'ов, контейнеров, сервисов в одном `job` или без фильтра) те же `rate()` и `histogram_quantile` будут сканировать значительно больше рядов. Subqueries, joins и `label_*` дополнительно увеличат нагрузку на query engine.

Тест фиксирует ориентир для профиля «много алертов на низкокардинальных метриках». В серии #47 три высококардинальных профиля проверены на 10 приложениях: с тремя `region` и «высокой» ступенью (`APP_TENANTS=50`) нагрузка на query engine выше, но фактически накопленная кардинальность оказалась ниже расчётной. Фоновый генератор отправляет лишь один запрос раз в 2 секунды на Pod, поэтому за 4–5 минут наблюдалось 3 093→5 577 рядов в профиле `5/10/a,d,f`, 277→1 214 в `50/10/a` и 818→3 849 в `50/10/a,d,f` вместо расчётных 37 500 / 125 000 / 375 000 рядов на 10 приложений. Это наблюдение поведения при фактической кардинальности 1–6 тыс. рядов, а не измерение предельной кардинальности; для неё нужен генератор с большей интенсивностью запросов или длительное накопление рядов. Результаты — в [«Результатах замеров»](results.md).
