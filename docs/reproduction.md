# Методика и воспроизведение

Приложение к [основной статье](../README.md). Здесь описаны развёртывание приложений, сбор снимков, границы достоверности данных и замена отсутствующих метрик.

## Развёртывание приложений

Шаг 1: сгенерировать имена `app-1` … `app-N` в `app-names.txt`. Скрипт пишет последовательные `app-1` … `app-N`, без случайных слов:

```bash
scripts/generate-app-names.sh 300
```

Шаг 2: развернуть приложения и собрать snapshots Capacity Planning одним скриптом [`scripts/deploy_and_snapshot.py`](../scripts/deploy_and_snapshot.py). Каждый app устанавливается как отдельный Helm release в отдельный namespace, имя namespace равно имени приложения, через `helm upgrade --install --wait --timeout 2m` с ретраями до 3 раз при ошибке:

```bash
python3 scripts/deploy_and_snapshot.py
```

Логика работы:

- Читает `app-names.txt`, формирует список `apps[START_INDEX-1 : START_INDEX-1+TARGET_APPS]`.
- Устанавливает app по одному. Счётчик `installed` — это номер завершённого релиза в цикле, он детерминирован и не зависит от `kubectl get pod`. После каждого успешного `helm install` выдерживается пауза `INSTALL_DELAY_SECONDS` (по умолчанию 16 с). Установка сама занимает ~16 с, поэтому пауза примерно удваивает длительность прогона: 300 приложений разворачиваются ~2 ч 40 мин вместо прежних ~1 ч 20 мин (issue #50).
- После каждого успешного `helm install` получает VMRule через Kubernetes API и считает число алертов как `количество VMRule × количество rules внутри VMRule`. Считаются только `VMRule` в namespace'ах `app-*`: системные `VMRule` самого стека vmks не относятся к load и иначе давали бы постоянное смещение +243. Для неодинаковых VMRule используется точная сумма rules по объектам.
- Количество настроенных rules и фактически созданных временных рядов `ALERTS` различается: один rule может создать несколько series в зависимости от результата его выражения и набора labels. Для thresholds используется только количество настроенных rules.
- Снимки снимаются на порогах 500, 3 000, 6 000, 9 000, 12 000 и 15 000 правил; при каждом пороге выполняется instant-запрос всех метрик из `QUERIES`.
- При `alerts_count >= TARGETS[next_idx]` (пороги `[500, 3000, 6000, 9000, 12000, 15000]`) делает instant-запрос всех метрик из `QUERIES` через Prometheus API vmselect: CPU, память Pod'ов `vmks`, нагрузку на `kube-apiserver`, `vm_http_requests_total` компонент, `vmalert_iteration_duration_seconds`, `vm_concurrent_select_current`, `scrape_samples_scraped`. Запросы выполняются через `ThreadPoolExecutor(max_workers=16)`. В snapshot записываются расчётное число правил, `alerts_count_estimated=False`, `installed`.
- После последнего threshold выжидает `SETTLE_WAIT`, по умолчанию 600 с, и делает финальный snapshot «после через 10 мин установки N app».
- `MIN_SNAPSHOT_GAP` сохранён как env для совместимости, но не применяется при последовательном деплое.

Результаты сохраняются в `capacity_snapshots.json` (сырые значения + число `VMRule` и rules) и `capacity_snapshots.txt` (форматированная таблица). Thresholds скрипта заданы литералом `TARGETS = [500, 3000, 6000, 9000, 12000, 15000]`. При дефолтных `TARGET_APPS=300` и `ALERTS_PER_APP=50` последний совпадает с `EXPECTED_MAX_ALERTS = TARGET_APPS * ALERTS_PER_APP` = 300 × 50 = 15 000. `EXPECTED_MAX_ALERTS` используется только в заголовке таблицы и в пороги не подставляется. Скрипт использует только стандартную библиотеку Python 3. Для досрочной остановки — Ctrl-C: собранные snapshots будут выгружены.

Шаг 3: проверить статус, число Helm releases, статусы Pod'ов, потребление ресурсов, количество `VMRule` и `VMServiceScrape`:

```bash
scripts/status-apps.sh
```

Шаг 4: удалить приложения. Параметры: `NAMES_FILE`, `TARGET_APPS`, `PARALLEL`, `DELETE_NAMESPACES`:

```bash
scripts/delete-apps.sh
```

## Досбор пропущенных значений

После замера можно дособрать пропущенные значения историческими запросами через [`scripts/backfill_snapshots.py`](../scripts/backfill_snapshots.py): по одному `query_range` на метрику по всему окну теста. Он перезаписывает `capacity_snapshots.json`/`.txt`, заполняя `null`-ячейки ближайшим отсчётом, в том числе CPU/MEM по `container_cpu_usage_seconds_total`/`container_memory_working_set_bytes`. Запросы совпадают с `deploy_and_snapshot.py`.

На практике это восстанавливает данные только там, где метрики реально скрейпились. Вне достоверного участка значения теряют надёжность из-за пропусков скрейпа и restart Pod'ов. Из-за отсутствующих имён метрик колонка `HEAVY` в исходных снимках остаётся частично пустой: замена запросов не восстанавливает данные задним числом.

## Границы достоверности данных

Текущий профиль стенда — 300 приложений и 15 000 правил. Достоверный участок снимков — 500–15 000 правил, но и на нём есть ограничения:

1. **Базовый прогон #50 на 128/8 перегрузил vmselect.** На пороге 15 000 правил все шесть реплик `vmselect` получили `OOMKilled` (exit 137), ingress отвечал 503. Снимок 15 000 относится к перегруженной конфигурации; устойчивые значения на 48/4 получены отдельным замером #42.
2. **Выше 15 000 стандартный сбор теряет данные.** В прогоне #44 на 15 500–17 000 правилах поля CPU/MEM и scrape-поля снимков частично или полностью пусты: `vmagent` и `vminsert` накапливают очередь доставки, а CPU узлов насыщается (35–40 ядер из 48). Для этого участка использованы прямые замеры: `/metrics` Pod'ов через `kubectl exec`, `kubectl top pods`, `kubectl top nodes` и метрики `vmalert`.
3. **Скрипт терпит ошибки одной метрики.** `fetch_one_retry` делает 3 попытки со сдвигом времени запроса на `SNAPSHOT_LOOKBACK` назад, ловит `HTTPError`/исключения и по исчерпании попыток возвращает `None` только для одной метрики. В лог пишется `fetch failed after 3 attempts: <query>... -> <ошибка>` (см. [`scripts/deploy_and_snapshot.py`](../scripts/deploy_and_snapshot.py)). Раньше одна ошибка в `fetch_snapshot` роняла весь снимок (HTTP 429 при `maxConcurrentRequests: 128`).
4. **Пропуски скрейпа kubelet-метрик.** На высоких порогах `vmagent` не успевает доставлять kubelet-метрики. Оба скрипта используют `container_cpu_usage_seconds_total`/`container_memory_working_set_bytes` с агрегацией `sum by (pod)` и фильтрами `container!=""`, `image!=""`.
5. **Restart vmalert при росте числа ConfigMap.** При изменении набора ConfigMap с правилами `vmalert` пересоздаётся, счётчики `rate()` обнуляются, а CPU и память на высоких порогах колеблются. В прогоне #44 рестартов `vmselect`, `vmstorage` и `vmalert` не было; счётчики `vmalert_iteration_missed_total` оставались нулевыми.

Для высококардинальных профилей #47 дополнительное ограничение — медленный фоновый генератор приложения (~0.5 запроса/с на Pod): за 4–5 минут TSDB набирает 1–6 тыс. рядов на 10 приложений вместо расчётных 3 750–37 500 на приложение. Это не измерение предельной кардинальности.

Backfill по сохранённым в TSDB данным заполняет часть ячеек, но выше 15 000 правил они недостоверны. Итоговые цифры и выводы — в [«Результатах замеров»](results.md) и [README](../README.md).

## Куда делись метрики

`vm_rows_scanned_total`, `vmalert_evaluation_duration_seconds`, `vmalert_evaluations_total`, `vm_search_latency_seconds` не экспортируются используемой версией VictoriaMetrics: instant-запросы по ним всегда возвращают пустой вектор. Проверка списка экспортируемых метрик и исходников `vmalert` (`app/vmalert/rule/group.go`, `alerting.go`) показывает фактическую картину:

- `vm_rows_scanned_total` — такого названия нет. VictoriaMetrics экспортирует счётчики сканирования как histogram `vm_rows_scanned_per_query{_sum,_count,_bucket}`; есть также `vm_rows_read_per_query`, `vm_rows_read_per_series`, `vm_rows_merged_total`, `vm_rows_added_to_storage_total`, `vm_rows_inserted_total`. Замена:

  ```promql
  sum(rate(vm_rows_scanned_per_query_sum{...}[5m]))
  ```

- `vmalert_evaluation_duration_seconds` и `vmalert_evaluations_total` — таких метрик нет. Длительность и число оценок экспортируются **на уровне группы правил**, а не отдельного правила: `vmalert_iteration_duration_seconds` (Summary: `_sum`/`_count`, квантили), `vmalert_iteration_total`, `vmalert_iteration_missed_total`, `vmalert_iteration_reset_total`; на уровне процесса — `vmalert_execution_total` и `vmalert_execution_errors_total`. Замена:

  ```promql
  max(vmalert_iteration_duration_seconds{...})
  sum(rate(vmalert_execution_total{...}[5m]))
  ```

- `vm_search_latency_seconds` — такого названия нет. Длительность запросов экспортируется как Summary `vm_request_duration_seconds` (квантили, `_sum`/`_count`) на vmselect/vmstorage. Замена:

  ```promql
  max(vm_request_duration_seconds{...})
  ```

Для диагностики насыщения vmselect доступны `vm_concurrent_select_current`, `vm_concurrent_select_capacity`, `vm_concurrent_select_limit_reached_total`, `vm_concurrent_select_limit_timeout_total`, а счётчики кэшей — `vm_cache_requests_total`/`vm_cache_misses_total`.

Числовые результаты и условия замеров собраны в [«Результатах замеров»](results.md).
