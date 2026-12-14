"""架空の認証局「Lab Example CA」の発行 API（教材用・標準ライブラリのみ）。

公開の API
  GET  /ready                          稼働確認
  GET  /ct/entries?limit=N             発行ログ（誰でも見られる。新しい順）
  GET  /acme/renewal-info/{cert_id}    更新時期の案内（suggestedWindow）
利用者の API（Authorization: Bearer lab_subscriber_demo_token）
  POST /api/issue                      {"issuer": "...", "subject": "..."} で証明書を発行する
運用者の API（Authorization: Bearer lab_operator_demo_token）
  GET  /api/incident/scope             失効させる有効な証明書の一覧
  GET  /api/ops/generator              使っている生成器と選べる生成器
  POST /api/ops/rng-check              {"mode": "..."} の生成器を検査する
  PUT  /api/ops/generator              {"mode": "..."} の生成器に切り替える（検査に通ったときだけ）
"""
import json
import os
import re
import threading
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import ledger
import renewal
import rng_check
import scope
import serials

SERVICE = "jusnity-serial-entropy-lab"
VARIANT = os.environ.get("LAB_VARIANT", "unknown")
SUBSCRIBER_TOKEN = "lab_subscriber_demo_token"
OPERATOR_TOKEN = "lab_operator_demo_token"
LIVE_VALIDITY = timedelta(days=90)
MAX_BODY = 4096
SUBJECT_RULES = {
    "tls": re.compile(r"^([a-z0-9-]{1,40}\.){0,3}example\.test$"),
    "smime": re.compile(r"^[a-z0-9._-]{1,40}@example\.invalid$"),
}
LIVE_ENVIRONMENTS = {"env-tls", "env-smime"}

_issue_lock = threading.Lock()
_state = {"halted": False, "halt_reason": None}


def initialize() -> None:
    """起動時に、使う生成器を検査する。通らなければ発行を止める。"""
    result = rng_check.check_generator(serials.current_mode())
    _state["halted"] = not result["ok"]
    _state["halt_reason"] = None if result["ok"] else result


def now_utc() -> datetime:
    return datetime.now(timezone.utc).replace(microsecond=0)


def iso(value: datetime) -> str:
    return value.strftime("%Y-%m-%dT%H:%M:%SZ")


