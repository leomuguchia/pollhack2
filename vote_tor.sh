#!/usr/bin/env bash
# vote.sh — unique sticky Tor exit per worker via torlanes gateway.
# Each worker gets a unique sticky SOCKS username -> unique exit IP for the
# duration of the swork.sh invocation. Spread mode (gateway spread on) ensures
# concurrent workers never share an exit IP or /24.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/ui.sh"
source "$SCRIPT_DIR/lib/ui-block.sh"

# ---------------- tunables ----------------
N="${N:-2}"
WORKERS="${WORKERS:-10}"
OUTDIR="${OUTDIR:-votes}"
SWORK="${SWORK:-$SCRIPT_DIR/swork.sh}"
PACE_SECONDS="${PACE_SECONDS:-10}"
STAGGER_MAX_SECONDS="${STAGGER_MAX_SECONDS:-1}"
WORKER_HARD_CAP="${WORKER_HARD_CAP:-300}"
POLL_INTERVAL="${POLL_INTERVAL:-0.3}"
STEP_DELAY="${STEP_DELAY:-1}"
ORIGIN_IP="${ORIGIN_IP:-66.96.83.3}"

# torlanes gateway
GW_HOST="${GW_HOST:-127.0.0.1}"
GW_PORT="${GW_PORT:-9000}"
GW_PASSWORD="${GW_PASSWORD:-x}"          # any non-empty value; torlanes ignores it
GW_SPREAD="${GW_SPREAD:-1}"              # require spread mode; abort if not usable
GW_NEIGHBORS="${GW_NEIGHBORS:-0}"        # 1 -> pass 'neighbors' password, allow /24 sharing

COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" \
          "031" "033" "035" "037" "039" "041" "043" "045" "047")

# ---------------- pre-flight ----------------
[ -x "$SWORK" ] || { echo "swork.sh not executable: $SWORK" >&2; exit 1; }
mkdir -p "$OUTDIR/workers"

# Check the gateway is up
if ! curl -sS --max-time 5 --socks5-hostname "$GW_HOST:$GW_PORT" https://api.ipify.org >/dev/null 2>&1; then
  echo "ERROR: torlanes gateway not reachable at $GW_HOST:$GW_PORT" >&2
  echo "       run: sudo torlanes gateway on" >&2
  exit 1
fi

# Check spread mode is on if required, and get the usable concurrency ceiling
if [ "$GW_SPREAD" = "1" ]; then
  USABLE_LINE=$(torlanes gateway spread usable 2>/dev/null || echo "")
  if ! echo "$USABLE_LINE" | grep -q 'spread='; then
    echo "ERROR: spread mode is off. Run: sudo torlanes gateway spread on" >&2
    exit 1
  fi
  USABLE=$(echo "$USABLE_LINE" | sed -n 's/.*spread=\([0-9]\+\).*/\1/p')
  echo ">>> torlanes spread=on usable=$USABLE (workers=$WORKERS)"
  if [ -n "$USABLE" ] && [ "$WORKERS" -gt "$USABLE" ]; then
    echo "WARNING: WORKERS=$WORKERS exceeds usable=$USABLE. Some workers will" >&2
    echo "         block for GW_WAIT=10s then fail with SOCKS reply 2." >&2
    echo "         Lower WORKERS or raise torlanes pool size (sudo torlanes up N)." >&2
  fi
else
  echo ">>> torlanes spread=off (GW_SPREAD=0)"
fi

# ---------------- helpers ----------------
parse_result() {
  [ -s "$1" ] || { echo "000 unknown"; return; }
  local st rs
  st=$(grep -oE 'STATUS=[0-9A-Z_]+' "$1" | head -1 | cut -d= -f2 || true)
  rs=$(grep -oE 'REASON=[^ ]*' "$1" | head -1 | cut -d= -f2 || true)
  echo "${st:-000} ${rs:-unknown}"
}

# Worker IP field for the UI. Reads ip_trace.log (page + vote_pre + vote).
declare -A IP_CACHE=()
worker_ip_field() {
  local w="$1" cycle="$2"
  if [ -n "${IP_CACHE[$w]:-}" ]; then printf '%s' "${IP_CACHE[$w]}"; return; fi
  local log="$OUTDIR/workers/cycle_${cycle}/tmp_${w}/ip_trace.log"
  [ -s "$log" ] || { printf '%s' ""; return; }
  local page_ip vote_pre_ip
  page_ip=$(awk -F'"' '/"step":"page"/{ip=$8} END{print ip}' "$log" 2>/dev/null || true)
  vote_pre_ip=$(awk -F'"' '/"step":"vote_pre"/{ip=$8} END{print ip}' "$log" 2>/dev/null || true)
  local field=""
  if [ -n "$page_ip" ] && [ -n "$vote_pre_ip" ]; then
    if [ "$page_ip" = "$vote_pre_ip" ]; then field="$page_ip"; else field="${page_ip}>${vote_pre_ip}"; fi
    IP_CACHE[$w]="$field"
  elif [ -n "$vote_pre_ip" ]; then
    field="$vote_pre_ip"; IP_CACHE[$w]="$field"
  elif [ -n "$page_ip" ]; then
    field="$page_ip"
  fi
  [ -z "$field" ] && printf 'unknown' || printf '%s' "$field"
}

