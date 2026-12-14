-- 架空の認証局「Lab Example CA」の発行台帳（教材用の架空データ）
-- 実在の認証局・発行局・証明書・シリアル番号とは関係ありません。
-- 時刻はすべて UTC（YYYY-MM-DDTHH:MM:SSZ）で保存し、文字列の大小で比較できる形にそろえています。
-- シリアル番号の16進は、台帳の既存分は先頭に 0 を付けた形（例 0327…）のこともあり、新しく発行した分は 0 を付けない形で記録します（同じ番号かどうかは数値で判断します）。

CREATE TABLE rng_environments (
    env_key       TEXT PRIMARY KEY,
    description   TEXT NOT NULL,
    affected      INTEGER NOT NULL,          -- 1 = 起動時刻を初期値にした生成器を使っていた発行環境
    remediated_at TEXT                       -- 生成器を入れ替えた時刻（環境ごとに違う）
);

INSERT INTO rng_environments VALUES
    ('env-tls',   'TLS サーバー証明書の発行環境',          1, '2026-11-05T10:57:00Z'),
    ('env-smime', 'S/MIME 証明書の発行環境',               1, '2026-11-05T13:00:00Z'),
    ('env-ev',    'EV 証明書の発行環境（別の発行の仕組み）', 0, NULL);

CREATE TABLE issuers (
    issuer_key   TEXT PRIMARY KEY,
    display_name TEXT NOT NULL,
    cert_type    TEXT NOT NULL,              -- 'tls' または 'smime'
    env_key      TEXT NOT NULL REFERENCES rng_environments(env_key),
    status       TEXT NOT NULL               -- 'issuing'（発行中） / 'retired'（新規発行は終了、有効な証明書は残る）
);

INSERT INTO issuers VALUES
    ('lab-tls-ov-2024', 'Lab Example OV TLS CA 2024',  'tls',   'env-tls',   'issuing'),
    ('lab-tls-dv-2024', 'Lab Example DV TLS CA 2024',  'tls',   'env-tls',   'issuing'),
    ('lab-tls-ov-2019', 'Lab Example OV TLS CA 2019',  'tls',   'env-tls',   'retired'),
    ('lab-smime-2024',  'Lab Example S/MIME CA 2024',  'smime', 'env-smime', 'issuing'),
    ('lab-tls-ev-2024', 'Lab Example EV TLS CA 2024',  'tls',   'env-ev',    'issuing');

CREATE TABLE ledger_certificates (
    cert_id     TEXT PRIMARY KEY,
    issuer_key  TEXT NOT NULL REFERENCES issuers(issuer_key),
    serial_hex  TEXT NOT NULL,
    subject     TEXT NOT NULL,
    not_before  TEXT NOT NULL,
    not_after   TEXT NOT NULL,
    revoked     INTEGER NOT NULL DEFAULT 0
);

INSERT INTO ledger_certificates VALUES
    ('LC-001', 'lab-tls-ov-2024', '0327c92beabb6a539a333b0acbed5bfa', 'www.example.test',             '2026-03-01T00:00:00Z', '2027-03-31T23:59:59Z', 0),
    ('LC-002', 'lab-tls-dv-2024', '6e48b426af270c1a33595a1312507258', 'shop.example.test',            '2026-10-20T02:00:00Z', '2027-01-18T02:00:00Z', 0),
    ('LC-003', 'lab-tls-ov-2024', '75de955cae6e58e50903b222f0514fe1', 'api.example.test',             '2026-11-05T11:30:00Z', '2027-11-05T11:29:59Z', 0),
    ('LC-004', 'lab-tls-ov-2019', '4fcb4fa0a2d175fe7fedeb601083117c', 'legacy.example.test',          '2025-12-10T00:00:00Z', '2027-01-09T23:59:59Z', 0),
    ('LC-005', 'lab-tls-ov-2019', '0545e7c71a5655cd9746707f27727d76', 'old.example.test',             '2025-06-01T00:00:00Z', '2026-07-01T00:00:00Z', 0),
    ('LC-006', 'lab-smime-2024',  '7afcc1f12c771f9f91d9ecec0a57d709', 'hanako.sato@example.invalid',  '2026-09-01T00:00:00Z', '2027-09-01T00:00:00Z', 0),
    ('LC-007', 'lab-smime-2024',  '322d34e64fd8f5dad31597afbdb0a891', 'taro.yamada@example.invalid',  '2026-11-05T12:10:00Z', '2027-11-05T12:09:59Z', 0),
    ('LC-008', 'lab-smime-2024',  '06699f23e0f5b51618f12ea5f02dd783', 'ichiro.suzuki@example.invalid','2026-11-05T13:20:00Z', '2027-11-05T13:19:59Z', 0),
    ('LC-009', 'lab-tls-ev-2024', '7de7964bcd6e8198e219c9e393d6e4ef', 'secure.example.test',          '2026-06-01T00:00:00Z', '2027-06-01T00:00:00Z', 0),
    ('LC-010', 'lab-tls-dv-2024', '65e8b8a3fd77a3b2e1f2a01a2b9b0c3e', 'closed.example.test',          '2026-05-01T00:00:00Z', '2027-05-01T00:00:00Z', 1),
    ('LC-011', 'lab-tls-dv-2024', '0bc8be61301e9b1c39d2f4c70970abbc', 'portal.example.test',          '2026-11-05T10:30:00Z', '2027-02-03T10:30:00Z', 0),
    ('LC-012', 'lab-tls-ov-2024', '62eb52519fed965ca081ca849f8bac7d', 'mail.example.test',            '2026-11-05T10:57:00Z', '2027-11-05T10:56:59Z', 0);

-- 演習中に発行した証明書（公開の発行ログ /ct/entries で誰でも見られる）
CREATE TABLE issued_certificates (
    seq         INTEGER PRIMARY KEY AUTOINCREMENT,
    cert_id     TEXT NOT NULL UNIQUE,
    issuer_key  TEXT NOT NULL REFERENCES issuers(issuer_key),
    serial_hex  TEXT NOT NULL,
    subject     TEXT NOT NULL,
    not_before  TEXT NOT NULL,
    not_after   TEXT NOT NULL
);

CREATE TABLE incident_meta (
    meta_key   TEXT PRIMARY KEY,
    meta_value TEXT NOT NULL
);

INSERT INTO incident_meta VALUES
    ('scope_as_of',             '2026-11-30T09:00:00Z'),  -- 影響範囲を確定する時点
    ('revocation_announced_at', '2026-12-11T07:00:00Z'),  -- 失効を決めた時刻
    ('revocation_revoke_at',    '2026-12-18T15:00:00Z');  -- 失効の予定（日本時間 2026-12-19 00:00。教材用に設定した値）
