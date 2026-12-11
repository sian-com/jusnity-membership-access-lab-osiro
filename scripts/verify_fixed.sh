#!/usr/bin/env bash
# solution（多層修正済み）を4つの層ごとに確かめる。1件でも期待と違えば終了コード 1 で止まる。
# 各層は別々の観点で確かめるため、どれか1層の修正を戻すとその層の検査が落ちる。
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

# http <出力ファイル> <トークン または - または raw:<Authorization値>> <メソッド> <パス> [JSON本文]
# -> HTTP 状態を表示（接続失敗は 000）。応答ヘッダーは <出力ファイル>.hdr に保存する
http() {
  local out="$1" tok="$2" method="$3" path="$4" body="${5:-}"
  local args=(-s -o "$out" -D "${out}.hdr" -w '%{http_code}' -m 5 -X "$method")
  if [[ "$tok" == raw:* ]]; then
    args+=(-H "Authorization: ${tok#raw:}")
  elif [[ "$tok" != "-" ]]; then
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

# 拒否の応答本文が決まった形だけであることを確かめる
expect_body() {
  local file="$1" want="$2" label="$3"
  python3 - "$file" "$want" "$label" <<'PY'
import json, pathlib, sys
f, want, label = sys.argv[1:4]
try:
    d = json.loads(pathlib.Path(f).read_text(encoding="utf-8"))
except Exception as e:
    sys.exit(f"FAIL: {label}: body is not JSON ({e})")
if d != {"detail": want}:
    sys.exit(f"FAIL: {label}: unexpected body {d}")
PY
}

psql_db() {
  "${DC[@]}" exec -T db psql -U postgres -d community_portal -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-community-portal-lab" and d.get("variant")=="hardened-solution" and d.get("members_seeded")==6 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

echo "=== [1] Layer 1 (code): login and same-community membership are checked by the member list and card ==="
# 正常系：所属会員は自分のコミュニティの一覧・カード・投稿を取得できる
expect_status "$(http "$TMP_DIR/y101.json" demo_tok_member_yamada GET /api/communities/101/members)" 200 "member 1001 reads list of own community 101"
expect_status "$(http "$TMP_DIR/w102.json" demo_tok_member_watanabe GET /api/communities/102/members)" 200 "member 1005 reads list of own community 102"
expect_status "$(http "$TMP_DIR/y101_1003.json" demo_tok_member_yamada GET /api/communities/101/members/1003)" 200 "member 1001 reads card 101/1003"
expect_status "$(http "$TMP_DIR/y101_1002.json" demo_tok_member_yamada GET /api/communities/101/members/1002)" 200 "member 1001 reads card 101/1002"
expect_status "$(http "$TMP_DIR/y101_posts.json" demo_tok_member_yamada GET /api/communities/101/posts)" 200 "member 1001 reads posts of 101"

python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
def load(name):
    return json.loads((d / name).read_text(encoding="utf-8"))
for name, ids in (("y101.json", [1001, 1002, 1003]), ("w102.json", [1003, 1004, 1005])):
    obj = load(name)
    got = [m.get("member_id") for m in obj.get("members", [])]
    if got != ids or obj.get("count") != len(ids):
        sys.exit(f"FAIL: {name} member ids {got} (count={obj.get('count')}) != {ids}")
    hdr = (d / f"{name}.hdr").read_text(encoding="utf-8").lower()
    if "cache-control: no-store" not in hdr:
        sys.exit(f"FAIL: {name} is missing Cache-Control: no-store")
card = load("y101_1003.json")
if card != {"member_id": 1003, "display_name": "いちろう", "icon_url": "https://icons.example.invalid/u/1003.png"}:
    sys.exit(f"FAIL: unexpected card 101/1003 {card}")
if [p["post_id"] for p in load("y101_posts.json")["posts"]] != [501, 502]:
    sys.exit("FAIL: posts of 101 are not returned to its member")
PY

# 未ログイン・壊れた資格情報は 401
i=0
for spec in \
  "-|/api/communities/101/members" \
  "-|/api/communities/101/members/1002" \
  "-|/api/communities/102/members" \
  "invalid_token_lab_x|/api/communities/101/members" \
  "raw:Bearer |/api/communities/101/members" \
  "raw:Basic ZGVtbzpkZW1v|/api/communities/101/members" \
  "raw:demo_tok_member_yamada|/api/communities/101/members"; do
  i=$((i + 1))
  tok="${spec%%|*}"
  path="${spec#*|}"
  expect_status "$(http "$TMP_DIR/unauth_${i}.json" "$tok" GET "$path")" 401 "unauthenticated case ${i} (${path})"
  expect_body "$TMP_DIR/unauth_${i}.json" authentication_required "unauthenticated case ${i}"
done

# ログイン済みでも所属していないコミュニティは 403（存在しないコミュニティ・別コミュニティの会員カードも同じ形）
i=0
for spec in \
  "demo_tok_member_yamada|/api/communities/102/members" \
  "demo_tok_member_yamada|/api/communities/102/members/1003" \
  "demo_tok_member_yamada|/api/communities/102/members/1005" \
  "demo_tok_member_yamada|/api/communities/101/members/1005" \
  "demo_tok_member_yamada|/api/communities/101/members/9999" \
  "demo_tok_member_yamada|/api/communities/9999/members" \
  "demo_tok_member_watanabe|/api/communities/101/members" \
  "demo_tok_member_nakamura|/api/communities/101/members/1001" \
  "demo_tok_member_yamada|/api/communities/102/posts"; do
  i=$((i + 1))
  tok="${spec%%|*}"
  path="${spec#*|}"
  expect_status "$(http "$TMP_DIR/forbid_${i}.json" "$tok" GET "$path")" 403 "forbidden case ${i} (${tok} ${path})"
  expect_body "$TMP_DIR/forbid_${i}.json" forbidden_or_not_member "forbidden case ${i}"
done
echo "PASS [1]: own-community list/card/posts return 200; 7 unauthenticated cases return 401 and 9 non-member cases return 403 with fixed bodies."

echo "=== [2] Layer 2 (configuration): every route is login-only unless it is explicitly public ==="
probe_suffix="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
"${DC[@]}" exec -T api python3 - "$probe_suffix" > "$TMP_DIR/probe.json" <<'PY'
import asyncio, json, sys
import main

path = f"/api/lab-probe-{sys.argv[1]}/new-feature"

async def probe_handler():
    return {"probe": "reachable"}

# あとから足した経路（設定の一覧には載せない）
main.app.add_api_route(path, probe_handler, methods=["GET"])

async def call(p, headers):
    scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": "GET",
             "scheme": "http", "path": p, "raw_path": p.encode(), "root_path": "", "query_string": b"",
             "headers": [(b"host", b"localhost")] + headers, "client": ("127.0.0.1", 50000), "server": ("127.0.0.1", 8000)}
    sent = []
    async def receive():
        return {"type": "http.request", "body": b"", "more_body": False}
    async def send(message):
        sent.append(message)
    await main.app(scope, receive, send)
    status = next(m["status"] for m in sent if m["type"] == "http.response.start")
    body = b"".join(m.get("body", b"") for m in sent if m["type"] == "http.response.body")
    return status, body.decode("utf-8", "replace")

out = {"path": path}
out["anon"] = asyncio.run(call(path, []))
out["member"] = asyncio.run(call(path, [(b"authorization", b"Bearer demo_tok_member_yamada")]))
out["ready"] = asyncio.run(call("/ready", []))
print(json.dumps(out, ensure_ascii=False))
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
st, body = probe["anon"]
if st != 401 or json.loads(body) != {"detail": "authentication_required"}:
    sys.exit(f"FAIL: newly added route {probe['path']} is not denied by default (anon -> {st} {body[:120]})")
st, body = probe["member"]
if st != 200 or "reachable" not in body:
    sys.exit(f"FAIL: newly added route should still work for a logged-in member (-> {st} {body[:120]})")
st, body = probe["ready"]
if st != 200 or "jusnity-community-portal-lab" not in body:
    sys.exit(f"FAIL: in-process positive control /ready failed (-> {st})")

params = {"community_id": "101", "member_id": "1002"}
routes = [tuple(x) for x in json.loads((d / "routes.json").read_text(encoding="utf-8").strip().splitlines()[-1])]
if len(routes) < 8:
    sys.exit(f"FAIL: route inventory looks incomplete: {routes}")
public = {"/", "/ready"}
for method, path in routes:
    url = base + re.sub(r"\{(\w+)(:[^}]*)?\}", lambda m: params.get(m.group(1), "1"), path)
    data = json.dumps({"display_name": "probe"}).encode() if method in ("POST", "PUT", "PATCH") else None
    req = urllib.request.Request(url, method=method, data=data, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            st, text = r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        st, text = e.code, e.read().decode("utf-8", "replace")
    except Exception as e:
        sys.exit(f"FAIL: {method} {path} request error {e}")
    if path in public:
        if st != 200:
            sys.exit(f"FAIL: public route {method} {path} -> {st}")
    elif st != 401 or json.loads(text) != {"detail": "authentication_required"}:
        sys.exit(f"FAIL: anonymous {method} {path} -> {st} {text[:120]} (expected 401)")
print(f"PASS [2a]: a newly added unlisted route is 401 for anonymous and 200 for a member; all {len(routes)} registered routes except / and /ready refuse anonymous requests.")
PY

api_cid="$("${DC[@]}" ps -q api)"
db_cid="$("${DC[@]}" ps -q db)"
gw_cid="$("${DC[@]}" ps -q gateway)"
if [[ -z "$api_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: could not find api/db/gateway containers of this project" >&2
  exit 1
fi
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
api_cid, db_cid, gw_cid, port = sys.argv[1:5]
def inspect(cid, fmt):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", fmt, cid], text=True))
for label, cid in (("api", api_cid), ("db", db_cid)):
    ports = inspect(cid, "{{json .NetworkSettings.Ports}}") or {}
    if any(v for v in ports.values()):
        sys.exit(f"FAIL: {label} has published host ports: {ports}")
gw = inspect(gw_cid, "{{json .NetworkSettings.Ports}}") or {}
b = gw.get("8080/tcp") or []
others = {k: v for k, v in gw.items() if k != "8080/tcp" and v}
if others or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not exactly 127.0.0.1:{port}: {gw}")
nets = list((inspect(db_cid, "{{json .NetworkSettings.Networks}}") or {}).keys())
if not nets:
    sys.exit("FAIL: db has no networks")
for n in nets:
    internal = subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", n], text=True).strip()
    if internal != "true":
        sys.exit(f"FAIL: db is attached to non-internal network {n}")
print(f"PASS [2b]: only the gateway is published (127.0.0.1:{port}); db is attached only to internal networks {nets}.")
PY
pid1_uid="$("${DC[@]}" exec -T api python3 -c 'st=open("/proc/1/status").read(); print([l.split()[1] for l in st.splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: api PID 1 runs as root (uid=${pid1_uid})" >&2
  exit 1
fi
echo "PASS [2]: default-deny route policy, published port, internal db network, and non-root api (uid=${pid1_uid}) verified."

echo "=== [3] Layer 3 (data/spec): registered legal names are never used as display names ==="
expect_status "$(http "$TMP_DIR/me_sato.json" demo_tok_member_sato GET /api/me)" 200 "/api/me of 1002"
expect_status "$(http "$TMP_DIR/me_yamada.json" demo_tok_member_yamada GET /api/me)" 200 "/api/me of 1001"
new_name="あや-$(python3 -c 'import secrets; print(secrets.token_hex(3))')"
expect_status "$(http "$TMP_DIR/put_ok.json" demo_tok_member_nakamura PUT /api/me/display-name "{\"display_name\": \"${new_name}\"}")" 200 "1006 sets display name"
expect_status "$(http "$TMP_DIR/me_nakamura.json" demo_tok_member_nakamura GET /api/me)" 200 "/api/me of 1006"
expect_status "$(http "$TMP_DIR/n103.json" demo_tok_member_nakamura GET /api/communities/103/members)" 200 "1006 reads list of 103"
i=0
for bad in '{"display_name": ""}' '{"display_name": "   "}' "{\"display_name\": \"$(printf 'x%.0s' $(seq 1 41))\"}" '{}'; do
  i=$((i + 1))
  expect_status "$(http "$TMP_DIR/put_bad_${i}.json" demo_tok_member_nakamura PUT /api/me/display-name "$bad")" 422 "invalid display name case ${i}"
done

python3 - "$TMP_DIR" "$new_name" <<'PY'
import json, pathlib, sys
d, new_name = pathlib.Path(sys.argv[1]), sys.argv[2]
def load(name):
    return json.loads((d / name).read_text(encoding="utf-8"))
names101 = {m["member_id"]: m["display_name"] for m in load("y101.json")["members"]}
names102 = {m["member_id"]: m["display_name"] for m in load("w102.json")["members"]}
if names101 != {1001: "たろう", 1002: None, 1003: "いちろう"}:
    sys.exit(f"FAIL: list 101 display names {names101}")
if names102 != {1003: "いちろう", 1004: None, 1005: "けんた"}:
    sys.exit(f"FAIL: list 102 display names {names102}")
if load("y101_1002.json") != {"member_id": 1002, "display_name": None, "icon_url": "https://icons.example.invalid/u/1002.png"}:
    sys.exit(f"FAIL: card 101/1002 {load('y101_1002.json')}")
posts = {p["post_id"]: p["author_display_name"] for p in load("y101_posts.json")["posts"]}
if posts != {501: "たろう", 502: None}:
    sys.exit(f"FAIL: post author names {posts}")
me_s, me_y, me_n = load("me_sato.json"), load("me_yamada.json"), load("me_nakamura.json")
if me_s.get("display_name") is not None or me_s.get("display_name_required") is not True:
    sys.exit(f"FAIL: /api/me of 1002 should ask for a display name: {me_s}")
if me_y.get("display_name") != "たろう" or me_y.get("display_name_required") is not False:
    sys.exit(f"FAIL: /api/me of 1001: {me_y}")
if me_n.get("display_name") != new_name or me_n.get("display_name_required") is not False:
    sys.exit(f"FAIL: /api/me of 1006 after setting display name: {me_n}")
if load("n103.json")["members"] != [{"member_id": 1006, "display_name": new_name, "icon_url": "https://icons.example.invalid/u/1006.png"}]:
    sys.exit(f"FAIL: list 103 after setting display name: {load('n103.json')}")
pii = ("山田 太郎", "佐藤 花子", "鈴木 一郎", "伊藤 美咲", "渡辺 健太", "中村 彩", "@example.invalid", "090-0000-", "サンプル区", "legal_name", "email", "phone", "home_address")
for f in sorted(d.glob("*.json")):
    text = f.read_text(encoding="utf-8")
    for p in pii:
        if p in text:
            sys.exit(f"FAIL: registered personal data marker '{p}' found in response {f.name}")
print("PASS [3]: unset display names are null in list/card/posts, /api/me asks 1002 to set one, 1006 can set one (invalid input 422), and no response contains registered names or contact data.")
PY

"${DC[@]}" exec -T api python3 - <<'PY'
import os, sys, psycopg
checks = [
    ("select_legal_name", "SELECT legal_name FROM lab_members LIMIT 1"),
    ("select_email", "SELECT email FROM lab_members LIMIT 1"),
    ("select_phone", "SELECT phone FROM lab_members LIMIT 1"),
    ("select_home_address", "SELECT home_address FROM lab_members LIMIT 1"),
    ("select_star", "SELECT * FROM lab_members LIMIT 1"),
    ("update_legal_name", "UPDATE lab_members SET legal_name = 'x' WHERE member_id = 1001"),
    ("update_email", "UPDATE lab_members SET email = 'x' WHERE member_id = 1001"),
    ("update_phone", "UPDATE lab_members SET phone = 'x' WHERE member_id = 1001"),
    ("update_home_address", "UPDATE lab_members SET home_address = 'x' WHERE member_id = 1001"),
    ("delete_member", "DELETE FROM lab_members WHERE member_id = 1001"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    for label, sql in checks:
        try:
            with conn.transaction(force_rollback=True):
                conn.execute(sql)
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
            continue
        sys.exit(f"FAIL: {label} unexpectedly succeeded for the app role")
    with conn.transaction(force_rollback=True):
        row = conn.execute("SELECT member_id, display_name, icon_url FROM lab_members WHERE member_id = 1001").fetchone()
    if row != (1001, "たろう", "https://icons.example.invalid/u/1001.png"):
        sys.exit(f"FAIL: app role cannot read public member columns: {row}")
print("PASS [3b]: app role cannot read or change registered name/contact columns (10 x 42501) but can read public columns.")
PY

echo "=== [4] Layer 4 (operations): member-data access is recorded without personal data, append-only ==="
start_max_id="$(psql_db "SELECT coalesce(max(log_id), 0) FROM access_audit_logs;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read access_audit_logs (${start_max_id})" >&2
  exit 1
fi
expect_status "$(http "$TMP_DIR/a1.json" - GET /api/communities/101/members)" 401 "audit 1"
expect_status "$(http "$TMP_DIR/a2.json" invalid_token_lab_y GET /api/communities/102/members/1005)" 401 "audit 2"
expect_status "$(http "$TMP_DIR/a3.json" demo_tok_member_yamada GET /api/communities/101/members)" 200 "audit 3"
expect_status "$(http "$TMP_DIR/a4.json" demo_tok_member_yamada GET /api/communities/101/members/1002)" 200 "audit 4"
expect_status "$(http "$TMP_DIR/a5.json" demo_tok_member_yamada GET /api/communities/102/members)" 403 "audit 5"
expect_status "$(http "$TMP_DIR/a6.json" demo_tok_member_yamada GET /api/communities/101/members/1005)" 403 "audit 6"
expect_status "$(http "$TMP_DIR/a7.json" demo_tok_member_watanabe GET /api/communities/102/members)" 200 "audit 7"
expect_status "$(http "$TMP_DIR/a8.json" - GET /api/me)" 401 "audit 8"
expect_status "$(http "$TMP_DIR/a9.json" demo_tok_member_yamada GET /api/me)" 200 "audit 9 (not a member-data access; no row expected)"
expect_status "$(http "$TMP_DIR/a10.json" - GET "/api/communities/x%27%3Cscript%3E/members")" 401 "audit 10 (non-numeric path parameter)"

psql_db "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor_member_id, endpoint_kind, target_ref, decision, returned_count FROM access_audit_logs WHERE log_id > ${start_max_id} ORDER BY log_id) t;" > "$TMP_DIR/audit.json"
python3 - "$TMP_DIR/audit.json" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
try:
    rows = json.loads(raw)
except Exception as e:
    sys.exit(f"FAIL: audit rows are not JSON ({e}): {raw[:200]}")
L = "/api/communities/{community_id}/members"
C = "/api/communities/{community_id}/members/{member_id}"
expected = [
    (None, L, "community_id=101", "denied_unauthenticated", 0),
    (None, C, "community_id=102,member_id=1005", "denied_unauthenticated", 0),
    (1001, L, "community_id=101", "allowed", 3),
    (1001, C, "community_id=101,member_id=1002", "allowed", 1),
    (1001, L, "community_id=102", "denied_forbidden", 0),
    (1001, C, "community_id=101,member_id=1005", "denied_forbidden", 0),
    (1005, L, "community_id=102", "allowed", 3),
    (None, "/api/me", "-", "denied_unauthenticated", 0),
    (None, L, "community_id=invalid", "denied_unauthenticated", 0),
]
actual = [(r["actor_member_id"], r["endpoint_kind"], r["target_ref"], r["decision"], r["returned_count"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in ("山田 太郎", "佐藤 花子", "伊藤 美咲", "渡辺 健太", "たろう", "けんた", "@example.invalid", "090-0000-", "demo_tok_", "invalid_token_lab_", "Bearer", "script", "x'"):
    if secret in raw:
        sys.exit(f"FAIL: '{secret}' leaked into access_audit_logs")
print(f"PASS [4a]: all {len(actual)} member-data decisions matched 1-to-1 in access_audit_logs with no names, contact data, or tokens.")
PY

"${DC[@]}" exec -T api python3 - <<'PY'
import os, sys, psycopg
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    # 1列だけに UPDATE や SELECT を与えた実装も見逃さないよう、権限関数と列ごとの実行の両方で確かめる
    priv = conn.execute(
        "SELECT has_any_column_privilege(current_user, 'access_audit_logs', 'SELECT'),"
        " has_any_column_privilege(current_user, 'access_audit_logs', 'UPDATE'),"
        " has_table_privilege(current_user, 'access_audit_logs', 'DELETE'),"
        " has_table_privilege(current_user, 'access_audit_logs', 'TRUNCATE'),"
        " has_any_column_privilege(current_user, 'access_audit_logs', 'INSERT')").fetchone()
    if list(priv) != [False, False, False, False, True]:
        sys.exit(f"FAIL: audit table privileges (select, update, delete, truncate, insert) = {list(priv)}, expected only INSERT")
    cols = [r[0] for r in conn.execute(
        "SELECT attname FROM pg_attribute WHERE attrelid = 'access_audit_logs'::regclass"
        " AND attnum > 0 AND NOT attisdropped ORDER BY attnum").fetchall()]
    checks = [("select_audit", "SELECT * FROM access_audit_logs LIMIT 1")]
    checks += [(f"select_audit.{c}", f'SELECT "{c}" FROM access_audit_logs LIMIT 1') for c in cols]
    checks += [(f"update_audit.{c}", f'UPDATE access_audit_logs SET "{c}" = "{c}"') for c in cols]
    checks += [("delete_audit", "DELETE FROM access_audit_logs"), ("truncate_audit", "TRUNCATE access_audit_logs")]
    for label, sql in checks:
        try:
            with conn.transaction(force_rollback=True):
                conn.execute(sql)
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
            continue
        sys.exit(f"FAIL: {label} unexpectedly succeeded for the app role")
print(f"PASS [4b]: app role can only INSERT into access_audit_logs; SELECT/UPDATE on each of {len(cols)} columns, DELETE and TRUNCATE are 42501 ({len(checks)} cases).")
PY
echo "ALL FIXED VERIFICATION CHECKS PASSED"
