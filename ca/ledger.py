"""発行台帳（SQLite のメモリー上の DB）。起動のたびに seed.sql から作り直す。"""
import pathlib
import sqlite3
import threading

_SEED = pathlib.Path(__file__).with_name("seed.sql")
_lock = threading.RLock()
_conn = sqlite3.connect(":memory:", check_same_thread=False)
_conn.row_factory = sqlite3.Row
_conn.executescript(_SEED.read_text(encoding="utf-8"))


def query(sql: str, params: tuple = ()) -> list[dict]:
    with _lock:
        return [dict(r) for r in _conn.execute(sql, params).fetchall()]


def meta(key: str) -> str:
    rows = query("SELECT meta_value FROM incident_meta WHERE meta_key = ?", (key,))
    if not rows:
        raise KeyError(key)
    return rows[0]["meta_value"]


def issuer(issuer_key: str) -> dict | None:
    rows = query(
        "SELECT i.issuer_key, i.display_name, i.cert_type, i.env_key, i.status "
        "FROM issuers i WHERE i.issuer_key = ?",
        (issuer_key,),
    )
    return rows[0] if rows else None


def find_certificate(cert_id: str) -> dict | None:
    rows = query(
        "SELECT c.cert_id, c.issuer_key, i.cert_type, c.serial_hex, c.subject, c.not_before, c.not_after "
        "FROM ledger_certificates c JOIN issuers i ON i.issuer_key = c.issuer_key WHERE c.cert_id = ? "
        "UNION ALL "
        "SELECT d.cert_id, d.issuer_key, i.cert_type, d.serial_hex, d.subject, d.not_before, d.not_after "
        "FROM issued_certificates d JOIN issuers i ON i.issuer_key = d.issuer_key WHERE d.cert_id = ?",
        (cert_id, cert_id),
    )
    return rows[0] if rows else None


def issued_serials(issuer_key: str) -> set[str]:
    rows = query(
        "SELECT serial_hex FROM ledger_certificates WHERE issuer_key = ? "
        "UNION SELECT serial_hex FROM issued_certificates WHERE issuer_key = ?",
        (issuer_key, issuer_key),
    )
    return {r["serial_hex"] for r in rows}


def record_issued(issuer_key: str, serial_hex: str, subject: str, not_before: str, not_after: str) -> str:
    with _lock:
        cur = _conn.execute(
            "INSERT INTO issued_certificates (cert_id, issuer_key, serial_hex, subject, not_before, not_after) "
            "VALUES ('pending', ?, ?, ?, ?, ?)",
            (issuer_key, serial_hex, subject, not_before, not_after),
        )
        cert_id = f"IC-{cur.lastrowid:04d}"
        _conn.execute("UPDATE issued_certificates SET cert_id = ? WHERE seq = ?", (cert_id, cur.lastrowid))
        _conn.commit()
        return cert_id


def transparency_entries(limit: int) -> tuple[int, list[dict]]:
    total = query("SELECT count(*) AS n FROM issued_certificates")[0]["n"]
    rows = query(
        "SELECT seq, cert_id, issuer_key AS issuer, serial_hex, not_before FROM issued_certificates "
        "ORDER BY seq DESC LIMIT ?",
        (limit,),
    )
    return total, rows
