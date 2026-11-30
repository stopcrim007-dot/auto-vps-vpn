#!/usr/bin/env bash
# ============================================================================
# auto_vps-vpn — deploy.sh
#
# Полная автоматическая установка VPN-стека (Xray VLESS+Reality + Hysteria2)
# на удалённом VPS (Ubuntu/Debian) с локального ПК.
#
# Использование:
#   ./deploy.sh user@IP_СЕРВЕРА [ssh_порт] [опции]
#   ./deploy.sh root@198.51.100.7
#   ./deploy.sh admin@198.51.100.7 2222 --sni www.microsoft.com
#   ./deploy.sh vps-alias-from-ssh-config            # алиас из ~/.ssh/config
#   ./deploy.sh --dry-run [метка]                    # локальная генерация конфигов
#                                                        без SSH и без изменений системы
#
# Опции:
#   --sni <домен>     SNI Reality + домен masquerade Hysteria (default: www.microsoft.com)
#   --xray-port N     TCP порт Xray (default: 443)
#   --hy-port N       UDP порт Hysteria2 (default: 8443)
#   --no-obfs         не включать obfs=salamander (совместимость старых hy2-клиентов)
#   --label <имя>     подпись ссылок (default: auto_vps)
#   --force           игнорировать конфликт портов и нестандартную ОС
#   -h|--help         помощь
#
# Что делает на сервере (подробности в scripts/server/setup_server.sh):
#   - проверка SSH и ОС; определение всех нестандартных слушающих портов
#     (wstunnel, кастомный sshd и т.п.) и их разрешение в UFW перед включением фаервола;
#   - apt update + пакеты, TCP BBR (fq+bbr);
#   - Xray-core (VLESS+Reality, xtls-rprx-vision), служба xray;
#   - Hysteria2 (QUIC/UDP), ECDSA-сертификат на 10 лет, obfs=salamander, masquerade;
#   - UFW: SSH-порты + 443/tcp + 8443/udp + уже существующие публичные порты;
#   - идемпотентность: секреты в /root/autovpn/state.json, повторный запуск их сохраняет.
#
# Результат локально: output/<хост>/ — ссылки (vless:// и 3 варианта hysteria2://),
# копии серверных конфигов, info.txt. Все файлы с chmod 600.
# ============================================================================
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$SCRIPT_DIR
source "$SCRIPT_DIR/scripts/lib_common.sh"

SERVER_SCRIPT=$SCRIPT_DIR/scripts/server/setup_server.sh
usage(){ grep '^#' "$0" | sed 's/^# \{0,1\}//' | tail -n +2; }

# ---------------- разбор аргументов ----------------
SNI=www.microsoft.com
XRAY_PORT=443
HY_PORT=8443
OBFS=1
LABEL=auto_vps
FORCE=0
DRY_RUN=0
DRY_LABEL=dryrun
declare -a POSITIONAL=()

while [[ $# -gt 0 ]]; do
  case $1 in
    --sni)        SNI=${2:?}; shift 2 ;;
    --xray-port)  XRAY_PORT=${2:?}; shift 2 ;;
    --hy-port)    HY_PORT=${2:?}; shift 2 ;;
    --no-obfs)    OBFS=0; shift ;;
    --label)      LABEL=${2:?}; shift 2 ;;
    --force)      FORCE=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    -*)           vpn_die "неизвестная опция: $1 (см. --help)" ;;
    *)            POSITIONAL+=("$1"); shift ;;
  esac
done

TARGET=${POSITIONAL[0]:-}
SSH_PORT=${POSITIONAL[1]:-22}

