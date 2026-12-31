#!/usr/bin/env bash
# =============================================================================
#  awg-cascade.sh — каскад на AmneziaWG 3.1 между двумя серверами
#
#    Клиент ──AWG 3.1──▶ ВХОД (Россия) ──AWG 3.1──▶ ВЫХОД (за рубежом) ──▶ интернет
#
#  Сайты и «проверки IP» видят адрес выхода, а клиенты подключаются к входу —
#  адрес подключения нигде не светится. Звено вход → выход — по IPv6, если он есть
#  у обоих (иначе IPv4). Оба звена — AWG 3.1: защита заголовков, случайные хвосты
#  пакетов, паддинг, случайные тайминги, без cookie-ответов, первый пакет как QUIC.
#
#  1) на выходе:  bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/awg-cascade.sh) exit
#  2) на входе:   ... entry --link awgc1:…      (строку печатает шаг 1)
#  3) на входе:   ... add phone | list | show phone | del phone | status
#  Параметры: --port, --out-ip (второй IPv4 выхода), --dns, --entry-addr, --force
#  Можно рядом с нодой Remnawave: свои порты, свои таблицы nftables, Docker не мешает.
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
CONF_DIR="${CONF_DIR:-/etc/amnezia/amneziawg}"     # конфиги awg-quick
STATE_DIR="${STATE_DIR:-/etc/awg-cascade}"         # параметры каскада и клиенты
HOOK=/usr/local/sbin/awg-cascade-hook
UPLINK="${UPLINK_IF:-awgx}"     # туннель вход ↔ выход
CLIENTS_IF="${CLIENTS_IF:-awg0}"   # интерфейс для клиентов на входе
RT_TABLE=7077          # таблица маршрутизации клиентов входа (всё — в туннель)
CMD="${1:-help}"; shift || true

C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_D=$'\e[2m'; C_B=$'\e[1m'; C_0=$'\e[0m'
ok()   { echo "  ${C_G}✓${C_0} $*"; }
log()  { echo "  ${C_D}…${C_0} $*"; }
warn() { echo "  ${C_Y}!${C_0} $*"; }
die()  { echo "  ${C_R}✗ $*${C_0}" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "Запусти от root."; }
has_systemd() { [[ "${AWG_NO_SYSTEMD:-0}" != "1" ]] && [[ -d /run/systemd/system ]]; }
rnd() { echo $(( $1 + RANDOM % ($2 - $1 + 1) )); }

usage() {
  cat <<EOF
awg-cascade.sh — каскад на AmneziaWG 3.1 между двумя серверами

  Клиент ──AWG 3.1──▶ ВХОД (Россия) ──AWG 3.1──▶ ВЫХОД (за рубежом) ──▶ интернет

  1. На выходе:  bash awg-cascade.sh exit            → выдаст строку-ключ для входа
  2. На входе:   bash awg-cascade.sh entry --link …  → поднимет туннель и приём клиентов
  3. На входе:   bash awg-cascade.sh add phone       → конфиг клиента + QR для Amnezia VPN

Команды:  exit | entry | add ИМЯ | del ИМЯ | list | show ИМЯ | status | uninstall
Параметры: --port N (UDP-порт), --out-ip IP (выход: второй IPv4 для трафика в интернет),
           --link СТРОКА (вход), --link-v6 only|prefer (звено вход → выход: только IPv6 — по умолчанию, если у выхода есть IPv6 / IPv6 с откатом на IPv4),
           --dns "1.1.1.1, 8.8.8.8" (DNS клиентов), --entry-addr (адрес входа в конфигах клиентов)
EOF
}

# ---------------------------------------------------------------- установка AWG
latest_tag() { git ls-remote --tags --sort=-v:refname "https://github.com/amnezia-vpn/$1.git" 'v3.*' 2>/dev/null \
               | awk '{print $2}' | grep -v '\^{}' | sed 's#refs/tags/##' | head -1; }
go_ok() { local v; v=$("${1:-go}" version 2>/dev/null | grep -oE 'go1\.[0-9]+' | cut -d. -f2); [[ -n "$v" && "$v" -ge 25 ]]; }

