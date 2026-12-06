#!/usr/bin/env bash
# ============================================================================
# auto_vps-vpn — scripts/server/setup_server.sh
#
# Серверная установочная часть. Обычно запускается автоматически из deploy.sh
# по SSH (scp + sudo bash). Ручной запуск (отладка, на самом сервере):
#   sudo env AUTOTP_SNI=www.microsoft.com bash setup_server.sh
#
# Переменные окружения (задаёт deploy.sh):
#   AUTOTP_SNI        SNI/dest для Reality и домен masquerade Hysteria
#                     (по умолчанию www.microsoft.com)
#   AUTOTP_XRAY_PORT  TCP-порт Xray (по умолчанию 443)
#   AUTOTP_HY_PORT    UDP-порт Hysteria2 (по умолчанию 8443)
#   AUTOTP_OBFS       1 — obfuscation salamander (по умолчанию), 0 — без obfs
#   AUTOTP_FORCE      1 — не прерывать работу при конфликте портов
#   AUTOTP_DRY_RUN    1 — ничего не менять в системе, только сгенерировать
#                     конфиги/секреты в AUTOTP_OUT_DIR (для локального теста)
#   AUTOTP_OUT_DIR    каталог артефактов для DRY_RUN
#   AUTOTP_LABEL      подпись-фрагмент ссылок (по умолчанию auto_vps)
#   AUTOVPN_CF_TOKEN  токен Cloudflare Tunnel — включает третий CDN-контур
#                     (wstunnel-cf на 127.0.0.1:8466 + cloudflared); без него
#                     скрипт работает строго по-старому (2 контура)
#   AUTOVPN_CF_DOMAIN публичный поддомен туннеля контура для клиентских артефактов
#
# Идемпотентность:
#   Секреты хранятся в /root/autovpn/state.json (chmod 600) и повторно
#   используются при каждом запуске. Если state.json нет, но конфиги уже
#   существуют (сервер настраивался вручную), секреты «усыновляются» из них.
#
# Результат: последняя строка «###AUTOVPN_RESULT###<compact-json>» —
# deploy.sh разбирает её и строит клиентские ссылки.
# ============================================================================
set -euo pipefail
umask 077

