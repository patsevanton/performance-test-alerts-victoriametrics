# vmalert: ConfigMap, restart и состояние алертов

Приложение к [основной статье](../README.md). Здесь подробно описано, почему при росте числа правил пересоздаётся `vmalert` и как при этом сохраняется состояние алертов.

## Хранение правил в ConfigMap

`victoria-metrics-operator` собирает все `VMRule` из подходящих namespace'ов и упаковывает в ConfigMap'ы вида `vm-<vmalert-name>-rulefiles-<i>`:

```text
vm-vmks-victoria-metrics-k8s-stack-rulefiles-0
vm-vmks-victoria-metrics-k8s-stack-rulefiles-1
...
```

Размер одного объекта ограничен Kubernetes: 1 MiB (`The data stored in a ConfigMap cannot exceed 1 MiB`). Operator не заполняет бакеты под самый лимит. Он хранит правила gzip-сжатыми (ключ `rules.yaml` в `binaryData`) и режет их по внутреннему бюджету `ConfigDataBudgetBytes`, который по умолчанию равен 524 288 байт (512 KiB). Это даёт ~50% запас под JSON-метаданные объекта и возможные инъекции меток/аннотаций, например от Kyverno. Бюджет можно менять через env `VM_CONFIG_DATA_BUDGET_BYTES`.

При превышении бюджета `build.PackItems` рекурсивно делит группы на бакеты. Дополнительно `packRuleGroups` гарантирует, что внутри одного бакета нет групп с одинаковым именем: это требование vmalert.

Reconcile-цикл operator'а, порядка 60 с, собирает все `VMRule`, упаковывает в `vm-...-rulefiles-0`, при превышении `ConfigDataBudgetBytes` разбивает на несколько ConfigMap. `vmalert` монтирует эти ConfigMap как `volume`/`volumeMount`.

Появление нового ConfigMap с правилами меняет спецификацию Pod'а `vmalert`, и operator пересоздаёт Pod (rolling restart). Если число ConfigMap'ов не меняется, обновления правил подхватываются через SIGHUP без restart. При массовом поэтапном apply новые ConfigMap могут вызывать recreation Pod'а `vmalert`, поэтому для будущих изменений стоит использовать батчи или GitOps с контролируемым темпом.

![Почему пересоздаётся vmalert](rules-restart.svg)

Restart `vmalert` при росте числа правил — штатное следствие ступенчатого добавления `rulefiles-*`, а не сбой. Он же обнуляет счётчики `rate()` и вызывает временные всплески CPU/memory: после restart `vmalert` заново читает `ALERTS_FOR_STATE` и восстанавливает состояние. Митигация — контролируемый темп apply (батчи) или GitOps, а также увеличение `ConfigDataBudgetBytes`, чтобы бакеты менялись реже.

## Сохранение состояния: remoteRead/remoteWrite и ALERTS_FOR_STATE

`vmalert` настроен на запись и чтение состояния из `VMCluster`. Поля `remoteWrite` и `remoteRead` в CR `VMAlert` проставляет чарт vmks:

- `remoteWrite`: при каждой оценке `vmalert` пишет ряды `ALERTS` и `ALERTS_FOR_STATE` в `VMCluster` через `vminsert`;
- `remoteRead`: при старте процесса `vmalert` однократно восстанавливает состояние, запрашивая ряды `ALERTS_FOR_STATE` через `vmselect`.

`ALERTS_FOR_STATE` содержит полную информацию о состоянии каждого алерта (`ActiveAt`, `for` duration и т.д.), необходимую для восстановления после restart. Две реплики `vmalert`, remoteRead/remoteWrite и Alertmanager в кластерном режиме восстанавливают состояние без потерь: после restart `vmalert` читает `ALERTS_FOR_STATE` один раз и продолжает оценку.

![Состояние алертов: запись и восстановление при restart vmalert](alert-state.svg)
