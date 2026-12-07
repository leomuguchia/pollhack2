#!/usr/bin/env bash
# curl.sh — replicate the full browser flow with curl, with optional proxy.
# Usage: ./curl.sh [proxy_url]
#   If proxy_url is omitted, uses direct connection (your IP).
#   If provided, all requests go through that proxy.
set -uo pipefail

AWARD_ID="730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
ORIGIN_IP="66.96.83.3"
COUNTY="${COUNTY:-006}"
RECIPIENT="ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
PROXY="${1:-}"
OUT="/tmp/cu-$(date +%s)"; mkdir -p "$OUT"
JAR="$OUT/jar.txt"; : > "$JAR"

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'

COMMON=(
  -H "Accept: application/json, text/plain, */*"
  -H "Accept-Language: en-US,en;q=0.9"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/vote/public/${AWARD_ID}?view=nominees&pageToken=eop-psara2026&countyCode=${COUNTY}"
  -H "Sec-Fetch-Dest: empty"
  -H "Sec-Fetch-Mode: cors"
  -H "Sec-Fetch-Site: same-origin"
  -H "Sec-CH-UA: \"Google Chrome\";v=\"156\", \"Chromium\";v=\"156\", \"Not_A Brand\";v=\"24\""
  -H "Sec-CH-UA-Mobile: ?0"
  -H "Sec-CH-UA-Platform: \"Linux\""
  -H "User-Agent: $UA"
)
CURL=(curl -sS --max-time 180 --connect-timeout 30 -b "$JAR" -c "$JAR"
      --resolve "psara.awardpath.io:443:${ORIGIN_IP}" "${COMMON[@]}")
[ -n "$PROXY" ] && CURL+=(--proxy "$PROXY")

step() { echo ""; echo "=== $1 ==="; }

step "page load (HTML)"
"${CURL[@]}" \
  -H "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" \
  -H "Sec-Fetch-Dest: document" -H "Sec-Fetch-Mode: navigate" -H "Sec-Fetch-Site: none" \
  -H "Upgrade-Insecure-Requests: 1" \
  -o "$OUT/page.html" -w 'page: %{http_code}\n' \
  "https://psara.awardpath.io/vote/public/${AWARD_ID}?view=nominees&pageToken=eop-psara2026&countyCode=${COUNTY}"

step "visit"
DEVICE=$(uuidgen 2>/dev/null || python3 -c "import uuid;print(uuid.uuid4())")
"${CURL[@]}" -X POST -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE\"}" \
  -o "$OUT/visit.json" -w 'visit: %{http_code}\n' \
  "https://psara.awardpath.io/api/awards/pages/public/eop-psara2026/visit"
cat "$OUT/visit.json"; echo

step "challenge"
"${CURL[@]}" \
  -o "$OUT/challenge.json" -w 'challenge: %{http_code}\n' \
  "https://psara.awardpath.io/api/awards/public/county-verification/challenge?countyCode=${COUNTY}"
cat "$OUT/challenge.json"; echo

step "credential"
"${CURL[@]}" -X POST -H "Content-Type: application/json" \
  -d "{\"deviceId\":\"$DEVICE\"}" \
  -o "$OUT/cred.json" -w 'credential: %{http_code}\n' \
  "https://psara.awardpath.io/api/awards/public/${AWARD_ID}/credential"
cat "$OUT/cred.json"; echo
CRED=$(jq -r '.credential // empty' "$OUT/cred.json" 2>/dev/null || true)
echo "cred: ${CRED:0:40}..."

step "nominee-view"
"${CURL[@]}" -X POST -H "Content-Type: application/json" \
  -d "{\"credential\":\"$CRED\"}" \
  -o "$OUT/nv.json" -w 'nominee-view: %{http_code}\n' \
  "https://psara.awardpath.io/api/awards/public/${AWARD_ID}/nominee-view"
cat "$OUT/nv.json"; echo

step "vote"
IDEM=$(uuidgen 2>/dev/null || python3 -c "import uuid;print(uuid.uuid4())")
"${CURL[@]}" -X POST -H "Content-Type: application/json" \
  -H "Idempotency-Key: $IDEM" \
  -d "{\"recipientId\":\"$RECIPIENT\",\"deviceId\":\"$CRED\",\"countyCode\":\"${COUNTY}\"}" \
  -o "$OUT/vote.json" -w 'vote: %{http_code}\n' \
  "https://psara.awardpath.io/api/awards/public/${AWARD_ID}/vote"
cat "$OUT/vote.json"; echo

echo ""
echo "=== final jar ==="
grep -v '^#' "$JAR" || echo "  (empty)"
echo ""
echo "outputs: $OUT"