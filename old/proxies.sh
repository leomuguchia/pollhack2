#!/usr/bin/env bash
set -euo pipefail

TARGET_LIVE=150
CHECK_URL="http://api.ipify.org"
RAW_FILE="./raw_proxies.txt"
LIVE_FILE="./live_150.txt"
LOCK_FILE="${LIVE_FILE}.lock"

# 1. Fetch lists and normalize bare ip:port -> http://ip:port
{
  curl -fsS --max-time 10 "https://api.proxyscrape.com/v4/free-proxy-list/get?request=display_proxies&proxy_format=protocolipport&format=text" || true
  curl -fsS --max-time 10 "https://cdn.jsdelivr.net/gh/proxyscrape/free-proxy-list@main/proxies/protocols/http/data.txt" || true
  curl -fsS --max-time 10 "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/http/data.txt" || true
  curl -fsS --max-time 10 "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/socks5/data.txt" || true
} \
  | tr -d '\r' \
  | awk '
      /^[a-z0-9]+:\/\/[^[:space:]]+$/ { print $0; next }
      /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/ { print "http://" $0; next }
    ' \
  | sort -u \
  | shuf > "$RAW_FILE"

RAW_COUNT=$(wc -l < "$RAW_FILE")
echo "Scraped $RAW_COUNT unique candidate proxies into $RAW_FILE"
(( RAW_COUNT > 0 ))

: > "$LIVE_FILE"
rm -f "$LOCK_FILE"

check_one() {
  local proxy="$1"
  local current_count

  current_count=$(wc -l < "$LIVE_FILE" 2>/dev/null || echo 0)
  [ "$current_count" -ge "$TARGET_LIVE" ] && return 0

  if curl -fsS \
    --proxy "$proxy" \
    --ipresolve v4 \
    --connect-timeout 3 \
    --max-time 4 \
    -o /dev/null \
    "$CHECK_URL" >/dev/null 2>&1; then
    (
      flock -x 200
      current_count=$(wc -l < "$LIVE_FILE" 2>/dev/null || echo 0)
      if [ "$current_count" -lt "$TARGET_LIVE" ]; then
        echo "$proxy" >> "$LIVE_FILE"
      fi
    ) 200>"$LOCK_FILE"
  fi
}

export -f check_one
export LIVE_FILE TARGET_LIVE CHECK_URL LOCK_FILE

xargs -n 1 -P 30 bash -c 'check_one "$1"' _ < "$RAW_FILE"
rm -f "$LOCK_FILE"

LIVE_COUNT=$(wc -l < "$LIVE_FILE")
echo "Collected $LIVE_COUNT live proxies in $LIVE_FILE"