# ---------------- session id + proxy URL ----------------
# torlanes sticky sessions: the SOCKS *username* is the session key. Same
# username -> same circuit -> same exit IP until Tor retires the circuit
# (~10 min) or the pool changes size. We need uniqueness per (cycle, worker)
# and stability across the 5 calls of one swork.sh invocation.
#
# Format: tl<cycle>w<worker>-<counter>   (no dots, no special chars)
SESSION_COUNTER=0
gen_session_user() {
  SESSION_COUNTER=$((SESSION_COUNTER + 1))
  printf "tl%02dw%02d-%04d" "$1" "$2" "$SESSION_COUNTER"
}

# Build the SOCKS URL for torlanes. socks5h so DNS goes through Tor too.
# Password is 'neighbors' only if GW_NEIGHBORS=1; otherwise 'x'.
build_proxy_url() {
  local user="$1" pass="$GW_PASSWORD"
  [ "$GW_NEIGHBORS" = "1" ] && pass="neighbors"
  printf "socks5h://%s:%s@%s:%s" "$user" "$pass" "$GW_HOST" "$GW_PORT"
}

# ---------------- block state ----------------
declare -A ROW_STATE=() ROW_START=() ROW_COUNTY=() ROW_PROXY=() ROW_SESSION=() PID_OF=() RESULT_OF=()

state_set() {
  local w="$1" step="$2" st="$3"
  local cur="${ROW_STATE[$w]:-}"
  if [[ "$cur" == *"$step:"* ]]; then
    ROW_STATE[$w]=$(sed -E "s/${step}:[a-z]+/${step}:${st}/" <<<"$cur")
  else
    ROW_STATE[$w]="${cur:+$cur }${step}:${st}"
  fi
}

