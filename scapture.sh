#!/usr/bin/env bash
set -euo pipefail

# ================== CONFIG ==================
API_ROOT="https://psara.awardpath.io/api"
PAGE_ID="eop-psara2026"
AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE="$API_ROOT/awards/public/$AWARD_ID"
CHALLENGE_URL="https://captcha.ngaosystems.com/challenge"
COUNTY="001"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
OUTDIR="votes_diag"
CURL_MAX_TIME=90
CURL_CONNECT_TIMEOUT=30
MAX_COUNTER=2000000
# ============================================

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
COOKIE_JAR="$OUTDIR/cookies.txt"
mkdir -p "$OUTDIR"
: > "$COOKIE_JAR"

COMMON_HEADERS=(
  -H "Accept: application/json, text/plain, */*"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/"
  -H "User-Agent: $UA"
)
CURL_OPTS=(--max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" -b "$COOKIE_JAR" -c "$COOKIE_JAR")

uuidgen() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null \
    || python3 -c "import uuid; print(uuid.uuid4())"
}

# ---------------------------------------------------------------
# Solve ALTCHA. Emits the base64 blob the browser posts:
#   {"challenge": <raw JSON>, "solution": {"counter": N,
#    "derivedKey": "<full hex>", "time": <ms float>}}
#
# Byte layout (verified against county-worker.js + pow.js + pbkdf2.js):
#   password = hex_decode(nonce) || counter.to_bytes(4, "big")   [default mode]
#   password = hex_decode(nonce) || str(counter).encode()        [string mode]
#   salt     = hex_decode(salt)
#   PBKDF2-HMAC-SHA256(password, salt, iterations=cost, dkLen=keyLength)
# ---------------------------------------------------------------
solve_altcha() {
  python3 - "$1" "$MAX_COUNTER" <<'PYEOF'
import base64, hashlib, json, sys, time

raw = json.loads(sys.argv[1])
max_counter = int(sys.argv[2])

params = raw.get("parameters", raw)
algorithm = params["algorithm"]
if algorithm != "PBKDF2/SHA-256":
    sys.exit(f"Unsupported ALTCHA algorithm: {algorithm!r}")

cost         = int(params["cost"])
key_length   = int(params.get("keyLength", 32))
salt         = bytes.fromhex(params["salt"])
nonce        = bytes.fromhex(params["nonce"])
key_prefix   = params["keyPrefix"].lower()
counter_mode = params.get("counterMode", "uint32")

# Fast path: compare bytes instead of hex strings
prefix_bytes = bytes.fromhex(key_prefix) if len(key_prefix) % 2 == 0 else None
n_prefix     = len(prefix_bytes) if prefix_bytes else 0

t0 = time.perf_counter()
found_counter = -1
found_hex     = None

for counter in range(max_counter):
    if counter_mode == "string":
        password = nonce + str(counter).encode()
    else:
        password = nonce + counter.to_bytes(4, "big")
    dk = hashlib.pbkdf2_hmac("sha256", password, salt, cost, dklen=key_length)
    hit = (dk[:n_prefix] == prefix_bytes) if prefix_bytes else dk.hex().startswith(key_prefix)
    if hit:
        found_counter = counter
        found_hex     = dk.hex()
        break

if found_hex is None:
    sys.exit(f"No solution within {max_counter} iterations (keyPrefix={key_prefix})")

took_ms = round((time.perf_counter() - t0) * 1000, 1)
print(f"[solver] counter={found_counter} took={took_ms}ms", file=sys.stderr)

payload = {
    "challenge": raw,
    "solution": {
        "counter": found_counter,
        "derivedKey": found_hex,
        "time": took_ms,
    },
}
print(base64.b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode())
PYEOF
}

# =============================================================
# Step 0 — precheck
# =============================================================
echo "=== Step 0: GET /county-verification (precheck) ==="
pre_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/precheck.json" -w '%{http_code}' \
  "$API_ROOT/awards/public/county-verification" "${COMMON_HEADERS[@]}")
echo "HTTP $pre_status"
cat "$OUTDIR/precheck.json"; echo

