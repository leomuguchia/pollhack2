#!/usr/bin/env bash
# Shared NGAO challenge fetch (one per cycle). Direct or via NGAO_FETCH_PROXY.

# Fetch one challenge, write to file. Returns 0 on success, 1 on failure.
ngao_fetch_cycle_challenge() {
  local cycle="$1"
  local outfile="$OUTDIR/workers/challenge_cycle_${cycle}.json"
  local args=(
    -sS --max-time 20 --connect-timeout 10
    -H "Accept: application/json, text/plain, */*"
    -H "Origin: https://psara.awardpath.io"
    -H "Referer: https://psara.awardpath.io/"
    -H "User-Agent: $UA"
  )
  if [ -n "${NGAO_FETCH_PROXY:-}" ]; then
    args+=(--proxy "$NGAO_FETCH_PROXY")
    echo ">>> Cycle ${cycle}: NGAO fetch via ${NGAO_FETCH_PROXY}" >&2
  else
    echo ">>> Cycle ${cycle}: NGAO fetch direct" >&2
  fi
  if ! curl "${args[@]}" "$CHALLENGE_URL" > "$outfile" 2>/dev/null; then
    rm -f "$outfile"; return 1
  fi
  [ -s "$outfile" ] || { rm -f "$outfile"; return 1; }
  echo ">>> Cycle ${cycle}: challenge $(wc -c < "$outfile") bytes" >&2
  return 0
}

ngao_challenge_expires_at() {
  local file="$1"
  python3 - "$file" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    e = d.get("parameters", d).get("expiresAt") or d.get("expiresAt")
    print(int(e) if e else 0)
except Exception:
    print(0)
PYEOF
}