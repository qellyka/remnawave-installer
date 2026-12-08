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
TOKEN_FILE="/root/.rw_node_token"
PANEL_URL="${PANEL_URL:-}"
[[ -n "$PANEL_URL" ]] || read -rp "URL панели (panel.example.com): " PANEL_URL
PANEL_URL="$(printf '%s' "$PANEL_URL" | tr -d '[:space:]')"; PANEL_URL="${PANEL_URL%/}"
[[ "$PANEL_URL" == http* ]] || PANEL_URL="https://$PANEL_URL"
API_TOKEN="${API_TOKEN:-}"
[[ -n "$API_TOKEN" || ! -s "$TOKEN_FILE" ]] || API_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
[[ -n "$API_TOKEN" ]] || { read -rsp "API-токен панели: " API_TOKEN; echo; API_TOKEN="$(printf '%s' "$API_TOKEN" | tr -d '[:space:]')"; }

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
