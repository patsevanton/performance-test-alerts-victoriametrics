# Стенд: развёртывание и топология

Приложение к [основной статье](../README.md). Здесь собраны команды установки, параметры размещения и версии компонентов.

## Инфраструктура

Terraform в Yandex Cloud разворачивает кластер Managed Kubernetes ([`k8s.tf`](../k8s.tf)), сеть, NAT-шлюз и Traefik ([`net.tf`](../net.tf), публичные адреса и DNS-имена ([`ip-dns.tf`](../ip-dns.tf)). Стек мониторинга `victoria-metrics-k8s-stack` в namespace `vmks` Terraform не устанавливает: [`monitoring.tf`](../monitoring.tf) только рендерит `vmks-values.yaml` через `local_file`.

Публичный адрес есть только у балансировщика Traefik. Из него через `sslip.io` формируются FQDN сервисов:

```bash
terraform output grafana_url
terraform output vmselect_url
terraform output vmalert_url
terraform output alertmanager_url
```

Факты о размещении стенда, зонах и квотах собраны в [`AGENTS.md`](../AGENTS.md), раздел «Стенд».

## Установка

Сначала применяется PriorityClass [`priority-class.yaml`](../priority-class.yaml), затем устанавливается Helm-чарт `victoria-metrics-k8s-stack` версии 0.100.2:

```bash
kubectl apply -f priority-class.yaml

helm upgrade --install vmks oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
  --namespace vmks --create-namespace \
  --version 0.100.2 \
  --wait --values vmks-values.yaml
```

`helm upgrade` не обновляет CRD из каталога `crds/`. При переходе 0.99.1 → 0.100.2 оператор 0.76.0 падает с `VMEstimator is missing at Kubernetes CRDs`, и релиз остаётся в статусе `failed`. Поэтому в [`vmks-values.yaml.tftpl`](../vmks-values.yaml.tftpl) включено штатное обновление CRD через values оператора:

```yaml
victoria-metrics-operator:
  crds:
    upgrade:
      enabled: true
      forceConflicts: true
```

Хук `pre-install,pre-upgrade,pre-rollback` запускает Job `vmks-crds-upgrade-crds`, который распаковывает вшитый в чарт `crd.yaml.bz2` и применяет CRD через `kubectl apply --server-side`. Ключ должен быть с префиксом сабчарта `victoria-metrics-operator`, иначе Helm молча его игнорирует. `forceConflicts: true` обязателен: CRD из каталога `crds/` созданы field manager `helm`, а хук применяет их от `kubectl`. Без флага server-side apply падает с конфликтом `conflict with "helm" ... .spec.versions`, Job уходит в `BackoffLimitExceeded`, а `helm upgrade` откатывается. Ручной `kubectl apply` CRD перед обновлением больше не нужен.

Values генерируются из шаблона [`vmks-values.yaml.tftpl`](../vmks-values.yaml.tftpl) через Terraform `templatefile` ([`monitoring.tf`](../monitoring.tf)). Пароль Grafana извлекается из секрета:

```bash
kubectl get secret vmks-grafana -n vmks -o jsonpath='{.data.admin-password}' | base64 --decode; echo
```

Все компоненты vmks (`vmstorage`, `vmselect`, `vminsert`, `vmalert`, `vmagent`, `alertmanager`, `victoria-metrics-operator`, `node-exporter`, `kube-state-metrics`) запускаются с `priorityClassName: vmks-critical`, чтобы не вытесняться apps-load ([`priority-class.yaml`](../priority-class.yaml)).

В Yandex Managed K8s control-plane компоненты (`kube-controller-manager`, `kube-scheduler`, `kube-etcd`) недоступны для скрейпинга: master управляемый и находится вне кластера. В `vmks-values.yaml.tftpl` отключены соответствующие scrape-job и recording-правила (`kubeControllerManager`, `kubeScheduler`, `kubeEtcd`, группы `etcd`, `kubernetes-system-scheduler`, `kubernetes-system-controller-manager`, `kube-scheduler.rules`). Иначе `vmagent` создаёт `ScrapePoolHasNoTargets`, а `vmalert` — `RecordingRulesNoData`.

## Топология стека

Все многоподные компоненты распределяются по зонам `ru-central1-a/-d/-f` через `topologySpreadConstraints` (`maxSkew: 1`). CRD `VMAlert` поддерживает это поле, поэтому `vmalert` размещается так же.

У компонентов `VMCluster` (`vmstorage`, `vmselect`, `vminsert`) и у `alertmanager` зональный spread строгий: `whenUnsatisfiable: DoNotSchedule` (issue #14, #23). При `ScheduleAnyway` планировщик вправе собрать реплики в одной зоне, и потеря зоны уносит их вместе. Зональные PV этому не мешают: storage class `yc-network-ssd` создаётся с `volumeBindingMode: WaitForFirstConsumer`, поэтому диск создаётся в зоне уже выбранного Pod'а.

У `vmalert`, `vmagent`, `victoria-metrics-operator` и `kube-state-metrics` остаётся `ScheduleAnyway`: дисков у них нет, а capacity зоны f ограничена. `Pending` там дороже риска.

Состав стенда:

- `vmcluster` с `replicationFactor: 3` и шестью `vmstorage`, по одному на узел: 65 Gi `yc-network-ssd`, PDB `minAvailable: 4`, limits 8 CPU / 8Gi;
- шесть `vmselect`: PDB `minAvailable: 4`, limits 4 CPU / 4Gi;
- два `vminsert` и два `vmagent`: HA-репликация скрейпинга, `dedup.minScrapeInterval: 20s`;
- два `vmalert`: `evaluationInterval: 1m`, PDB `minAvailable: 1`;
- три `alertmanager` в кластерном режиме, по одной реплике в каждой зоне, с persistence для silences: 1 Gi, PDB `minAvailable: 2`;
- два `victoria-metrics-operator` с leader election: PDB `minAvailable: 1`;
- два `kube-state-metrics`: PDB `minAvailable: 1`, `labeldrop` на `instance` и упрощение `pod` в `VMServiceScrape`, чтобы рестарт одного Pod'а не оставлял пробел в `kube_*` (issue #16, #21);
- два Pod'а Traefik в разных зонах: PDB `minAvailable: 1`, чтобы отключение зоны на балансировщике не убирало весь внешний доступ (issue #17, #24).

`replicationFactor: 3` при трёх `vmstorage` означает, что шардирования нет: каждая серия пишется на все три узла, и ёмкость записи равна ёмкости одного узла. На профиле 15 000 правил (300 приложений) три узла упираются в CPU: ~6.5 млн активных серий на узел, 57 % строк вставляются медленно (`vm_slow_row_inserts_total`), merge не успевает, очередь `vmagent` переполняется и данные теряются.

Поэтому `vmstorage` шесть при том же `replicationFactor: 3`: серии делятся на шесть узлов, на каждый приходится ~половина записи, ~116k samples/s и ~0.1 % медленных вставок. Потеря одной зоны (два узла) оставляет 4/6 узлов и кворум записи 2/3. `yc-network-ssd` — зональный диск ([Yandex Cloud: диски](https://yandex.cloud/ru/docs/compute/concepts/disk)), поэтому Pod `vmstorage` из потерянной зоны не переезжает в другую зону до её восстановления.

## Версии компонентов

Версии зафиксированы в нескольких файлах; таблица помогает проверять отставание:

| Компонент | Версия | Где зафиксирована |
| --- | --- | --- |
| Kubernetes master и worker nodes | 1.35 | [`k8s.tf`](../k8s.tf) |
| Terraform provider `yandex-cloud/yandex` | `~> 0.260` | [`versions.tf`](../versions.tf) |
| Terraform providers `hashicorp/helm`, `time`, `local` | 3.3.0, 0.14.2, 2.9.1 | [`versions.tf`](../versions.tf) |
| Traefik chart | 43.2.0 | [`k8s.tf`](../k8s.tf) |
| `victoria-metrics-k8s-stack` | 0.100.2 | команда установки выше |
| Go и образ сборки | 1.26, `golang:1.26-trixie` | [`app/go.mod`](../app/go.mod), [`app/Dockerfile`](../app/Dockerfile) |
| `prometheus/client_golang` | 1.25.0 | [`app/go.mod`](../app/go.mod) |
| GitHub Actions | `actions/checkout@v7.0.1`, `docker/login-action@v4.8.0`, `docker/build-push-action@v7.4.0`, `huggingface/semver-release-action@v1.1.1` | [`.github/workflows/docker.yml`](../.github/workflows/docker.yml) |

Версии `victoria-metrics-operator`, `kube-state-metrics` и `prometheus-node-exporter` приходят как зависимости чарта `victoria-metrics-k8s-stack` и обновляются вместе с ним.

## Проверка манифестов

Шаблоны чарта и манифесты проверяются без кластера, локально и в CI ([`.github/workflows/checks.yml`](../.github/workflows/checks.yml)):

```bash
scripts/validate-manifests.sh
```

Скрипт делает `helm lint`/`helm template chart`, затем `kubeconform -strict` (схемы `VMRule` и `VMServiceScrape` берутся из [datreeio/CRDs-catalog](https://github.com/datreeio/CRDs-catalog)) и `yamllint` по `priority-class.yaml`, `chaos/zone-isolation.yaml` и `chart/values.yaml`. Нужны `helm` 3.8+, `kubeconform` 0.8.x и `yamllint`.

Команды развёртывания приложений и сбора снимков вынесены в [«Методику и воспроизведение»](reproduction.md).
