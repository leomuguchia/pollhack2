#!/usr/bin/env bash
# vote.sh — parallel orchestrator with Tor per-worker. One live block per cycle.
# swork.sh does the actual flow; this file spawns, monitors, and renders.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/ui.sh"
source "$SCRIPT_DIR/lib/ui-block.sh"

# ============================================================================
# TUNABLES
# ============================================================================
N="${N:-2000}"                              # number of cycles
WORKERS="${WORKERS:-}"                   # empty = one per torlanes port
MAX_PARALLEL="${MAX_PARALLEL:-15}"        # concurrency cap
OUTDIR="${OUTDIR:-votes}"
SWORK="${SWORK:-$SCRIPT_DIR/swork.sh}"

PACE_SECONDS="${PACE_SECONDS:-10}"       # inter-cycle pause
STAGGER_MAX_SECONDS="${STAGGER_MAX_SECONDS:-3}"
WORKER_HARD_CAP="${WORKER_HARD_CAP:-100}"
POLL_INTERVAL="${POLL_INTERVAL:-0.3}"

TORLANES_START_PORT="${TORLANES_START_PORT:-${START_PORT:-9050}}"
TORLANES_WAIT_SECONDS="${TORLANES_WAIT_SECONDS:-60}"

COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" \
          "031" "033" "035" "037" "039" "041" "043" "045" "047")
# ============================================================================

[ -x "$SWORK" ] || { echo "swork.sh not executable: $SWORK" >&2; exit 1; }
mkdir -p "$OUTDIR/workers"

# ---------- torlanes discovery ----------
torlanes_ready_line() {
  if command -v torlanes >/dev/null 2>&1; then
    torlanes status -s 2>/dev/null && return 0
    sudo -n true >/dev/null 2>&1 && { sudo torlanes status -s 2>/dev/null; return 0; }
  fi
  return 1
}

wait_torlanes() {
  local max="$1" t=0 line=""
  while [ "$t" -lt "$max" ]; do
    if line=$(torlanes_ready_line); then echo ">>> torlanes: $line" >&2; return 0; fi
    sleep 2; t=$((t+2))
  done
  echo "ERROR: torlanes not ready (last: ${line:-none})" >&2; exit 1
}

load_ports() {
  local line active end
  line=$(torlanes_ready_line)
  active=$(grep -oE '[0-9]+/[0-9]+' <<<"$line" | head -1 | cut -d/ -f1)
  [[ "$active" =~ ^[1-9][0-9]*$ ]] || { echo "cannot parse: $line" >&2; exit 1; }
  end=$(( TORLANES_START_PORT + active - 1 ))
  TOR_PORTS=($(seq "$TORLANES_START_PORT" "$end"))
  echo ">>> ${#TOR_PORTS[@]} ports: ${TORLANES_START_PORT}-${end}" >&2
}

wait_torlanes "$TORLANES_WAIT_SECONDS"
load_ports

if [ -z "${WORKERS:-}" ]; then
  WORKERS="${#TOR_PORTS[@]}"
  echo ">>> WORKERS defaulted to ${WORKERS} (one per torlanes port)" >&2
