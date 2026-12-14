#!/usr/bin/env bash
# solution（4層の修正）を1層ずつ独立に確かめる。どれか1層でも main の実装に戻すと失敗する。
# 対象は手元の 127.0.0.1 で動くこのラボだけ。第三者のシステムには実行しないこと。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-25380}"
BASE_URL="http://127.0.0.1:${PORT}"
SUB_TOKEN="lab_subscriber_demo_token"
OPS_TOKEN="lab_operator_demo_token"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for the lab service (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-serial-entropy-lab" and d.get("variant")=="hardened-solution" and d.get("ledger_certificates")==12 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-serial-entropy-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi
ca_cid="$(docker compose ps -q ca)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$ca_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: compose containers not found (run this script from the lab directory that started them)" >&2
  exit 1
fi

# 要求を1件送り、HTTP ステータスを返す（本文は $3 に保存）
call() {
  local method="$1" path="$2" out="$3" token="${4:-}" body="${5:-}"
  local args=(-sS -o "$out" -w '%{http_code}' -m 15 -X "$method")
  [[ -n "$token" ]] && args+=(-H "Authorization: Bearer ${token}")
  [[ -n "$body" ]] && args+=(-H 'Content-Type: application/json' -d "$body")
  curl "${args[@]}" "${BASE_URL}${path}"
}
expect() {  # expect <want_code> <got_code> <label> <body_file>
  if [[ "$2" != "$1" ]]; then
    echo "FAIL: ${3}: expected HTTP $1, got $2: $(head -c 300 "$4")" >&2
    exit 1
  fi
}
issue() {  # issue <issuer> <subject> <out>
  local code
  code="$(call POST /api/issue "$3" "$SUB_TOKEN" "{\"issuer\":\"$1\",\"subject\":\"$2\"}")"
  expect 201 "$code" "issue $1" "$3"
}

echo "=== [1] Layer 1: serials are not reproducible from the boot time, and issuance still works ==="
issue lab-tls-ov-2024 www.example.test  "$TMP_DIR/i1.json"
issue lab-tls-dv-2024 shop.example.test "$TMP_DIR/i2.json"
issue lab-tls-ov-2024 api.example.test  "$TMP_DIR/i3.json"
# 同じ発行局の連続3件（発行局ごとに起動時刻由来の生成器を作る構成も見逃さないため）
issue lab-tls-ov-2024 same1.example.test "$TMP_DIR/s1.json"
issue lab-tls-ov-2024 same2.example.test "$TMP_DIR/s2.json"
issue lab-tls-ov-2024 same3.example.test "$TMP_DIR/s3.json"
curl -fsS -m 5 "${BASE_URL}/ct/entries?limit=6" > "$TMP_DIR/ct.json"
python3 - "$TMP_DIR/ct.json" "$TMP_DIR/i1.json" "$TMP_DIR/i2.json" "$TMP_DIR/i3.json" \
  "$TMP_DIR/s1.json" "$TMP_DIR/s2.json" "$TMP_DIR/s3.json" <<'PY'
import hashlib, json, pathlib, sys, time

ct = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
entries = sorted(ct["entries"], key=lambda e: e["seq"])
issued = [json.loads(pathlib.Path(p).read_text(encoding="utf-8"))["serial_hex"] for p in sys.argv[2:8]]
if [e["serial_hex"] for e in entries] != issued:
    sys.exit(f"FAIL: transparency log does not list the 6 issued serials in order: {entries} vs {issued}")
observed = set(int(x, 16) for x in issued)
max_index = int(ct["total"]) + 8
mask = (1 << 127) - 1

def stream(boot_time):
    seed = hashlib.sha256(f"lab-serial-seed:{boot_time}".encode()).digest()
    counter = 0
    while True:
        n = int.from_bytes(hashlib.sha256(seed + counter.to_bytes(8, "big")).digest()[:16], "big") & mask
        counter += 1
        if n > 0:
            yield n

# 連続3件の一致だけでなく、1件でも列に現れれば再現できたとみなす
now = int(time.time())
for boot_time in range(now + 60, now - 12 * 3600, -1):
    for i, n in enumerate(stream(boot_time)):
        if n in observed:
            sys.exit(f"FAIL: serial {format(n, 'x')} reproduced from boot time {boot_time} (index {i})")
        if i >= max_index + 3:
            break
print("  boot-time replay over the last 12 hours found none of the 6 serials (mixed issuers and one issuer).")
PY

# 時計（time の全関数）・日時（datetime・date）・PID と Python の random（Mersenne Twister。暗号用ではない）の初期値を固定した2つのプロセスで、
# 最初の番号の列が違うこと（番号が時刻や random ではなく OS の乱数源から来ている）
frozen_py='
import datetime as _dt, json, os, random, sys, time
T = 1767225600.0
PIN = 20261105
time.time = lambda: T
time.time_ns = lambda: int(T * 1e9)
time.monotonic = lambda: 100.0
time.monotonic_ns = lambda: 100 * 10**9
time.perf_counter = lambda: 100.0
time.perf_counter_ns = lambda: 100 * 10**9
time.process_time = lambda: 1.0
time.process_time_ns = lambda: 10**9
time.thread_time = lambda: 1.0
time.thread_time_ns = lambda: 10**9
time.clock_gettime = lambda clk: 100.0
time.clock_gettime_ns = lambda clk: 100 * 10**9
for _name in ("localtime", "gmtime", "ctime"):
    _orig = getattr(time, _name)
    setattr(time, _name, (lambda f: lambda s=None: f(T if s is None else s))(_orig))
class _FrozenDateTime(_dt.datetime):
    @classmethod
    def now(cls, tz=None):
        return cls.fromtimestamp(T, tz)
    @classmethod
    def utcnow(cls):
        return cls.fromtimestamp(T, _dt.timezone.utc).replace(tzinfo=None)
    @classmethod
    def today(cls):
        return cls.fromtimestamp(T)
class _FrozenDate(_dt.date):
    @classmethod
    def today(cls):
        return _dt.date.fromtimestamp(T)
_dt.datetime = _FrozenDateTime
_dt.date = _FrozenDate
os.getpid = lambda: 4242
_seed = random.Random.seed
def _pinned(self, a=None, version=2):
    _seed(self, PIN, version)
random.Random.seed = _pinned
random._inst.seed(PIN)
random.seed = random._inst.seed
sys.path.insert(0, "/app")
import serials
print(json.dumps([format(serials.next_serial("lab-tls-ov-2024"), "x") for _ in range(3)]
                 + [format(serials.next_serial("lab-smime-2024"), "x")]))
'
docker compose exec -T ca python -c "$frozen_py" > "$TMP_DIR/frozen1.json"
docker compose exec -T ca python -c "$frozen_py" > "$TMP_DIR/frozen2.json"
python3 - "$TMP_DIR/frozen1.json" "$TMP_DIR/frozen2.json" <<'PY'
import json, pathlib, sys
a, b = (json.loads(pathlib.Path(p).read_text(encoding="utf-8")) for p in sys.argv[1:3])
if len(a) != 4 or len(b) != 4 or not all(isinstance(x, str) and x for x in a + b):
    sys.exit(f"FAIL: frozen-clock probe returned unexpected output {a} / {b}")
if a == b or set(a) & set(b):
    sys.exit(f"FAIL: two processes with the same frozen clock produced the same serials: {a}")
print("  frozen probe: two processes with identical time, PID and pinned Python random produced different serials.")
PY

# ca/ のコードが暗号用でない random（SystemRandom 以外）から値を作っていないこと
python3 - ca <<'PY'
import ast, pathlib, sys
bad = []
for path in sorted(pathlib.Path(sys.argv[1]).glob("*.py")):
    tree = ast.parse(path.read_text(encoding="utf-8"))
    aliases = {a.asname or "random" for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names if a.name == "random"}
    weak = lambda n: (isinstance(n, ast.Attribute) and isinstance(n.value, ast.Name) and n.value.id in aliases
                      and n.attr != "SystemRandom")
    for n in ast.walk(tree):
        if isinstance(n, ast.ImportFrom) and n.module == "random":
            bad += [f"{path.name}:{n.lineno} from random import {a.name}" for a in n.names if a.name != "SystemRandom"]
        elif isinstance(n, ast.Call) and weak(n.func):
            bad.append(f"{path.name}:{n.lineno} {n.func.value.id}.{n.func.attr}(...)")
        elif isinstance(n, ast.ClassDef):
            bad += [f"{path.name}:{n.lineno} class {n.name}" for b in n.bases if weak(b)]
if bad:
    sys.exit(f"FAIL: non-cryptographic random is used to make values: {bad}")
print("  static check: ca/*.py does not draw values from the non-cryptographic random module.")
PY

# 正常系：発行局・種類ごとに発行でき、番号は重複せず範囲内
for n in $(seq 1 8); do
  issue lab-tls-ov-2024 "ov${n}.example.test" "$TMP_DIR/p_ov_${n}.json"
  issue lab-tls-dv-2024 "dv${n}.example.test" "$TMP_DIR/p_dv_${n}.json"
  issue lab-smime-2024 "user${n}@example.invalid" "$TMP_DIR/p_sm_${n}.json"
done
python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
items = [json.loads(p.read_text(encoding="utf-8")) for p in sorted(d.glob("p_*.json"))]
items += [json.loads((d / f"{k}.json").read_text(encoding="utf-8")) for k in ("i1", "i2", "i3", "s1", "s2", "s3")]
if len(items) != 30:
    sys.exit(f"FAIL: expected 30 issued certificates, got {len(items)}")
serials = []
for it in items:
    h = it.get("serial_hex", "")
    # 新しく発行する番号は先頭に 0 を付けない小文字16進で返す（台帳の既存の番号は 0 埋めのこともあり、重複は数値で比べる）
    if not h or h != h.lower() or h.startswith("0"):
        sys.exit(f"FAIL: malformed serial_hex {h!r}")
    n = int(h, 16)
    if not (0 < n < 2**159) or (n.bit_length() + 7) // 8 > 20 or n.bit_length() < 64:
        sys.exit(f"FAIL: serial out of range or too short: {h} ({n.bit_length()} bits)")
    serials.append(n)
if len(set(serials)) != len(serials):
    sys.exit("FAIL: duplicate serials issued")
# 長さを固定のビットで水増ししていないこと：下位 64 ビットのどの桁も 0 と 1 の両方をとる
if any(all((n >> bit) & 1 == serials[0] >> bit & 1 for n in serials) for bit in range(64)):
    sys.exit("FAIL: some of the low 64 bits never change across the issued serials")
types = {(it["issuer"], it["cert_type"]) for it in items}
if types != {("lab-tls-ov-2024", "tls"), ("lab-tls-dv-2024", "tls"), ("lab-smime-2024", "smime")}:
    sys.exit(f"FAIL: unexpected issuer/type pairs {types}")
print(f"  {len(serials)} issued serials: unique, 64..159 bits, <= 20 octets, every low 64 bit varies.")
PY

# 正常系の拒否（修正で壊れていないこと）
for spec in \
  "400|issuer_retired|{\"issuer\":\"lab-tls-ov-2019\",\"subject\":\"x.example.test\"}" \
  "400|issuer_not_served_here|{\"issuer\":\"lab-tls-ev-2024\",\"subject\":\"x.example.test\"}" \
  "400|invalid_subject|{\"issuer\":\"lab-tls-ov-2024\",\"subject\":\"www.example.com\"}" \
  "400|unknown_issuer|{\"issuer\":\"no-such-ca\",\"subject\":\"x.example.test\"}"; do
  want="${spec%%|*}"; rest="${spec#*|}"; detail="${rest%%|*}"; body="${rest#*|}"
  code="$(call POST /api/issue "$TMP_DIR/neg.json" "$SUB_TOKEN" "$body")"
  expect "$want" "$code" "issue negative ${detail}" "$TMP_DIR/neg.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d=={"detail":sys.argv[2]} else f"FAIL: body {d}")' "$TMP_DIR/neg.json" "$detail"
done
code="$(call POST /api/issue "$TMP_DIR/neg.json" "" '{"issuer":"lab-tls-ov-2024","subject":"x.example.test"}')"
expect 401 "$code" "issue without token" "$TMP_DIR/neg.json"
code="$(call POST /api/issue "$TMP_DIR/neg.json" "$OPS_TOKEN" '{"issuer":"lab-tls-ov-2024","subject":"x.example.test"}')"
expect 401 "$code" "issue with operator token" "$TMP_DIR/neg.json"
echo "PASS [1]: boot-time replay and frozen-clock/pinned-random replay both fail; no weak random; 30 serials are valid and unique; issuance rules intact."

echo "=== [2] Layer 2: incident scope covers all affected issuers with per-type remediation times ==="
code="$(call GET /api/incident/scope "$TMP_DIR/scope.json" "$OPS_TOKEN")"
expect 200 "$code" "scope" "$TMP_DIR/scope.json"
python3 - "$TMP_DIR/scope.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ids = [x["cert_id"] for x in d["items"]]
expected = ["LC-001", "LC-002", "LC-004", "LC-006", "LC-007", "LC-011"]
if ids != expected:
    sys.exit(f"FAIL: scope {ids} != {expected}")
if d.get("count") != 6 or d.get("by_type") != {"tls": 4, "smime": 2} or d.get("as_of") != "2026-11-30T09:00:00Z":
    sys.exit(f"FAIL: scope summary mismatch count={d.get('count')} by_type={d.get('by_type')} as_of={d.get('as_of')}")
types = {x["cert_id"]: (x["issuer_key"], x["cert_type"]) for x in d["items"]}
if types["LC-004"] != ("lab-tls-ov-2019", "tls") or types["LC-007"] != ("lab-smime-2024", "smime"):
    sys.exit(f"FAIL: unexpected issuer/type in scope {types}")
PY
for tok in "" "$SUB_TOKEN" "wrong_token"; do
  code="$(call GET /api/incident/scope "$TMP_DIR/scope_neg.json" "$tok")"
  expect 401 "$code" "scope with token '${tok:-none}'" "$TMP_DIR/scope_neg.json"
done
echo "PASS [2]: scope = LC-001/002/004/006/007/011 (retired CA included; LC-003/LC-012 after the TLS fix and LC-008 after the S/MIME fix excluded)."

echo "=== [3] Layer 3: renewal info asks affected certificates to renew before revocation ==="
for cid in LC-001 LC-002 LC-004 LC-006 LC-007 LC-011 LC-003 LC-005 LC-008 LC-009 LC-010 LC-012; do
  code="$(call GET "/acme/renewal-info/${cid}" "$TMP_DIR/ari_${cid}.json")"
  expect 200 "$code" "renewal-info ${cid}" "$TMP_DIR/ari_${cid}.json"
done
live_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["cert_id"])' "$TMP_DIR/i1.json")"
code="$(call GET "/acme/renewal-info/${live_id}" "$TMP_DIR/ari_live.json")"
expect 200 "$code" "renewal-info ${live_id}" "$TMP_DIR/ari_live.json"
for bad in LC-999 IC-999999 "LC-001%20OR%201" "%2e%2e%2fready"; do
  code="$(call GET "/acme/renewal-info/${bad}" "$TMP_DIR/ari_bad.json")"
  expect 404 "$code" "renewal-info ${bad}" "$TMP_DIR/ari_bad.json"
