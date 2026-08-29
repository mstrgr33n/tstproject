#!/usr/bin/env bash
# routes.sh — управление маршрутами/DNS для stealth-vpn на клиенте.
# Вызывается systemd-юнитом stealth-vpn.service (ExecStartPre / ExecStopPost).
#
#   routes.sh up   — поднять правила и переключить DNS
#   routes.sh down — убрать правила и вернуть DNS
#
# Схема маршрутизации (подробнее — routing-rules.md):
#   pref 90 : fwmark 51820 -> main      (сокеты xray: туннель и RU-direct не зацикливаются)
#   pref 100: to SERVER_IP -> main      (соединение к VPN-серверу — мимо tun0)
#   pref 150: to <локальные подсети> -> main  (LAN/шлюз остаются доступны)
#   pref 200: all -> table 51820        (default dev tun0: весь остальной трафик в туннель)
set -euo pipefail

CONF="/etc/stealth-vpn/tun2socks.conf"
MARK=51820
TABLE=51820
DNS_BACKUP="/etc/stealth-vpn/resolv.conf.bak"

[[ -r "$CONF" ]] || { echo "нет $CONF" >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONF"
SERVER_IP="${SERVER_IP:-}"
[[ -n "$SERVER_IP" ]] || { echo "SERVER_IP не задан в $CONF" >&2; exit 1; }

dns_up() {
  # переключаем системный DNS на публичные резолверы: их запросы уйдут в tun0
  # и через туннель (ISP-DNS не используется — исключено отравление ответов)
  if [[ ! -f "$DNS_BACKUP" ]]; then
    cp -L /etc/resolv.conf "$DNS_BACKUP" 2>/dev/null || cp /etc/resolv.conf "$DNS_BACKUP"
  fi
  # /etc/resolv.conf может быть симлинком (systemd-resolved) — заменяем на файл
  rm -f /etc/resolv.conf
  cat > /etc/resolv.conf <<'EOF'
# managed by stealth-vpn (routes.sh) — вернуть: systemctl stop stealth-vpn
nameserver 1.1.1.1
nameserver 8.8.8.8
options edns0
EOF
}

dns_down() {
  if [[ -f "$DNS_BACKUP" ]]; then
    rm -f /etc/resolv.conf
    cp "$DNS_BACKUP" /etc/resolv.conf
  fi
}

do_up() {
  # --- чистим возможные остатки от прошлого запуска (идемпотентность)
  do_down_quiet

  # --- fwmark для сокетов xray (sockopt.mark в xray.json)
  ip rule add pref 90  fwmark "$MARK" lookup main

  # --- соединение к VPN-серверу — напрямую через физический интерфейс
  ip rule add pref 100 to "$SERVER_IP" lookup main

  # --- локальные/приватные подсети (LAN, шлюз) — мимо туннеля
  while read -r net _; do
    [[ -n "${net:-}" ]] && ip rule add pref 150 to "$net" lookup main
  done < <(ip -4 route show proto kernel scope link | awk '{print $1}')

  # --- всё остальное — в tun0
  ip route replace default dev tun0 table "$TABLE"
  ip rule add pref 200 lookup "$TABLE"

  # --- IPv6: если у хоста есть v6-дефолт, уводим его тоже в tun0 (иначе v6-утечка мимо туннеля)
  if ip -6 route show default 2>/dev/null | grep -q .; then
    ip -6 route replace default dev tun0 table "$TABLE" 2>/dev/null || true
    ip -6 rule add pref 200 lookup "$TABLE" 2>/dev/null || true
  fi

  dns_up
  echo "routes: up (table $TABLE, mark $MARK, dns -> 1.1.1.1/8.8.8.8)"
}

do_down_quiet() {
  ip rule del pref 90  2>/dev/null || true
  ip rule del pref 100 2>/dev/null || true
  while ip rule del pref 150 2>/dev/null; do :; done
  ip rule del pref 200 2>/dev/null || true
  ip route flush table "$TABLE" 2>/dev/null || true
  ip -6 rule del pref 200 2>/dev/null || true
  return 0
}

do_down() {
  do_down_quiet
  dns_down
  echo "routes: down"
}

case "${1:-}" in
  up)   do_up ;;
  down) do_down ;;
  *)    echo "использование: routes.sh up|down" >&2; exit 2 ;;
esac
