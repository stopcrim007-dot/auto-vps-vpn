#!/usr/bin/env bash
# auto_vps-vpn — локальный smoke-тест (ничего не устанавливает, сервер не трогает).
#   1) bash -n всех скриптов (shellcheck, если доступен)
#   2) ./deploy.sh --dry-run smoke      -> генерация конфигов/ссылок/секретов
#   3) повторный dry-run -> секреты НЕ изменились (идемпотентность)
#   4) ./add_user.sh --dry-run TV smoke -> новый UUID в конфиге + реестр устройств
#   5) валидация: jq по config.json, python3 по config.yaml, xray run -test (если xray есть)
#   6) синтаксис всех выданных ссылок (regex-разбор)
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
fail=0
ok(){ echo "  [OK] $*"; }
ko(){ echo "  [FAIL] $*"; fail=1; }

echo "== 1. синтаксис =="
for f in deploy.sh add_user.sh scripts/lib_common.sh scripts/server/*.sh tests/smoke.sh; do
  bash -n "$f" && ok "bash -n $f" || ko "bash -n $f"
done
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -S warning deploy.sh add_user.sh scripts/lib_common.sh scripts/server/setup_server.sh scripts/server/add_user_server.sh \
    && ok "shellcheck (warning+)" || ko "shellcheck"
else
  echo "  [skip] shellcheck не установлен"
fi

echo "== 2. deploy --dry-run =="
rm -rf output/dryrun-smoke
./deploy.sh --dry-run smoke > /tmp/avpn-dry1.log 2>&1 && ok "deploy dry-run #1" || { ko "deploy dry-run #1"; tail -30 /tmp/avpn-dry1.log; }
[[ $fail == 0 ]] || { echo "СМОК ПРЕРВАН"; exit 1; }

echo "== 3. идемпотентность (повторный запуск) =="
sha1() { sha256sum "$1" | awk '{print $1}'; }
s1=$(sha1 output/dryrun-smoke/.state/state.json)
./deploy.sh --dry-run smoke > /tmp/avpn-dry2.log 2>&1 || ko "deploy dry-run #2"
s2=$(sha1 output/dryrun-smoke/.state/state.json)
[[ "$s1" == "$s2" ]] && ok "секреты не изменились при повторном запуске" || ko "секреты изменились! ($s1 -> $s2)"

echo "== 4. add_user --dry-run =="
./add_user.sh --dry-run TV-Philips smoke > /tmp/avpn-addu.log 2>&1 && ok "add_user dry-run" || { ko "add_user dry-run"; tail -30 /tmp/avpn-addu.log; }
c1=$(jq '.inbounds[0].settings.clients | length' output/dryrun-smoke/xray-config.json)
[[ $c1 == 2 ]] && ok "в конфиге 2 клиента Xray" || ko "клиентов: $c1 (ожидалось 2)"
jq -e '.[0].uuid' output/dryrun-smoke/.state/users.json >/dev/null 2>&1 \
  && ok "users.json записан" || ko "users.json"

echo "== 5. валидация конфигов =="
jq -e '
  .inbounds[0].streamSettings.realitySettings as $r |
  (.inbounds[0].settings.clients[0].id | test("^[0-9a-f-]{36}$")) and
  ($r.privateKey | length > 30) and
  ($r.serverNames[0] == "www.microsoft.com") and
  (.log.loglevel == "warning")
' output/dryrun-smoke/xray-config.json >/dev/null && ok "xray-config.json валиден (jq)" || ko "xray-config.json"
python3 - <<'EOF' && ok "config.yaml парсится (python3)" || ko "config.yaml"
import re,sys
t=open('output/dryrun-smoke/hy2-config.yaml').read()
need=['listen: ":8443"','type: salamander','type: proxy','url: https://www.microsoft.com','rewriteHost: true']
missing=[n for n in need if n not in t]
sys.exit(1 if missing else 0)
EOF
if command -v xray >/dev/null 2>&1 || [[ -x $HOME/.local/bin/xray ]]; then
  X=$(command -v xray || echo "$HOME/.local/bin/xray")
  "$X" run -test -config output/dryrun-smoke/xray-config.json >/dev/null 2>&1 \
    && ok "xray run -test: конфиг с 2 клиентами принят" || ko "xray run -test"
else
  echo "  [skip] xray локально не установлен"
fi

echo "== 6. синтаксис ссылок =="
check_link(){ local l=$1 re=$2; grep -Eq "$re" <<<"$l" && ok "ссылка OK: ${l:0:42}..." || ko "ссылка плохая: $l"; }
check_link "$(cat output/dryrun-smoke/vless.txt)" '^vless://[0-9a-f-]{36}@203\.0\.113\.10:443\?type=tcp&security=reality&pbk=[A-Za-z0-9_-]{43}&fp=chrome&sid=[0-9a-f]{16}&sni=www\.microsoft\.com&flow=xtls-rprx-vision#auto_vps$'
check_link "$(cat output/dryrun-smoke/hysteria2-singbox.txt)" '^hysteria2://[A-Za-z0-9]{32}@203\.0\.113\.10:8443/\?insecure=1&obfs=salamander&obfs-password=[A-Za-z0-9]{32}&pinSHA256=[0-9a-fA-F]{64}&sni=www\.microsoft\.com#auto_vps$'
check_link "$(cat output/dryrun-smoke/users/TV-Philips/links.txt 2>/dev/null || true)" 'hysteria2://'

# права
stat -c '%a' output/dryrun-smoke/links.txt | grep -q 600 && ok "chmod 600 на links.txt" || ko "chmod links.txt"

echo
if [[ $fail == 0 ]]; then echo "СМОК: ALL PASS"; else echo "СМОК: ЕСТЬ ОШИБКИ"; fi
exit $fail
