#!/usr/bin/env bash
# =============================================================================
#  node-update.sh — обновить сервер с нодой: ядро/пакеты, образ ноды (Xray), перезагрузка
#
#  Зачем (декабрь 2026):
#    • CVE-2026-98432 — удалённый root через рукопожатие IPv4 TCP в ядре Linux (CVSS 9.8),
#      ядра от 4.4; отключение MPTCP НЕ лечит — нужно новое ядро и перезагрузка;
#    • Xray v26.12.22 — экстренный релиз: по умолчанию выключен MPTCP.
#  Что делает:
#    1) apt full-upgrade (ядро и всё остальное);
#    2) docker compose pull + up -d в каталоге ноды (новый образ = новое ядро Xray);
#    3) показывает версии; если нужна перезагрузка — спрашивает (или REBOOT=1 / REBOOT=0).
#  Запуск на сервере с нодой:
#     bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/node-update.sh)
#  Переменные: PANEL_URL (для проверки профилей), NODE_DIR (по умолчанию /opt/remnanode),
#              REBOOT=1|0, SKIP_APT=1, SKIP_VNEXT_CHECK=1
#  ВАЖНО: на ВХОДЕ каскада сначала setup-auto.sh — Xray 26.12.22 убрал «settings.vnext».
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
[[ $EUID -eq 0 ]] || { echo "Запусти от root"; exit 1; }
NODE_DIR="${NODE_DIR:-/opt/remnanode}"
say() { printf '  › %s\n' "$*"; }
ok()  { printf '  ✓ %s\n' "$*"; }
warn(){ printf '  ⚠ %s\n' "$*"; }

say "Ядро сейчас: $(uname -r)"

if [[ "${SKIP_APT:-0}" != "1" ]]; then
  export DEBIAN_FRONTEND=noninteractive
  # ждём, пока apt освободят unattended-upgrades и т.п. (до 5 минут)
  for i in $(seq 1 60); do
    if ! fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock >/dev/null 2>&1; then break; fi
    [[ $i -eq 1 ]] && say "apt занят другим процессом — жду..."
    sleep 5
  done
  say "Обновляю пакеты (может занять несколько минут)..."
  apt-get update -q >/dev/null
  apt-get -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade >/tmp/node-update-apt.log 2>&1 \
    || { warn "apt full-upgrade завершился с ошибкой — см. /tmp/node-update-apt.log"; tail -5 /tmp/node-update-apt.log; }
  apt-get -y -q autoremove >/dev/null 2>&1 || true
  ok "Пакеты обновлены."
fi

NEWEST_KERNEL="$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's#/boot/vmlinuz-##' | sort -V | tail -1)"
[[ -n "$NEWEST_KERNEL" ]] && say "Новейшее установленное ядро: $NEWEST_KERNEL"

# Xray 26.12.22 удалил «settings.vnext». Если профиль этой ноды (вход каскада) ещё в старом
# формате, после нового образа Xray не стартует. Проверяем через панель, если есть токен.
TOKEN_FILE="/root/.rw_node_token"
if [[ -s "$TOKEN_FILE" && -n "${PANEL_URL:-}" && "${SKIP_VNEXT_CHECK:-0}" != "1" ]]; then
  P="${PANEL_URL%/}"; [[ "$P" == http* ]] || P="https://$P"
  LEFT="$(RW_P="$P" RW_T="$(tr -d '[:space:]' < "$TOKEN_FILE")" python3 - <<'PYEOF' 2>/dev/null || echo "?"
import json, os, urllib.request
P, T = os.environ["RW_P"], os.environ["RW_T"]
def g(p):
    r = urllib.request.Request(P + p); r.add_header("Authorization", "Bearer " + T)
    d = json.loads(urllib.request.urlopen(r, timeout=20).read()); return d.get("response", d)
