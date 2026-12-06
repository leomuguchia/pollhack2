#!/usr/bin/env bash
set -euo pipefail

# ================== CONFIG ==================
CYCLES="${CYCLES:-1000}"
COUNTY="${COUNTY:-023}"
OUTDIR="${OUTDIR:-votes_direct}"
# ============================================

API_ROOT="https://psara.awardpath.io/api"
PAGE_ID="eop-psara2026"
AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE="$API_ROOT/awards/public/$AWARD_ID"
CHALLENGE_URL="https://captcha.ngaosystems.com/challenge"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
CURL_MAX_TIME=90
CURL_CONNECT_TIMEOUT=30
MAX_COUNTER=2000000

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'

# colors
if [ -t 1 ]; then
  RST=$'\033[0m'; DIM=$'\033[2m'; BLD=$'\033[1m'
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; CYN=$'\033[36m'
  MAG=$'\033[35m'; BG_GRN=$'\033[42m'; BG_RED=$'\033[41m'; WHT=$'\033[97m'
else
  RST=""; DIM=""; BLD=""; RED=""; GRN=""; YEL=""; CYN=""; MAG=""
  BG_GRN=""; BG_RED=""; WHT=""
fi

mkdir -p "$OUTDIR"
LOG="$OUTDIR/cycles.tsv"
printf "cycle\tstatus\tvote_id\treason\ttotal_s\tvisit_ms\tchallenge_ms\tsolver_ms\tverify_ms\tcred_ms\tnv_ms\tvote_ms\n" > "$LOG"

uuidgen() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null \
    || python3 -c "import uuid; print(uuid.uuid4())"
}

now_ms() { date +%s%3N; }
el_ms() { echo $(( $(now_ms) - $1 )); }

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
payload = {"challenge": raw, "solution": {"counter": found_counter, "derivedKey": found_hex, "time": took_ms}}
print(base64.b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode())
PYEOF
}

# ---------------------------------------------------------------------------
# one step, prints a live status. Called from run_one.
#   step_update <cycle> <step> <state> <http> <ms>
# ---------------------------------------------------------------------------
STEP_NAMES=(visit challenge solver verify cred nominee vote)

step_update() {
  local cycle="$1" step="$2" state="$3" http="$4" ms="$5"
  local label short
  case "$step" in
    visit)     short="visit" ;;
    challenge) short="chal" ;;
    solver)    short="solve" ;;
    verify)    short="verify" ;;
    cred)      short="cred" ;;
    nominee)   short="nom" ;;
    vote)      short="vote" ;;
  esac
  local time_s
  if [ "${ms:-0}" -lt 1000 ]; then time_s="${ms}ms"
  else
    time_s="$(( ms / 1000 )).$(( (ms % 1000) / 100 ))s"
  fi
  case "$state" in
    run)  label="${YEL}${short} …${RST}" ;;
    ok)   label="${GRN}${short} ${http} ${time_s}${RST}" ;;
    fail) label="${RED}${short} ${http:-?} ${time_s}${RST}" ;;
  esac
  printf "\r\033[K  ${CYN}c%-2s${RST} ${label}" "$cycle"
}

