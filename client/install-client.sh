#!/usr/bin/env bash
# install-client.sh — установка клиента stealth-VPN на Linux (полный VPN через TUN).
#
# Использование (от root):
#   sudo ./install-client.sh                                  # ищет provision.json рядом
#   sudo ./install-client.sh --provision /path/provision.json
#   sudo ./install-client.sh --fingerprint okhttp             # firefox (по умолчанию) | okhttp | edge
#
# Требования: systemd, x86_64, Ubuntu/Debian/Fedora/Arch с iproute2.
# Результат: сервисы stealth-xray (ядро) и stealth-vpn (tun0+маршруты),
# весь трафик системы — через туннель, RU/LAN — напрямую, DNS — без утечек.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONF_DIR="/etc/stealth-vpn"
LIB_DIR="/usr/local/lib/stealth-vpn"
XRAY_BIN="/usr/local/bin/xray"
TUN2SOCKS_BIN="/usr/local/bin/tun2socks"

BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; RESET=$'\033[0m'
step() { echo; echo "${BOLD}==> $*${RESET}"; }
info() { echo "  $*"; }
good() { echo "  ${GREEN}$*${RESET}"; }
skip() { echo "  ${YELLOW}$*${RESET}"; }
die()  { echo "  ${RED}ОШИБКА: $*${RESET}" >&2; exit 1; }

# ---------------------------- аргументы -------------------------------------
PROVISION=""; FINGERPRINT="firefox"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --provision)   PROVISION="$2"; shift 2 ;;
    --fingerprint) FINGERPRINT="$2"; shift 2 ;;
    -h|--help)     sed -n '2,12p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
done
case "$FINGERPRINT" in
  firefox|okhttp|edge|safari|ios|chrome) ;;
  *) die "fingerprint: firefox|okhttp|edge (chrome/safari использовать НЕ рекомендуется)" ;;
esac
if [[ "$FINGERPRINT" == "chrome" || "$FINGERPRINT" == "safari" || "$FINGERPRINT" == "ios" ]]; then
  skip "ВНИМАНИЕ: $FINGERPRINT помечен DPI РФ с июня 2026 — настоятельно рекомендован firefox/okhttp"
fi

[[ $EUID -eq 0 ]] || die "запустите от root (sudo)"
command -v systemctl >/dev/null || die "нужен systemd"
[[ "$(uname -m)" == "x86_64" ]] || die "поддерживается только x86_64"
command -v ip >/dev/null || die "нужен iproute2"

# ---------------------------- provision --------------------------------------
step "Параметры сервера (provision.json)"
if [[ -z "$PROVISION" ]]; then
  for c in "$SCRIPT_DIR/provision.json" "$SCRIPT_DIR/../provision.json" "$CONF_DIR/provision.json"; do
    [[ -f "$c" ]] && PROVISION="$c" && break
  done
fi
[[ -n "$PROVISION" && -f "$PROVISION" ]] || die "не найден provision.json — скопируйте его с сервера (scp root@SERVER:/etc/xray/provision.json .) и укажите --provision"

command -v jq >/dev/null || { apt-get install -y -qq jq >/dev/null 2>&1 || die "установите jq"; }
mkdir -p "$CONF_DIR" "$LIB_DIR"; chmod 700 "$CONF_DIR"
cp "$PROVISION" "$CONF_DIR/provision.json"; chmod 600 "$CONF_DIR/provision.json"

SERVER_IP=$(jq -r '.server_ip' "$CONF_DIR/provision.json")
PORT_XHTTP=$(jq -r '.xhttp_port' "$CONF_DIR/provision.json")
SNI=$(jq -r '.sni' "$CONF_DIR/provision.json")
XHTTP_PATH=$(jq -r '.xhttp_path' "$CONF_DIR/provision.json")
UUID=$(jq -r '.users[0].uuid' "$CONF_DIR/provision.json")
PUBLIC_KEY=$(jq -r '.public_key' "$CONF_DIR/provision.json")
SHORT_ID=$(jq -r '.users[0].short_id' "$CONF_DIR/provision.json")
NO_SNI=$(jq -r '.no_sni // 0' "$CONF_DIR/provision.json")
for v in SERVER_IP PORT_XHTTP SNI XHTTP_PATH UUID PUBLIC_KEY SHORT_ID; do
  [[ -n "${!v}" && "${!v}" != "null" ]] || die "в provision.json пустое поле $v"
done
# noSNI-режим: ClientHello без SNI вообще (serverName = ""), HTTP host остаётся
REALITY_SERVER_NAME="$SNI"
[[ "$NO_SNI" == "1" ]] && REALITY_SERVER_NAME=""
good "сервер=$SERVER_IP:$PORT_XHTTP  sni=$SNI  path=$XHTTP_PATH  noSNI=$NO_SNI"

