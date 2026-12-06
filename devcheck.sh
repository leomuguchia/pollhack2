#!/usr/bin/env bash
# devcheck.sh — passive reconnaissance for dev/staging subdomains, exposed files,
# and misconfigurations on psara.awardpath.io and its parent domain.
# No port scanning, no fuzzing. Only DNS lookups, certificate transparency,
# and HTTP HEAD/GET on known paths.

set -uo pipefail

DOMAIN="awardpath.io"
TARGET="psara.awardpath.io"
OUTDIR="devcheck"
mkdir -p "$OUTDIR"

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
MAX_TIME=10

# ============================================================
# 1. DNS subdomain enumeration
# ============================================================
echo "=== 1. DNS subdomain enumeration ===" | tee "$OUTDIR/1_dns.txt"
SUBS=(dev staging stage test beta preview sandbox qa uat api-dev api-staging admin internal
      app web www2 old legacy prod production demo trial alpha penta
      psara-dev psara-staging psara-test psara-api psara-admin)

for sub in "${SUBS[@]}"; do
  for base in "$TARGET" "$DOMAIN"; do
    if [[ "$base" == "$TARGET" ]]; then
      host="$sub.$TARGET"
    else
      host="$sub.$DOMAIN"
    fi
    ip=$(dig +short "$host" A 2>/dev/null | head -1)
    if [ -n "$ip" ]; then
      echo "  $host → $ip"
      echo "$host $ip" >> "$OUTDIR/1_dns.txt"
    fi
  done
done
echo ""

# ============================================================
# 2. Certificate transparency (crt.sh)
# ============================================================
echo "=== 2. Certificate transparency (crt.sh) ===" | tee "$OUTDIR/2_crt.txt"
for base in "$TARGET" "$DOMAIN"; do
  echo "  querying crt.sh for *.$base ..."
  curl -sS --max-time 30 "https://crt.sh/?q=%25.$base&output=json" 2>/dev/null \
    | jq -r '.[].name_value' 2>/dev/null | sort -u | head -100 \
    | tee -a "$OUTDIR/2_crt.txt"
  echo ""
done
echo ""

# ============================================================
# 3. JS bundle URL extraction (from the prod page)
# ============================================================
echo "=== 3. JS bundle URLs on prod page ===" | tee "$OUTDIR/3_js.txt"
curl -sS --max-time 30 "https://$TARGET/" 2>/dev/null \
  | grep -oE '(src|href)="[^"]+\.js[^"]*"' | sed 's/^[^"]*"//;s/"$//' \
  | sort -u | head -20 | tee -a "$OUTDIR/3_js.txt"

# Fetch the main chunk and look for hardcoded API URLs
echo "  -- extracting non-prod URLs from JS chunks --" | tee -a "$OUTDIR/3_js.txt"
for js in $(grep -oE '/_next/static/[^"]+\.js' "$OUTDIR/3_js.txt" | sort -u | head -5); do
  curl -sS --max-time 20 "https://$TARGET$js" 2>/dev/null \
    | grep -oE 'https?://[a-zA-Z0-9.-]+' | sort -u \
    | grep -vE "(psara\.$DOMAIN|$DOMAIN|github\.com|fonts\.google|cloudflare)" \
    | head -10 | tee -a "$OUTDIR/3_js.txt"
done
echo ""

# ============================================================
# 4. Exposed files (.env, .git, config)
# ============================================================
echo "=== 4. Exposed files ===" | tee "$OUTDIR/4_files.txt"
PATHS=(
  .env .env.local .env.production .env.development .env.staging
  .git/config .git/HEAD .git/index .git/logs/HEAD
  package.json package-lock.json pnpm-lock.yaml yarn.lock
  next.config.js next.config.mjs next.config.ts
  .next/BUILD_ID _next/static/development/_devPagesManifest.json
  .DS_Store .htaccess web.config
  robots.txt sitemap.xml .well-known/security.txt
  server-status server-info phpinfo.php
  .aws/credentials .ssh/id_rsa
  Dockerfile docker-compose.yml
)

for path in "${PATHS[@]}"; do
  code=$(curl -sS --max-time "$MAX_TIME" -o /dev/null -w '%{http_code}' \
    -A "$UA" "https://$TARGET/$path" 2>/dev/null || echo "000")
  size=$(curl -sS --max-time "$MAX_TIME" -o /dev/null -w '%{size_download}' \
    -A "$UA" "https://$TARGET/$path" 2>/dev/null || echo "0")
  if [ "$code" = "200" ] && [ "$size" -gt 0 ]; then
    echo "  [EXPOSED] /$path → HTTP $code, $size bytes"
    echo "EXPOSED: /$path ($code, $size bytes)" >> "$OUTDIR/4_files.txt"
  elif [ "$code" = "403" ]; then
    echo "  [BLOCKED] /$path → HTTP 403"
    echo "BLOCKED: /$path (403)" >> "$OUTDIR/4_files.txt"
  fi
