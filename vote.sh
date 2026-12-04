#!/usr/bin/env bash
set -euo pipefail

# ================== CONFIG ==================
N=5
WORKERS=5
API_ROOT="https://psara.awardpath.io/api"
PAGE_ID="eop-psara2026"
AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE="$API_ROOT/awards/public/$AWARD_ID"
export CHALLENGE_URL="https://captcha.ngaosystems.com/challenge"
export MAX_COUNTER=2000000
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" "031" "033" "035" "037" "039" "041" "043" "045" "047")
OUTDIR="votes"
WORKER_SCRIPT="./worker.sh"
CURL_MAX_TIME=120
export CURL_CONNECT_TIMEOUT=15
PACE_SECONDS=20
MAX_CONSECUTIVE_FAILS=3
STAGGER_MAX_SECONDS=10

# Torlanes integration settings
TORLANES_START_PORT="${TORLANES_START_PORT:-${START_PORT:-9050}}"
TORLANES_WAIT_SECONDS="${TORLANES_WAIT_SECONDS:-60}"
TOR_PORTS=()
# ============================================

(( N >= 1 ))
(( WORKERS >= 1 ))
[ -x "$WORKER_SCRIPT" ] || { echo "Missing executable worker script: $WORKER_SCRIPT" >&2; exit 1; }

torlanes_status_short() {
  if command -v torlanes >/dev/null 2>&1; then
    torlanes status -s 2>/dev/null && return 0
    if sudo -n true >/dev/null 2>&1; then
      sudo torlanes status -s 2>/dev/null && return 0
    fi
  fi
  return 1
}

wait_for_torlanes_ready() {
  local max_wait="$1"
  local elapsed=0
  local status_line=""

  if ! command -v torlanes >/dev/null 2>&1; then
    echo "ERROR: 'torlanes' CLI not found in PATH." >&2
    exit 1
  fi

  while [ "$elapsed" -lt "$max_wait" ]; do
    if status_line="$(torlanes_status_short)"; then
      echo ">>> torlanes ready: ${status_line}" >&2
      return 0
    fi
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done

  echo "ERROR: torlanes did not report ready within ${max_wait}s (last status: ${status_line:-unavailable})." >&2
  exit 1
}

