#!/usr/bin/env bash
# Shared config, helpers. Source-only, no top-level execution.

# ================== CONFIG ==================
N="${N:-2000}"
API_ROOT="${API_ROOT:-https://psara.awardpath.io/api}"
PAGE_ID="${PAGE_ID:-eop-psara2026}"
AWARD_ID="${AWARD_ID:-730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d}"
BASE="${BASE:-$API_ROOT/awards/public/$AWARD_ID}"
export CHALLENGE_URL="${CHALLENGE_URL:-https://captcha.ngaosystems.com/challenge}"
export MAX_COUNTER="${MAX_COUNTER:-200000}"
export SOLVER_DEADLINE_SECONDS="${SOLVER_DEADLINE_SECONDS:-25}"
export NGAO_VIA_PROXY="${NGAO_VIA_PROXY:-1}"
RECIPIENT="${RECIPIENT:-ba2de7fc-b2fa-4f44-ad11-d33c191ae202}"

COUNTIES=("006" "009" "019" "021" "046" "015" "017" "025" "027" "029" "031" "033" "035" "037" "039" "041" "043" "045" "047")
# Export as newline-separated scalar so bash -c subshells can see it (bash -c drops arrays).
COUNTIES_STR="$(printf '%s\n' "${COUNTIES[@]}")"
export COUNTIES_STR

OUTDIR="${OUTDIR:-votes}"

# Resolve SCRIPT_DIR for absolute WORKER_SCRIPT path
SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
WORKER_SCRIPT="${WORKER_SCRIPT:-$SCRIPT_DIR/worker.sh}"

CURL_MAX_TIME="${CURL_MAX_TIME:-30}"
export CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-10}"
PACE_SECONDS="${PACE_SECONDS:-10}"
MAX_CONSECUTIVE_FAILS="${MAX_CONSECUTIVE_FAILS:-3}"
STAGGER_MAX_SECONDS="${STAGGER_MAX_SECONDS:-3}"
export WORKER_SOLVER_TIMEOUT="${WORKER_SOLVER_TIMEOUT:-30}"
export WORKER_HARD_CAP="${WORKER_HARD_CAP:-90}"

ROTATE_ON_FAILURE="${ROTATE_ON_FAILURE:-1}"
MAX_ROTATIONS_PER_STEP="${MAX_ROTATIONS_PER_STEP:-1}"
PORT_COOLDOWN_SECONDS="${PORT_COOLDOWN_SECONDS:-300}"
MAX_429_BEFORE_DISABLE="${MAX_429_BEFORE_DISABLE:-1}"

TORLANES_START_PORT="${TORLANES_START_PORT:-${START_PORT:-9050}}"
TORLANES_WAIT_SECONDS="${TORLANES_WAIT_SECONDS:-60}"
TOR_PORTS=()

UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36'
COMMON_HEADERS=(
  -H "Accept: application/json, text/plain, */*"
  -H "Origin: https://psara.awardpath.io"
  -H "Referer: https://psara.awardpath.io/"
  -H "User-Agent: $UA"
)

# ================== COLORS ==================
if [ -t 2 ]; then
  C_RESET=$'\033[0m'; C_GREEN=$'\033[32m'; C_RED=$'\033[31m'
  C_YELLOW=$'\033[33m'; C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'
  C_CYAN=$'\033[36m'
else
  C_RESET=""; C_GREEN=""; C_RED=""; C_YELLOW=""; C_DIM=""; C_BOLD=""; C_CYAN=""
fi
export C_RESET C_GREEN C_RED C_YELLOW C_DIM C_BOLD C_CYAN

# ================== HELPERS ==================
uuidgen() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null && return
  command -v powershell >/dev/null 2>&1 && \
    powershell -NoProfile -Command "[guid]::NewGuid().ToString()" 2>/dev/null | tr -d '\r' && return
  command -v python3 >/dev/null 2>&1 && \
    python3 -c "import uuid; print(uuid.uuid4())" 2>/dev/null && return
  openssl rand -hex 16 | sed 's/\(........\)\(....\)\(....\)\(....\)\(............\)/\1-\2-\3-\4-\5/'
}

log_info()  { printf "%s\n" "  ${C_DIM}│${C_RESET} $*" >&2; }
log_ok()    { printf "%s\n" "  ${C_DIM}│${C_RESET} ${C_GREEN}$*${C_RESET}" >&2; }
log_warn()  { printf "%s\n" "  ${C_DIM}│${C_RESET} ${C_YELLOW}$*${C_RESET}" >&2; }
log_err()   { printf "%s\n" "  ${C_DIM}│${C_RESET} ${C_RED}$*${C_RESET}" >&2; }
log_banner() { printf "%s\n" $'\033[1;36m'"$*"$'\033[0m' >&2; }