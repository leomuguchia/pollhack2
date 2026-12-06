#!/usr/bin/env bash
# proxylanes.sh — mints per-(cycle, worker) sticky session proxy URLs
# and optionally enforces unique exit IPs across parallel workers in a cycle.
#
# Usage:
#   ./proxylanes.sh list <count> <cycle>
#   ./proxylanes.sh one <worker_id> <cycle>

set -euo pipefail

PROXY_SCHEME="${PROXY_SCHEME:-http}"
PROXY_HOST="${PROXY_HOST:-}"
PROXY_PORT="${PROXY_PORT:-}"
PROXY_USER_PREFIX="${PROXY_USER_PREFIX:-}"
PROXY_PASS="${PROXY_PASS:-}"
SESSION_SEP="${SESSION_SEP:-_session-}"

# Deduplicate exit IPs across parallel workers within the same cycle
VERIFY_PARALLEL_UNIQUE="${VERIFY_PARALLEL_UNIQUE:-1}"
IP_CHECK_URL="${IP_CHECK_URL:-https://api.ipify.org}"
IP_CHECK_TIMEOUT="${IP_CHECK_TIMEOUT:-8}"
IP_CHECK_CONCURRENCY="${IP_CHECK_CONCURRENCY:-25}"
MAX_IP_RETRIES="${MAX_IP_RETRIES:-5}"

urlencode() {
  local raw="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -rn --arg v "$raw" '$v|@uri'
  else
    python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$raw"
  fi
}

rand_token() {
  od -An -tx1 -N5 /dev/urandom | tr -d ' \n'
}

build_url() {
  local worker_id="$1"
  local cycle_num="$2"
  local tok sid user_raw enc_user enc_pass

  : "${PROXY_HOST:?PROXY_HOST is required}"
  : "${PROXY_PORT:?PROXY_PORT is required}"
  : "${PROXY_USER_PREFIX:?PROXY_USER_PREFIX is required}"
  : "${PROXY_PASS:?PROXY_PASS is required}"

  tok=$(rand_token)
  sid="c${cycle_num}w${worker_id}t${tok}"
  user_raw="${PROXY_USER_PREFIX}${SESSION_SEP}${sid}"

  enc_user=$(urlencode "$user_raw")
  enc_pass=$(urlencode "$PROXY_PASS")

  printf "%s://%s:%s@%s:%s\n" \
    "$PROXY_SCHEME" "$enc_user" "$enc_pass" "$PROXY_HOST" "$PROXY_PORT"
}

probe_ip() {
  local proxy_url="$1"
  curl -sS --max-time "$IP_CHECK_TIMEOUT" -x "$proxy_url" "$IP_CHECK_URL" 2>/dev/null | tr -d '[:space:]' || true
}

# Generates <count> URLs for <cycle>, re-rolling any worker whose exit IP
# matches another worker already accepted in this same cycle.
generate_cycle_list() {
  local count="$1"
  local cycle_num="$2"
  local -a urls=()
  local -a resolved_ips=()
  local -A seen_ips=()
  local w url ip attempt accepted

  [ "$count" -ge 1 ] || return 0

  for w in $(seq 1 "$count"); do
    url=$(build_url "$w" "$cycle_num")
    urls+=("$url")
    resolved_ips+=("")
  done

  if [ "$VERIFY_PARALLEL_UNIQUE" -eq 1 ]; then
    # First pass: probe all candidate URLs in bounded batches
    local idx=0
    while [ "$idx" -lt "$count" ]; do
      local batch_end=$(( idx + IP_CHECK_CONCURRENCY - 1 ))
      [ "$batch_end" -ge "$count" ] && batch_end=$(( count - 1 ))
      local tmpdir
      tmpdir=$(mktemp -d)

      for i in $(seq "$idx" "$batch_end"); do
        (
          probe_ip "${urls[$i]}" > "$tmpdir/$i"
        ) &
      done
      wait

      for i in $(seq "$idx" "$batch_end"); do
        resolved_ips[$i]=$(cat "$tmpdir/$i")
      done
      rm -rf "$tmpdir"
      idx=$(( batch_end + 1 ))
    done

    # Second pass: resolve collisions sequentially so every parallel worker
    # in this cycle gets a distinct IP (up to MAX_IP_RETRIES per worker)
    for i in $(seq 0 $(( count - 1 ))); do
      ip="${resolved_ips[$i]}"
      accepted=0

      if [ -n "$ip" ] && [ -z "${seen_ips[$ip]:-}" ]; then
        seen_ips["$ip"]=1
        accepted=1
      else
        for _ in $(seq 1 "$MAX_IP_RETRIES"); do
          url=$(build_url "$(( i + 1 ))" "$cycle_num")
          ip=$(probe_ip "$url")
          if [ -n "$ip" ] && [ -z "${seen_ips[$ip]:-}" ]; then
            urls[$i]="$url"
            resolved_ips[$i]="$ip"
            seen_ips["$ip"]=1
            accepted=1
            break
          fi
        done
      fi

      if [ "$accepted" -eq 0 ] && [ -n "$ip" ]; then
        # Fallback if pool retries are exhausted; still keep the minted URL
        urls[$i]="$url"
        echo "WARN: cycle $cycle_num worker $(( i + 1 )) could not find unseen parallel IP after $MAX_IP_RETRIES retries" >&2
      fi
    done
  fi

  printf "%s\n" "${urls[@]}"
}

cmd="${1:-list}"
case "$cmd" in
  list)
    count="${2:-100}"
    cycle="${3:-0}"
    generate_cycle_list "$count" "$cycle"
    ;;
  one)
    worker_id="${2:-1}"
    cycle="${3:-0}"
    build_url "$worker_id" "$cycle"
    ;;
  *)
    echo "Usage: $0 {list <count> <cycle>|one <worker_id> <cycle>}" >&2
    exit 2
    ;;
esac