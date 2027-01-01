#!/usr/bin/env bash
# Remnawave — установка ноды с НУЛЯ на чистом сервере — by qellyka
#
# Заходишь на чистый Ubuntu/Debian, запускаешь — скрипт делает всё сам:
#   - ставит Docker + Compose, если их нет;
#   - авторизуется в панели API-токеном (или пробует выпустить его из логина);
#   - ставит Caddy: сайт-заглушка + сертификат Let's Encrypt, который Caddy
#     сам продлевает (Xray перечитывает файлы сертификата раз в час);
#   - создаёт в панели профиль (Reality gRPC, Reality XHTTP, Hysteria2,
#     опционально CDN-XHTTP через Yandex CDN и BRIDGE_IN) и саму ноду;
#   - разворачивает контейнер remnanode и ждёт, пока панель его увидит;
#   - опционально выпускает Cloudflare WARP и выводит через него трафик
#     (весь или только выбранные сервисы), проверяя, что страна WARP-IP
#     совпадает со страной сервера;
#   - каскад: выходная нода получает мост BRIDGE_IN (VLESS+Reality+XHTTP) и
#     сервисного пользователя; входная нода (роль "entry") подключается к
#     выбранному выходу, RU-сайты отпускает напрямую, остальное шлёт в выход;
#   - разводка по SNI: HAProxy на 443 читает имя сайта в ClientHello (TLS не
#     расшифровывает) и раздаёт TCP-потоки транспортам (XHTTP, gRPC, мост) —
#     снаружи один порт 443, остальные порты закрыты;
#   - вход каскада: российские сайты на устройстве клиента (шаблон Split RU), выбранные
#     сервисы (например YouTube) — напрямую с входа; канал вход → выход по IPv4 или IPv6;
#   - фрагментация ClientHello на хостах (Final Mask) — против обрезания TLS на 443;
#   - маскировка Reality: self-steal (SNI = свой домен, Reality на 443,
#     сайт-заглушка за ним через PROXY protocol) или чужой SNI-донор;
#   - создаёт хосты с именами вида "🇩🇪 DE | Reality gRPC", добавляет
#     инбаунды в сквады;
#   - выбирает случайный NODE_PORT и открывает его только для IP панели.
#
# Авторизация в v3: данные (/api/nodes, /api/hosts, ...) принимают ТОЛЬКО
# API-токен (Settings -> API Tokens). Админский JWT из логина там даёт 403.
# Токен кладётся в /root/.rw_node_token (chmod 600) для повторных прогонов.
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
export DEBIAN_FRONTEND=noninteractive
# UTF-8 локаль нужна, чтобы ${#var} считал символы (выравнивание в выводе).
if locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then export LC_ALL=C.UTF-8; fi

# ============================================================================
#  UI: цвета, шаги, спиннер. Без TTY (или NO_COLOR=1) — простой вывод.
# ============================================================================
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  UI_TTY=1
  C_RST=$'\033[0m'; C_B=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[38;5;203m'; C_GRN=$'\033[38;5;114m'; C_YEL=$'\033[38;5;221m'
  C_BLU=$'\033[38;5;111m'; C_MAG=$'\033[38;5;177m'; C_CYN=$'\033[38;5;80m'
else
  UI_TTY=0; C_RST=""; C_B=""; C_DIM=""; C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_MAG=""; C_CYN=""
fi
LOG_FILE="/var/log/remnanode-deploy.log"
STEP_N=0; STEP_TOTAL=12
Q="  ${C_MAG}?${C_RST} "          # префикс вопросов

log()  { printf '  %s›%s %s\n' "$C_CYN" "$C_RST" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '  %s⚠ %s%s\n' "$C_YEL" "$*" "$C_RST"; }
die()  {
  printf '\r\033[K\n  %s%s✗ %s%s\n' "$C_RED" "$C_B" "$*" "$C_RST" >&2
  [[ -s "$LOG_FILE" ]] && printf '  %sподробности: %s%s\n' "$C_DIM" "$LOG_FILE" "$C_RST" >&2
  exit 1
}
hr()   { printf '  %s┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄%s\n' "$C_DIM" "$C_RST"; }
kv()   {  # ключ-значение с выравниванием по символам (не байтам — кириллица)
  local n=${#1} pad
  pad=$(( n < 14 ? 14 - n : 1 ))
  printf '  %s│%s %s%s%*s%s %s\n' "$C_DIM" "$C_RST" "$C_DIM" "$1" "$pad" "" "$C_RST" "$2"
}

step() {
  STEP_N=$((STEP_N + 1))
  printf '\n  %s╭─%s %s%s%02d/%02d%s %s%s%s\n' "$C_MAG" "$C_RST" "$C_B" "$C_MAG" \
    "$STEP_N" "$STEP_TOTAL" "$C_RST" "$C_B" "$1" "$C_RST"
  printf '  %s╰─%s %s' "$C_MAG" "$C_RST" "$C_DIM"
  local i filled=$(( STEP_N * 30 / STEP_TOTAL ))
  for ((i = 0; i < 30; i++)); do (( i < filled )) && printf '━' || printf '┄'; done
  printf '%s\n' "$C_RST"
}

# spin "сообщение" команда [аргументы...] — вывод команды уходит в $LOG_FILE
spin() {
  local msg="$1"; shift
  local t0=$SECONDS rc=0
  printf '\n### %s — %s\n' "$(date '+%F %T')" "$msg" >> "$LOG_FILE"
  if [[ $UI_TTY -eq 0 ]]; then
    log "$msg..."
    "$@" >> "$LOG_FILE" 2>&1 || rc=$?
  else
    "$@" >> "$LOG_FILE" 2>&1 &
    local pid=$! i=0
    local -a fr=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    printf '\033[?25l'
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s%s%s %s %s%ds%s\033[K' "$C_CYN" "${fr[i % 10]}" "$C_RST" "$msg" "$C_DIM" $((SECONDS - t0)) "$C_RST"
      i=$((i + 1)); sleep 0.08
    done
    wait "$pid" || rc=$?
    printf '\r\033[K\033[?25h'
  fi
  if [[ $rc -eq 0 ]]; then
    printf '  %s✓%s %s %s%ds%s\n' "$C_GRN" "$C_RST" "$msg" "$C_DIM" $((SECONDS - t0)) "$C_RST"
  else
    printf '  %s✗%s %s %s(код %d)%s\n' "$C_RED" "$C_RST" "$msg" "$C_DIM" "$rc" "$C_RST"
    tail -n 6 "$LOG_FILE" | sed "s/^/    ${C_DIM}│ /; s/\$/${C_RST}/"
  fi
  return $rc
}

banner() {
  local -a L=(
    "┏━┓┏━╸┏┳┓┏┓╻┏━┓┏┓╻┏━┓╺┳┓┏━╸"
    "┣┳┛┣╸ ┃┃┃┃┗┫┣━┫┃┗┫┃ ┃ ┃┃┣╸ "
    "╹┗╸┗━╸╹ ╹╹ ╹╹ ╹╹ ╹┗━┛╺┻┛┗━╸"
  )
  local -a C=("$C_MAG" "$C_BLU" "$C_CYN")
  printf '\n'
  for i in 0 1 2; do
    printf '   %s%s%s%s\n' "$C_B" "${C[$i]}" "${L[$i]}" "$C_RST"
    [[ $UI_TTY -eq 1 ]] && sleep 0.06
  done
  printf '   %sустановка ноды Remnawave с нуля · by qellyka%s\n' "$C_DIM" "$C_RST"
  printf '   %sобычная нода · WARP · каскад · Yandex CDN%s\n\n' "$C_DIM" "$C_RST"
}

[[ $EUID -eq 0 ]] || die "Запускай от root (sudo)."

# Все временные файлы (в т.ч. с токеном и SECRET_KEY) — в приватной папке,
# которая удаляется при любом выходе.
umask 022
WORK_DIR="$(mktemp -d /tmp/rw-deploy.XXXXXX)"
chmod 700 "$WORK_DIR"
APT_TIMERS_STOPPED=""
on_exit() {
  printf "\033[?25h"
  rm -rf "$WORK_DIR"
  # Возвращаем фоновые обновления, которые притормозили на время установки.
  [[ -n "$APT_TIMERS_STOPPED" ]] && systemctl start $APT_TIMERS_STOPPED >/dev/null 2>&1
  return 0
}
trap on_exit EXIT
trap 'kill $(jobs -p) 2>/dev/null; printf "\033[?25h\n"; exit 130' INT
: > "$LOG_FILE" 2>/dev/null || LOG_FILE="$WORK_DIR/deploy.log"
TOKEN_FILE="/root/.rw_node_token"

DECOY_SITE_URL="https://raw.githubusercontent.com/qellyka/remnawave-installer/main/index.html"
NODE_DIR="/opt/remnanode"
NODE_IMAGE="ghcr.io/remnawave/node:latest"

# Порты инбаундов — покупная схема + мост.
PORT_REALITY_GRPC=2083
PORT_REALITY_XHTTP=2053
PORT_HY2=443           # UDP 443: рядом с TCP 443 — как у обычного сайта с HTTP/3
ENABLE_GRPC=true       # перезаписывается вопросом «gRPC» в параметрах установки
ENABLE_FRAG=false      # фрагментация ClientHello (Final Mask) на TCP-хостах
CLIENT_SPLIT=false     # вход: российские сайты на устройстве клиента (шаблон Split RU)
TEMPLATE_KIND="gov"; TEMPLATE_PROXY_DOMAINS=""
ENTRY_V6_ADDR=""       # вход: IPv6-адрес выхода, если канал вход → выход по IPv6
SPLIT_TEMPLATE_NAME="${SPLIT_TEMPLATE_NAME:-Split RU}"
HY2_OBFS=""            # пароль salamander; пусто = без обфускации
PORT_CDN_LOCAL=4443    # xray слушает localhost, наружу через Caddy
PORT_BRIDGE=8888       # BRIDGE_IN, server-side routing (между нодами)
PORT_SS_LOCAL=9443     # self-steal: Caddy слушает 127.0.0.1 за Reality
# Разводка по SNI: HAProxy держит 443, транспорты Xray уходят на loopback.
PORT_RT_XHTTP=10443
PORT_RT_GRPC=10444
PORT_RT_BRIDGE=10445
USE_ROUTER=false
XHTTP_SNI=""; GRPC_SNI=""; BRIDGE_SNI=""   # имена, по которым роутер выбирает транспорт
ROUTER_NAMES=()                            # поддомены, которым нужны A-запись и сертификат
# Порт API ноды (панель <-> нода). Пусто = случайный (выбирается после установки
# пакетов): стандартный 2222 сканеры ищут как признак ноды Remnawave.
NODE_PORT="${NODE_PORT:-}"
CADDY_CERTS="/var/lib/caddy/.local/share/caddy/certificates"
CADDY_ISSUER_DIR="acme-v02.api.letsencrypt.org-directory"

# Занят ли apt/dpkg — по реальным блокировкам файлов, а не по именам процессов.
# (pgrep -f unattended-upgr ловил демон unattended-upgrade-shutdown, который
# на Ubuntu/Debian висит ВСЕГДА — и скрипт ждал вечно.) dpkg/apt ставят
# fcntl-блокировки; они видны в /proc/locks как major:minor:inode.
lock_held() {
  local f="$1" ino
  [[ -e "$f" ]] || return 1
  ino=$(stat -c %i "$f" 2>/dev/null) || return 1
  grep -qE "[0-9a-f]+:[0-9a-f]+:${ino} " /proc/locks 2>/dev/null
}
apt_busy() {
  lock_held /var/lib/dpkg/lock-frontend || lock_held /var/lib/dpkg/lock \
    || lock_held /var/lib/apt/lists/lock || lock_held /var/cache/apt/archives/lock
}
wait_for_apt_lock() {
  local waited=0 max_wait=900
  while apt_busy; do
    [[ $waited -eq 0 ]] && warn "apt/dpkg занят (на свежем сервере это unattended-upgrades). Жду..."
    sleep 5; waited=$((waited + 5))
    [[ $waited -ge $max_wait ]] && die "apt/dpkg занят больше 15 минут — проверь: ps aux | grep -i apt"
  done
  [[ $waited -gt 0 ]] && log "Дождался освобождения apt/dpkg (${waited}s)."
  return 0
}

# apt_run "сообщение" команда... — ждёт свободный apt и повторяет до 4 раз,
# если между проверкой и запуском блокировку успел перехватить фоновый apt.
apt_run() {
  local msg="$1"; shift
  local try
  for try in 1 2 3 4; do
    wait_for_apt_lock
    spin "$msg" "$@" && return 0
    if tail -n 15 "$LOG_FILE" | grep -qiE 'could not get lock|unable to acquire the dpkg|dpkg was interrupted'; then
      tail -n 15 "$LOG_FILE" | grep -qi 'dpkg was interrupted' && dpkg --configure -a >> "$LOG_FILE" 2>&1
      warn "apt перехватил фоновый процесс — повтор $try/4 через 10 с..."
      sleep 10; continue
    fi
    return 1
  done
  return 1
}

# Ответы да/нет терпимы к пробелам, \r и русской раскладке (y -> «н», n -> «т»).
is_yes() {
  local a; a=$(printf '%s' "$1" | tr -d '[:space:]')
  case "$a" in y|Y|yes|Yes|YES|у|У|н|Н|д|Д|да|Да|ДА) return 0 ;; *) return 1 ;; esac
}
is_no() {
  local a; a=$(printf '%s' "$1" | tr -d '[:space:]')
  case "$a" in n|N|no|No|NO|т|Т|нет|Нет|НЕТ) return 0 ;; *) return 1 ;; esac
}
# Сбросить то, что успели напечатать, пока шли долгие операции (иначе случайный
# Enter во время ожидания молча ответит на следующий вопрос).
flush_input() {
  [[ -t 0 ]] || return 0
  local _j
  while read -r -t 0.05 -n 256 _j 2>/dev/null; do :; done
  return 0
}

is_peer() { local a="${1%%/*}" n=""; [[ "$1" == */* ]] && { n="${1#*/}"; [[ "$n" =~ ^[0-9]{1,3}$ ]] || return 1; }; is_ip "$a"; }  # IP или подсеть
is_ip() {  # IPv4 или IPv6 (грубая, но достаточная проверка)
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$1" =~ ^[0-9A-Fa-f:]+:[0-9A-Fa-f:.]*$ ]]
}

v6_reachable() {  # $1 адрес, $2 порт — TCP-подключение по IPv6 с этого сервера
  [[ -n "${RW_SKIP_NET_CHECKS:-}" ]] && return 0
  timeout 6 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

read_clean() {  # $1 prompt, $2 varname, $3 charset — чистит артефакты вставки
  local prompt="$1" __var="$2" charset="$3" value
  { rw_ask value "${__resultvar:-${__var:-}}" || read -rp "${Q}$prompt" value; }
  value="$(echo "$value" | tr -cd "$charset")"
  printf -v "$__var" '%s' "$value"
}

banner
step "Параметры установки"

# ---------------------------------------------------------------------------
# Сбор входных данных (до долгих операций — чтобы не бросать на полпути)
# ---------------------------------------------------------------------------
read_clean "URL панели (panel.example.com или https://panel.example.com): " PANEL_URL 'A-Za-z0-9.:/-'
[[ "$PANEL_URL" =~ ^https?:// ]] || PANEL_URL="https://$PANEL_URL"
PANEL_URL="${PANEL_URL%/}"

echo ""
AUTH_CHOICE=""
API_TOKEN=""; RW_LOGIN=""; RW_PASSWORD=""
# токен из --token / API_TOKEN / /root/.rw.env — без вопросов про сохранённый и способ входа
rw_ask API_TOKEN && API_TOKEN="$(printf '%s' "$API_TOKEN" | tr -d '[:space:]')" && AUTH_CHOICE="param"
if [[ -z "$AUTH_CHOICE" && -s "$TOKEN_FILE" ]]; then
  { rw_ask USE_SAVED || read -rp "${Q}Нашёл сохранённый API-токен ($TOKEN_FILE). Использовать его? [Y/n]: " USE_SAVED; }
  if ! is_no "$USE_SAVED"; then
    API_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
    AUTH_CHOICE="saved"
  fi
fi
if [[ -z "$AUTH_CHOICE" ]]; then
echo "  Авторизация в панели:"
echo "    1) Готовый API-токен — СОЗДАЙ его в UI: Settings -> API Tokens (рекомендуется)"
echo "    2) Логин + пароль (скрипт попробует выпустить токен сам — многие панели"
echo "       это ЗАПРЕЩАЮТ и вернут 403 'must create own API-token')"
{ rw_ask AUTH_CHOICE || read -rp "${Q}Введите номер [1-2]: " AUTH_CHOICE; }
if [[ "$AUTH_CHOICE" == "2" ]]; then
  { rw_ask RW_LOGIN || read -rp "${Q}Логин администратора панели: " RW_LOGIN; }
  { rw_ask RW_PASSWORD || read -rsp "${Q}Пароль администратора: " RW_PASSWORD; }; echo
  [[ -n "$RW_LOGIN" && -n "$RW_PASSWORD" ]] || die "Логин и пароль обязательны"
else
  { rw_ask API_TOKEN || read -rp "${Q}API-токен: " API_TOKEN; }
  API_TOKEN="$(echo "$API_TOKEN" | tr -d '[:space:]')"
  [[ -n "$API_TOKEN" ]] || die "Токен пуст"
fi
fi

hr
echo "  Роль ноды:"
echo "    1) обычная / выходная — клиенты выходят в интернет с этого сервера"
echo "       (можно включить мост BRIDGE_IN, чтобы она была выходом каскада)"
echo "    2) входная нода каскада — клиенты подключаются сюда, RU-сайты идут"
echo "       напрямую, остальное пересылается на выбранную выходную ноду"
{ rw_ask ROLE_ANS || read -rp "${Q}Роль [1/2, Enter — 1]: " ROLE_ANS; }
NODE_ROLE="exit"; [[ "$ROLE_ANS" == "2" ]] && NODE_ROLE="entry"

read_clean "Имя ноды в панели (например DE-1): " NODE_NAME 'A-Za-z0-9 _.-'
[[ -n "$NODE_NAME" ]] || NODE_NAME="node-$(date +%s)"

hr
echo "  Домен этой ноды — на него сертификат, заглушка, origin CDN, SNI Hy2."
read_clean "Домен ноды (например de1.example.com): " NODE_DOMAIN 'A-Za-z0-9.-'
[[ -n "$NODE_DOMAIN" ]] || die "Домен обязателен"

hr
ENABLE_BRIDGE=false
CASCADE_ONLY=false   # выход только для входов каскада: без прямых хостов и клиентских портов
BRIDGE_PEERS=""
BRIDGE_ANY=false
if [[ "$NODE_ROLE" == "exit" ]]; then
  echo "  Мост BRIDGE_IN — делает эту ноду ВЫХОДОМ каскада: к ней будут"
  echo "  подключаться входные ноды (VLESS+Reality+XHTTP, порт $PORT_BRIDGE)."
  echo "  В подписку он не идёт, доступ — только у сервисного пользователя."
  { rw_ask BRIDGE_ANS || read -rp "${Q}Включить BRIDGE_IN? [y/N]: " BRIDGE_ANS; }
  if is_yes "$BRIDGE_ANS"; then
    ENABLE_BRIDGE=true
    hr
    echo "  Кто будет подключаться к этой ноде?"
    echo "    1) только входы каскада — прямых хостов нет, мост виден лишь твоим входам."
    echo "       Второй IP не нужен: адрес выхода могут забанить, на каскад это не влияет"
    echo "    2) входы каскада И клиенты напрямую — запасной путь на случай, если входы лягут"
    while true; do
      flush_input
      { rw_ask _dh EXIT_ROLE || read -rp "${Q}Выбор [1/2, Enter — 1]: " _dh; }
      _dh=$(printf '%s' "$_dh" | tr -d '[:space:]'); _dh="${_dh:-1}"
      [[ "$_dh" == "1" || "$_dh" == "2" ]] && break
      warn "Введи 1 или 2."
    done
    if [[ "$_dh" == "1" ]]; then
      CASCADE_ONLY=true
      # Клиентских транспортов нет — ответы на вопросы о них подставляем сами.
      RW_PRESET[CDN_PUBLIC_DOMAIN]=""; RW_PRESET[EXIT_MODE]=3; RW_PRESET[SS_ANS]=1; RW_PRESET[GRPC]=2
      RW_PRESET[SALAMANDER]=2; RW_PRESET[FRAGMENT]=2; RW_PRESET[SNI_ROUTER]=1; RW_PRESET[SQ_CHOICE]=s
      ok "Только каскад: вопросы о клиентских подключениях пропускаю."
    fi
  fi
fi

hr
echo "  Yandex CDN — вход для клиентов через CDN (Enter — без CDN)."
if [[ "$NODE_ROLE" == "entry" ]]; then
  echo "  ${C_CYN}Каскад:${C_RST} CDN будет указывать на ЭТОТ входной сервер:"
  echo "  ${C_DIM}клиент → Yandex CDN → $NODE_DOMAIN (вход) → мост → выход${C_RST}"
elif [[ "$ENABLE_BRIDGE" == "true" ]]; then
  echo "  ${C_YEL}Это выход каскада.${C_RST} CDN здесь нужен, только если клиенты ходят на"
  echo "  эту ноду НАПРЯМУЮ. Для каскада CDN ставь на входную ноду (роль 2)."
fi
read_clean "Публичный домен CDN (например cdn.example.com): " CDN_PUBLIC_DOMAIN 'A-Za-z0-9.-'
ENABLE_CDN=false; [[ -n "$CDN_PUBLIC_DOMAIN" ]] && ENABLE_CDN=true

# Адрес выхода: если клиент подключается к тому же IP, с которого уходит его трафик,
# российские приложения (проверка «какой у меня IP») сдают этот адрес — и сервер банят
# за дни. Подключение и выход должны идти с РАЗНЫХ адресов: второй IPv4 или WARP.
EXIT_MODE="same"; EXIT_IP=""
is_pub4() {  # публичный IPv4
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  local a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
  ! { [[ $a == 10 || $a == 127 || $a == 0 || $a -ge 224 ]] || [[ $a == 172 && $b -ge 16 && $b -le 31 ]] \
      || [[ $a == 192 && $b == 168 ]] || [[ $a == 100 && $b -ge 64 && $b -le 127 ]] || [[ $a == 169 && $b == 254 ]]; }
}
if [[ "$NODE_ROLE" == "exit" ]]; then
  _src4=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oE 'src [0-9.]+' | awk '{print $2}' || true)
  EXIT_IP_CAND=""
  for _a in $(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1); do
    [[ "$_a" != "$_src4" ]] && is_pub4 "$_a" && { EXIT_IP_CAND="$_a"; break; }
  done
  hr
  echo "  Адрес, с которого клиенты выходят в интернет (его видят сайты и «проверки IP»)."
  echo "  ${C_YEL}Если он совпадает с адресом подключения, сервер банят за несколько дней:${C_RST}"
  echo "  российские приложения узнают IP через проверки и сдают его."
  echo "    1) второй IPv4 этого сервера — подключение к основному, выход со второго (рекомендуется)"
  [[ -n "$EXIT_IP_CAND" ]] && echo "       ${C_DIM}на сервере уже есть второй адрес: $EXIT_IP_CAND${C_RST}"
  echo "    2) Cloudflare WARP для всего трафика (бесплатно; медленнее, иногда капча Google)"
  echo "    3) тот же IP, что и для подключения (как раньше — не рекомендуется)"
  _xd=2; [[ -n "$EXIT_IP_CAND" ]] && _xd=1
  while true; do
    flush_input
    { rw_ask _xm EXIT_MODE || read -rp "${Q}Выход [1/2/3, Enter — $_xd]: " _xm; }
    _xm=$(printf '%s' "$_xm" | tr -d '[:space:]'); _xm="${_xm:-$_xd}"
    [[ "$_xm" =~ ^[123]$ ]] && break
    warn "Введи 1, 2 или 3."
  done
  case "$_xm" in
    1) EXIT_MODE="second"
       echo "  Второй IPv4 покупается у хостера как «дополнительный IP» (обычно 100–200 ₽/мес)."
       echo "  ${C_DIM}A-запись домена ноды должна указывать на ОСНОВНОЙ адрес, не на второй.${C_RST}"
       while true; do
         read_clean "Второй IPv4${EXIT_IP_CAND:+ [$EXIT_IP_CAND]}: " EXIT_IP '0-9.'
         EXIT_IP="${EXIT_IP:-$EXIT_IP_CAND}"
         if is_pub4 "$EXIT_IP" && [[ "$EXIT_IP" != "$_src4" ]]; then break; fi
         warn "Нужен публичный IPv4, отличный от основного ($_src4)."; EXIT_IP=""
       done ;;
    2) EXIT_MODE="warp" ;;
    *) EXIT_MODE="same"
       [[ "$CASCADE_ONLY" == "true" ]] || warn "Выход с адреса подключения: прямые хосты этой ноды долго не проживут." ;;
  esac
fi

hr
echo "  Cloudflare WARP — выход в интернет с IP Cloudflare вместо IP сервера."
echo "    0) не использовать"
echo "    1) весь трафик через WARP"
echo "    2) только выбранные сервисы (ИИ, стриминг) — остальное напрямую"
WARP_ANS=0
if [[ "$EXIT_MODE" == "warp" ]]; then
  WARP_ANS=1; echo "  → весь трафик через WARP (выбрано выше)."
elif [[ "$NODE_ROLE" == "exit" ]]; then
  { rw_ask WARP_ANS || read -rp "${Q}WARP [0/1/2, Enter — 0]: " WARP_ANS; }
else
  echo "  (для входной ноды WARP не нужен — он включается на выходной)"
fi
case "$WARP_ANS" in
  1) WARP_MODE="all" ;;
  2) WARP_MODE="selected" ;;
  *) WARP_MODE="off" ;;