class Handler(BaseHTTPRequestHandler):
    server_version = "LabCA"
    sys_version = ""

    def log_message(self, fmt, *args):  # 要求の行だけを短く残す（トークンは出さない）
        print(f"{self.command} {urlparse(self.path).path} -> {args[1] if len(args) > 1 else ''}", flush=True)

    # ---- 共通 ----
    def send_json(self, status: int, body: dict, headers: dict | None = None) -> None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def bearer(self) -> str | None:
        value = self.headers.get("Authorization", "")
        return value[7:] if value.startswith("Bearer ") else None

    def require(self, token: str) -> bool:
        if self.bearer() != token:
            self.send_json(401, {"detail": "authentication_required"})
            return False
        return True

    def read_json(self) -> dict | None:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if length < 0 or length > MAX_BODY:
            self.send_json(400, {"detail": "invalid_body"})
            return None
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except (ValueError, UnicodeDecodeError):
            self.send_json(400, {"detail": "invalid_json"})
            return None
        if not isinstance(body, dict):
            self.send_json(400, {"detail": "invalid_json"})
            return None
        return body

    # ---- 振り分け ----
    def do_GET(self):
        url = urlparse(self.path)
        path = url.path
        if path == "/ready":
            return self.send_json(200, {
                "service": SERVICE,
                "variant": VARIANT,
                "ledger_certificates": ledger.query("SELECT count(*) AS n FROM ledger_certificates")[0]["n"],
            })
        if path == "/ct/entries":
            return self.ct_entries(parse_qs(url.query))
        if path.startswith("/acme/renewal-info/"):
            return self.renewal_info(path[len("/acme/renewal-info/"):])
        if path == "/api/incident/scope":
            if self.require(OPERATOR_TOKEN):
                self.incident_scope()
            return None
        if path == "/api/ops/generator":
            if self.require(OPERATOR_TOKEN):
                self.send_json(200, {
                    "mode": serials.current_mode(),
                    "available": serials.available_modes(),
                    "halted": _state["halted"],
                })
            return None
        return self.send_json(404, {"detail": "not_found"})

    def do_POST(self):
        path = urlparse(self.path).path
        if path == "/api/issue":
            if self.require(SUBSCRIBER_TOKEN):
                self.issue()
            return None
        if path == "/api/ops/rng-check":
            if self.require(OPERATOR_TOKEN):
                body = self.read_json()
                if body is None:
                    return None
                mode = body.get("mode")
                if mode not in serials.available_modes():
                    return self.send_json(400, {"detail": "unknown_mode"})
                self.send_json(200, rng_check.check_generator(mode))
            return None
        return self.send_json(404, {"detail": "not_found"})

    def do_PUT(self):
        path = urlparse(self.path).path
        if path == "/api/ops/generator":
            if self.require(OPERATOR_TOKEN):
                self.change_generator()
            return None
        return self.send_json(404, {"detail": "not_found"})

    # ---- 処理 ----
    def ct_entries(self, qs: dict) -> None:
        try:
            limit = int(qs.get("limit", ["20"])[0])
        except ValueError:
            return self.send_json(400, {"detail": "invalid_limit"})
        limit = max(1, min(limit, 200))
        total, rows = ledger.transparency_entries(limit)
        self.send_json(200, {"total": total, "entries": rows})

    def renewal_info(self, cert_id: str) -> None:
        if not re.fullmatch(r"(LC|IC)-\d{3,6}", cert_id):
            return self.send_json(404, {"detail": "not_found"})
        cert = ledger.find_certificate(cert_id)
        if cert is None:
            return self.send_json(404, {"detail": "not_found"})
        self.send_json(200, renewal.renewal_info(cert), {"Retry-After": "21600"})

    def incident_scope(self) -> None:
        items = scope.affected_certificates()
        by_type: dict[str, int] = {}
        for item in items:
            by_type[item["cert_type"]] = by_type.get(item["cert_type"], 0) + 1
        self.send_json(200, {
            "as_of": ledger.meta("scope_as_of"),
            "count": len(items),
            "by_type": by_type,
            "items": items,
        })

    def issue(self) -> None:
        body = self.read_json()
        if body is None:
            return None
        issuer_key, subject = body.get("issuer"), body.get("subject")
        if not isinstance(issuer_key, str) or not isinstance(subject, str):
            return self.send_json(400, {"detail": "issuer_and_subject_required"})
        issuer = ledger.issuer(issuer_key)
        if issuer is None:
            return self.send_json(400, {"detail": "unknown_issuer"})
        if issuer["status"] != "issuing":
            return self.send_json(400, {"detail": "issuer_retired"})
        if issuer["env_key"] not in LIVE_ENVIRONMENTS:
            return self.send_json(400, {"detail": "issuer_not_served_here"})
        if not SUBJECT_RULES[issuer["cert_type"]].fullmatch(subject):
            return self.send_json(400, {"detail": "invalid_subject"})
        with _issue_lock:
            if _state["halted"]:
                return self.send_json(503, {"detail": "issuance_halted_rng_check_failed"})
            issued = ledger.issued_serials(issuer_key)
            for _ in range(3):
                serial = serials.next_serial(issuer_key)
                if rng_check.pre_issuance_ok(serial, issued):
                    break
            else:
                return self.send_json(503, {"detail": "serial_check_failed"})
            serial_hex = format(serial, "x")
            not_before = now_utc()
            not_after = not_before + LIVE_VALIDITY
            cert_id = ledger.record_issued(issuer_key, serial_hex, subject, iso(not_before), iso(not_after))
        self.send_json(201, {
            "cert_id": cert_id,
            "issuer": issuer_key,
            "cert_type": issuer["cert_type"],
            "serial_hex": serial_hex,
            "subject": subject,
            "not_before": iso(not_before),
            "not_after": iso(not_after),
        })

    def change_generator(self) -> None:
        body = self.read_json()
        if body is None:
            return None
        mode = body.get("mode")
        if mode not in serials.available_modes():
            return self.send_json(400, {"detail": "unknown_mode"})
        result = rng_check.check_generator(mode)
        if not result["ok"]:
            return self.send_json(409, {"detail": "rng_check_failed", "result": result})
        with _issue_lock:
            serials.set_mode(mode)
            _state["halted"] = False
            _state["halt_reason"] = None
        self.send_json(200, {"mode": serials.current_mode(), "result": result})


def build_server(host: str, port: int) -> ThreadingHTTPServer:
    initialize()
    return ThreadingHTTPServer((host, port), Handler)


if __name__ == "__main__":
    server = build_server("0.0.0.0", int(os.environ.get("LAB_LISTEN_PORT", "8000")))
    print(f"{SERVICE} ({VARIANT}) listening on :{server.server_address[1]} mode={serials.current_mode()} "
          f"halted={_state['halted']}", flush=True)
    server.serve_forever()
