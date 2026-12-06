#!/usr/bin/env bash
# ============================================================================
# auto_vps-vpn — scripts/server/add_user_server.sh
#
# Добавление нового пользователя/устройства на уже настроенном сервере.
# Запускается локальным add_user.sh по SSH (scp + sudo bash).
#
#   1) Генерирует новый UUID и добавляет его в clients Xray (VLESS Reality) —
#      с бэкапом config.json, проверкой «xray run -test» и перезапуском службы.
#   2) Hysteria 2 (v2.x, auth=один общий пароль) новых пользователей не имеет —
#      для hy2 просто выдаётся действующая конфигурация с новым именем устройства.
#
# Идемпотентность/безопасность:
#   - перед записью конфиг бэкапится (config.json.bak.<ts>);
#   - если «xray run -test» отверг новый конфиг — откат, служба не трогается;
#   - реестр устройств: /root/autovpn/users.json.
#
# Окружение: AUTOTP_LABEL (метка устройства, обязательна),
#            AUTOTP_DRY_RUN/AUTOTP_OUT_DIR — сухой локальный режим.
# Результат: «###AUTOVPN_RESULT###<json>» — та же схема, что у setup_server.sh,
#            плюс new_uuid, clients_total, device_label.
# ============================================================================
set -euo pipefail
umask 077

log()  { printf '[add-user] %s\n' "$*"; }
warn() { printf '[add-user][WARNING] %s\n' "$*" >&2; }
err()  { printf '[add-user][ERROR] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
trap 'err "сбой на строке $LINENO: $BASH_COMMAND"' ERR

LABEL=${AUTOTP_LABEL:?метка устройства обязательна (AUTOTP_LABEL)}
DRY_RUN=${AUTOTP_DRY_RUN:-0}
OUT_DIR=${AUTOTP_OUT_DIR:-}

[[ $LABEL =~ ^[A-Za-z0-9._-]{1,40}$ ]] || die "некорректная метка устройства: $LABEL"

XRAY_CONFIG=/usr/local/etc/xray/config.json
HY_CONFIG=/etc/hysteria/config.yaml
HY_CRT=/etc/hysteria/hy2.crt
STATE_DIR=/root/autovpn

if [[ $DRY_RUN == 1 ]]; then
  [[ -n $OUT_DIR ]] || die "DRY_RUN=1 требует AUTOTP_OUT_DIR"
  STATE_DIR=$OUT_DIR/.state
  XRAY_CONFIG=$OUT_DIR/xray-config.json
  HY_CONFIG=$OUT_DIR/hy2-config.yaml
  HY_CRT=$OUT_DIR/hy2.crt
else
  [[ $(id -u) == 0 ]] || die "нужен root (запускайте через add_user.sh или sudo)"
fi
STATE=$STATE_DIR/state.json
USERS=$STATE_DIR/users.json

find_xray(){
  XRAY_BIN=""
  if command -v xray >/dev/null 2>&1; then XRAY_BIN=$(command -v xray); return 0; fi
  local c
  for c in /usr/local/bin/xray "$HOME/.local/bin/xray"; do
    if [[ -x $c ]]; then XRAY_BIN=$c; return 0; fi
  done
  return 0
}
find_xray
[[ -n $XRAY_BIN || $DRY_RUN == 1 ]] || die "xray не найден на сервере — сначала выполните deploy.sh"
[[ -n $XRAY_BIN ]] || warn "dry-run без xray: UUID генерирую без xray, валидацию config.json пропускаю"

gen_uuid(){
  if [[ -n $XRAY_BIN ]]; then "$XRAY_BIN" uuid
  else uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]' || cat /proc/sys/kernel/random/uuid
  fi
}
x25519_pub_from_priv(){ "$XRAY_BIN" x25519 -i "$1" | sed -n 's/^Password (PublicKey): //p; s/^PublicKey: //p' | head -1; }

# ---------- источник конфигурации: state.json или действующие конфиги ----------
XRAY_PRIV=""; XRAY_PUB=""; XRAY_SID=""; XRAY_PORT=443
HY_AUTH=""; HY_OBFS_PW=""; HY_PIN=""; HY_PORT=8443; SNI=""; OBFS=0

