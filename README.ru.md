[English](README.md) | **Русский**

![AUTO-VPS-VPN](docs/assets/banner.svg)

# auto-vps-vpn
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![smoke](https://github.com/stopcrim007-dot/auto-vps-vpn/actions/workflows/smoke.yml/badge.svg)](https://github.com/stopcrim007-dot/auto-vps-vpn/actions/workflows/smoke.yml)
[![Bash](https://img.shields.io/badge/language-Bash-4EAA25.svg)](deploy.sh)
[![VLESS+REALITY & Hysteria 2](https://img.shields.io/badge/VLESS%2BREALITY_%26_Hysteria_2-2-blue.svg)](#)
[![Telegram: @aurora_devbot](https://img.shields.io/badge/Telegram-@aurora__devbot-2CA5E0)](https://t.me/aurora_devbot)

**Двухконтурный VPN на своём VPS одной командой.** Скрипт поднимает на чистом
Ubuntu/Debian-сервере сразу два независимых транспорта — **Xray (VLESS + REALITY)**
по TCP и **Hysteria 2** по QUIC/UDP — и возвращает на локальный ПК готовые
клиентские ссылки для ПК, Android и Android TV.

> [!NOTE]
> **Почему два контура?** Провайдеры фильтруют трафик по-разному: одни режут
> прямой TCP, другие не трогают UDP/QUIC. Один протокол в такой ситуации —
> лотерея. Два независимых стека на разных транспортах означают, что «умрёт»
> один — второй продолжит работать. Это не теория: проверено на хостинге,
> который гео-дропит весь входящий TCP, но пропускает QUIC.

---

## Содержание

- [Что поднимается на сервере](#что-поднимается-на-сервере)
- [Требования](#требования)
- [Быстрый старт](#быстрый-старт)
- [Опции deploy.sh](#опции-deploysh)
- [Как именно проходит установка](#как-именно-проходит-установка)
- [Новое устройство: add_user.sh](#новое-устройство-add_usersh)
- [Что появляется локально](#что-появляется-локально)
- [Импорт ссылок на клиентов](#импорт-ссылок-на-клиентов)
- [Проверка](#проверка)
- [Модель безопасности](#модель-безопасности)
- [Диагностика](#диагностика)
- [Структура проекта](#структура-проекта)

---

## Что поднимается на сервере

| Стек | Транспорт | Когда спасает |
|---|---|---|
| **Xray-core** — VLESS + REALITY, `xtls-rprx-vision` | TCP `:443`, маскировка под SNI (по умолчанию `www.microsoft.com`) | Обычные сети, где TCP не фильтруется |
| **Hysteria 2** — QUIC, obfs `salamander`, masquerade-404 | UDP `:8443` | Провайдеры, режущие TCP, но пропускающие UDP/QUIC |

Оба стека работают одновременно и независимо: разные протоколы, разные
транспорты, разные порты. Падение одного не влияет на другой.

## Требования

- **Локальный ПК:** `bash`, `ssh`, `scp`, `jq`, `openssl` — всё стандартное.
- **VPS:** чистый Ubuntu 20.04+ / Debian 11+, SSH от `root` (или пользователь с
  `sudo` — при необходимости скрипт one-shot запросит sudo-пароль интерактивно).
- **Свободные порты на сервере:** TCP `443` и UDP `8443` (если заняты — скрипт
  обнаружит это сам и предложит флаги `--xray-port` / `--hy-port`).

## Быстрый старт

```bash
git clone https://github.com/stopcrim007-dot/auto-vps-vpn.git && cd auto-vps-vpn

./deploy.sh root@198.51.100.7                 # стандартный деплой
./deploy.sh admin@198.51.100.7 2222           # SSH на нестандартном порту
./deploy.sh my-vps-alias                      # алиас из ~/.ssh/config
./deploy.sh root@198.51.100.7 --sni www.microsoft.com --label my-vpn
./deploy.sh root@198.51.100.7 --no-obfs       # Hysteria без obfs
./deploy.sh root@198.51.100.7 --cf-token '<токен Cloudflare Tunnel>' --cf-domain wst.example.com
                                               # + третий CDN-контур (Cloudflare Tunnel + wstunnel)
```

Готовые ссылки появятся в консоли и в директории `output/<хост>/` — их можно сразу
импортировать в клиенты (см. ниже).

## Опции deploy.sh

| Опция | Значение |
|---|---|
| `--sni <домен>` | SNI для REALITY + домен masquerade Hysteria (default: `www.microsoft.com`) |
| `--xray-port N` | TCP-порт Xray (default: `443`) |
| `--hy-port N` | UDP-порт Hysteria 2 (default: `8443`) |
| `--no-obfs` | отключить `obfs=salamander` (совместимость со старыми hy2-клиентами) |
| `--cf-token <токен>` | токен Cloudflare Tunnel: включает третий CDN-контур (`wstunnel-cf` + `cloudflared`). Передаётся **только парой** с `--cf-domain` |
| `--cf-domain <домен>` | публичный поддомен туннеля контура (напр. `wst.example.com`) — используется в клиентских артефактах |
| `--label <имя>` | подпись в ссылках (default: `auto_vps`) |
| `--force` | игнорировать конфликт портов и нестандартную ОС |
| `--dry-run [метка]` | полная локальная генерация конфигов и ссылок без SSH и без изменений системы |

### Третий CDN-контур (`--cf-token` + `--cf-domain`)

Нужен, когда публичный IP VPS недоступен клиенту (гео-блокировки/DPI провайдера).
На сервере ставятся `wstunnel` и `cloudflared`, создаётся юнит `wstunnel-cf.service`
(`ws://127.0.0.1:8466` — строго loopback, `--restrict-to 127.0.0.1:22/443`, секретный
префикс пути `-r`). Новые публичные порты в UFW **не открываются**: туннель — исходящее
соединение к Cloudflare. Секрет `ws_prefix` генерируется один раз и хранится в `state.json`.

```text
клиент → wss://<cf-domain>:443 (Cloudflare edge + ECH) → Cloudflare Tunnel
       → wstunnel-cf (127.0.0.1:8466) → VPS 127.0.0.1:443 (REALITY) → интернет
```

В `output/<host>/` дополнительно появляются `wstunnel-cmd.txt` (готовая команда
wstunnel-клиента с ECH, DoH, префиксом `-P` и пулом соединений) и
`xray-client-failover.json` — клиентский конфиг SOCKS5 `127.0.0.1:10808` с тремя
контурами (`proxy-cf-ech` / `proxy-direct-tcp` / `proxy-hysteria-udp`) и автоматическим
выбором лучшего по пингу (`burstObservatory` + `leastPing`, fallback `proxy-cf-ech`).
Без этих флагов `deploy.sh` работает строго по-старому: два контура.

## Как именно проходит установка

1. **Разведка.** Проверка SSH и ОС; сервер перечисляет все слушающие публичные
   порты (TCP и UDP), чтобы понять, где работают `sshd`, `wstunnel` и прочие сервисы.
2. **Пакеты и тюнинг.** `apt update`, базовые пакеты, включение TCP BBR (`fq` + `bbr`).
3. **Xray-core.** Официальный установщик последней версии → генерация UUID,
   x25519-пары для REALITY и `shortId` → конфиг → проверка `xray run -test` →
   запуск службы `xray`.
4. **Hysteria 2.** Установщик → ECDSA-сертификат на 10 лет → `pinSHA256`
   отпечаток → случайные пароли `auth` и `obfs` → masquerade → запуск службы
   `hysteria-server`.
5. **UFW без самоотрезания.** Сначала `allow` для всех SSH-портов и всех уже
   слушающих публичных сервисов (например, `wstunnel 7844/udp`), затем
   `443/tcp` и `8443/udp`, и только после этого `enable`. Ни один существующий
   сервис не блокируется.
6. **Третий CDN-контур (только при `--cf-token`).** Установка `wstunnel` и
   `cloudflared`, юнит `wstunnel-cf.service` (слушает строго `127.0.0.1:8466`),
   генерация/переиспользование секретного `ws_prefix`, регистрация `cloudflared`
   по токену. Существующие правила UFW для `443/tcp` и `8443/udp` не трогаются.
7. **Возврат результата.** Клиентские ссылки и копии конфигов скачиваются на локальный ПК.

**Идемпотентность.** Секреты хранятся на сервере в `/root/autovpn/state.json`.
Повторный запуск `deploy.sh` ничего не перегенерирует: UUID, ключи и пароли
сохраняются, уже подключённые устройства не «протухают». Локальные `output/*`
можно пересоздавать сколько угодно — ссылки останутся прежними.
**Бинарники не обновляются автоматически:** повторный запуск `deploy.sh` найдёт
уже установленные Xray-core / Hysteria 2 и переиспользует их (версия
логируется); последний релиз скачивается только при первой установке. Чтобы
обновиться, поставьте новую версию на сервер заранее — скрипт её сохранит
(для Xray можно указать конкретный бинарник через `AUTOTP_XRAY_BIN`).

## Новое устройство: add_user.sh

```bash
./add_user.sh root@198.51.100.7 "Phone-Samsung"
./add_user.sh my-vps-alias "Vivo-TV" 2222
```

- Генерируется новый UUID и добавляется в `clients` Xray: делается бэкап `config.json`,
  проверка `xray run -test`, **откат при малейшей ошибке**, перезапуск службы.
- Устройства регистрируются в реестре `/root/autovpn/users.json`.
- Hysteria 2 использует один общий пароль `auth` — новому устройству
  выдаётся действующая hy2-ссылка с его меткой.
- Результат: папка `output/<хост>-<метка>/` со всеми ссылками и обновлённым конфигом.

> [!WARNING]
> **Нюанс отзыва в Hysteria 2:** в отличие от Xray, отозвать доступ в Hysteria 2
> точечно для одного устройства нельзя — только сменой общего пароля `auth` для всех.

## Что появляется локально

```text
output/<host>/
├── links.txt                 # все ссылки с пояснениями «куда импортировать»
├── vless.txt                 # vless://... (REALITY)
├── hysteria2-singbox.txt     # hy2: obfs + insecure + pinSHA256 → sing-box/NekoBox/Hiddify
├── hysteria2-v2rayng.txt     # hy2: obfs + insecure, без pinSHA256 → v2rayNG
├── hysteria2-clean.txt       # hy2 без obfs/insecure (рабочая только при --no-obfs)
├── wstunnel-cmd.txt          # только с --cf-token/--cf-domain: готовая команда wstunnel-клиента
├── xray-client-failover.json # только с --cf-token/--cf-domain: 3-контурный failover SOCKS5 10808
├── info.txt                  # версии, порты, какие порты UFW сохранены
├── server-configs/
│   ├── xray-config.json      # резервная копия серверного конфига (содержит приватный ключ!)
│   └── hy2-config.yaml       # резервная копия (содержит пароли!)
└── deploy-*.log              # полный лог установки
```

Все файлы `output/` получают права `chmod 600/700` и закрыты в `.gitignore` —
секреты не попадут в репозиторий.

## Импорт ссылок на клиентов

### ПК (Windows / Linux)
- **v2rayN** — «Новый сервер → VLESS», вставить `vless.txt`.
- **Hiddify / sing-box / NekoBox** — открыть/вставить `hysteria2-singbox.txt`.

### Android
- **v2rayNG** — «+» → импорт из буфера обмена → `vless.txt`;
  Hysteria — из `hysteria2-v2rayng.txt`.
- **NekoBox / Hiddify** — `hysteria2-singbox.txt` (полная, с `pinSHA256`) и/или `vless.txt`.

### Android TV (приставки)
- **XrayNG** (APK для Android TV) — импорт `vless.txt`, основной вариант для ТВ.
- **Hiddify / NekoBox (TV-сборки)** — `hysteria2-singbox.txt`.
- Проще всего доставить ссылку на ТВ через мессенджер («Открыть с помощью…»)
  или по QR-коду: `qrencode -t ANSIUTF8 "$(cat vless.txt)"`.

## Проверка

```bash
./tests/smoke.sh                    # синтаксис + двойной dry-run (идемпотентность)
                                    # + add_user dry-run + валидация конфигов и ссылок
                                    # + dry-run с --cf-token/--cf-domain (wstunnel-cmd.txt,
                                    #   xray-client-failover.json, идемпотентность ws_prefix)
./deploy.sh --dry-run demo          # артефакты в output/dryrun-demo/ (TEST-NET-3 адрес)
./deploy.sh --dry-run demo-cf --cf-token dummy_token --cf-domain wst.example.com
./add_user.sh --dry-run "TV-Philips" demo
```

Smoke-тест ничего не меняет в системе и не требует сервера — `dry-run` использует
зарезервированный адрес `203.0.113.10`.

## Модель безопасности

- **REALITY (Xray)** — TLS-рукопожатие маскируется под реальный домен; без
  приватного ключа соединение выглядит как обычный визит на сайт.
- **Hysteria 2** — QUIC с обфускацией (`salamander`) и masquerade-404; сертификат
  самоподписанный ECDSA на 10 лет, проверка подлинности — по `pinSHA256`-отпечатку.
- `insecure=1` в hy2-ссылках **обязателен** при самоподписанном сертификате и
  безопасен именно потому, что параллельно указан `pinSHA256`: клиент сверяет
  отпечаток, а не «принимает любой сертификат» *(исключение — профиль для `v2rayNG`,
  где пиннинг не поддерживается)*.
- **«Чистая» hy2-ссылка** (без obfs/insecure) по умолчанию не работает, потому
  что на сервере включён `obfs=salamander`; она генерируется для деплоя с флагом
  `--no-obfs`. В `links.txt` есть соответствующее предупреждение.
- **Хранение секретов:** на сервере — `/root/autovpn/` (`0700`), локально — `output/` (`0600`),
  в git — никогда (`.gitignore`). Сюда же входит `ws_prefix` CDN-контура: он является
  паролем для подключения к `wstunnel-cf` и попадает только в локальные артефакты.

## Диагностика

```bash
systemctl status xray hysteria-server ufw
journalctl -u xray -n 50 ; journalctl -u hysteria-server -n 50
ss -tlnp ; ss -ulnp ; ufw status verbose
```

Практический кейс: если хостинг блокирует TCP из вашего региона — Xray-контур
будет недоступен, но Hysteria (UDP) продолжит работать. В этом и заключается смысл двух контуров.
Если блокировки хостинга и DPI провайдера закрывают и TCP, и UDP к IP VPS — третьим
путём работает CDN-контур: клиент видит только обычный HTTPS к Cloudflare
(`--cf-token`/`--cf-domain`, см. выше).

## Структура проекта

```text
auto-vps-vpn/
├── deploy.sh                  # локальный деплойер (entry point)
├── add_user.sh                # добавление устройства
├── scripts/
│   ├── lib_common.sh          # SSH-хелперы, разбор результата, генерация ссылок
│   └── server/
│       ├── setup_server.sh    # серверная часть (идемпотентная, env AUTOVPN_*)
│       └── add_user_server.sh # UUID + бэкап + xray -test + откат
├── tests/smoke.sh             # локальные проверки без сервера
├── README.md
└── README.ru.md
```

Всего ~1500 строк bash, без внешних зависимостей, кроме стандартных утилит
и официальных установщиков Xray/Hysteria.

## Лицензия

MIT.

---

## Экосистема Aurora · Dev & R&D

Проект входит в единый стек инструментов для локального инференса LLM, телеметрии оборудования и отказоустойчивой инфраструктуры от [@stopcrim007-dot](https://github.com/stopcrim007-dot):

- **[VegaPulse](https://github.com/stopcrim007-dot/VegaPulse)** — кастомный C++20/HIP движок инференса для двух AMD `gfx906` (`TP=2`, `PP=2`, DFlash-2 на `45.19 tok/s`).
- **[strata-qwen4-gfx906-ubuntu26-guide](https://github.com/stopcrim007-dot/strata-qwen4-gfx906-ubuntu26-guide)** — официальный гайд в документации Strata Manager (PR #279) и бенчмарки `Qwen4-35B-A3B` на двух MI50 (контекст `131K–1M`).
- **[strata-gfx906-ubuntu26-guide](https://github.com/stopcrim007-dot/strata-gfx906-ubuntu26-guide)** — базовое руководство по запуску `Qwen3.8-Flash-Next` (`IQ3_XXS`, DFlash2) на `gfx906` и Ubuntu 26.04.
- **[pulsedash](https://github.com/stopcrim007-dot/pulsedash)** — операционный дашборд телеметрии (`TTFT`, загрузка HBM2, логи агентов) для локальных LLM-узлов.
- **[aurora-gateway-oss](https://github.com/stopcrim007-dot/aurora-gateway-oss)** — отказоустойчивый асинхронный Telegram-шлюз на Python с витриной GPU-телеметрии и админ-панелью.
- **[auto-vps-vpn](https://github.com/stopcrim007-dot/auto-vps-vpn)** — CLI-утилита развёртывания dual-stack шлюза (`VLESS+REALITY` + `Hysteria 2`) с резервированием через Cloudflare Tunnel.

**Живая телеметрия станции и запросы на R&D:** [@aurora_devbot](https://t.me/aurora_devbot) · `info@radarlot.ru`
