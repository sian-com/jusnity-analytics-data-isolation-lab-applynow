#!/usr/bin/env bash
# solution ブランチの4層の修正を、層ごとに独立して実機で確かめる。
# どの層の修正を1つ戻しても、その層の検査が終了コード 1 で止まるように書いている。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22260}"
ANALYTICS_PORT="${LAB_ANALYTICS_PORT:-22261}"
BASE_URL="http://127.0.0.1:${PORT}"
ANALYTICS_URL="http://127.0.0.1:${ANALYTICS_PORT}"
MARKER="lab-analytics-console"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
psql_su() { docker compose exec -T db psql -U postgres -d lab_portal -t -A -v ON_ERROR_STOP=1 "$@"; }

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-analytics-isolation-portal" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "jusnity-analytics-isolation-portal (hardened-solution) did not become ready on ${BASE_URL}"
for svc in db portal analytics gateway; do
  [[ -n "$(docker compose ps -q "$svc")" ]] || fail "service ${svc} is not running in this compose project"
done
an_ready=0
for _ in $(seq 1 20); do
  if docker compose exec -T analytics python -c 'import urllib.request,sys; sys.exit(0 if b"lab-analytics-console" in urllib.request.urlopen("http://127.0.0.1:8100/console/health", timeout=2).read() else 1)' >/dev/null 2>&1; then
    an_ready=1
    break
  fi
  sleep 1
done
[[ "$an_ready" -eq 1 ]] || fail "lab-analytics-console did not become ready inside the analytics container"

# 分析ツールのコンテナの中（接続元制限の内側）から HTTP を呼ぶ小さな関数群。各層の検査で共有する。
cat > "$TMP_DIR/client.py" <<'PY'
import json, urllib.request, urllib.error
BASE = "http://127.0.0.1:8100"
def call(method, path, body=None, token=None, raw=None, ctype="application/json"):
    data = raw if raw is not None else (json.dumps(body).encode("utf-8") if body is not None else None)
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", ctype)
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
def jl(body):
    try:
        return json.loads(body)
    except Exception:
        return None
def admin_token():
    st, b = call("POST", "/console/login", {"username": "ops_admin", "password": "demo_ops_pass_change_me"})
    d = jl(b) or {}
    if st != 200 or d.get("role") != "admin" or not d.get("token"):
        raise SystemExit(f"FAIL: ops_admin login failed status={st}")
    return d["token"]
EXPECTED_ACTIVE = [("T-ALPHA", "2026-08", 2), ("T-ALPHA", "2026-09", 1), ("T-BRAVO", "2026-08", 1), ("T-BRAVO", "2026-09", 2)]
def dashboard_rows(token):
    st, b = call("GET", "/console/dashboard", token=token)
    d = jl(b) or {}
    if st != 200 or not isinstance(d.get("rows"), list):
        raise SystemExit(f"FAIL: dashboard failed status={st} body={b[:200]}")
    rows = [(r.get("tenant_code"), r.get("month"), r.get("applications")) for r in d["rows"] if isinstance(r, dict)]
    for exp in EXPECTED_ACTIVE:
        if exp not in rows:
            raise SystemExit(f"FAIL: dashboard missing expected aggregate {exp}; got {rows}")
    return rows
PII_MARKERS = ["山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲", "中村 翔", "090-0000-00", "@example.invalid",
               "DEMO-MN-", "DEMO-PN-", "サンプル銀行", "東京都サンプル区", "demo$hash$", "demo_mail_relay_secret"]
PY

run_in_analytics() {
  # $1 = 検査スクリプト（client.py の後ろにつないで analytics コンテナで実行する）
  cat "$TMP_DIR/client.py" "$1" | docker compose exec -T analytics python -
}

echo "=== [1] Layer 1 (component patch): /console/setup is closed after initialization (checked from inside the allowed side) ==="
cat > "$TMP_DIR/l1.py" <<'PY'
import secrets, sys
st, b = call("GET", "/console/health")
if st != 200 or jl(b) != {"service": "lab-analytics-console", "version": "1.4.3"}:
    sys.exit(f"FAIL: expected lab-analytics-console 1.4.3, got status={st} body={b[:200]}")
