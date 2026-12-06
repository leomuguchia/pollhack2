#!/usr/bin/env bash
# voteonproxy.sh — fire-as-soon-as-candidate-ready swarm using vote.sh's UI & swork interface.
# Keeps up to MAX_INFLIGHT workers running; as soon as any worker finishes, admits the next proxy.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/ui.sh"
source "$SCRIPT_DIR/lib/ui-block.sh"

# ============================================================================
# TUNABLES
# ============================================================================
REPO_BASE="${REPO_BASE:-https://raw.githubusercontent.com/iplocate/free-proxy-list/main/protocols}"
PROXY_LIST_NAME="${PROXY_LIST_NAME:-http.txt}"   # http.txt, https.txt, socks5.txt, socks4.txt
PROXY_SCHEME="${PROXY_SCHEME:-http}"             # http, socks5h, socks4
REFRESH_SECONDS="${REFRESH_SECONDS:-1800}"

MAX_INFLIGHT="${MAX_INFLIGHT:-200}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-0}"                # 0 = run until interrupted
WORKER_HARD_CAP="${WORKER_HARD_CAP:-45}"
POLL_INTERVAL="${POLL_INTERVAL:-1}"
OUTDIR="${OUTDIR:-swarm_votes}"
SWORK="${SWORK:-$SCRIPT_DIR/swork.sh}"

COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" \
          "031" "033" "035" "037" "039" "041" "043" "045" "047")

STEP_ORDER=(challenge solve cred nominee verify vote)
# ============================================================================

[ -x "$SWORK" ] || { echo "swork.sh not executable: $SWORK" >&2; exit 1; }
mkdir -p "$OUTDIR/workers"
ulimit -n 65535 2>/dev/null || true

RUN_ID="$(date +%s)"
PROXY_FILE="$OUTDIR/proxies_${RUN_ID}.txt"
SUMMARY_TSV="$OUTDIR/results.tsv"
: > "$SUMMARY_TSV"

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

refresh_proxies() {
  local tmp="${PROXY_FILE}.tmp"
  if curl -fsSL --max-time 15 "${REPO_BASE}/${PROXY_LIST_NAME}" -o "$tmp" && [[ -s "$tmp" ]]; then
    mv "$tmp" "$PROXY_FILE"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

normalize_proxy() {
  local raw="${1%%#*}"
  raw="${raw//[[:space:]]/}"
  [[ -z "$raw" ]] && return 1
  if [[ "$raw" == *"://"* ]]; then
    printf '%s\n' "$raw"
  else
    printf '%s://%s\n' "$PROXY_SCHEME" "$raw"
  fi
}

REFRESHER_PID=""
cleanup() {
  trap - INT TERM EXIT
  [[ -n "$REFRESHER_PID" ]] && kill "$REFRESHER_PID" 2>/dev/null || true
  kill 0 2>/dev/null || true
}
trap cleanup INT TERM EXIT

if ! refresh_proxies; then
  echo "initial proxy fetch failed: ${REPO_BASE}/${PROXY_LIST_NAME}" >&2
  exit 1
fi

(
  while true; do
    sleep "$REFRESH_SECONDS"
    refresh_proxies || true
  done
) &
REFRESHER_PID=$!

# Track active jobs by job ID
declare -A JOB_PID=() JOB_STATE=() JOB_START=() JOB_COUNTY=() JOB_PROG=() JOB_RES=() JOB_TMP=()
ACTIVE_JOBS=()
JOB_SEQ=0
OK_TOTAL=0
RL_TOTAL=0
ERR_TOTAL=0

spawn_worker() {
  local proxy="$1"
  (( JOB_SEQ += 1 ))
  local w="$JOB_SEQ"
  local tmp="$OUTDIR/workers/tmp_${w}"
  local prog="$OUTDIR/workers/prog_${w}.jsonl"
  local res="$OUTDIR/workers/result_${w}.txt"
  local county="${COUNTIES[$(( (w - 1) % ${#COUNTIES[@]} ))]}"

  mkdir -p "$tmp"
  : > "$prog"
  : > "$res"

  JOB_STATE["$w"]="$(state_init)"
  JOB_START["$w"]="$(date +%s%3N)"
  JOB_COUNTY["$w"]="$county"
  JOB_PROG["$w"]="$prog"
  JOB_RES["$w"]="$res"
  JOB_TMP["$w"]="$tmp"

  (
    timeout --signal=TERM --kill-after=15 "$WORKER_HARD_CAP" \
      "$SWORK" \
        --proxy "$proxy" \
        --county "$county" \
        --outdir "$tmp" \
        --worker-id "$w" \
        --progress-file "$prog" \
      2>"$tmp/stderr.log" \
      >"$res" || true
  ) &
  JOB_PID["$w"]=$!
  ACTIVE_JOBS+=("$w")
}

reap_finished() {
  local next_active=() w pid ev step state fstatus freason

  for w in "${ACTIVE_JOBS[@]}"; do
    pid="${JOB_PID[$w]}"
    ev=$(parse_last_event "${JOB_PROG[$w]}" 2>/dev/null || true)
    if [ -n "$ev" ]; then
      step="${ev% *}"
      state="${ev#* }"
      case "$state" in
        run|done|fail|ratelimited)
          JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" "$step" "$state")"
          ;;
      esac
    fi

    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
      read -r fstatus freason < <(parse_result "${JOB_RES[$w]}")
      if [ "$fstatus" = "201" ]; then
        OK_TOTAL=$((OK_TOTAL + 1))
        JOB_STATE["$w"]="$(state_all_done)"
      elif [ "$freason" = "rate_limited" ]; then
        RL_TOTAL=$((RL_TOTAL + 1))
        JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" vote ratelimited)"
      else
        ERR_TOTAL=$((ERR_TOTAL + 1))
        case "$freason" in
          challenge_fail)  JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" challenge fail)" ;;
          solver_fail)     JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" solve fail)" ;;
          credential_fail) JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" cred fail)" ;;
          nv_fail)         JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" nominee fail)" ;;
          verify_fail)     JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" verify fail)" ;;
          vote_fail)       JOB_STATE["$w"]="$(set_step_state "${JOB_STATE[$w]}" vote fail)" ;;
        esac
      fi
      printf "worker\t%s\tcounty\t%s\tstatus\t%s\treason\t%s\n" \
        "$w" "${JOB_COUNTY[$w]}" "$fstatus" "$freason" >> "$SUMMARY_TSV"
      unset "JOB_PID[$w]"
    else
      next_active+=("$w")
    fi
  done

  ACTIVE_JOBS=("${next_active[@]}")
}

