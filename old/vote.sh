#!/usr/bin/env bash
set -euo pipefail

# ================== CONFIG ==================
N=2000
WORKERS=100
BASE="https://psara.awardpath.io/api/awards/public/730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" "031" "033" "035" "037" "039" "041" "043" "045" "047")
OUTDIR="votes"
CURL_MAX_TIME=120
CURL_CONNECT_TIMEOUT=10
PACE_SECONDS=8
MAX_CONSECUTIVE_FAILS=3
TOR_PORTS=($(seq 9050 9109))
# ============================================

(( N >= 1 ))
(( WORKERS >= 1 ))
(( ${#TOR_PORTS[@]} >= 50 ))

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

mint_credential_with_proxy() {
  local proxy="$1" uuid
  uuid=$(uuidgen)
  curl -sS --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" \
    --proxy "$proxy" \
    -X POST "$BASE/credential" \
    "${COMMON_HEADERS[@]}" \
    -H 'Content-Type: application/json' \
    -d "{\"deviceId\":\"$uuid\"}" 2>/dev/null \
    | jq -r '.credential // empty' 2>/dev/null || true
}

cast_vote_with_proxy() {
  local proxy="$1" cred="$2" county="$3" out_file="$4" idem
  idem=$(uuidgen)
  curl -sS --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" \
    --proxy "$proxy" \
    -o "$out_file" -w '%{http_code}' -X POST "$BASE/vote" \
    "${COMMON_HEADERS[@]}" \
    -H 'Content-Type: application/json' \
    -H "Idempotency-Key: $idem" \
    -d "{\"recipientId\":\"$RECIPIENT\",\"deviceId\":\"$cred\",\"countyCode\":\"$county\"}" 2>/dev/null \
    || echo "000"
}

for w in $(seq 1 "$WORKERS"); do
  : > "$OUTDIR/workers/worker_${w}.tsv"
  : > "$OUTDIR/workers/state_${w}.env"
  printf "fails_streak=0\nprev_vote_ts=0\naccepted=0\ndisabled=0\n" > "$OUTDIR/workers/state_${w}.env"
done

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

  local state_file="$OUTDIR/workers/state_${w}.env"
  local worker_log="$OUTDIR/workers/worker_${w}.tsv"
  local tmp_body="$OUTDIR/workers/body_${w}.tmp"
  local fails_streak=0 prev_vote_ts=0 accepted=0 disabled=0

  # shellcheck source=/dev/null
  source "$state_file"
  if [ "$disabled" -eq 1 ]; then
    printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} ${C_YELLOW}circuit open (skipped)${C_RESET}" >&2
    return 0
  fi

  local port_count="${#TOR_PORTS[@]}"
  local county_count="${#COUNTIES[@]}"
  local base_port_idx=$(( (w - 1) % port_count ))
  local county="${COUNTIES[$(( (run_num - 1) % county_count ))]}"
  local iter_start cred used_port alt_idx proxy status body now_ts gap_s vote_id voted_at

  iter_start=$(date +%s)
  cred=""
  used_port="${TOR_PORTS[$base_port_idx]}"

  for attempt in 0 1 2; do
    alt_idx=$(( (base_port_idx + attempt) % port_count ))
    used_port="${TOR_PORTS[$alt_idx]}"
    proxy="socks5h://127.0.0.1:${used_port}"
    cred=$(mint_credential_with_proxy "$proxy" || true)
    if [ -n "$cred" ]; then
      break
    fi
  done

  if [ -z "$cred" ]; then
    fails_streak=$((fails_streak + 1))
    if [ "$fails_streak" -ge "$MAX_CONSECUTIVE_FAILS" ]; then
      disabled=1
      printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} ${C_RED}✗ mint fail — circuit open (streak:${fails_streak})${C_RESET}" >&2
    else
      printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} ${C_RED}✗ mint fail (streak:${fails_streak})${C_RESET}" >&2
    fi
    printf "fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\n" \
      "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" > "$state_file"
    rm -f "$tmp_body"
    return 0
  fi

  fails_streak=0
  status=$(cast_vote_with_proxy "$proxy" "$cred" "$county" "$tmp_body")
  body=$(cat "$tmp_body" 2>/dev/null || echo '{}')

  now_ts=$(date +%s)
  if [ "$prev_vote_ts" -eq 0 ]; then
    gap_s="-"
  else
    gap_s=$(( now_ts - prev_vote_ts ))
  fi
  prev_vote_ts=$now_ts

  if [ "$status" = "201" ]; then
    accepted=$((accepted + 1))
    vote_id=$(jq -r '.id // "-"' <<<"$body" 2>/dev/null || echo "-")
    voted_at=$(jq -r '.votedAt // "-"' <<<"$body" 2>/dev/null || echo "-")
  else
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
  else
    badge="${C_RED}✗ failed (${status})${C_RESET}"
  fi

  printf "%s\n" "  ${C_DIM}│${C_RESET} worker:${w} ${C_DIM}│${C_RESET} port:${used_port} ${C_DIM}│${C_RESET} run:${run_num} ${C_DIM}│${C_RESET} county:${county} ${C_DIM}│${C_RESET} cred:${cred:0:12}… ${C_DIM}│${C_RESET} gap:${gap_s}s ${C_DIM}│${C_RESET} ${badge}" >&2

  printf "fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\n" \
    "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" > "$state_file"

  if [ "$PACE_SECONDS" -gt 0 ]; then
    local iter_elapsed sleep_for
    iter_elapsed=$(( $(date +%s) - iter_start ))
    sleep_for=$(( PACE_SECONDS - iter_elapsed ))
    if [ "$sleep_for" -gt 0 ]; then
      sleep "$sleep_for"
    fi
  fi

  rm -f "$tmp_body"
}

export -f run_worker_cycle mint_credential_with_proxy cast_vote_with_proxy uuidgen
export N WORKERS BASE RECIPIENT OUTDIR CURL_MAX_TIME CURL_CONNECT_TIMEOUT PACE_SECONDS MAX_CONSECUTIVE_FAILS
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