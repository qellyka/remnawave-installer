#!/usr/bin/env bash
# =============================================================================
#  youtube-mode.sh — YouTube с российского входа через zapret (там он без рекламы)
#
#    обычно:         клиент → вход (РФ) → zapret → YouTube
#    zapret сломался: клиент → вход (РФ) → выход → YouTube   (само, и само обратно)
#
#  Как устроено: у входа появляется outbound «yt-direct» с меткой; пакеты с этой меткой
#  обрабатывает nfqws. Xray раз в 20 с проверяет этот путь и, если он мёртв, шлёт YouTube
#  в «to-exit». Раз в 5 минут сервер сам проверяет YouTube и при поломке ищет другую
#  стратегию. Токен панели нужен только для on/remove и на сервере не сохраняется.
#
#  Запуск на ВХОДЕ каскада:
#     bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/youtube-mode.sh) on
#  Дальше:  rw-youtube status | exit | auto | next | retest | remove
#  Параметры: PANEL_URL, API_TOKEN, PROFILE_UUID, ZAPRET_TAG, YT_VIDEO_URL (см. README)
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
DIR=/etc/rw-youtube; BIN=/usr/local/sbin/rw-youtube; NFQWS=/usr/local/sbin/rw-nfqws
FAKE="$DIR/tls_google.bin"; ZAPRET_TAG="${ZAPRET_TAG:-v72.13}"
MARK=22868          # 0x5954 — метка трафика YouTube от Xray (sockopt.mark outbound «yt-direct»)
QNUM=5954; TUSER=rwyt
TOKEN_FILE=/root/.rw_node_token
CMD="${1:-help}"

C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_D=$'\e[2m'; C_B=$'\e[1m'; C_0=$'\e[0m'
ok()   { echo "  ${C_G}✓${C_0} $*"; }
log()  { echo "  ${C_D}…${C_0} $*"; }
warn() { echo "  ${C_Y}!${C_0} $*"; }
die()  { echo "  ${C_R}✗ $*${C_0}" >&2; exit 1; }
st()   { cat "$DIR/$1" 2>/dev/null || true; }          # прочитать состояние
put()  { printf '%s\n' "$2" > "$DIR/$1"; }

usage() { cat <<EOF
youtube-mode.sh — YouTube через российский вход с zapret (без рекламы), с запасным путём через выход

  on       включить: zapret, подбор стратегии, правила в панели (нужен API-токен, один раз)
  status   как сейчас идёт YouTube
  exit     вручную пустить YouTube через выход (будет с рекламой)
  auto     вернуть: zapret, а если он сломался — сам уйдёт на выход и сам вернётся
  retest   подобрать стратегию заново
  next     взять следующую рабочую (страница открывается, а видео не грузится)
  remove   убрать всё (правила в панели тоже)

После «on» скрипт лежит на сервере: команды запускай как  rw-youtube status
EOF
}

# ---------------------------------------------------------------- стратегии nfqws
# Собраны из рабочих конфигов сообщества за осень 2026; какая подойдёт — решает подбор.
strat() {
  local g="--dpi-desync-fake-tls=$FAKE" s="--dpi-desync-split-seqovl=681 --dpi-desync-split-seqovl-pattern=$FAKE"
  case "$1" in
    1)  echo "--ip-id=zero --dpi-desync=hostfakesplit --dpi-desync-hostfakesplit-mod=host=www.google.com --dpi-desync-fooling=ts" ;;
    2)  echo "--dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-fooling=ts $g" ;;
    3)  echo "--ip-id=zero --dpi-desync=multisplit --dpi-desync-split-pos=1 $s" ;;
    4)  echo "--dpi-desync=fake,multisplit --dpi-desync-repeats=8 --dpi-desync-fooling=ts --dpi-desync-split-pos=1 $s $g" ;;
    5)  echo "--ip-id=zero --dpi-desync=fake,fakedsplit --dpi-desync-repeats=6 --dpi-desync-split-pos=1 --dpi-desync-fooling=ts $g" ;;
    6)  echo "--dpi-desync=fake --dpi-desync-repeats=5 --dpi-desync-fooling=ts --dpi-desync-fake-tls-mod=rnd,dupsid,sni=www.google.com" ;;
    7)  echo "--dpi-desync=multidisorder --dpi-desync-split-pos=midsld" ;;
    8)  echo "--dpi-desync=multidisorder --dpi-desync-split-pos=1,sniext+1,midsld" ;;
    9)  echo "--dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,midsld --dpi-desync-repeats=6 --dpi-desync-fooling=badseq $g" ;;
    10) echo "--dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,midsld --dpi-desync-repeats=6 --dpi-desync-fooling=md5sig $g" ;;
    11) echo "--wssize=1:6 --dpi-desync=multidisorder --dpi-desync-split-pos=1,midsld" ;;
    0)  echo "" ;;   # без обработки: вдруг у хостера YouTube не блокируют
  esac
}
STRATS="0 1 2 3 4 5 6 7 8 9 10 11"