else
  echo ">>> WORKERS=${WORKERS} (override)" >&2
  (( WORKERS <= ${#TOR_PORTS[@]} )) || \
    echo "WARNING: WORKERS=${WORKERS} > ${#TOR_PORTS[@]} ports — some workers share ports" >&2
fi

# ---------- semaphore for MAX_PARALLEL ----------
SEM_FILE="$OUTDIR/workers/.semaphore"
SEM_LOCK="$OUTDIR/workers/.semaphore.lock"
: > "$SEM_FILE"
: > "$SEM_LOCK"

sem_acquire() {
  local id="$1"
  while : ; do
    exec 9>"$SEM_LOCK"
    flock -x 9
    local n
    n=$(wc -l < "$SEM_FILE")
    if [ "$n" -lt "$MAX_PARALLEL" ]; then
      echo "$id" >> "$SEM_FILE"
      exec 9>&-
      return 0
    fi
    exec 9>&-
    sleep 0.3
  done
}

sem_release() {
  local id="$1"
  exec 9>"$SEM_LOCK"
  flock -x 9
  if [ -s "$SEM_FILE" ]; then
    grep -v "^${id}\$" "$SEM_FILE" > "$SEM_FILE.tmp" || true
    mv "$SEM_FILE.tmp" "$SEM_FILE"
  fi
  exec 9>&-
}

# ---------- progress parsing ----------
set_step_state() {
  local state="$1" step="$2" newst="$3"
  sed -E "s/${step}:[a-z]+/${step}:${newst}/" <<<"$state"
}

parse_last_event() {
  local pf="$1"
  [ -s "$pf" ] || return 1
  tail -1 "$pf" 2>/dev/null | jq -r '(.step // "") + " " + (.state // "")' 2>/dev/null
}

parse_result() {
  local rf="$1"
  [ -s "$rf" ] || { echo "000 unknown"; return; }
  local st rs
  st=$(grep -oE 'STATUS=[0-9A-Z_]+' "$rf" | head -1 | cut -d= -f2 || true)
  rs=$(grep -oE 'REASON=[^ ]*' "$rf" | head -1 | cut -d= -f2 || true)
  echo "${st:-000} ${rs:-unknown}"
}

# ============================================================================
# CYCLE LOOP
# ============================================================================
for cycle in $(seq 1 "$N"); do
  c_start=$(date +%s%3N)

  declare -A ROW_STATE=()
  declare -A ROW_START=()
  declare -A ROW_COUNTY=()
  declare -A ROW_PORT=()
  declare -A PID_OF=()
  declare -A RESULT_OF=()

  for w in $(seq 1 "$WORKERS"); do
    ROW_STATE[$w]="visit:pending verify:pending cred:pending nominee:pending vote:pending"
    ROW_START[$w]=$(date +%s%3N)
    county_idx=$(( (cycle - 1) * WORKERS + w - 1 ))
    ROW_COUNTY[$w]="${COUNTIES[$(( county_idx % ${#COUNTIES[@]} ))]}"
    ROW_PORT[$w]="${TOR_PORTS[$(( (w - 1) % ${#TOR_PORTS[@]} ))]}"
    RESULT_OF[$w]=""
  done

  # spawn workers (bounded by semaphore, staggered)
  for w in $(seq 1 "$WORKERS"); do
    tmp="$OUTDIR/workers/tmp_${w}"
    prog="$OUTDIR/workers/prog_${w}.jsonl"
    result="$OUTDIR/workers/result_${w}.txt"
    mkdir -p "$tmp"
    : > "$prog"; : > "$result"

    stagger=$(( (w - 1) % (STAGGER_MAX_SECONDS + 1) ))
    port="${ROW_PORT[$w]}"

    (
      sem_acquire "$w"
      [ "$stagger" -gt 0 ] && sleep "$stagger"
      timeout --signal=TERM --kill-after=15 "$WORKER_HARD_CAP" \
        "$SWORK" \
          --proxy "socks5h://127.0.0.1:${port}" \
          --county "${ROW_COUNTY[$w]}" \
          --outdir "$tmp" \
          --worker-id "$w" \
          --progress-file "$prog" \
        2>"$tmp/stderr.log" \
        >"$result" || true
      sem_release "$w"
    ) &
    PID_OF[$w]=$!
  done

  # ---------- live render ----------
  DRAWN_FIRST=0
  while : ; do
    all_done=1
    ROWS=()
    for w in $(seq 1 "$WORKERS"); do
      pid="${PID_OF[$w]:-}"

      pf="$OUTDIR/workers/prog_${w}.jsonl"
      ev=$(parse_last_event "$pf" 2>/dev/null || true)
      if [ -n "$ev" ]; then
        step="${ev% *}"; state="${ev#* }"
        case "$state" in
          run|done|fail) ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" "$step" "$state") ;;
        esac
      fi

      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
        PID_OF[$w]=""
        read -r fstatus freason < <(parse_result "$OUTDIR/workers/result_${w}.txt")
        if [ "$fstatus" = "201" ]; then
          RESULT_OF[$w]="✓"
          ROW_STATE[$w]="visit:done verify:done cred:done nominee:done vote:done"
        else
          RESULT_OF[$w]="✗ ${fstatus}"
          case "$freason" in
            visit_fail)          ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" visit fail) ;;
            challenge_fail|solver_fail|verify_fail)
                                 ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" verify fail) ;;
            credential_fail)     ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" cred fail) ;;
            nv_fail)             ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" nominee fail) ;;
            vote_fail)           ROW_STATE[$w]=$(set_step_state "${ROW_STATE[$w]}" vote fail) ;;
            timeout_or_crash)    ROW_STATE[$w]="visit:fail verify:pending cred:pending nominee:pending vote:pending" ;;
          esac
        fi
      fi

      el=$(( ($(date +%s%3N) - ${ROW_START[$w]}) / 100 ))
      el_s=$(printf "%d.%d" $((el / 10)) $((el % 10)))

      ROWS+=("$(row_render "$w" "${ROW_COUNTY[$w]}" "${ROW_STATE[$w]}" "$el_s" "${RESULT_OF[$w]:-}")")
      [ -n "${PID_OF[$w]:-}" ] && all_done=0
    done

    draw_block "cycle ${cycle}/${N}" "workers ${WORKERS}  parallel ${MAX_PARALLEL}  ports ${#TOR_PORTS[@]}" ROWS
    [ "$all_done" -eq 1 ] && break
    sleep "$POLL_INTERVAL"
  done

  # ---------- finalize cycle ----------
  c_end=$(date +%s%3N)
  c_elapsed=$(( (c_end - c_start) / 1000 ))
  ok_count=0
  for w in $(seq 1 "$WORKERS"); do
    [ "${RESULT_OF[$w]}" = "✓" ] && ok_count=$((ok_count + 1))
  done

  echo "" >&2
  echo "  ${GRN}${BLD}✓ ${ok_count}/${WORKERS}${RST}  ${DIM}${c_elapsed}s${RST}" >&2
  printf "cycle\t%s\telapsed_s\t%s\tvoted\t%s\tworkers\t%s\n" \
    "$cycle" "$c_elapsed" "$ok_count" "$WORKERS" >> "$OUTDIR/cycles.tsv"

  [ "$cycle" -lt "$N" ] && [ "$PACE_SECONDS" -gt 0 ] && sleep "$PACE_SECONDS"

  unset ROW_STATE ROW_START ROW_COUNTY ROW_PORT PID_OF RESULT_OF
done

# ============================================================================
# DONE
# ============================================================================
echo ""
echo "=== all cycles complete ==="
[ -f "$OUTDIR/cycles.tsv" ] && column -t -s $'\t' "$OUTDIR/cycles.tsv"