# ---------------- main ----------------
for cycle in $(seq 1 "$N"); do
  echo "" >&2
  echo ">>> cycle ${cycle}/${N}: ${WORKERS} workers, unique sticky Tor exit each" >&2
  c_start=$(date +%s%3N)

  unset IP_CACHE
  declare -A IP_CACHE=()

  # Per-cycle dirs so cycle 1's artifacts survive into cycle 2's run
  mkdir -p "$OUTDIR/workers/cycle_${cycle}"

  for w in $(seq 1 "$WORKERS"); do
    ROW_STATE[$w]=""
    ROW_START[$w]=$(date +%s%3N)
    county_idx=$(( (cycle - 1) * WORKERS + w - 1 ))
    ROW_COUNTY[$w]="${COUNTIES[$(( county_idx % ${#COUNTIES[@]} ))]}"
    ROW_SESSION[$w]=$(gen_session_user "$cycle" "$w")
    ROW_PROXY[$w]=$(build_proxy_url "${ROW_SESSION[$w]}")
    RESULT_OF[$w]=""
    PID_OF[$w]=""
    echo "cycle=${cycle} worker=${w} session=${ROW_SESSION[$w]} county=${ROW_COUNTY[$w]}" >> "$OUTDIR/sessions.log"
  done

  for w in $(seq 1 "$WORKERS"); do
    tmp="$OUTDIR/workers/cycle_${cycle}/tmp_${w}"
    prog="$OUTDIR/workers/cycle_${cycle}/prog_${w}.jsonl"
    result="$OUTDIR/workers/cycle_${cycle}/result_${w}.txt"
    mkdir -p "$tmp"; : > "$prog"; : > "$result"
    stagger=$(( (w - 1) % (STAGGER_MAX_SECONDS + 1) ))
    proxy="${ROW_PROXY[$w]}"
    (
      [ "$stagger" -gt 0 ] && sleep "$stagger"
      # No || true: let timeout's rc (124) propagate so we distinguish
      # hard-cap kill from normal failure.
      timeout --signal=TERM --kill-after=10 "$WORKER_HARD_CAP" \
        env STEP_DELAY="$STEP_DELAY" ORIGIN_IP="$ORIGIN_IP" \
        "$SWORK" --proxy "${proxy}" --county "${ROW_COUNTY[$w]}" \
          --outdir "$tmp" --worker-id "$w" --progress-file "$prog" \
        2>"$tmp/stderr.log" >"$result"
    ) &
    PID_OF[$w]=$!
  done

  while : ; do
    all_done=1; ROWS=()
    for w in $(seq 1 "$WORKERS"); do
      pid="${PID_OF[$w]:-}"
      pf="$OUTDIR/workers/cycle_${cycle}/prog_${w}.jsonl"
      if [ -s "$pf" ]; then
        while IFS= read -r ev; do
          step=$(jq -r '.step // ""' <<<"$ev" 2>/dev/null || true)
          st=$(jq -r '.state // ""' <<<"$ev" 2>/dev/null || true)
          [ -n "$step" ] && [ -n "$st" ] && state_set "$w" "$step" "$st"
        done < "$pf"
      fi
      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        if wait "$pid"; then WRC=0; else WRC=$?; fi
        PID_OF[$w]=""
        read -r fstatus freason < <(parse_result "$OUTDIR/workers/cycle_${cycle}/result_${w}.txt")
        if [ "$WRC" = "124" ]; then
          RESULT_OF[$w]="⏱ timeout"
        elif [ "$fstatus" = "201" ]; then
          RESULT_OF[$w]="✓"
        elif [ "$freason" = "proxy_rotated" ] || [ "$WRC" = "4" ]; then
          RESULT_OF[$w]="↻ rotated"
        elif [ "$freason" = "rate_limited" ]; then
          RESULT_OF[$w]="⏳ 429"
        elif [ "$fstatus" = "409" ]; then
          RESULT_OF[$w]="⚠ 409"
        else
          RESULT_OF[$w]="✗ ${fstatus:-000}"
        fi
      fi
      el=$(( ($(date +%s%3N) - ${ROW_START[$w]}) / 100 ))
      el_s=$(printf "%d.%d" $((el / 10)) $((el % 10)))
      ip_field=$(worker_ip_field "$w" "$cycle")
      ROWS+=("$(row_render "$w" "${ROW_COUNTY[$w]}" "${ROW_STATE[$w]}" "$el_s" "${RESULT_OF[$w]:-}" "$ip_field")")
      [ -n "${PID_OF[$w]:-}" ] && all_done=0
    done
    draw_block "cycle ${cycle}/${N}" "workers ${WORKERS}  torlanes ${GW_HOST}:${GW_PORT}  spread=${GW_SPREAD}" ROWS
    [ "$all_done" -eq 1 ] && break
    sleep "$POLL_INTERVAL"
  done

  c_end=$(date +%s%3N); c_elapsed=$(( (c_end - c_start) / 1000 ))
  ok_count=0; rl_count=0; c409=0; rot_count=0; to_count=0; fail_count=0
  for w in $(seq 1 "$WORKERS"); do
    case "${RESULT_OF[$w]}" in
      "✓")         ok_count=$((ok_count + 1)) ;;
      "⏳ 429")    rl_count=$((rl_count + 1)) ;;
      "⚠ 409")     c409=$((c409 + 1)) ;;
      "↻ rotated") rot_count=$((rot_count + 1)) ;;
      "⏱ timeout") to_count=$((to_count + 1)) ;;
      *)           fail_count=$((fail_count + 1)) ;;
    esac
  done
  success_pct=$(( WORKERS > 0 ? ok_count * 100 / WORKERS : 0 ))
  printf "  ${GRN}${BLD}✓ %d/%d (%d%%)${RST}  ${YEL}${BLD}⏳ %d${RST}  ${MAG}${BLD}↻ %d${RST}  ${CYN}${BLD}⚠ %d${RST}  ${YEL}${BLD}⏱ %d${RST}  ${RED}${BLD}✗ %d${RST}  ${DIM}%ss${RST}\n" \
    "$ok_count" "$WORKERS" "$success_pct" "$rl_count" "$rot_count" "$c409" "$to_count" "$fail_count" "$c_elapsed" >&2
  printf "cycle\t%s\telapsed_s\t%s\tvoted\t%s\tratelimited\t%s\trotated\t%s\tconflict\t%s\ttimeout\t%s\tfailed\t%s\tsuccess_pct\t%s\tworkers\t%s\n" \
    "$cycle" "$c_elapsed" "$ok_count" "$rl_count" "$rot_count" "$c409" "$to_count" "$fail_count" "$success_pct" "$WORKERS" >> "$OUTDIR/cycles.tsv"

  [ "$cycle" -lt "$N" ] && [ "$PACE_SECONDS" -gt 0 ] && sleep "$PACE_SECONDS"
  unset ROW_STATE ROW_START ROW_COUNTY ROW_PROXY ROW_SESSION PID_OF RESULT_OF
done

echo ""; echo "=== cycles ==="; [ -f "$OUTDIR/cycles.tsv" ] && column -t -s $'\t' "$OUTDIR/cycles.tsv"