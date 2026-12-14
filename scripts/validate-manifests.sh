#!/usr/bin/env bash
# Проверка манифестов без кластера (issue #18): helm template чарта приложения,
# kubeconform со схемами CRD из datreeio/CRDs-catalog и yamllint.
#
# Использование:
#   scripts/validate-manifests.sh
#
# Нужны helm 3.8+, kubeconform 0.7.x и yamllint. Кластер не требуется.

set -euo pipefail

cd "$(dirname "$0")/.."

for tool in helm kubeconform yamllint; do
  command -v "$tool" >/dev/null 2>&1 || {
    printf 'ОШИБКА: нет %s в PATH (см. README, раздел «Проверка манифестов»)\n' "$tool" >&2
    exit 1
  }
done

kube_version="${KUBE_VERSION:-1.35.0}"
# VMRule и VMServiceScrape лежат в CRD-каталоге, схем Kubernetes для них нет.
crd_catalog='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

echo '==> helm lint chart'
helm lint chart

echo '==> helm template chart'
helm template golden-signal-app chart --namespace vmks >"$workdir/chart.yaml"

echo '==> kubeconform: chart + priority-class.yaml + chaos'
kubeconform \
  -strict \
  -summary \
  -kubernetes-version "$kube_version" \
  -schema-location default \
  -schema-location "$crd_catalog" \
  -skip CustomResourceDefinition \
  "$workdir/chart.yaml" \
  priority-class.yaml \
  chaos/zone-isolation.yaml

echo '==> yamllint'
yamllint -c .yamllint priority-class.yaml chaos/zone-isolation.yaml chart/values.yaml

echo 'OK: манифесты прошли проверку'
