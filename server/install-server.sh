#!/usr/bin/env bash
# install-server.sh — установка и настройка stealth-VPN сервера (Xray: VLESS + XHTTP/XMUX + REALITY).
#
# Использование (от root на VPS, Ubuntu 22.04/24.04 или Debian 12):
#   ./install-server.sh                       # интерактивно (сайт-цель предложит выбрать)
#   ./install-server.sh --target www.microsoft.com --yes
#   ./install-server.sh --target ... --no-sni # режим без SNI (см. docs/threat-model.md §3.6)
#   ./install-server.sh --update-xray         # только обновить xray-core и перезапустить
#
# Что делает:
#   1. Ставит зависимости и Xray-core ПОСЛЕДНЕЙ версии (>= 26.3.27 обязательно:
#      старые клиенты дают не-браузерный TLS-фингерпринт — детектируется DPI).
#   2. Генерирует UUID, x25519-ключи REALITY, shortId, случайный XHTTP-путь.
#   3. Проверяет сайт-цель (camouflage-check.sh) и рендерит конфиг из шаблона.
#   4. systemd (с харднингом), ufw (только 443/8443/ssh), BBR.
#   5. Сохраняет все параметры в /etc/xray/provision.json (chmod 600) —
#      из него генерируются клиентские конфиги и vless://-ссылки.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
XRAY_BIN="/usr/local/bin/xray"
XRAY_CONF_DIR="/usr/local/etc/xray"
PROVISION_DIR="/etc/xray"
PROVISION_FILE="$PROVISION_DIR/provision.json"
CONF_FILE="$XRAY_CONF_DIR/config.json"

BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; RESET=$'\033[0m'
step() { echo; echo "${BOLD}==> $*${RESET}"; }
info() { echo "  $*"; }
good() { echo "  ${GREEN}$*${RESET}"; }
skip() { echo "  ${YELLOW}$*${RESET}"; }
die()  { echo "  ${RED}ОШИБКА: $*${RESET}" >&2; exit 1; }

# ---------------------------- аргументы -------------------------------------
TARGET="" PORT_XHTTP=443 PORT_VISION=8443 EMAIL="main" ASSUME_YES=0 NO_SNI=0 UPDATE_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)      TARGET="$2"; shift 2 ;;
    --port)        PORT_XHTTP="$2"; shift 2 ;;
    --vision-port) PORT_VISION="$2"; shift 2 ;;
    --email)       EMAIL="$2"; shift 2 ;;
    --no-sni)      NO_SNI=1; shift ;;
    --yes|-y)      ASSUME_YES=1; shift ;;
    --update-xray) UPDATE_ONLY=1; shift ;;
    -h|--help)     sed -n '2,17p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1 (см. --help)" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "запустите от root (sudo)"
command -v systemctl >/dev/null || die "нужен systemd"
[[ "$(uname -m)" == "x86_64" ]] || die "поддерживается только x86_64 (найден $(uname -m))"

