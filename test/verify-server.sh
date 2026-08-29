#!/usr/bin/env bash
# verify-server.sh — проверка сервера «глазами DPI» (запускать НЕ с сервера,
# а с любой внешней машины, лучше из РФ-сети, которую вы обходите).
#
#   ./verify-server.sh SERVER_IP
#   ./verify-server.sh SERVER_IP --provision provision.json   # знает sni/порты
#
# Проверяет, что посторонний наблюдатель видит НЕ VPN, а «настоящий сайт»:
#   1. TLS-проба с SNI цели -> настоящий сертификат цели (не самоподписанный)
#   2. HTTP-проба без авторизации -> реальный контент сайта-цели (active probing)
#   3. Открытые порты -> только ожидаемые
set -euo pipefail

BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; RESET=$'\033[0m'
ok()   { echo "  ${GREEN}[OK]${RESET}  $*"; }
warn() { echo "  ${YELLOW}[WARN]${RESET} $*"; }
bad()  { echo "  ${RED}[FAIL]${RESET} $*"; FAILS=$((FAILS + 1)); }
FAILS=0

SERVER=""; PROVISION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --provision) PROVISION="$2"; shift 2 ;;
    -h|--help)   sed -n '2,11p' "$0"; exit 0 ;;
    *) SERVER="$1"; shift ;;
  esac
done
[[ -n "$SERVER" ]] || { echo "укажите IP сервера: ./verify-server.sh SERVER_IP"; exit 2; }

SNI=""; PORT=443; VPORT=8443
if [[ -n "$PROVISION" && -f "$PROVISION" ]]; then
  command -v jq >/dev/null || { echo "нужен jq"; exit 2; }
  SNI=$(jq -r '.sni // empty' "$PROVISION")
  PORT=$(jq -r '.xhttp_port // 443' "$PROVISION")
  VPORT=$(jq -r '.vision_port // 8443' "$PROVISION")
fi
if [[ -z "$SNI" ]]; then
  read -r -e -p "SNI сайта-цели (например www.microsoft.com): " SNI
fi

echo "${BOLD}Проверка сервера $SERVER (цель маскировки: $SNI)${RESET}"

# --- 1. TLS-проба: сертификат должен быть НАСТОЯЩИМ сертификатом цели ---------
HS=$(echo | timeout 15 openssl s_client -connect "${SERVER}:${PORT}" -servername "$SNI" -tls1_3 -alpn h2 2>/dev/null || true)
SUBJ=$(echo "$HS" | grep -m1 'subject=' | sed 's/^ *subject=//')
ISSUER=$(echo "$HS" | grep -m1 'issuer *=' | sed 's/^ *issuer *=//')
if echo "$HS" | grep -q 'Protocol *: TLSv1.3'; then
  ok "TLS 1.3 handshake прошёл (ServerHello получен — сервер не в заморозке DPI)"
else
  bad "TLS handshake не завершился (возможна фильтрация IP/подсети или SNI)"
fi
# сертификат цели напрямую, для сравнения
REF=$(echo | timeout 15 openssl s_client -connect "${SNI}:443" -servername "$SNI" 2>/dev/null | grep -m1 'subject=' | sed 's/^ *subject=//') || true
if [[ -n "$SUBJ" ]]; then
  if [[ -n "$REF" && "$SUBJ" == "$REF" ]]; then
    ok "сервер отдал НАСТОЯЩИЙ сертификат цели: $SUBJ"
    [[ -n "$ISSUER" ]] && ok "издатель: $ISSUER"
  else
    warn "сертификат: $SUBJ (напрямую у цели: ${REF:-?}); убедитесь, что это сертификат цели, а не ваш"
  fi
else
  bad "сертификат не получен"
fi

# --- 2. Active probing: без авторизации сервер обязан отдать контент цели -----
CODE_VIA=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 15 --resolve "${SNI}:${PORT}:${SERVER}" "https://${SNI}/" || echo 000)
CODE_REF=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://${SNI}/" || echo 000)
if [[ "${CODE_VIA:0:1}" =~ [1-4] ]]; then
  ok "активная проба (HTTP без авторизации) получила ответ: $CODE_VIA (сайт цели напрямую: $CODE_REF)"
  [[ "$CODE_VIA" != "$CODE_REF" ]] && warn "коды отличаются ($CODE_VIA vs $CODE_REF) — возможно, цель отдаёт вариативные ответы; сравните содержимое вручную"
else
  bad "проба не получила HTTP-ответ ($CODE_VIA) — проверьте, слушает ли xray порт $PORT"
fi

# --- 3. Порты: наружу торчать должны только ожидаемые -------------------------
echo "  Открытые порты (ожидаемы: ${PORT}, ${VPORT}, ssh):"
for p in 22 80 443 8443 2053 2083 8888 3306 5432 8080 9000; do
  if timeout 3 bash -c "exec 3<>/dev/tcp/${SERVER}/${p}" 2>/dev/null; then
    case "$p" in
      "$PORT"|"$VPORT") ok "  $p/tcp открыт (ожидаем)" ;;
      22)               ok "  22/tcp (ssh) открыт" ;;
      *)                warn "  $p/tcp ОТКРЫТ — не ожидается, закройте (ufw deny $p)" ;;
    esac
  fi
done

echo
if (( FAILS > 0 )); then
  echo "${RED}Итог: есть проблемы (${FAILS}).${RESET} Разбор: docs/mobile-networks.md «Симптомы»"
  exit 1
else
  echo "${GREEN}Итог: со стороны наблюдатель видит обычный сайт $SNI, не VPN.${RESET}"
  exit 0
fi