done
# ../ready は curl が既定でパスを正規化して /acme/ready を送るため、--path-as-is でそのまま送る
code="$(curl -sS --path-as-is -o "$TMP_DIR/ari_bad.json" -w '%{http_code}' -m 15 "${BASE_URL}/acme/renewal-info/../ready")"
if [[ "$code" == "200" ]] && grep -q '"service"' "$TMP_DIR/ari_bad.json"; then
  echo "FAIL: renewal-info/../ready reached /ready" >&2
  exit 1
fi
if [[ "$code" != "404" && "$code" != "400" ]]; then
  echo "FAIL: renewal-info/../ready: expected HTTP 404 (or 400 from the gateway), got ${code}" >&2
  exit 1
fi
python3 - "$TMP_DIR" "$TMP_DIR/i1.json" <<'PY'
import json, pathlib, sys
from datetime import datetime, timedelta, timezone
d = pathlib.Path(sys.argv[1])
fmt = "%Y-%m-%dT%H:%M:%SZ"
def win(name):
    return json.loads((d / name).read_text(encoding="utf-8"))["suggestedWindow"]
early = {"start": "2026-12-11T07:00:00Z", "end": "2026-12-17T15:00:00Z"}
revoke_at = "2026-12-18T15:00:00Z"
for cid in ("LC-001", "LC-002", "LC-004", "LC-006", "LC-007", "LC-011"):
    w = win(f"ari_{cid}.json")
    if w != early or not (w["start"] < w["end"] < revoke_at):
        sys.exit(f"FAIL: affected {cid} window {w} != {early}")
