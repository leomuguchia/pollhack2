#!/usr/bin/env bash
# vote_single_ip.sh — parallel workers, ALL THROUGH THE SAME IP.
# Tests whether the origin rate-limits concurrent votes from one IP.
#
# Usage (mobile hotspot, no proxy — uses the machine's own IP):
#   N=2 WORKERS=10 PACE_SECONDS=5 ./vote_single_ip.sh
#
# Usage (one proxy URL, all workers share it):
#   PROXY="http://user:pass@gate:port" N=2 WORKERS=10 ./vote_single_ip.sh
#
# swork.sh is invoked as-is. Flow logic is entirely swork.sh's.
# Exit: summary only. No firewall rules, no rate limiter logic here.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/ui.sh"
source "$SCRIPT_DIR/lib/ui-block.sh"

# ============================================================================
# TUNABLES
# ============================================================================
N="${N:-2}"
WORKERS="${WORKERS:-10}"
OUTDIR="${OUTDIR:-votes_single_ip}"
SWORK="${SWORK:-$SCRIPT_DIR/swork.sh}"

PACE_SECONDS="${PACE_SECONDS:-5}"
STAGGER_MAX_SECONDS="${STAGGER_MAX_SECONDS:-1}"
WORKER_HARD_CAP="${WORKER_HARD_CAP:-60}"
POLL_INTERVAL="${POLL_INTERVAL:-0.3}"
STEP_DELAY="${STEP_DELAY:-0}"
ORIGIN_IP="${ORIGIN_IP:-66.96.83.3}"

# If set, all workers use this proxy URL. If unset, workers use the
# machine's own IP (mobile hotspot). No rotation, no pool.
PROXY="${PROXY:-}"

COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" \
          "031" "033" "035" "037" "039" "041" "043" "045" "047")
# ============================================================================

[ -x "$SWORK" ] || { echo "swork.sh not executable: $SWORK" >&2; exit 1; }
mkdir -p "$OUTDIR/workers"

if [ -n "$PROXY" ]; then
  echo ">>> all workers share proxy: $(sed -E 's#(://)[^@]+@#\1***@#' <<<"$PROXY")" >&2
else
  echo ">>> all workers use machine's own IP (no proxy)" >&2
fi
echo ">>> WORKERS=${WORKERS}  N=${N}  origin=${ORIGIN_IP}" >&2

# ---------- parsing ----------
parse_result() {
  [ -s "$1" ] || { echo "000 unknown"; return; }
  local st rs
  st=$(grep -oE 'STATUS=[0-9A-Z_]+' "$1" | head -1 | cut -d= -f2 || true)
  rs=$(grep -oE 'REASON=[^ ]*' "$1" | head -1 | cut -d= -f2 || true)
  echo "${st:-000} ${rs:-unknown}"
}

# Dynamic state builder (same as vote.sh)
declare -A ROW_STATE=() ROW_START=() ROW_COUNTY=() ROW_PROXY=() PID_OF=() RESULT_OF=()

state_set() {
  local w="$1" step="$2" st="$3"
  local cur="${ROW_STATE[$w]:-}"
  if [[ "$cur" == *"$step:"* ]]; then
    ROW_STATE[$w]=$(sed -E "s/${step}:[a-z]+/${step}:${st}/" <<<"$cur")
  else
    ROW_STATE[$w]="${cur:+$cur }${step}:${st}"
  fi
}

