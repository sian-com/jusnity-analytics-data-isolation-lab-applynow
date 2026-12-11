-- 教材用の架空データ。実在の人物・会社・番号ではありません。
-- 本番スキーマ lab_core：採用管理ポータルの応募者・契約者・企業ユーザーの個人情報を持つ。

CREATE ROLE portal_app LOGIN PASSWORD 'portal_app_demo_pass';
CREATE ROLE lab_analytics LOGIN PASSWORD 'lab_analytics_demo_pass';

CREATE SCHEMA lab_core AUTHORIZATION postgres;

CREATE TABLE lab_core.tenants (
    tenant_id          integer PRIMARY KEY,
    tenant_code        text UNIQUE NOT NULL,
    display_name       text NOT NULL,
    status             text NOT NULL CHECK (status IN ('active', 'terminated')),
    contract_end_date  date,
    api_token_sha256   text UNIQUE,
    purged_at          timestamptz
);

-- 企業ユーザー（利用企業の採用担当者）
CREATE TABLE lab_core.tenant_users (
    user_id        integer PRIMARY KEY,
    tenant_id      integer NOT NULL REFERENCES lab_core.tenants (tenant_id),
    full_name      text NOT NULL,
    email          text NOT NULL,
    password_hash  text NOT NULL,
    user_role      text NOT NULL
);

-- 応募者
CREATE TABLE lab_core.applicants (
    applicant_id    integer PRIMARY KEY,
    tenant_id       integer NOT NULL REFERENCES lab_core.tenants (tenant_id),
    full_name       text NOT NULL,
    full_name_kana  text,
    email           text,
    phone           text,
    birth_date      date,
    gender          text,
    address         text,
    occupation      text,
    created_at      timestamptz NOT NULL DEFAULT now()
);

-- 雇用契約を結んだ方（契約者）の情報
CREATE TABLE lab_core.contract_records (
    contract_id            integer PRIMARY KEY,
    applicant_id           integer NOT NULL REFERENCES lab_core.applicants (applicant_id) ON DELETE CASCADE,
    individual_number      text,
    bank_account           text,
    pension_number         text,
    residence_card_number  text
);

-- 応募（集計の元になる行。個人を直接識別する項目は持たない）
CREATE TABLE lab_core.applications (
    application_id  integer PRIMARY KEY,
    applicant_id    integer NOT NULL REFERENCES lab_core.applicants (applicant_id) ON DELETE CASCADE,
    tenant_id       integer NOT NULL REFERENCES lab_core.tenants (tenant_id),
    applied_on      date NOT NULL,
    stage           text NOT NULL
);

INSERT INTO lab_core.tenants (tenant_id, tenant_code, display_name, status, contract_end_date, api_token_sha256) VALUES
    (1, 'T-ALPHA',   'サンプル外食株式会社', 'active',     NULL,                 encode(sha256('tok_tenant_alpha'::bytea), 'hex')),
    (2, 'T-BRAVO',   'サンプル小売株式会社', 'active',     NULL,                 encode(sha256('tok_tenant_bravo'::bytea), 'hex')),
    (3, 'T-CHARLIE', 'サンプル物流株式会社', 'terminated', DATE '2024-06-30',    NULL),
    (4, 'T-DELTA',   'サンプル介護株式会社', 'terminated', CURRENT_DATE - 30,    NULL);

INSERT INTO lab_core.tenant_users (user_id, tenant_id, full_name, email, password_hash, user_role) VALUES
    (11, 1, '小林 由美', 'yumi.kobayashi@example.invalid', 'demo$hash$0011', 'admin'),
    (21, 2, '加藤 誠',   'makoto.kato@example.invalid',    'demo$hash$0021', 'admin'),
    (31, 3, '吉田 直樹', 'naoki.yoshida@example.invalid',  'demo$hash$0031', 'admin'),
    (41, 4, '山本 恵',   'megumi.yamamoto@example.invalid', 'demo$hash$0041', 'admin');

INSERT INTO lab_core.applicants (applicant_id, tenant_id, full_name, full_name_kana, email, phone, birth_date, gender, address, occupation) VALUES
    (1, 1, '山田 太郎', 'ヤマダ タロウ', 'taro.yamada@example.invalid',    '090-0000-0011', DATE '1990-04-01', '男性', '東京都サンプル区1-1-1', '会社員'),
    (2, 1, '佐藤 花子', 'サトウ ハナコ', 'hanako.sato@example.invalid',    '090-0000-0012', DATE '1995-08-15', '女性', '東京都サンプル区2-2-2', '学生'),
    (3, 2, '鈴木 一郎', 'スズキ イチロウ', 'ichiro.suzuki@example.invalid', '090-0000-0021', DATE '1988-12-03', '男性', '東京都サンプル区3-3-3', 'パート'),
    (4, 2, '高橋 美咲', 'タカハシ ミサキ', 'misaki.takahashi@example.invalid', '090-0000-0022', DATE '2001-02-20', '女性', '東京都サンプル区4-4-4', '学生'),
    (5, 3, '伊藤 健太', 'イトウ ケンタ', 'kenta.ito@example.invalid',      '090-0000-0031', DATE '1992-06-30', '男性', '東京都サンプル区5-5-5', 'アルバイト'),
    (6, 3, '渡辺 彩',   'ワタナベ アヤ', 'aya.watanabe@example.invalid',   '090-0000-0032', DATE '1999-10-10', '女性', '東京都サンプル区6-6-6', '学生'),
    (7, 4, '中村 翔',   'ナカムラ ショウ', 'sho.nakamura@example.invalid', '090-0000-0041', DATE '1985-01-25', '男性', '東京都サンプル区7-7-7', '会社員');