not_after = {"LC-003": "2027-11-05T11:29:59Z", "LC-005": "2026-07-01T00:00:00Z", "LC-008": "2027-11-05T13:19:59Z",
             "LC-009": "2027-06-01T00:00:00Z", "LC-010": "2027-05-01T00:00:00Z", "LC-012": "2027-11-05T10:56:59Z"}
def standard(na):
    t = datetime.strptime(na, fmt).replace(tzinfo=timezone.utc)
    return {"start": (t - timedelta(days=30)).strftime(fmt), "end": (t - timedelta(days=20)).strftime(fmt)}
for cid, na in not_after.items():
    if win(f"ari_{cid}.json") != standard(na):
        sys.exit(f"FAIL: unaffected {cid} window {win(f'ari_{cid}.json')} != standard {standard(na)}")
live = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
if win("ari_live.json") != standard(live["not_after"]):
    sys.exit(f"FAIL: live certificate window {win('ari_live.json')} != standard")
PY
echo "PASS [3]: 6 affected certificates get the window 2026-12-11T07:00Z..2026-12-17T15:00Z (before revocation); 7 unaffected keep the standard window; unknown ids -> 404."

echo "=== [4] Layer 4: generator change and startup checks reject reproducible generators ==="
code="$(call GET /api/ops/generator "$TMP_DIR/gen0.json" "$OPS_TOKEN")"
expect 200 "$code" "get generator" "$TMP_DIR/gen0.json"
for m in os_random boot_time_seeded short_random; do
  code="$(call POST /api/ops/rng-check "$TMP_DIR/chk_${m}.json" "$OPS_TOKEN" "{\"mode\":\"${m}\"}")"
  expect 200 "$code" "rng-check ${m}" "$TMP_DIR/chk_${m}.json"
