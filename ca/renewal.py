"""更新時期の案内（ACME Renewal Information に似せた教材用の API）。"""
from datetime import datetime, timedelta, timezone

STANDARD_START_BEFORE_EXPIRY = timedelta(days=30)
STANDARD_END_BEFORE_EXPIRY = timedelta(days=20)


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


def renewal_info(cert: dict) -> dict:
    """証明書の更新時期（suggestedWindow）を返す。"""
    return {"suggestedWindow": standard_window(cert)}
