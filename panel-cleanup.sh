#!/usr/bin/env bash
# =============================================================================
#  panel-cleanup.sh — очистка панели Remnawave перед переустановкой нод
#
#  Удаляет: все хосты, все ноды, все профили конфигурации (инбаунды), кроме
#           Default-Profile, и служебные сущности мостов каскада
#           (пользователи и сквады «bridge-…» — их создаёт установщик и пересоздаст).
#  Оставляет: пользователей, сквады, шаблоны подписки (Xray JSON и др.), настройки.
#  Перед удалением сохраняет всё удаляемое в /root/rw-cleanup-<дата>.json.
#
#  Запуск (на любом сервере):
#     bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/panel-cleanup.sh) \
#          --panel-url mgmt.example.com --token ТОКЕН
#  Параметры: --dry-run (только показать), --yes (без подтверждения),
#             --keep-default-profile 0 (удалить и Default-Profile),
#             --keep-bridge 1 (не трогать пользователей/сквады bridge-…)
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

PLAN="$(mktemp)"
export RW_PANEL_URL="$PANEL_URL" RW_API_TOKEN="$API_TOKEN" RW_PLAN="$PLAN" \
       RW_KEEP_DEFAULT="${KEEP_DEFAULT_PROFILE:-1}" RW_KEEP_BRIDGE="${KEEP_BRIDGE:-0}"

PY="$(mktemp -d)"; trap 'rm -rf "$PLAN" "$PY"' EXIT
cat > "$PY/common.py" <<'PYEOF'
import json, os, sys, urllib.request, urllib.error
P = os.environ["RW_PANEL_URL"].rstrip("/"); T = os.environ["RW_API_TOKEN"]
DEFAULT = "00000000-0000-0000-0000-000000000000"
def api(m, p, b=None):
    r = urllib.request.Request(P + p, data=json.dumps(b).encode() if b is not None else None, method=m)
    r.add_header("Authorization", "Bearer " + T); r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=30) as x: return json.loads(x.read() or b"{}").get("response")
    except urllib.error.HTTPError as e:
        if e.code == 401: sys.exit("401: API-токен неверный или истёк (Settings → API Tokens).")
        return {"__err__": f"HTTP {e.code} {e.read().decode(errors='replace')[:200]}"}
    except urllib.error.URLError as e:
        sys.exit(f"Панель недоступна: {e.reason}")
def lst(x, key):
    if isinstance(x, dict) and "__err__" in x: sys.exit(f"Не прочитал {key}: {x['__err__']}")
    return x.get(key, []) if isinstance(x, dict) else (x or [])
PYEOF
cat > "$PY/plan.py" <<'PYEOF'
import os, sys; sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from common import *
hosts = lst(api("GET", "/api/hosts"), "hosts")
nodes = lst(api("GET", "/api/nodes"), "nodes")
profs = lst(api("GET", "/api/config-profiles"), "configProfiles")
keep_def = os.environ["RW_KEEP_DEFAULT"] != "0"
del_profs = [p for p in profs if not (keep_def and p["uuid"] == DEFAULT)]
full_profs = [api("GET", f"/api/config-profiles/{p['uuid']}") for p in del_profs]
# служебные пользователи/сквады мостов: bridge-<суффикс> по тегам bridge-in-<суффикс>
busers, bsquads = [], []
if os.environ["RW_KEEP_BRIDGE"] != "1":
    tags = {i.get("tag", "") for fp in full_profs for i in ((fp or {}).get("config") or {}).get("inbounds", [])}
    for t in sorted(tags):
        if not t.startswith("bridge-in-"): continue
        u = api("GET", "/api/users/by-username/" + ("bridge-" + t[len("bridge-in-"):])[:36])
        if isinstance(u, dict) and "__err__" not in u and u: busers.append(u)
    sq = api("GET", "/api/internal-squads")
    bsquads = [s for s in lst(sq, "internalSquads") if str(s.get("name", "")).startswith("bridge-")]
plan = {"hosts": hosts, "nodes": nodes, "profiles": full_profs, "bridge_users": busers, "bridge_squads": bsquads}
json.dump(plan, open(os.environ["RW_PLAN"], "w"), ensure_ascii=False)
print(f"Будет удалено в {P}:")
print(f"  хосты ({len(hosts)}): " + (", ".join(h.get("remark", "?") for h in hosts) or "—"))
print(f"  ноды ({len(nodes)}): " + (", ".join(f"{n.get('name')} ({n.get('address')})" for n in nodes) or "—"))
print(f"  профили ({len(del_profs)}): " + (", ".join(p.get("name", "?") for p in del_profs) or "—"))
if busers or bsquads:
    print(f"  служебное каскада: пользователи " + (", ".join(u.get("username", "?") for u in busers) or "—")
          + "; сквады " + (", ".join(s.get("name", "?") for s in bsquads) or "—"))
if keep_def and any(p["uuid"] == DEFAULT for p in profs): print("Останется: Default-Profile.")
print("Останутся: пользователи, сквады, шаблоны подписки.")
PYEOF
cat > "$PY/delete.py" <<'PYEOF'
import os, sys; sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from common import *
plan = json.load(open(os.environ["RW_PLAN"])); bad = 0
def rm(kind, path, name):
    global bad
    r = api("DELETE", path)
    if isinstance(r, dict) and "__err__" in r: bad += 1; print(f"  [!] {kind} «{name}»: {r['__err__']}")
    else: print(f"  удалено: {kind} «{name}»")
for h in plan["hosts"]: rm("хост", f"/api/hosts/{h['uuid']}", h.get("remark"))
for n in plan["nodes"]: rm("нода", f"/api/nodes/{n['uuid']}", n.get("name"))
for u in plan["bridge_users"]: rm("пользователь", f"/api/users/{u.get('uuid') or u.get('id')}", u.get("username"))
for s in plan["bridge_squads"]: rm("сквад", f"/api/internal-squads/{s['uuid']}", s.get("name"))
for p in plan["profiles"]:
    if p: rm("профиль", f"/api/config-profiles/{p['uuid']}", p.get("name"))
print("Готово." if not bad else f"Готово, ошибок: {bad} (см. выше).")
print("Дальше: переустанавливай ноды (remnanode-deploy.sh), потом setup-auto.sh.")
sys.exit(1 if bad else 0)
PYEOF

# 1. Собрать план и бэкап
python3 "$PY/plan.py"

if [[ "${DRY_RUN:-0}" == "1" ]]; then echo "Пробный прогон (--dry-run): ничего не удалено."; exit 0; fi
BACKUP="/root/rw-cleanup-$(date +%Y%m%d-%H%M%S).json"
( umask 077; cp "$PLAN" "$BACKUP" 2>/dev/null ) || { BACKUP="./rw-cleanup-$(date +%Y%m%d-%H%M%S).json"; ( umask 077; cp "$PLAN" "$BACKUP" ); }
echo "Копия удаляемого: $BACKUP"
if [[ "${YES:-0}" != "1" ]]; then
  { rw_ask CONFIRM || read -rp "Напиши УДАЛИТЬ, чтобы продолжить: " CONFIRM; }
  [[ "$(printf '%s' "$CONFIRM" | tr -d '[:space:]')" == "УДАЛИТЬ" ]] || { echo "Отменено, ничего не удалено."; exit 1; }
fi

# 2. Удалить: хосты → ноды → служебное мостов → профили (профиль не удалить, пока им пользуется нода)
python3 "$PY/delete.py"
