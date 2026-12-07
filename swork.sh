#!/usr/bin/env bash
# swork.sh — pure curl flow for psara 2026.
# Flow: page load -> visit -> challenge -> credential -> vote
# All requests go to the origin IP via --resolve, bypassing Cloudflare.
# One vote per invocation. vote.sh handles parallelism and IP rotation.
#
# Exit codes:
#   0  voted (201 from /vote)
#   1  flow failure (bad status, validation fail, no cookie)
#   2  bad args
#   3  rate-limited (429 from /vote)
#   4  proxy rotated mid-flow (page IP != vote_pre IP)
#
# NOTE: --resolve is a *client-side* DNS override. When --proxy is also set,
# many HTTP proxies ignore it and do their own DNS resolution. If the proxy
# resolves psara.awardpath.io normally, it goes through Cloudflare, not the
# origin. To force origin routing through a proxy, the proxy must support
# destination routing (some providers do; most don't). See the warning printed
# when --proxy is used.

set -uo pipefail

# ============================================================================
# TUNABLES
# ============================================================================
CURL_MAX_TIME=60
CURL_CONNECT_TIMEOUT=20
STEP_DELAY="${STEP_DELAY:-2}"
ORIGIN_IP="${ORIGIN_IP:-66.96.83.3}"

# /vote verification is slow when it succeeds (observed 77s); 240 gives headroom.
# A rate-limited (429) response is fast (~1-2s) and does not need this budget.
VOTE_TIMEOUT="${VOTE_TIMEOUT:-240}"
VOTE_CONNECT_TIMEOUT="${VOTE_CONNECT_TIMEOUT:-30}"

# IP trace budget: api.ipify.org through a proxy can be slow; 10s is the cap.
IP_TRACE_TIMEOUT="${IP_TRACE_TIMEOUT:-10}"

# When set to 1, skip the credential-binding validation (for debug only).
SKIP_CRED_VALIDATION="${SKIP_CRED_VALIDATION:-0}"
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
    --exit-ip-log)   shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUTDIR" ] || { echo "missing --outdir" >&2; exit 2; }
[ -n "$COUNTY" ] || { echo "missing --county" >&2; exit 2; }

# Warn loudly if both --proxy and --resolve are in play, because their
# interaction is the single most confusing failure mode in this script.
if [ -n "$PROXY" ]; then
  echo "[warn] --proxy set: many HTTP proxies ignore --resolve and do their own" >&2
  echo "[warn] DNS. If this proxy resolves psara.awardpath.io normally, traffic" >&2
  echo "[warn] goes through Cloudflare, NOT to ORIGIN_IP=${ORIGIN_IP}." >&2
  echo "[warn] To verify: curl -v --proxy '${PROXY}' https://psara.awardpath.io/ | grep 'Connected to'" >&2
fi

emit_progress() {
  [ -n "$PROGRESS_FILE" ] || return 0
  printf '{"worker":"%s","step":"%s","state":"%s","ts":%d}\n' \
    "$WORKER_ID" "$1" "$2" "$(date +%s%3N)" >> "$PROGRESS_FILE"
}
pace() {
  if [[ "$STEP_DELAY" =~ ^[0-9]+$ ]] && [ "$STEP_DELAY" -gt 0 ]; then sleep "$STEP_DELAY"; fi
}
now_ms() { date +%s%3N; }

# ---------- config ----------
API_ROOT="https://psara.awardpath.io/api"
PAGE_ID="eop-psara2026"
AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE="$API_ROOT/awards/public/$AWARD_ID"
CHALLENGE_URL="$API_ROOT/awards/public/county-verification/challenge"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
COOKIE_JAR="$OUTDIR/cookies.txt"
FAIL_LOG="$OUTDIR/failures.log"
IP_LOG="$OUTDIR/ip_trace.log"
CURL_ERR="$OUTDIR/curl_err.log"
mkdir -p "$OUTDIR"
: > "$COOKIE_JAR"; : > "$FAIL_LOG"; : > "$IP_LOG"; : > "$CURL_ERR"

# ---------- helpers ----------
uuidgen_() { cat /proc/sys/kernel/random/uuid 2>/dev/null || python3 -c "import uuid;print(uuid.uuid4())"; }

# Parse "uuid.exp.sig" -> "uuid exp sig_len human_date"
# Field 2 (timestamp) is treated as ms if 13+ digits, else seconds.
cred_fields() {
  local c="$1" p1 p2 p3 human="?"
  IFS='.' read -r p1 p2 p3 <<< "$c"
  if [[ "$p2" =~ ^[0-9]+$ ]]; then
    if [ "${#p2}" -ge 13 ]; then
      human=$(date -u -d "@$(( p2 / 1000 ))" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "?")
    else
      human=$(date -u -d "@$p2" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "?")
    fi
  fi
  printf '%s %s %s %s\n' "$p1" "${p2:-}" "${#p3}" "$human"
}

