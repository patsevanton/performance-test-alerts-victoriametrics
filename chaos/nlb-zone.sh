#!/usr/bin/env bash
# Chaos-сценарий: отказ зоны на Network Load Balancer Traefik (issue #17).
#
# Отключает зоны балансировщика через `yc load-balancer nlb disable-zones` и
# возвращает их обратно. В отличие от chaos/zone-isolation.yaml узлы и Pod'ы не
# трогаются: гаснет только доставка внешнего трафика через NLB Traefik. Это
# позволяет отделить отказ внешнего маршрута от отказа самого стенда — нет
# NodeNotReady, taint-eviction и рестартов контейнеров по провалу проб.
#
# Что проверяется: внешний доступ к Grafana и vmselect в окне отключения (идёт
# ли он через живую зону, отвечает ли Traefik), состояние подов и узлов зоны
# (остаются Running/Ready), запись через vminsert и чтение через внутренний
# адрес vmselect (отказ внешнего маршрута не равен отказу хранилища).
#
# Чего сценарий не проверяет: внутрикластерный трафик, кворум vmstorage при
# потере зоны, поведение vmagent при недоступности vminsert/vmselect в зоне.
# Для этого остаются chaos/zone-isolation.yaml и остановка ВМ.
#
# Использование:
#   chaos/nlb-zone.sh --zone ru-central1-f --yes
#   chaos/nlb-zone.sh --zone ru-central1-a --nlb-hold 300
#
# Флаги:
#   --zone ZONE       зона для отключения (обязательно; не ru-central1-d —
#                     там master)
#   --nlb ID          id балансировщика; по умолчанию определяется по
#                     публичному IP Traefik (`terraform output ingress_public_ip`)
#   --nlb-hold SEC    сколько секунд держать зону отключённой (по умолчанию 180)
#   --yes             без интерактивного подтверждения
#
# Возврат зоны выполняется в trap на EXIT/INT/TERM, поэтому Ctrl-C не оставляет
# балансировщик без зоны.

set -euo pipefail

ZONE=""
NLB_ID=""
HOLD_SECONDS=180
ASSUME_YES=0

# YC не даёт менять набор зон балансировщика чаще, чем раз в две минуты.
ZONE_CHANGE_COOLDOWN=130
# Допустимый диапазон --duration у disable-zones: от 1m до 72h.
MAX_HOLD_SECONDS=259200

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --zone) ZONE="${2:-}"; shift 2 ;;
    --nlb) NLB_ID="${2:-}"; shift 2 ;;
    --nlb-hold) HOLD_SECONDS="${2:-}"; shift 2 ;;
    --yes) ASSUME_YES=1; shift ;;
    -h|--help) usage 0 ;;
    *) die "неизвестный аргумент: $1 (см. --help)" ;;
  esac
done

[ -n "$ZONE" ] || die "нужен --zone (например ru-central1-f)"
case "$ZONE" in
  ru-central1-d|ru-central1-b|ru-central1-k)
    die "зона $ZONE не подходит: в d control plane, b и k выключены" ;;
esac
case "$HOLD_SECONDS" in
  ''|*[!0-9]*) die "--nlb-hold должен быть целым числом секунд" ;;
esac
[ "$HOLD_SECONDS" -ge 60 ] || die "--nlb-hold не меньше 60 с (минимум --duration 1m)"
[ "$HOLD_SECONDS" -le "$MAX_HOLD_SECONDS" ] || die "--nlb-hold не больше $MAX_HOLD_SECONDS с (72h)"
# --duration принимает минуты: округляем вверх, чтобы окно не оказалось короче.
HOLD_MINUTES=$(( (HOLD_SECONDS + 59) / 60 ))

command -v yc >/dev/null || die "нет yc в PATH"