if [[ -f $STATE ]]; then
  XRAY_PRIV=$(jq -r .xray_private "$STATE")
  XRAY_PUB=$(jq -r .xray_public "$STATE"); XRAY_SID=$(jq -r .xray_shortid "$STATE")
  XRAY_PORT=$(jq -r .xray_port "$STATE");  HY_PORT=$(jq -r .hy_port "$STATE")
  HY_AUTH=$(jq -r .hy_auth "$STATE");      HY_OBFS_PW=$(jq -r '.hy_obfs_pw // ""' "$STATE")
  SNI=$(jq -r .sni "$STATE");              OBFS=$(jq -r '.obfs // 0' "$STATE")
  log "использую секреты из $STATE"
elif jq -e '.inbounds[0].streamSettings.realitySettings' "$XRAY_CONFIG" >/dev/null 2>&1; then
  log "state.json нет — вычитываю параметры из действующего $XRAY_CONFIG"
  XRAY_PRIV=$(jq -r '.inbounds[0].streamSettings.realitySettings.privateKey' "$XRAY_CONFIG")
  XRAY_SID=$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // ""' "$XRAY_CONFIG")
  XRAY_PORT=$(jq -r '.inbounds[0].port // 443' "$XRAY_CONFIG")
  SNI=$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // ""' "$XRAY_CONFIG")
  [[ -n $XRAY_PRIV ]] || die "в конфиге нет privateKey — сервер, похоже, не настраивался этим проектом"
  XRAY_PUB=$(x25519_pub_from_priv "$XRAY_PRIV")
  XRAY_SID=$(grep -Eo '^[0-9a-f]{2,16}$' <<<"$XRAY_SID" || true)
else
  die "ни $STATE, ни действующего Reality-конфига Xray нет — сначала выполните deploy.sh"
fi

if [[ -f $HY_CONFIG ]]; then
  HY_AUTH=$(awk '/^auth:/{f=1;next} f && /^[[:space:]]*password:/{v=$2; gsub(/"/,"",v); print v; exit}' "$HY_CONFIG" || true)
  HY_OBFS_PW=$(awk '/^obfs:/{f=1} f && /^[[:space:]]+password:/{v=$2; gsub(/"/,"",v); print v; exit}' "$HY_CONFIG" || true)
  HY_PORT_RAW=$(awk '/^listen:/{line=$0; gsub(/[^0-9]/,"",line); print line; exit}' "$HY_CONFIG" || true)
  [[ $HY_PORT_RAW =~ ^[0-9]+$ ]] && HY_PORT=$HY_PORT_RAW
  [[ -n $HY_AUTH ]] || warn "в $HY_CONFIG не найден пароль auth — выдам Xray-ссылку без Hysteria"
  [[ -n $HY_OBFS_PW ]] && OBFS=1
  if [[ -f $HY_CRT ]]; then
    HY_PIN=$(openssl x509 -in "$HY_CRT" -noout -fingerprint -sha256 | sed -E 's/^.*=//; s/://g')
  fi
  [[ -z $SNI ]] && SNI=$(awk '/url:/{print $2; exit}' "$HY_CONFIG" | sed 's|https://||')
fi

# ---------- новый клиент Xray ----------
NEW_UUID=$(gen_uuid)
TMP=$XRAY_CONFIG.autovpn.json
jq --arg u "$NEW_UUID" '
  .inbounds[0].settings.clients += [{id: $u, flow: "xtls-rprx-vision"}]
' "$XRAY_CONFIG" > "$TMP" || { rm -f "$TMP"; die "не удалось обновить config.json"; }
if [[ -n $XRAY_BIN ]] && ! "$XRAY_BIN" run -test -config "$TMP" >/dev/null; then
  rm -f "$TMP"; die "xray -test отверг обновлённый config.json — сервер не изменён"