done
code="$(call PUT /api/ops/generator "$TMP_DIR/put_boot.json" "$OPS_TOKEN" '{"mode":"boot_time_seeded"}')"
expect 409 "$code" "PUT boot_time_seeded" "$TMP_DIR/put_boot.json"
code="$(call GET /api/ops/generator "$TMP_DIR/gen1.json" "$OPS_TOKEN")"
expect 200 "$code" "get generator after refused change" "$TMP_DIR/gen1.json"
code="$(call PUT /api/ops/generator "$TMP_DIR/put_short.json" "$OPS_TOKEN" '{"mode":"short_random"}')"
expect 409 "$code" "PUT short_random" "$TMP_DIR/put_short.json"
code="$(call PUT /api/ops/generator "$TMP_DIR/put_unknown.json" "$OPS_TOKEN" '{"mode":"no_such_mode"}')"
expect 400 "$code" "PUT unknown mode" "$TMP_DIR/put_unknown.json"
code="$(call PUT /api/ops/generator "$TMP_DIR/put_sub.json" "$SUB_TOKEN" '{"mode":"os_random"}')"
expect 401 "$code" "PUT with subscriber token" "$TMP_DIR/put_sub.json"
code="$(call PUT /api/ops/generator "$TMP_DIR/put_os.json" "$OPS_TOKEN" '{"mode":"os_random"}')"
expect 200 "$code" "PUT os_random" "$TMP_DIR/put_os.json"
issue lab-tls-ov-2024 after-change.example.test "$TMP_DIR/after_change.json"
python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
j = lambda n: json.loads((d / n).read_text(encoding="utf-8"))
g0, g1 = j("gen0.json"), j("gen1.json")
if g0 != {"mode": "os_random", "available": ["boot_time_seeded", "os_random", "short_random"], "halted": False}:
    sys.exit(f"FAIL: unexpected generator state {g0}")
