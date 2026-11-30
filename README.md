# auto_vps-vpn

Полностью автоматическое развёртывание «двухконтурного» VPN на любом чистом
VPS (Ubuntu/Debian) с локального ПК по SSH:

| Стек | Транспорт | Когда спасает |
|---|---|---|
| **Xray-core** — VLESS + REALITY, `xtls-rprx-vision` | TCP `443`, маскировка под SNI `www.microsoft.com` (настраивается) | Обычные сети, где TCP не режут |
| **Hysteria 2** — QUIC, obfs `salamander`, masquerade | UDP `8443` | Провайдеры, режущие прямой TCP, но пропускающие UDP/QUIC |

Проект учитывает реальный опыт: самоподписанный ECDSA-сертификат Hy2 на 10 лет
и `pinSHA256` в ссылках, obfs+salamander, masquerade, BBR, UFW **с авторазбором
уже слушающих нестандартных портов** (wstunnel, кастомный sshd и т.п.), чтобы
их не заблокировать, и идемпотентность — повторный запуск `deploy.sh`
сохраняет существующие ключи, UUID и пароли (ссылки не «протухают»).

## Требования

- **Локальный ПК:** bash, `ssh`, `scp`, `jq`, `openssl` (всё стандартное).
- **VPS:** чистый Ubuntu 20.04+/Debian 11+, доступ по SSH от root
  (или пользователь с `sudo` — при необходимости скрипт one-shot-запросит
  sudo-пароль интерактивно).
- На сервере не должно быть занято: TCP `443` и UDP `8443`
  ( PORTS_ Oб этом скрипт сообщит и предложит `--xray-port/--hy-port`).

## Быстрый старт

```bash
cd ~/projects/auto_vps-vpn
./deploy.sh root@198.51.100.7              # стандартный деплой
./deploy.sh admin@198.51.100.7 2222        # SSH на нестандартном порту
./deploy.sh root@198.51.100.7 --sni www.microsoft.com --label my-vpn
./deploy.sh root@198.51.100.7 --no-obfs    # Hysteria без obfs (тогда «чистая» hy2-ссылка рабочая)
```

Что делает `deploy.sh`:

1. Проверяет SSH и ОС; **считывает все слушающие порты сервера** (TCP/UDP),
   определяет порты sshd и другие публичные сервисы (например `wstunnel 7844`).
2. `apt update`, ставит `curl/ca-certificates/ufw/uuid-runtime/jq/...`.
3. Включает TCP BBR (`fq` + `bbr`).
4. Ставит последнюю версию **Xray-core** (официальный установщик), генерит
   UUID, пару x25519 для REALITY и shortId, пишет валидный
   `/usr/local/etc/xray/config.json` (проверка `xray run -test`), поднимает
   службу `xray`.
5. Ставит **Hysteria 2**, генерит ECDSA-сертификат на 10 лет, считает его
   `pinSHA256`, случайные пароли `auth` и obfs, пишет `/etc/hysteria/config.yaml`,
   поднимает `hysteria-server`.
6. Настраивает **UFW**: разрешает текущие SSH-порты и уже слушающие публичные
   порты, затем `443/tcp` и `8443/udp`, и только после этого включает фаервол.
7. Возвращает на ПК готовые клиентские ссылки в `output/<IP>/` (`chmod 600`)
   и печатает их в консоль.

**Идемпотентность:** секреты хранятся на сервере в `/root/autovpn/state.json`;
повторный запуск ничего не перегенерирует и не ломает уже подключённые устройства.
Локальные `output/*` можно смело пересоздавать — ссылки те же.

## Новый пользователь/устройство

```bash
./add_user.sh root@198.51.100.7 "Phone-Samsung"
./add_user.sh root@198.51.100.7 "Vivo-TV" 2222
```

- Генерируется новый UUID и добавляется в clients Xray (бэкап `config.json`,
  проверка `xray run -test`, откат при ошибке, перезапуск службы).
- Устройства регистрируются в `/root/autovpn/users.json` на сервере.
- Hysteria 2 в v2.x использует один общий пароль `auth` — устройству
  выдаётся действующая hy2-ссылка с его именем-меткой.
