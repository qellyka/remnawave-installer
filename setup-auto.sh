#!/usr/bin/env bash
# =============================================================================
#  setup-auto.sh — хост «Автовыбор» + приведение хостов и шаблонов в порядок
#
#  Через API панели:
#    • шаблон «auto»: в балансировщик попадают ТОЛЬКО хосты «<флаг> XX | Reality XHTTP»;
#      проверка — СКАЧИВАНИЕМ 64 КБ (burstObservatory, GET), а не generate_204: ТСПУ
#      «замораживает» путь после ~16 КБ, маленькая проба проходит, и балансировщик
#      выбирал мёртвый хост. Пробы разнесены во времени (без всплеска рукопожатий);
#    • профили нод: мост «to-exit» из «settings.vnext» в плоский формат — Xray 26.12.22
#      убрал vnext, и вход с ним после обновления не запустится; + xmux на мосту;
#    • хосты «… | Reality XHTTP» — явный xmux: не больше 2–3 соединений (правило ТСПУ);
#    • шаблоны «auto», «Split RU», «Cascade RU»: domainStrategy IPOnDemand;
#      банки, Ozon, WB, Авито, VK, Яндекс, mos.ru, nalog.gov.ru — напрямую с устройства
#      (с IPIfNonMatch правило geoip:ru для доменов не срабатывало);
#    • хосты «… | Reality XHTTP» — скрыты (живут только внутри автовыбора),
#      остальные хосты без шаблона получают «Split RU»;
#    • хостам привязываются их ноды (у входа каскада — вход и выход);
#    • YouTube в шаблонах — всегда через VPN (кэши Google в РФ шли мимо);
#    • --cascade-only FI-01,PL-01 (или all) — выключает прямые хосты этих выходов,
#      --direct-on FI-01 (или all) — включает обратно; без флагов не трогает;
#    • создаёт хост «🇪🇺 Автовыбор», если его нет.
#  Запуск (на любом сервере):
#     PANEL_URL=panel.example.com bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/setup-auto.sh)
#  Переменные: API_TOKEN (иначе /root/.rw_node_token), DRY_RUN=1, KEEP_XHTTP_VISIBLE=1,
#              PROBE_URL (URL проверки автовыбора; ответ должен быть > 16 КБ)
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
TOKEN_FILE="/root/.rw_node_token"
PANEL_URL="${PANEL_URL:-}"
[[ -n "$PANEL_URL" ]] || { rw_ask PANEL_URL || read -rp "URL панели (panel.example.com): " PANEL_URL; }
PANEL_URL="$(printf '%s' "$PANEL_URL" | tr -d '[:space:]')"; PANEL_URL="${PANEL_URL%/}"
[[ "$PANEL_URL" == http* ]] || PANEL_URL="https://$PANEL_URL"
API_TOKEN="${API_TOKEN:-}"
[[ -n "$API_TOKEN" || ! -s "$TOKEN_FILE" ]] || API_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
[[ -n "$API_TOKEN" ]] || { { rw_ask API_TOKEN || read -rsp "API-токен панели: " API_TOKEN; }; echo; API_TOKEN="$(printf '%s' "$API_TOKEN" | tr -d '[:space:]')"; }

RW_PANEL_URL="$PANEL_URL" RW_API_TOKEN="$API_TOKEN" RW_DRY="${DRY_RUN:-0}" \
RW_CASC="${CASCADE_ONLY:-}" RW_DIRECT="${DIRECT_ON:-}" RW_KEEP_VIS="${KEEP_XHTTP_VISIBLE:-0}" RW_PROBE_URL="${PROBE_URL:-}" python3 - <<'PYEOF'
import json, os, sys, urllib.request, urllib.error
P = os.environ["RW_PANEL_URL"].rstrip("/"); T = os.environ["RW_API_TOKEN"]
DRY = os.environ["RW_DRY"] == "1"; KEEP_VIS = os.environ["RW_KEEP_VIS"] == "1"
def api(m, p, b=None):
    r = urllib.request.Request(P + p, data=json.dumps(b).encode() if b is not None else None, method=m)
    r.add_header("Authorization", "Bearer " + T); r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=30) as x: return json.loads(x.read() or b"{}").get("response")
    except urllib.error.HTTPError as e:
        if e.code == 401: sys.exit("401: API-токен неверный или истёк (Settings → API Tokens).")
        return {"__err__": f"HTTP {e.code} {e.read().decode(errors='replace')[:200]}"}