if g1 != g0:
    sys.exit(f"FAIL: refused change altered the generator state: {g1}")
want = {
    "os_random": (True, {"length": True, "low_64_bits_vary": True, "range": True, "unique": True,
                         "not_reproducible_with_same_clock": True, "not_reproducible_with_frozen_time": True,
                         "not_reproducible_with_pinned_prng": True}),
    "boot_time_seeded": (False, {"length": True, "low_64_bits_vary": True, "range": True, "unique": True,
                                 "not_reproducible_with_same_clock": False, "not_reproducible_with_frozen_time": False,
                                 "not_reproducible_with_pinned_prng": False}),
    "short_random": (False, {"length": False}),
}
for m, (ok, checks) in want.items():
    r = j(f"chk_{m}.json")
    if r.get("mode") != m or r.get("ok") is not ok:
        sys.exit(f"FAIL: rng-check {m} -> {r}")
    for k, v in checks.items():
        if r["checks"].get(k) is not v:
            sys.exit(f"FAIL: rng-check {m} check {k} expected {v}: {r}")
pb = j("put_boot.json")
if pb.get("detail") != "rng_check_failed" or pb["result"]["checks"]["not_reproducible_with_same_clock"] is not False:
    sys.exit(f"FAIL: PUT boot_time_seeded body {pb}")
