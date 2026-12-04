#!/usr/bin/env bash
# State file read/write, per-worker init.
#
# State file format (per worker, at $OUTDIR/workers/state_<N>.env):
#   fails_streak=0
#   prev_vote_ts=0
#   accepted=0
#   disabled=0
#   rate_limited=0
#   cooldown=0
#   device_id=""
#   verified_county=""
#
# These files are `source`d by run_worker_cycle, so they must be valid bash.
# We also provide a save_worker_state helper that takes a nameref to an
# associative array so callers can keep state in memory and write it out
# atomically when done.

# ============================================================================
# Paths
# ============================================================================

worker_state_path() {
  echo "$OUTDIR/workers/state_${1}.env"
}

worker_cookie_jar_path() {
  echo "$OUTDIR/workers/cookies_${1}.txt"
}

worker_log_path() {
  echo "$OUTDIR/workers/worker_${1}.tsv"
}

worker_tmp_dir_path() {
  echo "$OUTDIR/workers/tmp_${1}"
}

# ============================================================================
# Init: write a fresh state file for worker w
# ============================================================================

init_worker_state() {
  local w="$1"
  local sf
  sf="$(worker_state_path "$w")"
  printf 'fails_streak=0\nprev_vote_ts=0\naccepted=0\ndisabled=0\nrate_limited=0\ncooldown=0\ndevice_id=""\nverified_county=""\n' > "$sf"
}

# ============================================================================
# Save: write current state to disk from an associative array
#
# Usage:
#   declare -A state=(
#     [fails_streak]=0 [prev_vote_ts]=0 [accepted]=0 [disabled]=0
#     [rate_limited]=0 [cooldown]=0 [device_id]="" [verified_county]=""
#   )
#   save_worker_state "$sf" state
#
# The nameref `_s` points to the caller's associative array. All expansions
# use ${_s[key]} braces — without them, bash parses $_s[key] as $_s followed
# by the literal string "[key]" (SC1087).
# ============================================================================

save_worker_state() {
  local sf="$1"
  local -n _s="$2"
  printf 'fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\nrate_limited=%d\ncooldown=%d\ndevice_id="%s"\nverified_county="%s"\n' \
    "${_s[fails_streak]}" "${_s[prev_vote_ts]}" "${_s[accepted]}" "${_s[disabled]}" \
    "${_s[rate_limited]}" "${_s[cooldown]}" "${_s[device_id]}" "${_s[verified_county]}" > "$sf"
}

# ============================================================================
# Convenience: write state from positional args
#
# For callers that don't want to maintain an associative array, this is
# equivalent to save_worker_state but takes fields directly.
#
# Usage:
#   write_worker_state "$sf" \
#     "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" \
#     "$rate_limited" "$cooldown" "$device_id" "$verified_county"
# ============================================================================

write_worker_state() {
  local sf="$1"
  local fails_streak="$2"
  local prev_vote_ts="$3"
  local accepted="$4"
  local disabled="$5"
  local rate_limited="$6"
  local cooldown="$7"
  local device_id="$8"
  local verified_county="$9"
  printf 'fails_streak=%d\nprev_vote_ts=%d\naccepted=%d\ndisabled=%d\nrate_limited=%d\ncooldown=%d\ndevice_id="%s"\nverified_county="%s"\n' \
    "$fails_streak" "$prev_vote_ts" "$accepted" "$disabled" \
    "$rate_limited" "$cooldown" "$device_id" "$verified_county" > "$sf"
}

# ============================================================================
# Session reset (after rotating to a new exit)
# ============================================================================

# Wipes the cookie jar (truncates, doesn't delete, so the file stays
# writable by curl). Callers should also regenerate device_id and clear
# verified_county after this, since the server session is now tied to a
# different exit IP.
reset_session_state() {
  local cookie_jar="$1"
  : > "$cookie_jar"
}