def done(what, r):
    bad = isinstance(r, dict) and "__err__" in r
    print(f"  {'[DRY] ' if DRY else ''}{what}: {r['__err__'] if bad else 'ok'}")
def write(m, p, b, what):
    if DRY: print(f"  [DRY] {what}"); return None
    r = api(m, p, b); done(what, r); return r

PROBE_URL = os.environ.get("RW_PROBE_URL") or "https://speed.cloudflare.com/__down?bytes=65536"
XMUX = {"maxConnections": "2-3", "cMaxReuseTimes": 0, "hMaxRequestTimes": "600-900", "hMaxReusableSecs": "1800-3000"}
BANK = ["domain:tbank-online.com", "domain:skcrtxr.com", "domain:tinkoff.com",
        "domain:sberbank.com", "domain:alfabank.com", "domain:vtb.com"]
RU_APPS = [  # маркетплейсы, VK, Яндекс и госсервисы, которые сверяют IP (хостинг = «VPN»)
    "domain:ozon.ru", "domain:ozon.com", "domain:ozonru.me", "domain:ozonusercontent.com", "domain:ozonecdn.net",
    "domain:ozon.st", "domain:ozon.tech", "domain:ozon.travel", "domain:ozon.by",
    "domain:wildberries.ru", "domain:wb.ru", "domain:wbbasket.ru", "domain:wbstatic.net",
    "domain:wbcontent.net", "domain:wildberries.by", "domain:avito.ru", "domain:avito.st",
    "domain:vk.com", "domain:vk.me", "domain:vkuser.net", "domain:vkuservideo.net", "domain:userapi.com",
    "domain:mycdn.me", "domain:yandex.com", "domain:yandex.net", "domain:yastatic.net",
    "domain:okko.tv", "domain:premier.one", "domain:lenta.com", "domain:gosuslugi.com",
    "domain:mos.ru", "domain:nalog.gov.ru"]
YT = ["domain:" + d for d in ("youtube.com", "youtu.be", "yt.be", "ytimg.com", "googlevideo.com", "ggpht.com",
      "youtube-nocookie.com", "youtubekids.com", "youtubei.googleapis.com", "youtube.googleapis.com")]
tl = api("GET", "/api/subscription-templates")["templates"]
byname = {t["name"]: t["uuid"] for t in tl if t["templateType"] == "XRAY_JSON"}
AUTO, SPLIT = byname.get("auto"), byname.get("Split RU")
if not AUTO: sys.exit("Нет шаблона Xray JSON «auto» — сначала создай его.")

print("Шаблоны:")
for name in ("auto", "Split RU", "Cascade RU"):
    u = byname.get(name)
    if not u: continue
    j = api("GET", f"/api/subscription-templates/{u}")["templateJson"]
    j.setdefault("routing", {})["domainStrategy"] = "IPOnDemand"
    # банки/антифрод не в .ru — напрямую (иначе банк видит два разных IP и не пускает)
    for r in j["routing"].get("rules", []):
        if r.get("outboundTag") == "direct" and any(d in ("domain:ru", "domain:gosuslugi.ru") for d in r.get("domain", [])):
            # в Split RU и auto .ru уже напрямую — добавляем только домены вне .ru
            extra = BANK + [d for d in RU_APPS if not (d.endswith(".ru") and "domain:ru" in r["domain"])]
            r["domain"] += [d for d in extra if d not in r["domain"]]
            break
    # YouTube — всегда через VPN: у кэшей Google в сетях провайдеров РФ адреса российские,
    # и по правилу geoip:ru видео уходило мимо VPN.
    rs = j["routing"].get("rules", [])
    fin = next((r for r in reversed(rs) if r.get("network") == "tcp,udp" and not r.get("domain")), None)
    ru = next((k for k, r in enumerate(rs) if "geoip:ru" in (r.get("ip") or []) or "domain:ru" in (r.get("domain") or [])), None)
    if fin and ru is not None and not any("domain:googlevideo.com" in (r.get("domain") or []) for r in rs[:ru]):
        rs.insert(ru, {"domain": YT, **{k: fin[k] for k in ("outboundTag", "balancerTag") if k in fin}})
    if name == "auto":
        # observatory закрывает ответ, не читая тело; burstObservatory c GET читает целиком
        sel = (j.get("observatory") or {}).get("subjectSelector") or ["auto"]
        j.pop("observatory", None)
        j["burstObservatory"] = {"subjectSelector": sel, "pingConfig": {
            "destination": PROBE_URL, "connectivity": "", "httpMethod": "GET",
            "interval": "2m", "sampling": 3, "timeout": "15s"}}
        for ih in (j.get("remnawave") or {}).get("injectHosts", []):
            ih.setdefault("selector", {})["pattern"] = r"^\S+\s+[A-Z]{2}\s*\|\s*Reality XHTTP"
    write("PATCH", "/api/subscription-templates", {"uuid": u, "templateJson": j},
          f"«{name}»: IPOnDemand, банки и маркетплейсы напрямую" + (", проверка скачиванием 64 КБ, только Reality XHTTP" if name == "auto" else ""))