fi
cp -a "$XRAY_CONFIG" "$XRAY_CONFIG.bak.$(date +%s)"
mv "$TMP" "$XRAY_CONFIG"
if [[ $DRY_RUN != 1 ]]; then
  # xray.service работает под User=nobody — конфиг должен быть читаем сервисом
  chown nobody "$XRAY_CONFIG" 2>/dev/null || true
fi
chmod 600 "$XRAY_CONFIG"
CLIENTS_TOTAL=$(jq '.inbounds[0].settings.clients | length' "$XRAY_CONFIG")
log "добавлен UUID $NEW_UUID (всего клиентов Xray: $CLIENTS_TOTAL)"

if [[ $DRY_RUN != 1 ]]; then
  systemctl restart xray
  sleep 1
  systemctl is-active --quiet xray || { journalctl -u xray -n 15 --no-pager >&2 || true; die "служба xray не активна после перезапуска"; }
  log "xray перезапущен, новый клиент активен"
else
  log "dry-run: перезапуск службы пропущен"
fi

# ---------- реестр устройств ----------
[[ -f $USERS ]] || echo '[]' > "$USERS"
if jq -e --arg l "$LABEL" '[.[] | select(.label==$l)] | length > 0' "$USERS" >/dev/null 2>&1; then
  warn "метка \"$LABEL\" уже есть в реестре — добавлена ещё одна запись"
fi
jq --arg l "$LABEL" --arg u "$NEW_UUID" --arg d "$(date -Is)" \
   '. + [{label:$l, uuid:$u, date:$d}]' "$USERS" > "$USERS.tmp" && mv "$USERS.tmp" "$USERS"

# ---------- результат ----------
XRAY_VER=""; [[ -n $XRAY_BIN ]] && XRAY_VER=$("$XRAY_BIN" version | head -1)
LINK_HOST=${SSH_CONNECTION:-}
LINK_HOST=$(awk '{print $3}' <<<"$LINK_HOST")
if ! grep -Eq '^[0-9.]+$' <<<"$LINK_HOST" || [[ $LINK_HOST == 127.* ]]; then
  LINK_HOST=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -Ev '^127\.|^::1$|^$' | head -1)
fi
[[ -n $LINK_HOST ]] || LINK_HOST=${SNI:-unknown}

RESULT_JSON=$(jq -nc \
  --arg xray_uuid "$NEW_UUID" --arg xray_public "$XRAY_PUB" --arg xray_shortid "$XRAY_SID" \
  --arg sni "$SNI" --arg hy_auth "$HY_AUTH" --arg hy_obfs_pw "$HY_OBFS_PW" --arg hy_pin "$HY_PIN" \
  --arg label "$LABEL" --arg xray_ver "$XRAY_VER" --arg created "$(date -Is)" \
  --arg link_host "$LINK_HOST" \
  --argjson xray_port "$XRAY_PORT" --argjson hy_port "$HY_PORT" --argjson obfs "$OBFS" \
  --argjson dry_run "$DRY_RUN" --argjson clients_total "$CLIENTS_TOTAL" \
  --arg config_xray_b64 "$(base64 -w0 "$XRAY_CONFIG")" \
  --arg config_hy_b64 "$([[ -f $HY_CONFIG ]] && base64 -w0 "$HY_CONFIG" || echo "")" \
  '{xray_uuid:$xray_uuid, xray_public:$xray_public, xray_shortid:$xray_shortid, sni:$sni,
    hy_auth:$hy_auth, hy_obfs_pw:$hy_obfs_pw, hy_pin:$hy_pin, label:$label,
    xray_port:$xray_port, hy_port:$hy_port, obfs:$obfs, xray_ver:$xray_ver, created:$created,
    dry_run:$dry_run, link_host:$link_host,
    config_xray_b64:$config_xray_b64, config_hy_b64:$config_hy_b64,
    new_uuid:$xray_uuid, clients_total:$clients_total, device_label:$label}')

echo "###AUTOVPN_RESULT###$RESULT_JSON"
log "готово: устройство \"$LABEL\", клиентов Xray теперь $CLIENTS_TOTAL"
log "Hysteria 2: v2.x использует один общий пароль auth — новому устройству выдаётся действующая hy2-ссылка с его именем"