install_awg() {
  if command -v awg >/dev/null && command -v awg-quick >/dev/null \
     && amneziawg-go --version 2>/dev/null | grep -q 'v3\.1' && awg --version 2>/dev/null | grep -q 'v3\.1'; then
    ok "AmneziaWG 3.1 уже установлен ($(amneziawg-go --version | head -1))."; return
  fi
  log "Ставлю пакеты для сборки..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq git make gcc libc6-dev curl ca-certificates iproute2 nftables qrencode >/dev/null 2>&1 \
    || die "apt-get не смог поставить git/make/gcc/nftables."
  local GO=go
  if ! go_ok go; then
    if go_ok /usr/local/go-awg/bin/go; then GO=/usr/local/go-awg/bin/go
    else
      local arch gv; arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
      case "$arch" in amd64|x86_64) arch=amd64 ;; arm64|aarch64) arch=arm64 ;; *) die "Архитектура $arch не поддерживается." ;; esac
      gv=$(curl -fsS --max-time 15 "https://go.dev/VERSION?m=text" | head -1); [[ "$gv" == go1.* ]] || gv=go1.25.5
      log "Скачиваю Go $gv (только для сборки, в /usr/local/go-awg)..."
      rm -rf /usr/local/go-awg && mkdir -p /usr/local/go-awg
      curl -fsSL --max-time 300 "https://go.dev/dl/$gv.linux-$arch.tar.gz" | tar -xz -C /usr/local/go-awg --strip-components=1 \
        || die "Не скачал Go с go.dev. Поставь Go ≥ 1.25 вручную и запусти снова."
      GO=/usr/local/go-awg/bin/go
    fi
  fi
  local src=/usr/local/src/awg; mkdir -p "$src"
  local tg tt; tg="${AWG_GO_TAG:-$(latest_tag amneziawg-go)}"; tt="${AWG_TOOLS_TAG:-$(latest_tag amneziawg-tools)}"
  [[ -n "$tg" && -n "$tt" ]] || die "Не достучался до github.com/amnezia-vpn."
  log "Собираю amneziawg-go $tg и amneziawg-tools $tt..."
  rm -rf "$src/go" "$src/tools"
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$tg" https://github.com/amnezia-vpn/amneziawg-go.git "$src/go" || die "git clone amneziawg-go"
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$tt" https://github.com/amnezia-vpn/amneziawg-tools.git "$src/tools" || die "git clone amneziawg-tools"
  ( cd "$src/go" && PATH="$(dirname "$GO"):$PATH" GOPROXY="${GOPROXY:-https://proxy.golang.org,https://goproxy.io,direct}" \
      make ) >/dev/null 2>&1 || die "Сборка amneziawg-go не удалась."
  install -m 0755 "$src/go/amneziawg-go" /usr/bin/amneziawg-go
  ( cd "$src/tools/src" && make -j"$(nproc)" >/dev/null 2>&1 && make install WITH_WGQUICK=yes WITH_SYSTEMDUNITS=yes >/dev/null 2>&1 ) \
    || die "Сборка amneziawg-tools не удалась."
  amneziawg-go --version 2>/dev/null | grep -q 'v3\.1' || die "Собранный amneziawg-go не 3.1."
  ok "AmneziaWG 3.1 установлен: $(amneziawg-go --version | head -1), $(awg --version | awk '{print $2}')."
}

# ---------------------------------------------------------------- параметры 3.1
# Общие для обеих сторон звена (server-side): S1–S4, H1–H4, HeaderProtectionKey, RandomTrailers.
# ContentPaddingAddition и DisableCookies (сервер под нагрузкой не шлёт cookie-ответ) — на обеих.
# Jc/Jmin/Jmax, I1, тайминги — у инициатора.
gen_obf() {  # $1 — префикс переменных
  local p="$1" s jmin
  s=$(rnd 16 32)                                    # одинаковые S1–S4: так советуют при RandomTrailers
  jmin=$(rnd 40 90)
  printf -v "${p}_S" '%s' "$s"
  printf -v "${p}_HPK" '%s' "$(awg genkey)"
  printf -v "${p}_CPA" '%s' "0-$(rnd 16 32)"
  printf -v "${p}_JC" '%s' "$(rnd 4 8)"
  printf -v "${p}_JMIN" '%s' "$jmin"
  printf -v "${p}_JMAX" '%s' "$(( jmin + $(rnd 80 400) ))"
}
# I1 — первый пакет перед рукопожатием: похож на QUIC Initial (длинный заголовок, версия 1,
# 8-байтовый DCID), дальше случайные байты. Только у инициатора соединения.
# Теги <r>/<rc>/<rd> — не больше 1000: роутеры (Keenetic) иначе пишут «invalid I1 value».
I1_QUIC='<b 0xc3><b 0x00000001><b 0x08><r 8><b 0x00><b 0x00><b 0x44c8><r 1000><r 224>'
obf_shared() {  # $1 — префикс; печатает блок для [Interface] на обеих сторонах
  local p="$1" s hpk cpa
  s="${p}_S"; hpk="${p}_HPK"; cpa="${p}_CPA"
  cat <<EOF
S1 = ${!s}
S2 = ${!s}
S3 = ${!s}
S4 = ${!s}
H1 = 1
H2 = 2
H3 = 3
H4 = 4
HeaderProtectionKey = ${!hpk}
ContentPaddingAddition = ${!cpa}
RandomTrailers = on
DisableCookies = on
EOF
}
obf_initiator() {  # $1 — префикс; блок только для того, кто начинает соединение
  local p="$1" jc jmin jmax
  jc="${p}_JC"; jmin="${p}_JMIN"; jmax="${p}_JMAX"
  cat <<EOF
Jc = ${!jc}
Jmin = ${!jmin}
Jmax = ${!jmax}
I1 = $I1_QUIC
RekeyAfterTime = 100-140
RekeyTimeout = 4-7
RejectAfterTime = 170-190
KeepaliveTimeout = 8-12
MaxHandshakeAttempts = 15-25
EOF
}

