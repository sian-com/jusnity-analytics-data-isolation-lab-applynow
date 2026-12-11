"""採用管理ポータル（架空）の夜間バッチ。

起動時に1回と、その後 LAB_JOB_INTERVAL_SECONDS ごとに main.py から呼ばれる。
手動では `python /app/nightly.py` で実行できる（結果を JSON で1行出す）。

main ブランチでは個人情報の保管期間が定められておらず、利用を終えた企業・団体の
応募者・契約者・企業ユーザーの情報は削除されないまま残り続ける。
"""
import json
import os

import psycopg

DATABASE_URL = os.environ["DATABASE_URL"]


def run_nightly() -> dict:
    with psycopg.connect(DATABASE_URL) as conn:
        applicants = conn.execute("SELECT count(*) FROM lab_core.applicants").fetchone()[0]
        terminated = conn.execute(
            "SELECT count(*) FROM lab_core.tenants WHERE status = 'terminated'"
        ).fetchone()[0]
    # 保管期間の定めがないため、ここでは件数を数えるだけで何も削除しない
    return {
        "job": "nightly",
        "applicants_total": applicants,
        "terminated_tenants": terminated,
        "purged_tenants": 0,
    }


if __name__ == "__main__":
    print(json.dumps(run_nightly(), ensure_ascii=False))
