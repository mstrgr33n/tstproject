#!/usr/bin/env bash
# camouflage-check.sh — валидация сайта-цели для REALITY.
#
# Сайт-цель обязан:
#   - поддерживать TLS 1.3 и ALPN h2 (REALITY пробрасывает на него handshake);
#   - быть доступным (не 5xx);
#   - находиться не в РФ и не в российском ДЦ (иначе DPI видит «TLS к себе же» и цель может пропасть);
#   - в идеале — в том же ДЦ/ASN, что и VPS (быстрый проброс handshake).
#
# Использование:
#   ./camouflage-check.sh www.example.com          # базовая проверка
#   ./camouflage-check.sh --rtt www.example.com    # + замер RTT до цели (запускать С VPS)
#   ./camouflage-check.sh --nosni www.example.com  # + проверка, что цель отвечает без SNI
#                                                   # (нужно для режима noSNI — см. threat-model.md)
#   ./camouflage-check.sh --list                   # список рекомендуемых кандидатов
set -euo pipefail

BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; RESET=$'\033[0m'
ok()   { echo "  ${GREEN}[OK]${RESET}  $*"; }
warn() { echo "  ${YELLOW}[WARN]${RESET} $*"; WARNINGS=$((WARNINGS + 1)); }
fail() { echo "  ${RED}[FAIL]${RESET} $*"; FAILURES=$((FAILURES + 1)); }
WARNINGS=0; FAILURES=0

RTT=0; NOSNI=0; TARGET=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rtt)    RTT=1; shift ;;
    --nosni)  NOSNI=1; shift ;;
    --list)
      cat <<'EOF'
Кандидаты по умолчанию (проверяйте перед использованием: TLS1.3 + h2 + не заблокирован в РФ):
  www.microsoft.com        (Akamai, глобально)
  www.apple.com            (Akamai/собственное, глобально)
  www.samsung.com
  www.hp.com
  www.canon.com
  www.nikon.com
  www.yamaha.com
  addons.mozilla.org
  www.speedtest.net
Правила выбора:
  1. Лучший вариант — крупный сайт, размещённый У ТОГО ЖЕ хостера / в том же ДЦ, что и ваш VPS
     (посмотрите список клиентов вашего хостера, выберите «соседа»).
  2. Сайт не должен быть заблокирован в РФ (иначе DPI резолвит его в заглушку, а цель станет
     недостижимой с клиента — REALITY это переживёт, но смысл маскировки теряется).
  3. Не используйте российские сайты/сети и сайты, отдающие редирект на РФ-версию по IP.
  4. Не используйте сайты, к которым ходит «весь мир» через один CDN-домен с общим сертификатом
     на тысячу клиентов (Cloudflare front-домены) — при сканах они выдают чужой контент.
EOF
      exit 0 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) TARGET="$1"; shift ;;
  esac
done

[[ -n "$TARGET" ]] || { echo "Укажите сайт-цель: ./camouflage-check.sh [--rtt] [--nosni] <host>"; exit 2; }
TARGET="${TARGET#https://}"; TARGET="${TARGET%%/*}"; TARGET="${TARGET%%:*}"

echo "${BOLD}Проверка сайта-цели: ${TARGET}${RESET}"

# --- 1. Резолв ---------------------------------------------------------------
if command -v getent >/dev/null 2>&1; then
  IP=$(getent ahostsv4 "$TARGET" | awk '{print $1; exit}' || true)
else
  IP=$(python3 -c "import socket;print(socket.gethostbyname('$TARGET'))" 2>/dev/null || true)
fi
if [[ -n "${IP:-}" ]]; then
  ok "резолвится: $TARGET -> $IP"
else
  fail "не резолвится"; echo "Итог: цель непригодна."; exit 1
fi

# --- 2. TLS 1.3 + ALPN h2 ---------------------------------------------------
# stderr openssl тоже попадает в вывод: тогда различаем реальные причины отказа
# (старый openssl / connection refused / недоступность) вместо безликого FAIL
HANDSHAKE=$(echo | timeout 15 openssl s_client -connect "${IP}:443" -servername "$TARGET" -tls1_3 -alpn h2 2>&1 || true)

# форматы вывода differ между версиями openssl: "Protocol  : TLSv1.3",
# "Protocol version: TLSv1.3" (brief), "New, TLSv1.3, Cipher is ..."
tls13_ok() {
  echo "$HANDSHAKE" | grep -qE 'Protocol( version)? *: *TLSv1\.3' \
    || echo "$HANDSHAKE" | grep -q 'New, TLSv1.3'
}

if echo "$HANDSHAKE" | grep -q 'unknown option'; then
  fail "openssl на ЭТОМ сервере слишком стар (нет опции -tls1_3; версия: $(openssl version 2>/dev/null || echo '?')) — обновите openssl/ОС"
elif echo "$HANDSHAKE" | grep -qE 'Connection refused|errno=111|Connection reset'; then
  fail "цель отказывает/сбрасывает соединение с этого сервера — выберите другую (camouflage-check.sh --list)"
elif echo "$HANDSHAKE" | grep -qE 'timeout|timed out'; then
  fail "таймаут соединения: цель недоступна с этого VPS (фильтр исходящего трафика?) — попробуйте другую цель"