# если репозиторий пришёл из git без исполняемых битов (заливался с Windows),
# чиним на месте — иначе прямой вызов camouflage-check.sh падает с Permission denied
chmod +x "$SCRIPT_DIR"/*.sh 2>/dev/null || true

# ---------------------------- update-only режим ------------------------------
if [[ $UPDATE_ONLY == 1 ]]; then
  step "Обновление xray-core"
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
  "$XRAY_BIN" version | head -1
  systemctl restart xray
  good "Готово. Проверка: test/verify-server.sh <IP>"
  exit 0
fi

# ---------------------------- 1. зависимости ---------------------------------
step "Установка зависимостей"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl jq openssl uuid-runtime ufw unzip >/dev/null
good "curl, jq, openssl, uuidgen, ufw — ок"

# ---------------------------- 2. xray-core -----------------------------------
step "Установка Xray-core (последний релиз)"
if [[ -x "$XRAY_BIN" ]] && $XRAY_BIN version >/dev/null 2>&1; then
  VER_CUR=$($XRAY_BIN version | head -1 | awk '{print $2}')
  info "уже установлен: $VER_CUR — обновляю до последнего (старые версии детектируются DPI)"
fi
# установщик XTLS иногда выходит с ненулевым кодом (например, при «No new version»
# или сетевом сбое при повторной загрузке релиза) — не даём этому молча убить
# установку: главное, чтобы после него существовал рабочий бинарник нужной версии
XRAY_INSTALL_OK=0
bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install \
  && XRAY_INSTALL_OK=1 || true
XRAY_VER=""
if [[ -x "$XRAY_BIN" ]]; then
  XRAY_VER=$("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}' || true)
fi
if [[ -z "$XRAY_VER" ]]; then
  die "xray не установлен или не запускается ($XRAY_BIN). Запустите установку ещё раз;
  если повторится — выполните вручную: bash -c \"\$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)\" @ install"
fi
if [[ "$XRAY_INSTALL_OK" != 1 ]]; then
  skip "установщик xray вернул ошибку, но найден рабочий бинарник $XRAY_VER — продолжаю с ним"
else
  good "xray $XRAY_VER"
fi
# REALITY-сервер отклоняет клиентов < 26.3.27; сам сервер тоже должен быть свежим
if [[ "$(printf '%s\n' "26.3.27" "$XRAY_VER" | sort -V | head -1)" != "26.3.27" ]]; then
  skip "ВНИМАНИЕ: версия xray $XRAY_VER старше 26.3.27 (старые версии дают заметный DPI-фингерпринт)."
  if [[ $ASSUME_YES != 1 ]]; then
    read -r -p "  Продолжить с этой версией? [y/N] " ANS_VER || true
    [[ "$ANS_VER" == "y" || "$ANS_VER" == "Y" ]] || die "обновите xray вручную и повторите"
  fi
fi

# ---------------------------- 3. сайт-цель -----------------------------------
step "Выбор сайта-маскировки (REALITY target)"
CANDIDATES=(www.microsoft.com www.apple.com www.samsung.com www.hp.com www.canon.com www.yamaha.com www.speedtest.net)
if [[ -z "$TARGET" ]]; then
  echo "  Кандидаты (проверяются автоматически, годен первый прошедший):"
  printf '    %s\n' "${CANDIDATES[@]}"
  read -r -e -p "  Сайт-цель (Enter — проверить кандидатов автоматически, или введите свой): " TARGET || true
fi
if [[ -z "$TARGET" ]]; then
  for c in "${CANDIDATES[@]}"; do
    info "проверяю $c ..."
    if bash "$SCRIPT_DIR/camouflage-check.sh" "$c" >/dev/null 2>&1; then TARGET="$c"; break; fi
  done
  [[ -n "$TARGET" ]] || die "ни один кандидат не прошёл проверку — укажите цель вручную: --target <host> (см. camouflage-check.sh --list)"
fi
NO_SNI_FLAG=""
[[ $NO_SNI == 1 ]] && NO_SNI_FLAG="--nosni"
bash "$SCRIPT_DIR/camouflage-check.sh" $NO_SNI_FLAG "$TARGET" || die "сайт-цель $TARGET не прошёл проверку — выберите другой (camouflage-check.sh --list)"
TARGET="${TARGET#https://}"; TARGET="${TARGET%%/*}"; TARGET="${TARGET%%:*}"
good "цель: $TARGET"

# ---------------------------- 4. ключи и параметры ---------------------------
step "Генерация ключей"
UUID=$(uuidgen | tr 'A-Z' 'a-z')
X25519_OUT=$("$XRAY_BIN" x25519)
# формат вывода менялся между версиями xray:
#   старый:  "Private key: X"  /  "Public key: Y"
#   26.x:    "PrivateKey: X"   /  "Password (PublicKey): Y"  (+Hash32 — игнорируем)
# маска парсинга устойчива ко всем вариантам
PRIVATE_KEY=$(echo "$X25519_OUT" | grep -iE '^[[:space:]]*private([[:space:]]*key)?[[:space:]]*:' | head -1 | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d ' \r')
PUBLIC_KEY=$(echo "$X25519_OUT"  | grep -iE '^[[:space:]]*(password([[:space:]]*\([^)]*\))?|public([[:space:]]*key)?)[[:space:]]*:' | head -1 | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d ' \r')
[[ -n "$PRIVATE_KEY" && -n "$PUBLIC_KEY" ]] || die "не удалось распарсить вывод 'xray x25519': $X25519_OUT"
SHORT_ID=$(openssl rand -hex 8)
XHTTP_PATH="/api/v2/stream-$(openssl rand -hex 3)"
if [[ $NO_SNI == 1 ]]; then
  SERVER_NAMES_JSON=$(jq -nc --arg s "$TARGET" '["", $s]')
else
  SERVER_NAMES_JSON=$(jq -nc --arg s "$TARGET" '[$s]')
fi
SHORT_IDS_JSON=$(jq -nc --arg id "$SHORT_ID" '[$id]')
good "uuid=$UUID"
good "public_key=$PUBLIC_KEY (выдать клиентам)"
good "short_id=$SHORT_ID  path=$XHTTP_PATH"

# ---------------------------- 5. конфиг --------------------------------------
step "Рендер конфигурации"
mkdir -p "$XRAY_CONF_DIR" "$PROVISION_DIR"
# логи идут в journald; вычищаем остатки файлового лога прошлых прогонов
# (файл, созданный root при `xray run -test`, валит сервис под пользователем xray)
rm -rf /var/log/xray
SERVER_IP=$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')
[[ -n "$SERVER_IP" ]] || die "не удалось определить публичный IP сервера"

# tr -d '\r' — защита от CRLF, если файлы принесли с Windows.
# Рендер атомарен: сначала во временный файл, затем mv — при сбое (нет шаблона,
# права и т.п.) config.json не остаётся обнулённым
CONF_TMP="${CONF_FILE}.tmp"
if ! tr -d '\r' < "$SCRIPT_DIR/xray-server.json.tmpl" | sed \
    -e "s|__XHTTP_PORT__|${PORT_XHTTP}|g" \
    -e "s|__VISION_PORT__|${PORT_VISION}|g" \
    -e "s|__UUID__|${UUID}|g" \
    -e "s|__EMAIL__|${EMAIL}|g" \
    -e "s|__DECRYPTION__|none|g" \
    -e "s|__XHTTP_PATH__|${XHTTP_PATH}|g" \
    -e "s|__SNI__|${TARGET}|g" \
    -e "s|__SERVER_NAMES__|${SERVER_NAMES_JSON}|g" \
    -e "s|__PRIVATE_KEY__|${PRIVATE_KEY}|g" \
    -e "s|__SHORT_IDS__|${SHORT_IDS_JSON}|g" \
    > "$CONF_TMP"; then
  rm -f "$CONF_TMP"
  die "рендер конфига не удался. Проверьте, что шаблон на месте: ls -l ${SCRIPT_DIR}/xray-server.json.tmpl (если файла нет — cd /opt/vpn && git checkout -- server/)"
fi
mv "$CONF_TMP" "$CONF_FILE"

if "$XRAY_BIN" run -test -c "$CONF_FILE" >/dev/null 2>&1 || "$XRAY_BIN" -test -c "$CONF_FILE" >/dev/null 2>&1; then
  good "конфиг валиден"
else
  "$XRAY_BIN" run -test -c "$CONF_FILE" || true
  die "конфиг невалиден (см. вывод выше)"
fi

# ---------------------------- 6. systemd + выделенный пользователь -----------
step "systemd: выделенный пользователь xray (вместо nobody) + харднинг"
# штатный юнит xray работает от User=nobody — systemd >= 256 помечает это как
# небезопасное; запускаем сервис от выделенного системного пользователя
getent group xray >/dev/null || groupadd --system xray
id xray >/dev/null 2>&1 || useradd --system --gid xray --no-create-home --shell /usr/sbin/nologin xray
mkdir -p /etc/systemd/system/xray.service.d
cat > /etc/systemd/system/xray.service.d/hardening.conf <<'EOF'
[Service]
User=xray
Group=xray
NoNewPrivileges=true
ProtectHome=true
PrivateTmp=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
Restart=always
RestartSec=3
EOF
# конфиг содержит приватный ключ REALITY: читать могут только root и сервис
chown -R root:xray "$XRAY_CONF_DIR"
chmod 750 "$XRAY_CONF_DIR"
chmod 640 "$CONF_FILE"
systemctl daemon-reload
systemctl enable xray >/dev/null 2>&1
systemctl restart xray
sleep 1
systemctl is-active xray >/dev/null || { journalctl -u xray -n 20 --no-pager; die "xray не стартовал"; }
good "xray запущен (пользователь xray, ProtectSystem=strict)"

# ---------------------------- 7. фаервол (ufw) -------------------------------
step "ufw: открытие ssh, ${PORT_XHTTP}/tcp (XHTTP), ${PORT_VISION}/tcp (резерв Vision); входящие по умолчанию запрещены"

# определяем порт(ы) ssh ДО включения ufw — иначе можно потерять доступ к VPS
SSH_PORTS=$(ss -tlnp 2>/dev/null | awk '/sshd/ {split($5,a,":"); if (a[2]+0>0) print a[2]}' | sort -u)
if [[ -z "$SSH_PORTS" ]]; then
  SSH_PORTS="22"
  skip "порт ssh не определён автоматически, предполагаю 22; если ssh на другом порту — ДО включения ufw выполните: ufw allow <порт>/tcp"
fi

# добавляем правила (вывод ufw не глушим: видно, что именно добавлено)
ufw_rule() { ufw allow "$1" comment "$2" || skip "правило $1 ($2) НЕ добавлено — проверьте вручную"; }
for p in $SSH_PORTS; do ufw_rule "${p}/tcp" "ssh"; done
ufw_rule "${PORT_XHTTP}/tcp" "stealth-vpn xhttp"
ufw_rule "${PORT_VISION}/tcp" "stealth-vpn vision-reserve"

ufw default deny incoming  >/dev/null
ufw default allow outgoing >/dev/null

# перед включением убеждаемся, что правила (особенно ssh) реально на месте
UFW_RULES=$(ufw status numbered)
for p in $SSH_PORTS "${PORT_XHTTP}" "${PORT_VISION}"; do
  echo "$UFW_RULES" | grep -qE "[ /]${p}/tcp" || skip "правило ${p}/tcp не видно в 'ufw status' — включение ufw заблокирует этот порт!"
done

if ufw status | grep -q "Status: active"; then
  good "ufw уже активен; открыты: ssh (${SSH_PORTS}), ${PORT_XHTTP}/tcp, ${PORT_VISION}/tcp"
elif [[ $ASSUME_YES == 1 ]]; then
  ufw --force enable >/dev/null && good "ufw включён" || skip "ufw не включился — включите вручную: ufw enable"
else
  echo "  При включении ufw снаружи останутся доступны только: ssh (${SSH_PORTS}), ${PORT_XHTTP}, ${PORT_VISION}."
  echo "  Все другие сервисы на этом сервере станут недоступны из интернета."
  read -r -p "  Включить ufw сейчас? [y/N] " ANS || true
  if [[ "$ANS" == "y" || "$ANS" == "Y" ]]; then
    ufw --force enable >/dev/null && good "ufw включён" || skip "ufw не включился — включите вручную: ufw enable"
  else
    skip "ufw оставлен выключенным (правила сохранены); включить позже: ufw enable"
  fi
fi

# ---------------------------- 8. BBR -----------------------------------------
step "TCP BBR"
cat > /etc/sysctl.d/99-stealth-vpn.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-stealth-vpn.conf >/dev/null 2>&1 || true
sysctl net.ipv4.tcp_congestion_control | grep -q bbr && good "BBR активен" || skip "BBR не применился (не критично)"

# ---------------------------- 9. provision.json -------------------------------
step "Сохранение параметров provisioning"
jq -n \
  --arg server_ip "$SERVER_IP" \
  --argjson xhttp_port "$PORT_XHTTP" \
  --argjson vision_port "$PORT_VISION" \
  --arg sni "$TARGET" \
  --arg xhttp_path "$XHTTP_PATH" \
  --arg uuid "$UUID" \
  --arg public_key "$PUBLIC_KEY" \
  --arg private_key "$PRIVATE_KEY" \
  --arg short_id "$SHORT_ID" \
  --argjson no_sni "$NO_SNI" \
  --arg xray_version "$XRAY_VER" \
  '{profile_version: 1, server_ip: $server_ip, xhttp_port: $xhttp_port, vision_port: $vision_port,
    sni: $sni, xhttp_path: $xhttp_path, public_key: $public_key, private_key: $private_key,
    no_sni: $no_sni, xray_version: $xray_version,
    users: [{email: "main", uuid: $uuid, short_id: $short_id}]}' > "$PROVISION_FILE"
chmod 600 "$PROVISION_FILE"
good "$PROVISION_FILE (chmod 600)"

# ---------------------------- итог -------------------------------------------
echo
echo "${BOLD}======================================================================${RESET}"
good "Сервер готов: $SERVER_IP  (xray $XRAY_VER)"
echo "  XHTTP (основной):  ${PORT_XHTTP}/tcp   target=${TARGET}  path=${XHTTP_PATH}"
echo "  Vision (резерв):   ${PORT_VISION}/tcp"
[[ $NO_SNI == 1 ]] && echo "  Режим noSNI: включён (клиенты: только Linux-профиль)"
echo
echo "  ${YELLOW}ВНИМАНИЕ: ключи и UUID перегенерированы — ВСЕ прежние vless://-ссылки${RESET}"
echo "  ${YELLOW}и клиентские конфиги недействительны. Перегенерируйте: gen-link.sh (телефон/роутер),${RESET}"
echo "  ${YELLOW}install-client.sh (Linux-клиент) с актуальным provision.json.${RESET}"
echo "  Далее:"
echo "   1) scp root@${SERVER_IP}:/etc/xray/provision.json  -> на клиент в client/"
echo "   2) на клиенте: cd client && sudo ./install-client.sh"
echo "   3) для телефона: ./gen-link.sh --profile android   (запустить где лежит provision.json)"
echo "   4) проверка сервера: test/verify-server.sh ${SERVER_IP}"
echo "${BOLD}======================================================================${RESET}"
