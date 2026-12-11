"""教材用の架空コミュニティサイト（main：脆弱構成）。

データはすべて架空で、実在のサービスの実装を写したものではありません。
"""
import hashlib
import json
import os
from pathlib import Path
from typing import Optional

import psycopg
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import HTMLResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-community-portal-lab"

# 経路ごとの公開範囲の設定。一覧に無い経路は "default" の扱いになる
POLICY = json.loads(Path(__file__).with_name("route_policy.json").read_text(encoding="utf-8"))


def get_conn() -> psycopg.Connection:
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def member_communities(conn: psycopg.Connection, member_id: int) -> list[int]:
    with conn.cursor() as cur:
        cur.execute("SELECT community_id FROM lab_memberships WHERE member_id = %s ORDER BY community_id", (member_id,))
        return [r["community_id"] for r in cur.fetchall()]


def resolve_member(authorization: Optional[str]) -> Optional[dict]:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization.removeprefix("Bearer ").strip()
    if not token or len(token) > 128:
        return None
    token_hash = hashlib.sha256(token.encode("utf-8")).hexdigest()
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT member_id FROM member_sessions WHERE token_sha256 = %s", (token_hash,))
            row = cur.fetchone()
        if not row:
            return None
        return {"member_id": row["member_id"], "communities": member_communities(conn, row["member_id"])}


def route_mode(template: str) -> str:
    if template in POLICY.get("public", []):
        return "public"
    if template in POLICY.get("member_only", []):
        return "member_only"
    return POLICY.get("default", "public")


def enforce_route_policy(request: Request) -> None:
    route = request.scope.get("route")
    template = getattr(route, "path", request.url.path)
    if route_mode(template) != "member_only":
        request.state.member = None
        return
    member = resolve_member(request.headers.get("authorization"))
    if member is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    request.state.member = member


app = FastAPI(
    title="Demo Community Portal",
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
    dependencies=[Depends(enforce_route_policy)],
)

# 表示名が未設定の会員は、登録時の氏名を表示名として表示する仕様
DISPLAY_NAME_SQL = "COALESCE(m.display_name, m.legal_name)"


class DisplayNameIn(BaseModel):
    display_name: str = Field(min_length=1, max_length=40)


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS n FROM lab_members")
        n = cur.fetchone()["n"]
    return {"status": "ok", "service": SERVICE_ID, "variant": "vulnerable-main", "members_seeded": n}


@app.get("/", response_class=HTMLResponse)
def index():
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>デモコミュニティ</title></head>"
        "<body><h1>デモコミュニティ（教材用・架空データ）</h1>"
        "<p>ログインした会員だけが、所属するコミュニティの投稿と会員を見られるサービスという想定です。</p>"
        "</body></html>"
    )


@app.get("/api/me")
def me(request: Request):
    member = request.state.member
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            f"SELECT m.member_id, {DISPLAY_NAME_SQL} AS display_name, m.icon_url FROM lab_members m WHERE m.member_id = %s",
            (member["member_id"],),
        )
        row = cur.fetchone()
    return {**row, "communities": member["communities"]}


@app.put("/api/me/display-name")
def set_display_name(body: DisplayNameIn, request: Request):
    member = request.state.member
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "UPDATE lab_members SET display_name = %s WHERE member_id = %s RETURNING member_id, display_name",
            (body.display_name.strip(), member["member_id"]),
        )
        row = cur.fetchone()
        conn.commit()
    return row


@app.get("/api/communities")
def my_communities(request: Request):
    member = request.state.member
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT community_id, community_name FROM lab_communities WHERE community_id = ANY(%s) ORDER BY community_id",
            (member["communities"],),
        )
        return {"communities": cur.fetchall()}


@app.get("/api/communities/{community_id}/posts")
def community_posts(community_id: int, request: Request):
    member = request.state.member
    if community_id not in member["communities"]:
        raise HTTPException(status_code=403, detail="forbidden_or_not_member")
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            f"""
            SELECT p.post_id, p.author_member_id, {DISPLAY_NAME_SQL} AS author_display_name, p.body_text
            FROM lab_posts p JOIN lab_members m ON m.member_id = p.author_member_id
            WHERE p.community_id = %s ORDER BY p.post_id
            """,
            (community_id,),
        )
        return {"community_id": community_id, "posts": cur.fetchall()}


# 会員一覧（あとから足した機能という教材の仮定）
@app.get("/api/communities/{community_id}/members")
def community_members(community_id: int):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            f"""
            SELECT m.member_id, {DISPLAY_NAME_SQL} AS display_name, m.icon_url
            FROM lab_memberships cm JOIN lab_members m ON m.member_id = cm.member_id
            WHERE cm.community_id = %s ORDER BY m.member_id
            """,
            (community_id,),
        )
        rows = cur.fetchall()
    return {"community_id": community_id, "count": len(rows), "members": rows}


@app.get("/api/communities/{community_id}/members/{member_id}")
def community_member_card(community_id: int, member_id: int):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            f"""
            SELECT m.member_id, {DISPLAY_NAME_SQL} AS display_name, m.icon_url
            FROM lab_memberships cm JOIN lab_members m ON m.member_id = cm.member_id
            WHERE cm.community_id = %s AND cm.member_id = %s
            """,
            (community_id, member_id),
        )
        row = cur.fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="not_found")
    return row
