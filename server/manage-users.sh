#!/usr/bin/env bash
# manage-users.sh — управление пользователями VPN-сервера.
#
# Использование:
#   ./manage-users.sh list
#   ./manage-users.sh add <email>      # напр.: add phone-mom, add laptop-work
#   ./manage-users.sh remove <email>
#
# Пользователь = запись VLESS (UUID). Оба транспорта (XHTTP и резервный Vision)
# обновляются одновременно; shortId у всех общий (это свойство inbound REALITY).
# После add выдайте пользователю ссылку: ./gen-link.sh --email <email> --profile android
set -euo pipefail

CONF_FILE="/usr/local/etc/xray/config.json"
PROVISION_FILE="/etc/xray/provision.json"
XRAY_BIN="/usr/local/bin/xray"

die() { echo "ОШИБКА: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "запустите от root (sudo)"
[[ -f "$CONF_FILE" && -f "$PROVISION_FILE" ]] || die "сервер не установлен (нет $CONF_FILE / $PROVISION_FILE)"
command -v jq >/dev/null || die "нужен jq: apt-get install -y jq"

apply_and_restart() {
  if "$XRAY_BIN" run -test -c "$CONF_FILE" >/dev/null 2>&1 || "$XRAY_BIN" -test -c "$CONF_FILE" >/dev/null 2>&1; then
    systemctl restart xray
    sleep 1
    systemctl is-active xray >/dev/null || { journalctl -u xray -n 10 --no-pager; die "xray не перезапустился"; }
  else
    die "конфиг стал невалиден — отмена (сервер продолжает работать со старым конфигом)"
  fi
}

valid_email() { [[ "$1" =~ ^[a-zA-Z0-9_.-]{1,32}$ ]]; }

secure_conf() {
  # после mv файл получает права root:root 644 по umask — возвращаем сервисные:
  # конфиг содержит приватный ключ REALITY, читать могут только root и группа xray
  if getent group xray >/dev/null; then
    chown root:xray "$CONF_FILE"; chmod 640 "$CONF_FILE"
  else
    chmod 644 "$CONF_FILE"
  fi
}

case "${1:-}" in
  list)
    echo "Пользователи (email -> uuid):"
    jq -r '.users[] | "  \(.email)  \(.uuid)"' "$PROVISION_FILE"
    ;;

  add)
    EMAIL="${2:-}"; valid_email "$EMAIL" || die "email: латиница/цифры/_-. , до 32 символов"
    UUID=$(uuidgen | tr 'A-Z' 'a-z')
    # в XHTTP-inbound клиент без flow; в Vision-inbound — с flow
    jq --arg e "$EMAIL" --arg u "$UUID" '
      .inbounds |= map(if .tag == "xhttp-in"
        then .settings.clients += [{id: $u, email: $e}]
        elif .tag == "vision-in"
        then .settings.clients += [{id: $u, email: $e, flow: "xtls-rprx-vision"}]
        else . end)' "$CONF_FILE" > "$CONF_FILE.tmp"
    mv "$CONF_FILE.tmp" "$CONF_FILE"; secure_conf
    jq --arg e "$EMAIL" --arg u "$UUID" --arg sid "$(jq -r '.users[0].short_id' "$PROVISION_FILE")" \
      '.users += [{email: $e, uuid: $u, short_id: $sid}]' "$PROVISION_FILE" > "$PROVISION_FILE.tmp"
    mv "$PROVISION_FILE.tmp" "$PROVISION_FILE"; chmod 600 "$PROVISION_FILE"
    apply_and_restart
    echo "Добавлен: $EMAIL ($UUID)"
    echo "Ссылки:   ./gen-link.sh --email $EMAIL --profile linux|android|vision"
    ;;

  remove)
    EMAIL="${2:-}"; valid_email "$EMAIL" || die "укажите email"
    [[ "$EMAIL" != "main" ]] || die "пользователя main удалить нельзя (создан при установке)"
    jq --arg e "$EMAIL" '
      .inbounds |= map(.settings.clients |= map(select(.email != $e)))' "$CONF_FILE" > "$CONF_FILE.tmp"
    mv "$CONF_FILE.tmp" "$CONF_FILE"; secure_conf
    jq --arg e "$EMAIL" '.users |= map(select(.email != $e))' "$PROVISION_FILE" > "$PROVISION_FILE.tmp"
    mv "$PROVISION_FILE.tmp" "$PROVISION_FILE"; chmod 600 "$PROVISION_FILE"
    apply_and_restart
    echo "Удалён: $EMAIL"
    ;;

  *)
    sed -n '2,10p' "$0"; exit 2 ;;
esac
