#!/usr/bin/env bash
# check-consistency.sh — сверка ключей между конфигом xray-сервера и provision.json.
# Запуск на СЕРВЕРЕ: sudo bash test/check-consistency.sh
#
# Диагностирует рассинхрон после частично упавших прогонов install-server.sh:
# если конфиг и provision писались разными запусками — все клиенты, настроенные
# по provision (ссылки gen-link.sh, клиентские конфиги), получают
# "REALITY: invalid connection" / EOF, хотя сервер формально работает.
set -uo pipefail

CFG="/usr/local/etc/xray/config.json"
PROV="/etc/xray/provision.json"
XRAY=$(command -v xray || echo /usr/local/bin/xray)
GREEN=$'\033[32m'; RED=$'\033[31m'; RESET=$'\033[0m'

[[ $EUID -eq 0 ]] || { echo "запустите через sudo (файлы доступны root)"; exit 1; }
[[ -f "$CFG" && -f "$PROV" ]] || { echo "нет $CFG или $PROV — сервер не установлен"; exit 1; }
command -v jq >/dev/null || { echo "нужен jq"; exit 1; }

MATCH=0; MISMATCH=0
verdict() { # $1=ok(0)/fail(1), $2=ok-текст, $3=fail-текст
  if [[ "$1" == "0" ]]; then
    echo "  ${GREEN}СОВПАДАЕТ${RESET} — $2"; MATCH=$((MATCH + 1))
  else
    echo "  ${RED}!! РАСХОЖДЕНИЕ !!${RESET} — $3"; MISMATCH=$((MISMATCH + 1))
  fi
  return 0
}

for TAG in xhttp-in vision-in; do
  echo "== инbound: $TAG =="

  CU=$(jq -r ".inbounds[] | select(.tag==\"$TAG\") | .settings.clients[0].id" "$CFG")
  PU=$(jq -r '.users[0].uuid' "$PROV")
  if [[ "$CU" == "$PU" ]]; then verdict 0 "uuid"; else verdict 1 "uuid: конфиг=$CU provision=$PU"; fi

  PRIV=$(jq -r ".inbounds[] | select(.tag==\"$TAG\") | .streamSettings.realitySettings.privateKey" "$CFG")
  CPBK=$("$XRAY" x25519 -i "$PRIV" 2>/dev/null | grep -iE 'password|public' | head -1 | sed 's/^[^:]*: *//' | tr -d ' \r')
  PPBK=$(jq -r '.public_key' "$PROV")
  if [[ "$CPBK" == "$PPBK" ]]; then verdict 0 "публичный ключ REALITY"; else verdict 1 "pbk: из приватного ключа конфига=$CPBK, из provision=$PPBK"; fi

  CS=$(jq -r ".inbounds[] | select(.tag==\"$TAG\") | .streamSettings.realitySettings.shortIds" "$CFG")
  PS=$(jq -r '.users[0].short_id' "$PROV")
  if echo "$CS" | grep -q "\"$PS\""; then verdict 0 "shortId"; else verdict 1 "shortId: в конфиге=$CS, в provision=$PS"; fi
done

echo
if (( MISMATCH > 0 )); then
  echo "${RED}ИТОГ: конфиг сервера и provision.json РАССИНХРОНИЗОВАНЫ (${MISMATCH} расхождений).${RESET}"
  echo "Клиенты с ключами из provision отвергаются сервером. Лечение:"
  echo "  sudo bash server/install-server.sh --target <цель>   # до конца, до «Сервер готов»"
  echo "  sudo bash gen-link.sh --profile podkop              # сразу свежие ссылки"
  exit 1
else
  echo "${GREEN}ИТОГ: конфиг и provision консистентны (${MATCH} проверок).${RESET}"
  echo "Ключи ни при чём. Дальше:"
  echo "  sudo bash test/vision-ab-test.sh   # локальный тест НА СЕРВЕРЕ"
  echo "  работает локально, но не с роутера -> режется путь (DPI/подсеть): docs/hosting.md"
  echo "  не работает и локально -> пришлите journalctl -u xray во время теста"
fi