ps = g("/api/config-profiles"); ps = ps.get("configProfiles", ps)
bad = [p["name"] for p in ps if "vnext" in json.dumps((g("/api/config-profiles/" + p["uuid"]) or {}).get("config") or {})]
print(",".join(bad))
PYEOF
)"
  if [[ "$LEFT" == "?" ]]; then
    warn "Не смог проверить профили в панели (токен/URL) — проверка vnext пропущена."
  elif [[ -n "$LEFT" ]]; then
    warn "В панели профили со старым «settings.vnext»: $LEFT"
    warn "С новым образом (Xray 26.12.22) они не запустятся. Сначала: setup-auto.sh (переведёт формат)."
    warn "Обновляю только систему; образ ноды — после setup-auto.sh (или SKIP_VNEXT_CHECK=1)."
    SKIP_IMAGE=1
  else
    ok "Профили в панели без «vnext» — новый Xray их примет."
  fi
else
  warn "Не проверял формат профилей (задай PANEL_URL=...; токен в $TOKEN_FILE). Если это ВХОД каскада —"
  warn "сначала запусти setup-auto.sh: Xray 26.12.22 не примет мост в старом формате «vnext»."
fi

if [[ "${SKIP_IMAGE:-0}" == "1" ]]; then
  :
elif [[ -f "$NODE_DIR/docker-compose.yml" || -f "$NODE_DIR/compose.yml" ]]; then
  say "Обновляю образ ноды в $NODE_DIR..."
  ( cd "$NODE_DIR" && docker compose pull -q && docker compose up -d ) >/tmp/node-update-docker.log 2>&1 \
    && ok "Нода перезапущена на свежем образе." \
    || { warn "docker compose не отработал — см. /tmp/node-update-docker.log"; tail -5 /tmp/node-update-docker.log; }
  # вторая нода под LTE (lte-limit.sh) — на тот же образ
  if [[ -f /opt/remnanode-lte/docker-compose.yml ]]; then
    ( cd /opt/remnanode-lte && docker compose pull -q && docker compose up -d ) >>/tmp/node-update-docker.log 2>&1 \
      && ok "LTE-нода обновлена." || warn "LTE-нода не обновилась — см. /tmp/node-update-docker.log"
  fi
  CNAME="$(cd "$NODE_DIR" && docker compose ps --format '{{.Name}}' 2>/dev/null | head -1)"
  if [[ -n "$CNAME" ]]; then
    for _ in 1 2 3 4 5 6; do
      XV="$(docker exec "$CNAME" sh -c 'xray version 2>/dev/null || /usr/local/bin/xray version 2>/dev/null' | head -1 || true)"
      [[ -n "$XV" ]] && break; sleep 5
    done
    [[ -n "${XV:-}" ]] && ok "Xray в ноде: $XV" || warn "Версию Xray не удалось прочитать (нода ещё стартует?)."
    if docker logs --since 2m "$CNAME" 2>&1 | grep -qiE 'vnext.*removed|failed to (start|load config)'; then
      warn "Xray в ноде не стартует с текущим профилем — см. docker logs $CNAME | tail -30"
      warn "Частая причина — «settings.vnext» в профиле: запусти setup-auto.sh."
    fi
  fi
else
  warn "В $NODE_DIR нет docker-compose.yml — образ ноды не обновлял (задай NODE_DIR)."
fi

NEED_REBOOT=0
[[ -f /var/run/reboot-required ]] && NEED_REBOOT=1
[[ -n "$NEWEST_KERNEL" && "$NEWEST_KERNEL" != "$(uname -r)" ]] && NEED_REBOOT=1

if [[ $NEED_REBOOT -eq 1 ]]; then
  warn "Нужна перезагрузка: работает ядро $(uname -r), установлено ${NEWEST_KERNEL:-новее}."
  warn "Пока сервер не перезагружен, дыра CVE-2026-98432 открыта."
  ans="${REBOOT:-}"
  if [[ -z "$ans" ]]; then
    { rw_ask ans REBOOT_NOW || read -rp "  ? Перезагрузить сейчас? Нода поднимется сама (~1–2 мин простоя) [Y/n]: " ans; } || ans=n
    [[ -z "$ans" || "$ans" =~ ^[YyДд1] ]] && ans=1 || ans=0
  fi
  if [[ "$ans" == "1" ]]; then
    ok "Перезагружаю..."; sleep 2; systemctl reboot
  else
    warn "Перезагрузи позже: reboot"
  fi
else
  ok "Перезагрузка не нужна: работает новейшее ядро $(uname -r)."
fi
