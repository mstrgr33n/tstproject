# OpenWrt + Podkop: роутер как клиент сервиса

[Podkop](https://podkop.net/docs/sections/) (проект itdog.info) — LuCI-приложение для
OpenWrt, ядро — **sing-box**. Подключение настраивается вставкой `vless://`-ссылки.

## Почему для Podkop используется Vision-транспорт, а не XHTTP

Sing-box не поддерживает XHTTP (это транспорт Xray). Зато он полностью понимает
**VLESS + REALITY + flow `xtls-rprx-vision` поверх TCP** — а наш сервер держит такой
инbound на порту **8443** как резервный. Для роутера он становится основным:
REALITY-маскировка та же (настоящий handshake сайта-цели, пробы на реальный сайт),
отличие только в транспорте — одна долгоживущая TCP-сессия вместо HTTP-запросов.

## Подключение за 3 шага

1. Сгенерировать ссылку (на сервере или там, где `provision.json`):

   ```bash
   sudo ./gen-link.sh --profile podkop
   ```

2. LuCI → **Podkop** → вставить ссылку в поле типа Proxy.

3. Рекомендуемые настройки Podkop:
   - **Обход российских сегментов** — включить (RU IP/домены напрямую: скорость и
     правдоподобный объём туннеля — тот же принцип сплита, что у Linux-клиента);
   - **DNS** — включить DoH (Podkop/sing-box умеют), не использовать DNS провайдера
     для иностранных доменов;
   - если есть выбор режима перехвата — TUN или TPROXY на усмотрение Podkop (по умолчанию ок).

## Проверка

На устройстве за роутером:

```bash
curl -s https://api.ipify.org        # должен показать IP VPS
curl -s -o /dev/null -w '%{time_total}\n' https://ya.ru   # быстро — RU идёт напрямую
```

и `test/LTE-CHECKLIST.md` — шаги 1–3 без изменений.

## Если не подключается (EOF в логе sing-box)

Симптом: `connection: open connection to ...: EOF` через ~200 мс после коннекта —
TCP и TLS проходят, а REALITY-auth отвергается: сервер молча отдаёт соединение
сайту-цели, тот закрывает «чужой» VLESS-запрос.

Причина №1 — устаревшая ссылка: каждый полный запуск `install-server.sh`
ротирует UUID/ключи. Перегенерируйте `gen-link.sh --profile podkop` и вставьте заново.

Причина №2 — гейт версии клиента: Xray 26.x по умолчанию требует REALITY-клиентов
не ниже 26.3.27 (`minClientVer`), а sing-box отчитывается другой версией — сервер его
отвергает (семейство проблем [itdoginfo/podkop#412](https://github.com/itdoginfo/podkop/issues/412),
[#420](https://github.com/itdoginfo/podkop/issues/420)). Лечится на сервере
(актуальный шаблон проекта уже содержит фикс):

```bash
sudo jq '(.inbounds[] | select(.tag=="vision-in") | .streamSettings.realitySettings.minClientVer) = "0.0.0"' \
  /usr/local/etc/xray/config.json > /tmp/c.json
sudo /usr/local/bin/xray run -test -c /tmp/c.json && sudo sh -c 'cat /tmp/c.json > /usr/local/etc/xray/config.json'
sudo systemctl restart xray
```

Диагностика (если не помогло) — включить info-лог и смотреть сервер во время попытки:

```bash
sudo sed -i 's/"loglevel": "warning"/"loglevel": "info"/' /usr/local/etc/xray/config.json
sudo systemctl restart xray && sudo journalctl -u xray -f --no-pager
```

- `REALITY: processed invalid connection` → auth отвергается: ссылка устарела или
  версионный гейт (выше);
- `invalid user` → UUID не совпадает — свежая ссылка;
- тишина при попытках → трафик не доходит (проверить с роутера:
  `echo | openssl s_client -connect IP:8443 -servername <SNI> -tls1_3`).

Если после фикса версий всё ещё EOF — протокольная несовместимость сборки sing-box
с Xray 26.x: вариант — откат сервера на Xray 25.x (`install-release.sh ... install -v <версия>`)
или [патч sing-box-extended для Podkop](https://github.com/moix89/podkop-xhttp-patch).

## Особенности и ограничения

- **Мобильные сети**: Vision-транспорт — одна долгоживущая TCP-сессия; в LTE-сетях
  отдельные операторы ловят такие сессии быстрее, чем XHTTP (см.
  [mobile-networks.md](mobile-networks.md)). Для телефона используйте профиль
  `android` (XHTTP), для роутера на домашнем широкополосном провайдере Vision обычно
  стабилен.
- **Не спешите обновлять Xray на сервере**, если в клиентах есть Podkop: известны
  случаи ([issue #412](https://github.com/itdoginfo/podkop/issues/412)),
  когда серверы на Xray 26.7.11+ переставали принимать Podkop-клиенты. На 26.3.27
  связка работает; перед `install-server.sh --update-xray` проверьте совместимость.
- **XHTTP в Podkop** существует только сторонними патчами
  ([podkop-xhttp-patch](https://github.com/moix89/podkop-xhttp-patch), форк
  sing-box-extended) — ставить можно, но патч чувствителен к версиям Podkop/sing-box;
  он не нужен, пока Vision-инbound работает.
- При признаках блокировки — `server/rotate-sni.sh` (та же цель маскировки для обоих
  инbound'ов), затем relay-схема из [hosting.md](hosting.md).