log_cred() {
  local step="$1" cred="$2" uuid exp siglen human
  read -r uuid exp siglen human < <(cred_fields "$cred")
  {
    echo "--- CRED ($step) ---"
    echo "  uuid=$uuid"
    echo "  field2=$exp ($human)"
    echo "  sig_len=$siglen"
  } >> "$FAIL_LOG"
}

# Validate the minted credential. Returns 0 on success, 1 on failure.
# FIX: read the 4th field (human date) into a throwaway var, and check
# sig_len (3rd field) not "clen".
validate_credential() {
  local cred="$1" expect_uuid="$2" cuuid cexp csig _human
  read -r cuuid cexp csig _human < <(cred_fields "$cred")
  local ok=1 reason=""

  if [ -z "$cuuid" ] || [ -z "$cexp" ] || [ -z "$csig" ]; then
    ok=0; reason="credential_missing_fields"
  elif [ "$cuuid" != "$expect_uuid" ]; then
    ok=0; reason="credential_device_mismatch"
  elif ! [[ "$cexp" =~ ^[0-9]+$ ]]; then
    ok=0; reason="credential_expiry_nonnumeric"
  elif [ "$csig" -ne 64 ]; then
    ok=0; reason="credential_sig_wrong_len"
  fi

  if [ "$ok" -eq 0 ]; then
    {
      echo "=== CRED VALIDATION FAILED ==="
      echo "  reason:        $reason"
      echo "  expected_uuid: $expect_uuid"
      echo "  got_uuid:      ${cuuid:-<empty>}"
      echo "  got_exp:       ${cexp:-<empty>}"
      echo "  got_sig_len:   ${csig:-0}"
      echo "  raw:           ${cred:0:80}..."
    } >> "$FAIL_LOG"
    return 1
  fi
  return 0
}

have_county_cookie() { grep -q 'psara_county_verified' "$COOKIE_JAR" 2>/dev/null; }
cookie_summary() { awk '$6=="psara_county_verified"{print $7}' "$COOKIE_JAR" 2>/dev/null | tail -1; }

log_fail() {
  local step="$1" status="$2" body_file="$3" headers_file="$4"
  {
    echo "=========================================="
    echo "STEP:    $step"
    echo "STATUS:  $status"
    echo "TIME:    $(date -Iseconds)"
    echo "WORKER:  $WORKER_ID"
    echo "PROXY:   ${PROXY:-<none>}"
    echo "ORIGIN:  $ORIGIN_IP"
    echo "--- response body ---"
    head -c 2000 "$body_file" 2>/dev/null
    echo ""
    echo "--- response headers ---"
    grep -iE 'server:|cf-ray:|x-ratelimit|retry-after|proxy-|via:|x-cache:|content-type:' "$headers_file" 2>/dev/null | head -20
    echo ""
    if [ -s "$CURL_ERR" ]; then
      echo "--- curl stderr ---"
      head -5 "$CURL_ERR"
      echo ""
    fi
  } >> "$FAIL_LOG"
}

# IP trace: writes to IP_LOG, echoes to stderr, optionally sets $2 to the IP.
trace_ip() {
  local step="$1" outvar="${2:-}" ip t0 t1 dur
  t0=$(now_ms)
  ip=$("${CURL[@]}" -sS --max-time "$IP_TRACE_TIMEOUT" "https://api.ipify.org" 2>/dev/null || echo "unknown")
  t1=$(now_ms); dur=$((t1 - t0))
  printf '{"worker":"%s","step":"%s","exit_ip":"%s","ms":%d,"ts":%d}\n' \
    "$WORKER_ID" "$step" "$ip" "$dur" "$(now_ms)" >> "$IP_LOG"
  echo "[ip] step=$step exit_ip=$ip (${dur}ms)" >&2
  [ -n "$outvar" ] && printf -v "$outvar" '%s' "$ip"
}

COMMON=(
  -H "Accept: application/json, text/plain, */*"
  -H "Accept-Language: en-US,en;q=0.9"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/vote/public/${AWARD_ID}?view=nominees&pageToken=${PAGE_ID}&countyCode=${COUNTY}"
  -H "Sec-Fetch-Dest: empty"
  -H "Sec-Fetch-Mode: cors"
  -H "Sec-Fetch-Site: same-origin"
  -H "Sec-CH-UA: \"Google Chrome\";v=\"156\", \"Chromium\";v=\"156\", \"Not_A Brand\";v=\"24\""
  -H "Sec-CH-UA-Mobile: ?0"
  -H "Sec-CH-UA-Platform: \"Linux\""
  -H "User-Agent: $UA"
)
CURL=(curl -sS --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT"
      -b "$COOKIE_JAR" -c "$COOKIE_JAR"
      -D "$OUTDIR/last_headers.txt"
      --resolve "psara.awardpath.io:443:${ORIGIN_IP}"
      "${COMMON[@]}")
