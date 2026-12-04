#!/usr/bin/env bash
# Discover torlanes ports; no top-level execution.

torlanes_status_short() {
  if command -v torlanes >/dev/null 2>&1; then
    torlanes status -s 2>/dev/null && return 0
    if sudo -n true >/dev/null 2>&1; then
      sudo torlanes status -s 2>/dev/null && return 0
    fi
  fi
  return 1
}

wait_for_torlanes_ready() {
  local max_wait="$1" elapsed=0 status_line=""
  command -v torlanes >/dev/null 2>&1 || {
    echo "ERROR: 'torlanes' CLI not found in PATH." >&2; exit 1; }
  while [ "$elapsed" -lt "$max_wait" ]; do
    if status_line="$(torlanes_status_short)"; then
      echo ">>> torlanes ready: ${status_line}" >&2
      return 0
    fi
    sleep 2; elapsed=$(( elapsed + 2 ))
  done
  echo "ERROR: torlanes not ready within ${max_wait}s (last: ${status_line:-unavailable})." >&2
  exit 1
}

load_torlanes_ports() {
  local status_line active_count end_port
  status_line="$(torlanes_status_short)"
  active_count="$(grep -oE '[0-9]+/[0-9]+' <<<"$status_line" | head -1 | cut -d/ -f1)"
  if ! [[ "$active_count" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: unable to parse active count from torlanes status: '${status_line}'" >&2
    exit 1
  fi
  end_port=$(( TORLANES_START_PORT + active_count - 1 ))
  mapfile -t TOR_PORTS < <(seq "$TORLANES_START_PORT" "$end_port")
  echo ">>> Using ${active_count} torlanes ports: ${TORLANES_START_PORT}-${end_port}" >&2
}