#!/usr/bin/env bash
set -euo pipefail

CHALLENGE_URL="${CHALLENGE_URL:-https://captcha.ngaosystems.com/challenge}"
MAX_COUNTER="${MAX_COUNTER:-200000}"
CURL_MAX_TIME="${CURL_MAX_TIME:-30}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-10}"
SOLVER_DEADLINE_SECONDS="${SOLVER_DEADLINE_SECONDS:-25}"
NGAO_VIA_PROXY="${NGAO_VIA_PROXY:-1}"
PROXY="${1:-}"
OUT_CHALLENGE_FILE="${2:-}"

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
BASE_HEADERS=(
  -sS --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT"
  -H "Accept: application/json, text/plain, */*"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/"
  -H "User-Agent: $UA"
)

# 1) Use pre-fetched challenge if provided via env (vote.sh bootstraps one per run)
if [ -n "${CHALLENGE_INPUT_FILE:-}" ] && [ -s "$CHALLENGE_INPUT_FILE" ]; then
  challenge_json=$(cat "$CHALLENGE_INPUT_FILE")
  echo "[worker] challenge: from shared file ${CHALLENGE_INPUT_FILE}" >&2
else
  CHALLENGE_ARGS=( "${BASE_HEADERS[@]}" )
  if [ "$NGAO_VIA_PROXY" = "1" ] && [ -n "$PROXY" ]; then
    CHALLENGE_ARGS+=(--proxy "$PROXY")
    echo "[worker] challenge fetch: via proxy ${PROXY}" >&2
  else
    echo "[worker] challenge fetch: direct (local IP)" >&2
  fi
  rc=0
  if ! challenge_json=$(curl "${CHALLENGE_ARGS[@]}" "$CHALLENGE_URL" 2>"${OUT_CHALLENGE_FILE:-/dev/null}.fetch.err"); then
    rc=$?
    echo "[worker] ERROR: challenge fetch failed (curl exit $rc)" >&2
    exit 1
  fi
  [ -n "$challenge_json" ] || { echo "[worker] ERROR: empty challenge" >&2; exit 1; }
fi

if [ -n "$OUT_CHALLENGE_FILE" ]; then
  printf '%s\n' "$challenge_json" > "$OUT_CHALLENGE_FILE"
fi

python3 - "$challenge_json" "$MAX_COUNTER" "$SOLVER_DEADLINE_SECONDS" <<'PYEOF'
import base64, hashlib, json, os, sys, time

raw = json.loads(sys.argv[1])
max_counter = int(sys.argv[2])
deadline_s = float(sys.argv[3])
params = raw.get("parameters", raw)

if params["algorithm"] != "PBKDF2/SHA-256":
    sys.exit(f"Unsupported ALTCHA algorithm: {params['algorithm']!r}")

cost         = int(params["cost"])
key_length   = int(params.get("keyLength", 32))
salt         = bytes.fromhex(params["salt"])
nonce        = bytes.fromhex(params["nonce"])
key_prefix   = params["keyPrefix"].strip().lower()
counter_mode = params.get("counterMode", "uint32")

phl = len(key_prefix)
expected = 16 ** phl if phl <= 10 else float("inf")
route = "proxy" if os.environ.get("NGAO_VIA_PROXY", "1") == "1" else "direct"
print(f"[solver] route={route} cost={cost} keyLength={key_length} "
      f"keyPrefix={key_prefix!r} ({phl} hex chars) counterMode={counter_mode} "
      f"expected_iters≈{expected}", file=sys.stderr)

if expected > max_counter:
    sys.exit(f"Unsovlable: keyPrefix {key_prefix!r} implies ~{expected} iters > max_counter={max_counter}")
if cost > 5_000_000:
    sys.exit(f"Unsovlable: cost={cost} too high")

if phl % 2 == 0:
    prefix_bytes = bytes.fromhex(key_prefix); n_prefix = len(prefix_bytes); mode = "bytes"
else:
    prefix_bytes = None; n_prefix = 0; mode = "hex"

t0 = time.perf_counter(); deadline = t0 + deadline_s
found_counter = -1; found_hex = None; iters = 0

for counter in range(max_counter):
    iters = counter + 1
    if iters % 64 == 0 and time.perf_counter() > deadline:
        sys.exit(f"Deadline {deadline_s}s exceeded at counter={counter} "
                 f"(cost={cost}, keyPrefix={key_prefix!r})")

    pw = nonce + (str(counter).encode() if counter_mode == "string"
                  else counter.to_bytes(4, "big"))
    dk = hashlib.pbkdf2_hmac("sha256", pw, salt, cost, dklen=key_length)
    hit = (dk[:n_prefix] == prefix_bytes) if mode == "bytes" else dk.hex().startswith(key_prefix)
    if hit:
        found_counter = counter; found_hex = dk.hex(); break

took_ms = round((time.perf_counter() - t0) * 1000, 1)
if found_hex is None:
    sys.exit(f"No solution in {iters} iters ({took_ms}ms; cost={cost}, keyPrefix={key_prefix!r})")

print(f"[solver] counter={found_counter} took={took_ms}ms iterations={iters}", file=sys.stderr)
payload = {"challenge": raw, "solution": {"counter": found_counter, "derivedKey": found_hex, "time": took_ms}}
print(base64.b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode())
PYEOF