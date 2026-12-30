#!/usr/bin/env bash
# =============================================================================
#  fix-reality-fp.sh — починить «то работает, то нет» на Xray 26.9.8+
#
#  С Xray 26.9.8 сервер Reality отклоняет ClientHello без ключа X25519MLKEM768
#  (XTLS/REALITY 8cdf7bf). Хосты и каскадные мосты с fingerprint random/ios/edge/...
#  поэтому часть подключений теряют. Скрипт через API панели:
#    • хосты:   fingerprint -> firefox (или FP=safari/chrome);
#    • профили: outbound-ы Reality (мост «to-exit») -> тот же fingerprint;
#    • профили: убирает minClientVer у Reality-инбаундов — он отсекает клиентов
#      со старым ядром (Happ на ПК и т.п.), а устаревших и так отсекает MLKEM-проверка.
#  Запускать на любом сервере (ходит только в API панели):
#     PANEL_URL=panel.example.com bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/fix-reality-fp.sh)
#  Переменные: API_TOKEN (иначе /root/.rw_node_token или вопрос), FP=firefox,
#              KEEP_MINVER=1 — не трогать minClientVer, DRY_RUN=1 — только показать.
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

RW_PANEL_URL="$PANEL_URL" RW_API_TOKEN="$API_TOKEN" RW_FP="${FP:-firefox}" \
RW_KEEP_MINVER="${KEEP_MINVER:-0}" RW_DRY="${DRY_RUN:-0}" python3 - <<'PYEOF'
import json, os, sys, urllib.request, urllib.error
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
FP = os.environ["RW_FP"]; DRY = os.environ["RW_DRY"] == "1"
KEEP_MINVER = os.environ["RW_KEEP_MINVER"] == "1"
GOOD = {FP}  # приводим всё к одному отпечатку
def api(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(PANEL + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + TOK); req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            d = json.loads(r.read().decode() or "{}"); return d.get("response", d)
    except urllib.error.HTTPError as e:
        if e.code == 401: sys.exit("Панель ответила 401: API-токен неверный или отозван (Settings → API Tokens).")
        raise RuntimeError(f"{method} {path}: HTTP {e.code} {e.read().decode(errors='replace')[:200]}")
tag = "[DRY] " if DRY else ""

# --- хосты ---
hosts = api("GET", "/api/hosts"); hosts = hosts.get("hosts", hosts) if isinstance(hosts, dict) else hosts
fixed = 0
for h in hosts or []:
    cur = (h.get("fingerprint") or "").strip()
    if cur in GOOD: continue
    print(f"  {tag}хост «{h.get('remark')}»: fingerprint {cur or '(пусто)'} -> {FP}")
    if not DRY:
        try: api("PATCH", "/api/hosts", {"uuid": h["uuid"], "fingerprint": FP}); fixed += 1
        except RuntimeError as e: print(f"    не удалось: {e}")
print(f"Хосты: исправлено {fixed}" if not DRY else "")

# --- профили нод ---
profs = api("GET", "/api/config-profiles")
profs = profs.get("configProfiles", profs) if isinstance(profs, dict) else profs
for p in profs or []:
    cfg = api("GET", f"/api/config-profiles/{p['uuid']}").get("config") or {}
    changes = []
    for o in cfg.get("outbounds", []):
        rs = (o.get("streamSettings") or {}).get("realitySettings")
        if rs is not None and rs.get("fingerprint") not in GOOD:
            changes.append(f"outbound {o.get('tag')}: fingerprint {rs.get('fingerprint')} -> {FP}")
            rs["fingerprint"] = FP
    if not KEEP_MINVER:
        for ib in cfg.get("inbounds", []):
            rs = (ib.get("streamSettings") or {}).get("realitySettings") or {}
            if rs.get("minClientVer"):
                changes.append(f"inbound {ib.get('tag')}: убираю minClientVer {rs['minClientVer']}")
                rs.pop("minClientVer")
    if not changes: continue
    print(f"  профиль «{p.get('name')}»:")
    for c in changes: print(f"    {tag}{c}")
    if not DRY:
        try: api("PATCH", "/api/config-profiles", {"uuid": p["uuid"], "config": cfg})
        except RuntimeError as e: print(f"    не удалось: {e}")
print("Готово. Ноды перезапустят Xray сами (секунды). Клиентам — обновить подписку."
      if not DRY else "Это был пробный прогон (DRY_RUN=1), ничего не изменено.")
PYEOF
