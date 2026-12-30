#!/usr/bin/env bash
# =============================================================================
#  warp-domains.sh — поменять список доменов, идущих через WARP, на УЖЕ установленной ноде
#  (WARP в режиме «выбранные сервисы»). Правит только правило с outbound "warp".
#     bash warp-domains.sh list            — показать текущие домены
#     bash warp-domains.sh gemini          — добавить полный набор доменов Gemini/Google AI
#     bash warp-domains.sh add a.com,b.com — добавить свои
#     bash warp-domains.sh del a.com,b.com — убрать
#     bash warp-domains.sh all             — ВЕСЬ трафик через WARP (сайты не видят адрес подключения)
#     bash warp-domains.sh selected        — обратно: через WARP только домены из списка
#  Переменные: PANEL_URL, API_TOKEN (токен берётся из /root/.rw_node_token, если есть)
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
GEMINI="gemini.google.com,gemini.google,bard.google.com,aistudio.google.com,makersuite.google.com,ai.google.dev,generativelanguage.googleapis.com,notebooklm.google.com,notebooklm.google,labs.google,deepmind.google,clients6.google.com,jnn-pa.googleapis.com,accounts.google.com,gstatic.com,googleusercontent.com,apis.google.com,ogs.google.com,play.google.com"
CMD="${1:-list}"; ARG="${2:-}"
case "$CMD" in gemini) CMD=add; ARG="$GEMINI" ;; list|all|selected) ;; add|del) [[ -n "$ARG" ]] || { echo "Нужен список доменов через запятую"; exit 1; } ;; *) echo "Команды: list | gemini | add d1,d2 | del d1,d2 | all | selected"; exit 1 ;; esac
PANEL_URL="${PANEL_URL:-}"
[[ -n "$PANEL_URL" ]] || { rw_ask PANEL_URL || read -rp "URL панели (panel.example.com): " PANEL_URL; }
PANEL_URL="$(printf '%s' "$PANEL_URL" | tr -d '[:space:]')"; PANEL_URL="${PANEL_URL%/}"
[[ "$PANEL_URL" == http* ]] || PANEL_URL="https://$PANEL_URL"
API_TOKEN="${API_TOKEN:-}"
[[ -n "$API_TOKEN" || ! -s "$TOKEN_FILE" ]] || API_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
[[ -n "$API_TOKEN" ]] || { { rw_ask API_TOKEN || read -rsp "API-токен панели: " API_TOKEN; }; echo; API_TOKEN="$(printf '%s' "$API_TOKEN" | tr -d '[:space:]')"; }
RW_PANEL_URL="$PANEL_URL" RW_API_TOKEN="$API_TOKEN" RW_CMD="$CMD" RW_ARG="$ARG" RW_PROFILE="${PROFILE_UUID:-}" python3 - <<'PYEOF'
import json, os, sys, urllib.request
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
def api(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(PANEL + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + TOK); req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as r:
        d = json.loads(r.read().decode() or "{}"); return d.get("response", d)
profs = api("GET", "/api/config-profiles")
profs = profs.get("configProfiles", profs) if isinstance(profs, dict) else profs
found = []
for p in profs or []:
    if os.environ["RW_PROFILE"] and p["uuid"] != os.environ["RW_PROFILE"]: continue
    cfg = api("GET", f"/api/config-profiles/{p['uuid']}").get("config") or {}
    if any(o.get("tag") == "warp" for o in cfg.get("outbounds", [])): found.append((p, cfg))
if not found: sys.exit("В панели нет профиля с outbound «warp».")
if len(found) > 1:
    for i, (p, _) in enumerate(found, 1): print(f"  {i}) {p.get('name')}  {p['uuid']}")
    n = int(input("Номер профиля: ") or 1); found = [found[n - 1]]
p, cfg = found[0]
rules = cfg.setdefault("routing", {}).setdefault("rules", [])
is_all = lambda r: r.get("outboundTag") == "warp" and not r.get("domain") and r.get("network")
cmd0 = os.environ["RW_CMD"]
if cmd0 in ("all", "selected"):
    has = any(is_all(r) for r in rules)
    if cmd0 == "all" and not has:
        rules.append({"type": "field", "network": "tcp,udp", "outboundTag": "warp"})
    elif cmd0 == "selected" and has:
        cfg["routing"]["rules"] = [r for r in rules if not is_all(r)]
    else:
        print(f"Профиль {p.get('name')}: уже {'весь трафик' if has else 'только выбранные домены'} через WARP."); sys.exit(0)
    api("PATCH", "/api/config-profiles", {"uuid": p["uuid"], "config": cfg})
    print(f"Готово: профиль {p.get('name')} — " + ("весь трафик клиентов через WARP." if cmd0 == "all" else "через WARP только домены из списка."))
    sys.exit(0)
if any(is_all(r) for r in rules) and cmd0 == "list":
    print(f"Профиль {p.get('name')}: через WARP идёт ВЕСЬ трафик (вернуть выборочно: selected).")
rule = next((r for r in cfg.get("routing", {}).get("rules", []) if r.get("outboundTag") == "warp" and r.get("domain")), None)
if rule is None:
    sys.exit("Правила «домены → warp» нет: WARP, видимо, в режиме «весь трафик» (тогда через него и так идёт всё).")
cur = rule["domain"]; cmd = os.environ["RW_CMD"]
norm = lambda d: d if ":" in d else f"domain:{d}"
want = [norm(x) for x in os.environ["RW_ARG"].split(",") if x.strip()]
if cmd == "list":
    print(f"Профиль: {p.get('name')}\nЧерез WARP идут ({len(cur)}):"); print("  " + "\n  ".join(cur)); sys.exit(0)
new = cur + [d for d in want if d not in cur] if cmd == "add" else [d for d in cur if d not in want]
if new == cur: print("Ничего не изменилось."); sys.exit(0)
rule["domain"] = new
api("PATCH", "/api/config-profiles", {"uuid": p["uuid"], "config": cfg})
print(f"Готово: было {len(cur)}, стало {len(new)} доменов. Нода применит конфиг сама (перезапуск Xray на ней — секунды).")
PYEOF