load_torlanes_ports() {
  local status_line active_count end_port
  status_line="$(torlanes_status_short)"
  active_count="$(awk -F'[/ ]' '/ready/ {print $1; exit}' <<<"$status_line")"

  if ! [[ "$active_count" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: unable to parse active instance count from torlanes status: '${status_line}'" >&2
    exit 1
  fi

  end_port=$(( TORLANES_START_PORT + active_count - 1 ))
  TOR_PORTS=($(seq "$TORLANES_START_PORT" "$end_port"))
}

wait_for_torlanes_ready "$TORLANES_WAIT_SECONDS"
load_torlanes_ports

(( ${#TOR_PORTS[@]} >= 1 ))
(( ${#TOR_PORTS[@]} >= WORKERS ))

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
COMMON_HEADERS=(
  -H "Accept: application/json, text/plain, */*"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/"
  -H "User-Agent: $UA"
)

uuidgen() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null && return
  command -v powershell >/dev/null 2>&1 && \
    powershell -NoProfile -Command "[guid]::NewGuid().ToString()" 2>/dev/null | tr -d '\r' && return
  command -v python3 >/dev/null 2>&1 && \
    python3 -c "import uuid; print(uuid.uuid4())" 2>/dev/null && return
  openssl rand -hex 16 | sed 's/\(........\)\(....\)\(....\)\(....\)\(............\)/\1-\2-\3-\4-\5/'
}

mkdir -p "$OUTDIR/workers"
: > "$OUTDIR/summary.tsv"
printf "cycle\trun\tworker\tport\tcounty\tcredential\tvote_status\tvote_id\tvoted_at\tgap_s\n" >> "$OUTDIR/summary.tsv"

for w in $(seq 1 "$WORKERS"); do
  : > "$OUTDIR/workers/worker_${w}.tsv"
  : > "$OUTDIR/workers/cookies_${w}.txt"
  : > "$OUTDIR/workers/state_${w}.env"
  printf "fails_streak=0\nprev_vote_ts=0\naccepted=0\ndisabled=0\ndevice_id=\"\"\nverified_county=\"\"\n" > "$OUTDIR/workers/state_${w}.env"
done

ensure_county_verified() {
  local proxy="$1" cookie_jar="$2" county="$3" dev_id="$4" tmp_dir="$5"
  local curl_base=(
    -sS --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT"
    --proxy "$proxy" -b "$cookie_jar" -c "$cookie_jar" "${COMMON_HEADERS[@]}"
  )

  # Step 1: register device visit
  local visit_status
  visit_status=$(curl "${curl_base[@]}" -o "$tmp_dir/visit.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/pages/public/$PAGE_ID/visit" \
    -H "Content-Type: application/json" \
    -d "{\"deviceId\":\"$dev_id\"}" 2>"$tmp_dir/visit_curl.err" || echo "000")
  [[ "$visit_status" == "200" || "$visit_status" == "201" ]] || return 1

  # Step 2a-2b: solve ALTCHA via separated worker script
  local altcha_b64
  altcha_b64=$("$WORKER_SCRIPT" "$proxy" "$tmp_dir/challenge.json" 2>"$tmp_dir/solver.log") || return 1
  [ -n "$altcha_b64" ] || return 1

  # Step 2c: submit county verification
  local verify_body verify_status
  verify_body=$(jq -nc --arg c "$county" --arg a "$altcha_b64" '{countyCode:$c, altcha:$a}')
  verify_status=$(curl "${curl_base[@]}" -o "$tmp_dir/post_verify.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/public/county-verification" \
    -H "Content-Type: application/json" \
    -d "$verify_body" 2>"$tmp_dir/verify_curl.err" || echo "000")
  [[ "$verify_status" == "200" || "$verify_status" == "201" ]] || return 1
  jq -e --arg c "$county" '.countyCode == $c' "$tmp_dir/post_verify.json" >/dev/null 2>&1 || return 1

  return 0
}

run_worker_cycle() {
  local cycle="$1"
  local w="$2"
  local run_num=$(( (cycle - 1) * WORKERS + w ))

  local C_RESET="" C_GREEN="" C_RED="" C_YELLOW="" C_DIM="" C_BOLD=""
  if [ -t 2 ]; then
    C_RESET=$'\033[0m'
    C_GREEN=$'\033[32m'
    C_RED=$'\033[31m'
    C_YELLOW=$'\033[33m'
    C_DIM=$'\033[2m'
    C_BOLD=$'\033[1m'
  fi

  # Stagger worker start within the cycle to avoid a synchronized wave.
  local stagger
  stagger=$(( (w - 1) % (STAGGER_MAX_SECONDS + 1) ))
  if [ "$stagger" -gt 0 ]; then
    sleep "$stagger"
  fi

  local state_file="$OUTDIR/workers/state_${w}.env"
  local worker_log="$OUTDIR/workers/worker_${w}.tsv"
  local cookie_jar="$OUTDIR/workers/cookies_${w}.txt"
  local tmp_dir="$OUTDIR/workers/tmp_${w}"
  mkdir -p "$tmp_dir"

  local fails_streak=0 prev_vote_ts=0 accepted=0 disabled=0 device_id="" verified_county=""

  # shellcheck source=/dev/null
  source "$state_file"
  if [ "$disabled" -eq 1 ]; then
    printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} ${C_YELLOW}circuit open (skipped)${C_RESET}" >&2
    return 0
  fi

  if [ -z "$device_id" ]; then
    device_id=$(uuidgen)
  fi

  local port_count="${#TOR_PORTS[@]}"
  local county_count="${#COUNTIES[@]}"
  local base_port_idx=$(( (w - 1) % port_count ))
  local county="${COUNTIES[$(( (run_num - 1) % county_count ))]}"
  local iter_start used_port proxy verified_ok=0

  iter_start=$(date +%s)

  # Worker is pinned 1-to-1 to its own torlanes SOCKS5H port.
  used_port="${TOR_PORTS[$base_port_idx]}"
  proxy="socks5h://127.0.0.1:${used_port}"

  # Reset session state when county changes.
  if [ -n "$verified_county" ] && [ "$verified_county" != "$county" ]; then
    : > "$cookie_jar"
    device_id=$(uuidgen)
    verified_county=""
  fi

  if [ "$verified_county" = "$county" ]; then
    verified_ok=1
  else
    if ensure_county_verified "$proxy" "$cookie_jar" "$county" "$device_id" "$tmp_dir"; then
      verified_county="$county"
      verified_ok=1
    fi
  fi

  if [ "$verified_ok" -ne 1 ]; then
    fails_streak=$((fails_streak + 1))
    if [ "$fails_streak" -ge "$MAX_CONSECUTIVE_FAILS" ]; then
      disabled=1
      printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} ${C_RED}✗ captcha/verify fail — circuit open (streak:${fails_streak})${C_RESET}" >&2
    else
      printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} ${C_RED}✗ captcha/verify fail (streak:${fails_streak})${C_RESET}" >&2
    fi
    printf "fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\ndevice_id=\"%s\"\nverified_county=\"%s\"\n" \
      "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" "$device_id" "$verified_county" > "$state_file"
    return 0
  fi

  local curl_proxy=(
    -sS --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT"
    --proxy "$proxy" -b "$cookie_jar" -c "$cookie_jar" "${COMMON_HEADERS[@]}"
  )

  # Step 3: mint credential
  local cred
  cred=$(curl "${curl_proxy[@]}" -X POST "$BASE/credential" \
    -H 'Content-Type: application/json' \
    -d "{\"deviceId\":\"$device_id\"}" 2>"$tmp_dir/cred_curl.err" \
    | jq -r '.credential // empty' 2>/dev/null || true)

  if [ -z "$cred" ]; then
    fails_streak=$((fails_streak + 1))
    if [ "$fails_streak" -ge "$MAX_CONSECUTIVE_FAILS" ]; then
      disabled=1
      printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} ${C_RED}✗ mint fail — circuit open (streak:${fails_streak})${C_RESET}" >&2
    else
      printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} ${C_RED}✗ mint fail (streak:${fails_streak})${C_RESET}" >&2
    fi
    printf "fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\ndevice_id=\"%s\"\nverified_county=\"%s\"\n" \
      "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" "$device_id" "$verified_county" > "$state_file"
    return 0
  fi

  # Step 4: nominee-view
  local nv_status
  nv_status=$(curl "${curl_proxy[@]}" -o "$tmp_dir/nominee_view.json" -w '%{http_code}' \
    -X POST "$BASE/nominee-view" \
    -H 'Content-Type: application/json' \
    -d "$(jq -nc --arg c "$cred" '{credential:$c}')" 2>"$tmp_dir/nv_curl.err" || echo "000")

  if [[ "$nv_status" != "200" && "$nv_status" != "201" ]]; then
    fails_streak=$((fails_streak + 1))
    if [ "$fails_streak" -ge "$MAX_CONSECUTIVE_FAILS" ]; then
      disabled=1
    fi
    printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} ${C_RED}✗ nominee-view fail (${nv_status})${C_RESET}" >&2
    printf "fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\ndevice_id=\"%s\"\nverified_county=\"%s\"\n" \
      "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" "$device_id" "$verified_county" > "$state_file"
    return 0
  fi

  # Step 5: vote
  local idem status body now_ts gap_s vote_id voted_at
  idem=$(uuidgen)
  status=$(curl "${curl_proxy[@]}" -o "$tmp_dir/vote_body.json" -w '%{http_code}' \
    -X POST "$BASE/vote" \
    -H 'Content-Type: application/json' \
    -H "Idempotency-Key: $idem" \
    -d "{\"recipientId\":\"$RECIPIENT\",\"deviceId\":\"$cred\",\"countyCode\":\"$county\"}" 2>"$tmp_dir/vote_curl.err" || echo "000")
  body=$(cat "$tmp_dir/vote_body.json" 2>/dev/null || echo '{}')

  now_ts=$(date +%s)
  if [ "$prev_vote_ts" -eq 0 ]; then
    gap_s="-"
  else
    gap_s=$(( now_ts - prev_vote_ts ))
  fi
  prev_vote_ts=$now_ts

  if [ "$status" = "201" ]; then
    fails_streak=0
    accepted=$((accepted + 1))
    vote_id=$(jq -r '.id // "-"' <<<"$body" 2>/dev/null || echo "-")
    voted_at=$(jq -r '.votedAt // "-"' <<<"$body" 2>/dev/null || echo "-")
  else
    # Treat 409 like 429 (non-fatal, no fails_streak bump).
    if [ "$status" != "429" ] && [ "$status" != "409" ]; then
      fails_streak=$((fails_streak + 1))
      if [ "$fails_streak" -ge "$MAX_CONSECUTIVE_FAILS" ]; then
        disabled=1
      fi
    fi
    vote_id="-"
    voted_at="-"
  fi

  printf "%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
    "$cycle" "$run_num" "$w" "$used_port" "$county" "${cred:0:16}..." "$status" "$vote_id" "$voted_at" "${gap_s}" \
    >> "$worker_log"

  local badge
  if [ "$status" = "201" ]; then
    badge="${C_GREEN}${C_BOLD}✓ voted${C_RESET}"
  elif [ "$status" = "429" ]; then
    badge="${C_YELLOW}⚠ rate-limited (${status})${C_RESET}"
  elif [ "$status" = "409" ]; then
    badge="${C_YELLOW}⚠ conflict (${status})${C_RESET}"
  else
    badge="${C_RED}✗ failed (${status})${C_RESET}"
  fi

  printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} cred:${cred:0:12}… ${C_DIM}│${C_RESET} gap:${gap_s}s ${C_DIM}│${C_RESET} ${badge}" >&2

  printf "fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\ndevice_id=\"%s\"\nverified_county=\"%s\"\n" \
    "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" "$device_id" "$verified_county" > "$state_file"

  if [ "$PACE_SECONDS" -gt 0 ]; then
    local iter_elapsed sleep_for
    iter_elapsed=$(( $(date +%s) - iter_start ))
    sleep_for=$(( PACE_SECONDS - iter_elapsed ))
    if [ "$sleep_for" -gt 0 ]; then
      sleep "$sleep_for"
    fi
  fi
}