esac
WARP_DOMAINS_DEFAULT="openai.com,chatgpt.com,oaistatic.com,oaiusercontent.com,anthropic.com,claude.ai,claude.com,gemini.google.com,gemini.google,bard.google.com,aistudio.google.com,makersuite.google.com,ai.google.dev,generativelanguage.googleapis.com,notebooklm.google.com,notebooklm.google,labs.google,deepmind.google,clients6.google.com,jnn-pa.googleapis.com,accounts.google.com,gstatic.com,googleusercontent.com,apis.google.com,ogs.google.com,play.google.com,perplexity.ai,grok.com,x.ai,netflix.com,nflxvideo.net,spotify.com"
WARP_DOMAINS=""
WARP_LICENSE=""
if [[ "$WARP_MODE" != "off" ]]; then
  echo "  WARP+ снимает скоростной лимит бесплатного WARP. Ключ: приложение 1.1.1.1 -> Account -> Key."
  read_clean "WARP+ license key (Enter — бесплатный WARP): " WARP_LICENSE 'A-Za-z0-9-'
fi
if [[ "$WARP_MODE" == "selected" ]]; then
  echo "  Домены через WARP (с поддоменами). По умолчанию: ИИ-сервисы, Netflix, Spotify."
  { rw_ask WARP_DOMAINS || read -rp "${Q}Свой список через запятую (Enter — по умолчанию): " WARP_DOMAINS; }
  WARP_DOMAINS="$(echo "${WARP_DOMAINS:-$WARP_DOMAINS_DEFAULT}" | tr -d '[:space:]')"
fi

hr
echo "  Маскировка Reality:"
echo "    1) ${C_B}self-steal${C_RST} — SNI = домен этой ноды, Reality XHTTP на 443, а за ним"
echo "       настоящий сайт-заглушка с сертификатом Let's Encrypt. SNI совпадает"
echo "       с IP сервера — нет расхождения, которое ловит ТСПУ (рекомендуется)"
echo "    2) чужой SNI-донор — SNI крупного сайта (google/ya.ru...), как было"
_ss_def=1
if [[ "$NODE_ROLE" == "entry" ]]; then
  echo "  ${C_YEL}Входная нода:${C_RST} донор (2) имеет смысл, только если подсеть хостера сама в «белых"
  echo "  списках» мобильных операторов. Иначе чужое имя на этом IP лишь выдаёт маскировку,"
  echo "  а для белых списков есть хост LTE через CDN."
fi
{ rw_ask SS_ANS || read -rp "${Q}Маскировка [1/2, Enter — $_ss_def]: " SS_ANS; }
SS_ANS="${SS_ANS:-$_ss_def}"
SELF_STEAL=false
if [[ "$SS_ANS" == "1" ]]; then
  SELF_STEAL=true
  PORT_REALITY_XHTTP=443
fi

hr
echo "  Reality gRPC — устаревший транспорт (сам Xray просит перейти на XHTTP),"
echo "  занимает отдельный порт $PORT_REALITY_GRPC: у обычного сайта таких портов нет."
echo "    1) включить   2) не ставить — только XHTTP на 443"
_g_def=2   # по умолчанию не ставим: устаревший транспорт + отдельный порт вне SNI-роутера
while true; do
  flush_input
  { rw_ask _g GRPC || read -rp "${Q}gRPC [1/2, Enter — $_g_def]: " _g; }
  _g=$(printf '%s' "$_g" | tr -d '[:space:]'); _g="${_g:-$_g_def}"
  [[ "$_g" == "1" || "$_g" == "2" ]] && break
  warn "Введи 1 или 2."
done
ENABLE_GRPC=false; [[ "$_g" == "1" ]] && ENABLE_GRPC=true

hr
echo "  Hysteria2 (UDP $PORT_HY2) без обфускации узнаётся по параметрам QUIC."
echo "  Salamander маскирует пакеты под случайный шум. Нужен клиент с Xray 26.2+"
echo "  (Happ, v2RayTun последних версий); на старых Hysteria2-хост не подключится."
echo "    1) включить salamander   2) без обфускации"
while true; do
  flush_input
  { rw_ask _o SALAMANDER || read -rp "${Q}Salamander [1/2, Enter — 1]: " _o; }
  _o=$(printf '%s' "$_o" | tr -d '[:space:]'); _o="${_o:-1}"
  [[ "$_o" == "1" || "$_o" == "2" ]] && break
  warn "Введи 1 или 2."
done
HY2_OBFS=""
if [[ "$_o" == "1" ]]; then
  if command -v openssl >/dev/null 2>&1; then HY2_OBFS="$(openssl rand -hex 12)"
  else HY2_OBFS="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"; fi
fi

hr
echo "  Фрагментация ClientHello (Final Mask) на TCP-хостах."
echo "  Часть операторов в РФ режет ClientHello на 443/TCP. Клиент при подключении дробит его"
echo "  на 4 куска (~20 мс к рукопожатию); с SNI-роутером совместимо (проверено на HAProxy)."
echo "  Для хостов gRPC/XHTTP и канала вход → выход. Hysteria2 (UDP) это не касается."
echo "    1) включить (рекомендуется)   2) нет"
while true; do
  flush_input
  { rw_ask _fr FRAGMENT || read -rp "${Q}Фрагментация [1/2, Enter — 1]: " _fr; }
  _fr=$(printf '%s' "$_fr" | tr -d '[:space:]'); _fr="${_fr:-1}"
  [[ "$_fr" == "1" || "$_fr" == "2" ]] && break
  warn "Введи 1 или 2."
done
[[ "$_fr" == "1" ]] && ENABLE_FRAG=true

rand_label() {  # правдоподобное имя поддомена: <слово>-<4 hex>
  local w=(api cdn static media assets files img app edge data dl cache)
  printf '%s-%s' "${w[RANDOM % ${#w[@]}]}" "$(head -c 2 /dev/urandom | od -An -tx1 | tr -d ' \n')"
}

hr
echo "  Разводка по SNI — все TCP-транспорты на ОДНОМ порту 443."
echo "  Перед Xray встаёт HAProxy: читает имя сайта (SNI) из ClientHello и, не расшифровывая"
echo "  TLS, пересылает поток нужному транспорту. Снаружи один порт 443, как у обычного"
echo "  сайта, остальные порты закрыты. Скорость не страдает: роутер только пересылает байты."
echo "    1) да (рекомендуется)   2) нет — отдельные порты, как раньше"
while true; do
  flush_input
  { rw_ask _rt SNI_ROUTER || read -rp "${Q}Разводка по SNI [1/2, Enter — 1]: " _rt; }
  _rt=$(printf '%s' "$_rt" | tr -d '[:space:]'); _rt="${_rt:-1}"
  [[ "$_rt" == "1" || "$_rt" == "2" ]] && break
  warn "Введи 1 или 2."
done
[[ "$_rt" == "1" ]] && USE_ROUTER=true

if [[ "$USE_ROUTER" == "true" ]]; then
  if [[ "$SELF_STEAL" != "true" ]]; then
    echo "  С SNI-донором XHTTP переедет на 443 (SNI = донор), а свой домен остаётся за сайтом-заглушкой."
    echo "  gRPC и мост (если включены) останутся на своих портах: имён доноров на всех не хватит."
  elif [[ "$ENABLE_GRPC" == "true" || "$ENABLE_BRIDGE" == "true" ]]; then
    echo "  Каждому транспорту нужен свой поддомен $NODE_DOMAIN (по нему роутер выбирает, куда"
    echo "  отправить соединение). Нужна A-запись на этот сервер — или одна *.$NODE_DOMAIN на все."
    echo "    1) случайные имена   2) свои"
    while true; do
      flush_input
      { rw_ask _nm SUBDOMAINS || read -rp "${Q}Поддомены [1/2, Enter — 1]: " _nm; }
      _nm=$(printf '%s' "$_nm" | tr -d '[:space:]'); _nm="${_nm:-1}"
      [[ "$_nm" == "1" || "$_nm" == "2" ]] && break
      warn "Введи 1 или 2."
    done
    name_for() {  # $1 — название транспорта; печатает полное имя
      local lab full
      while true; do
        lab=""
        if [[ "$_nm" == "2" ]]; then
          { rw_ask lab || read -rp "${Q}Поддомен для $1 (например static; Enter — случайный): " lab; }
          lab=$(printf '%s' "$lab" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        fi
        [[ -n "$lab" ]] || lab="$(rand_label)"
        if [[ "$lab" == *.* ]]; then full="$lab"; else full="$lab.$NODE_DOMAIN"; fi
        if [[ "$full" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9-]{2,}$ ]] \
           && [[ "$full" != "$NODE_DOMAIN" && "$full" != "$GRPC_SNI" && "$full" != "$BRIDGE_SNI" ]]; then
          printf '%s' "$full"; return 0
        fi
        warn "«$lab» не подходит (формат или имя уже занято) — введи другое." >&2
        [[ "$_nm" == "2" ]] || return 1
      done
    }
    [[ "$ENABLE_GRPC" == "true" ]] && GRPC_SNI="$(name_for gRPC)"
    [[ "$ENABLE_BRIDGE" == "true" ]] && BRIDGE_SNI="$(name_for "моста каскада")"
    [[ -n "$GRPC_SNI" ]] && ROUTER_NAMES+=("$GRPC_SNI")
    [[ -n "$BRIDGE_SNI" ]] && ROUTER_NAMES+=("$BRIDGE_SNI")
    for _n in "${ROUTER_NAMES[@]}"; do ok "Поддомен: $_n"; done
  fi
fi

# Мост отвечает только входам: по IP, и на своём порту, и за SNI-роутером
# (там чужой, даже угадав имя моста, попадёт на сайт-заглушку).
if [[ "$ENABLE_BRIDGE" == "true" ]]; then
    hr
    echo "  IP входных нод, которым доступен мост, через пробел — IPv4 и IPv6 каждого входа."
    echo "  Для IPv6 хватит любого адреса сервера: разрешу всю его /64."
    echo "  Enter — пока никому (команда, чтобы добавить вход, будет в итоге)."
    echo "  any — всем (не рекомендую)."
    while true; do
      { rw_ask BRIDGE_PEERS || read -rp "${Q}IP входных нод: " BRIDGE_PEERS; }
      BRIDGE_PEERS="$(printf '%s' "$BRIDGE_PEERS" | tr ',;' '  ')"
      if [[ "$(printf '%s' "$BRIDGE_PEERS" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')" == "any" ]]; then
        BRIDGE_ANY=true; BRIDGE_PEERS=""; break
      fi
      _bad=""; for ip in $BRIDGE_PEERS; do is_peer "$ip" || _bad="$ip"; done
      [[ -z "$_bad" ]] && break
      warn "«$_bad» — не IP-адрес. Введи IP через пробел, any или Enter."
    done
fi

hr
echo "  Код страны ноды (2 буквы, например DE, PL, FI) — из него соберу имена"
echo "  хостов вида \"🇩🇪 DE | Reality gRPC\" — такой формат подхватывает шаблон автовыбора."
# Флаг из кода страны без python (на чистом сервере его ещё может не быть):
# региональные индикаторы U+1F1E6.. = байты F0 9F 87 A6+n.
flag_of() {
  local cc="$1" out="" i c n
  [[ "$cc" =~ ^[A-Z]{2}$ ]] || return 0
  for ((i = 0; i < 2; i++)); do
    c="${cc:i:1}"; n=$(( $(printf '%d' "'$c") - 65 ))
    out+=$(printf "\\xF0\\x9F\\x87\\x$(printf '%X' $((0xA6 + n)))")
  done
  printf '%s' "$out"
}
COUNTRY_CODE=""
HOST_PREFIX=""
if [[ "$NODE_ROLE" == "entry" ]]; then
  echo "  (для входной ноды префикс соберу сам: флаг входа + флаг выхода + код выхода)"
else
  read_clean "Код страны (Enter — без префикса): " COUNTRY_CODE 'A-Za-z'
  COUNTRY_CODE="$(echo "$COUNTRY_CODE" | tr '[:lower:]' '[:upper:]' | cut -c1-2)"
fi
if [[ "$NODE_ROLE" == "entry" ]]; then
  :
elif [[ ${#COUNTRY_CODE} -eq 2 ]]; then
  FLAG="$(flag_of "$COUNTRY_CODE")"
  HOST_PREFIX="${FLAG:+$FLAG }$COUNTRY_CODE |"
  log "Префикс хостов: \"$HOST_PREFIX\""
else
  { rw_ask HOST_PREFIX || read -rp "${Q}Свой префикс к именам хостов (Enter — без префикса): " HOST_PREFIX; }
fi
CDN_HOST_NAME="LTE"
if [[ "$ENABLE_CDN" == "true" ]]; then
  { rw_ask _cdnn CDN_HOST_NAME || read -rp "${Q}Имя CDN-хоста [LTE]: " _cdnn; }
  CDN_HOST_NAME="${_cdnn:-LTE}"
fi

# IP панели (для правила файрвола на NODE_PORT) — резолвим хост панели.
PANEL_HOST="$(echo "$PANEL_URL" | sed -E 's#^https?://##; s#/.*$##; s#:.*$##')"
PANEL_IP=""

hr
printf '  %s╭─ Что ставим%s\n' "$C_MAG" "$C_RST"
case "$NODE_ROLE:$ENABLE_BRIDGE" in
  entry:*)   kv "Роль" "входная нода каскада (выход выберешь после авторизации)" ;;
  exit:true) if [[ "$CASCADE_ONLY" == "true" ]]; then kv "Роль" "выход каскада, без прямых подключений"
             else kv "Роль" "обычная нода + выход каскада"; fi ;;
  *)         kv "Роль" "обычная нода" ;;