- Ссылки и обновлённый конфиг — в `output/<хост>-<метка>/`.

## Что появляется локально

```
output/<IP>/
├── links.txt                 # все ссылки с пояснениями
├── vless.txt                 # vless://... (REALITY)
├── hysteria2-singbox.txt     # hy2 c obfs + insecure + pinSHA256  → sing-box/NekoBox/Hiddify
├── hysteria2-v2rayng.txt     # hy2 c obfs + insecure, без pinSHA256 → v2rayNG
├── hysteria2-clean.txt       # hy2 без obfs/insecure (рабочая только при --no-obfs)
├── server-info.txt           # версии, порты, какие порты UFW сохранены
├── server-configs/
│   ├── xray-config.json      # резервная копия серверного конфига (приватный ключ!)
│   └── hy2-config.yaml       # резервная копия (пароли!)
└── deploy-*.log              # полный лог установки
```

> Все файлы `output/` содержат секреты — права `600/700`, не коммитить
> (`.gitignore` уже настроен), не пересылать публично.

### Важное про три hy2-ссылки

- **`insecure=1` обязателен** при самоподписанном сертификате — иначе клиент
  отклонит соединение. С `pinSHA256` это безопасно: сертификат проверяется
  по отпечатку.
- **«Чистая» ссылка** (без `obfs`/`insecure`) по умолчанию **не работает**,
  потому что на сервере включён `obfs=salamander` — она генерируется на случай
  деплоя с `--no-obfs` и для клиентов, которые сами предлагают принять
  самоподписанный cert. Об этом есть предупреждение в `links.txt`.

## Импорт ссылок на клиентов

### ПК (Windows/Linux)
- **v2rayN**: «Новый сервер → VLESS», вставить `vless.txt` (или «Импорт из буфера обмена»).
- **Hiddify / sing-box / NekoLight**: просто открыть/вставить `hysteria2-singbox.txt`.

### Android
- **v2rayNG** (или newer **v2rayTunnel**): «+» → «Clip board import» → `vless.txt`;
  для Hysteria — hy2-ссылка из `hysteria2-v2rayng.txt` (поддерживается свежими сборками).
- **NekoBox / Hiddify**: импорт `hysteria2-singbox.txt` (полная, с pinSHA256)
  и/или `vless.txt`.

### Android TV (Box/ТВ-приставки)
- **XrayNG** (APK для Android TV): импорт `vless.txt` — основной вариант для ТВ.
- **Hiddify (Android TV-сборка)** / **NekoBox** на TV: `hysteria2-singbox.txt`.
- Проще всего передать ссылку: отправить себе в мессенджер и открыть «Открыть
  с помощью…» на ТВ, либо воспользоваться QR-импортом в приложении
  (QR можно показать с телефона: `qrencode -t ANSIUTF8 "$(cat vless.txt)"`).

## Локальное тестирование (без сервера)

```bash
./tests/smoke.sh          # полный прогон: синтаксис + dry-run x2 (идемпотентность) + add_user
```

Вручную:

```bash
./deploy.sh --dry-run demo          # конфиги и ссылки в output/dryrun-demo/ (адрес-заглушка 203.0.113.10)
./add_user.sh --dry-run "TV-Philips" demo   # добавление устройства в dry-конфиги
xray run -test -config output/dryrun-demo/xray-config.json   # если локально есть xray
jq . output/dryrun-demo/xray-config.json
./deploy.sh --dry-run demo && diff -q output/dryrun-demo/.state/state.json ...  # идемпотентность
```

## Диагностика на сервере

```bash
systemctl status xray hysteria-server ufw
journalctl -u xray -n 50 ; journalctl -u hysteria-server -n 50
ss -tlnp ; ss -ulnp ; ufw status verbose
```

Если провайдер блокирует TCP из вашего региона (известный кейс HostVDS) —
Xray-контур будет «мёртв», а Hysteria (UDP) продолжит работать; это и есть
смысл двух контуров.