[ -n "$PROXY" ] && CURL+=(--proxy "$PROXY")

emit_final() {
  printf "STATUS=%s CRED=%s VOTE_ID=%s REASON=%s\n" \
    "$1" "${2:0:16}" "${3:--}" "${4:-unknown}"
}
die_step() {
  local step="$1" http="$2" reason="$3" cred="${4:-}"
  emit_progress "$step" "fail"
  log_fail "$step" "$http" "$OUTDIR/${step_file[$step]:-last_body.txt}" "$OUTDIR/last_headers.txt"
  emit_final "$http" "$cred" "" "$reason"
  [ "$reason" = "proxy_rotated" ] && exit 4
  exit 1
}

declare -A step_file=(
  [page]="page.html"
  [visit]="visit.json"
  [challenge]="challenge.json"
  [cred]="credential.json"
  [vote]="vote.json"
)

# ============================================================
# Step 1 — page load (HTML)
# ============================================================
pace; emit_progress "page" "run"
PAGE_URL="https://psara.awardpath.io/vote/public/${AWARD_ID}?view=nominees&pageToken=${PAGE_ID}&countyCode=${COUNTY}"
: > "$CURL_ERR"
page_status=$("${CURL[@]}" \
  -H "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" \
  -H "Sec-Fetch-Dest: document" -H "Sec-Fetch-Mode: navigate" -H "Sec-Fetch-Site: none" \
  -H "Upgrade-Insecure-Requests: 1" \
  -o "$OUTDIR/page.html" -w '%{http_code}' \
  "$PAGE_URL" 2>"$CURL_ERR" || true)
[ -z "$page_status" ] && page_status="000"
[ "$page_status" = "200" ] || die_step page "$page_status" "page_fail"

PAGE_IP=""
trace_ip "page" PAGE_IP
emit_progress "page" "done"

# ============================================================
# Step 2 — visit
# ============================================================
pace; emit_progress "visit" "run"
DEVICE_ID=$(uuidgen_)
: > "$CURL_ERR"
visit_status=$("${CURL[@]}" -X POST -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE_ID\"}" \
  -o "$OUTDIR/visit.json" -w '%{http_code}' \
  "$API_ROOT/awards/pages/public/$PAGE_ID/visit" 2>"$CURL_ERR" || true)
[ -z "$visit_status" ] && visit_status="000"
[ "$visit_status" = "201" ] || [ "$visit_status" = "200" ] || die_step visit "$visit_status" "visit_fail"
emit_progress "visit" "done"

# ============================================================
# Step 3 — challenge (sets psara_county_verified cookie)
# ============================================================
pace; emit_progress "challenge" "run"
: > "$CURL_ERR"
ch_status=$("${CURL[@]}" \
  -o "$OUTDIR/challenge.json" -w '%{http_code}' \
  "$CHALLENGE_URL?countyCode=$COUNTY" 2>"$CURL_ERR" || true)
[ -z "$ch_status" ] && ch_status="000"
if [ "$ch_status" != "200" ]; then
  echo "--- challenge body ($ch_status) ---" >&2
  head -c 500 "$OUTDIR/challenge.json" >&2 2>/dev/null || true; echo >&2
  die_step challenge "$ch_status" "challenge_fail"
fi
CH_COOKIE=$(cookie_summary)
if [ -n "$CH_COOKIE" ]; then
  read -r c1 c2 c3 c4 < <(cred_fields "$CH_COOKIE")
  echo "[challenge] cookie county=$c1 issued=$c2 ($c4) sig_len=$c3" >&2
fi
emit_progress "challenge" "done"

# ============================================================
# Step 4 — credential
# ============================================================
pace; emit_progress "cred" "run"
: > "$CURL_ERR"
cred_status=$("${CURL[@]}" -X POST -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE_ID\"}" \
  -o "$OUTDIR/credential.json" -w '%{http_code}' \
  "$BASE/credential" 2>"$CURL_ERR" || true)
[ -z "$cred_status" ] && cred_status="000"
CRED=$(jq -r '.credential // empty' "$OUTDIR/credential.json" 2>/dev/null || true)
[ -n "$CRED" ] || die_step cred "$cred_status" "credential_fail"
log_cred "as-issued" "$CRED"

if [ "$SKIP_CRED_VALIDATION" != "1" ]; then
  if ! validate_credential "$CRED" "$DEVICE_ID"; then
    echo "[cred] validation failed — see failures.log" >&2
    die_step cred "mismatch" "credential_malformed" "$CRED"
  fi
fi