print("Профили нод:")
# Xray 26.12.22 удалил «settings.vnext» у VLESS-outbound: профиль входа с мостом в старом
# формате после обновления образа ноды просто не запустится. Плоский формат понимает и 26.11.x.
profs = api("GET", "/api/config-profiles"); profs = profs.get("configProfiles", profs) if isinstance(profs, dict) else profs
for p in profs or []:
    full = api("GET", f"/api/config-profiles/{p['uuid']}"); cfg = (full or {}).get("config") or {}
    changed = []
    for o in cfg.get("outbounds", []):
        st = o.get("settings") or {}
        if o.get("protocol") in ("vless", "vmess", "trojan") and isinstance(st.get("vnext"), list) and st["vnext"]:
            v = st["vnext"][0]; u = (v.get("users") or [{}])[0]
            flat = {"address": v.get("address"), "port": v.get("port"), **u}
            if o.get("protocol") == "vless": flat.setdefault("encryption", "none")
            o["settings"] = flat; changed.append(o.get("tag"))
        xs = (o.get("streamSettings") or {}).get("xhttpSettings")
        if o.get("tag") == "to-exit" and isinstance(xs, dict) and "xmux" not in (xs.get("extra") or {}):
            xs.setdefault("extra", {})["xmux"] = XMUX; changed.append("to-exit xmux")
    if changed:
        write("PATCH", "/api/config-profiles", {"uuid": p["uuid"], "config": cfg},
              f"«{p.get('name')}»: {', '.join(changed)} -> плоский формат / xmux")
print("Хосты:")
hosts = api("GET", "/api/hosts"); hosts = hosts.get("hosts", hosts) if isinstance(hosts, dict) else hosts
# Ноды хостов: нода, на которой стоит профиль хоста; у входа каскада — ещё и выход
# (его мост узнаём по пути XHTTP: у to-exit входа и bridge-in выхода он один и тот же).
nodes = api("GET", "/api/nodes"); nodes = nodes.get("nodes", nodes) if isinstance(nodes, dict) else nodes
pcfg = {}
def prof_cfg(u):
    if u not in pcfg:
        r = api("GET", f"/api/config-profiles/{u}"); pcfg[u] = ((r or {}).get("config") or {}) if isinstance(r, dict) and "__err__" not in r else {}
    return pcfg[u]
on_prof = {}
for n in nodes or []:
    u = (n.get("configProfile") or {}).get("activeConfigProfileUuid")
    if u: on_prof.setdefault(u, []).append(n["uuid"])
bridge_path = {}   # путь моста -> uuid нод выхода
for u, ns in on_prof.items():
    for ib in prof_cfg(u).get("inbounds", []):
        if str(ib.get("tag", "")).startswith("bridge-in-"):
            pth = ((ib.get("streamSettings") or {}).get("xhttpSettings") or {}).get("path")
            if pth: bridge_path.setdefault(pth, []).extend(ns)
def want_nodes(h):
    pu = (h.get("inbound") or {}).get("configProfileUuid")
    if not pu or pu not in on_prof: return None
    want = list(on_prof[pu])
    for o in prof_cfg(pu).get("outbounds", []):
        if o.get("tag") == "to-exit":
            pth = (((o.get("streamSettings") or {}).get("xhttpSettings")) or {}).get("path")
            want += [x for x in bridge_path.get(pth, []) if x not in want]
    return want