free_udp_port() {
  local p
  for _ in $(seq 50); do p=$(rnd 20000 60000); ss -Huln "sport = :$p" 2>/dev/null | grep -q . || { echo "$p"; return; }; done
  echo 51820
}
pub4() { curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || curl -4 -fsS --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p'; }
pub6() {  # публичный IPv6 сервера: адрес, с которого он реально ходит наружу
  local a
  a=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null | grep -oE 'src [0-9a-fA-F:]+' | awk '{print $2}')
  [[ -n "$a" && ! "$a" =~ ^f[cdeCDE] ]] || a=$(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -vi '^f[cd]' | head -1)
  [[ -n "$a" ]] && ip -6 route get 2001:4860:4860::8888 >/dev/null 2>&1 && echo "$a"; }
wan_if() { ip -4 route show default 2>/dev/null | awk '{print $5; exit}'; }

# ---------------------------------------------------------------- хук PostUp/PostDown
write_hook() {
  cat > "$HOOK" <<'HOOKEOF'
#!/usr/bin/env bash
# awg-cascade: правила для интерфейсов каскада (вызывается из PostUp/PostDown awg-quick).
ACT="$1"; IF="$2"; STATE_DIR="${STATE_DIR:-/etc/awg-cascade}"
ENV="$STATE_DIR/$IF.env"; [[ -r "$ENV" ]] || exit 0
ROLE= PORT= NET= OUT_IP= PEER_NET= TABLE=7077 UPLINK=awgx LOCAL_IP= V6_ONLY=0
while IFS= read -r l; do k="${l%%=*}"; v="${l#*=}"; case "$k" in ROLE|PORT|NET|OUT_IP|PEER_NET|TABLE|UPLINK|LOCAL_IP|V6_ONLY) printf -v "$k" '%s' "$v" ;; esac; done < "$ENV"
T="awgc_$IF"; C="awgc-$IF"
ipt() { command -v iptables >/dev/null 2>&1 && iptables "$@" 2>/dev/null; }
del_marked() {  # снять наши правила из inet filter input и из iptables
  local h
  for h in $(nft -a list chain inet filter input 2>/dev/null | grep "comment \"$C\"" | grep -oE 'handle [0-9]+' | awk '{print $2}'); do
    nft delete rule inet filter input handle "$h" 2>/dev/null; done
  for ch in DOCKER-USER FORWARD; do
    while ipt -D "$ch" -i "$IF" -m comment --comment "$C" -j ACCEPT; do :; done
    while ipt -D "$ch" -o "$IF" -m comment --comment "$C" -j ACCEPT; do :; done
  done
}
if [[ "$ACT" == "up" ]]; then
  sysctl -qw net.ipv4.ip_forward=1
  sysctl -qw "net.ipv4.conf.$IF.rp_filter=0" 2>/dev/null
  [[ "$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null)" == "1" ]] && sysctl -qw net.ipv4.conf.all.rp_filter=2
  del_marked; nft delete table ip "$T" 2>/dev/null; nft delete table inet "${T}_v6only" 2>/dev/null
  # звено только по IPv6: по IPv4 порт закрыт — сканер IPv4-адреса ничего не найдёт
  [[ "$V6_ONLY" == "1" && -n "$PORT" ]] && nft -f - <<NFT