nfqws_args() {  # $1 — для youtube.com/ytimg, $2 — для googlevideo (само видео)
  echo "--qnum=$QNUM --user=$TUSER --filter-tcp=443 --hostlist-domains=googlevideo.com $(strat "$2") --new --filter-tcp=443 $(strat "$1")"
}
use_strat() {
  put strat_yt "$1"; put strat_gv "$2"; put args "NFQWS_ARGS=$(nfqws_args "$1" "$2")"
  systemctl restart rw-youtube.service; sleep 0.5
}

# ---------------------------------------------------------------- проверка с этого сервера
# Запросы идут от отдельного пользователя: их трафик проходит тот же nfqws, что и YouTube клиентов.
fetch() { setpriv --reuid "$TUSER" --regid "$TUSER" --clear-groups \
            curl -4 -sL --compressed -A 'Mozilla/5.0' -o /dev/null --connect-timeout 5 --max-time 9 -w '%{http_code} %{size_download}' "$1" 2>/dev/null || true; }
test_yt() {  # страница целиком (ловит и заморозку после ~16 КБ) + картинка
  local c s; read -r c s <<< "$(fetch https://www.youtube.com/)"
  [[ "$c" == 200 && "${s%.*}" -ge 40000 ]] || return 1
  read -r c s <<< "$(fetch https://i.ytimg.com/vi/jNQXAC9IVRw/hqdefault.jpg)"; [[ "$c" == 200 ]]
}
test_gv() {  # серверы видео: важно, что TLS прошёл и пришёл любой HTTP-ответ
  local u c s
  for u in https://redirector.googlevideo.com/report_mapping?di=no ${YT_VIDEO_URL:-}; do
    read -r c s <<< "$(fetch "$u")"; [[ -n "$c" && "$c" != 000 ]] || return 1
  done
}
twice() { "$1" && "$1"; }

find_strat() {  # подбирает отдельно для сайта и для видео; кладёт все рабочие в good_yt / good_gv
  local n yt="" gv="" a b
  for n in $STRATS; do
    use_strat "$n" "$n"
    a="—"; b="—"
    twice test_yt && { yt="$yt $n"; a="да"; }
    twice test_gv && { gv="$gv $n"; b="да"; }
    [[ "${QUIET:-0}" == 1 ]] || printf '    стратегия %-2s  сайт: %-3s  видео: %s\n' "$n" "$a" "$b"
  done
  put good_yt "$(echo $yt)"; put good_gv "$(echo $gv)"
  if [[ -n "$yt" && -n "$gv" ]]; then
    set -- $yt; a=$1; set -- $gv; use_strat "$a" "$1"; return 0
  fi
  use_strat 1 1; return 1
}

# ---------------------------------------------------------------- путь: zapret или выход
# Закрываем прямой путь → Xray видит, что «yt-direct» мёртв, и сам шлёт YouTube в «to-exit».
block()   { nft -f - <<EOF
table inet rw_ytblock
delete table inet rw_ytblock
table inet rw_ytblock {
  chain out {
    type filter hook output priority 0; policy accept;
    meta mark and 0xffff == $MARK meta l4proto tcp reject with tcp reset
  }
}
EOF
}
unblock() { nft delete table inet rw_ytblock 2>/dev/null || true; }
is_blocked() { nft list table inet rw_ytblock >/dev/null 2>&1; }