VERIFIED=0
if jq -e --arg c "$COUNTY" '.countyCode == $c' "$OUTDIR/precheck.json" >/dev/null 2>&1; then
  echo ">>> Already verified for $COUNTY"
  VERIFIED=1
fi

# =============================================================
# Step 1 — register device
# =============================================================
DEVICE_ID=$(uuidgen)
echo "=== Step 1: POST /visit (deviceId=$DEVICE_ID) ==="
visit_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/visit.json" -w '%{http_code}' \
  -X POST "$API_ROOT/awards/pages/public/$PAGE_ID/visit" \
  "${COMMON_HEADERS[@]}" \
  -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE_ID\"}")
echo "HTTP $visit_status"
cat "$OUTDIR/visit.json"; echo

# =============================================================
# Step 2 — fetch + solve challenge, POST /county-verification
# =============================================================
if [ "$VERIFIED" -eq 0 ]; then
  echo "=== Step 2a: GET challenge from captcha host ==="
  get_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/challenge.json" -w '%{http_code}' \
    "$CHALLENGE_URL" "${COMMON_HEADERS[@]}")
  echo "HTTP $get_status"
  cat "$OUTDIR/challenge.json"; echo
  [ "$get_status" = "200" ] || { echo "FAIL: challenge fetch"; exit 1; }

  echo "=== Step 2b: Solve ALTCHA ==="
  altcha_b64=$(solve_altcha "$(cat "$OUTDIR/challenge.json")") || {
    echo "FAIL: ALTCHA solve"; exit 1;
  }
  echo "  solution b64 len: ${#altcha_b64}"

  echo "=== Step 2c: POST /county-verification ==="
  verify_body=$(jq -nc --arg c "$COUNTY" --arg a "$altcha_b64" \
    '{countyCode:$c, altcha:$a}')
  verify_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/post_verify.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/public/county-verification" \
    "${COMMON_HEADERS[@]}" \
    -H "Content-Type: application/json" \
    -d "$verify_body")
  echo "HTTP $verify_status"
  cat "$OUTDIR/post_verify.json"; echo
  if [ "$verify_status" != "201" ] && [ "$verify_status" != "200" ]; then
    echo "FAIL: county-verification rejected"; exit 1
  fi
fi

# =============================================================
# Step 3 — mint credential
# =============================================================
echo "=== Step 3: POST /credential ==="
cred_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/credential.json" -w '%{http_code}' \
  -X POST "$BASE/credential" \
  "${COMMON_HEADERS[@]}" \
  -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE_ID\"}")
echo "HTTP $cred_status"
cat "$OUTDIR/credential.json"; echo
CRED=$(jq -r '.credential // empty' "$OUTDIR/credential.json")
[ -n "$CRED" ] || { echo "FAIL: no credential"; exit 1; }

# =============================================================
# Step 4 — nominee-view
# =============================================================
echo "=== Step 4: POST /nominee-view ==="
nv_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/nominee_view.json" -w '%{http_code}' \
  -X POST "$BASE/nominee-view" \
  "${COMMON_HEADERS[@]}" \
  -H "Content-Type: application/json" \
  -d "$(jq -nc --arg c "$CRED" '{credential:$c}')")
echo "HTTP $nv_status"
cat "$OUTDIR/nominee_view.json"; echo
if [ "$nv_status" != "201" ] && [ "$nv_status" != "200" ]; then
  echo "FAIL: nominee-view rejected"; exit 1
fi

# =============================================================
# Step 5 — vote
# =============================================================
echo "=== Step 5: POST /vote ==="
IDEM=$(uuidgen)
vote_body=$(jq -nc --arg r "$RECIPIENT" --arg d "$CRED" --arg c "$COUNTY" \
  '{recipientId:$r, deviceId:$d, countyCode:$c}')
vote_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/vote.json" -w '%{http_code}' \
  -X POST "$BASE/vote" \
  "${COMMON_HEADERS[@]}" \
  -H "Content-Type: application/json" \
  -H "Idempotency-Key: $IDEM" \
  -d "$vote_body")
echo "HTTP $vote_status"
cat "$OUTDIR/vote.json"; echo

if [ "$vote_status" = "201" ]; then
  echo "SUCCESS"
else
  echo "FAIL: vote returned $vote_status"
  exit 1
fi