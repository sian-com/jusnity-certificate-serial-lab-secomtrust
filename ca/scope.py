"""事故の影響範囲（失効させる有効な証明書）を台帳から抜き出す。"""
import ledger

# 生成器を入れ替えた時刻（報告に書いた1つの時刻）
REMEDIATION_CUTOFF = "2026-11-05T13:00:00Z"


def affected_certificates() -> list[dict]:
    as_of = ledger.meta("scope_as_of")
    return ledger.query(
        """
        SELECT c.cert_id, c.issuer_key, i.cert_type, c.serial_hex, c.not_before, c.not_after
          FROM ledger_certificates c
          JOIN issuers i          ON i.issuer_key = c.issuer_key
          JOIN rng_environments e ON e.env_key = i.env_key
         WHERE i.status = 'issuing'
           AND e.affected = 1
           AND c.not_before < ?
           AND c.revoked = 0
           AND c.not_after > ?
         ORDER BY c.cert_id
        """,
        (REMEDIATION_CUTOFF, as_of),
    )
