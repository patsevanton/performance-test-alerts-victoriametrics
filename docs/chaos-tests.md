# Chaos-тесты: отказ зоны, NLB и drain узла

Приложение к [основной статье](../README.md). Здесь собраны сценарии, команды и подробные результаты проверок отказоустойчивости.

## Сетевая изоляция зоны

Тезис «при `replicationFactor: 3` потеря одной зоны оставляет кворум 2/3» проверен на текущей топологии: 6 `vmstorage` / 6 `vmselect` в зонах `ru-central1-a/-d/-f`, chart `0.100.2`, 6 worker nodes по 2 в каждой зоне (issue #47). Размещение узлов описано в [`AGENTS.md`](../AGENTS.md), раздел «Стенд».

На обоих узлах зоны `ru-central1-f` запускался привилегированный DaemonSet с `hostNetwork` ([`chaos/zone-isolation.yaml`](../chaos/zone-isolation.yaml)). Через `iptables` он отбрасывал `INPUT`, `OUTPUT` и `FORWARD` в сетевом namespace узла, петлевой интерфейс оставался доступен. Через 180 с правила снимались без обращения к сети.

Изоляция действовала 14:17:06–14:20:07 UTC. В зоне f работали `vmstorage-2` и `vmstorage-5`, `vmselect-2` и `vmselect-3`, один Pod `vmalert`, один Pod `vminsert`, Grafana, node-exporter'ы, часть Pod'ов kube-system и часть Pod'ов приложений.

| Проверка | Результат |
| --- | --- |
| Запись через vminsert (`POST /insert/0/prometheus/api/v1/import/prometheus`, пробник внутри кластера в зоне a) | Все пробы вернули 204, кроме одного таймаута 14:17:39 в окне сходимости endpoints |
| Чтение через vmselect (`count(up)`) | HTTP 200 без 5xx почти на всех пробах, но с задержкой 6–13.5 с; таймауты на старте и при восстановлении: 14:16:58, 14:17:19, 14:20:36 |
| Узлы зоны | Оба узла `NotReady` с 14:18:06 до 14:19:59, `Ready` к 14:20:15 |
| Контейнеры на изолированных узлах | `vmstorage-2` и `vmstorage-5` — `restartCount` 0 → 0; `vmselect-2` и `vmselect-3` — по 2 рестарта; `vmalert-dwlp6` — 7 рестартов контейнеров (`vmalert` +2, `config-reloader` +5); `vminsert-ntvpl` — 5 → 7; `vmalertmanager-0` — 9 → 11 |
| Taint-eviction | Контроллер taint-eviction инициировал удаление Pod'ов на узлах f, после возврата сети удаления отменены (`Cancelling deletion`), включая `vmstorage-2/5`, `vmselect-2/3` и operator |
| `vmstorage-2` и `vmstorage-5` в зоне f | Остаются `Running`, `restartCount` = 0, после снятия изоляции продолжают работу |

Кворум записи 2/3 обеспечен четырьмя `vmstorage` в зонах a и d, а `vminsert`/`vmselect`/`vmalert` продолжают работать на узлах вне зоны f. Побочный эффект `hostNetwork`-изоляции — провал проб kubelet ко всем Pod'ам узла и их рестарт. При реальном отказе зоны то же происходит с Pod'ами на потерянных узлах, а taint-eviction срабатывает, если отказ длится дольше `tolerationSeconds` (по умолчанию 300 с).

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

Проверка выполнена на стенде с чартом 0.100.2 и двумя репликами Traefik в зонах `ru-central1-a` и `ru-central1-f`. В серии #47 на текущей топологии 6×6 сценарий NLB не повторялся; таблица ниже — результат прежней проверки. Зона `ru-central1-f` отключалась на балансировщике на 3 минуты (`disable_zone_statuses`), четыре внешних FQDN опрашивались каждые 10 с:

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

Drain одного worker-узла проверен повторно на текущей топологии 6 `vmstorage` / 6 `vmselect` (issue #47):

```bash
kubectl drain --ignore-daemonsets --delete-emptydir-data
```

Узел `cl1lq0tn25dtot484n0e-ejan` находился в зоне `ru-central1-d`, на нём работали `vmstorage-3` и `vmselect-1`.

![Drain узла: что переезжает, а что ждёт возврата](drain.svg)

- drain занял 33 с (14:22:26–14:22:59 UTC), PDB разрешили вытеснение (`vmselect`/`vmstorage` — `ALLOWED DISRUPTIONS 2`, у остальных — `1`);
- вытеснено 67 Pod'ов, включая 62 Pod'а приложений, `vmstorage-3`, `vmselect-1`, `vmalertmanager-2`, CoreDNS и metrics-server;
- stateless-компоненты переехали на другие узлы, `vmalertmanager-2` пересоздан на соседнем узле `iviv` той же зоны, Pod'ы приложений перепланированы;
- `vmstorage-3` и `vmselect-1` остались `Pending` с 14:22:57 до `uncordon` в 14:24:29: зональный PV и строгий `topologySpreadConstraints` по hostname не дают встать на второй узел зоны d, где уже есть такая же реплика;
- после `kubectl uncordon` оба Pod'а вернулись в `Running` к 14:24:52 на том же узле с теми же PVC, все stateful-Pod'ы Ready, `vmcluster` снова `operational`.

Свободных CPU/памяти на других узлах было достаточно, причина ожидания — не requests, а зональный диск и строгий spread. Диск `vmstorage`/`vmselect` — зональный `yc-network-ssd`, он пускает Pod только в свою зону, а строгий spread по `kubernetes.io/hostname` (`DoNotSchedule`) требует по одному Pod'у на узел. В зоне d два узла, второй уже занят такой же репликой, поэтому новому Pod'у некуда встать до возврата узла.

Это цена `DoNotSchedule` из issue #23: drain узла с `vmstorage`/`vmselect` не переносит данные, а ждёт возврата узла. Планировать ёмкость нужно как «+1 узел в зоне», а не «+1 Pod».