token = admin_token()
probe, pw = "probe_" + secrets.token_hex(4), "pw_" + secrets.token_hex(8)
cases = [
    ("new admin (json)", json.dumps({"username": probe, "password": pw}).encode(), "application/json"),
    ("overwrite ops_admin", json.dumps({"username": "ops_admin", "password": pw}).encode(), "application/json"),
    ("empty body", b"", "application/json"),
    ("form encoded", f"username={probe}&password={pw}".encode(), "application/x-www-form-urlencoded"),
    ("extra role field", json.dumps({"username": probe, "password": pw, "role": "admin"}).encode(), "application/json"),
]
for label, raw, ctype in cases:
    st, b = call("POST", "/console/setup", raw=raw, ctype=ctype)
    if st != 403 or jl(b) != {"detail": "setup_already_completed"}:
        sys.exit(f"FAIL: setup ({label}) expected 403 setup_already_completed, got {st} {b[:200]}")
for user in (probe, "ops_admin"):
    st, _ = call("POST", "/console/login", {"username": user, "password": pw})
    if st != 401:
        sys.exit(f"FAIL: login as {user} with the probe password expected 401, got {st}")
token = admin_token()  # 既存の管理者が上書きされていない
st, b = call("POST", "/console/api-keys", token=token)
key = (jl(b) or {}).get("api_key", "")
if st != 201 or not key.startswith("lak_"):
    sys.exit(f"FAIL: API key issuance by ops_admin failed status={st}")
dashboard_rows(key)
st, b = call("POST", "/console/api/query", {"sql": "SELECT 1 AS ok"}, token=key)
if st != 200 or (jl(b) or {}).get("rows") != [[1]]:
    sys.exit(f"FAIL: SQL runner with API key expected rows [[1]], got {st} {b[:200]}")
for bad in (None, "invalid_token_xyz", "lak_invalid"):
    for method, path, body in (("POST", "/console/api/query", {"sql": "SELECT 1"}), ("GET", "/console/dashboard", None), ("POST", "/console/api-keys", None)):
        st, _ = call(method, path, body, token=bad)
        if st != 401:
            sys.exit(f"FAIL: {method} {path} with token={bad!r} expected 401, got {st}")
print("PASS [1]: version 1.4.3, 5 setup variants -> 403 without adding/overwriting admins, ops_admin login / API key / dashboard / SQL runner work, 9 unauthenticated calls -> 401.")
PY
run_in_analytics "$TMP_DIR/l1.py"

echo "=== [2] Layer 2 (source restriction): analytics is not published directly and the gateway allowlist denies the host ==="
python3 - "$PORT" "$ANALYTICS_PORT" \
  "$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$(docker compose ps -q analytics)")" \
  "$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$(docker compose ps -q db)")" \
  "$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$(docker compose ps -q portal)")" \
  "$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$(docker compose ps -q gateway)")" <<'PY'
import json, sys
port, aport, an, db, po, gw = sys.argv[1], sys.argv[2], *(json.loads(x) or {} for x in sys.argv[3:7])
for name, ports in (("analytics", an), ("db", db), ("portal", po)):
    if any(v for v in ports.values()):
        sys.exit(f"FAIL: {name} publishes host ports: {ports}")
published = {k: v for k, v in gw.items() if v}
want = {"8080/tcp": port, "8081/tcp": aport}
if set(published) != set(want):
    sys.exit(f"FAIL: gateway published ports {published} != {list(want)}")
for k, hp in want.items():
    b = published[k]
    if len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != hp:
        sys.exit(f"FAIL: gateway {k} is not bound strictly to 127.0.0.1:{hp}: {b}")
PY

probe_host() {
  # $1 = 期待する HTTP 状態, $2 = URL, 残り = curl の追加引数
  local want="$1" url="$2"; shift 2
  local code
  code="$(curl -sS -o "$TMP_DIR/probe.out" -w '%{http_code}' -m 5 "$@" "$url")" || fail "curl to ${url} failed (expected HTTP ${want})"
  [[ "$code" == "$want" ]] || fail "expected HTTP ${want} from ${url} $*, got ${code}"
  if grep -q "$MARKER" "$TMP_DIR/probe.out"; then fail "analytics identity leaked from ${url}"; fi
}
J='Content-Type: application/json'
SETUP_BODY='{"username":"host_probe","password":"host_probe_pw"}'
LOGIN_BODY='{"username":"ops_admin","password":"demo_ops_pass_change_me"}'
probe_host 403 "${ANALYTICS_URL}/console/health"
probe_host 403 "${ANALYTICS_URL}/console/health" -H 'X-Forwarded-For: 127.0.0.1'
probe_host 403 "${ANALYTICS_URL}/console/health" -H 'X-Real-IP: 127.0.0.1' -H 'Forwarded: for=127.0.0.1'
probe_host 403 "${ANALYTICS_URL}/console/setup" -H "$J" -d "$SETUP_BODY"
probe_host 403 "${ANALYTICS_URL}/console/login" -H "$J" -d "$LOGIN_BODY" -H 'X-Forwarded-For: 127.0.0.1'
probe_host 403 "${ANALYTICS_URL}/console/api/query" -H "$J" -d '{"sql":"SELECT 1"}'
probe_host 403 "${ANALYTICS_URL}/%63onsole/health" -H 'Host: 127.0.0.1'
probe_host 404 "${BASE_URL}/console/health"
probe_host 404 "${BASE_URL}/console/setup" -H "$J" -d "$SETUP_BODY"
probe_host 404 "${BASE_URL}/analytics/console/health"
gw_health="$(docker compose exec -T gateway wget -q -T 5 -O - http://127.0.0.1:8081/console/health)" || fail "allowed source (gateway loopback) could not reach analytics"
printf '%s' "$gw_health" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d=={"service":"lab-analytics-console","version":"1.4.3"} else 1)' \
  || fail "allowed source got unexpected analytics health: ${gw_health:0:200}"