names = {n["uuid"]: n.get("name") for n in nodes or []}
for h in hosts or []:
    w = want_nodes(h)
    if w and sorted(w) != sorted(h.get("nodes") or []):
        write("PATCH", "/api/hosts", {"uuid": h["uuid"], "nodes": w},
              f"«{h.get('remark')}» -> ноды: {', '.join(names.get(x, x) for x in w)}")
# --cascade-only all | "FI-01,PL-01" — выключить прямые хосты этих выходов; --direct-on … — включить обратно
def pick(v): return None if v in ("", "0") else ("all" if v.lower() in ("1", "all") else {x.strip().lower() for x in v.split(",")})
off, on = pick(os.environ["RW_CASC"]), pick(os.environ["RW_DIRECT"])
known = {str(v).lower() for v in names.values()}
for v in (off, on):
    if isinstance(v, set) and v - known: sys.exit(f"Нет таких нод: {', '.join(sorted(v - known))}. Есть: {', '.join(sorted(map(str, names.values())))}")
exits = {n for ns in bridge_path.values() for n in ns}
for h in hosts or []:
    own = on_prof.get((h.get("inbound") or {}).get("configProfileUuid"), [])
    if not own or not set(own) <= exits: continue        # не прямой хост выхода
    nm = {str(names[x]).lower() for x in own}
    hit = lambda v: v == "all" or (v and nm & v)
    want = True if hit(off) else False if hit(on) else None
    if want is not None and bool(h.get("isDisabled")) != want:
        write("PATCH", "/api/hosts", {"uuid": h["uuid"], "isDisabled": want}, f"«{h.get('remark')}» ({', '.join(names[x] for x in own)}, напрямую) -> {'выключен' if want else 'включён'}")
have_auto = None
for h in hosts or []:
    rm = h.get("remark") or ""
    if h.get("xrayJsonTemplateUuid") == AUTO or "Автовыбор" in rm:
        have_auto = h; continue
    if "Reality XHTTP" in rm and "xmux" not in (h.get("xhttpExtraParams") or {}):
        xp = dict(h.get("xhttpExtraParams") or {}); xp["xmux"] = XMUX
        write("PATCH", "/api/hosts", {"uuid": h["uuid"], "xhttpExtraParams": xp}, f"«{rm}» -> xmux: не больше 2–3 соединений")
    if "Reality XHTTP" in rm and not KEEP_VIS:
        if not h.get("isHidden"):
            write("PATCH", "/api/hosts", {"uuid": h["uuid"], "isHidden": True}, f"«{rm}» -> скрыт (только в автовыборе)")
    elif SPLIT and not h.get("xrayJsonTemplateUuid"):
        write("PATCH", "/api/hosts", {"uuid": h["uuid"], "xrayJsonTemplateUuid": SPLIT}, f"«{rm}» -> шаблон Split RU")

if have_auto:
    print(f"Хост «{have_auto.get('remark')}» уже есть.")
else:
    profs = api("GET", "/api/config-profiles"); profs = profs.get("configProfiles", profs)
    dp = next((p for p in profs if p["uuid"] == "00000000-0000-0000-0000-000000000000"), None) or profs[0]
    ib = (api("GET", f"/api/config-profiles/{dp['uuid']}").get("inbounds") or [None])[0]
    if not ib: sys.exit("В Default-Profile нет инбаунда — не к чему привязать хост «Автовыбор».")
    write("POST", "/api/hosts", {
        "remark": "🇪🇺 Автовыбор", "address": "auto.local", "port": 1234, "fingerprint": "firefox",
        "securityLayer": "DEFAULT", "tags": ["AUTO"], "xrayJsonTemplateUuid": AUTO,
        # только Xray JSON (Happ и т.п.): остальным форматам этот «хост» не понятен
        "excludeFromSubscriptionTypes": ["STASH", "SINGBOX", "XRAY_BASE64", "MIHOMO", "CLASH"],
        "inbound": {"configProfileUuid": dp["uuid"], "configProfileInboundUuid": ib["uuid"]}},
        "создан хост «🇪🇺 Автовыбор»")
print("Готово. Клиентам — обновить подписку." if not DRY else "Пробный прогон, ничего не изменено.")
PYEOF
