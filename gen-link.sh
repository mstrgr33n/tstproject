#!/usr/bin/env bash
# gen-link.sh — генерация vless://-ссылок для мобильных клиентов и резервного профиля.
#
# Использование (запускать там, где доступен provision.json с сервера):
#   ./gen-link.sh                          # профиль linux (fp=firefox)
#   ./gen-link.sh --profile android        # для v2rayNG/Husi/HAPP (fp=okhttp)
#   ./gen-link.sh --profile vision         # резервный транспорт VLESS+Vision
#   ./gen-link.sh --profile podkop         # для OpenWrt/Podkop (LuCI, ядро sing-box)
#   ./gen-link.sh --email laptop-work      # ссылка для конкретного пользователя (manage-users.sh)
#   ./gen-link.sh --server 203.0.113.9     # подставить relay-адрес (docs/hosting.md)
set -euo pipefail

BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'
die() { echo "ОШИБКА: $*" >&2; exit 1; }

PROFILE="linux"; EMAIL=""; SERVER_OVERRIDE=""; PROVISION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)   PROFILE="$2"; shift 2 ;;
    --email)     EMAIL="$2"; shift 2 ;;
    --server)    SERVER_OVERRIDE="$2"; shift 2 ;;
    --provision) PROVISION="$2"; shift 2 ;;
    -h|--help)   sed -n '2,11p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
done
case "$PROFILE" in linux|android|vision|podkop) ;; *) die "профиль: linux|android|vision|podkop" ;; esac

# ищем provision.json (сервер после install-server.sh, клиент после install-client.sh
# или копия рядом с репозиторием)
SEARCH_PATHS=("./provision.json" "./server/provision.json" "./client/provision.json" \
              "/etc/xray/provision.json" "/etc/stealth-vpn/provision.json")
if [[ -z "$PROVISION" ]]; then
  for c in "${SEARCH_PATHS[@]}"; do
    if [[ -f "$c" ]]; then
      if [[ -r "$c" ]]; then
        PROVISION="$c"; break
      fi
      die "найден $c, но нет прав на чтение (файл принадлежит root) — запустите с sudo,
  либо скопируйте под своим пользователем: sudo cat $c > ./provision.json"
    fi
  done
fi
[[ -n "$PROVISION" ]] || die "provision.json не найден.

Он создаётся только на сервере установкой server/install-server.sh (путь там: /etc/xray/provision.json).
Варианты:
  1) запустите gen-link.sh НА СЕРВЕРЕ: sudo ./gen-link.sh --profile android
  2) или скопируйте файл с сервера и повторите:
       scp root@<IP_СЕРВЕРА>:/etc/xray/provision.json .
       ./gen-link.sh --profile android
  3) или укажите путь явно: --provision /путь/к/provision.json
Искал в: ${SEARCH_PATHS[*]}"
command -v jq >/dev/null || die "нужен jq"

USER_JSON=$(jq -c --arg e "${EMAIL:-__first__}" \
  'if $e == "__first__" then .users[0] else (.users[] | select(.email == $e)) end' "$PROVISION")
[[ "$USER_JSON" != "null" && -n "$USER_JSON" ]] || die "пользователь '$EMAIL' не найден в provision.json"
UUID=$(jq -r '.uuid' <<<"$USER_JSON")
SHORT_ID=$(jq -r '.short_id' <<<"$USER_JSON")

SERVER_IP=${SERVER_OVERRIDE:-$(jq -r '.server_ip' "$PROVISION")}
PORT_XHTTP=$(jq -r '.xhttp_port' "$PROVISION")
PORT_VISION=$(jq -r '.vision_port' "$PROVISION")
SNI=$(jq -r '.sni' "$PROVISION")
PATH_=$(jq -r '.xhttp_path' "$PROVISION")
PBK=$(jq -r '.public_key' "$PROVISION")
NO_SNI=$(jq -r '.no_sni // 0' "$PROVISION")

SNI_PARAM="$SNI"
[[ "$NO_SNI" == "1" && "$PROFILE" == "linux" ]] && SNI_PARAM=""

case "$PROFILE" in
  android)
    # okhttp — непомеченный фингерпринт, естественный для Android (см. docs/android.md)
    LINK="vless://${UUID}@${SERVER_IP}:${PORT_XHTTP}?encryption=none&security=reality&sni=${SNI}&fp=okhttp&pbk=${PBK}&sid=${SHORT_ID}&type=xhttp&host=${SNI}&path=${PATH_}#stealth-android"
    NOTE="Импорт: v2rayNG / Husi / HAPP -> добавить из буфера. Mux выключить, Fragment выключить." ;;
  linux)
    LINK="vless://${UUID}@${SERVER_IP}:${PORT_XHTTP}?encryption=none&security=reality&sni=${SNI_PARAM}&fp=firefox&pbk=${PBK}&sid=${SHORT_ID}&type=xhttp&host=${SNI}&path=${PATH_}#stealth-linux"
    NOTE="Для Linux используйте полноценный клиент: client/install-client.sh (TUN). Ссылка — для GUI-клиентов." ;;
  vision)
    LINK="vless://${UUID}@${SERVER_IP}:${PORT_VISION}?encryption=none&security=reality&sni=${SNI}&fp=firefox&pbk=${PBK}&sid=${SHORT_ID}&type=tcp&flow=xtls-rprx-vision&headerType=none#stealth-vision"
    NOTE="РЕЗЕРВНЫЙ транспорт (если XHTTP начали фильтровать): VLESS+Vision, порт ${PORT_VISION}." ;;
  podkop)
    # Podkop (OpenWrt, ядро sing-box) понимает tcp+vision+REALITY; XHTTP — нет.
    # См. docs/openwrt-podkop.md
    LINK="vless://${UUID}@${SERVER_IP}:${PORT_VISION}?encryption=none&security=reality&sni=${SNI}&fp=firefox&pbk=${PBK}&sid=${SHORT_ID}&type=tcp&flow=xtls-rprx-vision&headerType=none#podkop-openwrt"
    NOTE="Для OpenWrt/Podkop: вставить в LuCI -> Podkop (поле ссылки). Включите обход российских
  сегментов и DNS по инструкции docs/openwrt-podkop.md. Порт сервера: ${PORT_VISION}." ;;
esac

echo
echo "${BOLD}Профиль: $PROFILE${RESET}"
echo "$LINK"
echo
if [[ "$NO_SNI" == "1" && "$PROFILE" == "android" ]]; then
  echo "${YELLOW}ВНИМАНИЕ: сервер в режиме noSNI — ссылка выше с SNI продолжит работать${RESET}"
  echo "${YELLOW}(serverNames допускает оба варианта), но максимальная скрытность — на linux-профиле.${RESET}"
fi
echo "$NOTE"