run_one() {
  local cycle="$1"
  local wdir="$OUTDIR/c${cycle}"
  local rfile="$OUTDIR/result_c${cycle}.tsv"
  mkdir -p "$wdir"
  : > "$rfile"

  local cookie_jar="$wdir/cookies.txt"; : > "$cookie_jar"
  local common_headers=(
    -H "Accept: application/json, text/plain, */*"
    -H "Origin: https://psara.awardpath.io"
    -H "Referer: https://psara.awardpath.io/"
    -H "User-Agent: $UA"
  )
  local curl_opts=(--noproxy '*' --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" -b "$cookie_jar" -c "$cookie_jar")

  local c_start; c_start=$(now_ms)
  local t_visit=0 t_chal=0 t_solve=0 t_verify=0 t_cred=0 t_nv=0 t_vote=0
  local device_id

  printf "\033[2K  ${CYN}c%-2s${RST} ${DIM}start${RST}" "$cycle" >&2

  # visit
  step_update "$cycle" visit run 0 0
  local t0; t0=$(now_ms)
  device_id=$(uuidgen)
  local visit_status
  visit_status=$(curl -sS "${curl_opts[@]}" -o "$wdir/visit.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/pages/public/$PAGE_ID/visit" \
    "${common_headers[@]}" -H "Content-Type: application/json" \
    -d "{\"deviceId\":\"$device_id\"}" 2>/dev/null || true)
  [ -z "$visit_status" ] && visit_status="000"
  t_visit=$(el_ms "$t0")
  if [ "$visit_status" != "201" ] && [ "$visit_status" != "200" ]; then
    step_update "$cycle" visit fail "$visit_status" "$t_visit"
    printf "%d\t%s\t-\tvisit_fail\t%d\t%d\t0\t0\t0\t0\t0\t0\n" \
      "$cycle" "$visit_status" "$(( ( $(now_ms) - c_start ) / 1000 ))" "$t_visit" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 1
  fi
  step_update "$cycle" visit ok "$visit_status" "$t_visit"

  # challenge
  step_update "$cycle" challenge run 0 0
  t0=$(now_ms)
  local get_status
  get_status=$(curl -sS "${curl_opts[@]}" -o "$wdir/challenge.json" -w '%{http_code}' \
    "$CHALLENGE_URL" "${common_headers[@]}" 2>/dev/null || true)
  [ -z "$get_status" ] && get_status="000"
  t_chal=$(el_ms "$t0")
  if [ "$get_status" != "200" ]; then
    step_update "$cycle" challenge fail "$get_status" "$t_chal"
    printf "%d\t%s\t-\tchallenge_fail\t%d\t%d\t%d\t0\t0\t0\t0\t0\n" \
      "$cycle" "$get_status" "$(( ( $(now_ms) - c_start ) / 1000 ))" "$t_visit" "$t_chal" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 1
  fi
  step_update "$cycle" challenge ok "$get_status" "$t_chal"

  # solver
  step_update "$cycle" solver run 0 0
  t0=$(now_ms)
  local altcha_b64
  altcha_b64=$(solve_altcha "$(cat "$wdir/challenge.json")" 2>"$wdir/solver.log") || {
    t_solve=$(el_ms "$t0")
    step_update "$cycle" solver fail "000" "$t_solve"
    printf "%d\t000\t-\tsolver_fail\t%d\t%d\t%d\t%d\t0\t0\t0\t0\n" \
      "$cycle" "$(( ( $(now_ms) - c_start ) / 1000 ))" "$t_visit" "$t_chal" "$t_solve" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 1
  }
  t_solve=$(el_ms "$t0")
  step_update "$cycle" solver ok "200" "$t_solve"

  # verify
  step_update "$cycle" verify run 0 0
  t0=$(now_ms)
  local verify_body verify_status
  verify_body=$(jq -nc --arg c "$COUNTY" --arg a "$altcha_b64" '{countyCode:$c, altcha:$a}')
  verify_status=$(curl -sS "${curl_opts[@]}" -o "$wdir/post_verify.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/public/county-verification" \
    "${common_headers[@]}" -H "Content-Type: application/json" \
    -d "$verify_body" 2>/dev/null || true)
  [ -z "$verify_status" ] && verify_status="000"
  t_verify=$(el_ms "$t0")
  if [ "$verify_status" != "201" ] && [ "$verify_status" != "200" ]; then
    step_update "$cycle" verify fail "$verify_status" "$t_verify"
    printf "%d\t%s\t-\tverify_fail\t%d\t%d\t%d\t%d\t%d\t0\t0\t0\n" \
      "$cycle" "$verify_status" "$(( ( $(now_ms) - c_start ) / 1000 ))" "$t_visit" "$t_chal" "$t_solve" "$t_verify" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 1
  fi
  step_update "$cycle" verify ok "$verify_status" "$t_verify"

  # credential
  step_update "$cycle" cred run 0 0
  t0=$(now_ms)
  local cred_status cred
  cred_status=$(curl -sS "${curl_opts[@]}" -o "$wdir/credential.json" -w '%{http_code}' \
    -X POST "$BASE/credential" \
    "${common_headers[@]}" -H "Content-Type: application/json" \
    -d "{\"deviceId\":\"$device_id\"}" 2>/dev/null || true)
  [ -z "$cred_status" ] && cred_status="000"
  t_cred=$(el_ms "$t0")
  cred=$(jq -r '.credential // empty' "$wdir/credential.json" 2>/dev/null || true)
  if [ -z "$cred" ]; then
    step_update "$cycle" cred fail "$cred_status" "$t_cred"
    printf "%d\t%s\t-\tcredential_fail\t%d\t%d\t%d\t%d\t%d\t%d\t0\t0\n" \
      "$cycle" "$cred_status" "$(( ( $(now_ms) - c_start ) / 1000 ))" "$t_visit" "$t_chal" "$t_solve" "$t_verify" "$t_cred" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 1
  fi
  step_update "$cycle" cred ok "$cred_status" "$t_cred"

  # nominee-view
  step_update "$cycle" nominee run 0 0
  t0=$(now_ms)
  local nv_status
  nv_status=$(curl -sS "${curl_opts[@]}" -o "$wdir/nominee_view.json" -w '%{http_code}' \
    -X POST "$BASE/nominee-view" \
    "${common_headers[@]}" -H "Content-Type: application/json" \
    -d "$(jq -nc --arg c "$cred" '{credential:$c}')" 2>/dev/null || true)
  [ -z "$nv_status" ] && nv_status="000"
  t_nv=$(el_ms "$t0")
  if [ "$nv_status" != "201" ] && [ "$nv_status" != "200" ]; then
    step_update "$cycle" nominee fail "$nv_status" "$t_nv"
    printf "%d\t%s\t-\tnv_fail\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t0\n" \
      "$cycle" "$nv_status" "$(( ( $(now_ms) - c_start ) / 1000 ))" "$t_visit" "$t_chal" "$t_solve" "$t_verify" "$t_cred" "$t_nv" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 1
  fi
  step_update "$cycle" nominee ok "$nv_status" "$t_nv"

  # vote (direct connection from this PC)
  step_update "$cycle" vote run 0 0
  t0=$(now_ms)
  local idem vote_body vote_status vote_id
  local -a vote_headers=("${common_headers[@]}" -H "Content-Type: application/json")
  idem=$(uuidgen)
  vote_body=$(jq -nc --arg r "$RECIPIENT" --arg d "$cred" --arg c "$COUNTY" \
    '{recipientId:$r, deviceId:$d, countyCode:$c}')
  vote_status=$(curl -sS "${curl_opts[@]}" -o "$wdir/vote.json" -w '%{http_code}' \
    -X POST "$BASE/vote" \
    "${vote_headers[@]}" \
    -H "Idempotency-Key: $idem" \
    -d "$vote_body" 2>/dev/null || true)
  [ -z "$vote_status" ] && vote_status="000"
  t_vote=$(el_ms "$t0")
  vote_id=$(jq -r '.id // "-"' "$wdir/vote.json" 2>/dev/null || echo "-")

  local total; total=$(el_ms "$c_start")
  if [ "$vote_status" = "201" ]; then
    step_update "$cycle" vote ok "$vote_status" "$t_vote"
    printf "  ${GRN}${BLD}✓${RST}  ${DIM}%ss${RST}  vote_id=${DIM}%s${RST}\n" \
      "$((total/1000))" "$vote_id"
    printf "%d\t201\t%s\tok\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n" \
      "$cycle" "$vote_id" "$((total/1000))" \
      "$t_visit" "$t_chal" "$t_solve" "$t_verify" "$t_cred" "$t_nv" "$t_vote" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 0
  else
    step_update "$cycle" vote fail "$vote_status" "$t_vote"
    printf "  ${RED}${BLD}✗${RST}  ${DIM}%ss${RST}  vote=${vote_status}\n" \
      "$((total/1000))"
    printf "%d\t%s\t-\tvote_fail\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n" \
      "$cycle" "$vote_status" "$((total/1000))" \
      "$t_visit" "$t_chal" "$t_solve" "$t_verify" "$t_cred" "$t_nv" "$t_vote" > "$rfile"
    cat "$rfile" >> "$LOG"
    return 1
  fi
}

# ============================================================================
# MAIN — sequential, one worker per cycle
# ============================================================================
echo ">>> scapture.sh  CYCLES=$CYCLES  (1 worker per cycle, sequential)  county=$COUNTY"
echo ">>> log: $LOG"
echo ""

start_all=$(date +%s)
ok=0

for c in $(seq 1 "$CYCLES"); do
  printf "${MAG}${BLD}═══ cycle %s/%s ═══${RST}\n" "$c" "$CYCLES"
  t0=$(date +%s)
  if run_one "$c"; then
    ok=$((ok+1))
  fi
done

total_s=$(( $(date +%s) - start_all ))

echo ""
echo "${MAG}${BLD}═══ SUMMARY ═══${RST}"
awk -F'\t' 'NR>1 {c[$2]++} END {for (k in c) printf "  status %s: %d\n", k, c[k]}' "$LOG"
echo "  total time: ${total_s}s"
echo "  success: ${ok}/${CYCLES}"
echo "  full: $LOG"