render_swarm() {
  local ROWS=() w el el_s result_tag fstatus freason

  for w in "${ACTIVE_JOBS[@]}"; do
    el=$(( ($(date +%s%3N) - ${JOB_START[$w]}) / 100 ))
    el_s=$(printf "%d.%d" $((el / 10)) $((el % 10)))
    ROWS+=("$(row_render "$w" "${JOB_COUNTY[$w]}" "${JOB_STATE[$w]}" "$el_s" "")")
  done

  # Also show the last few completed workers so you can see ✓ / 429 / ✗ results in the block
  local tail_lines=() idx start_idx
  if [ -s "$SUMMARY_TSV" ]; then
    mapfile -t tail_lines < <(tail -n 8 "$SUMMARY_TSV")
    for line in "${tail_lines[@]}"; do
      local wid cty st rsn tag
      wid=$(awk '{print $2}' <<<"$line")
      cty=$(awk '{print $4}' <<<"$line")
      st=$(awk '{print $6}' <<<"$line")
      rsn=$(awk '{print $8}' <<<"$line")
      if [ "$st" = "201" ]; then
        tag="✓"
      elif [ "$rsn" = "rate_limited" ]; then
        tag="⏳ 429"
      else
        tag="✗ ${st}"
      fi
      ROWS+=("$(row_render "$wid" "$cty" "${JOB_STATE[$wid]:-$(state_init)}" "done" "$tag")")
    done
  fi

  draw_block \
    "swarm  ok:${OK_TOTAL}  429:${RL_TOTAL}  fail:${ERR_TOTAL}" \
    "inflight ${#ACTIVE_JOBS[@]}/${MAX_INFLIGHT}  spawned ${JOB_SEQ}  list ${PROXY_LIST_NAME}" \
    ROWS
}

DRAWN_FIRST=0
DRAWN_LINES=0
LAST_BLOCK_SIG=""

while true; do
  while IFS= read -r line || [[ -n "$line" ]]; do
    proxy="$(normalize_proxy "$line")" || continue

    while [ "${#ACTIVE_JOBS[@]}" -ge "$MAX_INFLIGHT" ]; do
      reap_finished
      render_swarm
      sleep "$POLL_INTERVAL"
    done

    spawn_worker "$proxy"
    reap_finished
    render_swarm

    if [ "$MAX_ATTEMPTS" -gt 0 ] && [ "$JOB_SEQ" -ge "$MAX_ATTEMPTS" ]; then
      break 2
    fi
  done < <(shuf "$PROXY_FILE")

  sleep 2
done

while [ "${#ACTIVE_JOBS[@]}" -gt 0 ]; do
  reap_finished
  render_swarm
  sleep "$POLL_INTERVAL"
done

echo ""
echo "=== swarm finished: ok=${OK_TOTAL} 429=${RL_TOTAL} fail=${ERR_TOTAL} ==="