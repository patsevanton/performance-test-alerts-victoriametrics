# Chaos-тесты: отказ зоны, NLB и drain узла

Приложение к [основной статье](../README.md). Здесь собраны сценарии, команды и подробные результаты проверок отказоустойчивости.

## Сетевая изоляция зоны

> **Важно:** все числа в этом разделе относятся к прежней топологии стенда: 3 `vmstorage` / 4 `vmselect`, зона `ru-central1-e`, коммит [`922543e`](https://github.com/patsevanton/performance-test-alerts-victoriametrics/commit/922543e), 13.12.2026, 6 worker nodes по 2 в зонах `a/d/e`. Сейчас в стенде 6 `vmstorage` / 6 `vmselect` и зоны `a/d/f`. Повторного прогона `chaos/zone-isolation.yaml` на нынешней топологии не было: переименование `e` → `f` в `64ee006` было текстовым.

Тезис «при `replicationFactor: 3` потеря одной зоны оставляет кворум 2/3» проверен на живом стенде с чартом 0.100.2 и шестью worker nodes. Размещение узлов описано в [`AGENTS.md`](../AGENTS.md), раздел «Стенд».

На обоих узлах зоны `ru-central1-e` запускался привилегированный DaemonSet с `hostNetwork` ([`chaos/zone-isolation.yaml`](../chaos/zone-isolation.yaml)). Через `iptables` он отбрасывал `INPUT`, `OUTPUT` и `FORWARD` в сетевом namespace узла, петлевой интерфейс оставался доступен. Через 180 с правила снимались без обращения к сети.

На момент теста в зоне `ru-central1-e` было 29 Pod'ов: `vmstorage-2`, `vmselect-0`, `vmselect-3`, `vmalert`, `vmagent`, `vminsert`, Grafana, `victoria-metrics-operator`, node-exporter'ы, часть Pod'ов kube-system и 9 Pod'ов приложений.

| Проверка | Результат |
| --- | --- |
| Запись через vminsert (`POST /insert/0/prometheus/api/v1/import/prometheus`, пробник внутри кластера в зоне a) | Первые ~60–80 с запросы к Service получают таймаут: endpoints ещё включают Pod'ы изолированной зоны, `NodeNotReady` наступает через ~44 с. После удаления endpoints — 204 до конца окна и после него |
| Чтение через vmselect (`count(up)`) | После того же окна стабильно 72 ряда, 5xx нет |
| Узлы зоны | Оба узла уходят в `NotReady`, после снятия изоляции возвращаются в `Ready` |
| Контейнеры на изолированных узлах | 116 рестартов на 29 Pod'ах из-за провала liveness/readiness-проб (kubelet не может достучаться до Pod IP): 9 приложений по 7–8 рестартов, `vmagent` и `vmalert` по 11, `vminsert`/`vmselect` по 4 |
| Taint-eviction | Контроллер taint-eviction в `kube-controller-manager` инициирует удаление 5 Pod'ов, после возврата сети удаления отменяются (`Cancelling deletion`) |
| `vmstorage-2` в зоне e | Остаётся `Running`, `restartCount` = 0, после снятия изоляции продолжает работу |

Запись и чтение не прерываются, потому что кворум 2/3 обеспечен `vmstorage` в зонах a и d, а `vminsert`/`vmselect`/`vmalert` продолжают работать на узлах вне зоны e. Побочный эффект `hostNetwork`-изоляции — провал проб kubelet ко всем Pod'ам узла и их рестарт. При реальном отказе зоны то же происходит с Pod'ами на потерянных узлах, а taint-eviction срабатывает, если отказ длится дольше `tolerationSeconds` (по умолчанию 300 с).

![Отказ зоны: сетевая изоляция и отключение на балансировщике](zone-failure.svg)

## Два метода отказа зоны

В стенде два независимых сценария, и они проверяют разное:

| Метод | Что делает | Что проверяет | Побочные эффекты |
| --- | --- | --- | --- |
| [`chaos/zone-isolation.yaml`](../chaos/zone-isolation.yaml) | Привилегированный DaemonSet с `hostNetwork` на узлах зоны отбрасывает `INPUT`/`OUTPUT`/`FORWARD` через `iptables` | Внутрикластерный трафик: кворум `vmstorage`, поведение `vmalert`/`vmagent` при недоступности `vminsert`/`vmselect` в зоне | Kubelet не достучится до Pod IP: узлы уходят в `NotReady`, пробы падают, контейнеры рестартуют, срабатывает taint-eviction |
| [`chaos/nlb-zone.sh`](../chaos/nlb-zone.sh) | `yc load-balancer nlb disable-zones` — зона выключается на Network Load Balancer Traefik | Только внешний маршрут: идёт ли трафик через живую зону, отвечает ли Traefik, остаются ли Pod'ы и узлы зоны `Running`/`Ready` | Нет: узлы и Pod'ы не трогаются, `NodeNotReady` и рестартов нет |

## Отключение зоны на балансировщике

Команда:

```bash
chaos/nlb-zone.sh --zone ru-central1-f --yes
```

Зона возвращается на EXIT/INT/TERM. Скрипт определяет id балансировщика по публичному IP Traefik (`terraform output ingress_public_ip`; поиск идёт по каталогу кластера, потому что профиль `yc` может смотреть в другой). Он держит зону отключённой `--nlb-hold` секунд, по умолчанию 180, и возвращает её обратно, соблюдая ограничение YC «не чаще раза в две минуты». `ru-central1-d` запрещена: там master.

Через NLB выходят только Grafana, vmselect/vmui, vmalert и alertmanager. Трафика метрик там нет, поэтому `nlb-zone.sh` не заменяет `zone-isolation.yaml`, а дополняет его (issue #17).

Проверка выполнена на стенде с чартом 0.100.2 и двумя репликами Traefik в зонах `ru-central1-a` и `ru-central1-f`. Зона `ru-central1-f` отключалась на балансировщике на 3 минуты (`disable_zone_statuses`), четыре внешних FQDN опрашивались каждые 10 с:

| Проверка | Результат |
| --- | --- |
| `grafana_url`, `vmselect_url`, `vmalert_url`, `alertmanager_url` | 48 из 48 ответов `200`, 70–150 ms; после возврата зоны — тоже `200` |
| Узлы зоны f | Оба `Ready` всё окно, `NotReady` не возникает |
| Pod'ы Traefik в зонах a и f | `Running`, `restartCount` = 0 |
| Pod'ы `vmks` | 32 `Running`, рестартов и eviction нет |
| Состояние отключения | Только в `disable_zone_statuses` (`allocation_policy` у балансировщика, созданного cloud-controller-manager, остаётся пустым) |

С двумя репликами Traefik отключение зоны на балансировщике не убирает весь внешний доступ: трафик уходит в живую зону. На метрики это не влияет, потому что запись через `vminsert`, скрейпинг и оценка правил идут внутри кластера. Через NLB проходит только UI/API.

С одной репликой Traefik отключение зоны с её Pod'ом ломает и сбор снапшотов через `vmselect_url`, поэтому метод без второй реплики не даёт полезного сигнала (issue #24).

Ограничение YC срабатывает жёстче, чем «раз в две минуты»: повторный `disable-zones` через 92 с возвращает `ResourceExhausted: Rate limit exceeded`. Пауза 130 с в скрипте — минимальная, а не гарантированная.

## Alertmanager: привязка реплик к зонам

Зональные PV из `volumeClaimTemplate` привязывают Pod'ы к зоне, а `topologySpreadConstraints` со `ScheduleAnyway` этому не противостоит, поэтому обе реплики могут оказаться в одной зоне `ru-central1-d`.

Причина не только в `ScheduleAnyway`: `labelSelector` указывает на `app.kubernetes.io/name: alertmanager`, а Pod'ы оператор помечает `app.kubernetes.io/name: vmalertmanager`, поэтому ограничение не применяется вообще. Конфигурация из [issue #14](https://github.com/patsevanton/performance-test-alerts-victoriametrics/issues/14): селектор указывает на `app.kubernetes.io/name: vmalertmanager`, spread строгий (`DoNotSchedule`), реплик три, по одной в каждой зоне. `WaitForFirstConsumer` у `yc-network-ssd` гарантирует, что диск создаётся в зоне уже выбранного Pod'а, и `Pending` из-за привязки PV не возникает. На стенде `vmalertmanager-0/1/2` в зонах a/f/d, PDB `minAvailable: 2`.

При обновлении уже работающего стенда одной правки values недостаточно: существующий PVC остаётся привязанным к старой зоне, и новый Pod с `DoNotSchedule` остаётся `Pending` с `didn't match PersistentVolume's node affinity`. В этом случае нужно удалить PVC реплики, которая не встаёт:

```bash
kubectl delete pvc -n vmks <claim>
```

Оператор создаст его заново в зоне выбранного Pod'а. На чистой установке этого шага нет.

## kube-state-metrics: две реплики и дедупликация

Две реплики KSM дают по одной серии `kube_*` на Pod коллектора, и наборы лейблов различаются: адрес цели попадает в `instance`, а scrape-target добавляет ещё `pod` (имя Pod'а KSM). `dedup.minScrapeInterval: 20s` схлопывает только ряды с одинаковым набором лейблов.

Поэтому в `VMServiceScrape` для KSM добавлены `labeldrop` на `instance` и очистка `pod`, когда он равен имени Pod'а коллектора. У `kube_pod_*` лейбл `pod` — имя наблюдаемого Pod'а, его трогать нельзя.

На стенде `count(kube_node_info)` = 6 при шести узлах (без правил — 12, `max(count by (node))` = 2), `avg(count_over_time(kube_node_info[1m]))` = 3, то есть по одному отсчёту на 20 с. `count(kube_pod_info)` = число Pod'ов без удвоения. Рестарт одного Pod'а KSM при двух репликах не даёт пропуска: на каждом узле по 5 отсчётов за 2 минуты, как и до рестарта. С одной репликой получается 4 отсчёта вместо 5 — пропуск около одного интервала скрейпа, ради которого вторая реплика и нужна (issue #16, #21).

## Drain узла

Отдельная проверка requests (issue #20) — drain одного worker-узла:

```bash
kubectl drain --ignore-daemonsets --delete-emptydir-data
```

Узел находился в зоне `ru-central1-d`, на нём работали `vmstorage-5` и `vmselect-1`.

![Drain узла: что переезжает, а что ждёт возврата](drain.svg)

PDB разрешают вытеснение: `vmselect`/`vmstorage` — `ALLOWED DISRUPTIONS 2`, у остальных — `1`. Stateless-компоненты (`vmagent`, `vmalert`, `vmalertmanager`, `kube-state-metrics`, оператор) переезжают и становятся `Running` в течение минуты. PDB `minAvailable: 1` по KSM не нарушается.

`vmselect-1` и `vmstorage-5` остаются `Pending`: `didn't match pod topology spread constraints` / `PersistentVolume's node affinity`. Свободные ресурсы на остальных узлах — 48–57 % CPU requests, 26–31 % memory requests, то есть места хватает и дело не в capacity.

После `kubectl uncordon` все 32 Pod'а возвращаются в `Running` за ~20 с, `vmcluster` переходит из `expanding` в `operational`.

Причина `Pending` не в requests: диск `vmstorage`/`vmselect` — зональный `yc-network-ssd`/`yc-network-hdd`, он пускает Pod только в свою зону, а строгий spread по `kubernetes.io/hostname` (`DoNotSchedule`) требует по одному Pod'у на узел. В зоне d два узла, второй уже занят такой же репликой, поэтому новой Pod'у некуда встать до возврата узла.

Это цена `DoNotSchedule` из issue #23: drain узла с `vmstorage`/`vmselect` не переносит данные, а ждёт возврата узла. Планировать ёмкость нужно как «+1 узел в зоне», а не «+1 Pod».
