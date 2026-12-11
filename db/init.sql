-- 教材用の架空データベース初期化スクリプト（solution：列と操作まで絞った最小権限・追記専用の監査ログ）
-- データはすべて架空です。実在の人物・団体とは関係ありません。

CREATE ROLE portal_app WITH
    LOGIN
    PASSWORD 'portal_app_demo_pass'
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOINHERIT
    NOREPLICATION
    NOBYPASSRLS;

REVOKE ALL ON DATABASE community_portal FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE community_portal TO portal_app;
GRANT USAGE ON SCHEMA public TO portal_app;

CREATE TABLE lab_communities (
    community_id INTEGER PRIMARY KEY,
    community_name TEXT NOT NULL
);

INSERT INTO lab_communities (community_id, community_name) VALUES
    (101, 'サンプル読書会コミュニティ'),
    (102, 'サンプル料理研究コミュニティ'),
    (103, 'サンプル写真散歩コミュニティ');

-- 登録情報（legal_name 以降は登録時の情報で、会員一覧に出す想定のない項目）
CREATE TABLE lab_members (
    member_id INTEGER PRIMARY KEY,
    display_name TEXT,
    icon_url TEXT,
    legal_name TEXT NOT NULL,
    email TEXT NOT NULL,
    phone TEXT NOT NULL,
    home_address TEXT NOT NULL
);

INSERT INTO lab_members (member_id, display_name, icon_url, legal_name, email, phone, home_address) VALUES
    (1001, 'たろう', 'https://icons.example.invalid/u/1001.png', '山田 太郎', 'taro.yamada@example.invalid', '090-0000-0011', '東京都サンプル区1-1-1'),
    (1002, NULL, 'https://icons.example.invalid/u/1002.png', '佐藤 花子', 'hanako.sato@example.invalid', '090-0000-0012', '東京都サンプル区2-2-2'),
    (1003, 'いちろう', 'https://icons.example.invalid/u/1003.png', '鈴木 一郎', 'ichiro.suzuki@example.invalid', '090-0000-0013', '東京都サンプル区3-3-3'),
    (1004, NULL, 'https://icons.example.invalid/u/1004.png', '伊藤 美咲', 'misaki.ito@example.invalid', '090-0000-0014', '東京都サンプル区4-4-4'),
    (1005, 'けんた', 'https://icons.example.invalid/u/1005.png', '渡辺 健太', 'kenta.watanabe@example.invalid', '090-0000-0015', '東京都サンプル区5-5-5'),
    (1006, NULL, 'https://icons.example.invalid/u/1006.png', '中村 彩', 'aya.nakamura@example.invalid', '090-0000-0016', '東京都サンプル区6-6-6');

CREATE TABLE lab_memberships (
    community_id INTEGER NOT NULL REFERENCES lab_communities(community_id),
    member_id INTEGER NOT NULL REFERENCES lab_members(member_id),
    PRIMARY KEY (community_id, member_id)
);

INSERT INTO lab_memberships (community_id, member_id) VALUES
    (101, 1001), (101, 1002), (101, 1003),
    (102, 1003), (102, 1004), (102, 1005),
    (103, 1006);

-- ログイン済みセッション（教材用の固定トークンを SHA-256 で保管）
CREATE TABLE member_sessions (
    token_sha256 TEXT PRIMARY KEY CHECK (char_length(token_sha256) = 64),
    member_id INTEGER NOT NULL REFERENCES lab_members(member_id)
);

INSERT INTO member_sessions (token_sha256, member_id) VALUES
    (encode(sha256('demo_tok_member_yamada'::bytea), 'hex'), 1001),
    (encode(sha256('demo_tok_member_sato'::bytea), 'hex'), 1002),
    (encode(sha256('demo_tok_member_watanabe'::bytea), 'hex'), 1005),
    (encode(sha256('demo_tok_member_nakamura'::bytea), 'hex'), 1006);

CREATE TABLE lab_posts (
    post_id INTEGER PRIMARY KEY,
    community_id INTEGER NOT NULL REFERENCES lab_communities(community_id),
    author_member_id INTEGER NOT NULL REFERENCES lab_members(member_id),
    body_text TEXT NOT NULL
);

INSERT INTO lab_posts (post_id, community_id, author_member_id, body_text) VALUES
    (501, 101, 1001, '今月の課題図書の感想をこちらに書いてください。'),
    (502, 101, 1002, '次回の読書会は第3土曜日の午後に開きます。'),
    (503, 102, 1004, '季節の野菜を使った作り置きの献立を共有します。'),
    (504, 102, 1005, '来週の料理会は材料費を各自負担でお願いします。');

-- 会員情報へのアクセスを照合するための監査ログ（アプリは追記だけができる）
CREATE TABLE access_audit_logs (
    log_id SERIAL PRIMARY KEY,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    actor_member_id INTEGER,
    endpoint_kind TEXT NOT NULL CHECK (char_length(endpoint_kind) BETWEEN 1 AND 120),
    target_ref TEXT NOT NULL CHECK (char_length(target_ref) BETWEEN 1 AND 160),
    decision TEXT NOT NULL CHECK (decision IN ('allowed', 'denied_unauthenticated', 'denied_forbidden')),
    returned_count INTEGER NOT NULL DEFAULT 0 CHECK (returned_count >= 0)
);

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

-- 応答に使う列だけを読める。登録時の氏名・メール・電話・住所（legal_name, email, phone, home_address）は読めない
GRANT SELECT (community_id, community_name) ON lab_communities TO portal_app;
GRANT SELECT (member_id, display_name, icon_url) ON lab_members TO portal_app;
GRANT UPDATE (display_name) ON lab_members TO portal_app;
GRANT SELECT (community_id, member_id) ON lab_memberships TO portal_app;
GRANT SELECT (token_sha256, member_id) ON member_sessions TO portal_app;
GRANT SELECT (post_id, community_id, author_member_id, body_text) ON lab_posts TO portal_app;

-- 監査ログは追記（INSERT）のみ。アプリロールからの閲覧・更新・削除は拒否する
GRANT INSERT (actor_member_id, endpoint_kind, target_ref, decision, returned_count) ON access_audit_logs TO portal_app;
GRANT USAGE ON SEQUENCE access_audit_logs_log_id_seq TO portal_app;
