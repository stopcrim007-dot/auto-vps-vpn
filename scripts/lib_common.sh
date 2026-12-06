#!/usr/bin/env bash
# ============================================================================
# auto_vps-vpn — lib_common.sh
# Общие вспомогательные функции для deploy.sh и add_user.sh.
# Подключается через: source "$SCRIPT_DIR/scripts/lib_common.sh"
# Использует глобальные переменные вызывающего скрипта:
#   TARGET (user@host или alias из ~/.ssh/config), SSH_PORT, PROJECT_DIR
# ============================================================================

vpn_log()  { printf '==> %s\n' "$*"; }
vpn_warn() { printf '[WARNING] %s\n' "$*" >&2; }
vpn_die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

vpn_require_cmds(){
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || vpn_die "локально не найдена команда: $c"
  done
}

# --- SSH ---------------------------------------------------------------
vpn_ssh_opts(){
  printf '%s\n' -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -p "$SSH_PORT"
}

vpn_check_ssh(){
  local out
  local -a base=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -p "$SSH_PORT" "$TARGET")
  out=$("${base[@]}" 'echo __OK__; . /etc/os-release 2>/dev/null; echo "OS=$ID $VERSION_ID"; echo "UID=$(id -u)"' 2>&1) \
    || vpn_die "SSH к $TARGET (порт $SSH_PORT) не проходит:
$out"
  grep -q '^__OK__' <<<"$out" || vpn_die "SSH к $TARGET: неожиданный ответ: $out"
  SSH_REMOTE_UID=$(sed -n 's/^UID=//p' <<<"$out" | head -1)
  REMOTE_OS=$(sed -n 's/^OS=//p' <<<"$out" | head -1)
  vpn_log "SSH OK ($TARGET, порт $SSH_PORT). Сервер: ${REMOTE_OS:-неизвестная ОС}, uid=$SSH_REMOTE_UID"
  case "$REMOTE_OS" in
    ubuntu*|debian*) : ;;
    *) if [[ ${AUTOTP_FORCE_OK:-0} == 1 ]]; then
         vpn_warn "ОС сервера '$REMOTE_OS' не Ubuntu/Debian — продолжаю по --force"
       else
         vpn_die "ОС сервера '$REMOTE_OS' не Ubuntu/Debian. Скрипты рассчитаны на apt. Для принудительного запуска используйте --force."
       fi ;;
  esac
}

# Копирование скрипта на сервер и запуск с правами root.
# Аргументы: <локальный_скрипт> <строка env "A=1 B=2"> <файл для сохранения вывода>
# Значения env должны быть безопасными (проверенными регулярками) — подстановка в команду без кавычек.
vpn_run_remote_script(){
  local script=$1 envv=$2 outfile=$3
  local remote="/tmp/autovpn-run-$$.sh"
  local -a base=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -p "$SSH_PORT" "$TARGET")
  scp -q -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -P "$SSH_PORT" "$script" "$TARGET:$remote" \
    || vpn_die "scp $script -> $TARGET не удался"
  local -a cmd
  if [[ "$SSH_REMOTE_UID" == 0 ]]; then
    cmd=("${base[@]}" "$envv bash $remote")
  elif "${base[@]}" 'sudo -n true' 2>/dev/null; then
    cmd=("${base[@]}" "sudo env $envv bash $remote")
  else
    vpn_log "требуется sudo-пароль — запрашивается интерактивно (ssh -t)"
    cmd=(ssh -t -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -p "$SSH_PORT" "$TARGET" "sudo env $envv bash $remote")
  fi
  "${cmd[@]}" 2>&1 | tee "$outfile"
  local rc=${PIPESTATUS[0]}
  # shellcheck disable=SC2086
  ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -p "$SSH_PORT" "$TARGET" "rm -f $remote" 2>/dev/null || true
  return "$rc"
}

