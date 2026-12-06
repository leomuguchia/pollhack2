#!/usr/bin/env bash
# vote.sh — parallel orchestrator. Gateway mode with unique IP per vote.
# swork.sh does the actual flow; this file spawns, monitors, and renders.
#
# Lane model:
#   GATEWAY_ADDR  = socks5h://127.0.0.1:9000 (torlanes rotating gateway)
#   Spread Mode:  No usernames are passed. Torlanes ensures concurrent requests
#                 have unique IPs and unique /24 subnets.
#   WORKERS      = auto-detected from torlanes pool size (override with WORKERS=N)
#   N (cycles)   = rounds

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/ui.sh"
source "$SCRIPT_DIR/lib/ui-block.sh"

# ============================================================================
# TUNABLES
# ============================================================================
N="${N:-1}"                              # number of cycles
WORKERS="${WORKERS:-}"                   # empty = auto-detect from torlanes
OUTDIR="${OUTDIR:-votes}"
SWORK="${SWORK:-$SCRIPT_DIR/swork.sh}"

PACE_SECONDS="${PACE_SECONDS:-10}"       # inter-cycle pause
STAGGER_MAX_SECONDS="${STAGGER_MAX_SECONDS:-3}"
WORKER_HARD_CAP="${WORKER_HARD_CAP:-180}"
POLL_INTERVAL="${POLL_INTERVAL:-0.3}"
STEP_DELAY="${STEP_DELAY:-5}"            # seconds between steps in swork

GATEWAY_ADDR="${GATEWAY_ADDR:-127.0.0.1:9000}"

COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" \
          "031" "033" "035" "037" "039" "041" "043" "045" "047")

STEP_ORDER=(challenge solve cred nominee verify vote)
# ============================================================================

[ -x "$SWORK" ] || { echo "swork.sh not executable: $SWORK" >&2; exit 1; }
mkdir -p "$OUTDIR/workers"

# ---------- gateway health check ----------
echo ">>> checking gateway at socks5h://${GATEWAY_ADDR} ..." >&2
if ! curl -sS --max-time 10 --connect-timeout 5 --proxy "socks5h://${GATEWAY_ADDR}" \
    "https://api.ipify.org" >/dev/null 2>&1; then
  echo "ERROR: gateway not reachable at socks5h://${GATEWAY_ADDR}" >&2
  echo "  run: sudo torlanes gateway on" >&2
  echo "  verify: sudo torlanes gateway status" >&2
  exit 1
fi
echo ">>> gateway OK" >&2

# ---------- detect torlanes capacity ----------
TL_ACTIVE=0
TL_LINE=$(sudo -n torlanes status -s 2>/dev/null || torlanes status -s 2>/dev/null || true)
if [[ "$TL_LINE" =~ ([0-9]+)/([0-9]+) ]]; then
  TL_ACTIVE="${BASH_REMATCH[1]}"
fi

if [ -z "${WORKERS:-}" ]; then
  if [ "$TL_ACTIVE" -gt 0 ]; then
    WORKERS="$TL_ACTIVE"
    echo ">>> torlanes: ${TL_ACTIVE} active instances → WORKERS=${WORKERS}" >&2
  else
    WORKERS=10
    echo ">>> WORKERS not detected from torlanes, defaulting to ${WORKERS}" >&2
  fi
else
  echo ">>> WORKERS=${WORKERS} (explicit)" >&2
  if [ "$TL_ACTIVE" -gt 0 ] && [ "$WORKERS" -gt "$TL_ACTIVE" ]; then
    echo ">>> WARNING: WORKERS=${WORKERS} exceeds torlanes capacity (${TL_ACTIVE}). Clamping to ${TL_ACTIVE}." >&2
    WORKERS="$TL_ACTIVE"
  fi
fi

# ---------- state helpers ----------
state_init() {
  local out="" s
  for s in "${STEP_ORDER[@]}"; do out+="$s:pending "; done
  printf "%s" "${out% }"
}
state_all_done() {
  local out="" s
  for s in "${STEP_ORDER[@]}"; do out+="$s:done "; done
  printf "%s" "${out% }"
}

