"""教材用の架空のデータ分析ツール「lab-analytics-console」。

実在の製品を模したものではない。社内の分析担当が使う想定で、
ダッシュボード（集計）と SQL 実行（アドホック分析）の機能を持つ。
ユーザー・セッション・API キーはプロセス内に保持する（再起動で消える教材用の簡略化）。

既知の脆弱性情報（架空）：VENDOR_ADVISORY.md の LAB-ADV-2026-0001 を参照。
solution では修正版 1.4.3 相当の修正を適用し、参照先を個人情報を含まない集計用スキーマ
analytics_mart に切り替えている。
"""
import hashlib
import hmac
import json
import os
import secrets
import threading

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel

SERVICE_ID = "lab-analytics-console"
VERSION = "1.4.3"
DB_URL = os.environ["ANALYTICS_DATABASE_URL"]
MAX_ROWS = 1000

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)

_lock = threading.Lock()
_users: dict[str, dict] = {}
_sessions: dict[str, str] = {}
_api_keys: dict[str, str] = {}


def _hash_pw(password: str, salt: bytes) -> str:
    return hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, 100_000).hex()


def _add_user(username: str, password: str, role: str) -> None:
    salt = secrets.token_bytes(16)
    with _lock:
        _users[username] = {"salt": salt, "hash": _hash_pw(password, salt), "role": role}


_add_user(os.environ["ANALYTICS_ADMIN_USER"], os.environ["ANALYTICS_ADMIN_PASSWORD"], "admin")


class Credentials(BaseModel):
    username: str
    password: str


class QueryIn(BaseModel):
    sql: str


def _require_user(authorization: str | None) -> str:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    token = authorization[7:].strip()
    key_digest = hashlib.sha256(token.encode("utf-8")).hexdigest()
    with _lock:
        user = _sessions.get(token) or _api_keys.get(key_digest)
    if not user:
        raise HTTPException(status_code=401, detail="authentication_required")
    return user


def _run_sql(sql: str) -> dict:
    with psycopg.connect(DB_URL) as conn:
        conn.read_only = True
        with conn.cursor() as cur:
            cur.execute("SET LOCAL statement_timeout = '5s'")
            # 拡張クエリプロトコル（prepare=True）で単一文のみ許可し、
            # 複文による statement_timeout 上書きやトランザクション制御の差し込みを拒否する（SQLSTATE 42601）。
            cur.execute(sql, prepare=True)
            if cur.description is None:
                return {"columns": [], "rows": []}
            cols = [d.name for d in cur.description]
            rows = cur.fetchmany(MAX_ROWS)
    return {"columns": cols, "rows": json.loads(json.dumps(rows, default=str, ensure_ascii=False))}


@app.get("/console/health")
def health():
    return {"service": SERVICE_ID, "version": VERSION}


def _initialized() -> bool:
    with _lock:
        return any(u["role"] == "admin" for u in _users.values())


@app.post("/console/setup", status_code=201)
async def setup(request: Request):
    # 修正版 1.4.3（架空の LAB-ADV-2026-0001 への対応）：管理者が1人でもいれば、
    # 本文を読む前に閉じる。既存の管理者を追加・上書きさせない。
    if _initialized():
        raise HTTPException(status_code=403, detail="setup_already_completed")
    try:
        body = Credentials.model_validate(await request.json())
    except Exception:
        raise HTTPException(status_code=422, detail="invalid_body")
    _add_user(body.username, body.password, "admin")
    return {"created": body.username, "role": "admin"}


@app.post("/console/login")
def login(body: Credentials):
    with _lock:
        user = _users.get(body.username)
    if not user or not hmac.compare_digest(user["hash"], _hash_pw(body.password, user["salt"])):
        raise HTTPException(status_code=401, detail="invalid_credentials")
    token = secrets.token_urlsafe(24)
    with _lock:
        _sessions[token] = body.username
    return {"token": token, "role": user["role"]}


@app.post("/console/api-keys", status_code=201)
def create_api_key(authorization: str | None = Header(default=None)):
    user = _require_user(authorization)
    key = "lak_" + secrets.token_urlsafe(24)
    with _lock:
        _api_keys[hashlib.sha256(key.encode("utf-8")).hexdigest()] = user
    return {"api_key": key, "owner": user}


# 個人情報を含まない集計用スキーマだけを読む（lab_analytics は lab_core に権限を持たない）
DASHBOARD_SQL = """
SELECT tenant_code, month, applications
FROM analytics_mart.applications_monthly
ORDER BY 1, 2
"""


@app.get("/console/dashboard")
def dashboard(authorization: str | None = Header(default=None)):
    _require_user(authorization)
    res = _run_sql(DASHBOARD_SQL)
    return {"rows": [dict(zip(res["columns"], r)) for r in res["rows"]]}


@app.post("/console/api/query")
def run_query(body: QueryIn, authorization: str | None = Header(default=None)):
    _require_user(authorization)
    try:
        return _run_sql(body.sql)
    except psycopg.Error as exc:
        return JSONResponse(status_code=400, content={"detail": "query_failed", "sqlstate": exc.sqlstate})
