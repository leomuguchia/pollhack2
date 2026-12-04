#!/usr/bin/env bash
# Per-worker port selection, cooldown, rotation, and per-cycle claims.

_port_pool_dir() { echo "$OUTDIR/workers"; }
_port_cooldown_file()  { echo "$(_port_pool_dir)/port_cooldown.txt"; }
_port_expiry_file()    { echo "$(_port_pool_dir)/port_cooldown_expiry.txt"; }
_claimed_ports_file()  { echo "$(_port_pool_dir)/ports_claimed_cycle.txt"; }

# --- Cooldown (failed ports, time-based) ---
prune_port_cooldowns() {
  local expiry_file; expiry_file="$(_port_expiry_file)"
  [ -f "$expiry_file" ] || { : > "$(_port_cooldown_file)"; return 0; }
  local now; now=$(date +%s)
  local tmp; tmp=$(mktemp)
  awk -v now="$now" '$2 > now' "$expiry_file" > "$tmp"
  mv "$tmp" "$expiry_file"
  awk '{print $1}' "$expiry_file" > "$(_port_cooldown_file)"
}

is_port_cooled() {
  grep -qx "$1" "$(_port_cooldown_file)" 2>/dev/null
}

mark_port_failed() {
  local port="$1"
  is_port_cooled "$port" && return 0
  local expiry=$(( $(date +%s) + PORT_COOLDOWN_SECONDS ))
  echo "$port" >> "$(_port_cooldown_file)"
  echo "$port $expiry" >> "$(_port_expiry_file)"
}

ports_usable_count() {
  local total="${#TOR_PORTS[@]}"
  local cooled=0
  [ -f "$(_port_cooldown_file)" ] && cooled=$(wc -l < "$(_port_cooldown_file)")
  echo $(( total - cooled ))
}

# --- Per-cycle claims (prevent two workers picking the same port) ---
reset_cycle_claims() {
  : > "$(_claimed_ports_file)"
}

is_port_claimed() {
  grep -qx "$1" "$(_claimed_ports_file)" 2>/dev/null
}

claim_port() {
  echo "$1" >> "$(_claimed_ports_file)"
}

# --- Selection ---
pick_port() {
  local w="$1"
  local port_count="${#TOR_PORTS[@]}"
  local primary_idx=$(( (w - 1) % port_count ))
  local primary="${TOR_PORTS[$primary_idx]}"

  # Prefer primary if not cooled and not claimed
  if ! is_port_cooled "$primary" && ! is_port_claimed "$primary"; then
    claim_port "$primary"; echo "$primary"; return 0
  fi

  # Scan for first free port
  local i p
  for i in $(seq 0 $((port_count - 1))); do
    p="${TOR_PORTS[$(( (primary_idx + i) % port_count ))]}"
    if ! is_port_cooled "$p" && ! is_port_claimed "$p"; then
      claim_port "$p"; echo "$p"; return 0
    fi
  done

  # All ports taken — degrade to primary anyway
  echo "$primary"
}