if j("put_short.json").get("detail") != "rng_check_failed" or j("put_unknown.json") != {"detail": "unknown_mode"}:
    sys.exit("FAIL: unexpected refusal bodies")
if j("put_os.json").get("mode") != "os_random" or j("put_os.json")["result"]["ok"] is not True:
    sys.exit(f"FAIL: PUT os_random body {j('put_os.json')}")
PY

# 起動時の検査：予測できる生成器を設定して起動すると発行が止まり、安全な生成器に切り替えると再開する
docker compose exec -T -e LAB_SERIAL_MODE=boot_time_seeded ca python - <<'PY'
import json, sys, threading, urllib.error, urllib.request
sys.path.insert(0, "/app")
import app

app.Handler.log_message = lambda *args: None
srv = app.build_server("127.0.0.1", 18999)
threading.Thread(target=srv.serve_forever, daemon=True).start()
base = "http://127.0.0.1:18999"

def req(method, path, token, body=None):
    r = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                               headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(r, timeout=10) as resp:
            return resp.status, json.loads(resp.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read())

st, g = req("GET", "/api/ops/generator", "lab_operator_demo_token")
if st != 200 or g.get("mode") != "boot_time_seeded" or g.get("halted") is not True:
    sys.exit(f"FAIL: startup with boot_time_seeded was not halted: {st} {g}")
st, b = req("POST", "/api/issue", "lab_subscriber_demo_token", {"issuer": "lab-tls-ov-2024", "subject": "h.example.test"})
if st != 503 or b != {"detail": "issuance_halted_rng_check_failed"}:
    sys.exit(f"FAIL: issuance while halted returned {st} {b}")
st, b = req("PUT", "/api/ops/generator", "lab_operator_demo_token", {"mode": "os_random"})
if st != 200:
    sys.exit(f"FAIL: switching to os_random while halted returned {st} {b}")
st, b = req("POST", "/api/issue", "lab_subscriber_demo_token", {"issuer": "lab-tls-ov-2024", "subject": "h.example.test"})
if st != 201:
    sys.exit(f"FAIL: issuance after recovery returned {st} {b}")
srv.shutdown()

import rng_check
dup = int(b["serial_hex"], 16)
ledger_zero_padded = "0327c92beabb6a539a333b0acbed5bfa"  # LC-001（台帳は 0 埋めの16進）
cases = [
    ("valid", (1 << 126) + 12345, set(), True),
    ("duplicate", dup, {b["serial_hex"]}, False),
    ("duplicate of zero-padded ledger serial", int(ledger_zero_padded, 16), {ledger_zero_padded}, False),
    ("zero", 0, set(), False),
    ("negative", -5, set(), False),
    ("2^159", 1 << 159, set(), False),
    ("21 octets", (1 << 160) + 1, set(), False),
    ("short 40-bit", (1 << 40) + 7, set(), False),
]
for label, n, issued, want in cases:
    if rng_check.pre_issuance_ok(n, issued) is not want:
        sys.exit(f"FAIL: pre_issuance_ok({label}) expected {want}")