esac
kv "Нода" "$NODE_NAME · $NODE_DOMAIN"
kv "Маскировка" "$([[ "$SELF_STEAL" == "true" ]] && echo "self-steal (Reality XHTTP на 443)" || echo "SNI-донор")"
kv "gRPC" "$([[ "$ENABLE_GRPC" == "true" ]] && echo "включён (TCP $PORT_REALITY_GRPC)" || echo "не ставим")"
[[ "$CASCADE_ONLY" == "true" ]] || kv "Hysteria2" "UDP $PORT_HY2, $([[ -n "$HY2_OBFS" ]] && echo "salamander" || echo "без обфускации")"
kv "SNI-роутер" "$([[ "$USE_ROUTER" == "true" ]] && echo "HAProxy на 443$([[ ${#ROUTER_NAMES[@]} -gt 0 ]] && echo " · поддомены: ${ROUTER_NAMES[*]}")" || echo "нет — отдельные порты")"
kv "Фрагментация" "$([[ "$ENABLE_FRAG" == "true" ]] && echo "ClientHello на хостах TCP (Final Mask)" || echo "нет")"
kv "CDN" "$([[ "$ENABLE_CDN" == "true" ]] && echo "$CDN_PUBLIC_DOMAIN" || echo "нет")"
kv "WARP" "$WARP_MODE"
[[ "$NODE_ROLE" == "exit" ]] && kv "Выход в интернет" "$(case "$EXIT_MODE" in second) echo "второй IP $EXIT_IP";; warp) echo "WARP";; *) [[ "$CASCADE_ONLY" == "true" ]] && echo "IPv4 этого сервера" || echo "тот же IP (не рекомендуется)";; esac)"
[[ -n "$HOST_PREFIX" ]] && kv "Хосты" "$HOST_PREFIX …"
printf '  %s╰─%s\n' "$C_MAG" "$C_RST"
echo "  Проверь перед стартом:"
echo "    A-запись $NODE_DOMAIN -> IP этого сервера"
for _n in "${ROUTER_NAMES[@]:-}"; do [[ -n "$_n" ]] && echo "    A-запись $_n -> IP этого сервера (или одна запись *.$NODE_DOMAIN)"; done
[[ "$ENABLE_CDN" == "true" ]] && echo "  $CDN_PUBLIC_DOMAIN — CNAME на Yandex CDN добавим ПОСЛЕ (инструкция в конце)"
read -rp "${Q}Enter, когда A-записи готовы: "

step "Зависимости и Docker"
# ---------------------------------------------------------------------------
# Зависимости + Docker
# ---------------------------------------------------------------------------
# На свежем сервере apt-daily/unattended-upgrades стартуют по таймеру и
# перехватывают блокировку apt посреди установки. Тормозим таймеры на время
# работы скрипта (on_exit включит их обратно); уже запущенное — дожидаемся.
for t in apt-daily.timer apt-daily-upgrade.timer; do
  if systemctl is-active --quiet "$t" 2>/dev/null; then
    systemctl stop "$t" >/dev/null 2>&1 && APT_TIMERS_STOPPED="$APT_TIMERS_STOPPED $t"
  fi
done
apt_run "Обновляю списки пакетов" apt-get update -q || true
apt_run "Ставлю зависимости (python3, openssl, nftables...)" \
  apt-get install -y -q curl python3 openssl dnsutils ca-certificates gnupg unzip tar nftables iproute2 \
  || die "apt-get не смог поставить зависимости"

# BBR: на длинных каналах с потерями (вход → выход, США) TCP держит скорость заметно лучше,
# чем cubic. На пинг не влияет. Не вышло (старое ядро, контейнер) — просто остаёмся на cubic.
modprobe tcp_bbr 2>/dev/null || true
if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
  printf '%s\n' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' > /etc/sysctl.d/99-bbr.conf
  sysctl -q -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 && ok "BBR включён." || warn "BBR не включился — остаётся $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)."
fi

# CVE-2026-98432 (дек. 2026): удалённый root через рукопожатие IPv4 TCP в ядре Linux,
# CVSS 9.8; отключение MPTCP НЕ лечит — нужно новое ядро и перезагрузка.
KERNEL_WARN=""
if apt list --upgradable 2>/dev/null | grep -qE '^linux-(image|generic|virtual)'; then
  KERNEL_WARN="есть обновление ядра"
elif [[ -f /var/run/reboot-required ]] && grep -qs linux /var/run/reboot-required.pkgs; then
  KERNEL_WARN="новое ядро установлено, но сервер не перезагружен"
fi
[[ -n "$KERNEL_WARN" ]] && warn "Ядро: $KERNEL_WARN (CVE-2026-98432, удалённый root). После установки: node-update.sh"

# Случайный NODE_PORT (20000–59999), не занятый и не совпадающий с портами ноды.
pick_node_port() {
  local p i
  for i in $(seq 1 60); do
    p=$(( ((RANDOM << 15) | RANDOM) % 40000 + 20000 ))
    case " $PORT_REALITY_GRPC $PORT_REALITY_XHTTP $PORT_HY2 $PORT_CDN_LOCAL $PORT_BRIDGE $PORT_SS_LOCAL " in
      *" $p "*) continue ;;
    esac
    ss -Htlun "sport = :$p" 2>/dev/null | grep -q . && continue
    echo "$p"; return 0
  done
  echo 2222
}
if [[ -z "$NODE_PORT" ]]; then
  NODE_PORT=$(pick_node_port)
  ok "NODE_PORT: $NODE_PORT (случайный)"
else
  log "NODE_PORT: $NODE_PORT (задан вручную)"
fi

if ! command -v docker >/dev/null 2>&1; then
  apt_run "Ставлю Docker (get.docker.com)" bash -c 'curl -fsSL https://get.docker.com | sh' \
    || die "Не удалось поставить Docker"
  systemctl enable --now docker >/dev/null 2>&1 || true
else
  ok "Docker уже установлен."
fi
# Compose v2 (плагин). Если нет — ставим.
if ! docker compose version >/dev/null 2>&1; then
  warn "docker compose (v2) не найден — ставлю плагин..."
  apt_run "Ставлю docker-compose-plugin" apt-get install -y -q docker-compose-plugin || \
    warn "Не смог поставить docker-compose-plugin — если compose нет, поставь вручную."
fi

PUBLIC_IP=$(curl -s -4 --max-time 5 https://api.ipify.org || echo "")
PUBLIC_IP6=$(curl -s -6 --max-time 5 https://api6.ipify.org 2>/dev/null || echo "")
[[ "$PUBLIC_IP6" == *:* ]] && is_ip "$PUBLIC_IP6" || PUBLIC_IP6=""
RESOLVED=$(dig +short "$NODE_DOMAIN" A | tail -n1 || true)
if [[ -z "$RESOLVED" ]]; then
  warn "$NODE_DOMAIN пока не резолвится — сертификат, скорее всего, не выпустится."
elif [[ -n "$PUBLIC_IP" && "$RESOLVED" != "$PUBLIC_IP" ]]; then
  warn "$NODE_DOMAIN резолвится в $RESOLVED, а не в $PUBLIC_IP — сертификат может не выпуститься."
  warn "Если домен в Cloudflare — выключи проксирование (серое облако): с оранжевым не заработают ни Reality, ни Hysteria2."
else
  ok "DNS в порядке: $NODE_DOMAIN -> $RESOLVED"
fi
for _n in "${ROUTER_NAMES[@]:-}"; do
  [[ -n "$_n" ]] || continue
  _r=$(dig +short "$_n" A | tail -n1 || true)
  if [[ -z "$_r" ]]; then warn "$_n не резолвится — сертификат для него не выпустится (нужна A-запись или *.$NODE_DOMAIN)."
  elif [[ -n "$PUBLIC_IP" && "$_r" != "$PUBLIC_IP" ]]; then warn "$_n -> $_r, а не $PUBLIC_IP."
  else ok "DNS в порядке: $_n -> $_r"; fi
done
# Let's Encrypt предпочитает IPv6: чужая AAAA-запись = провал выпуска.
RESOLVED6=$(dig +short "$NODE_DOMAIN" AAAA | grep ':' | tail -n1 || true)
if [[ -n "$RESOLVED6" ]] && ! ip -6 addr 2>/dev/null | grep -qi "${RESOLVED6%%/*}"; then
  warn "У $NODE_DOMAIN есть AAAA-запись $RESOLVED6, но это не адрес сервера — удали её, иначе сертификат не выпустится."
fi
# Ядро без IPv6 (ipv6.disable=1): слушать [::] нельзя — xray упадёт.
HAS_V6=false; [[ -e /proc/net/if_inet6 ]] && HAS_V6=true
# IPv6-адрес есть, а наружу IPv6 не ходит (хостер не маршрутизирует) — тогда Xray
# для сайтов с AAAA (Google и др.) выбирает IPv6 и висит до таймаута. Проверяем
# и в таком случае выпускаем трафик клиентов только по IPv4.
DIRECT_V4=false
if ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
  if ! curl -6 -s -o /dev/null --max-time 6 https://www.google.com 2>/dev/null \
     && ! curl -6 -s -o /dev/null --max-time 6 https://www.cloudflare.com 2>/dev/null; then
    DIRECT_V4=true
    warn "IPv6-адрес есть, но IPv6 наружу не работает — трафик клиентов пойдёт только по IPv4."
  fi
fi
# Выход моста — только по IPv4: сайты и «проверки IP» видят IPv4-адрес выхода,
# а IPv6, по которому к нему ходит вход, нигде не светится и не попадает в баны.
if [[ "$ENABLE_BRIDGE" == "true" && "$DIRECT_V4" != "true" && "${KEEP_V6_OUT:-0}" != "1" ]]; then
  DIRECT_V4=true; log "Выход каскада: трафик клиентов в интернет — только по IPv4 (IPv6 моста не светится)."
fi

# Второй IPv4 для выхода: адрес на интерфейсе (если хостер его не прописал), входящие
# на него закрыты (сканер не найдёт на нём Reality), проверка, что интернет с него работает.
exit_ip_undo() {
  systemctl disable --now rw-exit-ip.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/rw-exit-ip.service /usr/local/bin/rw-exit-ip.sh
  nft delete table inet rw_exitip 2>/dev/null || true
  if [[ "${EXIT_IP_ADDED:-false}" == "true" ]]; then ip addr del "$EXIT_IP/32" dev "$EXIT_IF" 2>/dev/null || true; fi
}
if [[ "$EXIT_MODE" == "second" && -n "$EXIT_IP" ]]; then
  log "Второй IP для выхода: $EXIT_IP"
  EXIT_IF=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
  EXIT_IP_ADDED=false
  ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qx "$EXIT_IP" || EXIT_IP_ADDED=true
  [[ "${RESOLVED:-}" == "$EXIT_IP" ]] && warn "$NODE_DOMAIN указывает на ВТОРОЙ адрес $EXIT_IP — переставь A-запись на основной (${PUBLIC_IP:-})."
  {
    echo '#!/usr/bin/env bash'
    echo '# Второй IPv4 — только для выхода в интернет (remnanode-deploy.sh).'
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
  systemctl enable --now rw-exit-ip.service >/dev/null 2>&1 || /usr/local/bin/rw-exit-ip.sh || true
  command -v nft >/dev/null 2>&1 || warn "nft не найден — входящие на $EXIT_IP не закрыты."
  _seen=$(curl -4 -s --max-time 10 --interface "$EXIT_IP" https://api.ipify.org 2>/dev/null || true)
  [[ "$_seen" =~ ^[0-9.]+$ ]] || _seen=$(curl -4 -s --max-time 10 --interface "$EXIT_IP" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' || true)
  if [[ "$_seen" == "$EXIT_IP" ]]; then
    ok "Интернет с $EXIT_IP работает — сайты будут видеть его, а не ${PUBLIC_IP:-основной адрес}."
    DIRECT_V4=true   # sendThrough с IPv4-адреса к IPv6-сайтам не уйдёт
  else
    warn "С адреса $EXIT_IP интернет не работает (ответ: ${_seen:-нет}). Адрес не выдан хостером"
    warn "или не маршрутизируется — проверь в панели хостера, что он привязан к этому серверу."
    exit_ip_undo; EXIT_IP=""
    echo "    1) выход через WARP (весь трафик)"
    echo "    2) выход с основного IP (не рекомендуется)"
    flush_input
    { rw_ask _xf EXIT_FALLBACK || read -rp "${Q}Что делаем [1/2, Enter — 1]: " _xf; }
    if [[ "${_xf:-1}" == "2" ]]; then EXIT_MODE="same"
    else EXIT_MODE="warp"; WARP_MODE="all"; fi
  fi
fi

PANEL_IP=$(dig +short "$PANEL_HOST" A | tail -n1 || true)
# Если панель за Cloudflare/CDN, DNS отдаёт IP прокси, а не сервера панели —
# тогда правило на NODE_PORT заблокирует саму панель. Даём поправить.
echo "  IP сервера ПАНЕЛИ (с него панель ходит на NODE_PORT $NODE_PORT)."
echo "  Если панель за Cloudflare/CDN — DNS покажет не тот IP, впиши реальный."
while true; do
  { rw_ask _pip PANEL_IP || read -rp "${Q}IP панели [${PANEL_IP:-не определён}] (Enter — принять, 'any' — открыть всем): " _pip; }
  _pip="$(echo "$_pip" | tr -d '[:space:]')"
  if [[ "$_pip" == "any" ]]; then PANEL_IP=""; break
  elif [[ -z "$_pip" ]]; then break
  elif is_ip "$_pip"; then PANEL_IP="$_pip"; break
  fi
  warn "«$_pip» — не IP-адрес."
done
[[ -z "$PANEL_IP" ]] || is_ip "$PANEL_IP" || PANEL_IP=""
if [[ -n "$PANEL_IP" ]]; then
  log "NODE_PORT $NODE_PORT будет открыт только для $PANEL_IP."
else
  warn "NODE_PORT $NODE_PORT будет открыт ВСЕМ — ограничь его позже."
fi

step "Авторизация в панели"
# ---------------------------------------------------------------------------
# Авторизация
# ---------------------------------------------------------------------------
if [[ "$AUTH_CHOICE" == "2" ]]; then
  cat > "$WORK_DIR/mint.py" <<'MINTEOF'
import json, os, sys, urllib.request, urllib.error
PANEL = os.environ["RW_PANEL_URL"].rstrip("/")

def call(path, method="GET", body=None, token=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(PANEL + path, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    if token: req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read().decode()), None
    except urllib.error.HTTPError as e:
        return None, f"HTTP {e.code}: {e.read().decode(errors='replace')[:300]}"
    except Exception as e:
        return None, str(e)

r, err = call("/api/auth/login", "POST",
              {"username": os.environ["RW_LOGIN"], "password": os.environ["RW_PASSWORD"]})
if err:
    print(f"[ERROR] Логин не прошёл: {err}", file=sys.stderr); sys.exit(1)
resp = r.get("response") if isinstance(r, dict) else None
jwt = resp.get("accessToken") if isinstance(resp, dict) else None
if not jwt:
    print(f"[ERROR] Панель не вернула accessToken (2FA? неверный пароль?): {json.dumps(r)[:200]}",
          file=sys.stderr); sys.exit(1)

# Тело зависит от версии панели. Актуальная (docs.rw): {name, expiresInDays,
# scopes}. scopes:["*"] = полный доступ (без него токен может быть бесправным).
# Старые версии: {tokenName}. Пробуем по очереди, выходим на первом успехе.
tname = "node-deploy-" + os.urandom(2).hex()
bodies = [
    {"name": tname, "expiresInDays": 3650, "scopes": ["*"]},
    {"name": tname, "expiresInDays": 3650},
    {"tokenName": "node-deploy"},
]
errors = []
for path in ("/api/tokens", "/api/api-tokens"):
    for body in bodies:
        resp2, err = call(path, "POST", body, token=jwt)
        if err:
            errors.append(f"{path} [{','.join(body)}] -> {err}")
            continue
        node = resp2.get("response") or resp2
        tok = node.get("token") or node.get("apiToken") or node.get("accessToken")
        if tok:
            print(tok); sys.exit(0)
        errors.append(f"{path} -> ответ без поля token: {json.dumps(resp2)[:200]}")
print("[ERROR] Панель не дала выпустить токен из логина:", file=sys.stderr)
for e in errors:
    print("  " + e, file=sys.stderr)
print("Если везде 403 'must create own API-token' — эта панель блокирует "
      "программный выпуск. Создай токен вручную: Settings -> API Tokens -> Create "
      "(scope '*'), и перезапусти с вариантом 1 (готовый токен).", file=sys.stderr)
sys.exit(2)
MINTEOF
  log "Логинюсь и выпускаю API-токен..."
  API_TOKEN=$(RW_PANEL_URL="$PANEL_URL" RW_LOGIN="$RW_LOGIN" RW_PASSWORD="$RW_PASSWORD" \
    python3 "$WORK_DIR/mint.py") \
    || die "Не удалось выпустить токен. Создай его в UI (Settings -> API Tokens) и запусти заново с вариантом 1."
  unset RW_PASSWORD
  rm -f "$WORK_DIR/mint.py"
  ok "API-токен получен."
fi

# Проверяем токен (обе ветки): реальный вызов к /api/*.
cat > "$WORK_DIR/check.py" <<'CHKEOF'
import json, os, sys, urllib.request, urllib.error
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
req = urllib.request.Request(PANEL + "/api/hosts", method="GET")
req.add_header("Authorization", "Bearer " + TOK)
try:
    with urllib.request.urlopen(req, timeout=20) as r:
        r.read(); print("OK")
except urllib.error.HTTPError as e:
    body = e.read().decode(errors='replace')[:300]
    print(f"[ERROR] Токен не принят: HTTP {e.code}: {body}", file=sys.stderr)
    if e.code == 403 and "must create own API-token" in body:
        print("Это не API-токен (похоже на админскую сессию). Создай именно API Token "
              "в UI: Settings -> API Tokens -> Create, и вставь его.", file=sys.stderr)
    sys.exit(1)
except Exception as e:
    print(f"[ERROR] {e}", file=sys.stderr); sys.exit(1)
CHKEOF
log "Проверяю токен..."
export RW_PANEL_URL="$PANEL_URL" RW_API_TOKEN="$API_TOKEN"
python3 "$WORK_DIR/check.py" >/dev/null \
  || die "Токен не работает (см. выше). Если это сохранённый токен — удали $TOKEN_FILE и запусти заново."
rm -f "$WORK_DIR/check.py"
ok "Токен рабочий."

# Сохраним токен для повторных прогонов (chmod 600).
( umask 077; printf '%s\n' "$API_TOKEN" > "$TOKEN_FILE" )

# minClientVer по умолчанию НЕ задаём: сам Xray предупреждает в логе, что его смена
# повышает вероятность блокировки (отклонение от умолчаний Reality заметно зондам).
#   MIN_CLIENT_VER=auto     — взять версию ядра из образа ноды
#   MIN_CLIENT_VER=26.7.28  — задать вручную
spin "Скачиваю образ ноды $NODE_IMAGE" docker pull "$NODE_IMAGE" \
  || warn "docker pull не прошёл — попробую с тем, что есть."
case "${MIN_CLIENT_VER:-}" in
  ""|none)
    MIN_CLIENT_VER=""
    ok "minClientVer не задаётся (умолчания Reality — меньше отличий для сканеров)."
    ;;
  auto)
    log "Определяю версию Xray в образе ноды (для minClientVer)..."
    # || true обязателен: при set -o pipefail пустой grep иначе молча роняет скрипт.
    _ver=$(docker run --rm --entrypoint /usr/local/bin/xray "$NODE_IMAGE" version 2>/dev/null \
      | grep -oE 'Xray [0-9]+\.[0-9]+\.[0-9]+' | head -1 | awk '{print $2}' || true)
    if [[ "$_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then MIN_CLIENT_VER="$_ver"; log "minClientVer = $MIN_CLIENT_VER (ядро ноды)."
    else MIN_CLIENT_VER=""; warn "Не определил версию Xray — minClientVer не задаю."; fi
    ;;
  *)
    if [[ "$MIN_CLIENT_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then log "minClientVer задан вручную: $MIN_CLIENT_VER"
    else warn "MIN_CLIENT_VER=«$MIN_CLIENT_VER» — не версия, игнорирую."; MIN_CLIENT_VER=""; fi
    ;;
esac


step "Сквады и каскад"
# ---------------------------------------------------------------------------
# Повторный запуск на том же сервере: нода с этим адресом уже есть в панели
# ---------------------------------------------------------------------------
cat > "$WORK_DIR/existing.py" <<'EXISTEOF'
import json, os, sys, urllib.request, urllib.error
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
def api(method, path):
    req = urllib.request.Request(PANEL + path, method=method)
    req.add_header("Authorization", "Bearer " + TOK)
    with urllib.request.urlopen(req, timeout=30) as r:
        d = json.loads(r.read().decode() or "{}"); return d.get("response", d)
mode, addrs = sys.argv[1], [a for a in sys.argv[2:] if a]
nodes = api("GET", "/api/nodes"); nodes = nodes.get("nodes", nodes) if isinstance(nodes, dict) else nodes
hit = next((n for n in nodes or [] if n.get("address") in addrs and not str(n.get("name", "")).endswith("-LTE")), None)
if not hit: sys.exit(0)
prof = (hit.get("configProfile") or {}).get("activeConfigProfileUuid") or ""
if mode == "find":
    bridge = "0"
    if prof:
        try:
            cfg = api("GET", f"/api/config-profiles/{prof}").get("config") or {}
            bridge = "1" if any(i.get("tag", "").startswith("bridge-in-") for i in cfg.get("inbounds", [])) else "0"
        except Exception: pass
    print(f"{hit['uuid']}|{hit.get('name')}|{prof}|{bridge}"); sys.exit(0)
# mode == "delete": хосты старого профиля -> нода -> профиль
hosts = api("GET", "/api/hosts"); hosts = hosts.get("hosts", hosts) if isinstance(hosts, dict) else hosts
for h in hosts or []:
    if ((h.get("inbound") or {}).get("configProfileUuid")) == prof:
        try: api("DELETE", f"/api/hosts/{h['uuid']}")
        except Exception as e: print(f"хост {h.get('remark')}: {e}", file=sys.stderr)
# Служебные сущности моста старого выхода: пользователь и сквад bridge-<suffix>.
if prof:
    try:
        cfg = api("GET", f"/api/config-profiles/{prof}").get("config") or {}
        for ib in cfg.get("inbounds", []):
            t = ib.get("tag", "")
            if not t.startswith("bridge-in-"): continue
            bname = "bridge-" + t[len("bridge-in-"):]
            try:
                u = api("GET", f"/api/users/by-username/{bname[:36]}")
                api("DELETE", f"/api/users/{u.get('uuid') or u.get('id')}")
            except Exception: pass
            sq = api("GET", "/api/internal-squads")
            sq = sq.get("internalSquads", sq) if isinstance(sq, dict) else sq
            for q in sq or []:
                if q.get("name") == bname[:30]:
                    try: api("DELETE", f"/api/internal-squads/{q['uuid']}")
                    except Exception: pass
    except Exception as e:
        print(f"служебные сущности моста: {e}", file=sys.stderr)
# LTE-нода от lte-limit.sh (если вход переехал на другой сервер): хосты, сквад, нода, профиль.
lte = next((n for n in nodes if n.get("name") == f"{hit.get('name')}-LTE"[:30]), None)
if lte:
    lp = (lte.get("configProfile") or {}).get("activeConfigProfileUuid")
    sq = api("GET", "/api/internal-squads"); sq = sq.get("internalSquads", sq) if isinstance(sq, dict) else sq
    gone = [f"/api/hosts/{h['uuid']}" for h in hosts or [] if (h.get("inbound") or {}).get("configProfileUuid") == lp]
    gone += [f"/api/internal-squads/{q['uuid']}" for q in sq or [] if q.get("name") == f"lte-{hit.get('name')}"[:30]]
    for p in gone + [f"/api/nodes/{lte['uuid']}"] + ([f"/api/config-profiles/{lp}"] if lp else []):
        try: api("DELETE", p)
        except Exception as e: print(f"LTE-нода: {e}", file=sys.stderr)
api("DELETE", f"/api/nodes/{hit['uuid']}")
if prof:
    try: api("DELETE", f"/api/config-profiles/{prof}")
    except Exception as e: print(f"профиль {prof}: {e}", file=sys.stderr)
EXISTEOF
OLD_NODE=$(python3 "$WORK_DIR/existing.py" find "$PUBLIC_IP" "$NODE_DOMAIN" 2>/dev/null || true)
if [[ -n "$OLD_NODE" ]]; then
  IFS='|' read -r _on_uuid _on_name _on_prof _on_bridge <<< "$OLD_NODE"
  warn "В панели уже есть нода «$_on_name» с адресом этого сервера (повторная установка?)."
  [[ "$_on_bridge" == "1" ]] && warn "Это выход каскада: входные ноды, смотрящие на неё, придётся переустановить."
  echo "  Пересоздание удалит старую ноду, её профиль, хосты и служебного юзера моста."
  echo "  Обычные пользователи и их сквады не трогаются."
  flush_input
  { rw_ask _del REINSTALL || read -rp "${Q}Удалить старую ноду и поставить заново? [y/N]: " _del; }
  is_yes "$_del" || die "Отменено: нода с этим адресом уже есть в панели."
  if [[ -x /usr/local/sbin/rw-lte && -s /etc/rw-lte/conf.json ]]; then
    log "Здесь включён лимит LTE — снимаю (после установки включи снова: lte-limit.sh on)."
    /usr/local/sbin/rw-lte off || die "Не снял лимит LTE — выполни rw-lte off и запусти снова."
  fi
  python3 "$WORK_DIR/existing.py" delete "$PUBLIC_IP" "$NODE_DOMAIN" || die "Не смог удалить старую ноду — удали её в панели вручную."
  ok "Старая нода «$_on_name» удалена из панели."
fi

# ---------------------------------------------------------------------------
# Выбор Internal Squad'ов (в какие добавить инбаунды ноды)
# ---------------------------------------------------------------------------
cat > "$WORK_DIR/squads.py" <<'SQEOF'
import json, os, sys, urllib.request, urllib.error
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
req = urllib.request.Request(PANEL + "/api/internal-squads", method="GET")
req.add_header("Authorization", "Bearer " + TOK)
try:
    with urllib.request.urlopen(req, timeout=20) as r:
        data = json.loads(r.read().decode())
except Exception as e:
    print(f"[ERROR] {e}", file=sys.stderr); sys.exit(1)
b = data.get("response", data)
squads = b.get("internalSquads") if isinstance(b, dict) else b
if isinstance(b, dict) and squads is None: squads = b.get("data", [])
for s in (squads or []):
    if str(s.get("name", "")).startswith(("bridge-", "lte-")): continue  # служебные сквады мостов и LTE
    n = len(s.get("inbounds") or [])
    print(f"{s['uuid']}|{s.get('name','?')}|{n}")
SQEOF

SQUAD_MODE="ALL"; SQUAD_UUIDS=""; NEW_SQUAD_NAME=""
SQUADS_LIST=$(python3 "$WORK_DIR/squads.py" 2>/dev/null || true)
rm -f "$WORK_DIR/squads.py"
hr
echo "  Internal Squads — в какие добавить инбаунды этой ноды?"
if [[ -n "$SQUADS_LIST" ]]; then
  echo "  Существующие сквады:"
  i=1
  declare -a SQ_UUID_ARR=()
  while IFS='|' read -r uuid name cnt; do
    [[ -z "$uuid" ]] && continue
    printf "  %s) %s  (инбаундов: %s)\n" "$i" "$name" "$cnt"
    SQ_UUID_ARR[$i]="$uuid"
    i=$((i+1))
  done <<< "$SQUADS_LIST"
else
  echo "  (существующих сквадов нет или список не получен)"
fi
echo ""
echo "    a) во ВСЕ существующие сквады"
echo "    n) создать НОВЫЙ сквад"
echo "    s) пропустить (никуда не добавлять)"
echo "    или введи номера через пробел (например: 1 3)"
{ rw_ask SQ_CHOICE || read -rp "${Q}Выбор [a/n/s/номера]: " SQ_CHOICE; }
case "$SQ_CHOICE" in
  a|A|"") SQUAD_MODE="ALL" ;;
  s|S) SQUAD_MODE="NONE" ;;
  n|N)
    SQUAD_MODE="NEW"
    { rw_ask NEW_SQUAD_NAME || read -rp "${Q}Имя нового сквада: " NEW_SQUAD_NAME; }
    NEW_SQUAD_NAME="$(echo "$NEW_SQUAD_NAME" | sed -E 's/^ +| +$//g')"
    [[ -n "$NEW_SQUAD_NAME" ]] || { warn "Пустое имя — добавлю во все сквады."; SQUAD_MODE="ALL"; }
    ;;
  *)
    SQUAD_MODE="PICK"; picked=""
    for num in $SQ_CHOICE; do
      [[ "$num" =~ ^[0-9]+$ ]] && [[ -n "${SQ_UUID_ARR[$num]:-}" ]] && picked="${picked}${SQ_UUID_ARR[$num]},"
    done
    SQUAD_UUIDS="${picked%,}"
    [[ -n "$SQUAD_UUIDS" ]] || { warn "Ничего валидного не выбрано — добавлю во все сквады."; SQUAD_MODE="ALL"; }
    ;;
esac
log "Сквады: режим $SQUAD_MODE${NEW_SQUAD_NAME:+ ($NEW_SQUAD_NAME)}${SQUAD_UUIDS:+ [$SQUAD_UUIDS]}"

# ---------------------------------------------------------------------------
# Входная нода: выбор выходной ноды (у которой есть мост bridge-in-*)
# ---------------------------------------------------------------------------
EXIT_FILE=""
ENTRY_CC=""
ENTRY_RU_DIRECT=false
ENTRY_EXTRA_DIRECT=""
CASCADE_TEMPLATE=""
EXIT_PORT=""
CASCADE_TEMPLATE_NAME="${CASCADE_TEMPLATE_NAME:-Cascade RU}"   # имя шаблона в панели
if [[ "$NODE_ROLE" == "entry" ]]; then
  cat > "$WORK_DIR/exits.py" <<'EXITSEOF'
import base64, json, os, subprocess, sys, urllib.request, urllib.error
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
def api(path):
    req = urllib.request.Request(PANEL + path)
    req.add_header("Authorization", "Bearer " + TOK)
    with urllib.request.urlopen(req, timeout=30) as r:
        d = json.loads(r.read().decode()); return d.get("response", d)
def pub_from_priv(p):
    # Reality-ключи Xray — base64url без паддинга; публичный считаем openssl'ом.
    raw = base64.urlsafe_b64decode(p + "=" * (-len(p) % 4))
    der = bytes.fromhex("302e020100300506032b656e04220420") + raw
    out = subprocess.run(["openssl", "pkey", "-inform", "DER", "-pubout", "-outform", "DER"],
                         input=der, capture_output=True, check=True).stdout
    return base64.urlsafe_b64encode(out[-32:]).decode().rstrip("=")
profs = api("/api/config-profiles")
profs = profs.get("configProfiles", profs) if isinstance(profs, dict) else profs
nodes = api("/api/nodes")
nodes = nodes.get("nodes", nodes) if isinstance(nodes, dict) else nodes
res = []
for p in profs or []:
    full = api(f"/api/config-profiles/{p['uuid']}")
    cfg = full.get("config") or {}
    for ib in cfg.get("inbounds", []):
        tag = ib.get("tag", "")
        if not tag.startswith("bridge-in-"): continue
        ss = ib.get("streamSettings", {})
        if ss.get("security") != "reality":
            print(f"пропускаю {tag}: старый мост без Reality — переустанови выход", file=sys.stderr)
            continue
        rs = ss.get("realitySettings", {}); xs = ss.get("xhttpSettings", {})
        node = next((n for n in nodes or []
                     if (n.get("configProfile") or {}).get("activeConfigProfileUuid") == p["uuid"]), None)
        if not node: continue
        user = f"bridge-{tag[len('bridge-in-'):]}"[:36]
        try:
            u = api(f"/api/users/by-username/{user}")
        except urllib.error.HTTPError:
            print(f"пропускаю {tag}: нет сервисного пользователя {user}", file=sys.stderr); continue
        cc = (node.get("countryCode") or "").upper()
        res.append({"node": node.get("name"), "nodeUuid": node.get("uuid"), "country": "" if cc == "XX" else cc,
                    "address": node.get("address"),
                    "port": (443 if (ib.get("listen") or "") in ("127.0.0.1", "::1", "localhost") else ib.get("port")),
                    "uuid": u.get("vlessUuid"), "sni": (rs.get("serverNames") or [""])[0],
                    "shortId": (rs.get("shortIds") or [""])[0],
                    "publicKey": pub_from_priv(rs["privateKey"]),
                    "path": xs.get("path", "/"), "tag": tag})
json.dump(res, open(sys.argv[1], "w"))
for i, e in enumerate(res, 1):
    print(f"{i}|{e['node']}|{e['country'] or '??'}|{e['address']}:{e['port']}")
EXITSEOF
  EXITS_LIST=$(python3 "$WORK_DIR/exits.py" "$WORK_DIR/exits.json") \
    || die "Не смог получить список выходных нод из панели."
  [[ -n "$EXITS_LIST" ]] || die "В панели нет выходных нод с мостом. Сначала поставь выход (роль 1 + BRIDGE_IN)."
  hr
  echo "  Выходные ноды с мостом:"
  while IFS='|' read -r n name cc addr; do
    printf "  %s) %s [%s] %s\n" "$n" "$name" "$cc" "$addr"
  done <<< "$EXITS_LIST"
  EXITS_N=$(grep -c . <<< "$EXITS_LIST")
  while true; do
    { rw_ask EXIT_NUM || read -rp "${Q}Номер выходной ноды [1]: " EXIT_NUM; }
    EXIT_NUM="${EXIT_NUM:-1}"
    [[ "$EXIT_NUM" =~ ^[0-9]+$ ]] && (( EXIT_NUM >= 1 && EXIT_NUM <= EXITS_N )) && break
    warn "Введи число от 1 до $EXITS_N."
  done
  EXIT_FILE="$WORK_DIR/exit.json"
  python3 - "$WORK_DIR/exits.json" "$EXIT_NUM" "$EXIT_FILE" <<'PICKEOF' || die "Нет выходной ноды с таким номером."
import json, sys
lst = json.load(open(sys.argv[1])); i = int(sys.argv[2]) - 1
if not (0 <= i < len(lst)): sys.exit(1)
json.dump(lst[i], open(sys.argv[3], "w"))
PICKEOF
  EXIT_CC=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['country'])" "$EXIT_FILE")
  EXIT_NAME=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['node'])" "$EXIT_FILE")
  EXIT_PORT=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['port'])" "$EXIT_FILE")
  if [[ ! "$EXIT_CC" =~ ^[A-Z]{2}$ ]]; then
    read_clean "Код страны выхода $EXIT_NAME (2 буквы): " EXIT_CC 'A-Za-z'
    EXIT_CC="$(echo "$EXIT_CC" | tr '[:lower:]' '[:upper:]' | cut -c1-2)"
  fi
  ENTRY_CC=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace | grep '^loc=' | cut -d= -f2 || true)
  [[ "$ENTRY_CC" =~ ^[A-Z]{2}$ ]] || ENTRY_CC="RU"
  HOST_PREFIX="$(flag_of "$ENTRY_CC")$(flag_of "$EXIT_CC") $EXIT_CC |"
  # Механика каскада от страны не зависит; от неё зависят только две вещи:
  # отпускать ли RU-сайты напрямую и из какого списка брать SNI-донора.
  # Выбор цифрой (не y/n): раскладка и невидимые символы не должны молча
  # превращать «да» в «нет» — так однажды и потерялись RU-правила на входе.
  _def=3; [[ "$ENTRY_CC" == "RU" ]] && _def=1
  hr
  echo "  Российские сайты ($ENTRY_CC):"
  echo "    1) на УСТРОЙСТВЕ клиента (Split RU) — рекомендуется: реальный IP клиента, Госуслуги"
  echo "       и банки работают, вход не нагружен (шаблон «$SPLIT_TEMPLATE_NAME» на хостах входа)"
  echo "    2) напрямую с этого сервера — сайты видят IP входа"
  echo "    3) всё через выход ($EXIT_CC)"
  while true; do
    flush_input
    { rw_ask _rd RU_SITES || read -rp "${Q}Выбор [1/2/3, Enter — $_def]: " _rd; }
    _rd=$(printf '%s' "$_rd" | tr -d '[:space:]'); _rd="${_rd:-$_def}"
    [[ "$_rd" == "1" || "$_rd" == "2" || "$_rd" == "3" ]] && break
    warn "Введи 1, 2 или 3."
  done
  ENTRY_RU_DIRECT=false; CLIENT_SPLIT=false
  case "$_rd" in 1) CLIENT_SPLIT=true ;; 2) ENTRY_RU_DIRECT=true ;; esac
  if [[ "$CLIENT_SPLIT" == "true" ]]; then
    ok "Российские сайты — с устройства клиента; остальное — вход → $EXIT_NAME ($EXIT_CC)."
  elif [[ "$ENTRY_RU_DIRECT" == "true" ]]; then
    ok "Российские сайты — напрямую с входа, остальное — в $EXIT_NAME ($EXIT_CC)."
  else
    ok "Весь трафик — в $EXIT_NAME ($EXIT_CC)."
  fi

  # Отдельные сервисы — напрямую с входа. Ищем их по названию прямо в
  # geosite.dat ИЗ ОБРАЗА НОДЫ: так в правила попадут только категории, которые
  # Xray на ноде точно знает (неизвестная geosite-категория = Xray не стартует).
  GEO_INDEX="$WORK_DIR/geosite.json"
  cat > "$WORK_DIR/geo.py" <<'GEOEOF'
