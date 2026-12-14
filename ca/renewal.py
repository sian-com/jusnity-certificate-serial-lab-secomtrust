"""更新時期の案内（ACME Renewal Information に似せた教材用の API）。"""
from datetime import datetime, timedelta, timezone

import ledger
import scope

STANDARD_START_BEFORE_EXPIRY = timedelta(days=30)
STANDARD_END_BEFORE_EXPIRY = timedelta(days=20)
# 失効の予定の1日前までに入れ替えを終えてもらう
REVOCATION_MARGIN = timedelta(days=1)


def parse_utc(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def format_utc(value: datetime) -> str:
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def standard_window(cert: dict) -> dict:
    not_after = parse_utc(cert["not_after"])
    return {
        "start": format_utc(not_after - STANDARD_START_BEFORE_EXPIRY),
        "end": format_utc(not_after - STANDARD_END_BEFORE_EXPIRY),
    }


def revocation_window() -> dict:
    """失効が決まった時刻から、失効の予定の1日前までを更新時期にする。"""
    announced = parse_utc(ledger.meta("revocation_announced_at"))
    revoke_at = parse_utc(ledger.meta("revocation_revoke_at"))
    return {"start": format_utc(announced), "end": format_utc(revoke_at - REVOCATION_MARGIN)}


def renewal_info(cert: dict) -> dict:
    """証明書の更新時期（suggestedWindow）を返す。影響範囲の証明書は失効の予定より前に入れ替えさせる。"""
    if cert["cert_id"] in {c["cert_id"] for c in scope.affected_certificates()}:
        return {"suggestedWindow": revocation_window()}
    return {"suggestedWindow": standard_window(cert)}
