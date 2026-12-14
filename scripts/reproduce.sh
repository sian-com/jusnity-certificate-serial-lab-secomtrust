#!/usr/bin/env bash
# main（脆弱な構成）で、4つの不備が実際に起きることを確かめる。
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
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-serial-entropy-lab" and d.get("ledger_certificates")==12 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-serial-entropy-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

# 証明書を1枚発行し、応答を保存する（HTTP 201 以外は失敗）
issue() {
  local issuer="$1" subject="$2" out="$3" code
  code="$(curl -sS -o "$out" -w '%{http_code}' -m 5 -X POST \
    -H "Authorization: Bearer ${SUB_TOKEN}" -H 'Content-Type: application/json' \
    -d "{\"issuer\":\"${issuer}\",\"subject\":\"${subject}\"}" "${BASE_URL}/api/issue")"
  if [[ "$code" != "201" ]]; then
    echo "FAIL: issuance for ${issuer} returned HTTP ${code}: $(cat "$out")" >&2
    exit 1
  fi
}

echo "=== [1] Layer 1: serial numbers can be predicted from the boot time (one generator shared by all issuers) ==="
issue lab-tls-ov-2024 www.example.test   "$TMP_DIR/i1.json"
issue lab-tls-dv-2024 shop.example.test  "$TMP_DIR/i2.json"
issue lab-tls-ov-2024 api.example.test   "$TMP_DIR/i3.json"
# 第三者の立場で、誰でも見られる発行ログから直近3件の番号だけを読む
curl -fsS -m 5 "${BASE_URL}/ct/entries?limit=3" > "$TMP_DIR/ct.json"

python3 - "$TMP_DIR/ct.json" > "$TMP_DIR/prediction.txt" <<'PY'
import hashlib, json, pathlib, sys, time

ct = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
entries = sorted(ct["entries"], key=lambda e: e["seq"])
if len(entries) != 3:
    sys.exit(f"FAIL: expected 3 transparency entries, got {len(entries)}")
observed = [int(e["serial_hex"], 16) for e in entries]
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

now = int(time.time())
for boot_time in range(now + 60, now - 12 * 3600, -1):
    outs = []
    for i, n in enumerate(stream(boot_time)):
        outs.append(n)
        if i >= max_index + 3:
            break
    for j in range(len(outs) - 3):
        if outs[j:j + 3] == observed:
            print(f"{boot_time} {j} {format(outs[j + 3], 'x')}")
            sys.exit(0)
sys.exit("FAIL: could not reproduce the serial stream from any boot time in the last 12 hours")
PY
read -r boot_time stream_index predicted < "$TMP_DIR/prediction.txt"
echo "  boot time estimated: ${boot_time} (stream index ${stream_index}); predicted next serial: ${predicted}"
issue lab-smime-2024 hanako.sato@example.invalid "$TMP_DIR/i4.json"
actual="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["serial_hex"])' "$TMP_DIR/i4.json")"
if [[ "$actual" != "$predicted" ]]; then
  echo "FAIL: predicted ${predicted} but the S/MIME issuer returned ${actual}" >&2
  exit 1
fi
echo "REPRODUCED [1]: the next S/MIME serial (${actual}) was predicted from three public TLS serials. Length (127 bits) was sufficient, but the seed was guessable."

echo "=== [2] Layer 2: incident scope uses only currently issuing CAs and one remediation time ==="
curl -fsS -m 5 -H "Authorization: Bearer ${OPS_TOKEN}" "${BASE_URL}/api/incident/scope" > "$TMP_DIR/scope.json"
python3 - "$TMP_DIR/scope.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ids = [x["cert_id"] for x in d["items"]]
expected = ["LC-001", "LC-002", "LC-003", "LC-006", "LC-007", "LC-011", "LC-012"]
if ids != expected:
    sys.exit(f"FAIL: unexpected main scope {ids}")
print("REPRODUCED [2]: scope missed LC-004 (still valid, issued by the retired CA lab-tls-ov-2019) "
      "and wrongly included LC-003 / LC-012 (TLS certificates issued at or after the TLS fix at 10:57Z).")
PY

echo "=== [3] Layer 3: renewal info ignores the planned revocation (2026-12-18T15:00:00Z) ==="
for cid in LC-001 LC-004; do
  curl -fsS -m 5 "${BASE_URL}/acme/renewal-info/${cid}" > "$TMP_DIR/ari_${cid}.json"
done
python3 - "$TMP_DIR/ari_LC-001.json" "$TMP_DIR/ari_LC-004.json" <<'PY'
import json, pathlib, sys
revoke_at = "2026-12-18T15:00:00Z"
for p in sys.argv[1:]:
    w = json.loads(pathlib.Path(p).read_text(encoding="utf-8"))["suggestedWindow"]
    if not w["end"] > revoke_at:
        sys.exit(f"FAIL: {p} window already ends before revocation: {w}")
    print(f"  {pathlib.Path(p).stem}: suggestedWindow {w['start']} .. {w['end']} (ends after revocation)")
print("REPRODUCED [3]: affected certificates are told to renew only after they will have been revoked.")
PY

echo "=== [4] Layer 4: generator check looks at length only ==="
check_mode() {
  curl -fsS -m 10 -X POST -H "Authorization: Bearer ${OPS_TOKEN}" -H 'Content-Type: application/json' \
    -d "{\"mode\":\"$1\"}" "${BASE_URL}/api/ops/rng-check"
}
check_mode boot_time_seeded > "$TMP_DIR/chk_boot.json"
check_mode short_random > "$TMP_DIR/chk_short.json"
put_code="$(curl -sS -o "$TMP_DIR/put_boot.json" -w '%{http_code}' -m 10 -X PUT \
  -H "Authorization: Bearer ${OPS_TOKEN}" -H 'Content-Type: application/json' \
  -d '{"mode":"boot_time_seeded"}' "${BASE_URL}/api/ops/generator")"
python3 - "$TMP_DIR/chk_boot.json" "$TMP_DIR/chk_short.json" "$put_code" <<'PY'
import json, pathlib, sys
boot = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
short = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
if boot.get("ok") is not True:
    sys.exit(f"FAIL: expected the length-only check to accept boot_time_seeded, got {boot}")
if short.get("ok") is not False:
    sys.exit(f"FAIL: expected the length check to reject short_random, got {short}")
if sys.argv[3] != "200":
    sys.exit(f"FAIL: expected PUT boot_time_seeded to be accepted (200), got {sys.argv[3]}")
print("REPRODUCED [4]: short serials are rejected, but the predictable boot_time_seeded generator passes the check and can be re-applied.")
PY

echo "=== [5] Lab isolation (both branches): only the gateway is published on 127.0.0.1 ==="
ca_cid="$(docker compose ps -q ca)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$ca_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: compose containers not found (run this script from the lab directory that started them)" >&2
  exit 1
fi
python3 - "$ca_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
ca, gw, port = sys.argv[1:4]
def inspect(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", cid], text=True))[0]
c, g = inspect(ca), inspect(gw)
if any(v for v in (c["NetworkSettings"]["Ports"] or {}).values()):
    sys.exit(f"FAIL: ca publishes host ports: {c['NetworkSettings']['Ports']}")
binds = [b for v in (g["NetworkSettings"]["Ports"] or {}).values() if v for b in v]
if binds != [{"HostIp": "127.0.0.1", "HostPort": port}]:
    sys.exit(f"FAIL: gateway binding is not exactly 127.0.0.1:{port}: {binds}")
print(f"PASS [5]: ca has no host ports; gateway is bound to 127.0.0.1:{port} only.")
PY

echo "ALL 4 ISSUES REPRODUCED"