log()  { printf '[setup] %s\n' "$*"; }
warn() { printf '[setup][WARNING] %s\n' "$*" >&2; }
err()  { printf '[setup][ERROR] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
trap 'err "сбой на строке $LINENO: $BASH_COMMAND"' ERR

# ---------------- входные параметры и валидация ----------------
SNI=${AUTOTP_SNI:-www.microsoft.com}
XRAY_PORT=${AUTOTP_XRAY_PORT:-443}
HY_PORT=${AUTOTP_HY_PORT:-8443}
OBFS=${AUTOTP_OBFS:-1}
FORCE=${AUTOTP_FORCE:-0}
DRY_RUN=${AUTOTP_DRY_RUN:-0}
OUT_DIR=${AUTOTP_OUT_DIR:-}
LABEL=${AUTOTP_LABEL:-auto_vps}
CF_TOKEN=${AUTOVPN_CF_TOKEN:-}
CF_DOMAIN=${AUTOVPN_CF_DOMAIN:-}

[[ $SNI  =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || die "некорректный SNI: $SNI"
[[ $XRAY_PORT =~ ^[0-9]+$ ]] && (( XRAY_PORT >= 1 && XRAY_PORT <= 65535 )) || die "некорректный AUTOTP_XRAY_PORT: $XRAY_PORT"
[[ $HY_PORT   =~ ^[0-9]+$ ]] && (( HY_PORT   >= 1 && HY_PORT   <= 65535 )) || die "некорректный AUTOTP_HY_PORT: $HY_PORT"
[[ $OBFS =~ ^[01]$ && $FORCE =~ ^[01]$ && $DRY_RUN =~ ^[01]$ ]] || die "AUTOTP_OBFS/AUTOTP_FORCE/AUTOTP_DRY_RUN должны быть 0 или 1"
[[ $LABEL =~ ^[A-Za-z0-9._-]{1,40}$ ]] || die "некорректный AUTOTP_LABEL: $LABEL"
[[ -z $CF_TOKEN  || $CF_TOKEN  =~ ^[A-Za-z0-9._-]{8,1024}$ ]] || die "некорректный AUTOVPN_CF_TOKEN"
[[ -z $CF_DOMAIN || $CF_DOMAIN =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || die "некорректный AUTOVPN_CF_DOMAIN: $CF_DOMAIN"

XRAY_CONFIG=/usr/local/etc/xray/config.json
HY_DIR=/etc/hysteria
HY_CONFIG=$HY_DIR/config.yaml
HY_CRT=$HY_DIR/hy2.crt
HY_KEY=$HY_DIR/hy2.key
STATE_DIR=/root/autovpn

CFG_XRAY_OUT=$XRAY_CONFIG
CFG_HY_OUT=$HY_CONFIG
CFG_HY_CRT=$HY_CRT
CFG_HY_KEY=$HY_KEY

if [[ $DRY_RUN == 1 ]]; then
  [[ -n $OUT_DIR ]] || die "DRY_RUN=1 требует AUTOTP_OUT_DIR"
  mkdir -p "$OUT_DIR"
  STATE_DIR=$OUT_DIR/.state
  CFG_XRAY_OUT=$OUT_DIR/xray-config.json
  CFG_HY_OUT=$OUT_DIR/hy2-config.yaml
  CFG_HY_CRT=$OUT_DIR/hy2.crt
  CFG_HY_KEY=$OUT_DIR/hy2.key
else
  [[ $(id -u) == 0 ]] || die "нужен root (запускайте через deploy.sh или sudo)"
fi
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
STATE=$STATE_DIR/state.json

# ---------------- вспомогательные функции ----------------

find_xray(){
  XRAY_BIN=""
  if [[ -n ${AUTOTP_XRAY_BIN:-} && -x ${AUTOTP_XRAY_BIN:-} ]]; then XRAY_BIN=$AUTOTP_XRAY_BIN; return 0; fi
  if command -v xray >/dev/null 2>&1; then XRAY_BIN=$(command -v xray); return 0; fi
  local c
  for c in /usr/local/bin/xray "$HOME/.local/bin/xray"; do
    if [[ -x $c ]]; then XRAY_BIN=$c; return 0; fi
  done
  return 0
}

gen_uuid(){
  if [[ -n $XRAY_BIN ]]; then "$XRAY_BIN" uuid
  else uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]' || cat /proc/sys/kernel/random/uuid
  fi
}

gen_shortid(){ openssl rand -hex 8; }
gen_password(){ openssl rand -hex 16; }   # hex -> безопасно для URL без экранирования

x25519_gen(){
  # Генерация пары ключей Reality. На сервере всегда есть xray (устанавливаем раньше).
  # Fallback через openssl — только для локального dry-run без xray.
  local o priv pub tmp
  if [[ -n $XRAY_BIN ]]; then
    o=$("$XRAY_BIN" x25519)
    XRAY_PRIV=$(sed -n 's/^PrivateKey: //p' <<<"$o")
    XRAY_PUB=$(sed -n 's/^Password (PublicKey): //p; s/^PublicKey: //p' <<<"$o")
  else
    tmp=$(mktemp)
    openssl genpkey -algorithm X25519 -out "$tmp"
    priv=$(openssl pkey -in "$tmp" -outform DER | tail -c 32 | base64 | tr -d '\n=' | tr '/+' '_-')
    pub=$(openssl pkey -in "$tmp" -pubout -outform DER | tail -c 32 | base64 | tr -d '\n=' | tr '/+' '_-')
    rm -f "$tmp"
    XRAY_PRIV=$priv; XRAY_PUB=$pub
  fi
  [[ -n $XRAY_PRIV && -n $XRAY_PUB ]] || die "не удалось сгенерировать пару x25519"
}

x25519_pub_from_priv(){
  [[ -n $XRAY_BIN ]] || die "для вывода публичного ключа из приватного нужен xray"
  "$XRAY_BIN" x25519 -i "$1" | sed -n 's/^Password (PublicKey): //p; s/^PublicKey: //p' | head -1
}

# Публичные слушающие порты (адреса не loopback) из ss; argv: режим ss ('-Htln' / '-Hlun')
public_listen_ports(){
  ss "$1" 2>/dev/null | awk '{print $4}' | awk '
    { p=$0; sub(/.*:/,"",p); a=$0; sub(/:[^:]*$/,"",a);
      if (a ~ /^(127\.|\[::1\]$|::1$|localhost$)/) next;
      if (p ~ /^[0-9]+$/) print p }' | sort -un
}

ss_line_for_port(){ # proto(tcp|udp) port -> полная строка ss -p (с процессом), если занят
  local proto=$1 port=$2 opts
  [[ $proto == tcp ]] && opts='-Htlnp' || opts='-Hlunp'
  ss $opts 2>/dev/null | awk -v p=":$port" '$4 ~ p"$"' | head -1
}

check_port(){ # proto port наш_процесс — продолжаем если свободно или занят НАМИ
  local proto=$1 port=$2 svc=$3 line
  line=$(ss_line_for_port "$proto" "$port")
  [[ -z $line ]] && return 0
  if grep -qiw -- "$svc" <<<"$line"; then
    log "порт $port/$proto уже занят нашим сервисом $svc — повторный запуск, ок"
    return 0
  fi
  if [[ $FORCE == 1 ]]; then
    warn "порт $port/$proto занят другим сервисом, продолжаем по --force: $line"
    return 0
  fi
  err   "порт $port/$proto занят другим сервисом: $line"
  die   "выберите другой порт (--xray-port/--hy-port) или удалите конфликтующий сервис; крайний вариант — --force"
}

enable_bbr(){
  local f=/etc/sysctl.d/99-autovpn-bbr.conf
  if [[ $DRY_RUN == 1 ]]; then
    log "ПЛАН: sysctl net.core.default_qdisc=fq, net.ipv4.tcp_congestion_control=bbr (файл $f)"
    return
  fi
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    warn "TCP BBR недоступен в этом ядре — пропускаю"
    return
  fi
  if [[ ! -f $f ]] || ! grep -qw bbr "$f"; then
    printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > "$f"
    log "включён TCP BBR (fq + bbr): $f"
  else
    log "BBR уже настроен: $f"
  fi
  sysctl --system >/dev/null 2>&1 || true
  log "текущие значения: congestion=$(sysctl -n net.ipv4.tcp_congestion_control) qdisc=$(sysctl -n net.core.default_qdisc)"
}

write_xray_unit(){
  # Идемпотентно: пишем unit только если его ещё нет (файл или регистрация в systemd)
  local unit=/etc/systemd/system/xray.service
  if [[ -f $unit ]] || systemctl list-unit-files 2>/dev/null | grep -q '^xray\.service'; then
    return 0
  fi
  cat > "$unit" <<'UNIT'
[Unit]
Description=Xray Service (auto_vps-vpn)
Documentation=https://github.com/xtls
After=network.target nss-lookup.target

[Service]
User=nobody
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
UNIT
  log "записан unit $unit"
}

install_xray(){
  if [[ $DRY_RUN == 1 ]]; then find_xray; return; fi
  find_xray
  if [[ -n $XRAY_BIN ]]; then
    log "Xray уже установлен: $("$XRAY_BIN" version | head -1)"
    write_xray_unit   # бинарник мог достаться без unit (ручная установка/удаление unit)
    return
  fi
  log "установка Xray-core (официальный XTLS/Xray-install)..."
  if curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o /tmp/autovpn-xray-install.sh \
     && bash /tmp/autovpn-xray-install.sh @ install; then
    find_xray; [[ -n $XRAY_BIN ]] && return
  fi
  warn "официальный установщик не удался — ставлю бинарник последнего релиза с GitHub вручную"
  local json tag url tmpd
  json=$(curl -fsSL https://api.github.com/repos/XTLS/Xray-core/releases/latest) || die "не удалось получить информацию о релизе Xray"
  tag=$(jq -r .tag_name <<<"$json")
  url=$(jq -r '.assets[].browser_download_url' <<<"$json" | grep -E 'xray-linux-64\.zip$' | head -1)
  [[ -n $url ]] || die "не найден релизный архив xray-linux-64.zip (тег $tag)"
  tmpd=$(mktemp -d)
  curl -fL --retry 3 "$url" -o "$tmpd/xray.zip" || { rm -rf "$tmpd"; die "не удалось скачать Xray"; }
  unzip -o -q "$tmpd/xray.zip" -d "$tmpd" xray || true
  install -m 755 "$tmpd/xray" /usr/local/bin/xray
  rm -rf "$tmpd"
  mkdir -p /usr/local/etc/xray
  write_xray_unit
  find_xray; [[ -n $XRAY_BIN ]] || die "Xray не установлен"
  log "Xray $tag установлен вручную"
}

write_hysteria_unit(){
  # Идемпотентно: пишем unit только если он ещё не зарегистрирован
  local unit=/etc/systemd/system/hysteria-server.service
  if [[ -f $unit ]] || systemctl list-unit-files 2>/dev/null | grep -q '^hysteria-server'; then
    return 0
  fi
  cat > "$unit" <<'UNIT'
[Unit]
Description=Hysteria 2 server (auto_vps-vpn)
After=network-online.target

[Service]
ExecStart=/usr/local/bin/hysteria server -c /etc/hysteria/config.yaml
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT
  log "записан unit $unit"
}

install_hysteria(){
  if [[ $DRY_RUN == 1 ]]; then return; fi
  if command -v hysteria >/dev/null 2>&1 || systemctl list-unit-files 2>/dev/null | grep -q '^hysteria-server'; then
    log "Hysteria уже установлена: $(hysteria version 2>/dev/null | sed -n 's/.*Hysteria \([0-9][^ ]*\).*/\1/p' | head -1)"
    write_hysteria_unit   # бинарник мог достаться без unit — иначе enable/restart упадёт
    return
  fi
  log "установка Hysteria2 (последний релиз HyNetworks/hysteria)..."
  local json tag url ver
  # Основной путь: официальный релизный бинарник + собственный unit (порядок субкоманды проверен:
  # «hysteria server -c ...», обратный порядок = FATAL без внятной ошибки).
  if json=$(curl -fsSL https://api.github.com/repos/HyNetworks/hysteria/releases/latest); then
    tag=$(jq -r .tag_name <<<"$json")
    url=$(jq -r '.assets[].browser_download_url' <<<"$json" | grep -E 'hysteria-linux-amd64$' | grep -v 'geo\|sha256' | head -1)
  else
    json=""; tag=""; url=""
  fi
  if [[ -n $url ]]; then
    curl -fL --retry 3 "$url" -o /usr/local/bin/hysteria || die "не удалось скачать Hysteria ($url)"
    chmod 755 /usr/local/bin/hysteria
    ver=$tag
  else
    warn "релиз с GitHub недоступен — пробую официальный get.hy2.sh"
    curl -fsSL https://get.hy2.sh/ | bash || die "не удалось установить Hysteria2 ни одним способом"
    ver="(get.hy2.sh)"
  fi
  mkdir -p "$HY_DIR"
  write_hysteria_unit
  log "Hysteria установлена ($ver), unit hysteria-server.service"
}

# ---------------- третий CDN-контур: Cloudflare Tunnel + wstunnel ----------------
# Включается только при AUTOVPN_CF_TOKEN. Серверная часть: wstunnel-cf со
# секретным префиксом пути (-r <ws_prefix>) на ws://127.0.0.1:8466 (строго loopback,
# restrict-to 22/443) + cloudflared (исходящий QUIC/HTTP2 к Cloudflare — UFW не трогается).
# Клиент добирается до сервера через публичный edge: wss://<cf_domain>:443/<ws_prefix>/...
CF_ENABLED=0
CF_PORT=8466
WS_PREFIX=""

ensure_ws_prefix(){
  WS_PREFIX=$(jq -r '.ws_prefix // empty' "$STATE" 2>/dev/null || true)
  if [[ -z $WS_PREFIX ]]; then
    WS_PREFIX=$(openssl rand -hex 16)
    local tmp="$STATE.autovpn.tmp"
    jq --arg wp "$WS_PREFIX" '. + {ws_prefix: $wp}' "$STATE" > "$tmp" \
      || die "не удалось добавить ws_prefix в $STATE"
    mv "$tmp" "$STATE"; chmod 600 "$STATE"
    log "сгенерирован новый ws_prefix для CDN-контура (сохранён в state.json)"
  else
    log "ws_prefix переиспользован из state.json (идемпотентный запуск)"
  fi
}

install_wstunnel(){
  if [[ -x /usr/local/bin/wstunnel ]]; then
    log "wstunnel уже установлен: $(/usr/local/bin/wstunnel --version 2>/dev/null | head -1)"
    return
  fi
  if [[ $DRY_RUN == 1 ]]; then
    log "ПЛАН: установить wstunnel (релиз erebe/wstunnel, linux_amd64) в /usr/local/bin/wstunnel"
    return
  fi
  log "установка wstunnel (официальный релиз erebe/wstunnel)..."
  local json tag url tmpd
  json=$(curl -fsSL https://api.github.com/repos/erebe/wstunnel/releases/latest) \
    || die "не удалось получить информацию о релизе wstunnel"
  tag=$(jq -r .tag_name <<<"$json")
  url=$(jq -r '.assets[].browser_download_url' <<<"$json" | grep -E '_linux_amd64\.tar\.gz$' | head -1)
  [[ -n $url ]] || die "не найден релизный архив wstunnel linux_amd64.tar.gz (тег $tag)"
  tmpd=$(mktemp -d)
  curl -fL --retry 3 "$url" -o "$tmpd/wstunnel.tgz" || { rm -rf "$tmpd"; die "не удалось скачать wstunnel"; }
  tar -xzf "$tmpd/wstunnel.tgz" -C "$tmpd" wstunnel || { rm -rf "$tmpd"; die "не удалось распаковать wstunnel"; }
  install -m 755 "$tmpd/wstunnel" /usr/local/bin/wstunnel
  rm -rf "$tmpd"
  log "wstunnel $tag установлен в /usr/local/bin/wstunnel"
}

install_cloudflared_service(){
  if ! command -v cloudflared >/dev/null 2>&1; then
    if [[ $DRY_RUN == 1 ]]; then
      log "ПЛАН: установить cloudflared (релиз cloudflare/cloudflared, cloudflared-linux-amd64.deb)"
    else
      log "установка cloudflared (последний релиз cloudflare/cloudflared)..."
      if curl -fL --retry 3 https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb -o /tmp/autovpn-cloudflared.deb \
         && DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/autovpn-cloudflared.deb >/dev/null; then
        rm -f /tmp/autovpn-cloudflared.deb
      else
        rm -f /tmp/autovpn-cloudflared.deb
        curl -fL --retry 3 https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -o /tmp/autovpn-cloudflared \
          && install -m 755 /tmp/autovpn-cloudflared /usr/local/bin/cloudflared \
          && rm -f /tmp/autovpn-cloudflared \
          || die "не удалось установить cloudflared"
      fi
    fi
  else
    log "cloudflared уже установлен: $(cloudflared --version 2>/dev/null | head -1)"
  fi
  if systemctl list-unit-files 2>/dev/null | grep -q '^cloudflared'; then
    log "служба cloudflared уже зарегистрирована — токен не переустанавливаю"
  elif [[ $DRY_RUN == 1 ]]; then
    log "ПЛАН: cloudflared service install <токен> (регистрация службы по токену)"
  else
    log "регистрация службы cloudflared по токену..."
    cloudflared service install "$CF_TOKEN" || die "cloudflared service install не удался"
  fi
}

write_wstunnel_cf_unit(){
  if [[ $DRY_RUN == 1 ]]; then
    log "ПЛАН: unit wstunnel-cf.service: wstunnel server ws://127.0.0.1:$CF_PORT --restrict-to 127.0.0.1:443 --restrict-to 127.0.0.1:22 -r <секретный префикс> (секретный префикс пути)"
    return
  fi
  cat > /etc/systemd/system/wstunnel-cf.service <<UNIT
[Unit]
Description=wstunnel server for Cloudflare Tunnel (auto_vps-vpn)
After=network-online.target

[Service]
ExecStart=/usr/local/bin/wstunnel server ws://127.0.0.1:$CF_PORT --restrict-to 127.0.0.1:443 --restrict-to 127.0.0.1:22 -r $WS_PREFIX
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
  log "записан /etc/systemd/system/wstunnel-cf.service (слушает строго 127.0.0.1:$CF_PORT)"
}

setup_cf_contour(){
  if [[ -z $CF_TOKEN ]]; then
    log "CDN-контур не запрошен (AUTOVPN_CF_TOKEN пуст) — строгая старая схема: 2 контура"
    return
  fi
  ensure_ws_prefix
  install_wstunnel
  write_wstunnel_cf_unit
  install_cloudflared_service
  if [[ $DRY_RUN == 1 ]]; then
    log "ПЛАН: enable + restart cloudflared и wstunnel-cf; проверка слушания 127.0.0.1:$CF_PORT"
  else
    systemctl daemon-reload
    systemctl enable cloudflared  >/dev/null 2>&1 || warn "не удалось enable cloudflared"
    systemctl enable wstunnel-cf  >/dev/null 2>&1 || warn "не удалось enable wstunnel-cf"
    systemctl restart cloudflared || warn "не удалось restart cloudflared"
    systemctl restart wstunnel-cf || die "не удалось restart wstunnel-cf"
    sleep 1
    systemctl is-active --quiet wstunnel-cf || { journalctl -u wstunnel-cf -n 15 --no-pager >&2 || true; die "служба wstunnel-cf не активна"; }
    local ok=0
    for _ in 1 2 3 4 5; do
      ss -Htln | awk -v p=":$CF_PORT" '$4 ~ p"$"' | grep -q . && { ok=1; break; }
      sleep 1
    done
    [[ $ok == 1 ]] || die "wstunnel-cf не слушает 127.0.0.1:$CF_PORT"
    log "wstunnel-cf активен, слушает 127.0.0.1:$CF_PORT (restrict-to 22/443)"
  fi
  CF_ENABLED=1
}

# ---------------- секреты: state.json / усыновление существующих конфигов ----------------
XRAY_UUID=""; XRAY_PRIV=""; XRAY_PUB=""; XRAY_SID=""
HY_AUTH=""; HY_OBFS_PW=""
REUSED_XRAY=0; REUSED_HY=0

adopt_xray(){
  [[ -f $XRAY_CONFIG ]] || return 1
  local u priv sid pub
  u=$(jq -r '.inbounds[0].settings.clients[0].id // empty' "$XRAY_CONFIG" 2>/dev/null) || return 1
  priv=$(jq -r '.inbounds[0].streamSettings.realitySettings.privateKey // empty' "$XRAY_CONFIG" 2>/dev/null) || return 1
  sid=$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // empty' "$XRAY_CONFIG" 2>/dev/null) || return 1
  [[ -n $u && -n $priv && -n $sid ]] || return 1
  pub=$(x25519_pub_from_priv "$priv") || return 1
  XRAY_UUID=$u; XRAY_PRIV=$priv; XRAY_SID=$sid; XRAY_PUB=$pub
}

adopt_hy(){
  [[ -f $HY_CONFIG ]] || return 1
  HY_AUTH=$(awk '/^auth:/{f=1;next} f && /^[[:space:]]*password:/{v=$2; gsub(/"/,"",v); print v; exit}' "$HY_CONFIG" 2>/dev/null || true)
  HY_OBFS_PW=$(awk '/^obfs:/{f=1} f && /^[[:space:]]+password:/{v=$2; gsub(/"/,"",v); print v; exit}' "$HY_CONFIG" 2>/dev/null || true)
  [[ -n $HY_AUTH ]]
}

load_or_create_secrets(){
  if [[ -f $STATE ]]; then
    XRAY_UUID=$(jq -r .xray_uuid "$STATE"); XRAY_PRIV=$(jq -r .xray_private "$STATE")
    XRAY_PUB=$(jq -r .xray_public "$STATE"); XRAY_SID=$(jq -r .xray_shortid "$STATE")
    HY_AUTH=$(jq -r .hy_auth "$STATE");     HY_OBFS_PW=$(jq -r '.hy_obfs_pw // ""' "$STATE")
    REUSED_XRAY=1; REUSED_HY=1
    log "секреты повторно используются из $STATE (идемпотентный запуск)"
    return
  fi
  log "state.json нет — усердно ищу существующие конфиги, чтобы не менять действующие ключи..."
  if adopt_xray; then
    REUSED_XRAY=1; log "Xray-секреты усыновлены из действующего $XRAY_CONFIG"
  else
    XRAY_UUID=$(gen_uuid); x25519_gen; XRAY_SID=$(gen_shortid)
    log "сгенерированы новые Xray-секреты"
  fi
  if adopt_hy; then
    REUSED_HY=1; log "Hysteria-пароли усыновлены из действующего $HY_CONFIG"
    if [[ $OBFS == 1 && -z $HY_OBFS_PW ]]; then
      HY_OBFS_PW=$(gen_password)
      warn "сервер ранее работал без obfs, а теперь obfs включён — СТАРЫE hysteria2-ссылки без obfs перестанут работать!"
    fi
  else
    HY_AUTH=$(gen_password)
    [[ $OBFS == 1 ]] && HY_OBFS_PW=$(gen_password) || HY_OBFS_PW=""
    log "сгенерированы новые Hysteria-секреты"
  fi
  jq -n --arg u "$XRAY_UUID" --arg pr "$XRAY_PRIV" --arg pu "$XRAY_PUB" --arg sid "$XRAY_SID" \
        --arg auth "$HY_AUTH" --arg obfs "$HY_OBFS_PW" --arg sni "$SNI" \
        --argjson xp "$XRAY_PORT" --argjson hp "$HY_PORT" --argjson obfs_on "$OBFS" \
        --arg created "$(date -Is)" \
        '{xray_uuid:$u, xray_private:$pr, xray_public:$pu, xray_shortid:$sid,
          hy_auth:$auth, hy_obfs_pw:$obfs, sni:$sni, xray_port:$xp, hy_port:$hp, obfs:$obfs_on, created:$created}' > "$STATE"
  chmod 600 "$STATE"
}

# ---------------- Xray ----------------
write_xray_config(){
  local tmp="$CFG_XRAY_OUT.autovpn.json"
  jq -n \
    --arg uuid "$XRAY_UUID" --argjson port "$XRAY_PORT" --arg sni "$SNI" \
    --arg priv "$XRAY_PRIV" --arg sid "$XRAY_SID" \
    '{
      log: {loglevel: "warning"},
      inbounds: [{
        listen: "0.0.0.0",
        port: $port,
        protocol: "vless",
        settings: {clients: [{id: $uuid, flow: "xtls-rprx-vision"}], decryption: "none"},
        streamSettings: {
          network: "tcp",
          security: "reality",
          realitySettings: {
            show: false,
            dest: "\($sni):443",
            xver: 0,
            serverNames: [$sni],
            privateKey: $priv,
            shortIds: [$sid]
          }
        },
        sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
      }],
      outbounds: [{protocol: "freedom", tag: "direct"}]
    }' > "$tmp" || die "jq не смог собрать config.json"
  # Повторный запуск: сохраняем дополнительных клиентов, добавленных add_user.sh
  # (иначе перегенерация конфига молча удалила бы их). Дубли исключаются unique_by(.id).
  if [[ $DRY_RUN != 1 && -f $CFG_XRAY_OUT ]]; then
    local extra
    extra=$(jq -c '.inbounds[0].settings.clients // []' "$CFG_XRAY_OUT" 2>/dev/null || echo '[]')
    jq --argjson extra "$extra" \
      '.inbounds[0].settings.clients = ((.inbounds[0].settings.clients + $extra) | unique_by(.id))' \
      "$tmp" > "$tmp.merge" && mv "$tmp.merge" "$tmp"
  fi
  if [[ -n $XRAY_BIN ]]; then
    if ! "$XRAY_BIN" run -test -config "$tmp" >/dev/null; then
      rm -f "$tmp"; die "xray -test отверг новый config.json"
    fi
  fi
  if [[ $DRY_RUN != 1 && -f $CFG_XRAY_OUT ]]; then
    cp -a "$CFG_XRAY_OUT" "$CFG_XRAY_OUT.bak.$(date +%s)"
  fi
  mv "$tmp" "$CFG_XRAY_OUT"
  if [[ $DRY_RUN != 1 ]]; then
    # xray.service работает под User=nobody — конфиг должен быть читаем сервисом,
    # иначе root:root 600 ломает запуск (EACCES) на чистом сервере.
    chown nobody "$CFG_XRAY_OUT" 2>/dev/null || true
  fi
  chmod 600 "$CFG_XRAY_OUT"
  log "записан $CFG_XRAY_OUT"
  if [[ $DRY_RUN == 1 ]]; then return; fi
  systemctl daemon-reload
  systemctl enable xray >/dev/null 2>&1 || warn "не удалось enable xray"
  systemctl restart xray
  sleep 1
  systemctl is-active --quiet xray || { journalctl -u xray -n 15 --no-pager >&2 || true; die "служба xray не активна"; }
  local ok=0
  for _ in 1 2 3 4 5; do
    ss -Htln | awk -v p=":$XRAY_PORT" '$4 ~ p"$"' | grep -q . && { ok=1; break; }
    sleep 1
  done
  [[ $ok == 1 ]] || die "xray не слушает $XRAY_PORT/tcp"
  log "служба xray активна, слушает $XRAY_PORT/tcp"
}

# ---------------- Hysteria 2 ----------------
ensure_hy_cert(){
  if [[ -f $CFG_HY_CRT && -f $CFG_HY_KEY ]]; then
    log "самоподписанный сертификат уже существует — переиспользую"
  else
    # ECDSA P-256 принципиально: с Ed25519-сертификатом Hy>=2.11 ломается
    # Chrome-подобный QUIC-хендшейк (Chrome не предлагает Ed25519). 10 лет.
    mkdir -p "$(dirname "$CFG_HY_CRT")"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout "$CFG_HY_KEY" -out "$CFG_HY_CRT" -days 3650 \
      -subj "/CN=$SNI" -addext "subjectAltName=DNS:$SNI" >/dev/null 2>&1 \
      || die "не удалось сгенерировать самоподписанный сертификат"
    chmod 600 "$CFG_HY_CRT" "$CFG_HY_KEY"
    log "сгенерирован самоподписанный ECDSA-P256 сертификат на 10 лет (CN=$SNI)"
  fi
  HY_PIN=$(openssl x509 -in "$CFG_HY_CRT" -noout -fingerprint -sha256 | sed -E 's/^.*=//; s/://g')
  [[ $HY_PIN =~ ^[0-9A-F]{64}$ ]] || die "не удалось вычислить pinSHA256"
}

write_hy_config(){
  mkdir -p "$(dirname "$CFG_HY_OUT")"
  local tmp="$CFG_HY_OUT.autovpn.tmp"
  {
    echo "# auto_vps-vpn: Hysteria 2 server (схема проверена на hysteria 2.14:"
    echo "# auth:{type:password}, masquerade:{type:proxy}; НЕ users:)"
    echo "listen: \":$HY_PORT\""
    echo "tls:"
    echo "  cert: $CFG_HY_CRT"
    echo "  key: $CFG_HY_KEY"
    echo "auth:"
    echo "  type: password"
    echo "  password: \"$HY_AUTH\""
    echo "masquerade:"
    echo "  type: proxy"
    echo "  proxy:"
    echo "    url: https://$SNI"
    echo "    rewriteHost: true"
    if [[ $OBFS == 1 ]]; then
      echo "obfs:"
      echo "  type: salamander"
      echo "  salamander:"
      echo "    password: $HY_OBFS_PW"
    fi
  } > "$tmp"
  if [[ $DRY_RUN != 1 && -f $CFG_HY_OUT ]]; then
    cp -a "$CFG_HY_OUT" "$CFG_HY_OUT.bak.$(date +%s)"
  fi
  mv "$tmp" "$CFG_HY_OUT"
  chmod 600 "$CFG_HY_OUT"
  log "записан $CFG_HY_OUT"
  if [[ $DRY_RUN == 1 ]]; then return; fi
  systemctl daemon-reload
  systemctl enable hysteria-server >/dev/null 2>&1 || warn "не удалось enable hysteria-server"
  systemctl restart hysteria-server
  sleep 1
  systemctl is-active --quiet hysteria-server || { journalctl -u hysteria-server -n 15 --no-pager >&2 || true; die "служба hysteria-server не активна"; }
  local ok=0
  for _ in 1 2 3 4 5; do
    ss -Hlun | awk -v p=":$HY_PORT" '$4 ~ p"$"' | grep -q . && { ok=1; break; }
    sleep 1
  done
  [[ $ok == 1 ]] || die "hysteria не слушает $HY_PORT/udp"
  log "служба hysteria-server активна, слушает $HY_PORT/udp"
}

enable_fail2ban(){
  if [[ $DRY_RUN == 1 ]]; then
    log "ПЛАН: установить и включить fail2ban (защита sshd по умолчанию)"
    return
  fi
  if ! command -v fail2ban >/dev/null 2>&1; then
    apt-get install -y -qq fail2ban >/dev/null 2>&1 \
      || { warn "не удалось установить fail2ban — пропускаю"; return; }
  fi
  systemctl enable --now fail2ban >/dev/null 2>&1 \
    || warn "не удалось включить fail2ban — проверьте вручную"
  log "fail2ban включён (stock-конфиг, jail sshd активен по умолчанию)"
}

# ---------------- UFW ----------------
SSH_PORTS=""; KEEP_TCP=""; KEEP_UDP=""; UFW_SUMMARY=""

configure_ufw(){
  local line port p
  # 1) Все SSH-порты этого сервера (вдруг sshd на нестандартном порту)
  SSH_PORTS="22"
  while read -r line; do
    port=${line##*:}
    [[ $port =~ ^[0-9]+$ ]] && SSH_PORTS="$SSH_PORTS $port"
  done < <(ss -Htlnp 2>/dev/null | grep -iw sshd | awk '{print $4}')
  # порт, на который реально пришёл это SSH-соединение (страховка)
  p=${SSH_CONNECTION:-}; p=${p##* }
  [[ $p =~ ^[0-9]+$ ]] && SSH_PORTS="$SSH_PORTS $p"
  SSH_PORTS=$(tr ' ' '\n' <<<"$SSH_PORTS" | grep -E '^[0-9]+$' | sort -un | tr '\n' ' ')
  log "SSH-порты сервера: $SSH_PORTS"

  # 2) Существующие публичные слушатели (wstunnel и пр.) — НЕ должны быть блокированы
  KEEP_TCP=$(public_listen_ports -Htln | awk -v x="$XRAY_PORT" -v ssh="$SSH_PORTS" '
    BEGIN{n=split(ssh,a," "); for(i=1;i<=n;i++) skip[a[i]]=1; skip[x]=1} !($0 in skip)')
  KEEP_UDP=$(public_listen_ports -Hlun | awk -v x="$HY_PORT" 'BEGIN{skip[x]=1} !($0 in skip)')
  log "существующие публичные TCP-слушатели (будут разрешены): $(tr '\n' ' ' <<<"$KEEP_TCP")"
  log "существующие публичные UDP-слушатели (будут разрешены): $(tr '\n' ' ' <<<"$KEEP_UDP")"

  if [[ $DRY_RUN == 1 ]]; then
    for p in $SSH_PORTS; do  log "ПЛАН ufw: allow ${p}/tcp  (SSH)"; done
    for p in $KEEP_TCP; do   log "ПЛАН ufw: allow ${p}/tcp  (существующий сервис)"; done
    for p in $KEEP_UDP; do   log "ПЛАН ufw: allow ${p}/udp  (существующий сервис)"; done
    log "ПЛАН ufw: allow ${XRAY_PORT}/tcp (Xray Reality); allow ${HY_PORT}/udp (Hysteria2)"
    log "ПЛАН ufw: default deny incoming; default allow outgoing; enable"
    UFW_SUMMARY="dry-run"
    return
  fi
  command -v ufw >/dev/null 2>&1 || die "ufw не установлен (должен был поставиться на шаге apt)"
  # Сначала ВСЕ allow, и только потом enable — чтобы не отрезать себя.
  for p in $SSH_PORTS; do  ufw allow "${p}/tcp" comment 'auto_vps-vpn SSH' >/dev/null; done
  for p in $KEEP_TCP; do   ufw allow "${p}/tcp" comment 'auto_vps-vpn существующий TCP' >/dev/null; done
  for p in $KEEP_UDP; do   ufw allow "${p}/udp" comment 'auto_vps-vpn существующий UDP' >/dev/null; done
  ufw allow "${XRAY_PORT}/tcp" comment 'auto_vps-vpn Xray Reality' >/dev/null
  ufw allow "${HY_PORT}/udp"   comment 'auto_vps-vpn Hysteria2' >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  if ! ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw --force enable >/dev/null
    log "UFW включён"
  else
    log "UFW уже был включён — правила обновлены"
  fi
  UFW_SUMMARY=$(ufw status | grep -Ev '^Status' | sed 's/  */ /g' | paste -sd '; ' -)
}

# ---------------- основная последовательность ----------------
log "=== auto_vps-vpn setup: host=$(hostname) SNI=$SNI xray=:$XRAY_PORT/tcp hy2=:$HY_PORT/udp obfs=$OBFS dry_run=$DRY_RUN ==="

if [[ $DRY_RUN != 1 ]]; then
  export DEBIAN_FRONTEND=noninteractive
  ID_PRESET=""
  if [[ -f /etc/os-release ]]; then . /etc/os-release; ID_PRESET=${ID:-}; fi
  log "ОС: ${ID_PRESET:-unknown} ${VERSION_ID:-}"
  log "apt-get update + установка базовых пакетов..."
  apt-get update -y -qq || warn "apt-get update вернул ненулевой код (возможно, свежие списки)"
  apt-get install -y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    ca-certificates curl uuid-runtime jq openssl python3 ufw unzip || die "apt-get install завершился с ошибкой"
fi

enable_bbr
find_xray

# Конфликты целевых портов (до запуска наших служб; наши собственные перезапускаемые службы — ок)
check_port tcp "$XRAY_PORT" xray
check_port udp "$HY_PORT" hysteria

install_xray
install_hysteria
load_or_create_secrets
write_xray_config
ensure_hy_cert
write_hy_config
enable_fail2ban
configure_ufw
setup_cf_contour

XRAY_VER=""; HY_VER=""
[[ -n $XRAY_BIN ]] && XRAY_VER=$("$XRAY_BIN" version | head -1)
command -v hysteria >/dev/null 2>&1 && HY_VER=$(hysteria version 2>/dev/null | sed -n 's/.*Hysteria \([0-9][^ ]*\).*/\1/p' | head -1)

# Реальный адрес, к которому подключаются клиенты (из нашего SSH-соединения;
# fallback — первый не-локальный адрес интерфейсов). Нужен для клиентских ссылок.
LINK_HOST=${SSH_CONNECTION:-}
LINK_HOST=$(awk '{print $3}' <<<"$LINK_HOST")
if ! grep -Eq '^[0-9.]+$' <<<"$LINK_HOST" || [[ $LINK_HOST == 127.* ]]; then
  LINK_HOST=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -Ev '^127\.|^::1$|^$' | head -1)
fi
[[ -n $LINK_HOST ]] || LINK_HOST=$SNI

RESULT_JSON=$(jq -nc \
  --arg xray_uuid "$XRAY_UUID" --arg xray_public "$XRAY_PUB" --arg xray_shortid "$XRAY_SID" \
  --arg sni "$SNI" --arg hy_auth "$HY_AUTH" --arg hy_obfs_pw "$HY_OBFS_PW" --arg hy_pin "$HY_PIN" \
  --arg label "$LABEL" --arg xray_ver "$XRAY_VER" --arg hy_ver "$HY_VER" \
  --arg ssh_ports "$(tr '\n' ' ' <<<"$SSH_PORTS")" \
  --arg keep_tcp "$(tr '\n' ' ' <<<"$KEEP_TCP")" --arg keep_udp "$(tr '\n' ' ' <<<"$KEEP_UDP")" \
  --arg ufw "$UFW_SUMMARY" --arg created "$(date -Is)" \
  --argjson xray_port "$XRAY_PORT" --argjson hy_port "$HY_PORT" --argjson obfs "$OBFS" \
  --argjson dry_run "$DRY_RUN" --argjson reused_xray "$REUSED_XRAY" --argjson reused_hy "$REUSED_HY" \
  --arg config_xray_b64 "$(base64 -w0 "$CFG_XRAY_OUT")" \
  --arg config_hy_b64 "$(base64 -w0 "$CFG_HY_OUT")" \
  --arg link_host "$LINK_HOST" \
  --arg cf_domain "$CF_DOMAIN" --arg ws_prefix "$WS_PREFIX" --argjson cf_enabled "$CF_ENABLED" \
  '{xray_uuid:$xray_uuid, xray_public:$xray_public, xray_shortid:$xray_shortid, sni:$sni,
    hy_auth:$hy_auth, hy_obfs_pw:$hy_obfs_pw, hy_pin:$hy_pin, label:$label,
    xray_port:$xray_port, hy_port:$hy_port, obfs:$obfs, xray_ver:$xray_ver, hy_ver:$hy_ver,
    ssh_ports:$ssh_ports, keep_tcp:$keep_tcp, keep_udp:$keep_udp, ufw:$ufw, created:$created,
    dry_run:$dry_run, reused_xray:$reused_xray, reused_hy:$reused_hy, link_host:$link_host,
    cf_enabled:$cf_enabled, cf_domain:$cf_domain, ws_prefix:$ws_prefix,
    config_xray_b64:$config_xray_b64, config_hy_b64:$config_hy_b64}')

echo "###AUTOVPN_RESULT###$RESULT_JSON"
log "готово"
