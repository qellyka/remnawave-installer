# remnawave-installer

Interactive installer for [Remnawave](https://github.com/remnawave) — Nginx + nftables, no Docker-based reverse proxy, no UFW. Split into two independent scripts, one per job.

## Quick start

**Panel:**
```bash
curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/remnawave-panel-deploy.sh -o remnawave-panel-deploy.sh
chmod +x remnawave-panel-deploy.sh
sudo ./remnawave-panel-deploy.sh
```

**Node:**
```bash
curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/remnawave-node-deploy.sh -o remnawave-node-deploy.sh
chmod +x remnawave-node-deploy.sh
sudo ./remnawave-node-deploy.sh
```

Everything from there is interactive — each script asks what it needs, when it needs it, with a short explanation before each question (e.g. "you'll need a DNS A record pointing at this server before this step").

## remnanode-deploy.sh и утилиты обслуживания

Основной установщик ноды — `remnanode-deploy.sh` (обычная нода / выход каскада / вход каскада,
self-steal Reality XHTTP за SNI-роутером на 443, Hysteria2+salamander, Yandex CDN, WARP).

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/remnanode-deploy.sh)
```

Утилиты (запускаются на любом сервере, ходят в API панели; адрес и токен — флагами, из `/root/.rw.env` или `/root/.rw_node_token`, см. «Параметры»):

| Скрипт | Что делает |
|---|---|
| `node-update.sh` | ядро и пакеты (CVE-2026-98432), свежий образ ноды, перезагрузка; не обновит образ, пока в панели остались профили с `vnext` |
| `setup-auto.sh` | «Автовыбор» (проверка скачиванием 64 КБ), Split RU на хостах, xmux, перевод мостов из `vnext` в плоский формат; привязка нод к хостам (у входа каскада — вход и выход); банки, Ozon, WB, Авито, VK, Яндекс, mos.ru и nalog.gov.ru напрямую с устройства (они считают IP хостинга VPN-ом) |
| `fix-reality-fp.sh` | отпечаток TLS на хостах/мостах (Reality на Xray ≥ 26.9.8 требует X25519MLKEM768) |
| `node-diag.sh` | прогон сайтов через Xray с конфигом ноды — нода или клиент |
| `youtube-mode.sh` | YouTube с **российского входа через zapret** (без рекламы); если zapret не справляется — сам уходит на выход и сам возвращается. После `on`: `rw-youtube status / exit / auto / next / retest / remove` |
| `lte-limit.sh` | вход: **месячный лимит трафика на LTE** (Yandex CDN), отдельно на каждом входе. LTE выносится во вторую ноду на том же сервере; перебравший клиент теряет только LTE до 1 числа. После `on --lte-gb 50`: `rw-lte status / limit ГБ / user ИМЯ ГБ / off`. Клиенты из сквада `lte-unlimited` — без лимита |
| `exit-ip.sh` | выход со **второго IPv4**: клиенты подключаются к основному адресу, сайты и «проверки IP» видят второй; входящие на второй закрыты (`status`, `revert`) |
| `warp-domains.sh`, `warp-rotate.sh` | список доменов WARP (`all` — весь трафик через WARP, `selected` — обратно), смена WARP-аккаунта |
| `direct-ipv4.sh` | выход только по IPv4, если IPv6 у сервера сломан |
| `awg-cascade.sh` | отдельный каскад на **AmneziaWG 3.1** без панели: клиент → вход (РФ) → выход → интернет. `exit` на выходе печатает строку для входа, `entry --link …` на входе, клиенты — `add`/`list`/`show`/`del`; QR для Amnezia VPN |
| `panel-cleanup.sh` | очистка панели перед переустановкой: удаляет хосты, ноды, профили (кроме Default-Profile) и служебные `bridge-…`; пользователи, сквады и шаблоны остаются; копия удаляемого — в `/root/rw-cleanup-<дата>.json` |

**Порядок обновления (декабрь 2026):** сначала `setup-auto.sh` (один раз, с любого сервера),
потом `node-update.sh` на каждом сервере — начиная с выходов, затем входы.

## Почему адрес подключения и адрес выхода должны различаться

Серверы чаще всего банят не за протокол, а за адрес: российские приложения на телефоне
спрашивают «проверку IP», видят зарубежный адрес и сдают его. Если клиент подключается к
тому же адресу, с которого уходит в интернет, сервер живёт дни. Поэтому:

- **вход каскада** — подключение к российскому серверу, выход с адреса выхода (уже так);
- **выход с прямыми хостами** — второй IPv4 (`exit-ip.sh`, вопрос «Выход в интернет» в установщике) или WARP на весь трафик;
- **мост вход → выход по IPv6, выход в интернет — только по IPv4**: IPv6-адрес моста нигде не светится
  (установщик включает это сам на выходах с мостом).

## Параметры

Любой скрипт принимает ответы заранее — тогда он не задаёт эти вопросы:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/setup-auto.sh) \
     --panel-url mgmt.example.com --token ТОКЕН
```