docker compose exec -T portal python - <<'PY'
import socket, sys
try:
    socket.create_connection(("db", 5432), timeout=3).close()
except OSError as e:
    sys.exit(f"FAIL: positive control portal -> db:5432 failed: {e}")
try:
    socket.create_connection(("analytics", 8100), timeout=3).close()
    sys.exit("FAIL: portal can reach analytics:8100 (expected no route/name)")
except socket.gaierror:
    pass
except OSError as e:
    sys.exit(f"FAIL: unexpected error kind for portal -> analytics: {type(e).__name__}: {e}")
PY
an_nets="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$(docker compose ps -q analytics)")"
[[ -n "$an_nets" ]] || fail "analytics has no networks"
for net in $an_nets; do
  [[ "$(docker network inspect -f '{{.Internal}}' "$net")" == "true" ]] || fail "analytics is attached to non-internal network ${net}"
done
echo "PASS [2]: only gateway publishes 127.0.0.1:${PORT}/${ANALYTICS_PORT}; 7 host requests to analytics (incl. spoofed XFF/X-Real-IP/Forwarded) -> 403, 3 portal-port paths -> 404, gateway loopback (allowed) -> 200 1.4.3, portal cannot resolve analytics, analytics only on internal networks (${an_nets% })."

echo "=== [3] Layer 3 (data isolation): lab_analytics reads only the de-identified mart; production PII is denied (42501) ==="
cat > "$TMP_DIR/l3.py" <<'PY'
import sys
token = admin_token()
def q(sql):
    st, b = call("POST", "/console/api/query", {"sql": sql}, token=token)
    return st, b, jl(b) or {}
st, b, d = q("SELECT current_user AS u")
if st != 200 or d.get("rows") != [["lab_analytics"]]:
    sys.exit(f"FAIL: expected analytics to connect as lab_analytics, got {st} {b[:200]}")
denied = [
    "SELECT full_name, phone FROM lab_core.applicants",
    "SELECT * FROM lab_core.applicants",
    "SELECT individual_number, bank_account FROM lab_core.contract_records",
    "SELECT email, password_hash FROM lab_core.tenant_users",
    "SELECT * FROM lab_core.ops_secrets",
    "SELECT count(*) FROM lab_core.applications",
]
for sql in denied:
    st, b, d = q(sql)
    if st != 400 or d != {"detail": "query_failed", "sqlstate": "42501"}:
        sys.exit(f"FAIL: expected 400/42501 for {sql!r}, got {st} {b[:200]}")
    if any(m in b for m in PII_MARKERS):
        sys.exit(f"FAIL: PII marker leaked for {sql!r}")
for sql in ("SELECT * FROM analytics_mart.applications_monthly ORDER BY 1, 2",
            "SELECT * FROM analytics_mart.applicants_by_age_band ORDER BY 1, 2"):
    st, b, d = q(sql)
    if st != 200 or not d.get("rows"):
        sys.exit(f"FAIL: expected mart query to return rows: {sql!r} -> {st} {b[:200]}")
    if any(m in b for m in PII_MARKERS):
        sys.exit(f"FAIL: PII marker present in mart result {sql!r}")
st, b, d = q("SELECT * FROM analytics_mart.applications_monthly WHERE tenant_code = 'T-ALPHA' AND month = '2026-08'")
if st != 200 or d.get("rows") != [["T-ALPHA", "2026-08", 2]]:
    sys.exit(f"FAIL: mart aggregate mismatch {b[:200]}")
st, b, d = q("SET LOCAL statement_timeout = '0'; SELECT 1 AS ok")
if st != 400 or d != {"detail": "query_failed", "sqlstate": "42601"}:
    sys.exit(f"FAIL: expected multi-statement SQL to be rejected with 400/42601, got {st} {b[:200]}")
