"""教材用の架空コミュニティサイト（solution：多層修正済み）。

データはすべて架空で、実在のサービスの実装を写したものではありません。

層1 コード：会員一覧・会員カードでログインと所属コミュニティを確かめる
層2 構成・設定：経路の公開範囲は既定で拒否（公開する経路だけを route_policy.json に明示）
層3 データ・仕様：表示名が未設定でも登録時の氏名を出さず、設定を求める
層4 運用・監査記録：会員情報へのアクセスを、個人情報とトークンを含めずに追記専用の表へ記録する
"""
import hashlib
import json
import logging
import os
import re
from pathlib import Path
from typing import Optional

import psycopg
from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, ConfigDict, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-community-portal-lab"
logger = logging.getLogger("portal_app")

NO_STORE = {"Cache-Control": "no-store"}
VALID_MODES = ("public", "member_only")


def load_policy() -> dict:
    raw = json.loads(Path(__file__).with_name("route_policy.json").read_text(encoding="utf-8"))
    default = raw.get("default")
    # 不明な値・書き損じは公開にせず、ログイン必須に倒す
    if default not in VALID_MODES:
        default = "member_only"
    return {
        "default": default,
        "public": frozenset(raw.get("public", [])),
        "member_only": frozenset(raw.get("member_only", [])),
    }


POLICY = load_policy()


def get_conn() -> psycopg.Connection:
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def route_template(request: Request) -> str:
    route = request.scope.get("route")
    return getattr(route, "path", None) or "unmatched"


ID_RE = re.compile(r"[0-9]{1,12}")


def target_ref(request: Request) -> str:
    # 型の検証より前にも呼ばれるため、経路パラメータは数字だけのときに記録し、それ以外は invalid に置き換える
    params = request.path_params or {}
    ref = ",".join(
        f"{k}={params[k]}" if ID_RE.fullmatch(str(params[k])) else f"{k}=invalid" for k in sorted(params)
    ) or "-"
    return ref[:160]