[[ $SNI =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || vpn_die "некорректный --sni: $SNI"
[[ $XRAY_PORT =~ ^[0-9]+$ ]] || vpn_die "некорректный --xray-port: $XRAY_PORT"
[[ $HY_PORT =~ ^[0-9]+$ ]] || vpn_die "некорректный --hy-port: $HY_PORT"
[[ $LABEL =~ ^[A-Za-z0-9._-]{1,40}$ ]] || vpn_die "некорректный --label: $LABEL"
[[ $SSH_PORT =~ ^[0-9]+$ ]] || vpn_die "некорректный ssh-порт: $SSH_PORT"
if [[ -z $TARGET && $DRY_RUN != 1 ]]; then
  vpn_die "укажите цель: ./deploy.sh user@IP_СЕРВЕРА [ssh_порт] (или --dry-run)"
fi
if [[ -n $TARGET && $TARGET == *@* ]]; then
  HOST=${TARGET#*@}
  [[ $HOST =~ ^[A-Za-z0-9._-]+$ ]] || vpn_die "некорректный хост в цели: $TARGET"
else
  HOST=$TARGET   # алиас из ~/.ssh/config
fi

vpn_require_cmds ssh scp jq openssl awk sed grep base64
[[ -f $SERVER_SCRIPT ]] || vpn_die "не найден $SERVER_SCRIPT"

# ---------------- режим dry-run (локальный, ничего не меняет) ----------------
if [[ $DRY_RUN == 1 ]]; then
  [[ -z $TARGET ]] || DRY_LABEL=${TARGET##*@}
  [[ $DRY_LABEL =~ ^[A-Za-z0-9._-]{1,40}$ ]] || vpn_die "некорректная метка dry-run: $DRY_LABEL"
  vpn_log "DRY-RUN: генерирую конфиги и секреты локально, система не трогается"
  OUT_HOST=dryrun-$DRY_LABEL
  OUT_DIR=$PROJECT_DIR/output/$OUT_HOST
  mkdir -p "$OUT_DIR"
  chmod 700 "$OUT_DIR"
  LOGF=$OUT_DIR/server-run.log
  AUTOTP_SNI=$SNI AUTOTP_XRAY_PORT=$XRAY_PORT AUTOTP_HY_PORT=$HY_PORT \
  AUTOTP_OBFS=$OBFS AUTOTP_LABEL=$LABEL AUTOTP_DRY_RUN=1 AUTOTP_OUT_DIR=$OUT_DIR \
    bash "$SERVER_SCRIPT" 2>&1 | tee "$LOGF" \
      || { vpn_die "dry-run провалился (см. $LOGF)"; }
  vpn_parse_result "$LOGF"
  # ссылки dry-run строим на TEST-NET-3 адресе (специально для документации/тестов)
  RESULT_JSON=$(jq -r --arg h "203.0.113.10" '. + {link_host:$h}' <<<"$RESULT_JSON")
  vpn_write_links
  echo
  vpn_log "Дальнейшая проверка: xray run -test, diff двух запусков (идемпотентность), разбор ссылок — см. README."
  exit 0
fi

# ---------------- основной путь: удалённый деплой ----------------
vpn_log "Цель: $TARGET (ssh-порт $SSH_PORT), SNI=$SNI, Xray=:$XRAY_PORT/tcp, Hysteria2=:$HY_PORT/udp, obfs=$([[ $OBFS == 1 ]] && echo salamander || echo выключен)"
vpn_check_ssh
[[ $FORCE == 1 ]] && AUTOTP_FORCE_OK=1

vpn_prepare_outdir "$HOST"
LOGF=$OUT_DIR/deploy-$(date +%Y%m%d-%H%M%S).log

ENVS="AUTOTP_SNI=$SNI AUTOTP_XRAY_PORT=$XRAY_PORT AUTOTP_HY_PORT=$HY_PORT AUTOTP_OBFS=$OBFS AUTOTP_FORCE=$FORCE AUTOTP_LABEL=$LABEL"
vpn_log "выполняю установку на сервере (может занять несколько минут)... полный лог: $LOGF"
if ! vpn_run_remote_script "$SERVER_SCRIPT" "$ENVS" "$LOGF"; then
  echo "--- последние 25 строк лога сервера: ---" >&2
  tail -n 25 "$LOGF" | sed 's/^/    /' >&2
  vpn_die "удалённая установка завершилась с ошибкой. Полный лог: $LOGF"
fi

vpn_parse_result "$LOGF"
vpn_write_links
echo "Логи: $LOGF"