# ============================================================================
# CYCLE LOOP
# ============================================================================
for cycle in $(seq 1 "$N"); do
  echo ">>> cycle ${cycle}/${N}: ${WORKERS} workers, ONE IP, origin ${ORIGIN_IP}" >&2
  c_start=$(date +%s%3N)

  for w in $(seq 1 "$WORKERS"); do
    ROW_STATE[$w]=""
    ROW_START[$w]=$(date +%s%3N)
    county_idx=$(( (cycle - 1) * WORKERS + w - 1 ))
    ROW_COUNTY[$w]="${COUNTIES[$(( county_idx % ${#COUNTIES[@]} ))]}"
    ROW_PROXY[$w]="$PROXY"     # same proxy (or empty) for every worker
    RESULT_OF[$w]=""
    PID_OF[$w]=""
  done

  for w in $(seq 1 "$WORKERS"); do
    tmp="$OUTDIR/workers/tmp_${w}"
    prog="$OUTDIR/workers/prog_${w}.jsonl"
    result="$OUTDIR/workers/result_${w}.txt"
    mkdir -p "$tmp"
    : > "$prog"; : > "$result"

    stagger=$(( (w - 1) % (STAGGER_MAX_SECONDS + 1) ))
    proxy="${ROW_PROXY[$w]}"

    (
      [ "$stagger" -gt 0 ] && sleep "$stagger"
      timeout --signal=TERM --kill-after=10 "$WORKER_HARD_CAP" \
        env STEP_DELAY="$STEP_DELAY" ORIGIN_IP="$ORIGIN_IP" \
        "$SWORK" \
          --proxy "${proxy}" \
          --county "${ROW_COUNTY[$w]}" \
          --outdir "$tmp" \
          --worker-id "$w" \
          --progress-file "$prog" \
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
      if [ -s "$pf" ]; then
        while IFS= read -r ev; do
          step=$(jq -r '.step // ""' <<<"$ev" 2>/dev/null || true)
          st=$(jq -r '.state // ""' <<<"$ev" 2>/dev/null || true)
          [ -n "$step" ] && [ -n "$st" ] && state_set "$w" "$step" "$st"
        done < "$pf"
      fi
      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
        PID_OF[$w]=""
        read -r fstatus freason < <(parse_result "$OUTDIR/workers/result_${w}.txt")
        if [ "$fstatus" = "201" ]; then
          RESULT_OF[$w]="✓"
        elif [ "$freason" = "rate_limited" ]; then
          RESULT_OF[$w]="⏳ 429"
        else
          RESULT_OF[$w]="✗ ${fstatus}"
        fi
      fi
      el=$(( ($(date +%s%3N) - ${ROW_START[$w]}) / 100 ))
      el_s=$(printf "%d.%d" $((el / 10)) $((el % 10)))
      ROWS+=("$(row_render "$w" "${ROW_COUNTY[$w]}" "${ROW_STATE[$w]}" "$el_s" "${RESULT_OF[$w]:-}")")
      [ -n "${PID_OF[$w]:-}" ] && all_done=0
    done
    draw_block "cycle ${cycle}/${N} (single IP)" "workers ${WORKERS}  origin ${ORIGIN_IP}" ROWS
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
  success_pct=$(( WORKERS > 0 ? ok_count * 100 / WORKERS : 0 ))

  echo "" >&2
  printf "  ${GRN}${BLD}✓ %d/%d (%d%%)${RST}  ${YEL}${BLD}⏳ %d${RST}  ${RED}${BLD}✗ %d${RST}  ${DIM}%ss${RST}\n" \
    "$ok_count" "$WORKERS" "$success_pct" "$rl_count" "$fail_count" "$c_elapsed" >&2
  printf "cycle\t%s\telapsed_s\t%s\tvoted\t%s\tratelimited\t%s\tfailed\t%s\tsuccess_pct\t%s\tworkers\t%s\n" \
    "$cycle" "$c_elapsed" "$ok_count" "$rl_count" "$fail_count" "$success_pct" "$WORKERS" >> "$OUTDIR/cycles.tsv"

  [ "$cycle" -lt "$N" ] && [ "$PACE_SECONDS" -gt 0 ] && sleep "$PACE_SECONDS"
  unset ROW_STATE ROW_START ROW_COUNTY ROW_PROXY PID_OF RESULT_OF
done

echo ""
echo "=== all cycles complete ==="
[ -f "$OUTDIR/cycles.tsv" ] && column -t -s $'\t' "$OUTDIR/cycles.tsv"

echo ""
echo "=== per-worker results ==="
for w in $(seq 1 "$WORKERS"); do
  printf "  w%-2s  " "$w"
  cat "$OUTDIR/workers/result_${w}.txt" 2>/dev/null || echo "(no result)"
done

echo ""
echo "=== interpretation ==="
if [ -f "$OUTDIR/cycles.tsv" ]; then
  total=$(awk -F'\t' 'NR>1 {n+=$9} END {print n+0}' "$OUTDIR/cycles.tsv")
  voted=$(awk -F'\t' 'NR>1 {n+=$5} END {print n+0}' "$OUTDIR/cycles.tsv")
  rl=$(awk -F'\t' 'NR>1 {n+=$7} END {print n+0}' "$OUTDIR/cycles.tsv")
  echo "  total attempts: $total"
  echo "  votes:          $voted"
  echo "  rate-limited:   $rl"
  if [ "$voted" -eq "$total" ]; then
    echo "  → ALL votes succeeded from ONE IP. Origin has NO rate limiter."
  elif [ "$rl" -gt 0 ]; then
    echo "  → Some votes were rate-limited. Origin DOES have a per-IP limiter."
    echo "    Threshold appears to be ~$voted votes per IP per window."
  else
    echo "  → No 429s but not all succeeded. Check failures above."
  fi
fi