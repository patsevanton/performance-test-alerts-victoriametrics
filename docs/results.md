# Результаты замеров

Приложение к [основной статье](../README.md). Здесь собраны условия двух прогонов, графики и операционные метрики. Причины пропуска данных выше ~15 000 правил описаны в [«Методике и воспроизведении»](reproduction.md).

## Условия прогонов

Числа в статье относятся к двум разным прогонам. Сравнивать их напрямую без поправки на конфигурацию нельзя.

| Параметр | Первый прогон | Второй прогон |
| --- | --- | --- |
| Приложения и правила | 1699 приложений, 84 950 правил | 800 приложений, 40 000 правил |
| Узлы и зоны | 32 узла | 14 узлов: 5 / 5 / 4 в зонах a / d / e |
| `victoria-metrics-k8s-stack` | 0.90.2 | 0.99.1 |
| `search.maxConcurrentRequests` | 32 | 128, пробовали 256 |
| `concurrency` | 1 | 4 |
| Память `vmstorage` | limit 6Gi | в исходном описании не указана |
| Что даёт прогон | CPU/MEM/RPS и операционные метрики | Сравнение `concurrency: 4` |
| Достоверный участок | ~500–~15 000 правил | До ~15 000 правил; выше снимки неполные |

Графики CPU, памяти и RPS относятся к первому прогону. Действующая конфигурация стенда в [`vmks-values.yaml.tftpl`](../vmks-values.yaml.tftpl): `search.maxConcurrentRequests: 128`, лимит памяти `vmstorage` 8Gi, `memory.allowedPercent: 40`.

## CPU

Среднее потребление CPU на Pod. Все значения подписаны на графике; таблица не дублируется.

![CPU компонентов по мере роста числа правил](cpu.svg)

Рост CPU сосредоточен в `vmalert`, `vmstorage` и `vmagent`: `vmalert` выполняет оценку правил и порождает параллельные подзапросы к `vmstorage`, а `vmagent` скрейпит `vmalert`. Скачок на ~10 000 (`vmalert` 1835m, `vmstorage` 2481m) совпадает с первым массовым пересбором ConfigMap и restart `vmalert` при росте числа бакетов правил, после чего значения частично откатываются. `vmselect` и `vminsert` остаются заметно ниже.

## Память

Working set памяти на Pod. Все значения подписаны на графике; таблица не дублируется.

![Память компонентов по мере роста числа правил](memory.svg)

`vmstorage` растёт быстрее всех: на участке ~500–~15 000 `working_set` увеличивается с ~651 MiB до ~5348 MiB. При лимите 6 Gi `vmstorage` на ~15 000 подходит вплотную к нему. Память `vmalert` также растёт заметно, с ~54 до ~2353 MiB, за счёт состояния тысяч алертов в памяти и рядов `ALERTS`/`ALERTS_FOR_STATE`.

## RPS и операционные метрики

RPS API server почти не зависит от числа правил: ~18–22 req/s. p99 остаётся в пределах 45–96 ms, CPU `kube-apiserver` — 88–119m. Control plane не является узким местом относительно data plane.

HTTP RPS `vmselect` растёт с ~6.9 до ~288 на участке ~500–~10 000: это поток запросов от `vmalert` (restore `ALERTS_FOR_STATE` + eval). Падение `vmselect` RPS на ~15 000 до 94.6 — артефакт: в этот момент начинаются пропуски скрейпа и частичная деградация доставки метрик `vm_http_requests_total`. HTTP RPS `vmstorage` равен 0.3 на всех порогах, `vminsert` — 13.6 / 17.6 / 27.2 / 25.8.

![Control plane и data plane: RPS по порогам числа правил](control-plane.svg)

`max(vmalert_iteration_duration_seconds)` — длительность одного цикла оценки всех правил в первом прогоне. Уже на ~10 000 правил цикл eval достигает 52.08 с, а на ~15 000 — 298.83 с, то есть **впятеро превышает `evaluationInterval: 1m`**. Параллелизм `vm_concurrent_select_current` упирается в лимит 32 (`search.maxConcurrentRequests` профиля).

![Цикл оценки правил: длительность и потолок параллелизма](eval-cycle.svg)

Значения `scrape_samples_scraped` не вынесены на график, поэтому исходная таблица сохранена:

| RULES | vmalert_iteration_duration (max) | vm_concurrent_select_current | vmagent scrape_samples (vmalert) |
| --- | ---: | ---: | ---: |
| ~500 | 0.96s | 0 | 2987 |
| ~5000 | 2.15s | 1 | 26700 |
| ~10000 | 52.08s | 32 | 52712 |
| ~15000 | 298.83s | 32 | 76469 |

`scrape_samples_scraped` (self-scrape `vmalert`) растёт вместе с числом правил.

## Параметры очередей и таймаутов

Поиск выполняется и на `vmstorage`, и на `vmselect`. Дефолт `search.maxConcurrentRequests = 2` даёт на параллельной load от `vmalert` ответ 429 (vmselect) / 503 (vmstorage) и сообщение `couldn't start executing in 10s` (таймаут ожидания в очереди).

| Параметр | Значение | Комментарий |
| --- | --- | --- |
| `search.maxConcurrentRequests` (дефолт) | 2 | При параллельной load — 429 (vmselect) / 503 (vmstorage) и `couldn't start executing in 10s` |
| `search.maxConcurrentRequests` (testbed) | 128 (vmstorage и vmselect) | В первом прогоне было 32 на каждом компоненте, и этот лимит стал узким местом на ~15 000 правил. Во втором прогоне 128, пробовали 256. Без запаса CPU на `vmstorage` подъём до 256 только ухудшает картину: запросы `vmalert` падают по 5-минутному таймауту (`context deadline exceeded`) |
| `search.maxQueueDuration` (testbed) | 60s | Максимальное ожидание в очереди перед стартом выполнения запроса |
| `search.maxQueryDuration` (vmselect, testbed) | 300s | Согласовано с `queryTimeout` datasource Grafana (300s), иначе обрезка раньше клиента |
| `memory.allowedPercent` (vmstorage, testbed) | 40 | Кэши (`tsid`, `indexdb/dataBlocks`, `metricIDs`) при дефолтных 60 % занимают около 7 GiB, и `vmstorage` падает с OOMKilled (exit 137). При лимите 8Gi 40 % сжимают `tsid` и оставляют запас под merge частей и ingestion |

Текущие значения заданы в [`vmks-values.yaml.tftpl`](../vmks-values.yaml.tftpl).