#!/usr/bin/env bash
# verify-client.sh — проверка клиента stealth-vpn (запускать на клиенте).
# Проверяет: сервисы, tun0, правила маршрутизации, DNS, внешний IP, утечки.
set -uo pipefail

BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; RESET=$'\033[0m'
ok()   { echo "  ${GREEN}[OK]${RESET}  $*"; }
warn() { echo "  ${YELLOW}[WARN]${RESET} $*"; }
bad()  { echo "  ${RED}[FAIL]${RESET} $*"; ((FAILS++)); }
FAILS=0

PROVISION="/etc/stealth-vpn/provision.json"
SERVER_IP=$(jq -r '.server_ip // empty' "$PROVISION" 2>/dev/null || echo "")

echo "${BOLD}Проверка клиента stealth-vpn${RESET}"

# --- 1. сервисы ---------------------------------------------------------------
for s in stealth-xray stealth-vpn; do
  systemctl is-active "$s" >/dev/null 2>&1 && ok "сервис $s активен" || bad "сервис $s не активен"
done

# --- 2. tun0 -------------------------------------------------------------------
if ip link show tun0 >/dev/null 2>&1; then
  ok "tun0 поднят (MTU $(cat /sys/class/net/tun0/mtu 2>/dev/null || echo '?'))"
else
  bad "tun0 отсутствует"
fi

# --- 3. маршрутизация ----------------------------------------------------------
RULES=$(ip rule show 2>/dev/null || true)
echo "$RULES" | grep -qi 'fwmark 0xca6c' && ok "правило fwmark (сокеты xray) на месте" || warn "нет fwmark-правила — проверьте routes.sh (pref 90)"
[[ -n "$SERVER_IP" ]] && { echo "$RULES" | grep -q "to $SERVER_IP" && ok "исключение для $SERVER_IP на месте" || warn "нет исключения для IP сервера"; }
echo "$RULES" | grep -q 'lookup 51820' && ok "правило таблицы 51820 на месте" || bad "таблица 51820 не подключена"
RT=$(ip route show table 51820 2>/dev/null || true)
echo "$RT" | grep -q 'default dev tun0' && ok "default -> tun0" || bad "в таблице 51820 нет default через tun0"

# --- 4. DNS ----------------------------------------------------------------------
DNS=$(grep -m1 '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}')
case "$DNS" in
  1.1.1.1|8.8.8.8|9.9.9.9) ok "системный DNS: $DNS (через туннель, без ISP-резолверов)" ;;
  127.0.0.53) warn "resolv.conf указывает на systemd-resolved (127.0.0.53) — убедитесь, что его апстримы не ISP-DNS, иначе возможно отравление ответов" ;;
  *) warn "системный DNS: ${DNS:-?} — если это резолвер провайдера, иностранные домены могут отравляться" ;;
esac

# --- 5. внешний IP -----------------------------------------------------------------
EXT_IP=$(curl -fsS --max-time 12 https://api.ipify.org 2>/dev/null || echo "")
if [[ -n "$EXT_IP" ]]; then
  if [[ "$EXT_IP" == "$SERVER_IP" ]]; then
    ok "внешний IP: $EXT_IP (= IP сервера — весь HTTPS-трафик идёт через туннель)"
  else
    bad "внешний IP: $EXT_IP, а сервер: ${SERVER_IP:-?} — трафик идёт мимо туннеля"
  fi
else
  warn "не удалось узнать внешний IP (нет сети до api.ipify.org?)"
fi

# --- 6. DNS-путь (каким адресом нас видит резолвер) ---------------------------------
if command -v nslookup >/dev/null 2>&1; then
  DIG_IP=$(nslookup -timeout=8 myip.opendns.com resolver1.opendns.com 2>/dev/null | awk '/^Address/ && !/#53/ {print $2; exit}' || true)
  if [[ -n "$DIG_IP" && -n "$SERVER_IP" ]]; then
    [[ "$DIG_IP" == "$SERVER_IP" ]] && ok "DNS-запросы выходят через туннель (резолвер видит $DIG_IP)" \
                                    || warn "резолвер видит $DIG_IP (не сервер) — DNS идёт мимо туннеля"
  fi
fi

# --- 7. утечки мимо туннеля ----------------------------------------------------------
echo "  Исходящие соединения с физического интерфейса (ожидаемы: TLS к ${SERVER_IP:-IP-сервера}:443 и прямые RU-соединения xray):"
ss -tunp state established 2>/dev/null \
  | awk 'NR>1 && $4 !~ /^127\.|^198\.18\./ && $5 !~ /^127\.|^192\.168\.|^10\.|^172\.(1[6-9]|2[0-9]|3[01])\.|^fe80/ {print "    " $5 " " $6}' \
  | sort -u | head -15 || true

echo
if (( FAILS > 0 )); then
  echo "${RED}Итог: есть проблемы (${FAILS}). Диагностика: client/routing-rules.md${RESET}"
  exit 1
else
  echo "${GREEN}Итог: клиент работает штатно. Полный тест — test/LTE-CHECKLIST.md${RESET}"
  exit 0
fi