export -f run_worker_cycle ensure_county_verified uuidgen torlanes_status_short wait_for_torlanes_ready load_torlanes_ports
export N WORKERS API_ROOT PAGE_ID AWARD_ID BASE RECIPIENT OUTDIR WORKER_SCRIPT CURL_MAX_TIME PACE_SECONDS MAX_CONSECUTIVE_FAILS STAGGER_MAX_SECONDS TORLANES_START_PORT TORLANES_WAIT_SECONDS
export -a COUNTIES TOR_PORTS COMMON_HEADERS

total_cycles="$N"
total_target_runs=$(( N * WORKERS ))
start_ts=$(date +%s)

for cycle in $(seq 1 "$total_cycles"); do
  cycle_start=$(date +%s)
  printf "%s\n" $'\n\033[1;36m'"┌─ Cycle ${cycle}/${total_cycles} (${WORKERS} workers) ─────────────────────────────────────────────────────┐"$'\033[0m' >&2

  PIDS=()
  for w in $(seq 1 "$WORKERS"); do
    run_worker_cycle "$cycle" "$w" &
    PIDS+=($!)
  done

  for pid in "${PIDS[@]}"; do
    wait "$pid" || true
  done

  cycle_elapsed=$(( $(date +%s) - cycle_start ))
  printf "%s\n" $'\033[1;36m'"└─ End Cycle ${cycle}/${total_cycles} (${cycle_elapsed}s) ───────────────────────────────────────────────────────┘"$'\033[0m' >&2
done

sort -t$'\t' -k2,2n "$OUTDIR"/workers/worker_*.tsv >> "$OUTDIR/summary.tsv"

elapsed=$(( $(date +%s) - start_ts ))
total_logged=$(awk 'END { print NR - 1 }' "$OUTDIR/summary.tsv")
accepted=$(awk -F'\t' '$7 == "201" { c++ } END { print c+0 }' "$OUTDIR/summary.tsv")

echo
echo "=== DONE: $accepted accepted ($total_logged completed runs across $total_cycles cycles / $total_target_runs target runs) in ${elapsed}s ==="
echo "summary: $OUTDIR/summary.tsv"