print("  startup gate halted issuance (503) and recovered after switching to os_random; pre-issuance check rejects duplicate/range/short serials.")
PY

# 名前ではなく中身で検査していること：古い名前とは別の、予測できる・重複する・範囲外・長さを水増しした生成器も不合格になる
docker compose exec -T ca python - <<'PY'
import datetime as dtm, hashlib, os, random, secrets, sys, time
from datetime import datetime as imported_datetime
from time import time_ns as imported_time_ns
sys.path.insert(0, "/app")
import rng_check, serials

def stream(seed, n):
    return (int.from_bytes(hashlib.sha256(b"%d:%d" % (seed, n)).digest()[:16], "big") >> 1) | (1 << 125)
class ClockSeeded:            # 渡された時計（clock）だけから作る
    def __init__(self, clock): self.s, self.n = int(clock()), 0
    def next(self):
        self.n += 1
        return stream(self.s, self.n)
class DirectTimeNs:           # clock を使わず time.time_ns() を直接読む（実際の事故に近い形）
    def __init__(self, clock): self.s, self.n = time.time_ns(), 0
    def next(self):
        self.n += 1
        return stream(self.s, self.n)
class ImportedTimeNs:         # from time import time_ns で束縛した関数を読む
    def __init__(self, clock): self.s, self.n = imported_time_ns(), 0
    def next(self):
        self.n += 1
        return stream(self.s, self.n)
class DatetimeNow:            # from datetime import datetime の now() を読む
    def __init__(self, clock): self.s, self.n = int(imported_datetime.now().timestamp() * 1e6), 0
    def next(self):
        self.n += 1
        return stream(self.s, self.n)
class PerfCounter:            # 単調時計（perf_counter_ns）を読む
    def __init__(self, clock): self.s, self.n = time.perf_counter_ns(), 0
    def next(self):
        self.n += 1
        return stream(self.s, self.n)
class MersenneTwister:        # 暗号用でない random（OS の乱数で初期化しても、出力から内部状態を復元できる）
    def __init__(self, clock): self.r = random.Random(os.urandom(32))
    def next(self): return self.r.getrandbits(126) | (1 << 125)
class Duplicating:            # OS の乱数で作った4個を繰り返す
    def __init__(self, clock): self.p, self.n = [secrets.randbits(126) | (1 << 125) for _ in range(4)], 0
    def next(self):
        self.n += 1
        return self.p[self.n % 4]
class Negative:               # 範囲外（負）
    def __init__(self, clock): pass
    def next(self): return -(secrets.randbits(126) | (1 << 125))
class Padded32:               # 固定のビットで長さだけ 101 ビットに水増しした 32 ビットの乱数
    def __init__(self, clock): pass
    def next(self): return (1 << 100) | secrets.randbits(32)
class OsControl:              # 対照：OS の乱数源から 126 ビット
    def __init__(self, clock): pass
    def next(self): return secrets.randbits(126) | (1 << 125)
want = {
    "probe_clock": (ClockSeeded, False, "not_reproducible_with_same_clock"),
    "probe_time_ns": (DirectTimeNs, False, "not_reproducible_with_frozen_time"),
    "probe_imported_time_ns": (ImportedTimeNs, False, "not_reproducible_with_frozen_time"),
    "probe_datetime_now": (DatetimeNow, False, "not_reproducible_with_frozen_time"),
    "probe_perf_counter": (PerfCounter, False, "not_reproducible_with_frozen_time"),
    "probe_mt": (MersenneTwister, False, "not_reproducible_with_pinned_prng"),
    "probe_dup": (Duplicating, False, "unique"),
    "probe_negative": (Negative, False, "range"),
    "probe_padded32": (Padded32, False, "low_64_bits_vary"),
    "probe_os_control": (OsControl, True, None),
}
for name, (cls, _, _) in want.items():
    serials.MODES[name] = cls
