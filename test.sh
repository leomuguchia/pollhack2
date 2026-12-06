#!/usr/bin/env bash
# test.sh
set -uo pipefail

API_ROOT="https://psara.awardpath.io/api"
AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE="$API_ROOT/awards/public/$AWARD_ID"
CHALLENGE_URL="$API_ROOT/awards/public/county-verification/challenge"
COUNTY_VERIFY="$API_ROOT/awards/public/county-verification"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
COUNTY="001"
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
JAR=/tmp/cookies.txt
rm -f "$JAR"

COMMON=(-H "Accept: application/json, text/plain, */*" \
        -H "Origin: https://psara.awardpath.io" \
        -H "Referer: https://psara.awardpath.io/" \
        -H "User-Agent: $UA" \
        -b "$JAR" -c "$JAR")

die() { echo "ABORT: $*" >&2; exit 1; }

# 1. challenge
echo "=== 1. challenge ==="
HTTP=$(curl -sS --max-time 60 -o /tmp/ch.json -w '%{http_code}' \
  "$CHALLENGE_URL?countyCode=$COUNTY" "${COMMON[@]}" || echo "000")
echo "  HTTP: $HTTP"
[ "$HTTP" = "200" ] || die "challenge failed"

# 2. solve
echo "=== 2. solve ==="
ALTCHA=$(python3 - /tmp/ch.json 2000000 2>/tmp/solver.err <<'PYEOF'
import base64, hashlib, json, sys, time
raw = json.load(open(sys.argv[1]))
ch = raw.get("challenge", raw)
params = ch.get("parameters", ch)
max_counter = int(sys.argv[2])
cost = int(params["cost"]); key_length = int(params.get("keyLength", 32))
salt = bytes.fromhex(params["salt"]); nonce = bytes.fromhex(params["nonce"])
key_prefix = params["keyPrefix"].lower()
counter_mode = params.get("counterMode", "uint32")
prefix_bytes = bytes.fromhex(key_prefix) if len(key_prefix) % 2 == 0 else None
n_prefix = len(prefix_bytes) if prefix_bytes else 0
found_counter = -1; found_hex = None
for counter in range(max_counter):
    password = nonce + (str(counter).encode() if counter_mode == "string" else counter.to_bytes(4, "big"))
    dk = hashlib.pbkdf2_hmac("sha256", password, salt, cost, dklen=key_length)
    hit = (dk[:n_prefix] == prefix_bytes) if prefix_bytes else dk.hex().startswith(key_prefix)
    if hit: found_counter = counter; found_hex = dk.hex(); break
if found_hex is None: sys.exit("no solution")
payload = {"challenge": ch, "solution": {"counter": found_counter, "derivedKey": found_hex, "time": 0}}
print(base64.b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode())
PYEOF
)
cat /tmp/solver.err >&2
[ -n "$ALTCHA" ] || die "solve failed"
echo "  altcha: ${ALTCHA:0:60}..."

# 3. credential
echo "=== 3. credential ==="
UUID=$(uuidgen)
HTTP=$(curl -sS --max-time 60 -o /tmp/cred.json -w '%{http_code}' \
  -X POST "$BASE/credential" "${COMMON[@]}" -H 'Content-Type: application/json' \
  -d "{\"deviceId\":\"$UUID\"}" || echo "000")
echo "  HTTP: $HTTP"
CRED=$(jq -r '.credential // empty' /tmp/cred.json)
[ -n "$CRED" ] || die "credential failed"
echo "  credential: ${CRED:0:50}..."

# 4. nominee-view (NEW — called before county verification in browser)
echo "=== 4. nominee-view ==="
HTTP=$(curl -sS --max-time 60 -o /tmp/nv.json -w '%{http_code}' \
  -X POST "$BASE/nominee-view" "${COMMON[@]}" -H 'Content-Type: application/json' \
  -d "{\"credential\":\"$CRED\"}" || echo "000")
echo "  HTTP: $HTTP"
echo "  body: $(cat /tmp/nv.json 2>/dev/null | head -c 200)"
[ "$HTTP" = "201" ] || [ "$HTTP" = "200" ] || die "nominee-view failed"

# 5. county verification
echo "=== 5. county verification ==="
V_BODY=$(jq -nc --arg c "$COUNTY" --arg a "$ALTCHA" '{countyCode:$c, altcha:$a}')
HTTP=$(curl -sS --max-time 60 -o /tmp/v.json -w '%{http_code}' \
  -X POST "$COUNTY_VERIFY" "${COMMON[@]}" -H 'Content-Type: application/json' \
  -d "$V_BODY" || echo "000")
echo "  HTTP: $HTTP"
echo "  body: $(cat /tmp/v.json 2>/dev/null | head -c 200)"
[ "$HTTP" = "201" ] || [ "$HTTP" = "200" ] || die "county verification failed"

# 6. vote
echo "=== 6. vote ==="
IDEM=$(uuidgen)
VOTE_BODY=$(jq -nc --arg r "$RECIPIENT" --arg d "$CRED" --arg c "$COUNTY" '{recipientId:$r, deviceId:$d, countyCode:$c}')
HTTP=$(curl -sS --max-time 60 -o /tmp/vote.json -w '%{http_code}' \
  -X POST "$BASE/vote" "${COMMON[@]}" -H 'Content-Type: application/json' \
  -H "Idempotency-Key: $IDEM" -d "$VOTE_BODY" || echo "000")
echo "  HTTP: $HTTP"
echo "  body: $(cat /tmp/vote.json 2>/dev/null | head -c 400)"

if [ "$HTTP" = "201" ]; then
  echo ""
  echo "SUCCESS: 5 requests + 1 solve"
  echo "Cookies set during flow:"
  cat "$JAR" | grep -v '^#' | awk '{print "  " $6 " = " $7}' | head -20
  exit 0
else
  echo ""
  echo "FAILED at vote ($HTTP)"
  echo "Cookies set during flow:"
  cat "$JAR" | grep -v '^#' | awk '{print "  " $6 " = " $7}' | head -20
  exit 1
fi