# ---------- parsing ----------
set_step_state() {
  sed -E "s/${2}:[a-z]+/${2}:${3}/" <<<"$1"
}
parse_last_event() {
  [ -s "$1" ] || return 1
  tail -1 "$1" 2>/dev/null | jq -r '(.step // "") + " " + (.state // "")' 2>/dev/null
}
parse_result() {
  [ -s "$1" ] || { echo "000 unknown"; return; }
  local st rs
  st=$(grep -oE 'STATUS=[0-9A-Z_]+' "$1" | head -1 | cut -d= -f2 || true)
  rs=$(grep -oE 'REASON=[^ ]*' "$1" | head -1 | cut -d= -f2 || true)
  echo "${st:-000} ${rs:-unknown}"
}

# ---------- exit IP log (shared across all workers) ----------
EXIT_IP_LOG="$OUTDIR/exit_ips.jsonl"
: > "$EXIT_IP_LOG"

# ============================================================================
# CYCLE LOOP
# ============================================================================
for cycle in $(seq 1 "$N"); do
  echo ">>> cycle ${cycle}/${N}: ${WORKERS} workers, ALL IN PARALLEL, gateway ${GATEWAY_ADDR}" >&2
  c_start=$(date +%s%3N)

  declare -A ROW_STATE=() ROW_START=() ROW_COUNTY=() ROW_PROXY=() PID_OF=() RESULT_OF=()

  for w in $(seq 1 "$WORKERS"); do
    ROW_STATE[$w]=$(state_init)
    ROW_START[$w]=$(date +%s%3N)
    county_idx=$(( (cycle - 1) * WORKERS + w - 1 ))
    ROW_COUNTY[$w]="${COUNTIES[$(( county_idx % ${#COUNTIES[@]} ))]}"
    
    # NO USERNAME. Spread Mode handles unique IPs and subnets.
    ROW_PROXY[$w]="socks5h://${GATEWAY_ADDR}"
    RESULT_OF[$w]=""
  done

  # Spawn all workers at once (No Semaphore)
  for w in $(seq 1 "$WORKERS"); do
    tmp="$OUTDIR/workers/tmp_${w}"
    prog="$OUTDIR/workers/prog_${w}.jsonl"
    result="$OUTDIR/workers/result_${w}.txt"
    mkdir -p "$tmp"
    : > "$prog"; : > "$result"

    stagger=$(( (w - 1) % (STAGGER_MAX_SECONDS + 1) ))
    proxy="${ROW_PROXY[$w]}"

    (
      # Stagger is optional, but keeping it prevents literally all sockets opening on the exact same millisecond
      [ "$stagger" -gt 0 ] && sleep "$stagger"
      timeout --signal=TERM --kill-after=15 "$WORKER_HARD_CAP" \
        env STEP_DELAY="$STEP_DELAY" \
        "$SWORK" \
          --proxy "${proxy}" \
          --county "${ROW_COUNTY[$w]}" \
          --outdir "$tmp" \
          --worker-id "$w" \
          --progress-file "$prog" \
          --exit-ip-log "$EXIT_IP_LOG" \
        2>"$tmp/stderr.log" \
        >"$result" || true
    ) &
    PID_OF[$w]=$!
  done

  # ---------- live render ----------
  DRAWN_FIRST=0; DRAWN_LINES=0
  while : ; do
    all_done=1; ROWS=()
    for w in $(seq 1 "$WORKERS"); do
      pid="${PID_OF[$w]:-}"
      pf="$OUTDIR/workers/prog_${w}.jsonl"
      ev=$(parse_last_event "$pf" 2>/dev/null || true)
      if [ -n "$ev" ]; then
        step="${ev% *}"; state="${ev#* }"
        case "$state" in
          run|done|fail|ratelimited)
            ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" "$step" "$state") ;;
        esac
      fi

      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
        PID_OF[$w]=""
        read -r fstatus freason < <(parse_result "$OUTDIR/workers/result_${w}.txt")
        if [ "$fstatus" = "201" ]; then
          RESULT_OF[$w]="✓"; ROW_STATE[$w]=$(state_all_done)
        elif [ "$freason" = "rate_limited" ]; then
          RESULT_OF[$w]="⏳ 429"
          ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" vote ratelimited)
        else
          RESULT_OF[$w]="✗ ${fstatus}"
          case "$freason" in
            challenge_fail) ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" challenge fail) ;;
            solver_fail)    ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" solve fail) ;;
            credential_fail)ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" cred fail) ;;
            nv_fail)        ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" nominee fail) ;;
            verify_fail)    ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" verify fail) ;;
            vote_fail)      ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" vote fail) ;;
            *)              ROW_STATE[$w]=$(state_init) ;;
          esac
        fi
      fi

      el=$(( ($(date +%s%3N) - ${ROW_START[$w]}) / 100 ))
      el_s=$(printf "%d.%d" $((el / 10)) $((el % 10)))
      ROWS+=("$(row_render "$w" "${ROW_COUNTY[$w]}" "${ROW_STATE[$w]}" "$el_s" "${RESULT_OF[$w]:-}")")
      [ -n "${PID_OF[$w]:-}" ] && all_done=0
    done

    draw_block "cycle ${cycle}/${N}" "workers ${WORKERS}  gateway ${GATEWAY_ADDR}" ROWS
    [ "$all_done" -eq 1 ] && break
    sleep "$POLL_INTERVAL"
  done

  # ---------- finalize ----------
  c_end=$(date +%s%3N)
  c_elapsed=$(( (c_end - c_start) / 1000 ))
  ok_count=0; rl_count=0; fail_count=0
  for w in $(seq 1 "$WORKERS"); do
    case "${RESULT_OF[$w]}" in
      "✓")      ok_count=$((ok_count + 1)) ;;
      "⏳ 429") rl_count=$((rl_count + 1)) ;;
      *)        fail_count=$((fail_count + 1)) ;;
    esac
  done

  if [ "$WORKERS" -gt 0 ]; then
    success_pct=$(( ok_count * 100 / WORKERS ))
  else
    success_pct=0
  fi

  echo "" >&2
  printf "  ${GRN}${BLD}✓ %d/%d (%d%%)${RST}  ${YEL}${BLD}⏳ %d${RST}  ${RED}${BLD}✗ %d${RST}  ${DIM}%ss${RST}\n" \
    "$ok_count" "$WORKERS" "$success_pct" "$rl_count" "$fail_count" "$c_elapsed" >&2

  printf "cycle\t%s\telapsed_s\t%s\tvoted\t%s\tratelimited\t%s\tfailed\t%s\tsuccess_pct\t%s\tworkers\t%s\n" \
    "$cycle" "$c_elapsed" "$ok_count" "$rl_count" "$fail_count" "$success_pct" "$WORKERS" >> "$OUTDIR/cycles.tsv"

  [ "$cycle" -lt "$N" ] && [ "$PACE_SECONDS" -gt 0 ] && sleep "$PACE_SECONDS"
  unset ROW_STATE ROW_START ROW_COUNTY ROW_PROXY PID_OF RESULT_OF
