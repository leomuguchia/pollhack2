#!/usr/bin/env bash
# swork.sh — pure logic. Same 6 steps as scapture.sh.
# Emits JSON progress to --progress-file, final STATUS= line to stdout.

set -uo pipefail

# ============================================================================
# TUNABLES — tweak these
# ============================================================================
CURL_MAX_TIME=90
CURL_CONNECT_TIMEOUT=30
MAX_COUNTER=2000   # solve fails fast on hard challenges; no resource waste
# ============================================================================

# ---------- args ----------
PROXY=""; COUNTY=""; OUTDIR=""; WORKER_ID="0"; PROGRESS_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --proxy)         PROXY="$2";         shift 2 ;;
    --county)        COUNTY="$2";        shift 2 ;;
    --outdir)        OUTDIR="$2";        shift 2 ;;
    --worker-id)     WORKER_ID="$2";     shift 2 ;;
    --progress-file) PROGRESS_FILE="$2"; shift 2 ;;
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

# ---------- config ----------
API_ROOT="https://psara.awardpath.io/api"
PAGE_ID="eop-psara2026"
AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE="$API_ROOT/awards/public/$AWARD_ID"
CHALLENGE_URL="https://captcha.ngaosystems.com/challenge"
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
CURL_OPTS=(--max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" -b "$COOKIE_JAR" -c "$COOKIE_JAR")
[ -n "$PROXY" ] && CURL_OPTS+=(--proxy "$PROXY")

uuidgen() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null \
    || python3 -c "import uuid; print(uuid.uuid4())"
}

solve_altcha() {
  python3 - "$1" "$MAX_COUNTER" <<'PYEOF'
import base64, hashlib, json, sys, time
raw = json.loads(sys.argv[1])
max_counter = int(sys.argv[2])
params = raw.get("parameters", raw)
if params["algorithm"] != "PBKDF2/SHA-256":
    sys.exit(f"Unsupported ALTCHA algorithm: {params['algorithm']!r}")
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
payload = {"challenge": raw, "solution": {"counter": found_counter, "derivedKey": found_hex, "time": took_ms}}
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

# ============================================================
# Step 0 — precheck
# ============================================================
pre_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/precheck.json" -w '%{http_code}' \
  "$API_ROOT/awards/public/county-verification" "${COMMON_HEADERS[@]}" 2>/dev/null || true)
[ -z "$pre_status" ] && pre_status="000"
VERIFIED=0
if [ "$pre_status" = "200" ] && jq -e --arg c "$COUNTY" '.countyCode == $c' "$OUTDIR/precheck.json" >/dev/null 2>&1; then
  VERIFIED=1
  emit_progress verify done
fi

# ============================================================
# Step 1 — /visit
# ============================================================
emit_progress visit run
DEVICE_ID=$(uuidgen)
visit_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/visit.json" -w '%{http_code}' \
  -X POST "$API_ROOT/awards/pages/public/$PAGE_ID/visit" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE_ID\"}" 2>/dev/null || true)
[ -z "$visit_status" ] && visit_status="000"
if [ "$visit_status" != "201" ] && [ "$visit_status" != "200" ]; then
  die_step visit "$visit_status" "visit_fail"
fi
emit_progress visit done

# ============================================================
# Step 2 — challenge + solve + verify
# ============================================================
if [ "$VERIFIED" -eq 0 ]; then
  emit_progress verify run
  get_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/challenge.json" -w '%{http_code}' \
    "$CHALLENGE_URL" "${COMMON_HEADERS[@]}" 2>/dev/null || true)
  [ -z "$get_status" ] && get_status="000"
  [ "$get_status" = "200" ] || die_step verify "$get_status" "challenge_fail"
  altcha_b64=$(solve_altcha "$(cat "$OUTDIR/challenge.json")" 2>"$OUTDIR/solver.log") || {
    die_step verify "000" "solver_fail"
  }
  verify_body=$(jq -nc --arg c "$COUNTY" --arg a "$altcha_b64" '{countyCode:$c, altcha:$a}')
  verify_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/post_verify.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/public/county-verification" \
    "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
    -d "$verify_body" 2>/dev/null || true)
  [ -z "$verify_status" ] && verify_status="000"
  [ "$verify_status" = "201" ] || [ "$verify_status" = "200" ] || die_step verify "$verify_status" "verify_fail"
  emit_progress verify done
fi

# ============================================================
# Step 3 — /credential
# ============================================================
emit_progress cred run
cred_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/credential.json" -w '%{http_code}' \
  -X POST "$BASE/credential" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE_ID\"}" 2>/dev/null || true)
[ -z "$cred_status" ] && cred_status="000"
CRED=$(jq -r '.credential // empty' "$OUTDIR/credential.json" 2>/dev/null || true)
[ -n "$CRED" ] || die_step cred "$cred_status" "credential_fail"
emit_progress cred done

# ============================================================
# Step 4 — /nominee-view
# ============================================================
emit_progress nominee run
nv_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/nominee_view.json" -w '%{http_code}' \
  -X POST "$BASE/nominee-view" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -d "$(jq -nc --arg c "$CRED" '{credential:$c}')" 2>/dev/null || true)
[ -z "$nv_status" ] && nv_status="000"
[ "$nv_status" = "201" ] || [ "$nv_status" = "200" ] || die_step nominee "$nv_status" "nv_fail" "$CRED"
emit_progress nominee done

# ============================================================
# Step 5 — /vote
# ============================================================
emit_progress vote run
IDEM=$(uuidgen)
vote_body=$(jq -nc --arg r "$RECIPIENT" --arg d "$CRED" --arg c "$COUNTY" \
  '{recipientId:$r, deviceId:$d, countyCode:$c}')
vote_status=$(curl -sS "${CURL_OPTS[@]}" -o "$OUTDIR/vote.json" -w '%{http_code}' \
  -X POST "$BASE/vote" \
  "${COMMON_HEADERS[@]}" -H "Content-Type: application/json" \
  -H "Idempotency-Key: $IDEM" \
  -d "$vote_body" 2>/dev/null || true)
[ -z "$vote_status" ] && vote_status="000"
VOTE_ID=$(jq -r '.id // empty' "$OUTDIR/vote.json" 2>/dev/null || true)

if [ "$vote_status" = "201" ]; then
  emit_progress vote done
  emit_final "201" "$CRED" "$VOTE_ID" "ok"
  exit 0
else
  die_step vote "$vote_status" "vote_fail" "$CRED"
fi