RISK=$(jq -r '.riskLevel // "unknown"' "$OUTDIR/credential.json" 2>/dev/null || echo unknown)
IDV=$(jq  -r '.identityVerified // "?"' "$OUTDIR/credential.json" 2>/dev/null || echo '?')
echo "[cred] status=$cred_status riskLevel=$RISK identityVerified=$IDV" >&2
printf '{"worker":"%s","step":"cred","riskLevel":"%s","identityVerified":%s,"ts":%d}\n' \
  "$WORKER_ID" "$RISK" "$IDV" "$(now_ms)" >> "$IP_LOG"
emit_progress "cred" "done"

# ============================================================
# Step 5 — vote  (201 = accepted; 429 = rate-limited)
# ============================================================
pace; emit_progress "vote" "run"

# Precondition: /vote requires the county cookie set in step 3.
if ! have_county_cookie; then
  echo "[vote] no psara_county_verified in jar — failing fast" >&2
  die_step vote "nocookie" "no_county_cookie" "$CRED"
fi

# FLAW-1 fix: check for mid-flow proxy rotation BEFORE spending the vote.
VOTE_PRE_IP=""
trace_ip "vote_pre" VOTE_PRE_IP
if [ -n "$PAGE_IP" ] && [ -n "$VOTE_PRE_IP" ] \
   && [ "$PAGE_IP" != "unknown" ] && [ "$VOTE_PRE_IP" != "unknown" ] \
   && [ "$PAGE_IP" != "$VOTE_PRE_IP" ]; then
  echo "[vote] proxy rotated mid-flow: page=$PAGE_IP vote_pre=$VOTE_PRE_IP" >&2
  die_step vote "rotated" "proxy_rotated" "$CRED"
fi

IDEM=$(uuidgen_)
: > "$CURL_ERR"
t0=$(now_ms)
vote_status=$("${CURL[@]}" --max-time "$VOTE_TIMEOUT" --connect-timeout "$VOTE_CONNECT_TIMEOUT" \
  -X POST -H "Content-Type: application/json" \
  -H "Idempotency-Key: $IDEM" \
  -d "{\"recipientId\":\"$RECIPIENT\",\"deviceId\":\"$CRED\",\"countyCode\":\"$COUNTY\"}" \
  -o "$OUTDIR/vote.json" -w '%{http_code}' \
  "$BASE/vote" 2>"$CURL_ERR" || true)
t1=$(now_ms); elapsed=$((t1 - t0))
[ -z "$vote_status" ] && vote_status="000"
VOTE_ID=$(jq -r '.id // empty' "$OUTDIR/vote.json" 2>/dev/null || true)

# Post-vote IP trace (informational; the gate was vote_pre above).
VOTE_IP=""
trace_ip "vote" VOTE_IP
printf '{"worker":"%s","step":"vote","exit_ip":"%s","vote_status":"%s","elapsed_ms":%d,"ts":%d}\n' \
  "$WORKER_ID" "$VOTE_IP" "$vote_status" "$elapsed" "$(now_ms)" >> "$IP_LOG"
echo "[vote] status=$vote_status elapsed=${elapsed}ms ip=$VOTE_IP timeout=${VOTE_TIMEOUT}s" >&2

case "$vote_status" in
  201)
    echo "[vote] body: $(head -c 800 "$OUTDIR/vote.json")" >&2
    emit_progress vote done
    emit_final "201" "$CRED" "$VOTE_ID" "ok"
    exit 0 ;;
  429)
    RA=$(grep -i '^retry-after:' "$OUTDIR/last_headers.txt" 2>/dev/null | tr -d '\r' | awk '{print $2}')
    echo "[vote] 429 retry-after=${RA:-<none>} elapsed=${elapsed}ms" >&2
    emit_progress vote ratelimited
    emit_final "429" "$CRED" "" "rate_limited"
    exit 3 ;;
  409)
    echo "--- vote 409 body ---" >&2; head -c 500 "$OUTDIR/vote.json" >&2 2>/dev/null || true; echo >&2
    emit_progress vote "conflict"
    emit_final "409" "$CRED" "" "already_voted"
    exit 1 ;;
  403)
    echo "--- vote 403 body ---" >&2; head -c 500 "$OUTDIR/vote.json" >&2 2>/dev/null || true; echo >&2
    die_step vote "$vote_status" "vote_forbidden" "$CRED" ;;
  000)
    # curl never got a response. Usually TLS-level kill or timeout.
    echo "--- vote 000 (no HTTP response) ---" >&2
    head -5 "$CURL_ERR" >&2 2>/dev/null || true
    die_step vote "000" "vote_no_response" "$CRED" ;;
  *)
    echo "--- vote body ($vote_status) ---" >&2; head -c 500 "$OUTDIR/vote.json" >&2 2>/dev/null || true; echo >&2
    die_step vote "$vote_status" "vote_fail" "$CRED" ;;
esac