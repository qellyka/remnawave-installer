#!/usr/bin/env bash
# =============================================================================
#  lte-limit.sh — месячный лимит трафика на LTE (Yandex CDN), отдельно на каждом входе
#
#  Панель считает трафик клиента по нодам, а не по протоколам. Поэтому LTE выносится в
#  отдельную маленькую ноду на этом же сервере (второй контейнер) — и его трафик виден отдельно.
#  Раз в 3 минуты сервер сверяет расход: перебрал лимит — клиент выходит из сквада «lte-…»
#  и LTE у него пропадает, остальные хосты работают. 1 числа (UTC) доступ возвращается сам.
#
#  Запуск на ВХОДЕ каскада (на каждом свой):
#     bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/lte-limit.sh) on --lte-gb 50
#  Дальше:  rw-lte status | limit ГБ | user ИМЯ ГБ|default | off
#  Параметры: PANEL_URL, API_TOKEN, LTE_GB, PANEL_IP. Токен хранится в /etc/rw-lte (только root):
#  без него сервер не сможет снимать и возвращать доступ.
# =============================================================================
set -euo pipefail
# --- Параметры: флаги и файл /root/.rw.env (одинаково во всех скриптах) -------
#   --panel-url URL --token TOKEN — адрес панели и API-токен;
#   --ИМЯ значение (или --ИМЯ=значение) — ответ на любой вопрос скрипта: --node-domain de1.example.com
#     → NODE_DOMAIN; флаг без значения = 1 (--dry-run → DRY_RUN=1);
#   --config ФАЙЛ — строки ИМЯ=значение (по умолчанию /root/.rw.env, если он есть).
#   Приоритет: флаг > переменная окружения > файл. Не заданное — скрипт спросит как раньше.
declare -gA RW_PRESET=()
rw_params() {
  local cfg="${RW_CONFIG:-/root/.rw.env}" _k _v _l _i; local -a _a=("$@")
  RW_POS=()
  for ((_i = 0; _i < ${#_a[@]}; _i++)); do
    case "${_a[_i]}" in --config=*) cfg="${_a[_i]#*=}" ;; --config) cfg="${_a[_i+1]:-}" ;; esac
  done
  # переменные окружения, заданные до запуска (PANEL_URL=... bash script.sh)
  while IFS= read -r _k; do
    [[ "$_k" =~ ^[A-Z][A-Z0-9_]*$ && -n "${!_k:-}" ]] || continue
    case "$_k" in PATH|HOME|USER|SHELL|TERM|PWD|OLDPWD|LANG|LOGNAME|SHLVL|HOSTNAME|MAIL|LC_*|SSH_*|XDG_*|SUDO_*|DEBIAN_FRONTEND) continue ;; esac
    RW_PRESET[$_k]="${!_k}"
  done < <(compgen -e)
  for ((_i = 0; _i < ${#_a[@]}; _i++)); do
    _k="${_a[_i]}"
    case "$_k" in
      -h|--help)
        echo "Параметры: --panel-url URL --token TOKEN --config ФАЙЛ, а также --ИМЯ значение для любого вопроса"
        echo "(список имён — в README: https://github.com/qellyka/remnawave-installer#параметры)"; exit 0 ;;
      --config=*) continue ;;
      --config) _i=$((_i + 1)); continue ;;
      --*=*) _v="${_k#*=}"; _k="${_k%%=*}" ;;
      --*) if (( _i + 1 < ${#_a[@]} )) && [[ "${_a[_i+1]}" != --* ]]; then _v="${_a[_i+1]}"; _i=$((_i + 1)); else _v=1; fi ;;
      *) RW_POS+=("$_k"); continue ;;
    esac
    _k="${_k#--}"; _k="${_k//-/_}"; _k="${_k^^}"
    case "$_k" in PANEL|URL) _k=PANEL_URL ;; TOKEN|API_KEY) _k=API_TOKEN ;; esac
    [[ "$_k" =~ ^[A-Z_][A-Z0-9_]*$ ]] || { echo "Плохое имя параметра: --${_k}" >&2; exit 2; }
    RW_PRESET[$_k]="$_v"; declare -gx "$_k=$_v"
  done
  if [[ -n "$cfg" && -r "$cfg" ]]; then
    while IFS= read -r _l || [[ -n "$_l" ]]; do
      [[ "$_l" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]] || continue
      _k="${BASH_REMATCH[2]^^}"; _v="${BASH_REMATCH[3]}"
      _v="${_v#"${_v%%[![:space:]]*}"}"; _v="${_v%"${_v##*[![:space:]]}"}"
      [[ "$_v" =~ ^\"(.*)\"$ || "$_v" =~ ^\'(.*)\'$ ]] && _v="${BASH_REMATCH[1]}"
      [[ -n "${RW_PRESET[$_k]:-}" ]] && continue
      RW_PRESET[$_k]="$_v"; declare -gx "$_k=$_v"
    done < "$cfg"
  elif [[ "$cfg" != "/root/.rw.env" ]]; then
    echo "Файл параметров $cfg не читается" >&2; exit 2
  fi
}
# rw_ask ПЕРЕМЕННАЯ [ИМЯ_ПАРАМЕТРА] — подставить заданный параметр вместо вопроса (один раз:
# если значение не подошло и скрипт спросит снова — спросит у человека).
rw_ask() {
  local _rn="$1" _rk="${2:-$1}" _rs
  [[ -n "${RW_PRESET[$_rk]+x}" ]] || return 1
  printf -v "$_rn" '%s' "${RW_PRESET[$_rk]}"; unset 'RW_PRESET[$_rk]'
  _rs="${!_rn}"; [[ "$_rk" =~ TOKEN|PASS|SECRET|KEY ]] && _rs="***"
  echo "  ↳ $_rk = $_rs (из параметров)"
  return 0
}
rw_params "$@"; set -- "${RW_POS[@]+"${RW_POS[@]}"}"
# ------------------------------------------------------------------------------
DIR=/etc/rw-lte; CONF="$DIR/conf.json"; BIN=/usr/local/sbin/rw-lte
NODE_DIR=/opt/remnanode; LTE_DIR=/opt/remnanode-lte
CADDYFILE="${CADDYFILE:-/etc/caddy/Caddyfile}"; HACFG=/etc/haproxy/rw-lte.cfg
BR=rwlte0; NET=172.31.77; P_OLD=4443; P_LTE=4444; P_RELAY=10446
TOKEN_FILE=/root/.rw_node_token
CMD="${1:-help}"

C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_D=$'\e[2m'; C_0=$'\e[0m'
ok()   { echo "  ${C_G}✓${C_0} $*"; }
log()  { echo "  ${C_D}…${C_0} $*"; }
warn() { echo "  ${C_Y}!${C_0} $*"; }
die()  { echo "  ${C_R}✗ $*${C_0}" >&2; exit 1; }
[[ $EUID -eq 0 || "$CMD" == help ]] || die "Запусти от root."

usage() { cat <<EOF
lte-limit.sh — месячный лимит трафика на LTE (Yandex CDN) на этом входе каскада

  on --lte-gb 50        включить (повторно — поменять лимит)
  status                кто сколько потратил с 1 числа
  limit ГБ              общий лимит на клиента
  user ИМЯ ГБ|default   свой лимит для одного клиента (0 — без лимита)
  сквад lte-unlimited   добавь клиента в него в панели — и он без лимита на всех входах
  off                   убрать: LTE снова на основной ноде, без лимита
EOF
}

# ---------------------------------------------------------------- всё общение с панелью
py() { RWL_CONF="$CONF" python3 - "$@" <<'PYEOF'
import datetime, json, os, socket, sys, time, urllib.request, urllib.error
CONF = os.environ["RWL_CONF"]; GB = 1024 ** 3
def load(): return json.load(open(CONF))
def save(c):
    fd = os.open(CONF + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f: json.dump(c, f, ensure_ascii=False, indent=1)
    os.replace(CONF + ".new", CONF)
C = load()
class ApiErr(Exception):
    def __init__(s, code, text): super().__init__(text); s.code = code
def api(m, p, b=None):
    r = urllib.request.Request(C["panel"] + "/api/" + p, data=json.dumps(b).encode() if b is not None else None, method=m)
    for k, v in (("Authorization", "Bearer " + C["token"]), ("Content-Type", "application/json"), ("User-Agent", "rw-lte")): r.add_header(k, v)
    try:
        with urllib.request.urlopen(r, timeout=30) as x: return json.loads(x.read() or b"{}").get("response")
    except urllib.error.HTTPError as e: raise ApiErr(e.code, f"{m} {p}: {e.code} {e.read().decode(errors='replace')[:250]}")
    except OSError as e: raise ApiErr(0, f"панель недоступна: {e}")
def lst(x, k): return (x.get(k, []) if isinstance(x, dict) else x) or []
def v4(a):
    try: return {i[4][0] for i in socket.getaddrinfo(a, None, socket.AF_INET)}
    except OSError: return set()
def squads(): return lst(api("GET", "internal-squads"), "internalSquads")
def set_squad(s, inb): api("PATCH", "internal-squads", {"uuid": s["uuid"], "name": s["name"], "inbounds": inb})
def ibs(s): return [i["uuid"] for i in s.get("inbounds") or []]
def users():
    out, start = [], 0
    while True:
        r = api("GET", f"users?size=250&start={start}"); part = r["users"]; out += part; start += len(part)
        if not part or start >= r["total"]: return out
def usage():
    d = datetime.datetime.now(datetime.timezone.utc).date()
    r = api("POST", f"bandwidth-stats/nodes/usage?start={d.replace(day=1)}&end={d}", {"nodesUuids": [C["node"]]})
    return {u["id"]: u["totalBytes"] for n in r["nodes"] for u in n["users"]}
UNLIM = "lte-unlimited"   # кто в этом скваде — без лимита на всех входах
def free(u): return any(q["name"] == UNLIM for q in u.get("activeInternalSquads") or [])
def lim(u): return 0 if free(u) else C.get("users", {}).get(u["username"], C["gb"])
def unlim():
    if any(q["name"] == UNLIM for q in squads()): return
    api("POST", "internal-squads", {"name": UNLIM, "inbounds": []}); print(f"  В панели создан сквад «{UNLIM}»: кто в нём — без лимита LTE.")
def plan():
    us, used = users(), usage(); add, rem, rows = [], [], []
    for u in us:
        sq = {s["uuid"] for s in u.get("activeInternalSquads") or []}
        client = free(u) or bool(sq & set(C["src"])); g = lim(u); b = used.get(u["id"], 0); over = g > 0 and b >= g * GB
        has = C["squad"] in sq
        if client and not over and not has: add.append(u)
        if has and (over or not client): rem.append(u)
        if client: rows.append((b, u["username"], g, over))
    return add, rem, rows
def sync():
    add, rem, rows = plan()
    for part, m, p in ((add, "POST", "add-many-users"), (rem, "DELETE", "remove-many-users")):
        for i in range(0, len(part), 500): api(m, f"internal-squads/{C['squad']}/bulk-actions/{p}", {"userIds": [u["id"] for u in part[i:i + 500]]})
    for u in add: print(f"  + {u['username']}: LTE открыт")
    for u in rem: print(f"  - {u['username']}: LTE закрыт")
    return rows

def create():
    ips = set(C["ips"]); nodes = lst(api("GET", "nodes"), "nodes"); profs = {p["uuid"]: p for p in lst(api("GET", "config-profiles"), "configProfiles")}
    mine = []
    for n in nodes:
        p = profs.get((n.get("configProfile") or {}).get("activeConfigProfileUuid"))
        if not p or n["name"].endswith("-LTE") or not v4(n["address"]) & ips: continue
        cdn = next((i for i in p["config"].get("inbounds", []) if i.get("tag", "").startswith("cdn-xhttp-")), None)
        ex = next((o for o in p["config"].get("outbounds", []) if o.get("tag") == "to-exit"), None)
        if cdn and ex: mine.append((n, p, cdn, ex))
    if len(mine) != 1: sys.exit("  Не нашёл в панели вход каскада с LTE на адресе этого сервера. Ничего не меняю.")
    n, p, cdn, ex = mine[0]; st = ex["settings"]; v = st if "address" in st else st["vnext"][0]
    old = next(i["uuid"] for i in p["inbounds"] if i["tag"] == cdn["tag"])
    hosts = [h for h in lst(api("GET", "hosts"), "hosts") if (h.get("inbound") or {}).get("configProfileInboundUuid") == old]
    if not hosts: sys.exit("  У LTE-инбаунда нет хоста в панели. Ничего не меняю.")
    name = f"{n['name']}-LTE"[:30]; sq_name = f"lte-{n['name']}"[:30]
    if any(x["name"] == name for x in nodes): sys.exit(f"  Нода «{name}» уже есть в панели, а на сервере следов нет. Удали её в панели и запусти снова.")
    C.update(main=n["uuid"], main_name=n["name"], old_profile=p["uuid"], old_inbound=old, hosts={h["uuid"]: h.get("nodes") or [] for h in hosts},
             exit_addr=v["address"], exit_port=v["port"], secret=api("GET", "keygen")["pubKey"],
             src=[s["uuid"] for s in squads() if old in ibs(s)]); save(C)
    if not C["src"]: sys.exit("  LTE-инбаунд не включён ни в один сквад. Ничего не меняю.")
    sfx = cdn["tag"][len("cdn-xhttp-"):]
    ex = json.loads(json.dumps(ex)); v = ex["settings"] if "address" in ex["settings"] else ex["settings"]["vnext"][0]
    v["address"], v["port"] = C["gw"], C["relay"]           # дальше хост сам ведёт в IPv6 выхода (haproxy, TCP)
    cfg = {"log": {"loglevel": "warning"}, "inbounds": [dict(cdn, tag=f"lte-{sfx}", listen="0.0.0.0", port=C["p_lte"])],
           "outbounds": [ex, {"tag": "block", "protocol": "blackhole"}],
           "routing": {"rules": [{"type": "field", "ip": ["geoip:private"], "outboundTag": "block"},
                                 {"type": "field", "protocol": ["bittorrent"], "outboundTag": "block"},
                                 {"type": "field", "network": "tcp,udp", "outboundTag": "to-exit"}]}}
    np = api("POST", "config-profiles", {"name": f"lte-{sfx}"[:30], "config": cfg}); C["profile"] = np["uuid"]; C["inbound"] = np["inbounds"][0]["uuid"]; save(C)
    ip = next(iter(v4(n["address"]) & ips))
    nn = api("POST", "nodes", {"name": name, "address": ip, "port": C["nport"], "countryCode": n.get("countryCode") or "XX", "isTrafficTrackingActive": False,
         "trafficLimitBytes": 0, "trafficResetDay": 1, "notifyPercent": 0, "consumptionMultiplier": 1.0,
         "configProfile": {"activeConfigProfileUuid": C["profile"], "activeInbounds": [C["inbound"]]}}); C["node"] = nn["uuid"]; save(C)
    s = api("POST", "internal-squads", {"name": sq_name, "inbounds": [C["inbound"]]}); C["squad"] = s["uuid"]; save(C)
    print(f"  В панели созданы нода «{name}» и сквад «{sq_name}».")
def wait():
    last = ""
    for _ in range(30):
        n = api("GET", f"nodes/{C['node']}")
        if n.get("isConnected"): print("  Панель видит новую ноду."); return
        last = n.get("lastStatusMessage") or ""; time.sleep(4)
    sys.exit(f"  Панель не подключилась к LTE-ноде: {last}")
def switch():  # хост LTE → новая нода. UUID и путь прежние: старые подписки клиентов продолжают работать
    for h, nodes in C["hosts"].items():
        api("PATCH", "hosts", {"uuid": h, "inbound": {"configProfileUuid": C["profile"], "configProfileInboundUuid": C["inbound"]},
                               "nodes": [C["node"] if x == C["main"] else x for x in nodes]})
    C["switched"] = True; save(C)
def unsquad():
    for s in squads():
        if s["uuid"] in C["src"] and C["old_inbound"] in ibs(s): set_squad(s, [i for i in ibs(s) if i != C["old_inbound"]])
def resquad():
    for s in squads():
        if s["uuid"] in C.get("src", []) and C["old_inbound"] not in ibs(s): set_squad(s, ibs(s) + [C["old_inbound"]])
def unswitch():
    for h, nodes in (C.get("hosts") or {}).items() if C.get("switched") else ():
        api("PATCH", "hosts", {"uuid": h, "inbound": {"configProfileUuid": C["old_profile"], "configProfileInboundUuid": C["old_inbound"]}, "nodes": nodes})
def drop():
    for k, p in (("squad", "internal-squads"), ("node", "nodes"), ("profile", "config-profiles")):
        if C.get(k):
            try: api("DELETE", f"{p}/{C[k]}")
            except ApiErr as e:
                if e.code != 404: raise
def status():
    rows = sorted(plan()[2], reverse=True); g = C["gb"]
    print(f"  LTE на {C['main_name']}: " + (f"{g:g} ГБ на клиента в месяц" if g else "без лимита") + ", сброс 1 числа")
    shown = [r for r in rows if r[0] >= 1024 ** 2 or r[1] in C.get("users", {}) or not r[2]] if g else [r for r in rows if r[0] >= 1024 ** 2]
    for b, name, l, over in shown: print(f"    {name:<36} {b / GB:8.2f} из " + (f"{l:g} ГБ" if l else "∞") + ("   закрыт до 1 числа" if over else ""))
    print(f"    остальные клиенты ({len(rows) - len(shown)}) LTE в этом месяце не пользовались")
def num(s):
    try: x = float(s.replace(",", ".")); assert 0 <= x < 1e6; return int(x) if x == int(x) else x
    except Exception: sys.exit("  Лимит — число гигабайт (0 — без лимита).")
a = sys.argv[1:]
try:
    if a[0] == "sync": sync()
    elif a[0] == "limit": C["gb"] = num(a[1]); save(C); sync(); print(f"  Лимит: {C['gb']:g} ГБ." if C["gb"] else "  Без лимита.")
    elif a[0] == "user":
        if not any(u["username"] == a[1] for u in users()): sys.exit(f"  Клиента {a[1]} в панели нет (имя — как в панели).")
        us = C.setdefault("users", {})
        if a[2] == "default": us.pop(a[1], None)
        else: us[a[1]] = num(a[2])
        save(C); sync(); print("  Готово.")
    elif a[0] == "get": print(C.get(a[1], ""))
    else: {"create": create, "wait": wait, "switch": switch, "unsquad": unsquad, "resquad": resquad, "unswitch": unswitch, "drop": drop, "status": status, "unlim": unlim}[a[0]]()
except ApiErr as e: sys.exit(f"  {e}")
PYEOF
}

# ---------------------------------------------------------------- сервер
free_port() { local p; for _ in $(seq 50); do p=$((20000 + RANDOM % 39000)); ss -Hltn "sport = :$p" | grep -q . || { echo "$p"; return; }; done; }
fw_del() { local h; for h in $(nft -a list chain inet filter input 2>/dev/null | grep 'comment "rw-lte"' | grep -oE 'handle [0-9]+' | awk '{print $2}'); do nft delete rule inet filter input handle "$h" 2>/dev/null || true; done; }
fw_add() {
  local np pip; np="$(py get nport)"; pip="$(py get panel_ip)"
  if nft list chain inet filter input >/dev/null 2>&1; then
    fw_del
    nft insert rule inet filter input iifname "$BR" ip daddr "$NET.1" tcp dport "$P_RELAY" accept comment '"rw-lte"'
    nft insert rule inet filter input ip saddr "$pip" tcp dport "$np" accept comment '"rw-lte"'
  elif command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw allow from "$pip" to any port "$np" proto tcp >/dev/null; ufw allow in on "$BR" to any port "$P_RELAY" proto tcp >/dev/null
  fi
}
write_files() {
  local np lp ea ep pip image
  np="$(py get nport)"; lp="$(py get lport)"; ea="$(py get exit_addr)"; ep="$(py get exit_port)"; pip="$(py get panel_ip)"
  [[ "$ea" == *:* ]] && ea="[$ea]"
  image="$(sed -n 's/^ *image: *//p' "$NODE_DIR/docker-compose.yml" | head -1)"; [[ -n "$image" ]] || die "Не нашёл образ ноды в $NODE_DIR."
  mkdir -p "$LTE_DIR"; ( umask 077; printf 'NODE_PORT=%s\nSECRET_KEY=%s\n' "$lp" "$(py get secret)" > "$LTE_DIR/.env" )
  # Своя сеть контейнера обязательна: две ноды в одном network_mode: host не запускаются.
  cat > "$LTE_DIR/docker-compose.yml" <<EOF
services:
  remnanode-lte:
    container_name: remnanode-lte
    hostname: remnanode-lte
    image: $image
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    env_file:
      - .env
    ports:
      - "127.0.0.1:$P_LTE:$P_LTE"
      - "127.0.0.1:$lp:$lp"
    networks:
      - lte
networks:
  lte:
    driver_opts:
      com.docker.network.bridge.name: $BR
    ipam:
      config:
        - subnet: $NET.0/24
          gateway: $NET.1
EOF
  cat > "$HACFG" <<EOF
# lte-limit.sh: панель → LTE-нода и LTE-нода → выход каскада. Основной роутер 443 не трогает.
global
	maxconn 8000
	user haproxy
	group haproxy
defaults
	mode tcp
	timeout connect 10s
	timeout client 1h
	timeout server 1h
listen rw_lte_panel
	bind 0.0.0.0:$np
	tcp-request connection reject unless { src $pip 127.0.0.1 }
	server node 127.0.0.1:$lp
listen rw_lte_exit
	bind $NET.1:$P_RELAY transparent
	tcp-request connection reject unless { src $NET.0/24 }
	server exit $ea:$ep
EOF
  haproxy -c -q -f "$HACFG" || die "HAProxy не принял $HACFG."
  cat > /etc/systemd/system/rw-lte.service <<EOF
[Unit]
Description=Remnawave: связь LTE-ноды с панелью и выходом
After=network-online.target nftables.service docker.service rw-node-firewall.service
Wants=network-online.target
PartOf=nftables.service
[Service]
Type=notify
ExecStartPre=-$BIN _fw
ExecStart=/usr/sbin/haproxy -Ws -f $HACFG -p /run/rw-lte.pid
KillMode=mixed
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
  cat > /etc/systemd/system/rw-lte-sync.service <<EOF
[Unit]
Description=Remnawave: сверка лимита LTE
[Service]
Type=oneshot
ExecStart=$BIN _sync
EOF
  cat > /etc/systemd/system/rw-lte-sync.timer <<EOF
[Unit]
Description=Remnawave: сверка лимита LTE каждые 3 минуты
[Timer]
OnBootSec=2min
OnUnitActiveSec=3min
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}
install_self() {
  if [[ -f "$0" && "$0" != /dev/fd/* && "$0" != /proc/* ]]; then [[ "$(readlink -f "$0")" == "$BIN" ]] || install -m 0755 "$0" "$BIN"
  else curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/lte-limit.sh -o "$BIN.new" && mv "$BIN.new" "$BIN" && chmod 0755 "$BIN" || die "Не скачал lte-limit.sh с github."; fi
}
caddy_to() {  # $1 откуда, $2 куда: порт, на который Caddy отдаёт путь CDN
  grep -q "reverse_proxy 127.0.0.1:$2\b" "$CADDYFILE" && return 0
  cp -p "$CADDYFILE" "$DIR/Caddyfile.bak"
  sed -i "s/reverse_proxy 127\.0\.0\.1:$1\b/reverse_proxy 127.0.0.1:$2/" "$CADDYFILE"
  if grep -q "reverse_proxy 127.0.0.1:$2\b" "$CADDYFILE" && systemctl reload caddy; then return 0; fi
  cp -p "$DIR/Caddyfile.bak" "$CADDYFILE"; systemctl reload caddy || true; return 1
}
teardown() {  # порядок важен: сначала вернуть клиентов на основную ноду, потом удалять
  systemctl disable --now rw-lte-sync.timer >/dev/null 2>&1 || true
  if [[ -n "$(py get old_inbound)" ]]; then py resquad && py unswitch || return 1; fi
  caddy_to "$P_LTE" "$P_OLD" || warn "Caddy не переключился — проверь $CADDYFILE."
  py drop || return 1
  [[ -f "$LTE_DIR/docker-compose.yml" ]] && docker compose -f "$LTE_DIR/docker-compose.yml" down >/dev/null 2>&1
  systemctl disable --now rw-lte.service >/dev/null 2>&1 || true
  fw_del; rm -rf "$LTE_DIR" "$DIR" "$HACFG" /etc/systemd/system/rw-lte{,-sync}.service /etc/systemd/system/rw-lte-sync.timer
  systemctl daemon-reload
}

cmd_on() {
  local gb="${LTE_GB:-}"
  if [[ -s "$CONF" ]] && [[ "$(py get ready)" == True ]]; then
    install_self; py unlim   # заодно обновляем сам скрипт
    [[ -n "$gb" ]] && py limit "$gb"; ok "Уже включено, скрипт обновлён."; py status; return
  fi
  [[ -s "$CONF" ]] && { warn "Прошлая установка не закончилась — убираю её."; teardown || die "Не убрал остатки — см. выше."; }
  [[ -n "$gb" ]] || { rw_ask gb LTE_GB || read -rp "  Сколько ГБ LTE в месяц на клиента [50]: " gb; gb="${gb:-50}"; }
  [[ "$gb" =~ ^[0-9]+$ ]] || die "Лимит — целое число гигабайт."
  local c; for c in docker haproxy python3 curl; do command -v $c >/dev/null || die "Нет $c: это не вход каскада, поставленный remnanode-deploy.sh с --sni-router 1."; done
  grep -q "reverse_proxy 127.0.0.1:$P_OLD\b" "$CADDYFILE" || die "В $CADDYFILE нет пути CDN — LTE на этой ноде не настроен."
  PANEL_URL="${PANEL_URL:-}"; [[ -n "$PANEL_URL" ]] || { rw_ask PANEL_URL || read -rp "  URL панели: " PANEL_URL; }
  PANEL_URL="$(printf '%s' "$PANEL_URL" | tr -d '[:space:]')"; PANEL_URL="${PANEL_URL%/}"; [[ "$PANEL_URL" == http* ]] || PANEL_URL="https://$PANEL_URL"
  API_TOKEN="${API_TOKEN:-}"; [[ -n "$API_TOKEN" || ! -s "$TOKEN_FILE" ]] || API_TOKEN="$(cat "$TOKEN_FILE")"
  [[ -n "$API_TOKEN" ]] || { read -rsp "  API-токен панели: " API_TOKEN; echo; }
  # IP панели: тот же, что уже разрешён для основной ноды
  PANEL_IP="${PANEL_IP:-$(nft list chain inet filter input 2>/dev/null | grep 'rw-node-nodeport' | grep -oE 'ip saddr [0-9.]+' | awk '{print $3}' | head -1)}"
  [[ -n "$PANEL_IP" ]] || { local h="${PANEL_URL#*://}"; PANEL_IP="$(getent ahostsv4 "${h%%[:/]*}" | awk '{print $1; exit}')"; }
  [[ "$PANEL_IP" =~ ^[0-9.]+$ ]] || die "Не определил IP панели — задай --panel-ip."
  mkdir -p "$DIR"; chmod 700 "$DIR"
  P="$PANEL_URL" T="$(printf '%s' "$API_TOKEN" | tr -d '[:space:]')" G="$gb" PIP="$PANEL_IP" GW="$NET.1" RL="$P_RELAY" PL="$P_LTE" NP="$(free_port)" LP="$(free_port)" \
  IPS="$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ') $(curl -4 -s --max-time 8 https://api.ipify.org || true)" \
  python3 - "$CONF" <<'PY'
import json, os, sys
e = os.environ; os.umask(0o077)
json.dump({"panel": e["P"], "token": e["T"], "gb": int(e["G"]), "panel_ip": e["PIP"], "gw": e["GW"], "relay": int(e["RL"]), "p_lte": int(e["PL"]),
           "nport": int(e["NP"]), "lport": int(e["LP"]), "ips": e["IPS"].split()}, open(sys.argv[1], "w"))
PY
  install_self
  undo() { warn "Не получилось — возвращаю как было."; teardown && ok "LTE работает как раньше, без лимита." || warn "Откат не завершён: повтори  rw-lte off"; exit 1; }
  py create || undo
  ( write_files ) || undo
  log "Запускаю второй контейнер…"
  docker compose -f "$LTE_DIR/docker-compose.yml" up -d >/tmp/rw-lte-docker.log 2>&1 || { tail -5 /tmp/rw-lte-docker.log; undo; }
  systemctl enable rw-lte.service >/dev/null 2>&1; systemctl restart rw-lte.service || undo
  py wait || undo
  log "Открываю LTE клиентам…"; py sync >/dev/null || undo
  sleep 5
  local code; code="$(curl -s -o /dev/null --max-time 8 -w '%{http_code}' "http://127.0.0.1:$P_LTE/" || true)"
  [[ "$code" =~ ^[2-5][0-9][0-9]$ ]] || { warn "LTE-нода не отвечает на порту $P_LTE."; undo; }
  timeout 8 bash -c "exec 3<>/dev/tcp/127.0.0.1/$P_LTE" || undo
  py switch || undo
  caddy_to "$P_OLD" "$P_LTE" || undo
  py unsquad || undo
  python3 - "$CONF" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["ready"] = True; c.pop("secret", None); json.dump(c, open(sys.argv[1], "w"), ensure_ascii=False, indent=1)
PY
  systemctl enable --now rw-lte-sync.timer >/dev/null 2>&1
  py unlim || warn "Сквад lte-unlimited не создан — повтори on."
  ok "Лимит LTE включён: $gb ГБ на клиента в месяц."
  py status
  echo "  Посмотреть расход: rw-lte status · сменить лимит: rw-lte limit 100 · убрать: rw-lte off"
}
need() { [[ -s "$CONF" ]] || die "Лимит LTE здесь не включён."; }

case "$CMD" in
  on)     cmd_on ;;
  status) need; py status ;;
  limit)  need; [[ -n "${2:-}" ]] || die "Пример: rw-lte limit 50"; py limit "$2" ;;
  user)   need; [[ -n "${3:-}" ]] || die "Пример: rw-lte user ИМЯ 100"; py user "$2" "$3" ;;
  off)    need; teardown && { ok "Убрано: LTE снова на основной ноде, без лимита."; rm -f "$BIN"; } || die "Не закончил — см. выше, повтори rw-lte off." ;;
  _fw)    need; fw_add ;;
  _sync)  need; py sync ;;
  *)      usage ;;
esac