# Автоопределение балансировщика по публичному IP Traefik.
if [ -z "$NLB_ID" ]; then
  INGRESS_IP="$(terraform output -raw ingress_public_ip 2>/dev/null || true)"
  [ -n "$INGRESS_IP" ] || die "не удалось прочитать ingress_public_ip; укажите --nlb явно"
  log "ищу NLB с адресом $INGRESS_IP"
  # `yc --format json` отдаёт адрес слушателя строкой (`.address`), а сырой
  # proto API — вложенным объектом (`.address.address`). Поддерживаем оба вида.
  nlb_id_by_ip() {
    yc load-balancer nlb list --format json "$@" \
      | jq -r --arg ip "$INGRESS_IP" \
        '.[] | select((.listeners // []) | any((.address | if type == "object" then .address else . end) == $ip)) | .id' \
      | head -n1
  }
  NLB_ID="$(nlb_id_by_ip)"
  for FOLDER in \
    "$(terraform state show -no-color yandex_kubernetes_cluster.vmalert 2>/dev/null \
        | sed -n 's/^ *folder_id *= *"\(.*\)"$/\1/p' | head -n1)" \
    "${TF_VAR_folder_id:-}" "${YC_FOLDER_ID:-}"; do
    if [ -n "$NLB_ID" ]; then
      break
    fi
    [ -n "$FOLDER" ] || continue
    # Балансировщик лежит в каталоге стенда, а профиль yc может указывать на
    # другой каталог: повторяем поиск явно в каталоге кластера.
    NLB_ID="$(nlb_id_by_ip --folder-id "$FOLDER")"
  done
  [ -n "$NLB_ID" ] || die "NLB с адресом $INGRESS_IP не найден (профиль yc смотрит в другой каталог: укажите --nlb или --folder-id через окружение)"
fi

log "NLB: $NLB_ID, зона: $ZONE, окно: ${HOLD_SECONDS}s (${HOLD_MINUTES}m)"

if [ "$ASSUME_YES" -ne 1 ]; then
  printf 'Отключить зону %s у NLB %s на %ss? [y/N] ' "$ZONE" "$NLB_ID" "$HOLD_SECONDS"
  read -r answer
  case "$answer" in [yY]*) ;; *) die "отменено" ;; esac
fi

ZONE_DISABLED=0

# Возврат зоны: на успехе, ошибке и Ctrl-C.
restore_zone() {
  local rc=$?
  if [ "$ZONE_DISABLED" -eq 1 ]; then
    log "возвращаю зону $ZONE в балансировку"
    local attempt=1
    while [ "$attempt" -le 4 ]; do
      if yc load-balancer nlb enable-zones "$NLB_ID" --zones="$ZONE" 2>&1 | tee /tmp/nlb-enable.log; then
        ZONE_DISABLED=0
        log "зона $ZONE включена"
        break
      fi
      log "enable-zones не прошёл (попытка $attempt), жду ${ZONE_CHANGE_COOLDOWN}s"
      sleep "$ZONE_CHANGE_COOLDOWN"
      attempt=$((attempt + 1))
    done
    if [ "$ZONE_DISABLED" -eq 1 ]; then
      # Если по --duration зона уже вернулась сама, enable-zones может
      # ругаться на то же состояние: это не сбой восстановления.
      log "ВНИМАНИЕ: зону $ZONE вернуть не удалось — проверьте вручную:"
      log "  yc load-balancer nlb enable-zones $NLB_ID --zones=$ZONE"
    fi
  fi
  exit "$rc"
}
trap restore_zone EXIT INT TERM

log "отключаю зону $ZONE на ${HOLD_MINUTES}m"
yc load-balancer nlb disable-zones "$NLB_ID" --zones="$ZONE" --duration="${HOLD_MINUTES}m"
ZONE_DISABLED=1

# Состояние отключённой зоны видно в `disable_zone_statuses` (поле
# `allocation_policy` у такого балансировщика остаётся пустым), поэтому
# проверяем именно его: иначе опечатка в имени зоны прошла бы молча.
zone_disabled_count() {
  yc load-balancer nlb get "$NLB_ID" --format json 2>/dev/null \
    | jq -r --arg z "$ZONE" '[.disable_zone_statuses[]? | select(.zone_id == $z)] | length'
}

if [ "$(zone_disabled_count)" -eq 0 ]; then
  ZONE_DISABLED=0
  die "зона $ZONE не попала в disable_zone_statuses — отключение не применилось"
fi

log "состояние балансировщика после отключения:"
yc load-balancer nlb get "$NLB_ID"

log "жду ${HOLD_SECONDS}s; в это время проверьте внешний доступ:"
log "  grafana_url  = $(terraform output -raw grafana_url 2>/dev/null || echo 'terraform output grafana_url')"
log "  vmselect_url = $(terraform output -raw vmselect_url 2>/dev/null || echo 'terraform output vmselect_url')"
sleep "$HOLD_SECONDS"

log "возвращаю зону $ZONE"
yc load-balancer nlb enable-zones "$NLB_ID" --zones="$ZONE"
ZONE_DISABLED=0
if [ "$(zone_disabled_count)" -ne 0 ]; then
  log "ВНИМАНИЕ: зона $ZONE всё ещё в disable_zone_statuses:"
  yc load-balancer nlb get "$NLB_ID" --format json | jq -c '.disable_zone_statuses'
fi
log "готово: зона $ZONE снова в балансировке"