done
echo ""

# ============================================================
# 5. CORS misconfiguration
# ============================================================
echo "=== 5. CORS preflight check ===" | tee "$OUTDIR/5_cors.txt"
for origin in "https://dev.$TARGET" "https://evil.com" "null"; do
  echo "  Origin: $origin"
  curl -sS --max-time "$MAX_TIME" -X OPTIONS \
    -H "Origin: $origin" \
    -H "Access-Control-Request-Method: POST" \
    -i "https://$TARGET/api/awards/public/county-verification" 2>/dev/null \
    | grep -iE "access-control-allow-(origin|credentials)" \
    | sed 's/^/    /' | tee -a "$OUTDIR/5_cors.txt"
done
echo ""

# ============================================================
# 6. Security headers
# ============================================================
echo "=== 6. Security headers on prod ===" | tee "$OUTDIR/6_headers.txt"
curl -sS --max-time "$MAX_TIME" -I "https://$TARGET/" 2>/dev/null \
  | grep -iE "^(server|strict-transport|x-frame|x-content-type|content-security|x-xss|referrer-policy|permissions-policy|x-powered-by|cf-|via):" \
  | tee -a "$OUTDIR/6_headers.txt"
echo ""

# ============================================================
# 7. Dev/staging host reachability (HEAD only)
# ============================================================
echo "=== 7. Dev/staging host reachability ===" | tee "$OUTDIR/7_hosts.txt"
if [ -s "$OUTDIR/1_dns.txt" ]; then
  while read -r host ip; do
    code=$(curl -sS --max-time "$MAX_TIME" -o /dev/null -w '%{http_code}' \
      -A "$UA" "https://$host/" 2>/dev/null || echo "000")
    echo "  $host ($ip) → HTTP $code"
    echo "$host $ip $code" >> "$OUTDIR/7_hosts.txt"
  done < "$OUTDIR/1_dns.txt"
else
  echo "  no subdomains found in step 1" | tee -a "$OUTDIR/7_hosts.txt"
fi
echo ""

# ============================================================
# 8. API endpoint reachability on dev hosts (if any)
# ============================================================
echo "=== 8. API reachability on dev hosts ===" | tee "$OUTDIR/8_api.txt"
if [ -s "$OUTDIR/1_dns.txt" ]; then
  while read -r host ip; do
    code=$(curl -sS --max-time "$MAX_TIME" -o /dev/null -w '%{http_code}' \
      -A "$UA" -X POST "https://$host/api/awards/public/county-verification" \
      -H 'Content-Type: application/json' -d '{}' 2>/dev/null || echo "000")
    echo "  $host /api → HTTP $code"
    echo "$host /api $code" >> "$OUTDIR/8_api.txt"
  done < "$OUTDIR/1_dns.txt"
else
  echo "  no subdomains to test" | tee -a "$OUTDIR/8_api.txt"
fi
echo ""

# ============================================================
# SUMMARY
# ============================================================
echo "============================================="
echo "SUMMARY"
echo "============================================="
echo "Subdomains found:   $(wc -l < "$OUTDIR/1_dns.txt" 2>/dev/null || echo 0)"
echo "CT log entries:     $(wc -l < "$OUTDIR/2_crt.txt" 2>/dev/null || echo 0)"
echo "Exposed files:      $(grep -c '^EXPOSED' "$OUTDIR/4_files.txt" 2>/dev/null || echo 0)"
echo "Blocked files:      $(grep -c '^BLOCKED' "$OUTDIR/4_files.txt" 2>/dev/null || echo 0)"
echo "CORS headers:       $(wc -l < "$OUTDIR/5_cors.txt" 2>/dev/null || echo 0)"
echo "Reachable hosts:    $(grep -cE '→ HTTP [23]' "$OUTDIR/7_hosts.txt" 2>/dev/null || echo 0)"
echo "Reachable APIs:     $(grep -cE '/api → HTTP [23]' "$OUTDIR/8_api.txt" 2>/dev/null || echo 0)"
echo ""
echo "All results in: $OUTDIR/"
echo ""
echo "=== KEY FINDINGS ==="
grep -E "EXPOSED:" "$OUTDIR/4_files.txt" 2>/dev/null || echo "  no exposed files"
echo ""
if [ -s "$OUTDIR/7_hosts.txt" ]; then
  echo "Reachable dev/staging hosts:"
  grep -E '→ HTTP [23]' "$OUTDIR/7_hosts.txt" 2>/dev/null || echo "  none"
fi
if [ -s "$OUTDIR/8_api.txt" ]; then
  echo "Reachable dev APIs:"
  grep -E '/api → HTTP [23]' "$OUTDIR/8_api.txt" 2>/dev/null || echo "  none"
fi