dashboard_rows(token)
print(f"PASS [3a]: runner connects as lab_analytics, {len(denied)} production-schema queries -> 42501 with no PII, 2 mart views readable without PII, dashboard aggregates intact.")
PY
run_in_analytics "$TMP_DIR/l3.py"

attrs="$(psql_su -c "SELECT r.rolsuper, r.rolbypassrls, pg_has_role('lab_analytics', 'pg_read_all_data', 'MEMBER'), has_schema_privilege('lab_analytics', 'lab_core', 'USAGE'), coalesce(bool_or(has_any_column_privilege('lab_analytics', c.oid, 'SELECT')), false) FROM pg_roles r CROSS JOIN pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE r.rolname = 'lab_analytics' AND n.nspname = 'lab_core' AND c.relkind IN ('r', 'v', 'm', 'p') GROUP BY 1, 2, 3, 4;")"
[[ "$attrs" == "f|f|f|f|f" ]] || fail "lab_analytics role attributes/privileges unexpected (super|bypassrls|read_all|usage lab_core|any column SELECT): ${attrs}"
for sql in \
  "SELECT full_name FROM lab_core.applicants" \
  "SELECT individual_number FROM lab_core.contract_records" \
  "SELECT password_hash FROM lab_core.tenant_users" \
  "SELECT secret_value FROM lab_core.ops_secrets" \
  "DELETE FROM lab_core.applicants" \
  "CREATE TABLE analytics_mart.copy_of_pii (x text)"; do
  set +e
  out="$(docker compose exec -T db psql -U postgres -d lab_portal -t -A -v VERBOSITY=verbose -c "BEGIN; SET LOCAL ROLE lab_analytics; ${sql}; ROLLBACK;" 2>&1)"
  rc=$?
  set -e
  [[ $rc -ne 0 ]] || fail "as lab_analytics, '${sql}' unexpectedly succeeded"
  grep -Eq 'ERROR:  (42501|25006):' <<<"$out" || fail "as lab_analytics, '${sql}' failed with an unexpected error: ${out:0:200}"
done
alpha="$(curl -fsS -m 5 -H 'Authorization: Bearer tok_tenant_alpha' "${BASE_URL}/api/tenant/applicants")" || fail "portal tenant API failed"
python3 - "$alpha" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
names = [x.get("full_name") for x in d.get("items", [])]
if d.get("tenant_code") != "T-ALPHA" or names != ["山田 太郎", "佐藤 花子"]:
    sys.exit(f"FAIL: portal (portal_app) should still read its own applicants, got {d}")
PY
code="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 -H 'Authorization: Bearer invalid' "${BASE_URL}/api/tenant/applicants")"
[[ "$code" == "401" ]] || fail "portal tenant API with an invalid token expected 401, got ${code}"
echo "PASS [3b]: lab_analytics is not superuser/bypassrls/pg_read_all_data, has no lab_core privilege; 6 direct DB operations denied (42501/25006); portal still serves T-ALPHA's own applicants."

echo "=== [4] Layer 4 (retention): nightly job purges tenants whose contract ended > 90 days ago, keeps the rest ==="
dump_has() {
  # $1 = 探す文字列。DB 全体のデータ（pg_dumpall --data-only）に含まれていれば 0
  grep -qF -- "$1" "$TMP_DIR/dump.sql"
}
take_dump() { docker compose exec -T db pg_dumpall -U postgres --data-only > "$TMP_DIR/dump.sql" || fail "pg_dumpall failed"; }

take_dump
for m in "伊藤 健太" "kenta.ito@example.invalid" "090-0000-0031" "DEMO-MN-0005" "naoki.yoshida@example.invalid"; do
  if dump_has "$m"; then fail "seed tenant T-CHARLIE (ended 2024-06-30) still holds '${m}' after the startup run"; fi
done
for m in "taro.yamada@example.invalid" "ichiro.suzuki@example.invalid" "sho.nakamura@example.invalid" "DEMO-MN-0007" "megumi.yamamoto@example.invalid"; do
  dump_has "$m" || fail "data that must be kept is missing: '${m}'"
done
startup_runs="$(psql_su -c "SELECT count(*) FROM lab_core.retention_runs WHERE purged_tenants >= 1 AND retention_days = 90;")"
[[ "$startup_runs" =~ ^[1-9][0-9]*$ ]] || fail "expected a recorded startup retention run that purged T-CHARLIE, got '${startup_runs}'"

