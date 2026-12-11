"""教材用の採用管理ポータル（架空）。

応募者・契約者・企業ユーザーの個人情報を本番スキーマ lab_core に持つ。
利用企業は自社の応募者だけを API で見られる（正常系）。
"""
import hashlib
import json
import os
import threading
import time
from contextlib import asynccontextmanager

import psycopg
from fastapi import FastAPI, Header, HTTPException

from nightly import run_nightly

SERVICE_ID = "jusnity-analytics-isolation-portal"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]
JOB_INTERVAL_SECONDS = int(os.environ.get("LAB_JOB_INTERVAL_SECONDS", "3600"))


def _job_loop(stop: threading.Event) -> None:
    while not stop.wait(JOB_INTERVAL_SECONDS):
        try:
            print(json.dumps(run_nightly(), ensure_ascii=False), flush=True)
        except Exception as exc:  # noqa: BLE001 - 定期実行は止めずに記録だけ残す
            print(f"nightly job failed: {type(exc).__name__}", flush=True)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    # 起動時に夜間バッチを1回実行してから受け付けを始める
    last_exc = None
    for _ in range(30):
        try:
            print(json.dumps(run_nightly(), ensure_ascii=False), flush=True)
            break
        except psycopg.OperationalError as exc:
            last_exc = exc
            time.sleep(1)
    else:
        raise RuntimeError("database is not reachable") from last_exc
    stop = threading.Event()
    threading.Thread(target=_job_loop, args=(stop,), daemon=True).start()
    yield
    stop.set()


app = FastAPI(lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)


@app.get("/ready")
def ready():
    with psycopg.connect(DATABASE_URL) as conn:
        tenants = conn.execute("SELECT count(*) FROM lab_core.tenants").fetchone()[0]
    return {"service": SERVICE_ID, "variant": VARIANT, "tenants": tenants}


@app.get("/api/tenant/applicants")
def tenant_applicants(authorization: str | None = Header(default=None)):
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    digest = hashlib.sha256(authorization[7:].strip().encode("utf-8")).hexdigest()
    with psycopg.connect(DATABASE_URL) as conn:
        tenant = conn.execute(
            "SELECT tenant_id, tenant_code FROM lab_core.tenants "
            "WHERE api_token_sha256 = %s AND status = 'active'",
            (digest,),
        ).fetchone()
        if tenant is None:
            raise HTTPException(status_code=401, detail="authentication_required")
        rows = conn.execute(
            "SELECT applicant_id, full_name, email, phone FROM lab_core.applicants "
            "WHERE tenant_id = %s ORDER BY applicant_id",
            (tenant[0],),
        ).fetchall()
    return {
        "tenant_code": tenant[1],
        "items": [
            {"applicant_id": r[0], "full_name": r[1], "email": r[2], "phone": r[3]}
            for r in rows
        ],
    }