import json, sys
# Мини-парсер protobuf geosite.dat: GeoSiteList{1: GeoSite{1: name, 2: Domain{1: type, 2: value}}}
def fields(b):
    i, n = 0, len(b)
    while i < n:
        key = 0; sh = 0
        while True:
            c = b[i]; i += 1; key |= (c & 0x7F) << sh; sh += 7
            if c < 0x80: break
        f, wt = key >> 3, key & 7
        if wt == 0:
            v = 0; sh = 0
            while True:
                c = b[i]; i += 1; v |= (c & 0x7F) << sh; sh += 7
                if c < 0x80: break
            yield f, v
        elif wt == 2:
            ln = 0; sh = 0
            while True:
                c = b[i]; i += 1; ln |= (c & 0x7F) << sh; sh += 7
                if c < 0x80: break
            yield f, b[i:i + ln]; i += ln
        elif wt == 1: i += 8
        elif wt == 5: i += 4
        else: raise ValueError("bad wire type")
cmd = sys.argv[1]
if cmd == "index":
    data = open(sys.argv[2], "rb").read(); idx = {}
    for f, site in fields(data):
        if f != 1: continue
        name, doms = "", []
        for g, v in fields(site):
            if g == 1: name = v.decode(errors="replace").lower()
            elif g == 2:
                for h, w in fields(v):
                    if h == 2: doms.append(w.decode(errors="replace"))
        if name: idx[name] = doms
    json.dump(idx, open(sys.argv[3], "w")); print(len(idx))
elif cmd == "search":
    idx = json.load(open(sys.argv[2])); q = sys.argv[3].lower().strip()
    def rank(n):
        return (0 if n == q else 1 if n.startswith(q) else 2 if q in n else 3, len(n), n)
    hits = sorted([n for n in idx if q in n], key=rank)[:15]
    mode = "name"
    if not hits:  # нет категории с таким именем — ищем по доменам внутри категорий
        # огромные сборные списки (cn, china-list, ads…) — не то, что ищут
        hits = sorted([n for n, d in idx.items() if len(d) <= 3000 and any(q in x for x in d)],
                      key=lambda n: (len(idx[n]), n))[:10]
        mode = "domain"
    for n in hits:
        d = idx[n]
        sample = ", ".join(([x for x in d if q in x] if mode == "domain" else d)[:3])
        print(f"{mode}|{n}|{len(d)}|{sample}")
elif cmd == "has":
    sys.exit(0 if sys.argv[3].lower() in json.load(open(sys.argv[2])) else 1)
GEOEOF
  GEO_OK=false
  if docker run --rm --entrypoint sh "$NODE_IMAGE" -c '
      for p in /usr/local/share/xray /usr/share/xray /usr/local/bin /opt/xray /app; do
        [ -s "$p/geosite.dat" ] && exec cat "$p/geosite.dat"; done
      f=$(find / -name geosite.dat -size +100k 2>/dev/null | head -1); [ -n "$f" ] && exec cat "$f"; exit 1' \
      > "$WORK_DIR/geosite.dat" 2>/dev/null \
     && python3 "$WORK_DIR/geo.py" index "$WORK_DIR/geosite.dat" "$GEO_INDEX" >/dev/null 2>&1; then
    GEO_OK=true
  else
    warn "Не нашёл geosite.dat в образе ноды — сервисы можно будет добавить только доменами."
  fi
  # geosite:category-ru в RU-правилах — только если категория реально есть в файле ноды.
  GEO_HAS_CATRU=true
  if [[ "$GEO_OK" == "true" ]] && ! python3 "$WORK_DIR/geo.py" has "$GEO_INDEX" category-ru; then
    GEO_HAS_CATRU=false
    warn "В geosite.dat ноды нет category-ru — для RU-сайтов останутся домены .ru/.su/.рф и geoip:ru."
  fi

  hr
  YT_ZAPRET=false
  if [[ "$ENTRY_CC" == "RU" ]]; then
    echo "  YouTube прямо с этого входа через zapret — без рекламы. Если zapret перестанет"
    echo "  справляться, YouTube сам перейдёт на выход ($EXIT_CC) и сам вернётся."
    { rw_ask _yz YT_ZAPRET || read -rp "${Q}Включить? [Y/n]: " _yz; }
    is_no "$_yz" || YT_ZAPRET=true
    hr
  fi
  echo "  Другие сервисы напрямую с входа ($ENTRY_CC)."
  echo "  Вводи название (twitch, discord, steam...) — найду"
  echo "  его в geo-файлах ноды; или домен (example.com). Enter — закончить."
  ENTRY_EXTRA_LABELS=""
  while true; do
    flush_input
    { rw_ask _q || read -rp "${Q}Сервис или домен (Enter — готово): " _q; }
    _q=$(printf '%s' "$_q" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    [[ -z "$_q" ]] && break
    # Домен — добавляем как есть
    if [[ "$_q" == *.* ]]; then
      if [[ "$_q" =~ ^([a-z0-9-]+\.)+[a-z0-9-]{2,}$ ]]; then
        ENTRY_EXTRA_DIRECT="${ENTRY_EXTRA_DIRECT:+$ENTRY_EXTRA_DIRECT,}domain:$_q"
        ENTRY_EXTRA_LABELS="${ENTRY_EXTRA_LABELS:+$ENTRY_EXTRA_LABELS, }$_q"
        ok "Добавлен домен $_q (с поддоменами)."
      else
        warn "«$_q» — не похоже на домен."
      fi
      continue
    fi
    if [[ "$GEO_OK" != "true" ]]; then
      warn "Поиск по geo-файлам недоступен — введи домен сервиса (например youtube.com)."
      continue
    fi
    if [[ ! "$_q" =~ ^[a-z0-9!@_-]+$ ]]; then
      warn "Название ищется латиницей: youtube, twitch, discord..."
      continue
    fi
    _hits=$(python3 "$WORK_DIR/geo.py" search "$GEO_INDEX" "$_q" || true)
    if [[ -z "$_hits" ]]; then
      warn "«$_q» в geo-файлах не найден. Можно ввести домен сервиса (например $_q.com)."
      continue
    fi
    if [[ "$(head -1 <<< "$_hits" | cut -d'|' -f1)" == "domain" ]]; then
      echo "  Категории с «$_q» нет, но такие домены есть в категориях:"
    else
      echo "  Нашёл в geosite:"
    fi
    mapfile -t _rows <<< "$_hits"
    for i in "${!_rows[@]}"; do
      IFS='|' read -r _m _name _cnt _sample <<< "${_rows[$i]}"
      printf "    %s) %-26s %s%5s доменов · %s%s\n" "$((i + 1))" "$_name" "$C_DIM" "$_cnt" "$_sample" "$C_RST"
    done
    { rw_ask _pick || read -rp "${Q}Номера через пробел (a — все, Enter — пропустить): " _pick; }
    _pick=$(printf '%s' "$_pick" | tr ',' ' ')
    [[ -z "${_pick// /}" ]] && continue
    [[ "$_pick" =~ ^[[:space:]]*[aAаА][[:space:]]*$ ]] && _pick=$(seq 1 "${#_rows[@]}" | tr '\n' ' ')
    for n in $_pick; do
      if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#_rows[@]} )); then
        IFS='|' read -r _m _name _cnt _sample <<< "${_rows[$((n - 1))]}"
        case ",$ENTRY_EXTRA_DIRECT," in *",geosite:$_name,"*) continue ;; esac
        ENTRY_EXTRA_DIRECT="${ENTRY_EXTRA_DIRECT:+$ENTRY_EXTRA_DIRECT,}geosite:$_name"
        ENTRY_EXTRA_LABELS="${ENTRY_EXTRA_LABELS:+$ENTRY_EXTRA_LABELS, }$_name"
        ok "Добавлено: geosite:$_name ($_cnt доменов)"
        (( _cnt > 5000 )) && warn "Большая категория: напрямую пойдёт много сайтов, не только «$_q»."
      else
        warn "«$n» — нет такого номера, пропускаю."
      fi
    done
  done
  [[ -n "$ENTRY_EXTRA_LABELS" ]] && ok "Напрямую с входа: $ENTRY_EXTRA_LABELS"

  if [[ "$CLIENT_SPLIT" == "true" ]]; then
    # Российские сайты (в т.ч. госсайты) идут с устройства клиента. Выбранные сервисы
    # (YouTube и др.) в шаблоне принудительно уходят в прокси ВЫШЕ правила geoip:ru:
    # иначе домен, чей адрес случайно окажется российским (кэши Google у провайдера),
    # пошёл бы мимо входа.
    CASCADE_TEMPLATE="$SPLIT_TEMPLATE_NAME"; TEMPLATE_KIND="split"
    IFS=',' read -ra _ex <<< "${ENTRY_EXTRA_DIRECT:-}"
    for _e in "${_ex[@]:-}"; do
      case "$_e" in
        geosite:youtube) TEMPLATE_PROXY_DOMAINS="${TEMPLATE_PROXY_DOMAINS:+$TEMPLATE_PROXY_DOMAINS,}youtube.com,youtu.be,ytimg.com,googlevideo.com,ggpht.com,youtube-nocookie.com,youtubei.googleapis.com" ;;
        domain:*)        TEMPLATE_PROXY_DOMAINS="${TEMPLATE_PROXY_DOMAINS:+$TEMPLATE_PROXY_DOMAINS,}${_e#domain:}" ;;
      esac
    done
    ok "На хостах входа — шаблон «$SPLIT_TEMPLATE_NAME» (создам, если его нет в панели)."
  else
  # Госуслуги и другие госсайты не пускают IP хостингов — даже российских.
  # Им нужен IP самого клиента: шаблон Xray JSON на хостах входа выпускает их
  # напрямую с устройства, остальное идёт через каскад как обычно.
  hr
  echo "  Госуслуги и госсайты блокируют IP хостингов — через сервер не откроются."
  echo "    1) пускать их напрямую с устройства клиента — шаблон «$CASCADE_TEMPLATE_NAME»"
  echo "       на хостах входа (работает в Happ, v2RayTun, v2rayNG, Streisand)"
  echo "    2) не трогать"
  while true; do
    flush_input
    { rw_ask _tp GOV_DIRECT || read -rp "${Q}Выбор [1/2, Enter — 1]: " _tp; }
    _tp=$(printf '%s' "$_tp" | tr -d '[:space:]'); _tp="${_tp:-1}"
    [[ "$_tp" == "1" || "$_tp" == "2" ]] && break
    warn "Введи 1 или 2."
  done
  CASCADE_TEMPLATE=""; [[ "$_tp" == "1" ]] && CASCADE_TEMPLATE="$CASCADE_TEMPLATE_NAME"
  fi

  # Канал вход → выход: IPv4 или IPv6.
  hr
  echo "  Канал вход → выход (мост):"
  echo "    1) IPv4 (как сейчас)"
  echo "    2) IPv6 — у части операторов международный IPv6 режут мягче; нужен IPv6 на обоих серверах"
  while true; do
    flush_input
    { rw_ask _v BRIDGE_CHANNEL || read -rp "${Q}Канал [1/2, Enter — 1]: " _v; }
    _v=$(printf '%s' "$_v" | tr -d '[:space:]'); _v="${_v:-1}"
    [[ "$_v" == "1" || "$_v" == "2" ]] && break
    warn "Введи 1 или 2."
  done
  ENTRY_V6_ADDR=""
  if [[ "$_v" == "2" ]]; then
    EXIT_SNI=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['sni'])" "$EXIT_FILE")
    _cand=""
    [[ -n "$EXIT_SNI" ]] && _cand=$(dig +short AAAA "$EXIT_SNI" 2>/dev/null | grep ':' | head -1 || true)
    [[ -n "$_cand" ]] && log "AAAA для $EXIT_SNI: $_cand"
    echo "  IPv6-адрес выхода $EXIT_NAME показан в итоге его установки (или: ip -6 addr на выходе)."
    while true; do
      { rw_ask _a EXIT_IPV6 || read -rp "${Q}IPv6 выхода ${_cand:+[$_cand] }(Enter — принять, 0 — вернуться на IPv4): " _a; }
      _a=$(printf '%s' "$_a" | tr -d '[:space:]')
      [[ "$_a" == "0" ]] && { warn "Канал остаётся на IPv4."; break; }
      [[ -z "$_a" ]] && _a="$_cand"
      if [[ "$_a" == *:* ]] && is_ip "$_a"; then
        if v6_reachable "$_a" "$EXIT_PORT"; then
          ENTRY_V6_ADDR="$_a"; ok "Канал к выходу — IPv6: [$_a]:$EXIT_PORT"; break
        fi
        warn "С этого сервера [$_a]:$EXIT_PORT недоступен по IPv6 (нет IPv6 у входа, не тот адрес или закрыт порт)."
      else
        warn "Нужен IPv6-адрес (например 2001:db8::1)."
      fi
    done
  fi
  log "Выход: $EXIT_NAME ($EXIT_CC). Префикс хостов: \"$HOST_PREFIX\""
fi

step "Caddy: сайт-заглушка и сертификат"
# ---------------------------------------------------------------------------
# Caddy вместо nginx+certbot: сам выпускает и продлевает сертификат LE, без
# хуков и копирования. Xray берёт файлы прямо из хранилища Caddy (каталог
# смонтирован в контейнер) и перечитывает их раз в час — продление без рестарта.
# ---------------------------------------------------------------------------
CDN_PATH="/uploadfiles/"
CERT_FILE_CT="/caddy-certs/$CADDY_ISSUER_DIR/$NODE_DOMAIN/$NODE_DOMAIN.crt"
KEY_FILE_CT="/caddy-certs/$CADDY_ISSUER_DIR/$NODE_DOMAIN/$NODE_DOMAIN.key"

# Повторный прогон: старый контейнер может держать нужные порты (443 и т.д.).
if [[ -f "$NODE_DIR/docker-compose.yml" ]]; then
  docker compose -f "$NODE_DIR/docker-compose.yml" down >/dev/null 2>&1 || true
fi
# Переход со старой версии скрипта: nginx и хук certbot больше не нужны.
if systemctl is-active --quiet nginx 2>/dev/null; then
  systemctl disable --now nginx >/dev/null 2>&1 || true
  warn "nginx от прошлой версии скрипта остановлен и отключён (его заменяет Caddy)."
fi
rm -f /etc/letsencrypt/renewal-hooks/deploy/rw-hy2-cert.sh

