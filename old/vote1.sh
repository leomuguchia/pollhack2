#!/usr/bin/env bash
set -euo pipefail

# ================== CONFIG ==================
N=1
BASE="https://psara.awardpath.io/api/awards/public/730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" "031" "033" "035" "037" "039" "041" "043" "045" "047")
OUTDIR="votes"
CURL_MAX_TIME=120
CURL_CONNECT_TIMEOUT=10
PACE_SECONDS=8
# ============================================

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
COMMON_HEADERS=(
  -H "Accept: application/json, text/plain, */*"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/"
  -H "User-Agent: $UA"
)
CURL_OPTS=(--max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT")

uuidgen() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null && return
  command -v powershell >/dev/null 2>&1 && \
    powershell -NoProfile -Command "[guid]::NewGuid().ToString()" 2>/dev/null | tr -d '\r' && return
  command -v python3 >/dev/null 2>&1 && \
    python3 -c "import uuid; print(uuid.uuid4())" 2>/dev/null && return
  openssl rand -hex 16 | sed 's/\(........\)\(....\)\(....\)\(....\)\(............\)/\1-\2-\3-\4-\5/'
}

mkdir -p "$OUTDIR"
: > "$OUTDIR/summary.tsv"
printf "run\tcounty\tcredential\tvote_status\tvote_id\tvoted_at\tgap_s\n" >> "$OUTDIR/summary.tsv"

mint_credential() {
  local uuid
  uuid=$(uuidgen)
  curl -sS "${CURL_OPTS[@]}" -X POST "$BASE/credential" \
    "${COMMON_HEADERS[@]}" \
    -H 'Content-Type: application/json' \
    -d "{\"deviceId\":\"$uuid\"}" 2>/dev/null \
    | jq -r '.credential // empty' 2>/dev/null || true
}

cast_vote() {
  local cred="$1" county="$2" idem out
  idem=$(uuidgen)
  out="$OUTDIR/vote_body.tmp"
  curl -sS "${CURL_OPTS[@]}" -o "$out" -w '%{http_code}' -X POST "$BASE/vote" \
    "${COMMON_HEADERS[@]}" \
    -H 'Content-Type: application/json' \
    -H "Idempotency-Key: $idem" \
    -d "{\"recipientId\":\"$RECIPIENT\",\"deviceId\":\"$cred\",\"countyCode\":\"$county\"}" 2>/dev/null \
    || echo "000"
}

accepted=0
fails_streak=0
start_ts=$(date +%s)
prev_vote_ts=0

for i in $(seq 1 "$N"); do
  county="${COUNTIES[$(( (i-1) % ${#COUNTIES[@]} ))]}"
  iter_start=$(date +%s)

  cred=$(mint_credential || true)
  if [ -z "$cred" ]; then
    fails_streak=$((fails_streak + 1))
    echo "[$i] credential mint failed (streak: $fails_streak)" >&2
    if [ "$fails_streak" -ge 3 ]; then
      echo "" >&2
      echo "=== CIRCUIT BREAKER: 3 consecutive mint failures ===" >&2
      echo "=== tarpit engaged. wait 15-30 min or change IP. ===" >&2
      echo "=== votes accepted so far: $accepted ===" >&2
      break
    fi
    continue
  fi
  fails_streak=0

  status=$(cast_vote "$cred" "$county")
  body=$(cat "$OUTDIR/vote_body.tmp" 2>/dev/null || echo '{}')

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

  printf "%d\t%s\t%s\t%s\t%s\t%s\t%s\n" \
    "$i" "$county" "${cred:0:16}..." "$status" "$vote_id" "$voted_at" "${gap_s}" \
    | tee -a "$OUTDIR/summary.tsv"

  if [ $((i % 10)) -eq 0 ] || [ "$i" -eq "$N" ]; then
    elapsed=$(( $(date +%s) - start_ts ))
    echo "  progress: $i/$N  accepted=$accepted  ${elapsed}s" >&2
  fi

  if [ "$PACE_SECONDS" -gt 0 ]; then
    iter_elapsed=$(( $(date +%s) - iter_start ))
    sleep_for=$(( PACE_SECONDS - iter_elapsed ))
    if [ "$sleep_for" -gt 0 ]; then
      sleep "$sleep_for"
    fi
  fi
done

elapsed=$(( $(date +%s) - start_ts ))
echo >&2
echo "=== DONE: $accepted/$N accepted in ${elapsed}s ===" >&2
echo "summary: $OUTDIR/summary.tsv" >&2
