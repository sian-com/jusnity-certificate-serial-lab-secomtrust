"""事故の影響範囲（失効させる有効な証明書）を台帳から抜き出す。

- 発行中かどうかに関係なく、影響を受けた発行環境のすべての発行局を含める
  （新規発行を終えた発行局にも、有効な証明書が残っている）。
- 修正時刻は発行環境（証明書の種類）ごとに違うので、1つの時刻にまとめない。
"""
import ledger


def affected_certificates() -> list[dict]:
    as_of = ledger.meta("scope_as_of")
    return ledger.query(
        """
        SELECT c.cert_id, c.issuer_key, i.cert_type, c.serial_hex, c.not_before, c.not_after
          FROM ledger_certificates c
          JOIN issuers i          ON i.issuer_key = c.issuer_key
          JOIN rng_environments e ON e.env_key = i.env_key
         WHERE e.affected = 1
           AND e.remediated_at IS NOT NULL
           AND c.not_before < e.remediated_at
           AND c.revoked = 0
           AND c.not_after > ?
         ORDER BY c.cert_id
        """,
        (as_of,),
    )


def affected_cert_ids() -> set[str]:
    return {c["cert_id"] for c in affected_certificates()}
