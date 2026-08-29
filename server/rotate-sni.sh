#!/usr/bin/env bash
# rotate-sni.sh — смена сайта-маскировки (REALITY target) без переустановки.
#
# Первое действие при признаках детекта (docs/mobile-networks.md «Симптомы»):
# DPI начинает взвешивать SNI/IP/фингерпринт заново после смены цели.
#
# Использование:
#   ./rotate-sni.sh www.new-target.example.com
#   ./rotate-sni.sh --no-sni www.new-target.example.com   # включить режим noSNI
#   ./rotate-sni.sh --with-sni www.new-target.example.com # вернуть обычный режим с SNI
#
# После ротации ОБЯЗАТЕЛЬНО перегенерировать клиентов:
#   на клиентах: sudo ./install-client.sh   (перерисует конфиг из provision.json)
#   телефоны:    ./gen-link.sh --profile android (перевыдать ссылки)
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONF_FILE="/usr/local/etc/xray/config.json"
PROVISION_FILE="/etc/xray/provision.json"
XRAY_BIN="/usr/local/bin/xray"

die() { echo "ОШИБКА: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "запустите от root (sudo)"

MODE=""
TARGET=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-sni)   MODE="nosni"; shift ;;
    --with-sni) MODE="sni"; shift ;;
    -h|--help)  sed -n '2,15p' "$0"; exit 0 ;;
    *) TARGET="$1"; shift ;;
  esac
done
[[ -n "$TARGET" ]] || { sed -n '2,15p' "$0"; exit 2; }
[[ -f "$CONF_FILE" ]] || die "сервер не установлен (нет $CONF_FILE)"

TARGET="${TARGET#https://}"; TARGET="${TARGET%%/*}"; TARGET="${TARGET%%:*}"

CHECK_FLAGS=""
[[ "$MODE" == "nosni" ]] && CHECK_FLAGS="--nosni"
"$SCRIPT_DIR/camouflage-check.sh" $CHECK_FLAGS "$TARGET" || die "новая цель не прошла проверку"

# определить итоговый режим noSNI: флаг или прежний (если цель уже поддерживает)
NO_SNI=$(jq -r '.no_sni' "$PROVISION_FILE" 2>/dev/null || echo 0)
case "$MODE" in
  nosni) NO_SNI=1 ;;
  sni)   NO_SNI=0 ;;
esac

if [[ "$NO_SNI" == 1 ]]; then
  SERVER_NAMES_JSON=$(jq -nc --arg s "$TARGET" '["", $s]')
else
  SERVER_NAMES_JSON=$(jq -nc --arg s "$TARGET" '[$s]')
fi

cp "$CONF_FILE" "$CONF_FILE.bak.$(date +%s)"
jq --arg t "${TARGET}:443" --argjson names "$SERVER_NAMES_JSON" '
  .inbounds |= map(.streamSettings.realitySettings.target = $t
                | .streamSettings.realitySettings.serverNames = $names)' \
  "$CONF_FILE" > "$CONF_FILE.tmp"
mv "$CONF_FILE.tmp" "$CONF_FILE"
# конфиг содержит приватный ключ REALITY: только root и группа сервиса xray
if getent group xray >/dev/null; then chown root:xray "$CONF_FILE"; chmod 640 "$CONF_FILE"; else chmod 644 "$CONF_FILE"; fi

jq --arg s "$TARGET" --argjson n "$NO_SNI" '.sni = $s | .no_sni = $n' "$PROVISION_FILE" > "$PROVISION_FILE.tmp"
mv "$PROVISION_FILE.tmp" "$PROVISION_FILE"; chmod 600 "$PROVISION_FILE"

if "$XRAY_BIN" run -test -c "$CONF_FILE" >/dev/null 2>&1 || "$XRAY_BIN" -test -c "$CONF_FILE" >/dev/null 2>&1; then
  systemctl restart xray; sleep 1
  systemctl is-active xray >/dev/null || { journalctl -u xray -n 10 --no-pager; die "xray не перезапустился"; }
else
  die "конфиг невалиден — восстановите бэкап $CONF_FILE.bak.*"
fi

echo "Готово. Новая цель: $TARGET (noSNI=$NO_SNI)"
echo "Теперь перегенерируйте клиентов: install-client.sh на клиентах, gen-link.sh для телефонов."
