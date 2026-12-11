"""採用管理ポータル（架空）の夜間バッチ。

起動時に1回と、その後 LAB_JOB_INTERVAL_SECONDS ごとに main.py から呼ばれる。
手動では `python /app/nightly.py` で実行できる（結果を JSON で1行出す）。

solution ブランチの保管期間（教材用に決めた値）：
  契約終了日 contract_end_date から 90 日を超えて経過した（contract_end_date < CURRENT_DATE - 90）
  企業・団体の、応募者・契約者（contract_records）・応募（applications）・企業ユーザーを削除する。
  契約中（contract_end_date が NULL）と、終了から 90 日以内の企業のデータは残す。
  実行のたびに lab_core.retention_runs へ件数だけを記録する（氏名などの個人情報は書かない）。
"""
import json
import os

import psycopg

DATABASE_URL = os.environ["DATABASE_URL"]
RETENTION_DAYS = 90


def run_nightly() -> dict:
    # 1つのトランザクションで削除と記録を行う（途中で失敗したら何も消さない）
    with psycopg.connect(DATABASE_URL) as conn:
        expired = [
            r[0]
            for r in conn.execute(
                "SELECT tenant_id FROM lab_core.tenants "
                "WHERE contract_end_date IS NOT NULL AND contract_end_date < CURRENT_DATE - %s::int "
                "ORDER BY tenant_id FOR UPDATE",
                (RETENTION_DAYS,),
            ).fetchall()
        ]
        purged_applicants = purged_users = purged_tenants = 0
        if expired:
            # contract_records と applications は applicants の削除に連動して消える（ON DELETE CASCADE）
            purged_applicants = conn.execute(
                "DELETE FROM lab_core.applicants WHERE tenant_id = ANY(%s)", (expired,)
            ).rowcount
            purged_users = conn.execute(
                "DELETE FROM lab_core.tenant_users WHERE tenant_id = ANY(%s)", (expired,)
            ).rowcount
            purged_tenants = conn.execute(
                "UPDATE lab_core.tenants SET purged_at = now(), api_token_sha256 = NULL "
                "WHERE tenant_id = ANY(%s) AND purged_at IS NULL",
                (expired,),
            ).rowcount
        conn.execute(
            "INSERT INTO lab_core.retention_runs "
            "(retention_days, expired_tenants, purged_tenants, purged_applicants, purged_users) "
            "VALUES (%s, %s, %s, %s, %s)",
            (RETENTION_DAYS, len(expired), purged_tenants, purged_applicants, purged_users),
        )
    return {
        "job": "nightly",
        "retention_days": RETENTION_DAYS,
        "expired_tenants": len(expired),
        "purged_tenants": purged_tenants,
        "purged_applicants": purged_applicants,
        "purged_users": purged_users,
    }


if __name__ == "__main__":
    print(json.dumps(run_nightly(), ensure_ascii=False))
