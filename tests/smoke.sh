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

echo "== 7. CDN-контур (--cf-token/--cf-domain, dry-run) =="
rm -rf output/dryrun-cfsmoke
./deploy.sh --dry-run cfsmoke --cf-token dummy_token --cf-domain wst.example.com > /tmp/avpn-drycf1.log 2>&1 \
  && ok "deploy dry-run cf #1" || { ko "deploy dry-run cf #1"; tail -30 /tmp/avpn-drycf1.log; }
if [[ -f output/dryrun-cfsmoke/wstunnel-cmd.txt ]]; then
  ok "wstunnel-cmd.txt создан"
  grep -q 'wss://wst\.example\.com:443' output/dryrun-cfsmoke/wstunnel-cmd.txt \
    && grep -q -- '--tls-ech-enable' output/dryrun-cfsmoke/wstunnel-cmd.txt \
    && grep -Eq -- '-P [0-9a-f]{32}' output/dryrun-cfsmoke/wstunnel-cmd.txt \
    && grep -Eq -- '-c 4' output/dryrun-cfsmoke/wstunnel-cmd.txt \
    && ok "wstunnel-cmd.txt: домен/ECH/префикс/пул на месте" || ko "wstunnel-cmd.txt: содержимое"
else ko "wstunnel-cmd.txt не создан"; fi
jq -e '
  .inbounds[0].protocol == "socks" and .inbounds[0].port == 10808 and .inbounds[0].settings.udp == true and
  ([.outbounds[].tag] == ["proxy-cf-ech","proxy-direct-tcp","proxy-hysteria-udp"]) and
  (.outbounds[0].streamSettings.realitySettings | has("publicKey") and has("shortId")) and
  (.burstObservatory.pingConfig.interval == "10s") and
  (.routing.balancers[0].strategy.type == "leastPing") and
  (.routing.balancers[0].fallbackTag == "proxy-cf-ech") and
  (.routing.rules[0].inboundTag == ["socks-in"])
' output/dryrun-cfsmoke/xray-client-failover.json >/dev/null 2>&1 \
  && ok "xray-client-failover.json валиден и схема корректна (jq)" || ko "xray-client-failover.json"
grep -q '3-контурный failover' output/dryrun-cfsmoke/links.txt 2>/dev/null \
  && ok "links.txt: инструкция 3-контурного режима" || ko "links.txt: нет инструкции 3-контурного режима"
w1=$(jq -r '.ws_prefix // ""' output/dryrun-cfsmoke/.state/state.json 2>/dev/null)
[[ ${w1:-} =~ ^[0-9a-f]{32}$ ]] && ok "ws_prefix (32 hex) сохранён в state.json" || ko "ws_prefix в state.json"
./deploy.sh --dry-run cfsmoke --cf-token dummy_token --cf-domain wst.example.com > /tmp/avpn-drycf2.log 2>&1 \
  || ko "deploy dry-run cf #2"
w2=$(jq -r '.ws_prefix // ""' output/dryrun-cfsmoke/.state/state.json 2>/dev/null)
[[ -n $w1 && "$w1" == "$w2" ]] && ok "ws_prefix идемпотентен при повторном запуске" || ko "ws_prefix перегенерирован! (идемпотентность нарушена)"
if command -v xray >/dev/null 2>&1 || [[ -x $HOME/.local/bin/xray ]]; then
  X=$(command -v xray || echo "$HOME/.local/bin/xray")
  "$X" run -test -config output/dryrun-cfsmoke/xray-client-failover.json >/dev/null 2>&1 \
    && ok "xray run -test: failover-конфиг принят" || ko "xray run -test отверг failover-конфиг"
else
  echo "  [skip] xray локально не установлен — failover-конфиг проверен только jq"
fi
./deploy.sh --dry-run badcf --cf-token only_token > /tmp/avpn-badcf.log 2>&1 \
  && ko "принят --cf-token без --cf-domain (ожидалась ошибка)" || ok "ошибка при --cf-token без --cf-domain"
./deploy.sh --dry-run badcf --cf-domain only.example.com > /dev/null 2>&1 \
  && ko "принят --cf-domain без --cf-token (ожидалась ошибка)" || ok "ошибка при --cf-domain без --cf-token"
grep -q 'только парой' /tmp/avpn-badcf.log 2>/dev/null && ok "текст ошибки про пару флагов понятный" || ko "текст ошибки про пару флагов"
rm -rf output/dryrun-badcf

echo
if [[ $fail == 0 ]]; then echo "СМОК: ALL PASS"; else echo "СМОК: ЕСТЬ ОШИБКИ"; fi
exit $fail