elif tls13_ok; then
  ok "TLS 1.3 поддерживается"
else
  fail "handshake не удался или TLS 1.3 не согласован. Полный вывод для диагностики:"
  echo "$HANDSHAKE" | grep -vE '^\s*$' | head -8 | sed 's/^/      /'
fi
if echo "$HANDSHAKE" | grep -q 'ALPN protocol *: *h2'; then
  ok "ALPN h2 согласован"
else
  fail "ALPN h2 НЕ согласован (XHTTP требует H2)"
fi
ISSUER=$(echo "$HANDSHAKE" | grep -m1 'i:' | sed 's/^ *i://')
[[ -n "$ISSUER" ]] && ok "сертификат:$(echo "$ISSUER" | cut -c1-70)"

# --- 3. HTTP доступность (информационная: REALITY нужен только TLS-handshake) --
# -4 + UA браузера: без них curl на части VPS даёт ложные сбои (битый IPv6,
# CDN режет дефолтный UA curl). Реальная ошибка curl показывается, а сам
# неуспех HTTP-проверки НЕ бракует цель: требования REALITY — TLS 1.3 + h2 выше.
CURL_ERR_FILE=$(mktemp)
HTTP_CODE=$(curl -4 -s -o /dev/null -w '%{http_code}' --max-time 10 \
            -A "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36" \
            "https://${TARGET}/" 2>"$CURL_ERR_FILE" || true)
ERRLINE=$(head -n1 "$CURL_ERR_FILE"); rm -f "$CURL_ERR_FILE"
[[ "$HTTP_CODE" =~ ^[0-9]{3}$ ]] || HTTP_CODE="000"
if [[ "$HTTP_CODE" =~ ^[1-4] ]]; then
  ok "HTTP отвечает: $HTTP_CODE"
elif echo "$ERRLINE" | grep -qi 'certificate\|ssl'; then
  warn "curl не доверяет сертификату цели — локальная проблема CA на этом VPS:"
  warn "  ${ERRLINE}"
  warn "  лечение: apt-get install -y ca-certificates. Для REALITY некритично."
elif [[ -n "$ERRLINE" ]]; then
  warn "HTTP-проверка не прошла (локальная причина/сеть): ${ERRLINE}"
  warn "  для REALITY некритично: TLS 1.3 + h2 подтверждены выше"
else
  warn "HTTP недоступен (код $HTTP_CODE); TLS-требования REALITY выполнены — цель пригодна"
fi

# --- 4. Не РФ-хостинг --------------------------------------------------------
COUNTRY=$(curl -s --max-time 5 "https://ipinfo.io/${IP}/country" || true)
case "$COUNTRY" in
  RU) fail "цель размещена в РФ — не подходит (DPI увидит TLS к российской подсети)" ;;
  ??) ok "страна хостинга цели: $COUNTRY" ;;
  *)  warn "не удалось определить страну цели (${COUNTRY:-пусто}) — проверьте вручную" ;;
esac

# --- 5. Без SNI (опция) ------------------------------------------------------
if [[ "$NOSNI" == 1 ]]; then
  NO_SNI_HS=$(echo | timeout 15 openssl s_client -connect "${IP}:443" -tls1_3 -alpn h2 2>&1 || true)
  if echo "$NO_SNI_HS" | grep -qE 'Protocol( version)? *: *TLSv1\.3|New, TLSv1.3'; then
    ok "цель отвечает БЕЗ SNI — режим noSNI доступен (обходит все проверки ClientHello)"
  else
    fail "цель не отвечает без SNI — режим noSNI недоступен"
  fi
fi

# --- 6. RTT (запускать с VPS) ------------------------------------------------
if [[ "$RTT" == 1 ]]; then
  T=$(curl -s -o /dev/null -w '%{time_connect}' --max-time 10 "https://${TARGET}/" || echo -1)
  MS=$(awk -v t="$T" 'BEGIN{printf "%.1f", t*1000}')
  if awk -v m="$MS" 'BEGIN{exit !(m >= 0)}' && awk -v m="$MS" 'BEGIN{exit !(m<20)}'; then
    ok "RTT до цели: ${MS} мс (отлично, handshake-проброс будет незаметен)"
  elif awk -v m="$MS" 'BEGIN{exit !(m >= 0)}' && awk -v m="$MS" 'BEGIN{exit !(m<60)}'; then
    warn "RTT до цели: ${MS} мс (терпимо; лучше цель в том же ДЦ, что и VPS)"
  else
    warn "RTT до цели: ${MS} мс (высокий — каждая сессия будет стартовать с лишней задержкой)"
  fi
fi

echo
if (( FAILURES > 0 )); then
  echo "${RED}Итог: цель НЕПРИГОДНА (${FAILURES} ошибок).${RESET} Выберите другую (см. --list)."
  exit 1
elif (( WARNINGS > 0 )); then
  echo "${YELLOW}Итог: цель пригодна с оговорками (${WARNINGS} предупреждений).${RESET}"
  exit 0
else
  echo "${GREEN}Итог: цель пригодна.${RESET}"
  exit 0
fi