caddy_ok() {  # нужен Caddy >= 2.7
  local v; v=$(caddy version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
  [[ -n "$v" ]] && [[ "$(printf '%s\n2.7.0\n' "$v" | sort -V | head -1)" == "2.7.0" ]]
}
if ! caddy_ok; then
  # Официальный репозиторий: в Debian 12 / Ubuntu 24.04 штатный Caddy 2.6 — старый.
  apt_run "Подключаю репозиторий Caddy" bash -c '
    set -e
    curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
      | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
      > /etc/apt/sources.list.d/caddy-stable.list
    chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -q' || die "Не смог подключить репозиторий Caddy"
  apt_run "Ставлю Caddy" apt-get install -y -q caddy || die "Не смог поставить Caddy"
  caddy_ok || die "Нужен Caddy 2.7+, установлен: $(caddy version 2>/dev/null | head -1)"
else
  ok "Caddy уже установлен: $(caddy version 2>/dev/null | awk '{print $1}')"
fi

mkdir -p /var/www/html
if curl -fsSL "$DECOY_SITE_URL" -o /var/www/html/index.html 2>/dev/null && [[ -s /var/www/html/index.html ]]; then
  ok "Заглушка скачана с GitHub."
else
  warn "Не смог скачать заглушку — кладу минимальную."
  echo '<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"><title>Service</title></head><body><h1>It works</h1></body></html>' > /var/www/html/index.html
fi
# Одинаковая заглушка и /health на всех нодах — готовый признак для кластеризации:
# нашли одну — по совпадению содержимого находят остальные. Делаем каждую уникальной.
DECOY_BUILD="$(openssl rand -hex 6)"
sed -i "s#</head>#<meta name=\"build\" content=\"${DECOY_BUILD}\">\n<!-- r${DECOY_BUILD} $(date -u +%Y%m%d) -->\n</head>#" /var/www/html/index.html 2>/dev/null || true
HEALTH_SVC="$(shuf -n1 -e edge-gateway media-gateway asset-proxy static-cache api-edge content-router 2>/dev/null || echo edge-gateway)"
HEALTH_VER="$(( RANDOM % 5 + 1 )).$(( RANDOM % 20 )).$(( RANDOM % 30 ))"
chmod -R a+rX /var/www/html

# self-steal: публичный 443 занимает Reality, сайт Caddy — на 127.0.0.1:9443
# (Reality отдаёт туда неавторизованные подключения). Иначе — обычный 443.
if [[ "$SELF_STEAL" == "true" || "$USE_ROUTER" == "true" ]]; then
  CADDY_HTTPS_PORT=$PORT_SS_LOCAL; CADDY_SITE_BIND="	bind 127.0.0.1"
else
  CADDY_HTTPS_PORT=443; CADDY_SITE_BIND=""
fi
CADDY_SITES="https://$NODE_DOMAIN"
for _n in "${ROUTER_NAMES[@]:-}"; do [[ -n "$_n" ]] && CADDY_SITES="$CADDY_SITES, https://$_n"; done
CADDY_CDN_BLOCK=""
if [[ "$ENABLE_CDN" == "true" ]]; then
  CADDY_CDN_BLOCK="	handle /uploadfiles {
		respond 404
	}
	handle /uploadfiles/* {
		header Cache-Control \"no-store, no-cache\"
		header CDN-Cache-Control \"no-store\"
		header X-Accel-Buffering no
		header Pragma no-cache
		reverse_proxy 127.0.0.1:$PORT_CDN_LOCAL {
			flush_interval -1
			header_up X-Real-IP {remote_host}
			transport http {
				versions 1.1
				dial_timeout 10s
				read_timeout 1h
				write_timeout 1h
			}
		}
	}"
fi
mkdir -p /etc/caddy
cat > /etc/caddy/Caddyfile <<EOF
# Сгенерировано remnanode-deploy.sh
{
	# Только Let's Encrypt и только HTTP-01 на :80: в режиме self-steal публичный
	# 443 держит Reality, TLS-ALPN туда не достучится.
	cert_issuer acme {
		dir https://acme-v02.api.letsencrypt.org/directory
		disable_tlsalpn_challenge
	}
	https_port $CADDY_HTTPS_PORT
	default_sni $NODE_DOMAIN
	auto_https disable_redirects
	servers {
		# без HTTP/3: UDP 443 занят Hysteria2
		protocols h1 h2
	}
}

(decoy) {
	header -Server
	header Strict-Transport-Security "max-age=31536000; includeSubDomains"
	root * /var/www/html
	handle /health {
		header Content-Type application/json
		respond \`{"status":"ok","service":"$HEALTH_SVC","version":"$HEALTH_VER"}\` 200
	}
$CADDY_CDN_BLOCK
	handle {
		# сжатие только статики: на CDN-путь (стрим XHTTP) encode не действует
		encode zstd gzip
		file_server
	}
}

# 301 на ЛЮБОЙ хост (в т.ч. запрос по голому IP — так ходят сканеры). Порт 80 нужен
# для выпуска/продления сертификата (HTTP-01 Caddy обрабатывает раньше этих правил).
http:// {
	redir https://{host}{uri} permanent
}

$CADDY_SITES {
$CADDY_SITE_BIND
	import decoy
}
EOF
caddy fmt --overwrite /etc/caddy/Caddyfile >/dev/null 2>&1 || true
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >> "$LOG_FILE" 2>&1 \
  || die "Caddyfile не проходит проверку — см. $LOG_FILE"
systemctl enable caddy >/dev/null 2>&1 || true
systemctl restart caddy || die "Caddy не запустился — journalctl -u caddy -n 50"

wait_cert() {  # ждём сертификаты для домена ноды и всех поддоменов роутера
  local i n dir ready
  for i in $(seq 1 90); do
    ready=true
    for n in "$NODE_DOMAIN" "${ROUTER_NAMES[@]:-}"; do
      [[ -n "$n" ]] || continue
      dir="$CADDY_CERTS/$CADDY_ISSUER_DIR/$n"
      [[ -s "$dir/$n.crt" && -s "$dir/$n.key" ]] || ready=false
    done
    [[ "$ready" == "true" ]] && return 0
    sleep 2
  done
  return 1
}
# Фаервол с policy drop уже стоит (прошлая установка, другой скрипт), а наши правила
# добавятся только в конце — Let's Encrypt не достучится до :80. Открываем 80/443 заранее;
# комментарий rw-node-* — rw-node-firewall.sh пересоздаст их при настройке фаервола.
# Вывод nft — сначала в переменную: с pipefail «nft | grep -q» ловит SIGPIPE и даёт ложь.
_fw_in="$(nft list chain inet filter input 2>/dev/null || true)"
if [[ "$_fw_in" == *"policy drop"* && "$_fw_in" != *'dport 80'* && "$_fw_in" != *'80, 443'* ]]; then
  nft insert rule inet filter input tcp dport { 80, 443 } accept comment "rw-node-acme" 2>/dev/null \
    && log "Фаервол с policy drop: временно открыл 80/443 для выпуска сертификата."
fi
spin "Caddy выпускает сертификат Let's Encrypt для $NODE_DOMAIN" wait_cert \
  || die "Caddy не получил сертификат за 3 мин — проверь A-запись и порт 80: journalctl -u caddy -n 50"
ok "Caddy готов: https://$NODE_DOMAIN отдаёт заглушку, сертификат продлевается сам."

step "Reality: выбор SNI-донора"
# ---------------------------------------------------------------------------
# SNI-донор Reality: проверяем кандидатов openssl'ом (TLS 1.3 + h2 + X25519)
# и берём самого быстрого. Без скачивания сканера и без сканирования подсетей
# (RealiTLScanner сам предупреждает, что сканы с VPS могут пометить сервер).
# ---------------------------------------------------------------------------
if [[ "$NODE_ROLE" == "entry" && "$ENTRY_CC" == "RU" ]]; then
  # Вход в РФ: SNI должен быть из «белого списка» мобильных операторов.
  SNI_CANDIDATES=("ya.ru" "vk.com" "www.ozon.ru" "www.wildberries.ru" "dzen.ru" "mail.ru")
else
  SNI_CANDIDATES=("www.google.com" "www.microsoft.com" "www.apple.com" "dl.google.com" "www.amazon.com" "swift.org")
fi
SNI_DONOR=""; _best_ms=999999
if [[ "$SELF_STEAL" == "true" ]]; then
  SNI_DONOR="$NODE_DOMAIN"
  SNI_CANDIDATES=()
  ok "Self-steal: SNI = $NODE_DOMAIN, Reality -> Caddy 127.0.0.1:$PORT_SS_LOCAL"
else
  log "Выбираю SNI-донора Reality..."
fi
for c in "${SNI_CANDIDATES[@]}"; do
  _t0=$(date +%s%N)
  _out=$(timeout 8 openssl s_client -connect "$c:443" -servername "$c" -tls1_3 \
          -alpn h2 -groups X25519 </dev/null 2>/dev/null || true)
  _ms=$(( ($(date +%s%N) - _t0) / 1000000 ))
  if grep -q "TLSv1.3" <<<"$_out" && grep -q "ALPN protocol: h2" <<<"$_out"; then
    log "  $c — годится (${_ms} мс)"
    if (( _ms < _best_ms )); then _best_ms=$_ms; SNI_DONOR="$c"; fi
  else
    log "  $c — не подходит"
  fi
done
if [[ "$SELF_STEAL" == "true" ]]; then
  :
elif [[ -z "$SNI_DONOR" ]]; then
  SNI_DONOR="www.google.com"; warn "Ни один кандидат не прошёл проверку — беру $SNI_DONOR."
else
  ok "SNI-донор: $SNI_DONOR"
fi

# Имя, по которому роутер узнаёт XHTTP: свой домен (self-steal) или SNI-донор.
if [[ "$USE_ROUTER" == "true" ]]; then
  if [[ "$SELF_STEAL" == "true" ]]; then XHTTP_SNI="$NODE_DOMAIN"; else XHTTP_SNI="$SNI_DONOR"; fi
fi

step "SNI-роутер на 443"
# ---------------------------------------------------------------------------
# HAProxy в режиме TCP: на 443 читает SNI из ClientHello (TLS не расшифровывает)
# и пересылает поток на loopback-порт нужного транспорта Xray. Всё остальное —
# имя ноды, неизвестные имена, подключения без SNI — уходит на сайт-заглушку (Caddy).
# ---------------------------------------------------------------------------
PEERS_FILE="$NODE_DIR/bridge-peers"
if [[ "$ENABLE_BRIDGE" == "true" ]]; then
  mkdir -p "$NODE_DIR"
  # Список входов: rw-bridge-peers add|del IP — правит файл и сразу применяет.
  cat > /usr/local/bin/rw-bridge-peers <<EOF
#!/usr/bin/env bash
# Каким входам каскада доступен мост: rw-bridge-peers [list | add IP... | del IP...]
set -u; F="$PEERS_FILE"; touch "\$F"
c="\${1:-list}"; [[ \$# -gt 0 ]] && shift
if [[ "\$c" == list ]]; then cat "\$F"; exit 0; fi
[[ "\$c" == add || "\$c" == del ]] || { echo "rw-bridge-peers [list | add IP... | del IP...]"; exit 1; }
python3 - "\$F" "\$c" "\$@" <<'PY' || exit 1
import ipaddress, sys
f, cmd, args = sys.argv[1], sys.argv[2], sys.argv[3:]
def norm(a):
    if ":" in a and "/" not in a: a += "/64"   # исходящий IPv6 входа может быть любым из его /64
    n = ipaddress.ip_network(a, strict=False)
    return str(n.network_address) if n.prefixlen == n.max_prefixlen else str(n)
cur = [l.strip() for l in open(f) if l.strip()]
try: new = [norm(a) for a in args]
except ValueError as e: sys.exit(f"Не IP-адрес: {e}")
cur = [x for x in cur if x not in new] + (new if cmd == "add" else [])
open(f, "w").write("".join(x + "\\n" for x in cur))
PY
[[ -x /usr/local/bin/rw-node-firewall.sh ]] && /usr/local/bin/rw-node-firewall.sh
if grep -q "\$F" /etc/haproxy/haproxy.cfg 2>/dev/null && systemctl is-active --quiet haproxy; then systemctl reload haproxy; fi
echo "Мост доступен: \$(paste -sd' ' "\$F")"
EOF
  chmod +x /usr/local/bin/rw-bridge-peers
  : > "$PEERS_FILE"
  # shellcheck disable=SC2086
  [[ -n "${BRIDGE_PEERS// /}" ]] && { /usr/local/bin/rw-bridge-peers add $BRIDGE_PEERS >/dev/null || warn "Не записал список входов — добавь позже: rw-bridge-peers add IP"; }
fi
if [[ "$USE_ROUTER" != "true" ]]; then
  log "Разводка по SNI не используется — транспорты на своих портах."
else
  apt_run "Ставлю HAProxy" apt-get install -y -q haproxy || die "Не смог поставить HAProxy"
  # 443 должен быть свободен: старый контейнер ноды остановлен выше, Caddy переехал на loopback.
  if ss -Htln 2>/dev/null | awk '{print $4}' | grep -qE '(^|[:\]])443$'; then
    systemctl stop haproxy >/dev/null 2>&1 || true
    if ss -Htln 2>/dev/null | awk '{print $4}' | grep -qE '(^|[:\]])443$'; then
      die "Порт 443 занят другим процессом (ss -tlnp | grep :443) — освободи его и запусти скрипт снова."
    fi
  fi
  HAP_ACL="\tuse_backend bk_xhttp if { req_ssl_sni -i $XHTTP_SNI }"
  HAP_BACKENDS="backend bk_xhttp\n\tserver xhttp 127.0.0.1:$PORT_RT_XHTTP\n"
  [[ "$CASCADE_ONLY" == "true" ]] && { HAP_ACL=""; HAP_BACKENDS=""; }   # клиентского XHTTP нет: свой домен — просто сайт
  if [[ -n "$GRPC_SNI" ]]; then
    HAP_ACL="$HAP_ACL\n\tuse_backend bk_grpc if { req_ssl_sni -i $GRPC_SNI }"
    HAP_BACKENDS="$HAP_BACKENDS\nbackend bk_grpc\n\tserver grpc 127.0.0.1:$PORT_RT_GRPC\n"
  fi
  if [[ -n "$BRIDGE_SNI" ]]; then
    _src=""; [[ "$BRIDGE_ANY" == "true" ]] || _src=" { src -f $PEERS_FILE }"   # не из списка — на заглушку
    HAP_ACL="$HAP_ACL\n\tuse_backend bk_bridge if { req_ssl_sni -i $BRIDGE_SNI }$_src"
    HAP_BACKENDS="$HAP_BACKENDS\nbackend bk_bridge\n\tserver bridge 127.0.0.1:$PORT_RT_BRIDGE\n"
  fi
  HAP_BIND6=""; [[ "$HAS_V6" == "true" ]] && HAP_BIND6="\tbind :::443 v6only"
  [[ -f /etc/haproxy/haproxy.cfg && ! -f /etc/haproxy/haproxy.cfg.orig ]] && cp -p /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.orig
  mkdir -p /etc/haproxy
  {
    printf '%s\n' "# Сгенерировано remnanode-deploy.sh: SNI-роутер на 443 (TCP, без расшифровки TLS)." \
      "global" "	maxconn 50000" "	user haproxy" "	group haproxy" "" \
      "defaults" "	mode tcp" "	timeout connect 10s" "	timeout client 2h" "	timeout server 2h" \
      "	timeout tunnel 2h" "	option clitcpka" "	option srvtcpka" "" \
      "frontend tls_443" "	bind 0.0.0.0:443"
    [[ -n "$HAP_BIND6" ]] && printf '%b\n' "$HAP_BIND6"
    printf '%s\n' "	tcp-request inspect-delay 5s" "	tcp-request content accept if { req_ssl_hello_type 1 }"
    printf '%b\n' "$HAP_ACL" "	default_backend bk_decoy" "" "$HAP_BACKENDS"
    printf '%s\n' "backend bk_decoy" "	server caddy 127.0.0.1:$PORT_SS_LOCAL"
  } > /etc/haproxy/haproxy.cfg
  haproxy -c -f /etc/haproxy/haproxy.cfg >> "$LOG_FILE" 2>&1 || die "Конфиг HAProxy не проходит проверку — см. $LOG_FILE"
  mkdir -p /etc/systemd/system/haproxy.service.d
  printf '[Service]\nRestart=always\nRestartSec=3\nLimitNOFILE=1048576\n' > /etc/systemd/system/haproxy.service.d/restart.conf
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable haproxy >/dev/null 2>&1 || true
  systemctl restart haproxy || die "HAProxy не запустился — journalctl -u haproxy -n 50"
  [[ "$CASCADE_ONLY" == "true" ]] && ok "HAProxy на 443: $BRIDGE_SNI → мост (только для входов); остальное → заглушка." \
    || ok "HAProxy на 443: $XHTTP_SNI → XHTTP${GRPC_SNI:+, $GRPC_SNI → gRPC}${BRIDGE_SNI:+, $BRIDGE_SNI → мост}; остальное → заглушка."
fi

# ---------------------------------------------------------------------------
# Cloudflare WARP: регистрация + проверка страны выхода
# ---------------------------------------------------------------------------
# Аккаунт WARP регистрируется напрямую через API Cloudflare (как делают
# wgcf/warp-reg), ключ WireGuard генерим openssl'ом. WARP подключается к
# ноде как wireguard-outbound Xray — отдельные сервисы/интерфейсы не нужны.
# Страну выхода проверяем временным Xray из образа ноды: socks -> WARP ->
# cloudflare.com/cdn-cgi/trace. Перебираем эндпоинты, пока страна не совпадёт.
WARP_FILE="$NODE_DIR/warp.json"
WARP_OUTBOUND_FILE=""
WARP_EXIT_INFO=""
mkdir -p "$NODE_DIR"

warp_register() {
  openssl genpkey -algorithm X25519 -out "$WORK_DIR/wg.key" 2>/dev/null || return 1
  local priv pub
  priv=$(openssl pkey -in "$WORK_DIR/wg.key" -outform DER | tail -c 32 | base64)
  pub=$(openssl pkey -in "$WORK_DIR/wg.key" -pubout -outform DER | tail -c 32 | base64)
  rm -f "$WORK_DIR/wg.key"
  WARP_PRIV="$priv" WARP_PUB="$pub" python3 - "$WARP_FILE" <<'WREGEOF'
import base64, datetime, json, os, sys, urllib.error, urllib.request
OUT = sys.argv[1]
APIS = ["https://api.cloudflareclient.com/v0a2158",
        "https://api.cloudflareclient.com/v0i1909051800"]
def call(url, method="GET", body=None, token=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Content-Type", "application/json; charset=UTF-8")
    req.add_header("User-Agent", "okhttp/3.12.1")
    req.add_header("CF-Client-Version", "a-6.10-2158")
    if token: req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode())
def unwrap(d): return d.get("result", d) if isinstance(d, dict) else d
tos = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
body = {"key": os.environ["WARP_PUB"], "install_id": "", "fcm_token": "", "tos": tos,
        "model": "PC", "type": "Android", "locale": "en_US"}
last = ""
import time
def reg_post(api):
    # Cloudflare периодически отдаёт 5xx на регистрацию — до 3 попыток.
    for i in range(3):
        try:
            return unwrap(call(api + "/reg", "POST", body))
        except urllib.error.HTTPError as e:
            if e.code < 500 or i == 2: raise
            time.sleep(3)
for api in APIS:
    try:
        reg = reg_post(api)
        rid, tok = reg["id"], reg["token"]
        try: call(f"{api}/reg/{rid}", "PATCH", {"warp_enabled": True}, tok)
        except Exception: pass
        cfg = reg.get("config") or unwrap(call(f"{api}/reg/{rid}", "GET", None, tok)).get("config")
        peer = cfg["peers"][0]; addr = cfg["interface"]["addresses"]
        cid = cfg.get("client_id") or ""
        reserved = list(base64.b64decode(cid))[:3] if cid else [0, 0, 0]
        out = {"id": rid, "token": tok, "api": api, "privateKey": os.environ["WARP_PRIV"],
               "peerPublicKey": peer["public_key"], "v4": addr["v4"], "v6": addr["v6"],
               "reserved": reserved}
        old = os.umask(0o077)
        json.dump(out, open(OUT, "w")); os.umask(old)
        sys.exit(0)
    except urllib.error.HTTPError as e:
        last = f"{api}: HTTP {e.code} {e.read().decode(errors='replace')[:200]}"
    except Exception as e:
        last = f"{api}: {e}"
print(last, file=sys.stderr); sys.exit(1)
WREGEOF
}

# Применяет WARP+ ключ к уже зарегистрированному устройству (ключи и
# reserved не меняются, перерегистрация не нужна). Печатает тип аккаунта.
warp_apply_license() {
  WARP_LICENSE="$1" python3 - "$WARP_FILE" <<'WLICEOF'
import json, os, sys, urllib.error, urllib.request
w = json.load(open(sys.argv[1]))
def call(url, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Content-Type", "application/json; charset=UTF-8")
    req.add_header("User-Agent", "okhttp/3.12.1")
    req.add_header("CF-Client-Version", "a-6.10-2158")
    req.add_header("Authorization", "Bearer " + w["token"])
    with urllib.request.urlopen(req, timeout=20) as r:
        d = json.loads(r.read().decode()); return d.get("result", d)
base = f'{w["api"]}/reg/{w["id"]}/account'
try:
    call(base, "PUT", {"license": os.environ["WARP_LICENSE"]})
except urllib.error.HTTPError as e:
    if e.code in (404, 405):
        call(base, "PATCH", {"license": os.environ["WARP_LICENSE"]})
    else:
        print(f"HTTP {e.code}: {e.read().decode(errors='replace')[:200]}", file=sys.stderr); sys.exit(1)
acc = call(base)
print(acc.get("account_type") or ("plus" if acc.get("warp_plus") else "free"))
WLICEOF
}

# $1 endpoint, $2 файл для outbound-JSON (тег "warp")
warp_outbound() {
  python3 - "$WARP_FILE" "$1" > "$2" <<'WOBEOF'
import json, sys
w = json.load(open(sys.argv[1]))
print(json.dumps({
    "tag": "warp", "protocol": "wireguard",
    "settings": {
        "secretKey": w["privateKey"],
        "address": [w["v4"] + "/32", w["v6"] + "/128"],
        "peers": [{"publicKey": w["peerPublicKey"],
                   "allowedIPs": ["0.0.0.0/0", "::/0"],
                   "endpoint": sys.argv[2]}],
        "reserved": w["reserved"], "mtu": 1280,
        # Userspace-стек: без него Xray в контейнере пытается писать rp_filter
        # в read-only /proc/sys и падает целиком — нода ложится.
        "noKernelTun": True,
        "domainStrategy": "ForceIPv4v6"}}))
WOBEOF
}

# $1 endpoint -> печатает "LOC IP" или ничего, если WARP не поднялся
warp_probe() {
  local ep="$1" port=$(( 30000 + RANDOM % 20000 )) tr
  warp_outbound "$ep" "$WORK_DIR/warp-ob.json" || return 0
  python3 - "$WORK_DIR/warp-ob.json" "$port" > "$WORK_DIR/warp-test.json" <<'WTEOF'
import json, sys
print(json.dumps({"log": {"loglevel": "warning"},
    "inbounds": [{"listen": "127.0.0.1", "port": int(sys.argv[2]), "protocol": "socks",
                  "settings": {"udp": True}}],
    "outbounds": [json.load(open(sys.argv[1]))]}))
WTEOF
  docker rm -f rw-warp-test >/dev/null 2>&1 || true
  docker run -d --rm --name rw-warp-test --network host \
    -v "$WORK_DIR/warp-test.json:/warp-test.json:ro" \
    --entrypoint /usr/local/bin/xray "$NODE_IMAGE" run -c /warp-test.json >/dev/null 2>&1 || return 0
  sleep 3
  tr=$(curl -s --max-time 12 --socks5-hostname "127.0.0.1:$port" https://www.cloudflare.com/cdn-cgi/trace || true)
  docker rm -f rw-warp-test >/dev/null 2>&1 || true
  grep -qE '^warp=(on|plus)' <<<"$tr" || return 0
  echo "$(grep '^loc=' <<<"$tr" | cut -d= -f2) $(grep '^ip=' <<<"$tr" | cut -d= -f2)"
}

warp_license_maybe() {
  [[ -n "$WARP_LICENSE" ]] || return 0
  local _acct
  if _acct=$(warp_apply_license "$WARP_LICENSE"); then
    case "$_acct" in
      unlimited|plus) ok "WARP+ активирован (тип аккаунта: $_acct)." ;;
      *) warn "Ключ принят, но аккаунт остался '$_acct' — лимит устройств исчерпан или ключ не подходит. Работаю на бесплатном WARP." ;;
    esac
  else
    warn "Не удалось применить WARP+ ключ — работаю на бесплатном WARP."
  fi
  return 0
}

step "Cloudflare WARP"
[[ "$WARP_MODE" == "off" ]] && log "WARP выключен — пропускаю."
if [[ "$WARP_MODE" != "off" ]]; then
  log "Настраиваю Cloudflare WARP (режим: $WARP_MODE)..."
  if [[ -s "$WARP_FILE" ]]; then
    log "Нашёл сохранённый WARP-аккаунт ($WARP_FILE) — использую его."
  elif warp_register; then
    ok "WARP-аккаунт зарегистрирован."
  else
    warn "Не удалось зарегистрировать WARP — продолжаю без него."
    WARP_MODE="off"
  fi
  if [[ "$WARP_MODE" != "off" ]]; then warp_license_maybe; fi
fi

if [[ "$WARP_MODE" != "off" ]]; then
  # Страна сервера глазами Cloudflare (без WARP) и ожидаемая страна.
  SERVER_LOC=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace | grep '^loc=' | cut -d= -f2 || true)
  WANT_LOC="${COUNTRY_CODE:-$SERVER_LOC}"
  log "Страна сервера: ${SERVER_LOC:-?}; нужна страна WARP-выхода: ${WANT_LOC:-любая}"
  # Только IP: доменный эндпоинт Xray резолвит своим DNS, а тот при правиле
  # «весь трафик -> warp» сам идёт в WARP — туннель не может подняться.
  WARP_ENDPOINTS=("162.159.192.1:2408" "162.159.193.1:2408"
                  "162.159.195.1:2408" "188.114.96.1:2408" "188.114.97.1:2408"
                  "188.114.98.1:2408" "188.114.99.1:2408")
  WARP_ENDPOINTS+=("162.159.204.1:2408")
  # Проверяет все эндпоинты; WARP_EP — первый с нужной страной,
  # WARP_FALLBACK_* — первый рабочий (любая страна).
  warp_scan() {
    local ep res loc wip
    WARP_EP=""; WARP_EXIT_INFO=""; WARP_FALLBACK_EP=""; WARP_FALLBACK_INFO=""
    for ep in "${WARP_ENDPOINTS[@]}"; do
      res=$(warp_probe "$ep")
      if [[ -z "$res" ]]; then
        log "  $ep — WARP не поднялся"; continue
      fi
      loc="${res%% *}"; wip="${res#* }"
      log "  $ep — выход $loc ($wip)"
      if [[ -z "$WARP_FALLBACK_EP" ]]; then WARP_FALLBACK_EP="$ep"; WARP_FALLBACK_INFO="$res"; fi
      if [[ -z "$WANT_LOC" || "$loc" == "$WANT_LOC" ]]; then
        WARP_EP="$ep"; WARP_EXIT_INFO="$res"; return 0
      fi
    done
    return 0
  }
  warp_scan
  while [[ -z "$WARP_EP" ]]; do
    if [[ -n "$WARP_FALLBACK_EP" ]]; then
      warn "Ни один эндпоинт не дал выход в $WANT_LOC (лучшее: ${WARP_FALLBACK_INFO%% *})."
    else
      warn "WARP не поднялся ни на одном эндпоинте."
    fi
    echo "  Страну выбирает Cloudflare по маршруту от сервера — повтор или новый"
    echo "  аккаунт иногда дают другой выход."
    echo "    1) проверить эндпоинты ещё раз"
    echo "    2) зарегистрировать НОВЫЙ WARP-аккаунт и проверить заново"
    [[ -n "$WARP_FALLBACK_EP" ]] && echo "    3) включить WARP как есть — выход ${WARP_FALLBACK_INFO%% *} (${WARP_FALLBACK_INFO#* })"
    echo "    0) продолжить без WARP"
    flush_input
    { rw_ask _wa WARP_RETRY || read -rp "${Q}Выбор [1/2/3/0, Enter — 1]: " _wa; }
    _wa=$(printf '%s' "$_wa" | tr -dc '0-9')
    case "${_wa:-1}" in
      1) log "Проверяю эндпоинты заново..."; warp_scan ;;
      2)
        log "Регистрирую новый WARP-аккаунт..."
        mv -f "$WARP_FILE" "$WARP_FILE.old" 2>/dev/null || true
        if warp_register; then
          ok "Новый WARP-аккаунт зарегистрирован."; rm -f "$WARP_FILE.old"
          warp_license_maybe
          warp_scan
        else
          warn "Не удалось зарегистрировать новый аккаунт — оставляю прежний."
          mv -f "$WARP_FILE.old" "$WARP_FILE" 2>/dev/null || true
        fi
        ;;
      3)
        if [[ -n "$WARP_FALLBACK_EP" ]]; then
          WARP_EP="$WARP_FALLBACK_EP"; WARP_EXIT_INFO="$WARP_FALLBACK_INFO"
        else
          warn "Рабочего эндпоинта нет — выбери 1, 2 или 0."
        fi
        ;;
      0) break ;;
      *) warn "Не понял выбор." ;;
    esac
  done
  if [[ -n "$WARP_EP" ]]; then
    WARP_OUTBOUND_FILE="$WORK_DIR/warp-outbound.json"
    warp_outbound "$WARP_EP" "$WARP_OUTBOUND_FILE"
    log "WARP: эндпоинт $WARP_EP, выход ${WARP_EXIT_INFO%% *} (${WARP_EXIT_INFO#* })."
  else
    warn "WARP не подключается или страна не подходит — продолжаю без WARP."
    warn "Проверь, что исходящий UDP на порт 2408 не режется хостером."
    WARP_MODE="off"
  fi
fi
if [[ "$EXIT_MODE" == "warp" && "$WARP_MODE" == "off" ]]; then
  warn "WARP не поднялся — трафик выходит с адреса подключения ($PUBLIC_IP). Прямые хосты этой ноды"
  warn "долго не проживут: позже включи WARP (warp-rotate.sh, warp-domains.sh all) или второй IP (exit-ip.sh)."
  EXIT_MODE="same"
fi

# ---------------------------------------------------------------------------
# Xray НЕ подменяем. Образ node:latest уже несёт совместимый xray, а нода
# отдаёт ему конфиг через свой внутренний механизм (@rwint.../internal/
# get-config). Подмонтированный сторонний бинарник этот механизм не понимает
# и падает (exitcode 23, "failed to load config @rwint..."). Дока Remnawave
# прямо не советует монтировать своё в xray. Нужна особая версия — ставь
# официальным способом:
#   bash <(curl -fsSL https://raw.githubusercontent.com/remnawave/scripts/main/scripts/install-latest-xray.sh)
mkdir -p "$NODE_DIR"

step "Панель: профиль, нода, хосты"
# ---------------------------------------------------------------------------
# Провижининг в панели: профиль (6 инбаундов) + СОЗДАНИЕ ноды + хосты + сквады
# ---------------------------------------------------------------------------
cat > "$WORK_DIR/deploy.py" <<'DEPLOYEOF'
#!/usr/bin/env python3
"""Создаёт профиль, САМУ НОДУ (через API, забирает SECRET_KEY), хосты,
добавляет инбаунды в сквады. Печатает SECRET_KEY и UUID для bash. by qellyka"""
import json, os, re, sys, urllib.error, urllib.request

PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOKEN = os.environ["RW_API_TOKEN"]

_TTY = sys.stderr.isatty() and not os.environ.get("NO_COLOR")
def _c(code, t): return f"\033[{code}m{t}\033[0m" if _TTY else t
def elog(m):
    t = str(m)
    mm = re.match(r"\[(\d+/\d+|\d+b)\]\s*(.*)", t)
    if mm:
        print("  " + _c("38;5;80", "›") + " " + mm.group(2), file=sys.stderr)
    elif "[ERROR]" in t:
        print("  " + _c("38;5;203", "✗ " + t.replace("[ERROR]", "").strip()), file=sys.stderr)
    elif "[WARN]" in t:
        print("    " + _c("38;5;221", "⚠ " + t.replace("[WARN]", "").strip()), file=sys.stderr)
    else:
        print("    " + _c("2", "· " + t.strip()), file=sys.stderr)
def die(m): elog(f"[ERROR] {m}"); sys.exit(1)

def api(method, path, body=None, fatal=True):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(PANEL + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + TOKEN)
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        t = e.read().decode(errors="replace")[:400]
        if fatal: die(f"{method} {path} -> HTTP {e.code}: {t}")
        return {"__error__": f"HTTP {e.code}: {t}"}
    except Exception as e:
        if fatal: die(f"{method} {path} -> {e}")
        return {"__error__": str(e)}

NODE_NAME = os.environ["RW_NODE_NAME"]
NODE_DOMAIN = os.environ["RW_NODE_DOMAIN"]
NODE_ADDRESS = os.environ.get("RW_NODE_ADDRESS") or NODE_DOMAIN
NODE_PORT = int(os.environ["RW_NODE_PORT"])
HOST_PREFIX = os.environ.get("RW_HOST_PREFIX", "").strip()
ENABLE_CDN = os.environ.get("RW_ENABLE_CDN") == "true"
ENABLE_BRIDGE = os.environ.get("RW_ENABLE_BRIDGE") == "true"
CASCADE_ONLY = os.environ.get("RW_CASCADE_ONLY") == "true"   # на ноде активен только мост, хостов нет
CDN_PUBLIC = os.environ.get("RW_CDN_PUBLIC_DOMAIN", "")
CDN_PATH = os.environ.get("RW_CDN_PATH", "/uploadfiles/")
P_GRPC = int(os.environ["RW_PORT_REALITY_GRPC"])
P_XHTTP = int(os.environ["RW_PORT_REALITY_XHTTP"]); P_HY2 = int(os.environ["RW_PORT_HY2"])
P_CDN = int(os.environ["RW_PORT_CDN_LOCAL"]); P_BRIDGE = int(os.environ["RW_PORT_BRIDGE"])
SNI = os.environ.get("RW_SNI_DONOR", "www.google.com")
SELF_STEAL = os.environ.get("RW_SELF_STEAL") == "true"
ENABLE_GRPC = os.environ.get("RW_ENABLE_GRPC", "true") == "true"
HY2_OBFS = os.environ.get("RW_HY2_OBFS", "")
# Разводка по SNI: транспорты слушают loopback, наружу 443 держит HAProxy.
FRAG = os.environ.get("RW_FRAG") == "true"
# Фрагментация ClientHello: TCP-слайс первой записи (packets 1-1), 4 куска за ~20 мс.
# НЕ "tlshello": он режет на отдельные TLS-записи, и SNI-роутер (HAProxy/nginx) не
# может достать SNI — проверено на HAProxy 2.8: соединение уходит на заглушку.
FRAG_MASK = {"tcp": [{"type": "fragment", "settings": {
    "packets": "1-1", "lengths": ["3-5", "6-8", "10-20"], "delays": ["5-10"], "maxSplit": "3-6"}}]}
ROUTER = os.environ.get("RW_ROUTER") == "true"
XHTTP_NAME = (os.environ.get("RW_XHTTP_SNI") or SNI) if ROUTER else SNI
GRPC_NAME = os.environ.get("RW_GRPC_SNI", "")       # пусто = gRPC на своём порту
BRIDGE_NAME = os.environ.get("RW_BRIDGE_SNI", "")   # пусто = мост на своём порту
P_RT_XHTTP = int(os.environ.get("RW_PORT_RT_XHTTP", "10443"))
P_RT_GRPC = int(os.environ.get("RW_PORT_RT_GRPC", "10444"))
P_RT_BRIDGE = int(os.environ.get("RW_PORT_RT_BRIDGE", "10445"))
# self-steal: неавторизованные подключения Reality отдаёт СВОЕМУ Caddy (сайт с
# настоящим LE-сертификатом домена). Без PROXY protocol: IP посетителей заглушки
# нам не нужен, а лишнее звено — лишний шанс сломать handshake Reality.
R_DEST = f"127.0.0.1:{os.environ.get('RW_PORT_SS_LOCAL', '9443')}" if SELF_STEAL else f"{SNI}:443"
R_XVER = 0
SUFFIX = os.environ["RW_TAG_SUFFIX"]
LISTEN6 = "::" if os.environ.get("RW_HAS_V6") == "true" else "0.0.0.0"
COUNTRY = (os.environ.get("RW_COUNTRY_CODE") or "XX").upper()

def remark(n): return f"{HOST_PREFIX} {n}" if HOST_PREFIX else n

PROFILE_UUID = None
def rollback_and_die(msg):
    # Нода не создалась — убираем свежий профиль, чтобы не копились сироты.
    if PROFILE_UUID:
        r = api("DELETE", f"/api/config-profiles/{PROFILE_UUID}", fatal=False)
        if "__error__" in r:
            elog(f"  [WARN] не смог удалить профиль {PROFILE_UUID}: {r['__error__']}")
        else:
            elog(f"  Откатил: профиль {PROFILE_UUID} удалён.")
    die(msg)

elog("[1/7] Проверяю токен...")
r = api("GET", "/api/hosts", fatal=False)
if "__error__" in r:
    die(f"Токен не работает для /api/*: {r['__error__']}\n"
        "Если 403 'must create own API-token' — токен нулевого скоупа; пересоздай в UI.")
elog("      OK.")

# Ключи Reality: правильный эндпоинт возвращает МАССИВ из 30 пар. Берём 3.
def get_reality_keys(n):
    r = api("GET", "/api/system/tools/x25519/generate", fatal=False)
    if "__error__" not in r:
        b = r.get("response", r)
        kps = b.get("keypairs") if isinstance(b, dict) else None
        if kps and len(kps) >= n:
            return [kp["privateKey"] for kp in kps[:n]]
    # fallback: старые пути (одиночный ключ)
    for path in ("/api/system/x25519-key-pair", "/api/keygen/pub-key"):
        rr = api("GET", path, fatal=False)
        if "__error__" in rr: continue
        b = rr.get("response", rr)
        if isinstance(b, dict):
            priv = b.get("privateKey") or b.get("private_key")
            if priv: return [priv] * n
    die("Не смог получить ключи Reality (/api/system/tools/x25519/generate не ответил).")

elog("[2/7] Получаю ключи Reality...")
# Reality нужен для gRPC и XHTTP (по 1 ключу). TCP+Vision убран — не работает.
_rkeys = get_reality_keys(3)
grpc_key = _rkeys[0]
xhttp_key = _rkeys[1]
bridge_key = _rkeys[2]
grpc_sid = os.environ["RW_SID_GRPC"]; xhttp_sid = os.environ["RW_SID_XHTTP"]
xhttp_path = os.environ["RW_XHTTP_PATH"]

T_GRPC, T_XHTTP = f"reality-grpc-{SUFFIX}", f"reality-xhttp-{SUFFIX}"
T_HY2, T_CDN, T_BRIDGE = f"hysteria2-{SUFFIX}", f"cdn-xhttp-{SUFFIX}", f"bridge-in-{SUFFIX}"

# XHTTP через Yandex CDN — ОДИН набор и для инбаунда, и для хоста (иначе 400).
# С 29.09.2026 Yandex CDN режет POST/PUT/PATCH/DELETE (405) и тело у GET (413),
# а узлы CDN у части операторов тело GET молча выбрасывают — туннель висит без
# ошибок. Поэтому аплинк — GET-запросами с данными в ЗАГОЛОВКЕ (uplinkDataKey),
# кусками по 4 КБ: лимит заголовка на CDN 8–16 КБ, base64 раздувает данные.
CDN_XHTTP = {
    "mode": "packet-up",
    "xPaddingKey": "_dc", "xPaddingHeader": "X-Cache", "xPaddingMethod": "tokenish",
    "xPaddingObfsMode": True, "xPaddingPlacement": "queryInHeader",
    "uplinkHTTPMethod": "GET",
    "uplinkDataPlacement": "header", "uplinkDataKey": "data",
    "scMaxEachPostBytes": 4096, "scMaxConcurrentPosts": 1, "scMinPostsIntervalMs": 30,
}
SNIFF = {"enabled": True, "destOverride": ["http", "tls", "quic"]}

MIN_CLIENT_VER = os.environ.get("RW_MIN_CLIENT_VER", "")

def reality(key, sid, name=None):
    # minClientVer — только если задан явно (MIN_CLIENT_VER): Xray сам предупреждает,
    # что его использование повышает вероятность блокировки.
    r = {"dest": R_DEST, "show": False, "xver": R_XVER,
         "shortIds": [sid], "privateKey": key, "serverNames": [name or SNI]}
    if MIN_CLIENT_VER:
        r["minClientVer"] = MIN_CLIENT_VER
    return r

# Рабочий набор (проверено вживую на клиенте Happ): gRPC, Hysteria2,
# Reality-XHTTP, + CDN-XHTTP через Yandex. Reality-TCP+Vision убран целиком —
# не поднимается ни в одном клиенте.
inbounds = []
if ENABLE_GRPC:
    # gRPC + Reality (устаревший транспорт; по умолчанию не ставим при self-steal)
    inbounds.append(
        {"tag": T_GRPC, "port": (P_RT_GRPC if GRPC_NAME else P_GRPC),
         "listen": ("127.0.0.1" if GRPC_NAME else LISTEN6), "protocol": "vless",
         "settings": {"clients": [], "decryption": "none"},
         "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]},
         "streamSettings": {"network": "grpc", "security": "reality",
                            "grpcSettings": {"serviceName": "grpc"},
                            "realitySettings": reality(grpc_key, grpc_sid, GRPC_NAME or SNI)}})
inbounds += [
    # Hysteria2 — из покупного (серт файлом, alpn h3); нужен UDP-порт открыт
    {"tag": T_HY2, "port": P_HY2, "listen": LISTEN6, "protocol": "hysteria",
     "settings": {"clients": [], "version": 2}, "sniffing": SNIFF,
     "streamSettings": {"network": "hysteria", "security": "tls",
                        "tlsSettings": {"alpn": ["h3"],
                            "certificates": [{"certificateFile": os.environ["RW_CERT_FILE"],
                                              "keyFile": os.environ["RW_KEY_FILE"]}]}}},
    # Reality + XHTTP (прямой) — работает на свежих клиентах (Happ и т.п.)
    {"tag": T_XHTTP, "port": (P_RT_XHTTP if ROUTER else P_XHTTP),
     "listen": ("127.0.0.1" if ROUTER else "0.0.0.0"), "protocol": "vless",
     "settings": {"clients": [], "decryption": "none"}, "sniffing": SNIFF,
     "streamSettings": {"network": "xhttp", "security": "reality",
                        "realitySettings": reality(xhttp_key, xhttp_sid, XHTTP_NAME),
                        "xhttpSettings": {"path": xhttp_path, "mode": "auto", "xPaddingBytes": "100-1000"}}},
]
# Salamander для Hysteria2. Пароль лежит ТОЛЬКО в инбаунде: Remnawave сам берёт
# streamSettings.finalmask инбаунда и отдаёт клиентам (ссылка obfs=salamander&obfs-password=…
# и finalmask в Xray JSON) — отдельно в хосте его прописывать не нужно.
if HY2_OBFS:
    for _ib in inbounds:
        if _ib["tag"] == T_HY2:
            _ib["streamSettings"]["finalmask"] = {
                "udp": [{"type": "salamander", "settings": {"password": HY2_OBFS}}]}
# CDN-XHTTP через Yandex — из покупного (главный инбаунд под обход DPI)
if ENABLE_CDN:
    inbounds.append(
        {"tag": T_CDN, "port": P_CDN, "listen": "127.0.0.1", "protocol": "vless",
         "settings": {"clients": [], "decryption": "none"},
         "sniffing": {"enabled": True, "routeOnly": False, "destOverride": ["http", "tls", "quic"]},
         "streamSettings": {"network": "xhttp", "security": "none",
             "xhttpSettings": dict(CDN_XHTTP, path=CDN_PATH)}})
if ENABLE_BRIDGE:
    # Мост для каскада: VLESS + Reality + XHTTP. Голый VLESS/TCP (как было)
    # или SS через границу ТСПУ распознаёт сразу; Reality выглядит как TLS.
    # minClientVer не ставим — клиент тут наш же Xray на входной ноде.
    br = {"dest": R_DEST, "show": False, "xver": R_XVER,
          "shortIds": [os.environ["RW_SID_BRIDGE"]], "privateKey": bridge_key,
          "serverNames": [BRIDGE_NAME or SNI]}
    inbounds.append(
        {"tag": T_BRIDGE, "port": (P_RT_BRIDGE if BRIDGE_NAME else P_BRIDGE),
         "listen": ("127.0.0.1" if BRIDGE_NAME else LISTEN6), "protocol": "vless",
         "settings": {"clients": [], "decryption": "none"},
         "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]},
         "streamSettings": {"network": "xhttp", "security": "reality", "realitySettings": br,
             "xhttpSettings": {"path": os.environ["RW_BRIDGE_PATH"], "mode": "auto"}}})

safe = re.sub(r"[^A-Za-z0-9_\s-]", "-", NODE_DOMAIN)
rnd = (SUFFIX.split("-")[-1] or os.urandom(3).hex())[:6]
# Уникальное имя (домен + рандом) — чтобы повторный прогон не ловил 409.
PROFILE_NAME = (f"node-{safe}"[:23].rstrip("-")) + "-" + rnd

_direct = {"tag": "direct", "protocol": "freedom"}
if os.environ.get("RW_DIRECT_V4") == "true": _direct["settings"] = {"domainStrategy": "UseIPv4"}
# второй IPv4: клиенты подключаются к основному адресу, а сайты видят этот
if os.environ.get("RW_OUT_IP"): _direct["sendThrough"] = os.environ["RW_OUT_IP"]
profile_outbounds = [_direct, {"tag": "block", "protocol": "blackhole"}]
profile_rules = [
    {"type": "field", "inboundTag": ["dns-internal"], "outboundTag": "direct"},
    # Клиенты НЕ должны ходить в локальную сеть/метадату сервера (169.254.169.254 и т.п.)
    {"ip": ["geoip:private"], "type": "field", "outboundTag": "block"},
    {"type": "field", "protocol": ["bittorrent"], "outboundTag": "block"}]

EXIT_FILE = os.environ.get("RW_EXIT_FILE", "")
if EXIT_FILE and os.path.exists(EXIT_FILE):
    ex = json.load(open(EXIT_FILE))
    profile_outbounds.append({
        "tag": "to-exit", "protocol": "vless",
        # Плоский формат: в Xray 26.12.22 «settings.vnext» удалён — профиль с ним не запустится.
        # Плоский понимает и 26.11.x, так что он безопасен и для ещё не обновлённых нод.
        "settings": {"address": (os.environ.get("RW_EXIT_ADDR") or ex["address"]), "port": int(ex["port"]),
                     "id": ex["uuid"], "encryption": "none"},
        "streamSettings": {"network": "xhttp", "security": "reality",
            "realitySettings": {"serverName": ex["sni"], "publicKey": ex["publicKey"],
                                "shortId": ex["shortId"], "fingerprint": "firefox"},
            # мост вход→выход — тоже под «правилом числа соединений»: не больше 2–3
            "xhttpSettings": {"path": ex["path"], "mode": "auto",
                              "extra": {"xmux": {"maxConnections": "2-3", "cMaxReuseTimes": 0,
                                                 "hMaxRequestTimes": "600-900", "hMaxReusableSecs": "1800-3000"}}},
            **({"finalmask": FRAG_MASK} if FRAG else {})}})
    # RU — напрямую с входа (российский IP), если включено; остальное — в выход.
    if os.environ.get("RW_ENTRY_RU_DIRECT") == "true":
      profile_rules += [
        {"type": "field", "domain": (["geosite:category-ru"] if os.environ.get("RW_GEO_CATRU", "true") == "true" else []) + ["domain:ru", "domain:su",
                                     "domain:xn--p1ai", "domain:yandex.com", "domain:yandex.net",
                                     "domain:yastatic.net", "domain:vk.com", "domain:userapi.com",
                                     "domain:mycdn.me", "domain:vkuser.net"],
         "outboundTag": "direct"},
        {"type": "field", "ip": ["geoip:ru"], "outboundTag": "direct"}]
    extra = [d for d in os.environ.get("RW_ENTRY_EXTRA_DIRECT", "").split(",") if d]
    if extra:
        # Выбранные сервисы (YouTube и т.п.) — тоже с IP входа.
        profile_rules.append({"type": "field", "domain": [d if ":" in d else f"domain:{d}" for d in extra],
                              "outboundTag": "direct"})
        elog(f"  Напрямую с входа также: {', '.join(extra)}")
    profile_rules.append({"type": "field", "network": "tcp,udp", "outboundTag": "to-exit"})
    rd = "RU напрямую, остальное" if os.environ.get("RW_ENTRY_RU_DIRECT") == "true" else "весь трафик"
    _ea = os.environ.get("RW_EXIT_ADDR") or ex["address"]
    elog(f"  Каскад: {rd} -> {ex['node']} ({('[' + _ea + ']') if ':' in _ea else _ea}:{ex['port']})")

WARP_MODE = os.environ.get("RW_WARP_MODE", "off")
WARP_OUT = os.environ.get("RW_WARP_OUTBOUND", "")
if WARP_MODE != "off" and WARP_OUT and os.path.exists(WARP_OUT):
    profile_outbounds.append(json.load(open(WARP_OUT)))
    if WARP_MODE == "all":
        profile_rules.append({"type": "field", "network": "tcp,udp", "outboundTag": "warp"})
        elog("  WARP: весь трафик клиентов уходит через Cloudflare.")
    else:
        doms = [d for d in os.environ.get("RW_WARP_DOMAINS", "").split(",") if d]
        profile_rules.append({"type": "field", "domain": [f"domain:{d}" for d in doms],
                              "outboundTag": "warp"})
        elog(f"  WARP: через Cloudflare идут {len(doms)} доменов, остальное напрямую.")

profile_config = {
    "log": {"loglevel": "warning"},
    # tag: свои DNS-запросы Xray помечаем и выпускаем напрямую (правило ниже),
    # чтобы они не уходили в WARP/каскад и не зацикливались.
    "dns": {"tag": "dns-internal", "servers": [{"address": "8.8.8.8", "skipFallback": False}],
            "queryStrategy": "UseIPv4"},
    "inbounds": inbounds,
    "outbounds": profile_outbounds,
    # Резолв каждого домена ради geoip нужен только входу с geoip:ru;
    # на обычной ноде это лишний DNS-запрос на каждое соединение.
    # IPOnDemand, не IPIfNonMatch: при IPIfNonMatch финальное правило «всё в выход»
    # совпадает раньше, чем ядро резолвит имя, и geoip:ru для доменов не срабатывает.
    "routing": {"domainStrategy": "IPOnDemand" if os.environ.get("RW_ENTRY_RU_DIRECT") == "true" and EXIT_FILE else "AsIs",
                "rules": profile_rules},
}

elog(f"[3/7] Создаю Config Profile '{PROFILE_NAME}' ({len(inbounds)} инбаундов)...")
prof = None
for attempt in range(4):
    r = api("POST", "/api/config-profiles", {"name": PROFILE_NAME, "config": profile_config}, fatal=False)
    if "__error__" not in r:
        prof = r["response"]; break
    if "409" in r["__error__"] or "already exists" in r["__error__"]:
        PROFILE_NAME = (f"node-{safe}"[:19].rstrip("-")) + "-" + os.urandom(3).hex()
        elog(f"      имя занято, пробую '{PROFILE_NAME}'...")
        continue
    die(f"POST /api/config-profiles -> {r['__error__']}")
if prof is None:
    die("Не смог создать Config Profile (имя постоянно занято).")
PROFILE_UUID = prof["uuid"]
tag_uuid = {ib["tag"]: ib["uuid"] for ib in prof["inbounds"]}
elog(f"      Профиль: {PROFILE_UUID}")

active_tags = ([T_GRPC] if ENABLE_GRPC else []) + [T_XHTTP, T_HY2]
if ENABLE_CDN: active_tags.append(T_CDN)
if ENABLE_BRIDGE: active_tags.append(T_BRIDGE)
if CASCADE_ONLY: active_tags = [T_BRIDGE]
active_uuids = [tag_uuid[t] for t in active_tags]
# В пользовательские сквады мост НЕ добавляем: иначе UUID всех клиентов
# попадут в bridge-inbound. К мосту имеет доступ только сервисный юзер.
squad_uuids = [tag_uuid[t] for t in active_tags if t != T_BRIDGE]

elog("[4/7] Создаю НОДУ в панели...")
# Поля сверены с CreateNodeRequestDto (required: name, address, configProfile).
node_body = {
    "name": NODE_NAME,
    "address": NODE_ADDRESS,
    "port": NODE_PORT,
    "countryCode": COUNTRY if len(COUNTRY) == 2 else "XX",
    "isTrafficTrackingActive": False,
    "trafficLimitBytes": 0,
    "trafficResetDay": 1,
    "notifyPercent": 0,
    "consumptionMultiplier": 1.0,
    "configProfile": {"activeConfigProfileUuid": PROFILE_UUID, "activeInbounds": active_uuids},
}
node = None
_orig_name = NODE_NAME
for attempt in range(3):
    node_body["name"] = NODE_NAME
    r = api("POST", "/api/nodes", node_body, fatal=False)
    if "__error__" not in r:
        node = r["response"]; break
    err = r["__error__"]
    low = err.lower()
    if ("409" in err or "already exists" in low) and ("name" in low and "address" not in low):
        NODE_NAME = f"{_orig_name}-{os.urandom(2).hex()}"
        elog(f"      имя ноды занято, пробую '{NODE_NAME}'...")
        continue
    if "409" in err or "already exists" in low:
        rollback_and_die("Нода с таким адресом уже есть в панели (возможно, твоя рабочая/покупная нода "
            f"на {NODE_ADDRESS}). Скрипт НЕ трогает её, чтобы не сломать. Удали тестовую "
            "ноду в панели или ставь на другой сервер/адрес. Ответ: " + err)
    rollback_and_die(f"Создание ноды не прошло: {err}")
if node is None:
    rollback_and_die("Не смог создать ноду (имя постоянно занято).")
NODE_UUID = node.get("uuid") or node.get("nodeUuid")
if not NODE_UUID:
    die(f"Нода создана, но не вернулся uuid: {json.dumps(node)[:300]}")

# SECRET_KEY ноды — это НЕ секрет конкретной ноды, а общий для всей панели
# публичный ключ (SSL_CERT) из GET /api/keygen. Один на все ноды панели.
def get_node_secret():
    for path in ("/api/keygen", "/api/system/keygen", "/api/keygen/pub-key"):
        r = api("GET", path, fatal=False)
        if "__error__" in r: continue
        b = r.get("response", r)
        if isinstance(b, dict):
            for k in ("pubKey", "sslCert", "caCert", "cert", "certificate", "publicKey", "key"):
                v = b.get(k)
                if isinstance(v, str) and len(v) >= 24:
                    return v
            # иначе — первая длинная строка в ответе
            for v in b.values():
                if isinstance(v, str) and len(v) >= 40:
                    return v
        elif isinstance(b, str) and len(b) >= 40:
            return b
    return None

SECRET_KEY = get_node_secret()

# Привязка профиля, если ноду создавали без него (fallback-ветка выше).
cur_profile = (node.get("configProfile") or {}).get("activeConfigProfileUuid")
if cur_profile != PROFILE_UUID:
    nb = {"uuid": NODE_UUID, "configProfile": {"activeConfigProfileUuid": PROFILE_UUID,
          "activeInbounds": active_uuids}}
    res = api("PATCH", "/api/nodes", nb, fatal=False)
    if "__error__" in res: res = api("PATCH", f"/api/nodes/{NODE_UUID}", nb, fatal=False)
    if "__error__" in res: elog(f"      [WARN] профиль не привязался: {res['__error__']}")
elog(f"      Нода: {NODE_UUID}")

elog("[5/7] Создаю хосты...")
created = {}
# Шаблон Xray JSON для хостов входа: госсайты — напрямую с устройства клиента.
# Если шаблон с таким именем уже есть — берём его как есть (его могли дописать
# руками), иначе создаём.
# Банки и их антифрод грузят часть запросов с доменов не в .ru. Если они идут через VPN,
# банк видит страницу с российского IP, а проверки — с иностранного, и блокирует вход.
BANK_DIRECT = ["domain:tbank-online.com", "domain:skcrtxr.com", "domain:tinkoff.com",
               "domain:sberbank.com", "domain:alfabank.com", "domain:vtb.com"]
# Ozon, WB, Авито, «Моя Москва», «Налоги ФЛ» и др. сверяют IP: адрес хостинга (в том числе
# российского входа) для них — «VPN». Часть их доменов не в .ru, поэтому перечислены явно.
RU_APPS = [  # маркетплейсы, VK, Яндекс и госсервисы, которые сверяют IP (хостинг = «VPN»)
    "domain:ozon.ru", "domain:ozon.com", "domain:ozonru.me", "domain:ozonusercontent.com", "domain:ozonecdn.net",
    "domain:ozon.st", "domain:ozon.tech", "domain:ozon.travel", "domain:ozon.by",
    "domain:wildberries.ru", "domain:wb.ru", "domain:wbbasket.ru", "domain:wbstatic.net",
    "domain:wbcontent.net", "domain:wildberries.by", "domain:avito.ru", "domain:avito.st",
    "domain:vk.com", "domain:vk.me", "domain:vkuser.net", "domain:vkuservideo.net", "domain:userapi.com",
    "domain:mycdn.me", "domain:yandex.com", "domain:yandex.net", "domain:yastatic.net",
    "domain:okko.tv", "domain:premier.one", "domain:lenta.com", "domain:gosuslugi.com",
    "domain:mos.ru", "domain:nalog.gov.ru"]
CASCADE_TPL_JSON = {
    "dns": {"servers": ["1.1.1.1", "8.8.8.8"], "queryStrategy": "UseIP"},
    "routing": {
        # IPOnDemand: с IPIfNonMatch правило geoip:ru для доменов мёртвое — его
        # перекрывает финальное «tcp,udp -> proxy», которое совпадает всегда.
        "domainStrategy": "IPOnDemand", "domainMatcher": "hybrid",
        "rules": [
            {"protocol": ["bittorrent"], "outboundTag": "direct"},
            {"ip": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8",
                    "169.254.0.0/16", "100.64.0.0/10", "fc00::/7", "fe80::/10", "::1/128"],
             "outboundTag": "direct"},
            {"domain": ["domain:gosuslugi.ru", "domain:gu-st.ru", "domain:gov.ru"] + BANK_DIRECT + RU_APPS,
             "outboundTag": "direct"},
            {"network": "tcp,udp", "outboundTag": "proxy"},
        ]},
    "inbounds": [
        {"tag": "socks", "port": 10808, "listen": "127.0.0.1", "protocol": "socks",
         "settings": {"udp": True, "auth": "noauth"},
         "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]}},
        {"tag": "http", "port": 10809, "listen": "127.0.0.1", "protocol": "http",
         "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]}}],
    "outbounds": [{"tag": "direct", "protocol": "freedom"},
                  {"tag": "block", "protocol": "blackhole"}],
}
TPL_KIND = os.environ.get("RW_TEMPLATE_KIND", "gov")
FORCE_PROXY = [d for d in os.environ.get("RW_TEMPLATE_PROXY_DOMAINS", "").split(",") if d]
def split_tpl():
    # Split RU на стороне клиента: российские сайты — с устройства, остальное — в прокси.
    rules = [{"protocol": ["bittorrent"], "outboundTag": "direct"},
             {"ip": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8",
                     "169.254.0.0/16", "100.64.0.0/10", "fc00::/7", "fe80::/10", "::1/128"],
              "outboundTag": "direct"}]
    if FORCE_PROXY:
        rules.append({"domain": [f"domain:{d}" for d in FORCE_PROXY], "outboundTag": "proxy"})
    rules += [
        {"domain": ["domain:theins.ru", "domain:tvrain.ru", "domain:echo.msk.ru", "domain:novayagazeta.ru",
                    "domain:moscowtimes.ru", "domain:meduza.io", "domain:4pda.to", "domain:4pda.ru"],
         "outboundTag": "proxy"},
        {"domain": ["domain:ru", "domain:su", "domain:xn--p1ai", "domain:yandex.com", "domain:yandex.net",
                    "domain:yastatic.net", "domain:ya.ru", "domain:vk.com", "domain:vk.ru", "domain:userapi.com",
                    "domain:vkuser.net", "domain:mycdn.me", "domain:ozone.ru", "domain:wbstatic.net",
                    "domain:wbbasket.ru"] + BANK_DIRECT + [d for d in RU_APPS if not d.endswith(".ru")],
         "outboundTag": "direct"},
        {"ip": ["geoip:ru"], "outboundTag": "direct"},
        {"network": "tcp,udp", "outboundTag": "proxy"}]
    t = json.loads(json.dumps(CASCADE_TPL_JSON))
    t["routing"]["rules"] = rules
    return t
TPL_UUID = None
TPL_NAME = os.environ.get("RW_CASCADE_TEMPLATE", "")
if EXIT_FILE and TPL_NAME:
    r = api("GET", "/api/subscription-templates", fatal=False)
    tpls = [] if "__error__" in r else ((r.get("response") or {}).get("templates") or [])
    hit = next((t for t in tpls if t.get("templateType") == "XRAY_JSON" and t.get("name") == TPL_NAME), None)
    if hit:
        TPL_UUID = hit["uuid"]
        elog(f"  Шаблон «{TPL_NAME}» уже есть — привязываю к хостам как есть.")
        if TPL_KIND == "split" and FORCE_PROXY:
            elog(f"  [WARN] добавь в «{TPL_NAME}» ВЫШЕ правил RU: domain:{', domain:'.join(FORCE_PROXY[:3])}… -> proxy,")
            elog("         иначе домены с российским адресом (кэши Google) пойдут мимо входа.")
    else:
        c = api("POST", "/api/subscription-templates", {"name": TPL_NAME, "templateType": "XRAY_JSON"}, fatal=False)
        if "__error__" in c:
            elog(f"  [WARN] шаблон «{TPL_NAME}» не создан: {c['__error__']}")
        else:
            uuid_ = (c.get("response") or {}).get("uuid")
            u = api("PATCH", "/api/subscription-templates", {"uuid": uuid_, "templateJson": (split_tpl() if TPL_KIND == "split" else CASCADE_TPL_JSON)}, fatal=False)
            if "__error__" in u:
                elog(f"  [WARN] шаблон создан, но не заполнен: {u['__error__']}")
            else:
                TPL_UUID = uuid_
                elog(f"  Создан шаблон «{TPL_NAME}» ({'российские сайты' if TPL_KIND == 'split' else 'госсайты'} — напрямую с устройства).")

# Ноды хоста в панели: своя нода; у входа каскада — ещё и выход, через который идёт трафик.
HOST_NODES = [NODE_UUID]
if EXIT_FILE and os.path.exists(EXIT_FILE):
    _ex = json.load(open(EXIT_FILE)); _exn = _ex.get("nodeUuid")
    if not _exn:
        _all = api("GET", "/api/nodes", fatal=False)
        _all = (_all.get("response") if isinstance(_all, dict) else None) or []
        _all = _all.get("nodes", _all) if isinstance(_all, dict) else _all
        _exn = next((n.get("uuid") for n in _all if n.get("name") == _ex.get("node")), None)
    if _exn and _exn != NODE_UUID: HOST_NODES.append(_exn)

def mkhost(tag, payload):
    payload["inbound"] = {"configProfileUuid": PROFILE_UUID, "configProfileInboundUuid": tag_uuid[tag]}
    payload["nodes"] = list(HOST_NODES)
    if TPL_UUID:
        payload["xrayJsonTemplateUuid"] = TPL_UUID
    if FRAG and tag in (T_GRPC, T_XHTTP):
        payload["finalMask"] = FRAG_MASK
    r = api("POST", "/api/hosts", payload, fatal=False)
    if "__error__" in r:
        elog(f"      [WARN] {tag}: хост не создан — {r['__error__']}")
        return
    created[tag] = r["response"]["uuid"]; elog(f"      {tag} -> {r['response']['uuid']}")

# fingerprint "firefox", НЕ random: с Xray 26.9.8 сервер Reality отклоняет ClientHello без
# ключа X25519MLKEM768 (XTLS/REALITY 8cdf7bf). random на каждое соединение берёт случайный
# пресет (ios/edge/android/qq/360...), часть из них MLKEM не шлёт — и часть подключений
# молча отбивается: «работает 1–2 подключения», «то есть, то нет». firefox шлёт MLKEM
# (Xray ≥ 26.3.27 — Firefox 148) и, в отличие от chrome, не самый массовый отпечаток туннелей.
if CASCADE_ONLY: elog("      Прямые хосты не создаю: нода только для каскада.")
if ENABLE_GRPC and not CASCADE_ONLY:
    mkhost(T_GRPC, {"remark": remark("Reality gRPC"), "address": NODE_DOMAIN,
        "port": (443 if GRPC_NAME else P_GRPC),
        "sni": GRPC_NAME or SNI, "path": "grpc", "alpn": "h2", "fingerprint": "firefox", "securityLayer": "DEFAULT"})
# xmux явно: не больше 2–3 TLS-соединений к серверу. У ТСПУ есть «правило числа соединений»
# (волны ноябрь 2025 и июнь 2026); Xray до v26.7.28 по умолчанию открывал до 6 — клиенты со
# старым ядром попадали под правило. maxConcurrency при заданном maxConnections должен быть 0.
XHTTP_XMUX = {"xmux": {"maxConnections": "2-3", "cMaxReuseTimes": 0,
                       "hMaxRequestTimes": "600-900", "hMaxReusableSecs": "1800-3000"}}
if not CASCADE_ONLY: mkhost(T_XHTTP, {"remark": remark("Reality XHTTP"), "address": NODE_DOMAIN,
    "port": (443 if ROUTER else P_XHTTP),
    "sni": XHTTP_NAME, "path": xhttp_path, "alpn": "h2,http/1.1", "fingerprint": "firefox", "securityLayer": "DEFAULT",
    "xhttpExtraParams": dict(XHTTP_XMUX)})
if not CASCADE_ONLY: mkhost(T_HY2, {"remark": remark("Hysteria2"), "address": NODE_DOMAIN, "port": P_HY2,
    "sni": NODE_DOMAIN, "alpn": "h3", "fingerprint": "firefox", "securityLayer": "TLS"})
if ENABLE_CDN:
    mkhost(T_CDN, {"remark": remark(os.environ.get("RW_CDN_HOST_NAME") or "LTE"), "address": CDN_PUBLIC, "port": 443,
        "sni": CDN_PUBLIC, "host": CDN_PUBLIC, "path": CDN_PATH, "alpn": "h3,h2,http/1.1",
        "fingerprint": "firefox", "securityLayer": "TLS",
        "xhttpExtraParams": dict(CDN_XHTTP)})
# BRIDGE_IN — хост НЕ создаём: клиенты к нему не подключаются (это межнодовый вход).

# Выбор сквадов управляется из bash (меню после логина):
#   RW_SQUAD_MODE = ALL | PICK | NEW | NONE
#   RW_SQUAD_UUIDS = список UUID через запятую (для PICK)
#   RW_NEW_SQUAD_NAME = имя нового сквада (для NEW)
SQUAD_MODE = os.environ.get("RW_SQUAD_MODE", "ALL").upper()
SQUAD_UUIDS = [u for u in os.environ.get("RW_SQUAD_UUIDS", "").split(",") if u]
NEW_SQUAD_NAME = os.environ.get("RW_NEW_SQUAD_NAME", "").strip()

elog(f"[6/7] Сквады (режим: {SQUAD_MODE})...")
if SQUAD_MODE == "NONE":
    elog("      Пропускаю — инбаунды ни в один сквад не добавлены (включишь в UI).")
elif SQUAD_MODE == "NEW" and NEW_SQUAD_NAME:
    r = api("POST", "/api/internal-squads", {"name": NEW_SQUAD_NAME, "inbounds": squad_uuids}, fatal=False)
    if "__error__" not in r:
        newu = (r.get("response") or r).get("uuid", "?")
        elog(f"      Создан сквад '{NEW_SQUAD_NAME}' -> {newu} с {len(squad_uuids)} инбаундами.")
    elif "409" in r["__error__"] or "already exists" in r["__error__"].lower():
        # Сквад с таким именем уже есть (повторный прогон) — до-мержим в него.
        elog(f"      Сквад '{NEW_SQUAD_NAME}' уже есть — добавляю инбаунды в него.")
        sq = api("GET", "/api/internal-squads", fatal=False)
        merged_ok = False
        if "__error__" not in sq:
            b = sq.get("response", sq)
            squads = b.get("internalSquads") if isinstance(b, dict) else b
            for s in (squads or []):
                if s.get("name") != NEW_SQUAD_NAME: continue
                cur = [ib["uuid"] if isinstance(ib, dict) else ib for ib in (s.get("inbounds") or [])]
                merged = list(dict.fromkeys(cur + squad_uuids))
                pl = {"uuid": s["uuid"], "name": s.get("name"), "inbounds": merged}
                rr = api("PATCH", f"/api/internal-squads/{s['uuid']}", pl, fatal=False)
                if "__error__" not in rr: merged_ok = True; elog(f"      Обновлён '{NEW_SQUAD_NAME}'.")
                else: elog(f"      [WARN] {rr['__error__']}")
        if not merged_ok:
            elog("      [WARN] Не удалось до-мержить — проверь сквад в UI.")
    else:
        elog(f"      [WARN] Не создал сквад '{NEW_SQUAD_NAME}': {r['__error__']}")
else:
    sq = api("GET", "/api/internal-squads", fatal=False)
    done = False
    if "__error__" not in sq:
        b = sq.get("response", sq)
        squads = b.get("internalSquads") if isinstance(b, dict) else b
        if isinstance(b, dict) and squads is None: squads = b.get("data", [])
        for s in (squads or []):
            if SQUAD_MODE == "PICK" and s["uuid"] not in SQUAD_UUIDS:
                continue
            if str(s.get("name", "")).startswith(("bridge-", "lte-")):
                continue  # служебный сквад моста — только сервисный юзер
            cur = [ib["uuid"] if isinstance(ib, dict) else ib for ib in (s.get("inbounds") or [])]
            merged = list(dict.fromkeys(cur + squad_uuids))
            pl = {"uuid": s["uuid"], "name": s.get("name"), "inbounds": merged}
            r = api("PATCH", f"/api/internal-squads/{s['uuid']}", pl, fatal=False)
            if "__error__" in r: r = api("PATCH", "/api/internal-squads", pl, fatal=False)
            if "__error__" not in r: done = True; elog(f"      Squad '{s.get('name')}' обновлён.")
            else: elog(f"      [WARN] Squad '{s.get('name')}': {r['__error__']}")
    if not done:
        elog("      [WARN] Ни один сквад не обновлён — включи инбаунды в UI (Internal Squads).")

if ENABLE_BRIDGE:
    import datetime
    elog("[6b] Мост: сквад и сервисный пользователь...")
    bsuffix = T_BRIDGE[len("bridge-in-"):]
    bsq_name = f"bridge-{bsuffix}"[:30]
    r = api("POST", "/api/internal-squads", {"name": bsq_name, "inbounds": [tag_uuid[T_BRIDGE]]}, fatal=False)
    if "__error__" in r:
        elog(f"      [WARN] сквад моста не создан: {r['__error__']}")
    else:
        bsq_uuid = (r.get("response") or r).get("uuid")
        uname = f"bridge-{bsuffix}"[:36]
        body = {"username": uname, "status": "ACTIVE", "trafficLimitBytes": 0,
                "trafficLimitStrategy": "NO_RESET",
                "expireAt": "2099-12-31T00:00:00.000Z",
                "activeInternalSquads": [bsq_uuid],
                "description": f"service user: cascade bridge of {NODE_NAME}"}
        ru = api("POST", "/api/users", body, fatal=False)
        if "__error__" in ru:
            elog(f"      [WARN] сервисный пользователь не создан: {ru['__error__']}")
        else:
            elog(f"      Сквад '{bsq_name}' + пользователь '{uname}' (до 2099, без лимита).")

elog("[7/7] Готово (панель).")
# stdout — только машиночитаемое для bash:
out = {"nodeUuid": NODE_UUID, "profileUuid": PROFILE_UUID, "secretKey": SECRET_KEY or "", "nodeName": NODE_NAME}
json.dump(out, open(os.environ["RW_RESULT_FILE"], "w"))
print(json.dumps(out))
DEPLOYEOF

TAG_SUFFIX="$(echo "$NODE_DOMAIN" | tr -cd 'A-Za-z0-9' | cut -c1-12)-$(openssl rand -hex 3)"
# Адрес ноды в панели — ДОМЕН, не IP: при смене IP (блокировки) достаточно поменять
# A-запись, панель и каскадные мосты (вход берёт адрес выхода из панели) подхватят сами.
NODE_ADDRESS="$NODE_DOMAIN"

log "Создаю профиль, ноду и хосты в панели..."
env RW_RESULT_FILE="$WORK_DIR/result.json" RW_CDN_HOST_NAME="$CDN_HOST_NAME" \
  RW_WARP_MODE="$WARP_MODE" RW_WARP_OUTBOUND="$WARP_OUTBOUND_FILE" RW_WARP_DOMAINS="$WARP_DOMAINS" \
  RW_DIRECT_V4="$DIRECT_V4" RW_OUT_IP="$EXIT_IP" RW_EXIT_FILE="$EXIT_FILE" RW_ENTRY_RU_DIRECT="$ENTRY_RU_DIRECT" RW_ENTRY_EXTRA_DIRECT="$ENTRY_EXTRA_DIRECT" RW_CASCADE_TEMPLATE="$CASCADE_TEMPLATE" RW_TEMPLATE_KIND="$TEMPLATE_KIND" RW_TEMPLATE_PROXY_DOMAINS="$TEMPLATE_PROXY_DOMAINS" RW_FRAG="$ENABLE_FRAG" RW_EXIT_ADDR="$ENTRY_V6_ADDR" RW_GEO_CATRU="${GEO_HAS_CATRU:-true}" RW_SID_BRIDGE="$(openssl rand -hex 8)" RW_BRIDGE_PATH="/$(openssl rand -hex 8)/" \
  RW_NODE_NAME="$NODE_NAME" RW_NODE_DOMAIN="$NODE_DOMAIN" RW_NODE_ADDRESS="$NODE_ADDRESS" \
  RW_NODE_PORT="$NODE_PORT" RW_HOST_PREFIX="$HOST_PREFIX" RW_TAG_SUFFIX="$TAG_SUFFIX" \
  RW_SNI_DONOR="$SNI_DONOR" RW_SELF_STEAL="$SELF_STEAL" RW_PORT_SS_LOCAL="$PORT_SS_LOCAL" \
  RW_ROUTER="$USE_ROUTER" RW_XHTTP_SNI="$XHTTP_SNI" RW_GRPC_SNI="$GRPC_SNI" RW_BRIDGE_SNI="$BRIDGE_SNI" \
  RW_PORT_RT_XHTTP="$PORT_RT_XHTTP" RW_PORT_RT_GRPC="$PORT_RT_GRPC" RW_PORT_RT_BRIDGE="$PORT_RT_BRIDGE" RW_ENABLE_CDN="$ENABLE_CDN" RW_ENABLE_BRIDGE="$ENABLE_BRIDGE" RW_CASCADE_ONLY="$CASCADE_ONLY" \
  RW_MIN_CLIENT_VER="$MIN_CLIENT_VER" \
  RW_SQUAD_MODE="$SQUAD_MODE" RW_SQUAD_UUIDS="$SQUAD_UUIDS" RW_NEW_SQUAD_NAME="$NEW_SQUAD_NAME" \
  RW_CDN_PUBLIC_DOMAIN="$CDN_PUBLIC_DOMAIN" RW_CDN_PATH="$CDN_PATH" \
  RW_PORT_REALITY_GRPC="$PORT_REALITY_GRPC" \
  RW_PORT_REALITY_XHTTP="$PORT_REALITY_XHTTP" RW_PORT_HY2="$PORT_HY2" \
  RW_ENABLE_GRPC="$ENABLE_GRPC" RW_HY2_OBFS="$HY2_OBFS" \
  RW_PORT_CDN_LOCAL="$PORT_CDN_LOCAL" RW_PORT_BRIDGE="$PORT_BRIDGE" \
  RW_SID_GRPC="$(openssl rand -hex 8)" \
  RW_SID_XHTTP="$(openssl rand -hex 8)" RW_XHTTP_PATH="/$(openssl rand -hex 8)/" \
  RW_CERT_FILE="$CERT_FILE_CT" RW_KEY_FILE="$KEY_FILE_CT" RW_HAS_V6="$HAS_V6" RW_COUNTRY_CODE="${COUNTRY_CODE:-$ENTRY_CC}" \
  python3 "$WORK_DIR/deploy.py" >/dev/null || die "Провижининг в панели не прошёл (см. ошибку выше)."
NODE_NAME=$(python3 -c "import json;print(json.load(open('$WORK_DIR/result.json'))['nodeName'])")

NODE_UUID=$(python3 -c "import json;print(json.load(open('$WORK_DIR/result.json'))['nodeUuid'])")
PROFILE_UUID=$(python3 -c "import json;print(json.load(open('$WORK_DIR/result.json'))['profileUuid'])")
SECRET_KEY=$(python3 -c "import json;print(json.load(open('$WORK_DIR/result.json'))['secretKey'])")

# SECRET_KEY (общий ключ панели из /api/keygen) мог не прийти — попросим из UI.
if [[ -z "$SECRET_KEY" ]]; then
  warn "Панель не отдала ключ через /api/keygen (зависит от версии)."
  echo "  Возьми его в панели: любая нода -> 'Copy docker-compose.yml' (значение SECRET_KEY),"
  echo "  либо страница генерации ключа. Он одинаков для всех нод этой панели."
  { rw_ask SECRET_KEY || read -rp "${Q}SECRET_KEY: " SECRET_KEY; }
  SECRET_KEY="$(echo "$SECRET_KEY" | tr -d '[:space:]\"')"
  [[ -n "$SECRET_KEY" ]] || die "Без SECRET_KEY нода не подключится."
fi


step "Запуск ноды"
# ---------------------------------------------------------------------------
# docker-compose.yml ноды + запуск
# ---------------------------------------------------------------------------
log "Пишу docker-compose.yml ноды и поднимаю контейнер..."
cat > "$NODE_DIR/.env" <<EOF
NODE_PORT=$NODE_PORT
SECRET_KEY=$SECRET_KEY
EOF
chmod 600 "$NODE_DIR/.env"
# Xray НЕ монтируем (см. выше) — только сертификаты для Hysteria2/TLS-инбаундов.
cat > "$NODE_DIR/docker-compose.yml" <<EOF
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: $NODE_IMAGE
    restart: always
    network_mode: host
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    env_file:
      - .env
    volumes:
      - $CADDY_CERTS:/caddy-certs:ro
EOF
spin "Поднимаю контейнер remnanode" docker compose -f "$NODE_DIR/docker-compose.yml" up -d \
  || warn "docker compose up вернул ошибку — проверь: docker logs remnanode"


step "Фаервол"
# ---------------------------------------------------------------------------
# Firewall — политика drop совместима (правила в существующую inet filter input)
# ---------------------------------------------------------------------------
# С SNI-роутером публичны только 80 и 443; отдельные порты — лишь у транспортов вне роутера.
FW_PORTS=(80 443)
[[ "$USE_ROUTER" != "true" && "$CASCADE_ONLY" != "true" ]] && FW_PORTS+=("$PORT_REALITY_XHTTP")
[[ "$ENABLE_GRPC" == "true" && -z "$GRPC_SNI" ]] && FW_PORTS+=("$PORT_REALITY_GRPC")
BRIDGE_OWN_PORT=false; [[ "$ENABLE_BRIDGE" == "true" && -z "$BRIDGE_SNI" ]] && BRIDGE_OWN_PORT=true
FW_TCP="$(printf '%s\n' "${FW_PORTS[@]}" | sort -un | paste -sd, - | sed 's/,/, /g')"
# IP входных нод хранятся в файле — новый вход добавляется одной строкой
# без переустановки: rw-bridge-peers add IP
BRIDGE_RULES=""
if [[ "$BRIDGE_OWN_PORT" == "true" ]]; then
  # Файл пуст — порт моста ЗАКРЫТ (кроме явного any): так мост не виден сканерам.
  BRIDGE_RULES="if [ -s $PEERS_FILE ]; then
  while read -r ip; do [ -n \"\$ip\" ] || continue; f=ip; case \"\$ip\" in *:*) f=ip6 ;; esac; nft insert rule inet filter input \$f saddr \"\$ip\" tcp dport $PORT_BRIDGE accept comment \"rw-node-bridge\"; done < $PEERS_FILE"
  if [[ "$BRIDGE_ANY" == "true" ]]; then
    BRIDGE_RULES="$BRIDGE_RULES
else
  nft insert rule inet filter input tcp dport $PORT_BRIDGE accept comment \"rw-node-bridge\""
  fi
  BRIDGE_RULES="$BRIDGE_RULES
fi"
fi

# Чистый сервер без фаервола: предлагаем базовый nftables (drop всего входящего,
# кроме SSH, loopback, ICMP, установленных соединений и портов ноды).
FW_KIND="none"
if command -v nft >/dev/null 2>&1 && nft list table inet filter >/dev/null 2>&1; then FW_KIND="nft"
elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then FW_KIND="ufw"
fi
if [[ "$FW_KIND" == "none" ]] && command -v nft >/dev/null 2>&1; then
  SSH_PORTS=$( { ss -tlnpH 2>/dev/null | awk '/sshd/ {print $4}' | sed -E 's/.*:([0-9]+)$/\1/';
                 grep -hiE '^\s*Port\s+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}';
                 echo 22; } | sort -un | paste -sd, - | sed 's/,/, /g')
  warn "Фаервол не найден — сейчас открыты ВСЕ порты сервера."
  echo "  Могу включить базовый nftables: входящее закрыто, кроме SSH ($SSH_PORTS) и портов ноды."
  flush_input
  { rw_ask _fw FIREWALL || read -rp "${Q}Включить базовый фаервол? [Y/n]: " _fw; }
  if is_no "$_fw"; then
    warn "Без фаервола порт ноды $NODE_PORT и SSH открыты всему интернету, а порт моста нельзя ограничить по IP."
    { rw_ask _fw2 NO_FIREWALL_CONFIRM || read -rp "${Q}Точно оставить сервер без фаервола? [y/N]: " _fw2; }
    if is_yes "$_fw2"; then _fw="n"; else _fw="y"; fi
  fi
  if ! is_no "$_fw"; then
    # SSH только с твоего IP — по желанию (по умолчанию нет: при смене IP зайти можно будет лишь через консоль хостера).
    SSH_RULE="tcp dport { $SSH_PORTS } accept comment \"ssh\""
    _sship="${SSH_CLIENT:-}"; _sship="${_sship%% *}"
    if [[ -n "$_sship" ]] && is_ip "$_sship"; then
      echo "  SSH сейчас открыт любому. Могу пустить его только с твоего IP ($_sship)."
      echo "  Если IP сменится — зайти можно только через консоль хостера."
      { rw_ask _sr SSH_RESTRICT || read -rp "${Q}Ограничить SSH до $_sship? [y/N]: " _sr; }
      if is_yes "$_sr"; then
        if [[ "$_sship" == *:* ]]; then SSH_RULE="ip6 saddr $_sship tcp dport { $SSH_PORTS } accept comment \"ssh\""
        else SSH_RULE="ip saddr $_sship tcp dport { $SSH_PORTS } accept comment \"ssh\""; fi
      fi
    fi
    # Таблица ТОЛЬКО своя: «flush ruleset» снёс бы таблицы Docker и самой ноды (ip remnanode).
    cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
# Базовый фаервол от remnanode-deploy.sh. Порты ноды добавляет rw-node-firewall.service.
# Без "flush ruleset": чужие таблицы (Docker, remnanode) не трогаем.
table inet filter
delete table inet filter
table inet filter {
  chain input {
    type filter hook input priority 0; policy drop;
    ct state established,related accept
    ct state invalid drop
    iif lo accept
    meta l4proto { icmp, ipv6-icmp } accept
    udp sport 67 udp dport 68 accept
    udp sport 547 udp dport 546 accept
    $SSH_RULE
  }
}
EOF
    if nft -c -f /etc/nftables.conf && nft -f /etc/nftables.conf; then
      systemctl enable nftables >/dev/null 2>&1 || true
      FW_KIND="nft"; ok "Базовый nftables включён (SSH: $SSH_PORTS)."
    else
      warn "Не смог применить базовый nftables — оставляю без фаервола."
    fi
  fi
fi
NODEPORT_RULE=""
if [[ -n "$PANEL_IP" ]]; then
  NODEPORT_RULE="nft insert rule inet filter input ip saddr $PANEL_IP tcp dport $NODE_PORT accept comment \"rw-node-nodeport\""
else
  NODEPORT_RULE="nft insert rule inet filter input tcp dport $NODE_PORT accept comment \"rw-node-nodeport\""
fi

if [[ "$FW_KIND" == "nft" ]]; then
  log "Открываю порты в nftables..."
  cat > /usr/local/bin/rw-node-firewall.sh <<EOF
#!/usr/bin/env bash
set -u
nft list table inet filter >/dev/null 2>&1 || exit 0
# Повторный прогон: удаляем старые правила rw-node*, чтобы порты/IP обновились.
for h in \$(nft -a list chain inet filter input 2>/dev/null | grep 'comment "rw-node' | grep -oE 'handle [0-9]+' | awk '{print \$2}'); do
  nft delete rule inet filter input handle "\$h" 2>/dev/null || true
done
$([[ "$CASCADE_ONLY" == "true" ]] || echo "nft insert rule inet filter input udp dport $PORT_HY2 accept comment \"rw-node\"")
nft insert rule inet filter input tcp dport { $FW_TCP } accept comment "rw-node"
$NODEPORT_RULE
$BRIDGE_RULES
EOF
  chmod +x /usr/local/bin/rw-node-firewall.sh
  /usr/local/bin/rw-node-firewall.sh || warn "Не смог добавить правила nftables — проверь вручную"
  cat > /etc/systemd/system/rw-node-firewall.service <<'EOF'
[Unit]
Description=Remnawave node firewall ports
After=nftables.service docker.service
Wants=nftables.service
# PartOf: перезапуск nftables (обновление пакета, чужой скрипт) перечитывает
# /etc/nftables.conf и стирает наши правила — тогда перезапускаемся вместе с ним.
PartOf=nftables.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/rw-node-firewall.sh
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable rw-node-firewall.service >/dev/null 2>&1 || true
elif [[ "$FW_KIND" == "ufw" ]]; then
  log "Открываю порты в ufw..."
  for p in $(printf '%s\n' "${FW_PORTS[@]}" | sort -un); do ufw allow "$p"/tcp >/dev/null 2>&1 || true; done
  [[ "$CASCADE_ONLY" == "true" ]] || ufw allow "$PORT_HY2"/udp >/dev/null 2>&1 || true
  if [[ -n "$PANEL_IP" ]]; then ufw allow from "$PANEL_IP" to any port "$NODE_PORT" proto tcp >/dev/null 2>&1 || true
  else ufw allow "$NODE_PORT"/tcp >/dev/null 2>&1 || true; fi
  if [[ "$BRIDGE_OWN_PORT" == "true" ]]; then
    if [[ -n "$BRIDGE_PEERS" ]]; then for ip in $BRIDGE_PEERS; do ufw allow from "$ip" to any port "$PORT_BRIDGE" proto tcp >/dev/null 2>&1 || true; done
    elif [[ "$BRIDGE_ANY" == "true" ]]; then ufw allow "$PORT_BRIDGE"/tcp >/dev/null 2>&1 || true; fi
  fi
else
  warn "Сервер без фаервола: все порты открыты. NODE_PORT $NODE_PORT защищён только SECRET_KEY."
  [[ "$BRIDGE_OWN_PORT" == "true" ]] && warn "Порт моста $PORT_BRIDGE тоже открыт всем — без фаервола ограничить его по IP нельзя."
fi


step "Проверка связи с панелью"
# ---------------------------------------------------------------------------
# Ждём, пока панель увидит ноду (после того как открыли фаервол)
# ---------------------------------------------------------------------------
log "Жду подключения ноды к панели (до 90 с)..."
cat > "$WORK_DIR/wait.py" <<'WAITEOF'
import json, os, sys, time, urllib.request
PANEL = os.environ["RW_PANEL_URL"].rstrip("/"); TOK = os.environ["RW_API_TOKEN"]
UUID = sys.argv[1]
deadline = time.time() + 90
last = ""
while time.time() < deadline:
    try:
        req = urllib.request.Request(f"{PANEL}/api/nodes/{UUID}")
        req.add_header("Authorization", "Bearer " + TOK)
        with urllib.request.urlopen(req, timeout=15) as r:
            n = json.loads(r.read().decode()).get("response", {})
        if n.get("isConnected"):
            print("online"); sys.exit(0)
        last = n.get("lastStatusMessage") or ""
    except Exception as e:
        last = str(e)
    time.sleep(5)
print(last or "timeout"); sys.exit(1)
WAITEOF
if NODE_STATUS=$(python3 "$WORK_DIR/wait.py" "$NODE_UUID" 2>/dev/null); then
  NODE_ONLINE=true; ok "Нода подключена к панели."
else
  NODE_ONLINE=false
  warn "Панель пока не видит ноду: ${NODE_STATUS:-нет ответа}"
  warn "Проверь: docker logs remnanode --tail 50, NODE_PORT $NODE_PORT открыт для ${PANEL_IP:-панели}, SECRET_KEY верный."
fi

# ---------------------------------------------------------------------------
# Итог
# ---------------------------------------------------------------------------
case "$NODE_ROLE:$ENABLE_BRIDGE" in
  entry:*)   ROLE_TXT="входная нода каскада → $EXIT_NAME ($EXIT_CC)" ;;
  exit:true) ROLE_TXT="обычная нода + выход каскада (мост)" ;;
  *)         ROLE_TXT="обычная нода" ;;
esac

printf '\n'
if [[ "$NODE_ONLINE" == "true" ]]; then
  printf '  %s%s✓ Готово! Нода %s ONLINE в панели%s\n' "$C_GRN" "$C_B" "$NODE_NAME" "$C_RST"
else
  printf '  %s%s⚠ Установка завершена, но панель пока не видит ноду%s\n' "$C_YEL" "$C_B" "$C_RST"
  printf '  %s  проверь: docker logs remnanode --tail 50%s\n' "$C_DIM" "$C_RST"
fi

printf '\n  %s╭─ Нода%s\n' "$C_MAG" "$C_RST"
kv "Имя"        "$NODE_NAME"
kv "Роль"       "$ROLE_TXT"
kv "Домен"      "https://$NODE_DOMAIN  (сайт-заглушка)"
kv "UUID"       "$NODE_UUID"
kv "Профиль"    "$PROFILE_UUID"
kv "NODE_PORT"  "$NODE_PORT${PANEL_IP:+ (только для $PANEL_IP)}"
if [[ "$SELF_STEAL" == "true" ]]; then
  kv "Маскировка" "self-steal · SNI $SNI_DONOR · сайт за Reality на 443"
else
  kv "Маскировка" "SNI-донор $SNI_DONOR"
fi
[[ -n "$HOST_PREFIX" ]] && kv "Хосты" "$HOST_PREFIX …"
if [[ "$NODE_ROLE" == "exit" ]]; then
  case "$EXIT_MODE" in
    second) kv "Выход в интернет" "второй IP $EXIT_IP (входящие на него закрыты)" ;;
    warp)   kv "Выход в интернет" "WARP — адрес подключения сайтам не виден" ;;
    *)      if [[ "$CASCADE_ONLY" == "true" ]]; then kv "Выход в интернет" "IPv4 этого сервера (клиенты к нему не подключаются)"
            else kv "Выход в интернет" "${C_YEL}тот же IP, что и для подключения — не рекомендуется${C_RST}"; fi ;;
  esac
fi
if [[ "$WARP_MODE" != "off" ]]; then
  kv "WARP" "$WARP_MODE · выход ${WARP_EXIT_INFO%% *} (${WARP_EXIT_INFO#* })"
fi
if [[ "$NODE_ROLE" == "entry" ]]; then
  _rd="весь трафик → выход"
  [[ "$ENTRY_RU_DIRECT" == "true" ]] && _rd="RU-сайты напрямую ($ENTRY_CC), остальное → выход"
  [[ "$CLIENT_SPLIT" == "true" ]] && _rd="RU-сайты — с устройства клиента (шаблон $SPLIT_TEMPLATE_NAME), остальное → вход → выход"
  kv "Каскад" "$_rd"
  kv "Канал к выходу" "$([[ -n "$ENTRY_V6_ADDR" ]] && echo "IPv6 [$ENTRY_V6_ADDR]:$EXIT_PORT" || echo "IPv4")"
  [[ -n "${ENTRY_EXTRA_LABELS:-}" ]] && kv "Напрямую" "$ENTRY_EXTRA_LABELS"
  if [[ -n "${CASCADE_TEMPLATE:-}" ]]; then
    if [[ "$TEMPLATE_KIND" == "split" ]]; then kv "Шаблон хостов" "$CASCADE_TEMPLATE — российские сайты напрямую с устройства клиента"
    else kv "Шаблон хостов" "$CASCADE_TEMPLATE — госсайты напрямую с устройства клиента"; fi
  fi
fi
printf '  %s╰─%s\n' "$C_MAG" "$C_RST"

printf '\n  %s╭─ Инбаунды%s\n' "$C_MAG" "$C_RST"
if [[ "$USE_ROUTER" == "true" ]]; then
  kv "SNI-роутер" "HAProxy на TCP 443 (+80 для сертификата)"
  [[ "$CASCADE_ONLY" == "true" ]] || kv "Reality XHTTP" "SNI $XHTTP_SNI → loopback :$PORT_RT_XHTTP"
  [[ -n "$GRPC_SNI" ]] && kv "Reality gRPC" "SNI $GRPC_SNI → loopback :$PORT_RT_GRPC"
  [[ "$ENABLE_GRPC" == "true" && -z "$GRPC_SNI" ]] && kv "Reality gRPC" "TCP $PORT_REALITY_GRPC (вне роутера)"
else
  [[ "$ENABLE_GRPC" == "true" ]] && kv "Reality gRPC" "TCP $PORT_REALITY_GRPC"
  [[ "$CASCADE_ONLY" == "true" ]] || kv "Reality XHTTP" "TCP $PORT_REALITY_XHTTP$([[ "$SELF_STEAL" == "true" ]] && echo "  (self-steal, сайт-заглушка за ним)")"
fi
[[ "$CASCADE_ONLY" == "true" ]] || kv "Hysteria2"     "UDP $PORT_HY2$([[ -n "$HY2_OBFS" ]] && echo " · salamander")  (UDP должен быть открыт у хостера)"
[[ "$ENABLE_CDN" == "true" ]]    && kv "CDN XHTTP" "Yandex CDN → Caddy → 127.0.0.1:$PORT_CDN_LOCAL"
if [[ "$ENABLE_BRIDGE" == "true" ]]; then
  if [[ -n "$BRIDGE_SNI" ]]; then kv "Мост" "SNI $BRIDGE_SNI → loopback :$PORT_RT_BRIDGE · VLESS+Reality+XHTTP · только сервисный юзер"
  else kv "Мост" "TCP $PORT_BRIDGE · VLESS+Reality+XHTTP · только сервисный юзер"; fi
fi
printf '  %s╰─%s\n' "$C_MAG" "$C_RST"

if [[ "$NODE_ROLE" == "entry" && -n "$PUBLIC_IP" ]]; then
  printf '\n  %s╭─ На выходной ноде (%s)%s\n' "$C_BLU" "$EXIT_NAME" "$C_RST"
  kv "Мост по списку" "если этого входа в списке ещё нет, каскад не заработает — выполни там:"
  kv ""                "rw-bridge-peers add $PUBLIC_IP${PUBLIC_IP6:+ $PUBLIC_IP6}"
  printf '  %s╰─%s\n' "$C_BLU" "$C_RST"
fi

if [[ "$ENABLE_BRIDGE" == "true" ]]; then
  printf '\n  %s╭─ Каскад: эта нода — выход%s\n' "$C_BLU" "$C_RST"
  kv "Дальше" "поставь входную ноду этим же скриптом, роль 2 —"
  kv ""       "она сама найдёт этот выход в панели"
  [[ -n "$PUBLIC_IP6" ]] && kv "IPv6 сервера" "$PUBLIC_IP6 — для канала вход → выход по IPv6 (его же можно прописать в AAAA для ${BRIDGE_SNI:-имени моста})"
  if [[ -n "$BRIDGE_SNI" ]]; then kv "Порт моста" "отдельного нет: 443 по имени $BRIDGE_SNI, остальным — сайт-заглушка"
  else kv "Порт моста" "TCP $PORT_BRIDGE"; fi
  if [[ "$BRIDGE_ANY" == "true" ]]; then kv "Доступ" "открыт всем (защищён Reality + UUID)"
  elif [[ -s "$PEERS_FILE" ]]; then kv "Доступ" "только: $(paste -sd' ' "$PEERS_FILE")"
  else kv "Доступ" "${C_YEL}пока никому — добавь входы командой ниже${C_RST}"; fi
  kv "Новый вход" "rw-bridge-peers add IPv4 IPv6"
  printf '  %s╰─%s\n' "$C_BLU" "$C_RST"
fi

if [[ "$ENABLE_CDN" == "true" ]]; then
  printf '\n  %s╭─ Осталось руками: Yandex Cloud CDN%s\n' "$C_YEL" "$C_RST"
  if [[ "$NODE_ROLE" == "entry" ]]; then
    kv "Схема" "клиент → CDN → $NODE_DOMAIN (вход) → мост → $EXIT_NAME (выход)"
    kv "Важно" "источник CDN — ВХОДНОЙ сервер (этот), не выход"
  elif [[ "$ENABLE_BRIDGE" == "true" ]]; then
    kv "Схема" "клиент → CDN → $NODE_DOMAIN напрямую (в обход каскада)"
    kv "Важно" "для каскада CDN настраивают на входной ноде"
  else
    kv "Схема" "клиент → CDN → $NODE_DOMAIN"
  fi
  kv "1. Сертификат" "Certificate Manager → LE для $CDN_PUBLIC_DOMAIN (DNS-валидация)"
  kv "2. Источник"   "CDN → Группы источников → $NODE_DOMAIN, HTTPS"
  kv "3. Ресурс"     "домен $CDN_PUBLIC_DOMAIN, источник из п.2, серт из п.1,"
  kv ""              "к источнику HTTPS, Host = $NODE_DOMAIN, кэш и сжатие ВЫКЛ"
  kv "4. DNS"        "CNAME $CDN_PUBLIC_DOMAIN → cl-xxxxx.edgecdn.ru (из консоли)"
  kv "Путь XHTTP"    "$CDN_PATH"
  printf '  %s╰─%s\n' "$C_YEL" "$C_RST"
fi

if [[ "${YT_ZAPRET:-false}" == "true" ]]; then
  printf '\n  %s╭─ YouTube через zapret%s\n' "$C_BLU" "$C_RST"
  if curl -fsSL --max-time 30 https://raw.githubusercontent.com/qellyka/remnawave-installer/main/youtube-mode.sh -o "$WORK_DIR/youtube-mode.sh" \
     && PANEL_URL="$PANEL_URL" API_TOKEN="$API_TOKEN" PROFILE_UUID="$PROFILE_UUID" bash "$WORK_DIR/youtube-mode.sh" on; then :
  else warn "YouTube пока идёт через выход. Повторить: bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/youtube-mode.sh) on"; fi
fi

if [[ -n "$KERNEL_WARN" ]]; then
  echo
  warn "Ядро: $KERNEL_WARN — CVE-2026-98432 (удалённый root, CVSS 9.8). Обнови и перезагрузи:"
  echo "    bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/node-update.sh)"
fi
printf '\n  %sПолный лог установки: %s%s\n\n' "$C_DIM" "$LOG_FILE" "$C_RST"