# ---------------------------- xray -------------------------------------------
step "Установка Xray-core (последний релиз)"
XRAY_VER=""
[[ -x "$XRAY_BIN" ]] && XRAY_VER=$("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}' || true)
# XHTTP-транспорт требует свежий xray; устаревший локальный бинарник — причина
# ошибки "Unknown transport 'xhttp' detected", поэтому обновляем принудительно
if [[ -z "$XRAY_VER" || "$(printf '%s\n' "26.3.27" "$XRAY_VER" | sort -V | head -1)" != "26.3.27" ]]; then
  [[ -n "$XRAY_VER" ]] && info "найден устаревший xray $XRAY_VER — обновляю (XHTTP требует свежую версию)"
  command -v curl >/dev/null || apt-get install -y -qq curl >/dev/null 2>&1 || die "установите curl"
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install || true
  # штатный юнит xray не нужен (у нас свой stealth-xray), выключаем
  systemctl disable --now xray >/dev/null 2>&1 || true
  XRAY_VER=$("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}' || true)
fi
[[ "$(printf '%s\n' "26.3.27" "$XRAY_VER" | sort -V | head -1)" == "26.3.27" ]] \
  || die "xray на клиенте $XRAY_VER < 26.3.27: транспорт XHTTP не поддерживается. Обновите вручную: bash -c \"\$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)\" @ install"
good "xray $XRAY_VER"

# ---------------------------- tun2socks --------------------------------------
step "Установка tun2socks"
if [[ ! -x "$TUN2SOCKS_BIN" ]]; then
  URL=$(curl -fsSL https://api.github.com/repos/xjasonlyu/tun2socks/releases/latest \
        | jq -r '.assets[] | select(.name == "tun2socks-linux-amd64.gz") | .browser_download_url')
  [[ -n "$URL" ]] || die "не удалось найти релиз tun2socks-linux-amd64.gz на GitHub"
  info "загрузка $URL"
  curl -fsSL "$URL" -o /tmp/tun2socks.gz
  gunzip -f /tmp/tun2socks.gz && mv /tmp/tun2socks "$TUN2SOCKS_BIN" && chmod +x "$TUN2SOCKS_BIN"
fi
good "$($TUN2SOCKS_BIN -version 2>/dev/null | head -1 || echo 'tun2socks установлен')"

# ---------------------------- конфиги ----------------------------------------
step "Рендер конфигураций"
# tr -d '\r' — защита от CRLF, если файлы принесли с Windows; рендер атомарен
if ! tr -d '\r' < "$SCRIPT_DIR/xray-client.json.tmpl" | sed \
    -e "s|__SERVER_IP__|${SERVER_IP}|g" \
    -e "s|__XHTTP_PORT__|${PORT_XHTTP}|g" \
    -e "s|__UUID__|${UUID}|g" \
    -e "s|__SNI__|${SNI}|g" \
    -e "s|__REALITY_SERVER_NAME__|${REALITY_SERVER_NAME}|g" \
    -e "s|__FINGERPRINT__|${FINGERPRINT}|g" \
    -e "s|__PUBLIC_KEY__|${PUBLIC_KEY}|g" \
    -e "s|__SHORT_ID__|${SHORT_ID}|g" \
    -e "s|__XHTTP_PATH__|${XHTTP_PATH}|g" \
    > "$CONF_DIR/xray.json.tmp"; then
  rm -f "$CONF_DIR/xray.json.tmp"
  die "рендер конфига не удался — проверьте наличие ${SCRIPT_DIR}/xray-client.json.tmpl"
fi
mv "$CONF_DIR/xray.json.tmp" "$CONF_DIR/xray.json"

tr -d '\r' < "$SCRIPT_DIR/tun2socks.conf" | sed -e "s|__SERVER_IP__|${SERVER_IP}|" > "$CONF_DIR/tun2socks.conf"

tr -d '\r' < "$SCRIPT_DIR/routes.sh" > "$LIB_DIR/routes.sh"; chmod 750 "$LIB_DIR/routes.sh"
tr -d '\r' < "$SCRIPT_DIR/stealth-xray.service" > /etc/systemd/system/stealth-xray.service
tr -d '\r' < "$SCRIPT_DIR/stealth-vpn.service"  > /etc/systemd/system/stealth-vpn.service

if "$XRAY_BIN" run -test -c "$CONF_DIR/xray.json" >/dev/null 2>&1 || "$XRAY_BIN" -test -c "$CONF_DIR/xray.json" >/dev/null 2>&1; then
  good "xray.json валиден (fingerprint=$FINGERPRINT)"
else
  "$XRAY_BIN" run -test -c "$CONF_DIR/xray.json" || true
  die "конфиг невалиден"
fi

# ---------------------------- запуск -----------------------------------------
step "Запуск сервисов"
systemctl daemon-reload
systemctl enable stealth-xray stealth-vpn >/dev/null 2>&1
systemctl restart stealth-xray
sleep 1
systemctl is-active stealth-xray >/dev/null || { journalctl -u stealth-xray -n 20 --no-pager; die "stealth-xray не стартовал"; }
systemctl restart stealth-vpn
sleep 2
systemctl is-active stealth-vpn >/dev/null || { journalctl -u stealth-vpn -n 20 --no-pager; die "stealth-vpn не стартовал"; }
ip link show tun0 >/dev/null 2>&1 && good "tun0 поднят (MTU $(cat /sys/class/net/tun0/mtu 2>/dev/null || echo '?'))"

echo
echo "${BOLD}======================================================================${RESET}"
good "Клиент запущен: весь трафик — через ${SERVER_IP} (XHTTP+REALITY, fp=${FINGERPRINT})"
echo "  Управление:  systemctl stop|start|restart stealth-vpn"
echo "  DNS:         $(grep -m1 nameserver /etc/resolv.conf)  (вернётся своим при остановке)"
echo "  Проверка:    ../../test/verify-client.sh"
echo "  При проблемах: journalctl -u stealth-xray -u stealth-vpn -e"
echo "${BOLD}======================================================================${RESET}"
