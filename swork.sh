#!/usr/bin/env bash
# swork.sh — pure logic. Flow matches test.sh (the approved order).
# Order: challenge -> solve -> credential -> nominee-view -> county-verify -> vote
# Emits JSON progress to --progress-file, final STATUS= line to stdout.
# Exit codes: 0 = voted, 1 = flow failure, 3 = rate-limited at /vote (retryable).

set -uo pipefail

# ============================================================================
# TUNABLES
# ============================================================================
CURL_MAX_TIME=180
CURL_CONNECT_TIMEOUT=30
MAX_COUNTER=2000000           # 2M iterations — enough for cost=2000 challenges
STEP_DELAY="${STEP_DELAY:-5}" # seconds between network calls (0 = no pause)
# ============================================================================

# ---------- args ----------
PROXY=""; COUNTY=""; OUTDIR=""; WORKER_ID="0"; PROGRESS_FILE=""; EXIT_IP_LOG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --proxy)         PROXY="$2";         shift 2 ;;
    --county)        COUNTY="$2";        shift 2 ;;
    --outdir)        OUTDIR="$2";        shift 2 ;;
    --worker-id)     WORKER_ID="$2";     shift 2 ;;
    --progress-file) PROGRESS_FILE="$2"; shift 2 ;;
    --exit-ip-log)   EXIT_IP_LOG="$2";   shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUTDIR" ] || { echo "missing --outdir" >&2; exit 2; }
[ -n "$COUNTY" ] || { echo "missing --county" >&2; exit 2; }

emit_progress() {
  [ -n "$PROGRESS_FILE" ] || return 0
  printf '{"worker":"%s","step":"%s","state":"%s","ts":%d}\n' \
    "$WORKER_ID" "$1" "$2" "$(date +%s%3N)" >> "$PROGRESS_FILE"
}

pace_next_call() {
  if [[ "$STEP_DELAY" =~ ^[0-9]+$ ]] && [ "$STEP_DELAY" -gt 0 ]; then
    sleep "$STEP_DELAY"
  fi
}

# ---------- config ----------
API_ROOT="https://psara.awardpath.io/api"
AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE="$API_ROOT/awards/public/$AWARD_ID"
CHALLENGE_URL="$API_ROOT/awards/public/county-verification/challenge"
COUNTY_VERIFY_URL="$API_ROOT/awards/public/county-verification"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
COOKIE_JAR="$OUTDIR/cookies.txt"
mkdir -p "$OUTDIR"; : > "$COOKIE_JAR"

COMMON_HEADERS=(
  -H "Accept: application/json, text/plain, */*"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/"
  -H "User-Agent: $UA"
)

# 1. Standard options (uses Tor proxy)
CURL_OPTS=(--max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" -b "$COOKIE_JAR" -c "$COOKIE_JAR")
[ -n "$PROXY" ] && CURL_OPTS+=(--proxy "$PROXY")

# 2. NOPROXY options (ignores Tor, uses direct connection)
CURL_OPTS_NOPROXY=(--max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" -b "$COOKIE_JAR" -c "$COOKIE_JAR")

uuidgen() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null \
    || python3 -c "import uuid; print(uuid.uuid4())"
}

solve_altcha() {
  python3 - "$1" "$MAX_COUNTER" <<'PYEOF'
import base64, hashlib, json, sys, time
raw = json.load(open(sys.argv[1]))
max_counter = int(sys.argv[2])
ch = raw.get("challenge", raw)
params = ch.get("parameters", ch)
if params.get("algorithm") != "PBKDF2/SHA-256":
    sys.exit(f"Unsupported ALTCHA algorithm: {params.get('algorithm')!r}")
cost         = int(params["cost"])
key_length   = int(params.get("keyLength", 32))
salt         = bytes.fromhex(params["salt"])
nonce        = bytes.fromhex(params["nonce"])
key_prefix   = params["keyPrefix"].lower()
counter_mode = params.get("counterMode", "uint32")
prefix_bytes = bytes.fromhex(key_prefix) if len(key_prefix) % 2 == 0 else None
n_prefix     = len(prefix_bytes) if prefix_bytes else 0
t0 = time.perf_counter()
found_counter = -1
found_hex     = None
for counter in range(max_counter):
    password = nonce + (str(counter).encode() if counter_mode == "string" else counter.to_bytes(4, "big"))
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
payload = {"challenge": ch, "solution": {"counter": found_counter, "derivedKey": found_hex, "time": took_ms}}
print(base64.b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode())
PYEOF
}

emit_final() {
  printf "STATUS=%s CRED=%s VOTE_ID=%s REASON=%s\n" \
    "$1" "${2:0:16}" "${3:--}" "${4:-unknown}"
}

die_step() {
  local step="$1" http="$2" reason="$3" cred="${4:-}"
  emit_progress "$step" "fail"
  emit_final "$http" "$cred" "" "$reason"
  exit 1
}

die_ratelimited() {
  local cred="${1:-}"
  emit_progress vote "ratelimited"
  emit_final "429" "$cred" "" "rate_limited"
  exit 3
}

# ============================================================
# Step 0 — log exit IP (for collision detection)
# ============================================================
if [ -n "$EXIT_IP_LOG" ] && [ -n "$PROXY" ]; then
  EXIT_IP=$(curl -sS --max-time 20 --connect-timeout 10 --proxy "$PROXY" "https://api.ipify.org" 2>/dev/null || echo "unknown")
  printf '{"worker":"%s","exit_ip":"%s","ts":%d}\n' \
    "$WORKER_ID" "$EXIT_IP" "$(date +%s%3N)" >> "$EXIT_IP_LOG"
fi

# ============================================================
# Step 1 — GET challenge (TOR)
# ============================================================
pace_next_call
emit_progress challenge run
get_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/challenge.json" -w '%{http_code}' \
  "$CHALLENGE_URL?countyCode=$COUNTY" "${COMMON_HEADERS[@]}" 2>/dev/null || true)
[ -z "$get_status" ] && get_status="000"
[ "$get_status" = "200" ] || die_step challenge "$get_status" "challenge_fail"
emit_progress challenge done

# ============================================================
# Step 2 — solve ALTCHA
# ============================================================
emit_progress solve run
altcha_b64=$(solve_altcha "$OUTDIR/challenge.json" 2>"$OUTDIR/solver.log") || {
  die_step solve "000" "solver_fail"
}
emit_progress solve done

# ============================================================
# Step 3 — POST credential (TOR)
# ============================================================
pace_next_call
emit_progress cred run
DEVICE_ID=$(uuidgen)
cred_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/credential.json" -w '%{http_code}' \
  -X POST "$BASE/credential" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE_ID\"}" 2>/dev/null || true)