done

# ============================================================================
# DONE + summary + exit IP report
# ============================================================================
echo ""
echo "=== all cycles complete ==="
[ -f "$OUTDIR/cycles.tsv" ] && column -t -s $'\t' "$OUTDIR/cycles.tsv"

echo ""
echo "=== overall success rate ==="
if [ -f "$OUTDIR/cycles.tsv" ]; then
  awk -F'\t' '
    NR > 1 {
      ok    += $5
      total += $9
    }
    END {
      if (total > 0) {
        pct = ok * 100 / total
        printf "  %d votes / %d attempts = %.1f%% success rate\n", ok, total, pct
      } else {
        print "  no attempts recorded"
      }
    }
  ' "$OUTDIR/cycles.tsv"
fi

echo ""
echo "=== exit IP collision check ==="
if [ -f "$EXIT_IP_LOG" ] && [ -s "$EXIT_IP_LOG" ]; then
  total_ips=$(wc -l < "$EXIT_IP_LOG")
  unique_ips=$(jq -r '.exit_ip' "$EXIT_IP_LOG" | sort -u | wc -l)
  echo "  total workers: $total_ips"
  echo "  unique IPs:    $unique_ips"
  if [ "$unique_ips" -lt "$total_ips" ]; then
    echo "  collisions:"
    jq -r '.exit_ip' "$EXIT_IP_LOG" | sort | uniq -c | sort -rn | awk '$1 > 1 {printf "    %3d x  %s\n", $1, $2}'
  else
    echo "  no collisions"
  fi
  echo ""
  echo "  exit IPs:"
  jq -r '"\(.worker)\t\(.exit_ip)"' "$EXIT_IP_LOG" | sort -t$'\t' -k1 -n | awk '{printf "    w%-3s  %s\n", $1, $2}'
else
  echo "  (no exit IPs logged)"
fi