table inet ${T}_v6only {
  chain awgc_in { type filter hook input priority -10; policy accept; meta nfproto ipv4 udp dport $PORT drop; }
}
NFT
  # порт AWG — в базовом фаерволе (если он есть и по умолчанию всё закрывает)
  [[ -n "$PORT" ]] && nft list chain inet filter input >/dev/null 2>&1 \
    && nft insert rule inet filter input udp dport "$PORT" accept comment "\"$C\""
  # Docker ставит FORWARD в DROP — пропускаем трафик своего интерфейса
  if ipt -L DOCKER-USER -n >/dev/null; then ch=DOCKER-USER
  elif ipt -L FORWARD -n | head -1 | grep -q 'policy DROP'; then ch=FORWARD; else ch=; fi
  if [[ -n "$ch" ]]; then ipt -I "$ch" -i "$IF" -m comment --comment "$C" -j ACCEPT; ipt -I "$ch" -o "$IF" -m comment --comment "$C" -j ACCEPT; fi
  case "$ROLE" in
    exit)     # выход: трафик из туннеля — в интернет с адреса сервера (или второго IP)
      if [[ -n "$OUT_IP" ]]; then nat="snat to $OUT_IP"; else nat="masquerade"; fi
      nft -f - <<NFT
table ip $T {
  chain awgc_nat { type nat hook postrouting priority srcnat; policy accept; ip saddr $NET oifname != "$IF" $nat; }
  chain awgc_mss { type filter hook forward priority mangle; policy accept; iifname "$IF" tcp flags syn tcp option maxseg size set rt mtu; oifname "$IF" tcp flags syn tcp option maxseg size set rt mtu; }
}
NFT
      ;;
    uplink)   # вход, туннель к выходу: таблица клиентов ведёт в него
      ip route replace default dev "$IF" table "$TABLE"
      ip rule del from "$LOCAL_IP" table "$TABLE" 2>/dev/null; ip rule add from "$LOCAL_IP" table "$TABLE" priority "$TABLE"
      nft -f - <<NFT
table ip $T {
  chain awgc_nat { type nat hook postrouting priority srcnat; policy accept; oifname "$IF" ip saddr != $LOCAL_IP masquerade; }
  chain awgc_mss { type filter hook forward priority mangle; policy accept; oifname "$IF" tcp flags syn tcp option maxseg size set rt mtu; iifname "$IF" tcp flags syn tcp option maxseg size set rt mtu; }
}
NFT
      ;;
    clients)  # вход, приём клиентов: всё от клиентов — в таблицу каскада; если туннель лёг — не в обход
      ip route replace unreachable default metric 4000 table "$TABLE"
      ip rule del to "$NET" lookup main 2>/dev/null;    ip rule add to "$NET" lookup main priority $((TABLE - 1))
      ip rule del from "$NET" table "$TABLE" 2>/dev/null; ip rule add from "$NET" table "$TABLE" priority "$TABLE"
      ;;
  esac
else
  del_marked; nft delete table ip "$T" 2>/dev/null; nft delete table inet "${T}_v6only" 2>/dev/null
  case "$ROLE" in
    uplink)  ip route del default dev "$IF" table "$TABLE" 2>/dev/null; ip rule del from "$LOCAL_IP" table "$TABLE" 2>/dev/null ;;
    clients) ip rule del from "$NET" table "$TABLE" 2>/dev/null; ip rule del to "$NET" lookup main 2>/dev/null ;;
  esac
fi
exit 0
HOOKEOF
  chmod 0755 "$HOOK"
}

