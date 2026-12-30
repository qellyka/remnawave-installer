#!/usr/bin/env bash
# =============================================================================
#  exit-ip.sh — выход в интернет со ВТОРОГО IPv4 на уже установленной ноде
#
#  Зачем: если клиент подключается к тому же адресу, с которого уходит его трафик,
#  российские приложения через «проверки IP» узнают этот адрес и сдают его — сервер
#  банят за дни. Со вторым адресом клиенты подключаются к основному, а сайты видят второй.
#
#  Что делает: прописывает второй адрес на интерфейсе (если хостер не прописал),
#  закрывает на него входящие (сканер не найдёт там Reality), проверяет, что интернет
#  с него работает, и ставит в профиле ноды outbound "direct": sendThrough + UseIPv4.
#  Запуск на сервере с нодой:
#     bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/exit-ip.sh) --exit-ip 1.2.3.4
#     ... status — что сейчас;  ... revert — вернуть выход на основной адрес
#  Параметры: EXIT_IP, PANEL_URL, API_TOKEN, PROFILE_UUID (см. README «Параметры»)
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
CMD="${1:-apply}"
case "$CMD" in apply|revert|status) ;; *) echo "Команды: apply (по умолчанию) | revert | status"; exit 1 ;; esac
[[ $EUID -eq 0 ]] || { echo "Запусти от root."; exit 1; }
ok()   { echo "  ✓ $*"; }
warn() { echo "  ! $*"; }
is_pub4() {
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  local a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
  ! { [[ $a == 10 || $a == 127 || $a == 0 || $a -ge 224 ]] || [[ $a == 172 && $b -ge 16 && $b -le 31 ]] \
      || [[ $a == 192 && $b == 168 ]] || [[ $a == 100 && $b -ge 64 && $b -le 127 ]] || [[ $a == 169 && $b == 254 ]]; }
}
seen_from() {  # $1 — адрес, с которого сделать запрос; печатает IP, который видят сайты
  local r
  r=$(curl -4 -s --max-time 10 ${1:+--interface "$1"} https://api.ipify.org 2>/dev/null || true)
  [[ "$r" =~ ^[0-9.]+$ ]] || r=$(curl -4 -s --max-time 10 ${1:+--interface "$1"} https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' || true)
  printf '%s' "$r"
}
MAIN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oE 'src [0-9.]+' | awk '{print $2}' || true)
PUB_MAIN=$(seen_from "")

if [[ "$CMD" == "status" ]]; then
  echo "  Основной адрес: ${MAIN_IP:-?} (снаружи: ${PUB_MAIN:-?})"
  if [[ -s /usr/local/bin/rw-exit-ip.sh ]]; then
    _x=$(sed -n 's/^EXIT_IP=\([0-9.]*\);.*/\1/p' /usr/local/bin/rw-exit-ip.sh)
    echo "  Второй адрес для выхода: $_x — снаружи виден как: $(seen_from "$_x")"
    nft list table inet rw_exitip >/dev/null 2>&1 && ok "входящие на $_x закрыты" || warn "правило nftables для $_x не стоит"
  else
    echo "  Второй адрес для выхода не настроен."
  fi
  exit 0
fi

EXIT_IP="${EXIT_IP:-}"
if [[ "$CMD" == "apply" ]]; then
  CAND=""
  for _a in $(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1); do
    [[ "$_a" != "$MAIN_IP" ]] && is_pub4 "$_a" && { CAND="$_a"; break; }
  done
  echo "  Клиенты подключаются к $MAIN_IP. Второй IPv4 — адрес, с которого их трафик уйдёт в интернет."
  echo "  Его выдаёт хостер как «дополнительный IP»; A-запись домена ноды оставь на основном."
  while [[ -z "$EXIT_IP" ]]; do
    { rw_ask EXIT_IP || read -rp "  Второй IPv4${CAND:+ [$CAND]}: " EXIT_IP; }
    EXIT_IP="$(printf '%s' "${EXIT_IP:-$CAND}" | tr -cd '0-9.')"
    if ! is_pub4 "$EXIT_IP" || [[ "$EXIT_IP" == "$MAIN_IP" ]]; then
      warn "Нужен публичный IPv4, отличный от основного ($MAIN_IP)."; EXIT_IP=""
    fi
  done
  EXIT_IF=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
  ADDED=false
  ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$EXIT_IP" || ADDED=true
  {
    echo '#!/usr/bin/env bash'
    echo '# Второй IPv4 — только для выхода в интернет (exit-ip.sh / remnanode-deploy.sh).'
    echo "EXIT_IP=$EXIT_IP; EXIT_IF=$EXIT_IF"
    cat <<'RWX'
ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$EXIT_IP" || ip addr add "$EXIT_IP/32" dev "$EXIT_IF"
if command -v nft >/dev/null 2>&1; then
  nft delete table inet rw_exitip 2>/dev/null || true
  printf 'table inet rw_exitip {\n chain input {\n  type filter hook input priority -10; policy accept;\n  ip daddr %s ct state new drop comment "rw-exit-ip"\n }\n}\n' "$EXIT_IP" | nft -f -
fi
exit 0
RWX
  } > /usr/local/bin/rw-exit-ip.sh
  chmod +x /usr/local/bin/rw-exit-ip.sh
  printf '%s\n' '[Unit]' 'Description=Remnawave: второй IPv4 для выхода' \
    'After=network-online.target nftables.service' 'Wants=network-online.target' 'PartOf=nftables.service' \
    '[Service]' 'Type=oneshot' 'RemainAfterExit=yes' 'ExecStart=/usr/local/bin/rw-exit-ip.sh' \
    '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/rw-exit-ip.service
  systemctl daemon-reload
  systemctl enable rw-exit-ip.service >/dev/null 2>&1 || true
  systemctl restart rw-exit-ip.service 2>/dev/null || /usr/local/bin/rw-exit-ip.sh || true
  command -v nft >/dev/null 2>&1 || warn "nft не найден — входящие на $EXIT_IP не закрыты (apt install nftables)."
  SEEN=$(seen_from "$EXIT_IP")
  if [[ "$SEEN" != "$EXIT_IP" ]]; then
    warn "С адреса $EXIT_IP интернет не работает (снаружи виден: ${SEEN:-ничего})."
    warn "Проверь в панели хостера, что адрес привязан к этому серверу. Ничего не меняю."
    systemctl disable --now rw-exit-ip.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/rw-exit-ip.service /usr/local/bin/rw-exit-ip.sh
    nft delete table inet rw_exitip 2>/dev/null || true
    [[ "$ADDED" == "true" ]] && ip addr del "$EXIT_IP/32" dev "$EXIT_IF" 2>/dev/null || true
    echo "  Без второго IP: весь трафик через WARP — warp-domains.sh all (если WARP на ноде уже есть)."
    exit 1
  fi
  ok "Интернет с $EXIT_IP работает, входящие на него закрыты."
else
  if [[ -s /usr/local/bin/rw-exit-ip.sh ]]; then
    _x=$(sed -n 's/^EXIT_IP=\([0-9.]*\);.*/\1/p' /usr/local/bin/rw-exit-ip.sh)
    systemctl disable --now rw-exit-ip.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/rw-exit-ip.service /usr/local/bin/rw-exit-ip.sh
    nft delete table inet rw_exitip 2>/dev/null || true
    ok "Правило для $_x снято (сам адрес с интерфейса не убираю — его прописал хостер или он нужен)."
  fi
fi

PANEL_URL="${PANEL_URL:-}"
[[ -n "$PANEL_URL" ]] || { rw_ask PANEL_URL || read -rp "  URL панели (panel.example.com): " PANEL_URL; }
PANEL_URL="$(printf '%s' "$PANEL_URL" | tr -d '[:space:]')"; PANEL_URL="${PANEL_URL%/}"
[[ "$PANEL_URL" == http* ]] || PANEL_URL="https://$PANEL_URL"
API_TOKEN="${API_TOKEN:-}"
[[ -n "$API_TOKEN" || ! -s "$TOKEN_FILE" ]] || API_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
[[ -n "$API_TOKEN" ]] || { { rw_ask API_TOKEN || read -rsp "  API-токен панели: " API_TOKEN; }; echo; API_TOKEN="$(printf '%s' "$API_TOKEN" | tr -d '[:space:]')"; }

RW_PANEL_URL="$PANEL_URL" RW_API_TOKEN="$API_TOKEN" RW_CMD="$CMD" RW_MY_IP="${PUB_MAIN:-$MAIN_IP}" \
RW_OUT_IP="$EXIT_IP" RW_PROFILE="${PROFILE_UUID:-}" python3 - <<'PYEOF'
import json, os, socket, sys, urllib.request, urllib.error
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
def api(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(PANEL + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + TOK); req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            d = json.loads(r.read().decode() or "{}"); return d.get("response", d)
    except urllib.error.HTTPError as e:
        sys.exit(f"Панель ответила {e.code}: {e.read().decode(errors='replace')[:200]}")
def resolve(a):
    try: return {i[4][0] for i in socket.getaddrinfo(a, None, socket.AF_INET)}
    except Exception: return set()
uuid = os.environ["RW_PROFILE"]
if not uuid:
    my_ip = os.environ["RW_MY_IP"]
    nodes = api("GET", "/api/nodes"); nodes = nodes.get("nodes", nodes) if isinstance(nodes, dict) else nodes
    cand = [n for n in nodes or [] if (n.get("configProfile") or {}).get("activeConfigProfileUuid")]
    mine = [n for n in cand if my_ip and my_ip in resolve(n.get("address", ""))]
    if len(mine) == 1:
        pick = mine[0]
    else:
        print(f"  Не нашёл ноду по IP {my_ip or '?'} однозначно — выбери:")
        for i, n in enumerate(cand, 1): print(f"    {i}) {n.get('name')}  {n.get('address')}")
        k = int(input("  Номер: ") or 0)
        if not 1 <= k <= len(cand): sys.exit("Отмена.")
        pick = cand[k - 1]
    uuid = pick["configProfile"]["activeConfigProfileUuid"]
    print(f"  Нода: {pick.get('name')} ({pick.get('address')})")
prof = api("GET", f"/api/config-profiles/{uuid}"); cfg = prof["config"]
d = next((o for o in cfg.get("outbounds", []) if o.get("tag") == "direct"), None)
if d is None: sys.exit("В профиле нет outbound «direct».")
before = d.get("sendThrough")
if os.environ["RW_CMD"] == "apply":
    d["sendThrough"] = os.environ["RW_OUT_IP"]
    d.setdefault("settings", {})["domainStrategy"] = "UseIPv4"   # с IPv4-адреса к IPv6-сайтам не уйти
else:
    d.pop("sendThrough", None)
if d.get("sendThrough") == before and os.environ["RW_CMD"] != "apply":
    print("  В профиле второго IP и так нет."); sys.exit(0)
api("PATCH", "/api/config-profiles", {"uuid": uuid, "config": cfg})
if os.environ["RW_CMD"] == "apply":
    print(f"  Готово: профиль «{prof.get('name')}» — выход с {d['sendThrough']}, только IPv4. Нода применит сама за секунды.")
else:
    print(f"  Готово: профиль «{prof.get('name')}» — выход снова с основного адреса.")
PYEOF
