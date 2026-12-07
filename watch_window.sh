#!/usr/bin/env bash
# watch_window.sh — live tail of a poll_window.sh run.
# Reads attempts.tsv and summary.txt from the newest out/poll_* dir and
# renders a refreshing view until Ctrl-C.
#
# Usage:
#   ./watch_window.sh                  # watch newest run
#   ./watch_window.sh out/poll_2026... # watch a specific run
#   ./watch_window.sh --interval 2     # refresh every 2s (default 1)

set -uo pipefail

# ---------- args ----------
RUN_DIR=""; INTERVAL=1
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) INTERVAL="$2"; shift 2 ;;
    -*)         echo "unknown arg: $1" >&2; exit 2 ;;
    *)          RUN_DIR="$1"; shift ;;
  esac
done

# ---------- colors ----------
if [ -t 1 ]; then
  RST=$'\033[0m'; BLD=$'\033[1m'; DIM=$'\033[2m'
  GRN=$'\033[32m'; YEL=$'\033[33m'; RED=$'\033[31m'; CYN=$'\033[36m'; MAG=$'\033[35m'
else
  RST=""; BLD=""; DIM=""; GRN=""; YEL=""; RED=""; CYN=""; MAG=""
fi

# ---------- find run dir ----------
find_run() {
  if [ -n "$RUN_DIR" ]; then
    [ -d "$RUN_DIR" ] || { echo "no such dir: $RUN_DIR" >&2; exit 1; }
    echo "$RUN_DIR"
    return
  fi
  ls -1dt out/poll_* 2>/dev/null | head -1
}

# ---------- main ----------
RUN_DIR="$(find_run)"
[ -n "$RUN_DIR" ] || { echo "no out/poll_* runs found; start poll_window.sh first" >&2; exit 1; }

TSV="$RUN_DIR/attempts.tsv"
SUMMARY="$RUN_DIR/summary.txt"

echo "watching: $RUN_DIR  (refresh ${INTERVAL}s, Ctrl-C to stop)" >&2
echo "" >&2

# Track how many lines we've already printed so we only print new ones
LAST_LINES=0

while : ; do
  # How many data lines are in the TSV now?
  if [ -f "$TSV" ]; then
    n_lines=$(wc -l < "$TSV")
  else
    n_lines=0
  fi

  # If new lines appeared, print them.
  if [ "$n_lines" -gt "$LAST_LINES" ]; then
    # Skip header (line 1), print from LAST_LINES+1 onward
    if [ "$LAST_LINES" -eq 0 ]; then
      # First refresh: print header once
      printf "${BLD}%-7s %-19s %-6s %-14s %-10s %-10s %s${RST}\n" \
        "attempt" "start" "elap" "status" "reason" "sleep_after" "note"
      printf "${DIM}%s${RST}\n" "$(printf '─%.0s' {1..100})"
      LAST_LINES=1
    fi

    while IFS= read -r line; do
      # columns: attempt start_iso start_epoch end_iso end_epoch elapsed status reason vote_id sleep_before sleep_after note
      IFS=$'\t' read -r att s_iso s_ep e_iso e_ep elap status reason vid sb sa note <<< "$line"

      # Color-code by status
      case "$status" in
        201)
          sc="${GRN}${BLD}201${RST}"
          ;;
        429)
          sc="${YEL}${BLD}429${RST}"
          ;;
        000)
          sc="${RED}${BLD}000${RST}"
          ;;
        *)
          sc="${RED}${status}${RST}"
          ;;
      esac

      # Time formatting: hh:mm:ss from ISO
      t=${s_iso#T}; t=${t%Z}

      printf "%-7s %-19s %-6s %-14b %-10s %-10s %s\n" \
        "$att" "$t" "${elap}s" "$sc" "$reason" "${sa}s" "$note"
    done < <(tail -n +"$LAST_LINES" "$TSV" | head -n "$((n_lines - LAST_LINES))")

    LAST_LINES=$n_lines
  fi

  # Redraw a compact status footer
  if [ -f "$SUMMARY" ]; then
    window_line=$(grep -E '^window:' "$SUMMARY" | tail -1)
    count_line=$(grep -E '^  201:' "$SUMMARY" | tail -1)
    if [ -n "$window_line" ] && [[ "$window_line" != *"not yet"* ]]; then
      printf "\r${MAG}${BLD}window observed: ${window_line}${RST}  ${DIM}|${RST}  ${count_line}  ${DIM}(Ctrl-C to stop)${RST}"
    else
      printf "\r${DIM}window: not yet observed (waiting for 429→201 transition)  |  %s  (Ctrl-C to stop)${RST}" "${count_line:-no summary yet}"
    fi
  fi

  sleep "$INTERVAL"
done