iface_up() {  # $1 — интерфейс
  if has_systemd; then
    systemctl enable "awg-quick@$1" >/dev/null 2>&1 || true
    systemctl restart "awg-quick@$1" || { journalctl -u "awg-quick@$1" -n 20 --no-pager; die "Не поднялся $1."; }
  else
    awg-quick down "$CONF_DIR/$1.conf" >/dev/null 2>&1 || true
    local out; out=$(awg-quick up "$CONF_DIR/$1.conf" 2>&1) || { echo "$out" | grep -v '│\|┌\|└' | tail -15; die "Не поднялся $1."; }
  fi
}
iface_down() {
  if has_systemd; then systemctl disable --now "awg-quick@$1" >/dev/null 2>&1 || true
  else awg-quick down "$CONF_DIR/$1.conf" >/dev/null 2>&1 || true; fi
}
hookline() { echo "PostUp = STATE_DIR=$STATE_DIR $HOOK up %i
PostDown = STATE_DIR=$STATE_DIR $HOOK down %i"; }
save_env() { local f="$1"; shift; ( umask 077; printf '%s\n' "$@" > "$f" ); }
get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

# ---------------------------------------------------------------- выход
cmd_exit() {
  need_root; install_awg; mkdir -p "$CONF_DIR" "$STATE_DIR"; chmod 700 "$STATE_DIR"; write_hook
  if [[ -s "$CONF_DIR/$UPLINK.conf" && "${FORCE:-0}" != "1" ]]; then
    warn "Выход уже настроен. Строка для входа:"; echo; cat "$STATE_DIR/link.txt" 2>/dev/null; echo
    echo "  Создать заново (старый вход перестанет работать): --force"; return
  fi
  local port oct net exit_ip exit_priv exit_pub ent_priv ent_pub psk v4 v6 out
  port="${PORT:-$(free_udp_port)}"
  oct="$(rnd 64 250).$(rnd 0 250)"; net="10.$oct.0/30"
  exit_priv=$(awg genkey); exit_pub=$(echo "$exit_priv" | awg pubkey)
  ent_priv=$(awg genkey);  ent_pub=$(echo "$ent_priv" | awg pubkey); psk=$(awg genpsk)
  gen_obf L
  v4="${PUB4:-$(pub4 || true)}"; v6="${PUB6-$(pub6 || true)}"
  [[ -n "$v4$v6" ]] || die "Не определил внешний адрес сервера."
  if [[ -z "$v6" ]]; then
    warn "У выхода нет рабочего IPv6 — звено вход → выход пойдёт только по IPv4."
    [[ "${LINK_V6:-}" == "only" ]] && die "Задано --link-v6 only, а IPv6 у выхода нет. Включи IPv6 у хостера."
  else
    ok "IPv6 выхода: $v6 — звено пойдёт по нему."
  fi
  local v6only=0
  [[ -n "$v6" && "${LINK_V6:-only}" == "only" ]] && v6only=1
  # второй IPv4 из remnanode-deploy / exit-ip.sh — подхватываем сам
  out="${OUT_IP:-}"
  [[ -z "$out" && -s /usr/local/bin/rw-exit-ip.sh ]] && out=$(sed -n 's/^EXIT_IP=\([0-9.]*\);.*/\1/p' /usr/local/bin/rw-exit-ip.sh)
  if [[ -n "$out" ]]; then
    ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$out" || die "Адреса $out нет на интерфейсах сервера."
    [[ "$(curl -4 -fsS --max-time 8 --interface "$out" https://api.ipify.org 2>/dev/null)" == "$out" ]] \
      || die "С адреса $out интернет не работает."
    ok "Трафик каскада выйдет в интернет со второго IP $out."
  fi
  ( umask 077; cat > "$CONF_DIR/$UPLINK.conf" <<EOF
# awg-cascade: выход. Вход подключается сюда.
[Interface]
PrivateKey = $exit_priv
Address = 10.$oct.1/30
ListenPort = $port
MTU = 1280
$(obf_shared L)
$(hookline)

[Peer]
# вход
PublicKey = $ent_pub
PresharedKey = $psk
AllowedIPs = 10.$oct.2/32
EOF
  )
  save_env "$STATE_DIR/$UPLINK.env" ROLE=exit "PORT=$port" "NET=$net" "OUT_IP=$out" "V6_ONLY=$v6only"
  iface_up "$UPLINK"
  # строка для входа: всё, что нужно второй стороне (секрет — передавай по SSH, не в чат)
  local link
  link=$(printf '%s\n' "V=1" "EXIT_V4=$v4" "EXIT_V6=$v6" "PORT=$port" "OCT=$oct" "EXIT_PUB=$exit_pub" \
         "ENT_PRIV=$ent_priv" "PSK=$psk" "S=$L_S" "HPK=$L_HPK" "CPA=$L_CPA" "JC=$L_JC" "JMIN=$L_JMIN" "JMAX=$L_JMAX" "V6ONLY=$v6only" \
         | base64 -w0)
  ( umask 077; echo "awgc1:$link" > "$STATE_DIR/link.txt" )
  [[ "$v6only" == 1 ]] && ok "Звено — только по IPv6: по IPv4 порт $port закрыт."
  ok "Выход готов: UDP $port (${v4:-}${v4:+ }${v6:+[$v6]})."
  echo
  echo "  ${C_B}На входе (российский сервер) выполни:${C_0}"
  echo "  bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/awg-cascade.sh) entry --first-client router --link $(cat "$STATE_DIR/link.txt")"
  echo
  warn "В строке закрытый ключ входа — не публикуй её. Сохранена в $STATE_DIR/link.txt."
}

# ---------------------------------------------------------------- вход
cmd_entry() {
  need_root
  local link="${LINK:-}"
  [[ -n "$link" ]] || { rw_ask LINK || read -rp "  Строка с выхода (awgc1:…): " LINK; link="$LINK"; }
  link="$(printf '%s' "$link" | tr -d '[:space:]')"; link="${link#awgc1:}"
  local raw; raw=$(printf '%s' "$link" | base64 -d 2>/dev/null) || die "Строка повреждена (не base64)."
  local V= EXIT_V4= EXIT_V6= PORT_X= OCT= EXIT_PUB= ENT_PRIV= PSK= L_S= L_HPK= L_CPA= L_JC= L_JMIN= L_JMAX= V6ONLY=0 k v
  local line
  while IFS= read -r line; do
    k="${line%%=*}"; v="${line#*=}"
    case "$k" in
      V) V="$v" ;; EXIT_V4) EXIT_V4="$v" ;; EXIT_V6) EXIT_V6="$v" ;; PORT) PORT_X="$v" ;; OCT) OCT="$v" ;;
      EXIT_PUB) EXIT_PUB="$v" ;; ENT_PRIV) ENT_PRIV="$v" ;; PSK) PSK="$v" ;; S) L_S="$v" ;; HPK) L_HPK="$v" ;;
      CPA) L_CPA="$v" ;; JC) L_JC="$v" ;; JMIN) L_JMIN="$v" ;; JMAX) L_JMAX="$v" ;; V6ONLY) V6ONLY="$v" ;;
    esac
  done <<< "$raw"
  [[ "$V" == 1 && "$PORT_X" =~ ^[0-9]+$ && "$OCT" =~ ^[0-9]+\.[0-9]+$ && -n "$EXIT_PUB" && -n "$ENT_PRIV" && -n "$L_HPK" ]] \
    || die "Строка неполная — скопируй её с выхода целиком."
  install_awg; mkdir -p "$CONF_DIR" "$STATE_DIR/clients"; chmod 700 "$STATE_DIR"; write_hook

  # адрес выхода: IPv6, если у входа есть IPv6 (такие адреса банят реже), иначе IPv4
  local ep="" ep6="" ep4=""
  [[ -n "$EXIT_V6" ]] && ep6="[$EXIT_V6]:$PORT_X"; [[ -n "$EXIT_V4" ]] && ep4="$EXIT_V4:$PORT_X"
  local my6; my6="${PUB6-$(pub6 || true)}"
  [[ "$V6ONLY" == "1" && -z "${LINK_V6:-}" ]] && LINK_V6=only   # выход принимает звено только по IPv6
  if [[ "${LINK_V6:-prefer}" == "only" ]]; then
    # только IPv6: без отката на IPv4 — IPv4-адрес выхода в звене не участвует вовсе
    [[ -n "$ep6" ]] || die "У выхода нет IPv6 (в строке его нет) — звено по IPv6 невозможно."
    [[ -n "$my6" ]] || die "У этого сервера нет рабочего IPv6 — включи его у хостера (нужен маршрут наружу)."
    ep="$ep6"; ep4=""
    ok "Звено вход → выход: только IPv6 ($my6 → [$EXIT_V6])."
  elif [[ -n "$ep6" && -n "$my6" && "${LINK_V6:-prefer}" != "off" ]]; then ep="$ep6"
  else ep="$ep4"; fi
  [[ -n "$ep" ]] || die "У выхода только IPv6, а у этого сервера IPv6 нет."
  write_uplink() {
    ( umask 077; cat > "$CONF_DIR/$UPLINK.conf" <<EOF
# awg-cascade: вход → выход
[Interface]
PrivateKey = $ENT_PRIV
Address = 10.$OCT.2/30
MTU = 1280
Table = off
$(obf_shared L)
$(obf_initiator L)
$(hookline)

[Peer]
# выход
PublicKey = $EXIT_PUB
PresharedKey = $PSK
Endpoint = $1
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 20-30
EOF
    )
  }
  save_env "$STATE_DIR/$UPLINK.env" ROLE=uplink "TABLE=$RT_TABLE" "LOCAL_IP=10.$OCT.2" "UPLINK=$UPLINK"
  write_uplink "$ep"; iface_up "$UPLINK"
  if ! wait_handshake "$UPLINK" 20; then
    if [[ "$ep" == "$ep6" && -n "$ep4" ]]; then
      warn "По IPv6 выход не ответил — пробую IPv4."; ep="$ep4"; write_uplink "$ep"; iface_up "$UPLINK"
      wait_handshake "$UPLINK" 20 || die "Выход не отвечает ни по IPv6, ни по IPv4. Проверь, что UDP $PORT_X открыт у хостера выхода."
    else
      [[ "$ep" == "$ep6" ]] && die "Выход $ep не отвечает по IPv6. Проверь: ping -6 $EXIT_V6 с этого сервера и что UDP $PORT_X по IPv6 открыт у хостера выхода."
      die "Выход $ep не отвечает. Проверь, что UDP $PORT_X открыт у хостера выхода."
    fi
  fi
  ok "Туннель до выхода поднят ($ep)."
  local seen; seen=$(curl -4 -fsS --max-time 10 --interface "10.$OCT.2" https://api.ipify.org 2>/dev/null || true)
  [[ -n "$seen" ]] && ok "Интернет через выход: сайты видят $seen." || warn "Рукопожатие есть, но интернет через выход не проверился."

  # интерфейс для клиентов
  if [[ ! -s "$CONF_DIR/$CLIENTS_IF.conf" ]]; then
    local cport cnet cpriv; cport="${CLIENT_PORT:-$(free_udp_port)}"
    cnet="10.$(rnd 64 250).$(rnd 0 250)"; cpriv=$(awg genkey)
    gen_obf K
    ( umask 077; cat > "$CONF_DIR/$CLIENTS_IF.conf" <<EOF
# awg-cascade: приём клиентов на входе
[Interface]
PrivateKey = $cpriv
Address = $cnet.1/24
ListenPort = $cport
MTU = 1280
$(obf_shared K)
$(hookline)
EOF
    )
    save_env "$STATE_DIR/$CLIENTS_IF.env" ROLE=clients "PORT=$cport" "NET=$cnet.0/24" "TABLE=$RT_TABLE"
    save_env "$STATE_DIR/clients.env" "NET=$cnet" "PORT=$cport" "PUB=$(echo "$cpriv" | awg pubkey)" "S=$K_S" "HPK=$K_HPK" \
             "CPA=$K_CPA" "JC=$K_JC" "JMIN=$K_JMIN" "JMAX=$K_JMAX" "DNS=${DNS:-1.1.1.1, 8.8.8.8}"
  fi
  iface_up "$CLIENTS_IF"
  ok "Приём клиентов: UDP $(get "$STATE_DIR/clients.env" PORT)."
  echo
  echo "  Клиента добавить:  ${C_B}bash awg-cascade.sh add phone${C_0}  (QR и файл для Amnezia VPN)"
  [[ -n "$(ls -A "$STATE_DIR/clients" 2>/dev/null)" ]] || cmd_add "${FIRST_CLIENT:-client1}"
}