- `--ИМЯ значение` или `--ИМЯ=значение`; дефисы и регистр не важны: `--node-domain` = `NODE_DOMAIN`;
  флаг без значения = `1` (`--dry-run`); `--panel` = `--panel-url`, `--token` = `API_TOKEN`.
- Файл `/root/.rw.env` (или `--config ФАЙЛ`) — строки `ИМЯ=значение`, читается всеми скриптами.
  Удобно положить туда адрес панели и токен один раз:
  ```bash
  install -m 600 /dev/null /root/.rw.env
  printf 'PANEL_URL=mgmt.example.com\nAPI_TOKEN=ТОКЕН\n' > /root/.rw.env
  ```
  Токен в файле надёжнее, чем во флаге: флаги видны в `ps` и истории shell.
- Приоритет: флаг > переменная окружения > файл. Чего нет — скрипт спросит как раньше.
  Если заданное значение не подошло, скрипт переспросит уже у человека.

Общие для утилит: `PANEL_URL`, `API_TOKEN`, `DRY_RUN`.

<details><summary><code>remnanode-deploy.sh</code> — имена вопросов</summary>

| Параметр | Вопрос |
|---|---|
| `PANEL_URL`, `API_TOKEN` | панель и токен (с токеном вопросы про вход пропускаются) |
| `ROLE_ANS` | роль: `1` обычная/выход, `2` вход каскада |
| `EXIT_MODE`, `EXIT_IP`, `EXIT_FALLBACK` | выход в интернет: `1` второй IPv4 (адрес в `EXIT_IP`), `2` WARP, `3` тот же IP; если со второго IP интернет не пошёл: `1` WARP, `2` основной |
| `KEEP_V6_OUT` | `1` — не переводить выход каскада на IPv4 |
| `NODE_NAME`, `NODE_DOMAIN` | имя ноды в панели, домен ноды |
| `BRIDGE_ANS` | мост BRIDGE_IN на выходе: `y`/`n` |
| `EXIT_ROLE` | выход с мостом: `1` только каскад (без прямых хостов), `2` ещё и клиенты напрямую |
| `BRIDGE_PEERS` | IP входов, которым доступен мост (IPv4 и IPv6 через пробел; `any` — всем). Позже: `rw-bridge-peers add/del/list` на выходе |
| `YT_ZAPRET` | вход: YouTube через zapret `y`/`n` |
| `CDN_PUBLIC_DOMAIN`, `CDN_HOST_NAME` | Yandex CDN (пусто — без CDN), имя CDN-хоста |
| `WARP_ANS`, `WARP_DOMAINS`, `WARP_LICENSE`, `WARP_RETRY` | WARP `0/1/2`, свой список, ключ WARP+, что делать при чужой стране |
| `SS_ANS` | маскировка Reality: `1` self-steal, `2` SNI-донор |
| `GRPC`, `SALAMANDER`, `FRAGMENT`, `SNI_ROUTER`, `SUBDOMAINS` | `1`/`2` на соответствующие вопросы |
| `PANEL_IP` | IP панели для порта ноды (`any` — открыть всем) |
| `REINSTALL` | нода с таким именем уже есть — удалить и поставить заново: `y`/`n` |
| `SQ_CHOICE`, `NEW_SQUAD_NAME` | сквады: `a`/`n`/`s`/номера, имя нового |
| `HOST_PREFIX`, `COUNTRY_CODE` | префикс имён хостов, код страны |
| `EXIT_NUM`, `EXIT_CC` | вход: номер выходной ноды, код страны выхода |
| `RU_SITES` | вход: российские сайты `1` на устройстве, `2` с входа, `3` через выход |
| `GOV_DIRECT` | вход: госсайты напрямую с устройства `1`/`2` |
| `BRIDGE_CHANNEL`, `EXIT_IPV6` | канал вход→выход `1` IPv4 / `2` IPv6, IPv6-адрес выхода |
| `FIREWALL`, `SSH_RESTRICT` | фаервол `y`/`n`, ограничить SSH `y`/`n` |

Пример — вход каскада без вопросов про основное:
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/qellyka/remnawave-installer/main/remnanode-deploy.sh) \
     --role-ans 2 --node-name RU-03 --node-domain ru3.example.com --ru-sites 1 --bridge-channel 1