queue_on() {
  sysctl -qw net.netfilter.nf_conntrack_acct=1 2>/dev/null || true
  nft -f - <<EOF
table inet rw_zapret
delete table inet rw_zapret
table inet rw_zapret {
  chain predefrag {
    type filter hook output priority -401; policy accept;
    meta mark and 0x40000000 != 0 notrack
  }
  chain post {
    type filter hook postrouting priority 101; policy accept;
    meta mark and 0x40000000 != 0 return
    meta mark and 0xffff == $MARK tcp dport 443 ct original packets 1-12 queue num $QNUM bypass
    meta skuid $(id -u "$TUSER") tcp dport 443 ct original packets 1-12 queue num $QNUM bypass
  }
}
EOF
}
queue_off() { nft delete table inet rw_zapret 2>/dev/null || true; }

need_on() { [[ -s "$DIR/args" ]] || die "Сначала включи:  youtube-mode.sh on"; }

# ---------------------------------------------------------------- установка
install_nfqws() {
  id "$TUSER" >/dev/null 2>&1 || useradd -r -M -s /usr/sbin/nologin "$TUSER"
  mkdir -p "$DIR"; chmod 755 "$DIR"
  if [[ ! -x "$NFQWS" || ! -s "$FAKE" ]]; then
    log "Собираю nfqws из zapret $ZAPRET_TAG (около минуты)..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq git make gcc libc6-dev libnetfilter-queue-dev libmnl-dev libcap-dev zlib1g-dev nftables curl python3 >/dev/null 2>&1 \
      || die "apt-get не поставил пакеты для сборки."
    local t; t="$(mktemp -d)"
    git -c advice.detachedHead=false clone -q --depth 1 --branch "$ZAPRET_TAG" https://github.com/bol-van/zapret.git "$t/z" || die "Не скачал zapret с github.com."
    make -C "$t/z/nfq" >/dev/null 2>&1 || die "nfqws не собрался."
    install -m 0755 "$t/z/nfq/nfqws" "$NFQWS"
    install -m 0644 "$t/z/files/fake/tls_clienthello_www_google_com.bin" "$FAKE"; rm -rf "$t"
  fi
  modprobe nfnetlink_queue 2>/dev/null || true
  queue_on || die "Ядро не поддерживает NFQUEUE (часто так на OpenVZ/LXC) — zapret здесь не заработает."
  ok "nfqws установлен."
}
install_units() {
  if [[ -n "${SELF_SRC:-}" ]]; then install -m 0755 "$SELF_SRC" "$BIN"
  elif [[ -f "$0" && "$0" != /dev/fd/* && "$0" != /proc/* ]]; then [[ "$(readlink -f "$0")" == "$BIN" ]] || install -m 0755 "$0" "$BIN"
  else curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/youtube-mode.sh -o "$BIN.new" \
         && mv "$BIN.new" "$BIN" && chmod 0755 "$BIN" || die "Не скачал youtube-mode.sh с github."; fi
  cat > /etc/systemd/system/rw-youtube.service <<EOF
[Unit]
Description=Remnawave: zapret (nfqws) для YouTube
After=network-online.target nftables.service
PartOf=nftables.service
StartLimitIntervalSec=0
[Service]
EnvironmentFile=$DIR/args
ExecStartPre=$BIN _queue-on
ExecStart=$NFQWS \$NFQWS_ARGS
ExecStopPost=$BIN _queue-off
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
  cat > /etc/systemd/system/rw-youtube-watch.service <<EOF
[Unit]
Description=Remnawave: проверка YouTube через zapret
After=rw-youtube.service
[Service]
Type=oneshot
ExecStart=$BIN _watch
EOF
  cat > /etc/systemd/system/rw-youtube-watch.timer <<EOF
[Unit]
Description=Remnawave: проверка YouTube каждые 5 минут
[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}

panel() {  # $1 — on | off
  PANEL_URL="${PANEL_URL:-}"
  [[ -n "$PANEL_URL" ]] || { rw_ask PANEL_URL || read -rp "  URL панели (panel.example.com): " PANEL_URL; }
  PANEL_URL="$(printf '%s' "$PANEL_URL" | tr -d '[:space:]')"; PANEL_URL="${PANEL_URL%/}"
  [[ "$PANEL_URL" == http* ]] || PANEL_URL="https://$PANEL_URL"
  API_TOKEN="${API_TOKEN:-}"
  [[ -n "$API_TOKEN" || ! -s "$TOKEN_FILE" ]] || API_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
  [[ -n "$API_TOKEN" ]] || { { rw_ask API_TOKEN || read -rsp "  API-токен панели: " API_TOKEN; }; echo; API_TOKEN="$(printf '%s' "$API_TOKEN" | tr -d '[:space:]')"; }
  local ips; ips="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ') $(curl -4 -s --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  RW_PANEL_URL="$PANEL_URL" RW_API_TOKEN="$API_TOKEN" RW_ACT="$1" RW_IPS="$ips" RW_MARK="$MARK" RW_PROFILE="${PROFILE_UUID:-}" python3 - <<'PYEOF'
import json, os, socket, sys, urllib.request, urllib.error
P = os.environ["RW_PANEL_URL"]; T = os.environ["RW_API_TOKEN"]; ON = os.environ["RW_ACT"] == "on"
YT = ["domain:" + d for d in ("youtube.com", "youtu.be", "yt.be", "ytimg.com", "googlevideo.com", "ggpht.com",
      "youtube-nocookie.com", "youtubekids.com", "youtubei.googleapis.com", "youtube.googleapis.com")]
def api(m, p, b=None):
    r = urllib.request.Request(P + p, data=json.dumps(b).encode() if b is not None else None, method=m)
    r.add_header("Authorization", "Bearer " + T); r.add_header("Content-Type", "application/json"); r.add_header("User-Agent", "rw-youtube")
    try:
        with urllib.request.urlopen(r, timeout=30) as x: return json.loads(x.read() or b"{}").get("response")
    except urllib.error.HTTPError as e:
        sys.exit(f"  Панель ответила {e.code}: {e.read().decode(errors='replace')[:300]}")
    except urllib.error.URLError as e: sys.exit(f"  Панель недоступна: {e.reason}")
def lst(x, k): return (x.get(k, []) if isinstance(x, dict) else x) or []
def v4(a):
    try: return {i[4][0] for i in socket.getaddrinfo(a, None, socket.AF_INET)}
    except OSError: return set()
uuid = os.environ["RW_PROFILE"]
if not uuid:
    ips = set(os.environ["RW_IPS"].split())
    mine = [n for n in lst(api("GET", "/api/nodes"), "nodes") if not n.get("name", "").endswith("-LTE") and v4(n.get("address", "")) & ips and (n.get("configProfile") or {}).get("activeConfigProfileUuid")]
    if len(mine) != 1: sys.exit("  Не нашёл в панели ноду с адресом этого сервера. Укажи профиль: --profile-uuid UUID")
    uuid = mine[0]["configProfile"]["activeConfigProfileUuid"]
prof = api("GET", f"/api/config-profiles/{uuid}"); cfg = prof["config"]; before = json.dumps(cfg, sort_keys=True)
outs = cfg.setdefault("outbounds", []); rt = cfg.setdefault("routing", {}); rules = rt.setdefault("rules", [])
if ON and not any(o.get("tag") == "to-exit" for o in outs):
    sys.exit("  Эта нода — не вход каскада (нет outbound «to-exit»): запасного пути для YouTube не будет. Ничего не меняю.")
# сначала убрать своё — и для повторного запуска, и для remove
is_yt = lambda r: r.get("balancerTag") == "yt" or (r.get("outboundTag") == "block" and "domain:googlevideo.com" in (r.get("domain") or []))
rules[:] = [r for r in rules if not is_yt(r)]
outs[:] = [o for o in outs if o.get("tag") != "yt-direct"]
bal = [b for b in rt.get("balancers", []) if b.get("tag") != "yt"]
if bal: rt["balancers"] = bal
else: rt.pop("balancers", None)
if (cfg.get("burstObservatory") or {}).get("subjectSelector") == ["yt-direct"]: cfg.pop("burstObservatory")
if ON:
    # старое «YouTube напрямую с входа» заменяется новым правилом
    for r in rules:
        if r.get("outboundTag") == "direct" and r.get("domain"):
            r["domain"] = [d for d in r["domain"] if d not in YT and d != "geosite:youtube"]
    rules[:] = [r for r in rules if r.get("domain") != []]
    outs.append({"tag": "yt-direct", "protocol": "freedom", "settings": {"domainStrategy": "UseIPv4"},
                 "streamSettings": {"sockopt": {"mark": int(os.environ["RW_MARK"])}}})
    i = next((k for k, r in enumerate(rules) if r.get("outboundTag") == "to-exit"), len(rules))
    # QUIC отбиваем: приложение сразу переходит на TCP, который и обрабатывает zapret
    rules[i:i] = [{"type": "field", "domain": YT, "network": "udp", "port": "443", "outboundTag": "block"},
                  {"type": "field", "domain": YT, "balancerTag": "yt"}]
    rt.setdefault("balancers", []).append({"tag": "yt", "selector": ["yt-direct"], "strategy": {"type": "random"}, "fallbackTag": "to-exit"})
    cfg["burstObservatory"] = {"subjectSelector": ["yt-direct"], "pingConfig": {
        "destination": "https://www.youtube.com/generate_204", "connectivity": "", "interval": "20s", "sampling": 2, "timeout": "6s"}}
if json.dumps(cfg, sort_keys=True) == before: print(f"  Профиль «{prof.get('name')}» уже в нужном виде.")
else:
    api("PATCH", "/api/config-profiles", {"uuid": uuid, "config": cfg})
    print(f"  Профиль «{prof.get('name')}»: " + ("YouTube → zapret, запасной путь → выход." if ON else "правила YouTube убраны."))
if ON:
    for t in lst(api("GET", "/api/subscription-templates"), "templates"):
        if t.get("templateType") != "XRAY_JSON" or t.get("name") not in ("Split RU", "auto"): continue
        j = api("GET", f"/api/subscription-templates/{t['uuid']}")["templateJson"]; rs = (j.get("routing") or {}).get("rules") or []
        final = next((r for r in reversed(rs) if r.get("network") == "tcp,udp" and not r.get("domain")), None)
        ru = next((k for k, r in enumerate(rs) if r.get("outboundTag") == "direct" and (r.get("domain") or "geoip:ru" in (r.get("ip") or []))), None)
        if not final or ru is None or any("domain:googlevideo.com" in (r.get("domain") or []) for r in rs[:ru]): continue
        rs.insert(ru, {"domain": YT, **{k: final[k] for k in ("outboundTag", "balancerTag") if k in final}})
        api("PATCH", "/api/subscription-templates", {"uuid": t["uuid"], "templateJson": j})
        print(f"  Шаблон «{t['name']}»: YouTube всегда через VPN (кэши Google в РФ шли мимо).")
PYEOF
}

# ---------------------------------------------------------------- команды
locked() { exec 9>"$DIR/lock"; flock -w "${1:-600}" 9 || die "Уже идёт проверка — повтори через минуту."; }

cmd_on() {
  local s
  install_nfqws; locked; put mode auto; put fails 0
  put args "NFQWS_ARGS=$(nfqws_args 1 1)"; install_units
  systemctl enable rw-youtube.service >/dev/null 2>&1
  echo "  Подбираю стратегию (2–5 минут):"
  if find_strat; then unblock; put state zapret; ok "Стратегии: сайт — $(st strat_yt), видео — $(st strat_gv)."
  else block; put state auto-exit; warn "Ни одна стратегия не прошла. YouTube пока пойдёт через выход; буду пробовать снова каждые 30 минут."; fi
  panel on
  systemctl enable --now rw-youtube-watch.timer >/dev/null 2>&1
  ok "Готово. Клиентам — обновить подписку. Проверь на телефоне само видео:"
  echo "    не грузится — ${C_B}rw-youtube next${C_0};   пустить через выход — ${C_B}rw-youtube exit${C_0}"
}
cmd_retest() {
  need_on; locked; echo "  Подбираю стратегию:"
  if find_strat; then put fails 0; ok "Стратегии: сайт — $(st strat_yt), видео — $(st strat_gv)."
    [[ "$(st mode)" == exit ]] && { warn "YouTube вручную пущен через выход; вернуть — rw-youtube auto"; return 0; }
    unblock; put state zapret
  else block; [[ "$(st mode)" == exit ]] || put state auto-exit; warn "Ни одна не прошла — YouTube идёт через выход."; fi
}
cmd_next() {  # следующая рабочая стратегия для видео, по кругу
  need_on; locked
  local cur i take; cur="$(st strat_gv)"; local -a g; read -ra g <<< "$(st good_gv)"
  (( ${#g[@]} > 1 )) || { warn "Других рабочих стратегий для видео нет. Подобрать заново: rw-youtube retest; через выход: rw-youtube exit"; return 0; }
  take="${g[0]}"
  for i in "${!g[@]}"; do if [[ "${g[i]}" == "$cur" ]]; then take="${g[(i + 1) % ${#g[@]}]}"; fi; done
  use_strat "$(st strat_yt)" "$take"; ok "Видео: стратегия $cur → $take (рабочие: ${g[*]}). Проверь видео на телефоне."
}
cmd_exit() { need_on; locked; put mode exit; put state manual-exit; block; ok "YouTube уйдёт через выход в течение минуты. Вернуть: rw-youtube auto"; }
cmd_auto() {
  need_on; locked; put mode auto; put fails 0
  if twice test_yt && twice test_gv; then unblock; put state zapret; ok "YouTube вернётся на zapret в течение минуты."
  else log "Текущая стратегия не работает — подбираю заново."; flock -u 9; cmd_retest; fi
}
cmd_status() {
  need_on
  case "$(st state)" in
    zapret)      ok "YouTube идёт с этого сервера через zapret (без рекламы)." ;;
    manual-exit) warn "YouTube идёт через выход — включено вручную. Вернуть: rw-youtube auto" ;;
    auto-exit)   warn "YouTube идёт через выход: zapret не прошёл проверку. Вернётся сам, когда заработает." ;;
  esac
  echo "  Стратегии: сайт — $(st strat_yt), видео — $(st strat_gv); рабочие для видео: $(st good_gv)"
  systemctl is-active --quiet rw-youtube.service && ok "nfqws работает" || warn "nfqws не запущен: journalctl -u rw-youtube -n 20"
  test_yt && ok "сайт открывается с сервера" || warn "сайт с сервера не открывается"
  test_gv && ok "серверы видео отвечают" || warn "серверы видео не отвечают"
}
cmd_watch() {  # раз в 5 минут
  [[ -s "$DIR/args" ]] || exit 0
  exec 9>"$DIR/lock"; flock -n 9 || exit 0
  [[ "$(st mode)" == exit ]] && { is_blocked || block; exit 0; }
  if [[ "$(st state)" == auto-exit ]]; then
    is_blocked || block
    if test_yt && test_gv; then :; else
      local t; t=$(( $(st fails) + 1 )); put fails "$t"; (( t % 6 == 0 )) || exit 0   # полный подбор — раз в 30 минут
      QUIET=1 find_strat || exit 0
    fi
    unblock; put state zapret; put fails 0; echo "YouTube снова через zapret (стратегии $(st strat_yt)/$(st strat_gv))"; exit 0
  fi
  if test_yt && test_gv; then put fails 0; exit 0; fi
  local f; f=$(( $(st fails) + 1 )); put fails "$f"
  (( f >= 2 )) || { echo "Проверка YouTube не прошла (1 из 2)"; exit 0; }
  block; put state auto-exit; echo "zapret перестал проходить — YouTube через выход, подбираю новую стратегию"
  if QUIET=1 find_strat; then unblock; put state zapret; put fails 0; echo "Нашёл: $(st strat_yt)/$(st strat_gv) — YouTube снова через zapret"
  else put fails 0; fi
}
cmd_remove() {
  panel off
  systemctl disable --now rw-youtube-watch.timer rw-youtube.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/rw-youtube{,-watch}.service /etc/systemd/system/rw-youtube-watch.timer; systemctl daemon-reload
  queue_off; unblock; rm -rf "$DIR" "$NFQWS" "$BIN"; ok "Убрано: YouTube идёт через выход, как остальное."
}

[[ "$CMD" == help || $EUID -eq 0 ]] || die "Запусти от root."
case "$CMD" in
  on) cmd_on ;; status) cmd_status ;; exit) cmd_exit ;; auto) cmd_auto ;; retest) cmd_retest ;; next) cmd_next ;; remove) cmd_remove ;;
  _watch) cmd_watch ;; _queue-on) queue_on ;; _queue-off) queue_off ;; *) usage ;;
esac