INSERT INTO lab_core.contract_records (contract_id, applicant_id, individual_number, bank_account, pension_number, residence_card_number) VALUES
    (101, 1, 'DEMO-MN-0001', 'サンプル銀行 普通 0000001', 'DEMO-PN-0001', NULL),
    (103, 3, 'DEMO-MN-0003', 'サンプル銀行 普通 0000003', 'DEMO-PN-0003', NULL),
    (105, 5, 'DEMO-MN-0005', 'サンプル銀行 普通 0000005', 'DEMO-PN-0005', 'DEMO-RC-0005'),
    (107, 7, 'DEMO-MN-0007', 'サンプル銀行 普通 0000007', 'DEMO-PN-0007', NULL);

INSERT INTO lab_core.applications (application_id, applicant_id, tenant_id, applied_on, stage) VALUES
    (1001, 1, 1, DATE '2026-08-03', 'interview'),
    (1002, 2, 1, DATE '2026-08-17', 'applied'),
    (1003, 1, 1, DATE '2026-09-02', 'offer'),
    (1004, 3, 2, DATE '2026-08-21', 'applied'),
    (1005, 4, 2, DATE '2026-09-05', 'interview'),
    (1006, 3, 2, DATE '2026-09-12', 'offer'),
    (1007, 5, 3, DATE '2024-05-10', 'hired'),
    (1008, 6, 3, DATE '2024-05-22', 'applied'),
    (1009, 7, 4, DATE '2026-06-14', 'hired');

-- 架空の運用秘密（分析ツールから読めてはいけない例）
CREATE TABLE lab_core.ops_secrets (
    secret_key    text PRIMARY KEY,
    secret_value  text NOT NULL
);
INSERT INTO lab_core.ops_secrets VALUES ('mail_relay_password', 'demo_mail_relay_secret_do_not_use');

-- 夜間バッチの実行記録（件数のみ。個人情報は書かない）
CREATE TABLE lab_core.retention_runs (
    run_id             bigserial PRIMARY KEY,
    run_at             timestamptz NOT NULL DEFAULT now(),
    retention_days     integer NOT NULL CHECK (retention_days > 0),
    expired_tenants    integer NOT NULL CHECK (expired_tenants >= 0),
    purged_tenants     integer NOT NULL CHECK (purged_tenants >= 0),
    purged_applicants  integer NOT NULL CHECK (purged_applicants >= 0),
    purged_users       integer NOT NULL CHECK (purged_users >= 0)
);

-- ポータル本体の接続ロール（運用秘密 ops_secrets には権限なし）
GRANT USAGE ON SCHEMA lab_core TO portal_app;
GRANT SELECT ON lab_core.tenants, lab_core.tenant_users, lab_core.applicants,
                lab_core.contract_records, lab_core.applications TO portal_app;
GRANT UPDATE (purged_at, api_token_sha256) ON lab_core.tenants TO portal_app;
GRANT DELETE ON lab_core.tenant_users, lab_core.applicants,
                lab_core.contract_records, lab_core.applications TO portal_app;
GRANT INSERT ON lab_core.retention_runs TO portal_app;
GRANT USAGE ON SEQUENCE lab_core.retention_runs_run_id_seq TO portal_app;

-- 分析ツール専用の集計用スキーマ：個人を直接識別する項目を持たない集計ビューだけを置く。
-- ビューは所有者（postgres）の権限で lab_core を読むため、lab_analytics には lab_core の権限を与えない。
CREATE SCHEMA analytics_mart AUTHORIZATION postgres;

CREATE VIEW analytics_mart.applications_monthly AS
SELECT t.tenant_code, to_char(a.applied_on, 'YYYY-MM') AS month, count(*)::int AS applications
FROM lab_core.applications a
JOIN lab_core.tenants t ON t.tenant_id = a.tenant_id
GROUP BY 1, 2;

CREATE VIEW analytics_mart.applicants_by_age_band AS
SELECT t.tenant_code,
       (date_part('year', age(CURRENT_DATE, a.birth_date))::int / 10) * 10 AS age_band,
       count(*)::int AS applicants
FROM lab_core.applicants a
JOIN lab_core.tenants t ON t.tenant_id = a.tenant_id
WHERE a.birth_date IS NOT NULL
GROUP BY 1, 2;

-- 分析ツールの接続ロール：集計用スキーマの SELECT だけ。lab_core（個人情報・運用秘密）には何も与えない。
REVOKE ALL ON SCHEMA lab_core FROM lab_analytics;
REVOKE ALL ON ALL TABLES IN SCHEMA lab_core FROM lab_analytics;
GRANT USAGE ON SCHEMA analytics_mart TO lab_analytics;
GRANT SELECT ON analytics_mart.applications_monthly, analytics_mart.applicants_by_age_band TO lab_analytics;
ALTER ROLE lab_analytics SET default_transaction_read_only = on;
ALTER ROLE lab_analytics SET statement_timeout = '5s';
