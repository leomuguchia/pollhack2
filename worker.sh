#!/usr/bin/env bash
set -euo pipefail

CHALLENGE_URL="${CHALLENGE_URL:-https://captcha.ngaosystems.com/challenge}"
MAX_COUNTER="${MAX_COUNTER:-2000000}"
CURL_MAX_TIME="${CURL_MAX_TIME:-90}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-30}"
PROXY="${1:-}"
OUT_CHALLENGE_FILE="${2:-}"

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'

CURL_ARGS=(
  -sS
  --max-time "$CURL_MAX_TIME"
  --connect-timeout "$CURL_CONNECT_TIMEOUT"
  -H "Accept: application/json, text/plain, */*"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/"
  -H "User-Agent: $UA"
)
if [ -n "$PROXY" ]; then
  CURL_ARGS+=(--proxy "$PROXY")
fi

challenge_json=$(curl "${CURL_ARGS[@]}" "$CHALLENGE_URL")
if [ -n "$OUT_CHALLENGE_FILE" ]; then
  printf '%s\n' "$challenge_json" > "$OUT_CHALLENGE_FILE"
fi

python3 - "$challenge_json" "$MAX_COUNTER" <<'PYEOF'
import base64, hashlib, json, sys, time

raw = json.loads(sys.argv[1])
max_counter = int(sys.argv[2])

params = raw.get("parameters", raw)
algorithm = params["algorithm"]
if algorithm != "PBKDF2/SHA-256":
    sys.exit(f"Unsupported ALTCHA algorithm: {algorithm!r}")

cost         = int(params["cost"])
key_length   = int(params.get("keyLength", 32))
salt         = bytes.fromhex(params["salt"])
nonce        = bytes.fromhex(params["nonce"])
key_prefix   = params["keyPrefix"].lower()
counter_mode = params.get("counterMode", "uint32")

prefix_bytes = bytes.fromhex(key_prefix) if len(key_prefix) % 2 == 0 else None
n_prefix     = len(prefix_bytes) if prefix_bytes else 0

t0 = time.perf_counter()
found_counter = -1
found_hex     = None

for counter in range(max_counter):
    if counter_mode == "string":
        password = nonce + str(counter).encode()
    else:
        password = nonce + counter.to_bytes(4, "big")
    dk = hashlib.pbkdf2_hmac("sha256", password, salt, cost, dklen=key_length)
    hit = (dk[:n_prefix] == prefix_bytes) if prefix_bytes else dk.hex().startswith(key_prefix)
    if hit:
        found_counter = counter
        found_hex     = dk.hex()
        break

if found_hex is None:
    sys.exit(f"No solution within {max_counter} iterations (keyPrefix={key_prefix})")

took_ms = round((time.perf_counter() - t0) * 1000, 1)
print(f"[solver] counter={found_counter} took={took_ms}ms", file=sys.stderr)

payload = {
    "challenge": raw,
    "solution": {
        "counter": found_counter,
        "derivedKey": found_hex,
        "time": took_ms,
    },
}
print(base64.b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode())
PYEOF