[ -z "$cred_status" ] && cred_status="000"
CRED=$(jq -r '.credential // empty' "$OUTDIR/credential.json" 2>/dev/null || true)
[ -n "$CRED" ] || die_step cred "$cred_status" "credential_fail"
emit_progress cred done

# ============================================================
# Step 4 — POST nominee-view (TOR)
# ============================================================
pace_next_call
emit_progress nominee run
nv_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/nominee_view.json" -w '%{http_code}' \
  -X POST "$BASE/nominee-view" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -d "$(jq -nc --arg c "$CRED" '{credential:$c}')" 2>/dev/null || true)
[ -z "$nv_status" ] && nv_status="000"
[ "$nv_status" = "201" ] || [ "$nv_status" = "200" ] || die_step nominee "$nv_status" "nv_fail" "$CRED"
emit_progress nominee done

# ============================================================
# Step 5 — POST county-verification (TOR)
# ============================================================
pace_next_call
emit_progress verify run
verify_body=$(jq -nc --arg c "$COUNTY" --arg a "$altcha_b64" '{countyCode:$c, altcha:$a}')
verify_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/post_verify.json" -w '%{http_code}' \
  -X POST "$COUNTY_VERIFY_URL" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -d "$verify_body" 2>/dev/null || true)
[ -z "$verify_status" ] && verify_status="000"
[ "$verify_status" = "201" ] || [ "$verify_status" = "200" ] || die_step verify "$verify_status" "verify_fail" "$CRED"
emit_progress verify done

# ============================================================
# Step 6 — POST vote (NO PROXY / HOME IP)
# ============================================================
pace_next_call
emit_progress vote run
IDEM=$(uuidgen)
vote_body=$(jq -nc --arg r "$RECIPIENT" --arg d "$CRED" --arg c "$COUNTY" \
  '{recipientId:$r, deviceId:$d, countyCode:$c}')

# Notice we use CURL_OPTS_NOPROXY here instead of CURL_OPTS!
vote_status=$(curl -sS "${CURL_OPTS_NOPROXY[@]}" -o "$OUTDIR/vote.json" -w '%{http_code}' \
  -X POST "$BASE/vote" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -H "Idempotency-Key: $IDEM" \
  -d "$vote_body" 2>/dev/null || true)

[ -z "$vote_status" ] && vote_status="000"
VOTE_ID=$(jq -r '.id // empty' "$OUTDIR/vote.json" 2>/dev/null || true)

case "$vote_status" in
  201)
    emit_progress vote done
    emit_final "201" "$CRED" "$VOTE_ID" "ok"
    exit 0
    ;;
  429)
    die_ratelimited "$CRED"
    ;;
  *)
    die_step vote "$vote_status" "vote_fail" "$CRED"
    ;;
esac