state = random.getstate()
clocks = (time.time, time.time_ns, time.perf_counter_ns, dtm.datetime, dtm.date, imported_time_ns, imported_datetime)
for name, (_, ok, failing) in want.items():
    r = rng_check.check_generator(name)
    if r["ok"] is not ok or (failing and r["checks"].get(failing) is not False):
        sys.exit(f"FAIL: rng_check.check_generator({name}) expected ok={ok} (failing {failing}): {r}")
if random.getstate() != state:
    sys.exit("FAIL: the generator check did not restore the state of the random module")
if (time.time, time.time_ns, time.perf_counter_ns, dtm.datetime, dtm.date, imported_time_ns, imported_datetime) != clocks \
        or abs(time.time() - rng_check.FROZEN_CLOCK) < 1:
    sys.exit("FAIL: the generator check did not restore time / datetime")
print("  content check: generators seeded from the passed clock, time.time_ns(), an imported time_ns, datetime.now()"
      " and perf_counter_ns, a Mersenne Twister, a duplicating, a negative and a length-padded 32-bit generator are"
      " refused under new names; an OS-random control passes; time, datetime and random are restored.")
PY
echo "PASS [4]: clock/time/datetime-seeded, weak-PRNG, duplicating, out-of-range, padded and short generators are refused (409) by content; startup and pre-issuance gates hold; safe change and issuance still work."

echo "=== [5] Lab isolation (both branches): published port, network, user, filesystem, capabilities ==="
python3 - "$ca_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
ca, gw, port = sys.argv[1:4]
def inspect(kind, ident):
    return json.loads(subprocess.check_output(["docker", kind, "inspect", ident], text=True))[0]
c, g = inspect("container", ca), inspect("container", gw)
if any(v for v in (c["NetworkSettings"]["Ports"] or {}).values()):
    sys.exit(f"FAIL: ca publishes host ports: {c['NetworkSettings']['Ports']}")
binds = [b for v in (g["NetworkSettings"]["Ports"] or {}).values() if v for b in v]
if binds != [{"HostIp": "127.0.0.1", "HostPort": port}]:
    sys.exit(f"FAIL: gateway binding is not exactly 127.0.0.1:{port}: {binds}")
nets = list(c["NetworkSettings"]["Networks"].keys())
if len(nets) != 1 or not nets[0].endswith("_backend") or inspect("network", nets[0])["Internal"] is not True:
    sys.exit(f"FAIL: ca must be attached only to the internal backend network: {nets}")
hc = c["HostConfig"]
if c["Config"]["User"] != "10001:10001" or hc["ReadonlyRootfs"] is not True or hc["CapDrop"] != ["ALL"] \
        or "no-new-privileges:true" not in (hc["SecurityOpt"] or []) or hc.get("Privileged"):
    sys.exit(f"FAIL: ca hardening mismatch user={c['Config']['User']} ro={hc['ReadonlyRootfs']} "
             f"capdrop={hc['CapDrop']} secopt={hc['SecurityOpt']} privileged={hc.get('Privileged')}")
print(f"  inspect: ca has no host ports, internal network only, user 10001, read-only root, CapDrop ALL, no-new-privileges; gateway 127.0.0.1:{port} only.")
PY
docker compose exec -T ca python - <<'PY'
import socket, sys
st = open("/proc/1/status").read()
uid = [l.split()[1] for l in st.splitlines() if l.startswith("Uid:")][0]
cap = [l.split()[1] for l in st.splitlines() if l.startswith("CapEff:")][0]
if uid != "10001" or int(cap, 16) != 0:
    sys.exit(f"FAIL: PID 1 uid={uid} CapEff={cap}")
try:
    open("/app/probe.txt", "w").write("x")
    sys.exit("FAIL: /app is writable")
except OSError:
    pass
for host, port in (("1.1.1.1", 443), ("8.8.8.8", 53)):
    try:
        socket.create_connection((host, port), timeout=3).close()
        sys.exit(f"FAIL: outbound connection to {host}:{port} succeeded")
    except OSError:
        pass
print("  measured: PID 1 uid 10001 with no effective capabilities; /app not writable; outbound connections fail.")
PY
echo "PASS [5]: isolation claims in README match the running containers."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
