#!/usr/bin/env bash
# ============================================================================
# auto_vps-vpn — add_user.sh
#
# Добавление нового пользователя/устройства на УЖЕ развернутый сервер:
# генерирует новый UUID и добавляет его в clients Xray (с бэкапом config.json,
# проверкой xray -test и перезапуском службы), затем выдаёт готовые ссылки
# с меткой устройства. Hysteria 2 (v2.x) использует один общий пароль auth —
# устройству выдаётся действующая hy2-ссылка с его именем.
#
# Использование:
#   ./add_user.sh user@IP_СЕРВЕРА "Метка_устройства" [ssh_порт]
#   ./add_user.sh vps-alias-from-ssh-config "Vivo-TV"
#   ./add_user.sh --dry-run "Vivo-TV" [dryrun-каталог]   # локальная проверка
#
# Результат: output/<хост>-<метка>/ — ссылки и обновлённый конфиг, chmod 600.
# ============================================================================
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$SCRIPT_DIR
source "$SCRIPT_DIR/scripts/lib_common.sh"

SERVER_SCRIPT=$SCRIPT_DIR/scripts/server/add_user_server.sh
usage(){ grep '^#' "$0" | sed 's/^# \{0,1\}//' | tail -n +2; }

DRY_RUN=0
declare -a POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*)        vpn_die "неизвестная опция: $1 (см. --help)" ;;
    *)         POSITIONAL+=("$1"); shift ;;
  esac
done

TARGET=${POSITIONAL[0]:-}
LABEL=${POSITIONAL[1]:-}
SSH_PORT=${POSITIONAL[2]:-22}

if [[ $DRY_RUN == 1 ]]; then
  LABEL=${POSITIONAL[0]:-}
  [[ -n $LABEL ]] || vpn_die "использование: ./add_user.sh --dry-run \"Метка_устройства\" [dryrun-каталог]"
  DRYCAT=${POSITIONAL[1]:-dryrun}
  DRY_ROOT=$PROJECT_DIR/output/dryrun-$DRYCAT
  [[ -f $DRY_ROOT/xray-config.json ]] || vpn_die "нет $DRY_ROOT/xray-config.json — сначала выполните ./deploy.sh --dry-run"
  OUT_DIR=$DRY_ROOT/users/$LABEL
  OUT_HOST=dryrun-$DRYCAT-$LABEL
else
  [[ -n $TARGET && -n $LABEL ]] || vpn_die "использование: ./add_user.sh user@IP_СЕРВЕРА \"Метка_устройства\" [ssh_порт]"
  [[ $SSH_PORT =~ ^[0-9]+$ ]] || vpn_die "некорректный ssh-порт: $SSH_PORT"
fi

[[ $LABEL =~ ^[A-Za-z0-9._-]{1,40}$ ]] || vpn_die "метка устройства: только латиница/цифры/._- (1-40 символов), например Phone-Samsung"
[[ -f $SERVER_SCRIPT ]] || vpn_die "не найден $SERVER_SCRIPT"
[[ -f $SCRIPT_DIR/scripts/server/setup_server.sh ]] || vpn_die "не найден scripts/server/setup_server.sh"

if [[ $DRY_RUN == 1 ]]; then
  vpn_log "DRY-RUN: добавляю устройство \"$LABEL\" в локальные конфиги $DRY_ROOT (система не трогается)"
  mkdir -p "$OUT_DIR"; chmod 700 "$OUT_DIR"
  LOGF=$OUT_DIR/add-user.log
  AUTOTP_LABEL=$LABEL AUTOTP_DRY_RUN=1 AUTOTP_OUT_DIR=$DRY_ROOT \
    bash "$SERVER_SCRIPT" 2>&1 | tee "$LOGF" || vpn_die "dry-run add_user провалился (см. $LOGF)"
  vpn_parse_result "$LOGF"
  vpn_write_links
  exit 0
fi

HOST=${TARGET#*@}
[[ $HOST =~ ^[A-Za-z0-9._-]+$ ]] || vpn_die "некорректный хост в цели: $TARGET"
OUT_HOST=${HOST}-${LABEL}
vpn_require_cmds ssh scp jq openssl awk sed grep base64
vpn_check_ssh
vpn_prepare_outdir "$OUT_HOST"
LOGF=$OUT_DIR/add-user-$(date +%Y%m%d-%H%M%S).log

vpn_log "добавляю устройство \"$LABEL\" на $TARGET (ssh-порт $SSH_PORT)"
ENVS="AUTOTP_LABEL=$LABEL"
if ! vpn_run_remote_script "$SERVER_SCRIPT" "$ENVS" "$LOGF"; then
  echo "--- последние 25 строк лога сервера: ---" >&2
  tail -n 25 "$LOGF" | sed 's/^/    /' >&2
  vpn_die "добавление пользователя завершилось с ошибкой. Полный лог: $LOGF"
fi

vpn_parse_result "$LOGF"
vpn_write_links
echo "Логи: $LOGF"
