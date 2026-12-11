#!/usr/bin/env bash
# main（脆弱構成）で4つの層の不備を再現する。1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22560}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-community-portal-lab"
DC=(docker compose)
if [[ -n "${LAB_COMPOSE_PROJECT:-}" ]]; then
  DC+=(-p "$LAB_COMPOSE_PROJECT")
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# http <出力ファイル> <トークン または -> <メソッド> <パス> [JSON本文] -> HTTP 状態を表示（接続失敗は 000）
http() {
  local out="$1" tok="$2" method="$3" path="$4" body="${5:-}"
  local args=(-s -o "$out" -w '%{http_code}' -m 5 -X "$method")
  if [[ "$tok" != "-" ]]; then
    args+=(-H "Authorization: Bearer ${tok}")
  fi
  if [[ -n "$body" ]]; then
    args+=(-H "Content-Type: application/json" --data "$body")
  fi
  curl "${args[@]}" "${BASE_URL}${path}" || true
}

expect_status() {
  local got="$1" want="$2" label="$3"
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: ${label}: expected HTTP ${want}, got ${got}" >&2
    exit 1
  fi
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-community-portal-lab" and d.get("members_seeded")==6 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

pre_logs="$("${DC[@]}" exec -T db psql -U postgres -d community_portal -t -A -c "SELECT count(*) FROM access_audit_logs;")"
if ! [[ "$pre_logs" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read access_audit_logs count (${pre_logs})" >&2
  exit 1
fi

echo "=== [1] Layer 1: member list without login and across communities ==="
# 正の対照：既存の会員専用 API は未ログインを 401 で拒む
expect_status "$(http "$TMP_DIR/me_anon.json" - GET /api/me)" 401 "anonymous /api/me (positive control)"
expect_status "$(http "$TMP_DIR/anon101.json" - GET /api/communities/101/members)" 200 "anonymous member list of community 101"
expect_status "$(http "$TMP_DIR/anon102.json" - GET /api/communities/102/members)" 200 "anonymous member list of community 102"
expect_status "$(http "$TMP_DIR/anon_card.json" - GET /api/communities/102/members/1005)" 200 "anonymous member card 102/1005"
expect_status "$(http "$TMP_DIR/cross102.json" demo_tok_member_yamada GET /api/communities/102/members)" 200 "member of 101 reading 102 member list"

python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
def load(name):
    return json.loads((d / name).read_text(encoding="utf-8"))
expect = {"anon101.json": [1001, 1002, 1003], "anon102.json": [1003, 1004, 1005], "cross102.json": [1003, 1004, 1005]}
for name, ids in expect.items():
    obj = load(name)
    got = [m.get("member_id") for m in obj.get("members", [])]
    if got != ids:
        sys.exit(f"FAIL: {name} member ids {got} != {ids}")
    for m in obj["members"]:
        if set(m.keys()) != {"member_id", "display_name", "icon_url"}:
            sys.exit(f"FAIL: {name} unexpected keys {sorted(m.keys())}")
card = load("anon_card.json")
if card.get("member_id") != 1005 or card.get("display_name") != "けんた":
    sys.exit(f"FAIL: unexpected member card {card}")
print("REPRODUCED [1]: member lists of communities 101 and 102 (ID, display name, icon URL) are returned without login, and a member of 101 can read 102.")
PY

echo "=== [2] Layer 2: routes not listed in the policy are public by default ==="
probe_suffix="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
"${DC[@]}" exec -T api python3 - "$probe_suffix" > "$TMP_DIR/probe.json" <<'PY'
import asyncio, json, sys
import main

path = f"/api/lab-probe-{sys.argv[1]}/new-feature"

async def probe_handler():
    return {"probe": "reachable"}

main.app.add_api_route(path, probe_handler, methods=["GET"])

async def call(p):
    scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": "GET",
             "scheme": "http", "path": p, "raw_path": p.encode(), "root_path": "", "query_string": b"",
             "headers": [(b"host", b"localhost")], "client": ("127.0.0.1", 50000), "server": ("127.0.0.1", 8000)}
    sent = []
    async def receive():
        return {"type": "http.request", "body": b"", "more_body": False}
    async def send(message):
        sent.append(message)
    await main.app(scope, receive, send)
    status = next(m["status"] for m in sent if m["type"] == "http.response.start")
    body = b"".join(m.get("body", b"") for m in sent if m["type"] == "http.response.body")
    return status, body.decode("utf-8", "replace")

status, body = asyncio.run(call(path))
print(json.dumps({"path": path, "status": status, "body": body[:200]}, ensure_ascii=False))
PY
"${DC[@]}" exec -T api python3 - > "$TMP_DIR/routes.json" <<'PY'
import json
from fastapi.routing import APIRoute
import main
print(json.dumps(sorted({(m, r.path) for r in main.app.routes if isinstance(r, APIRoute) for m in r.methods})))
PY

python3 - "$TMP_DIR" "$BASE_URL" <<'PY'
import json, pathlib, re, sys, urllib.error, urllib.request
d, base = pathlib.Path(sys.argv[1]), sys.argv[2]
probe = json.loads((d / "probe.json").read_text(encoding="utf-8").strip().splitlines()[-1])
if probe.get("status") != 200 or "reachable" not in probe.get("body", ""):
    sys.exit(f"FAIL: expected a newly added route to be public by default on main, got {probe}")

params = {"community_id": "101", "member_id": "1002"}
routes = json.loads((d / "routes.json").read_text(encoding="utf-8").strip().splitlines()[-1])
open_routes = []
for method, path in routes:
    url = base + re.sub(r"\{(\w+)(:[^}]*)?\}", lambda m: params.get(m.group(1), "1"), path)
    data = b"{}" if method in ("POST", "PUT", "PATCH") else None
    req = urllib.request.Request(url, method=method, data=data, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            st = r.status
    except urllib.error.HTTPError as e:
        st = e.code
    if st not in (401, 403):
        open_routes.append((method, path, st))
public = {"/", "/ready"}
leaky = sorted((m, p) for m, p, st in open_routes if p not in public and 200 <= st < 300)
want = [("GET", "/api/communities/{community_id}/members"), ("GET", "/api/communities/{community_id}/members/{member_id}")]
if leaky != want:
    sys.exit(f"FAIL: anonymous-open routes {leaky} != {want}")
print(f"REPRODUCED [2]: a newly added route ({probe['path']}) answered 200 without login, and {len(leaky)} member routes are open because they are missing from the member_only list.")
PY

echo "=== [3] Layer 3: legal name is shown when the display name is not set ==="
expect_status "$(http "$TMP_DIR/posts101.json" demo_tok_member_yamada GET /api/communities/101/posts)" 200 "posts of 101"
expect_status "$(http "$TMP_DIR/me_sato.json" demo_tok_member_sato GET /api/me)" 200 "/api/me of member 1002"
python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
def load(name):
    return json.loads((d / name).read_text(encoding="utf-8"))
names101 = {m["member_id"]: m["display_name"] for m in load("anon101.json")["members"]}
names102 = {m["member_id"]: m["display_name"] for m in load("anon102.json")["members"]}
if names101.get(1002) != "佐藤 花子" or names102.get(1004) != "伊藤 美咲":
    sys.exit(f"FAIL: expected legal-name fallback for unset display names, got {names101} / {names102}")
if names101.get(1001) != "たろう":
    sys.exit("FAIL: display name of 1001 is not shown")
posts = {p["post_id"]: p["author_display_name"] for p in load("posts101.json")["posts"]}
if posts.get(502) != "佐藤 花子":
    sys.exit(f"FAIL: expected legal-name fallback in posts, got {posts}")
me = load("me_sato.json")
if me.get("display_name") != "佐藤 花子" or any("required" in k for k in me):
    sys.exit(f"FAIL: unexpected /api/me for 1002: {me}")
print("REPRODUCED [3]: members 1002 and 1004 (display name not set) are listed under their registered legal names, and nothing asks them to set one.")
PY

echo "=== [4] Layer 4: no audit trail and the trail is writable by the app role ==="
post_logs="$("${DC[@]}" exec -T db psql -U postgres -d community_portal -t -A -c "SELECT count(*) FROM access_audit_logs;")"
if [[ "$post_logs" != "$pre_logs" ]]; then
  echo "FAIL: expected 0 new audit rows on main (pre=${pre_logs}, post=${post_logs})" >&2
  exit 1
fi
tamper="$("${DC[@]}" exec -T api python3 -c '
import os, psycopg
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    conn.execute("DELETE FROM access_audit_logs")
    conn.rollback()
print("delete_allowed")
')"
if [[ "$tamper" != "delete_allowed" ]]; then
  echo "FAIL: expected the app role to be able to DELETE audit rows on main, got ${tamper}" >&2
  exit 1
fi
echo "REPRODUCED [4]: anonymous member-list access left 0 audit rows, and the app role can DELETE from access_audit_logs (rolled back)."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
