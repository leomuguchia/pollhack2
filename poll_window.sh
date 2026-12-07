#!/usr/bin/env bash
# poll_window.sh — infinite loop of swork.sh that adapts its sleep to the
# observed rate-limit window. No --sleep argument; the loop decides.
#
# Behavior:
#   - starts with a short sleep (5s) to find the first 429 quickly
#   - on 429: exponentially backs off (5 → 10 → 20 → 40 → 80 → 160 → 300 cap)
#   - on 201 after a 429: records the gap as the window, sets sleep to ~1.1×
#     that gap, so the next attempt lands just after the window clears
#   - keeps running forever, refining the window estimate each cycle
#
# Usage:
#   ./poll_window.sh --county 006
#   ./poll_window.sh --county 006 --swork ./swork.sh
#
# Stop with Ctrl-C. Logs to out/poll_<ts>/attempts.tsv and summary.txt.

set -uo pipefail

# ---------- args ----------
COUNTY=""; SWORK="${SWORK:-./swork.sh}"
while [ $# -gt 0 ]; do
  case "$1" in
    --county) COUNTY="$2"; shift 2 ;;
    --swork)  SWORK="$2";  shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$COUNTY" ] || { echo "missing --county" >&2; exit 2; }
[ -x "$SWORK" ] || { echo "not executable: $SWORK" >&2; exit 2; }

# ---------- adaptive tunables ----------
SLEEP_INIT=5           # first sleep between attempts
SLEEP_MIN=5            # never go below this
SLEEP_MAX=600          # never sleep more than this (10 min)
BACKOFF_FACTOR=2       # multiply sleep by this on each consecutive 429
WINDOW_MARGIN=1.1      # after finding the window, sleep = window * this
# ----------

RUN_DIR="out/poll_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$RUN_DIR"
TSV="$RUN_DIR/attempts.tsv"
: > "$TSV"
printf 'attempt\tstart_iso\tstart_epoch\tend_iso\tend_epoch\telapsed_s\tstatus\treason\tvote_id\tsleep_before\tsleep_after\tnote\n' >> "$TSV"

log() { echo "$@" | tee -a "$RUN_DIR/summary.txt"; }

log "poll_window.sh  county=$COUNTY"
log "run dir: $RUN_DIR"
log "swork:   $SWORK"
log "strategy: adaptive sleep, start=${SLEEP_INIT}s, cap=${SLEEP_MAX}s, backoff=x${BACKOFF_FACTOR}"
log ""

now_iso()   { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
now_epoch() { date +%s; }

parse_result() {
  local f="$1"
  [ -s "$f" ] || { echo "000 unknown -"; return; }
  local st rs vid
  st=$(grep  -oE 'STATUS=[0-9A-Z_]+' "$f" | head -1 | cut -d= -f2 || true)
  rs=$(grep  -oE 'REASON=[^ ]*'     "$f" | head -1 | cut -d= -f2 || true)
  vid=$(grep -oE 'VOTE_ID=[^ ]*'    "$f" | head -1 | cut -d= -f2 || true)
  echo "${st:-000} ${rs:-unknown} ${vid:--}"
}

# ---------- adaptive state ----------
sleep_s="$SLEEP_INIT"
consecutive_429=0
first_429_at=""          # epoch of first 429 in current streak
observed_window=""       # seconds, once we've seen a 429→201 transition
n_success=0; n_429=0; n_fail=0; n_other=0
attempt=0

# Trap Ctrl-C to print a summary
trap 'echo; log "=== interrupted ==="; print_summary; exit 0' INT TERM

print_summary() {
  log ""
  log "=== summary ==="
  log "attempts:    $attempt"
  log "  201:       $n_success"
  log "  429:       $n_429"
  log "  000:       $n_fail"
  log "  other:     $n_other"
  if [ -n "$observed_window" ]; then
    log "window:      ~${observed_window}s (most recent observation)"
  else
    log "window:      not yet observed (no 429→201 transition)"
  fi
  log "log: $TSV"
}

# ---------- main loop ----------
while : ; do
  attempt=$((attempt + 1))
  wdir="$RUN_DIR/w$(printf '%04d' "$attempt")"
  mkdir -p "$wdir"

  s_iso=$(now_iso); s_ep=$(now_epoch)

  # run swork.sh
  "$SWORK" --county "$COUNTY" --outdir "$wdir" >"$wdir/stdout.txt" 2>"$wdir/stderr.txt" || true

  e_iso=$(now_iso); e_ep=$(now_epoch)
  elapsed=$((e_ep - s_ep))

  read -r status reason vote_id < <(parse_result "$wdir/stdout.txt")

  sleep_before="$sleep_s"
  note=""

  case "$status" in
    201)
      n_success=$((n_success + 1))
      if [ -n "$first_429_at" ]; then
        # We were in a 429 streak and got through — this is the window
        window=$((s_ep - first_429_at))
        observed_window="$window"
        # Sleep = window * margin, so next attempt lands just after the
        # window clears. Cap it.
        sleep_s=$(awk -v w="$window" -v m="$WINDOW_MARGIN" -v c="$SLEEP_MAX" \
          'BEGIN { s = int(w * m); if (s < 5) s = 5; if (s > c) s = c; print s }')
        note="window_observed_${window}s"
        consecutive_429=0
        first_429_at=""
        log "  ✓ 201 (vote_id=$vote_id) — window ≈ ${window}s, next sleep=${sleep_s}s"
      else
        # 201 outside any 429 streak. Maybe window is very short or not
        # active yet. Keep sleep as-is.
        note="ok"
        log "  ✓ 201 (vote_id=$vote_id)"
      fi
      ;;
    429)
      n_429=$((n_429 + 1))
      consecutive_429=$((consecutive_429 + 1))
      if [ -z "$first_429_at" ]; then
        first_429_at="$s_ep"
        note="first_429"
      else
        note="429_after_$((s_ep - first_429_at))s"
      fi
      # Back off: multiply by BACKOFF_FACTOR each time, cap at SLEEP_MAX
      if [ -n "$observed_window" ]; then
        # We know the window; don't hammer. Keep sleep at ~window.
        sleep_s=$(awk -v w="$observed_window" -v m="$WINDOW_MARGIN" -v c="$SLEEP_MAX" \
          'BEGIN { s = int(w * m); if (s < 5) s = 5; if (s > c) s = c; print s }')
      else
        # No window known yet; exponential backoff until we find one
        sleep_s=$(( sleep_s * BACKOFF_FACTOR ))
        [ "$sleep_s" -gt "$SLEEP_MAX" ] && sleep_s="$SLEEP_MAX"
      fi
      log "  ⏳ 429 ($note) — next sleep=${sleep_s}s"
      ;;
    000)
      n_fail=$((n_fail + 1))
      note="no_response"
      # Don't change sleep on network failure; it's not a rate-limit signal
      log "  ✗ 000 (no response) — sleep unchanged at ${sleep_s}s"
      ;;
    *)
      n_other=$((n_other + 1))
      note="other_$status"
      log "  ✗ $status reason=$reason — sleep unchanged at ${sleep_s}s"
      ;;
  esac

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$attempt" "$s_iso" "$s_ep" "$e_iso" "$e_ep" "$elapsed" \
    "$status" "$reason" "$vote_id" "$sleep_before" "$sleep_s" "$note" >> "$TSV"

  sleep "$sleep_s"
done