wait_handshake() {  # $1 интерфейс, $2 секунд
  local i t
  for ((i = 0; i < $2; i++)); do
    t=$(awg show "$1" latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
    [[ -n "$t" && "$t" != 0 ]] && return 0
    sleep 1
  done
  return 1
}

# ---------------------------------------------------------------- клиенты
entry_addr() { get "$STATE_DIR/clients.env" ADDR | grep . || pub4 || true; }
cmd_add() {
  need_root; local name="${1:-${NAME:-}}"
  [[ -s "$STATE_DIR/clients.env" ]] || die "Это не вход каскада (сначала: entry --link …)."
  [[ "$name" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || die "Имя клиента: латиница, цифры, _ . - (до 32 символов)."
  [[ -e "$STATE_DIR/clients/$name.conf" ]] && die "Клиент $name уже есть: show $name."
  local E="$STATE_DIR/clients.env" net n used priv pub psk addr
  net=$(get "$E" NET)
  used=$(grep -h '^AllowedIPs' "$CONF_DIR/$CLIENTS_IF.conf" 2>/dev/null | grep -oE "$net\.[0-9]+" | awk -F. '{print $4}' || true)
  for n in $(seq 2 254); do grep -qx "$n" <<< "$used" || break; done
  [[ "$n" -le 254 ]] || die "Закончились адреса."
  priv=$(awg genkey); pub=$(echo "$priv" | awg pubkey); psk=$(awg genpsk)
  addr="${ENTRY_ADDR:-$(entry_addr)}"; [[ "$addr" == *:* ]] && addr="[$addr]"
  printf '\n[Peer]\n# %s\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s/32\n' "$name" "$pub" "$psk" "$net.$n" >> "$CONF_DIR/$CLIENTS_IF.conf"
  awg syncconf "$CLIENTS_IF" <(awg-quick strip "$CONF_DIR/$CLIENTS_IF.conf") 2>/dev/null \
    || awg set "$CLIENTS_IF" peer "$pub" preshared-key <(echo "$psk") allowed-ips "$net.$n/32"
  local K_S K_HPK K_CPA K_JC K_JMIN K_JMAX
  K_S=$(get "$E" S); K_HPK=$(get "$E" HPK); K_CPA=$(get "$E" CPA); K_JC=$(get "$E" JC); K_JMIN=$(get "$E" JMIN); K_JMAX=$(get "$E" JMAX)
  ( umask 077; cat > "$STATE_DIR/clients/$name.conf" <<EOF
[Interface]
PrivateKey = $priv
Address = $net.$n/32
DNS = $(get "$E" DNS)
MTU = 1280
$(obf_shared K)
$(obf_initiator K)

[Peer]
PublicKey = $(get "$E" PUB)
PresharedKey = $psk
Endpoint = $addr:$(get "$E" PORT)
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 20-30
EOF
  )
  ok "Клиент $name: $net.$n"; cmd_show "$name"
}
cmd_show() {
  local f="$STATE_DIR/clients/${1:-}.conf"; [[ -s "$f" ]] || die "Нет клиента ${1:-}."
  echo "  Файл: $f — импортируй в роутер, Amnezia VPN (≥ 5.0.1.5) или AmneziaWG."
  [[ "${NO_QR:-0}" == "1" ]] || { command -v qrencode >/dev/null && qrencode -t ansiutf8 < "$f"; }
  echo "  ${C_B}Текст конфига (скопируй целиком в роутер):${C_0}"
  echo "  ----------------------------------------------------------------"
  cat "$f"
  echo "  ----------------------------------------------------------------"
}
cmd_del() {
  need_root; local name="${1:-}" f="$CONF_DIR/$CLIENTS_IF.conf"
  [[ -e "$STATE_DIR/clients/$name.conf" ]] || die "Нет клиента $name."
  python3 - "$f" "$name" <<'PY'
import sys, re
p, name = sys.argv[1], sys.argv[2]
blocks = re.split(r'\n(?=\[Peer\])', open(p).read())
keep = [b for b in blocks if not (b.startswith('[Peer]') and re.search(r'^# ' + re.escape(name) + r'$', b, re.M))]
open(p, 'w').write('\n'.join(keep).rstrip('\n') + '\n')
PY
  awg syncconf "$CLIENTS_IF" <(awg-quick strip "$f")
  rm -f "$STATE_DIR/clients/$name.conf"; ok "Клиент $name удалён."
}
cmd_list() {
  [[ -d "$STATE_DIR/clients" ]] || die "Клиентов нет (это не вход?)."
  local hs; hs=$(awg show "$CLIENTS_IF" dump 2>/dev/null | tail -n +2)
  for f in "$STATE_DIR"/clients/*.conf; do
    [[ -e "$f" ]] || { echo "  клиентов нет"; return; }
    local n a pub t
    n=$(basename "$f" .conf); a=$(sed -n 's/^Address = //p' "$f")
    pub=$(sed -n 's/^PrivateKey = //p' "$f" | awg pubkey)
    t=$(awk -v k="$pub" '$1==k {print $5}' <<< "$hs")
    if [[ -n "$t" && "$t" != 0 ]]; then t="рукопожатие $(( $(date +%s) - t )) с назад"; else t="ещё не подключался"; fi
    printf '  %-16s %-18s %s\n' "$n" "$a" "$t"
  done
}
cmd_status() {
  for i in "$UPLINK" "$CLIENTS_IF"; do
    [[ -s "$CONF_DIR/$i.conf" ]] || continue
    echo "  ${C_B}$i${C_0} ($(get "$STATE_DIR/$i.env" ROLE))"; awg show "$i" 2>/dev/null | sed 's/^/    /' | grep -v 'preshared\|private\|header protection key'
  done
  local li; li=$(get "$STATE_DIR/$UPLINK.env" LOCAL_IP)
  [[ -n "$li" ]] && echo "  Через выход сайты видят: $(curl -4 -fsS --max-time 10 --interface "$li" https://api.ipify.org 2>/dev/null || echo "нет ответа")"
  return 0
}
cmd_uninstall() {
  need_root
  for i in "$CLIENTS_IF" "$UPLINK"; do [[ -s "$CONF_DIR/$i.conf" ]] && iface_down "$i"; rm -f "$CONF_DIR/$i.conf"; done
  rm -rf "$STATE_DIR"; ok "Каскад удалён (AmneziaWG остался установлен)."
}

case "$CMD" in
  exit)      cmd_exit ;;
  entry)     cmd_entry ;;
  add)       cmd_add "${1:-${NAME:-}}" ;;
  show)      cmd_show "${1:-}" ;;
  del)       cmd_del "${1:-}" ;;
  list)      cmd_list ;;
  status)    cmd_status ;;
  uninstall) cmd_uninstall ;;
  install)   need_root; install_awg ;;
  *)         usage ;;
esac
