#!/usr/bin/env bash
# vision-ab-test.sh — A/B-тест резервного Vision-инbound (порт 8443) ядром Xray.
# Отделяет «сервер сломан» от «несовместимость клиента» (напр., sing-box/Podkop:
# если этот тест проходит, а Podkop нет — проблема в REALITY-диалекте клиента).
#
# Использование:
#   sudo ./vision-ab-test.sh                          # gen + локальный тест (если есть xray)
#   sudo ./vision-ab-test.sh --gen-only               # только сгенерировать /tmp/vtest.json
#   sudo ./vision-ab-test.sh --provision /путь/к/provision.json
#
# Сценарий «клиент — роутер OpenWrt»:
#   1) на СЕРВЕРЕ:  sudo ./vision-ab-test.sh --gen-only
#   2)              scp /tmp/vtest.json root@РОУТЕР:/tmp/
#   3) на РОУТЕРЕ:  xray run -c /tmp/vtest.json >/tmp/vtest.log 2>&1 &
#                   sleep 2
#                   curl -s --socks5-hostname 127.0.0.1:18080 https://api.ipify.org
#                   kill %1
set -euo pipefail

GEN_ONLY=0; PROVISION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --gen-only)  GEN_ONLY=1; shift ;;
    --provision) PROVISION="$2"; shift 2 ;;
    -h|--help)   sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$PROVISION" ]]; then
  for c in "./provision.json" "/etc/xray/provision.json" "/etc/stealth-vpn/provision.json"; do
    [[ -r "$c" ]] && PROVISION="$c" && break
  done
fi
[[ -n "${PROVISION:-}" ]] || { echo "provision.json не найден/нет прав — укажите --provision (запуск через sudo)" >&2; exit 1; }
command -v jq >/dev/null || { echo "нужен jq" >&2; exit 1; }

IP=$(jq -r '.server_ip'      "$PROVISION")
PORT=$(jq -r '.vision_port'  "$PROVISION")
SNI=$(jq -r '.sni'           "$PROVISION")
UUID=$(jq -r '.users[0].uuid' "$PROVISION")
PBK=$(jq -r '.public_key'    "$PROVISION")
SID=$(jq -r '.users[0].short_id' "$PROVISION")
for v in IP PORT SNI UUID PBK SID; do
  [[ -n "${!v}" && "${!v}" != "null" ]] || { echo "в $PROVISION пустое поле $v" >&2; exit 1; }
done

cat > /tmp/vtest.json <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {"listen": "127.0.0.1", "port": 18080, "protocol": "socks", "settings": {"udp": false}},
    {"listen": "127.0.0.1", "port": 18081, "protocol": "http", "settings": {}}
  ],
  "outbounds": [{
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${IP}", "port": ${PORT},
      "users": [{"id": "${UUID}", "encryption": "none", "flow": "xtls-rprx-vision"}]}]},
    "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
      "serverName": "${SNI}", "fingerprint": "firefox",
      "password": "${PBK}", "shortId": "${SID}"}}
  }]
}
EOF
chmod 600 /tmp/vtest.json
echo "Конфиг записан: /tmp/vtest.json (server=${IP}:${PORT} sni=${SNI})"

if [[ $GEN_ONLY == 1 ]] || ! command -v xray >/dev/null 2>&1; then
  echo "Дальше на целевой машине (где есть xray):"
  echo "  xray run -c /tmp/vtest.json >/tmp/vtest.log 2>&1 &"
  echo "  sleep 2"
  echo "  curl -v -x http://127.0.0.1:18081 --max-time 15 https://api.ipify.org   # http-прокси: понимает любой curl"
  echo "  curl -v --socks5-hostname 127.0.0.1:18080 --max-time 15 https://api.ipify.org  # вариант через socks"
  echo "  kill %1"
  exit 0
fi

echo "Локальный тест..."
xray run -c /tmp/vtest.json >/tmp/vtest.log 2>&1 &
XPID=$!
sleep 2
if OUT=$(curl -s --max-time 10 -x http://127.0.0.1:18081 https://api.ipify.org); then
  echo "УСПЕХ: внешний IP через туннель = ${OUT} (= ${IP}? тогда Vision-инbound исправен)"
else
  echo "ПРОВАЛ: туннель не поднялся; последние строки лога:"
  tail -5 /tmp/vtest.log
fi
kill "$XPID" 2>/dev/null || true