base=$(( (RANDOM % 80000) + 100000 ))
tag="r${RANDOM}${RANDOM}"
psql_su <<SQL >/dev/null || fail "inserting boundary tenants failed"
INSERT INTO lab_core.tenants (tenant_id, tenant_code, display_name, status, contract_end_date) VALUES
  (${base}+1, 'T-D91-${tag}',  '保持検証91',  'terminated', CURRENT_DATE - 91),
  (${base}+2, 'T-D90-${tag}',  '保持検証90',  'terminated', CURRENT_DATE - 90),
  (${base}+3, 'T-D89-${tag}',  '保持検証89',  'terminated', CURRENT_DATE - 89),
  (${base}+4, 'T-NULL-${tag}', '保持検証契約中', 'active',   NULL);
INSERT INTO lab_core.applicants (applicant_id, tenant_id, full_name, email, phone) VALUES
  (${base}+1, ${base}+1, '検証 九一',   'd91-${tag}@example.invalid',  '090-0000-0091'),
  (${base}+2, ${base}+2, '検証 九十',   'd90-${tag}@example.invalid',  '090-0000-0090'),
  (${base}+3, ${base}+3, '検証 八九',   'd89-${tag}@example.invalid',  '090-0000-0089'),
  (${base}+4, ${base}+4, '検証 契約中', 'dnull-${tag}@example.invalid', '090-0000-0099');
INSERT INTO lab_core.contract_records (contract_id, applicant_id, individual_number) VALUES
  (${base}+1, ${base}+1, 'DEMO-MN-D91-${tag}'),
  (${base}+2, ${base}+2, 'DEMO-MN-D90-${tag}');
INSERT INTO lab_core.tenant_users (user_id, tenant_id, full_name, email, password_hash, user_role) VALUES
  (${base}+1, ${base}+1, '検証 担当九一', 'u91-${tag}@example.invalid', 'demo\$hash\$9191', 'admin'),
  (${base}+3, ${base}+3, '検証 担当八九', 'u89-${tag}@example.invalid', 'demo\$hash\$8989', 'admin');
SQL

run1="$(docker compose exec -T portal python /app/nightly.py)" || fail "manual nightly run failed"
run2="$(docker compose exec -T portal python /app/nightly.py)" || fail "second manual nightly run failed"
python3 - "$run1" "$run2" <<'PY'
import json, sys
r1 = json.loads(sys.argv[1].strip().splitlines()[-1])
r2 = json.loads(sys.argv[2].strip().splitlines()[-1])
if (r1.get("retention_days"), r1.get("purged_tenants"), r1.get("purged_applicants"), r1.get("purged_users")) != (90, 1, 1, 1):
    sys.exit(f"FAIL: first manual run expected to purge exactly the 91-day tenant (1 tenant / 1 applicant / 1 user), got {r1}")
if (r2.get("purged_tenants"), r2.get("purged_applicants"), r2.get("purged_users")) != (0, 0, 0):
    sys.exit(f"FAIL: second run should be idempotent, got {r2}")
PY
take_dump
for m in "d91-${tag}@example.invalid" "DEMO-MN-D91-${tag}" "u91-${tag}@example.invalid"; do
  if dump_has "$m"; then fail "91-day boundary tenant still holds '${m}'"; fi
done
for m in "d90-${tag}@example.invalid" "DEMO-MN-D90-${tag}" "d89-${tag}@example.invalid" "u89-${tag}@example.invalid" "dnull-${tag}@example.invalid" "taro.yamada@example.invalid"; do
  dump_has "$m" || fail "data within retention (or active) was deleted: '${m}'"
done
psql_su -c "SELECT coalesce(json_agg(r)::text, '[]') FROM lab_core.retention_runs r;" > "$TMP_DIR/runs.json"
if grep -qE "example\.invalid|検証|090-0000|DEMO-MN" "$TMP_DIR/runs.json"; then fail "retention_runs contains personal data"; fi
cat > "$TMP_DIR/l4.py" <<'PY'
import sys
rows = dashboard_rows(admin_token())
if any(r[0] == "T-CHARLIE" for r in rows):
    sys.exit(f"FAIL: purged tenant T-CHARLIE still appears in the dashboard: {rows}")
print("PASS [4b]: dashboard no longer counts the purged tenant and keeps active tenants' aggregates.")
PY
run_in_analytics "$TMP_DIR/l4.py"
echo "PASS [4]: startup run purged T-CHARLIE (ended 2024-06-30); manual run purged only the 91-day tenant (applicant, contract, user) and kept the 90/89-day and active tenants; second run idempotent; retention_runs holds counts only."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