```
</details>

<details><summary>Остальные скрипты</summary>

| Скрипт | Параметры |
|---|---|
| `setup-auto.sh` | `CASCADE_ONLY` (`FI-01,PL-01` или `all` — выключить прямые хосты выходов), `DIRECT_ON` (включить обратно), `KEEP_XHTTP_VISIBLE`, `PROBE_URL` |
| `youtube-mode.sh` | `PROFILE_UUID`, `ZAPRET_TAG`, `YT_VIDEO_URL` (доп. адрес для проверки видео) |
| `lte-limit.sh` | `LTE_GB`, `PANEL_IP` (по умолчанию — IP, уже разрешённый для основной ноды) |
| `exit-ip.sh` | `EXIT_IP`, `PROFILE_UUID`; команда первым аргументом: `apply` / `status` / `revert` |
| `panel-cleanup.sh` | `YES` (без подтверждения), `KEEP_DEFAULT_PROFILE=0`, `KEEP_BRIDGE=1` |
| `node-update.sh` | `REBOOT` (`1`/`0`), `SKIP_APT`, `SKIP_VNEXT_CHECK`, `NODE_DIR` |
| `node-firewall.sh` | `NODE_PORT`, `PANEL_IP`, `BRIDGE`, `BRIDGE_PEERS`, `SSH_RESTRICT`, `APPLY` |
| `warp-rotate.sh` | `PROFILE_NUM`, `TAKE_BEST`, `TRIES`, `WANT_LOC` |
| `fix-reality-fp.sh` | `KEEP_MINVER` |
| `direct-ipv4.sh`, `warp-domains.sh` | команда — первым аргументом, как раньше: `warp-domains.sh add example.com --token …` |

</details>

## Repository layout

```
remnawave-panel-deploy.sh   <- run this on the panel server
remnawave-node-deploy.sh    <- run this on each node server
README.md
index.html                  <- camouflage page served on the CDN-fronted node's root path
```

`remnawave-inbounds/` (pre-built inbound templates) isn't created yet — that
feature isn't implemented in the script either, it's reserved for later.

Both scripts are fully self-contained. They embed small Python helper
scripts (API calls) as heredocs and write them to disk at runtime — you
never need to upload or manage those `.py` files separately. A handful of
shared helpers (base package install, nftables, cert issuance, Reality/Hysteria2
key generation) are duplicated between the two files on purpose, so either one
works standalone with a single `curl`.

## remnawave-panel-deploy.sh

Fetches the official `docker-compose-prod.yml` + `.env.sample` from
`remnawave/backend`, generates all secrets, brings up the panel containers,
issues Let's Encrypt certificates for the panel and subscription-page domains,
writes hardened Nginx configs (shared SSL/gzip snippet, `ssl_reject_handshake`
for any connection with the wrong SNI), and opens only 80/443 in nftables.

Optionally, it can register the first admin account (only works on a
freshly-installed, still-empty panel — registration closes itself after the
first account exists) and use the resulting token to configure the
subscription-page container correctly (`REMNAWAVE_API_TOKEN`, `TRUST_PROXY`,
etc.) — something that's easy to get wrong by hand.

It can then also create a **Config Profile with the 4 base inbound presets**
(Reality+TCP, Reality+gRPC, Reality+XHTTP, Hysteria2) right away, before any
node exists — so the first time you run the node script, there's already
something to pick from its "reuse an existing profile" option instead of
generating everything from scratch. The CDN inbound isn't included here on
purpose: it's tied to a specific node's domain, which isn't known yet at
panel-install time.

## remnawave-node-deploy.sh

Asks upfront whether this is a **new server** (full setup, agent installed
from scratch) or an **existing node** you don't have shell access to (e.g.
bought from a host that only gives you an IP and connection details, already
registered in the panel — everything then happens through the Remnawave REST
API, and the script won't touch that server's firewall since it has no idea
what the host already configured there).

Either way, you choose any combination of:

- **Reality + TCP** (raw)
- **Reality + gRPC**
- **Reality + XHTTP** (still Reality-secured — direct connection, not CDN-compatible)
- **Hysteria2**
- **TLS + XHTTP through a CDN** (a separate inbound from the four above — CDN-fronting is the whole point of this one, and it's the only one that can sit behind a CDN, since Reality needs a direct TLS handshake with the real client and CDNs terminate TLS themselves)
- **Reuse an existing Config Profile from the panel** — lists profiles (and their inbounds) via the API and lets you pick which ones to activate on this node, instead of generating new keys and a new profile every time

The four Reality/Hysteria2 presets use fixed, sensible defaults (ports, SNI
donor) with no extra prompts — "base" means it just works. The CDN option
asks for two domains (origin + public CDN domain).

On a server with shell access, the CDN inbound gets its own Nginx reverse-proxy
with the `upstream {} + keepalive` pattern that keeps XHTTP's many-small-request
traffic stable — this specific detail took days of trial and error to nail
down, it's not a guess. On an existing node with no shell access, there's no
Nginx to install, so Xray terminates TLS itself, with a self-signed
certificate embedded inline in the config (swap in a real one, e.g. from
Yandex Certificate Manager, if you want).

Reality key generation uses the official Xray-core installer (`xray x25519`)
just for the keygen utility. Firewall: nftables only, scoped to exactly the
ports the chosen inbounds need — except on an existing node, where it's never
touched automatically; the script just prints which ports need to be open.

Under the hood, updating an already-existing node uses `PATCH /api/nodes`
instead of `POST /api/nodes` — verified against Remnawave's own OpenAPI spec,
not guessed.

## A few notes on how this was built

- Every generated `nftables` ruleset is validated with a real `nft -c`
  during development, not just eyeballed.
- Both scripts are checked with `shellcheck` on every change.
- The embedded Python helpers are tested against mocked API responses that
  match Remnawave's actual OpenAPI schema field-for-field before being
  folded back into the bash heredocs.