# Разбор ###AUTOVPN_RESULT###<json> из файла вывода.
vpn_parse_result(){
  local outfile=$1 line
  line=$(grep -m1 '^###AUTOVPN_RESULT###' "$outfile" 2>/dev/null || true)
  [[ -n $line ]] || vpn_die "сервер не вернул результат (полный лог: $outfile)"
  RESULT_JSON=${line#'###AUTOVPN_RESULT###'}
  jq -e . <<<"$RESULT_JSON" >/dev/null 2>&1 || vpn_die "результат сервера не является валидным JSON (лог: $outfile)"
}

# --- локальные артефакты и ссылки --------------------------------------
# Аргументы: <host-метка для каталога output>
vpn_prepare_outdir(){
  OUT_HOST=$1
  OUT_DIR=$PROJECT_DIR/output/$OUT_HOST
  mkdir -p "$OUT_DIR/server-configs"
  chmod 700 "$OUT_DIR"
  umask 077
}

# Строит все варианты клиентских ссылок из RESULT_JSON, пишет файлы (600)
# и выводит сводку в консоль. Использует globals: RESULT_JSON, OUT_DIR, umask 077.
vpn_write_links(){
  local uuid pub sid sni auth obfs pin label xport hport obfs_on dry
  uuid=$(jq -r .xray_uuid <<<"$RESULT_JSON")
  pub=$(jq -r .xray_public <<<"$RESULT_JSON")
  sid=$(jq -r .xray_shortid <<<"$RESULT_JSON")
  sni=$(jq -r .sni <<<"$RESULT_JSON")
  auth=$(jq -r .hy_auth <<<"$RESULT_JSON")
  obfs=$(jq -r .hy_obfs_pw <<<"$RESULT_JSON")
  pin=$(jq -r .hy_pin <<<"$RESULT_JSON")
  label=$(jq -r .label <<<"$RESULT_JSON")
  xport=$(jq -r .xray_port <<<"$RESULT_JSON")
  hport=$(jq -r .hy_port <<<"$RESULT_JSON")
  obfs_on=$(jq -r .obfs <<<"$RESULT_JSON")
  dry=$(jq -r .dry_run <<<"$RESULT_JSON")

  local host; host=$(jq -r '.link_host // empty' <<<"$RESULT_JSON")
  [[ -n $host ]] || host=$OUT_HOST
  local obfsq=""
  [[ -n $obfs ]] && obfsq="&obfs=salamander&obfs-password=$obfs"

  LINK_VLESS="vless://$uuid@$host:$xport?type=tcp&security=reality&pbk=$pub&fp=chrome&sid=$sid&sni=$sni&flow=xtls-rprx-vision#$label"
  LINK_HY_SINGBOX=""; LINK_HY_V2RAY=""; LINK_HY_CLEAN=""
  if [[ -n $auth ]]; then
    LINK_HY_SINGBOX="hysteria2://$auth@$host:$hport/?insecure=1${obfsq}&pinSHA256=$pin&sni=$sni#$label"
    LINK_HY_V2RAY="hysteria2://$auth@$host:$hport/?insecure=1${obfsq}&sni=$sni#$label"
    LINK_HY_CLEAN="hysteria2://$auth@$host:$hport/?sni=$sni#$label"
  fi

  printf '%s\n' "$LINK_VLESS" > "$OUT_DIR/vless.txt"
  if [[ -n $auth ]]; then
    printf '%s\n' "$LINK_HY_SINGBOX" > "$OUT_DIR/hysteria2-singbox.txt"
    printf '%s\n' "$LINK_HY_V2RAY" > "$OUT_DIR/hysteria2-v2rayng.txt"
    printf '%s\n' "$LINK_HY_CLEAN" > "$OUT_DIR/hysteria2-clean.txt"
  fi

  {
    echo "# auto_vps-vpn — клиентские ссылки для $host ($(date '+%F %T'))"
    echo
    echo "## VLESS Reality (TCP $xport, SNI $sni) — v2rayNG/v2rayN/Hiddify/sing-box/NekoBox"
    echo "$LINK_VLESS"
    if [[ -n $auth ]]; then
      echo
      echo "## Hysteria2 (UDP $hport) — полная: sing-box, NekoBox, Hiddify (pinSHA256 поддерживается)"
      echo "$LINK_HY_SINGBOX"
      echo
      echo "## Hysteria2 — для v2rayNG/старых клиентов БЕЗ pinSHA256 (insecure=1 обязателен при самоподписанном cert)"
      echo "$LINK_HY_V2RAY"
      echo
      echo "## Hysteria2 — «чистая» (без obfs/insecure/pinSHA256)"
      if [[ $obfs_on == 1 ]]; then
        echo "# ВНИМАНИЕ: на сервере включён obfs=salamander — эта ссылка работать НЕ будет"
        echo "# (клиент без obfs против obfs-сервера проваливается в masquerade-404)."
        echo "# Используйте её только при деплое с --no-obfs. Клиентам без pinSHA256 нужна версия выше (insecure=1)."
      else
        echo "# Работает только если клиент сам согласен принять самоподписанный сертификат."
      fi
      echo "$LINK_HY_CLEAN"
    fi
  } > "$OUT_DIR/links.txt"

  # Конфиги с сервера (содержат приватные ключи!)
  mkdir -p "$OUT_DIR/server-configs"
  jq -r .config_xray_b64 <<<"$RESULT_JSON" | base64 -d > "$OUT_DIR/server-configs/xray-config.json"
  jq -r .config_hy_b64 <<<"$RESULT_JSON" | base64 -d > "$OUT_DIR/server-configs/hy2-config.yaml"
  chmod 600 "$OUT_DIR/server-configs/xray-config.json" "$OUT_DIR/server-configs/hy2-config.yaml"

  # --- третий CDN-контур: команда wstunnel-клиента + 3-контурный failover-конфиг Xray ---
  # Создаются только если сервер вернул cf_domain + ws_prefix (деплой с --cf-token/--cf-domain).
  local cfdom cfwp
  cfdom=$(jq -r '.cf_domain // empty' <<<"$RESULT_JSON")
  cfwp=$(jq -r '.ws_prefix // empty' <<<"$RESULT_JSON")
  if [[ -n $cfdom && -n $cfwp ]]; then
    printf 'wstunnel client -L tcp://127.0.0.1:14430:127.0.0.1:443 --dns-resolver %s --dns-resolver-prefer-ipv4 --tls-ech-enable -P %s -c 4 wss://%s:443\n' \
      "'dns+https://1.1.1.1?sni=cloudflare-dns.com'" "$cfwp" "$cfdom" > "$OUT_DIR/wstunnel-cmd.txt"
    jq -n \
      --arg uuid "$uuid" --arg pub "$pub" --arg sid "$sid" --arg sni "$sni" \
      --arg host "$host" --argjson xport "$xport" \
      '{
        log: {loglevel: "warning"},
        inbounds: [{
          listen: "127.0.0.1", port: 10808, protocol: "socks", tag: "socks-in",
          settings: {udp: true}
        }],
        outbounds: [
          {protocol: "vless", tag: "proxy-cf-ech",
           settings: {vnext: [{address: "127.0.0.1", port: 14430,
                               users: [{id: $uuid, encryption: "none", flow: "xtls-rprx-vision"}]}]},
           streamSettings: {network: "tcp", security: "reality",
             realitySettings: {publicKey: $pub, shortId: $sid, serverName: $sni, fingerprint: "chrome"}}},
          {protocol: "vless", tag: "proxy-direct-tcp",
           settings: {vnext: [{address: $host, port: $xport,
                               users: [{id: $uuid, encryption: "none", flow: "xtls-rprx-vision"}]}]},
           streamSettings: {network: "tcp", security: "reality",
             realitySettings: {publicKey: $pub, shortId: $sid, serverName: $sni, fingerprint: "chrome"}}},
          {protocol: "socks", tag: "proxy-hysteria-udp",
           settings: {servers: [{address: "127.0.0.1", port: 10809}]}}
        ],
        burstObservatory: {
          subjectSelector: ["proxy-"],
          pingConfig: {destination: "https://www.gstatic.com/generate_204",
                       interval: "10s", sampling: 3, timeout: "5s", httpMethod: "GET"}
        },
        routing: {
          balancers: [{tag: "balance", selector: ["proxy-"],
                       strategy: {type: "leastPing"}, fallbackTag: "proxy-cf-ech"}],
          rules: [{type: "field", inboundTag: ["socks-in"], balancerTag: "balance"}]
        }
      }' > "$OUT_DIR/xray-client-failover.json" || vpn_die "jq не смог собрать xray-client-failover.json"
    jq empty "$OUT_DIR/xray-client-failover.json" || vpn_die "xray-client-failover.json невалиден"

    {
      echo
      echo "## 3-контурный failover (Cloudflare CDN-контур)"
      echo "1. Подними туннель wstunnel (wss://$cfdom -> локальный SOCKS-вход 127.0.0.1:14430) — готовая команда в wstunnel-cmd.txt."
      echo "2. Подними локальный Hysteria 2 клиент с socks5.listen 127.0.0.1:10809 (ссылка hysteria2-singbox.txt)."
      echo "3. Запусти xray: xray run -config xray-client-failover.json  ->  SOCKS5 127.0.0.1:10808 для всех приложений."
      echo "   Контуры: proxy-cf-ech (через Cloudflare+ECH), proxy-direct-tcp (напрямую), proxy-hysteria-udp (через socks 10809)."
      echo "   Xray сам выбирает лучший по burstObservatory (leastPing); fallback — proxy-cf-ech."
    } >> "$OUT_DIR/links.txt"
  fi

  find "$OUT_DIR" -type d -exec chmod 700 {} + 2>/dev/null || true
  find "$OUT_DIR" -type f -exec chmod 600 {} + 2>/dev/null || true

  {
    echo "host:        $host"
    echo "дата:        $(date '+%F %T %Z')"
    echo "Xray:        $(jq -r .xray_ver <<<"$RESULT_JSON") (порт $xport/tcp)"
    echo "Hysteria:    $(jq -r .hy_ver <<<"$RESULT_JSON") (порт $hport/udp)"
    echo "SNI/masq:    $sni"
    echo "obfs:        $([[ $obfs_on == 1 ]] && echo salamander || echo отключён)"
    echo "pinSHA256:   $pin"
    echo "SSH-порты:   $(jq -r .ssh_ports <<<"$RESULT_JSON")"
    echo "разрешено UFW для существующих сервисов: TCP [$(jq -r .keep_tcp <<<"$RESULT_JSON")] UDP [$(jq -r .keep_udp <<<"$RESULT_JSON")]"
    echo "UFW:         $(jq -r .ufw <<<"$RESULT_JSON")"
    echo "секреты:     $(jq -r 'if .reused_xray==1 or .reused_hy==1 then "переиспользованы действующие" else "сгенерированы новые" end' <<<"$RESULT_JSON")"
    echo "dry-run:     $dry"
    echo "пароли живут в ссылках выше и в server-configs/ (права 600!). state.json на сервере: /root/autovpn/state.json"
  } > "$OUT_DIR/info.txt"

  # Сводка в консоль
  local newuuid=""
  if jq -e 'has("new_uuid")' <<<"$RESULT_JSON" >/dev/null 2>&1; then
    newuuid=$(jq -r .new_uuid <<<"$RESULT_JSON")
    echo
    echo "=============== ГОТОВЫЕ КЛИЕНТСКИЕ ССЫЛКИ ($host) ==============="
    echo "Новый UUID для устройства \"$(jq -r .device_label <<<"$RESULT_JSON")\": $newuuid"
  fi
  echo
  echo "--- VLESS Reality ---"
  echo "$LINK_VLESS"
  if [[ -n $auth ]]; then
  echo
  echo "--- Hysteria 2 (полная, sing-box/NekoBox/Hiddify) ---"
  echo "$LINK_HY_SINGBOX"
  echo
  echo "--- Hysteria 2 (v2rayNG / без pinSHA256) ---"
  echo "$LINK_HY_V2RAY"
  if [[ $obfs_on == 1 ]]; then
    echo
    echo "--- Hysteria 2 (чистая) — НЕ работает при включённом obfs, см. links.txt ---"
    echo "$LINK_HY_CLEAN"
  fi
  fi
  echo
  echo "Файлы сохранены в: $OUT_DIR (права 600/700)"
  echo "================================================================"
}