def record_audit(request: Request, actor_member_id: Optional[int], decision: str, returned_count: int) -> None:
    # 記録するのは会員ID・経路・対象のID・判定・件数だけ（氏名・連絡先・トークンは入れない）
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            INSERT INTO access_audit_logs (actor_member_id, endpoint_kind, target_ref, decision, returned_count)
            VALUES (%s, %s, %s, %s, %s)
            """,
            (actor_member_id, route_template(request)[:120], target_ref(request), decision, returned_count),
        )
        conn.commit()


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
    if template in POLICY["public"]:
        return "public"
    if template in POLICY["member_only"]:
        return "member_only"
    return POLICY["default"]


def unauthenticated() -> HTTPException:
    return HTTPException(status_code=401, detail="authentication_required", headers=NO_STORE)


def forbidden() -> HTTPException:
    return HTTPException(status_code=403, detail="forbidden_or_not_member", headers=NO_STORE)


def enforce_route_policy(request: Request) -> None:
    """層2：すべての経路に掛かる既定の判定。公開と明示した経路以外はログイン必須。"""
    if route_mode(route_template(request)) == "public":
        request.state.member = None
        return
    member = resolve_member(request.headers.get("authorization"))
    if member is None:
        record_audit(request, None, "denied_unauthenticated", 0)
        raise unauthenticated()
    request.state.member = member


app = FastAPI(
    title="Demo Community Portal",
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
    dependencies=[Depends(enforce_route_policy)],
)


@app.exception_handler(psycopg.Error)
async def handle_db_error(_request: Request, exc: psycopg.Error):
    logger.error("database error sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
    return JSONResponse(status_code=500, content={"detail": "internal_server_error"})


def require_member(request: Request) -> dict:
    """層1：会員情報を返す処理は、全体の設定に頼らず自分でもログインを確かめる。"""
    member = getattr(request.state, "member", None) or resolve_member(request.headers.get("authorization"))
    if member is None:
        record_audit(request, None, "denied_unauthenticated", 0)
        raise unauthenticated()
    return member


def require_community_member(request: Request, community_id: int) -> dict:
    member = require_member(request)
    if community_id not in member["communities"]:
        record_audit(request, member["member_id"], "denied_forbidden", 0)
        raise forbidden()
    return member


class PublicMemberOut(BaseModel):
    """層3：一覧・カードで返してよい項目だけ。表示名が未設定なら null（登録時の氏名は使わない）。"""
    model_config = ConfigDict(extra="forbid")
    member_id: int
    display_name: Optional[str]
    icon_url: Optional[str]


class DisplayNameIn(BaseModel):
    display_name: str = Field(min_length=1, max_length=40)


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS n FROM lab_members")
        n = cur.fetchone()["n"]
    return {"status": "ok", "service": SERVICE_ID, "variant": "hardened-solution", "members_seeded": n}


@app.get("/", response_class=HTMLResponse)
def index():
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>デモコミュニティ</title></head>"
        "<body><h1>デモコミュニティ（教材用・架空データ）</h1>"
        "<p>ログインした会員だけが、所属するコミュニティの投稿と会員を見られるサービスという想定です。</p>"
        "</body></html>"
    )


@app.get("/api/me")
def me(request: Request, response: Response):
    response.headers.update(NO_STORE)
    member = require_member(request)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT member_id, display_name, icon_url FROM lab_members WHERE member_id = %s", (member["member_id"],))
        row = cur.fetchone()
    return {
        **PublicMemberOut(**row).model_dump(),
        "display_name_required": row["display_name"] is None,
        "communities": member["communities"],
    }


@app.put("/api/me/display-name")
def set_display_name(body: DisplayNameIn, request: Request, response: Response):
    response.headers.update(NO_STORE)
    member = require_member(request)
    name = body.display_name.strip()
    if not name:
        raise HTTPException(status_code=422, detail="display_name_empty")
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "UPDATE lab_members SET display_name = %s WHERE member_id = %s RETURNING member_id, display_name",
            (name, member["member_id"]),
        )
        row = cur.fetchone()
        conn.commit()
    return {**row, "display_name_required": False}


@app.get("/api/communities")
def my_communities(request: Request):
    member = require_member(request)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT community_id, community_name FROM lab_communities WHERE community_id = ANY(%s) ORDER BY community_id",
            (member["communities"],),
        )
        return {"communities": cur.fetchall()}


@app.get("/api/communities/{community_id}/posts")
def community_posts(community_id: int, request: Request):
    member = require_member(request)
    if community_id not in member["communities"]:
        raise forbidden()
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT p.post_id, p.author_member_id, m.display_name AS author_display_name, p.body_text
            FROM lab_posts p JOIN lab_members m ON m.member_id = p.author_member_id
            WHERE p.community_id = %s ORDER BY p.post_id
            """,
            (community_id,),
        )
        return {"community_id": community_id, "posts": cur.fetchall()}


@app.get("/api/communities/{community_id}/members")
def community_members(community_id: int, request: Request, response: Response):
    response.headers.update(NO_STORE)
    member = require_community_member(request, community_id)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT m.member_id, m.display_name, m.icon_url
            FROM lab_memberships cm JOIN lab_members m ON m.member_id = cm.member_id
            WHERE cm.community_id = %s ORDER BY m.member_id
            """,
            (community_id,),
        )
        rows = [PublicMemberOut(**r).model_dump() for r in cur.fetchall()]
    record_audit(request, member["member_id"], "allowed", len(rows))
    return {"community_id": community_id, "count": len(rows), "members": rows}


@app.get("/api/communities/{community_id}/members/{member_id}")
def community_member_card(community_id: int, member_id: int, request: Request, response: Response):
    response.headers.update(NO_STORE)
    viewer = require_community_member(request, community_id)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT m.member_id, m.display_name, m.icon_url
            FROM lab_memberships cm JOIN lab_members m ON m.member_id = cm.member_id
            WHERE cm.community_id = %s AND cm.member_id = %s
            """,
            (community_id, member_id),
        )
        row = cur.fetchone()
    if not row:
        # 別コミュニティの会員かどうかを区別させない
        record_audit(request, viewer["member_id"], "denied_forbidden", 0)
        raise forbidden()
    record_audit(request, viewer["member_id"], "allowed", 1)
    return PublicMemberOut(**row).model_dump()
