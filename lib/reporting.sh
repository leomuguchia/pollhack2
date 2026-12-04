#!/usr/bin/env bash
# Summary + exit classification.

classify_exits() {
  local out="$OUTDIR/exit_classification.tsv"
  printf "port\texit_ip\tchallenge_status\n" > "$out"
  local pids=() p
  echo ">>> Classifying ${#TOR_PORTS[@]} exits ..." >&2
  for p in "${TOR_PORTS[@]}"; do
    (
      local ip status
      ip=$(curl -sS --max-time 10 --socks5-hostname "127.0.0.1:${p}" \
        https://api.ipify.org 2>/dev/null || true)
      [ -z "$ip" ] && ip="unknown"
      status=$(curl -sS --max-time 15 --socks5-hostname "127.0.0.1:${p}" \
        -o /dev/null -w '%{http_code}' "$CHALLENGE_URL" 2>/dev/null || true)
      [ -z "$status" ] && status="000"
      printf "%s\t%s\t%s\n" "$p" "$ip" "$status" >> "$out"
    ) &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "$pid" || true; done
  echo ">>> Exit classification:" >&2
  awk -F'\t' 'NR>1 {c[$3]++} END {for (k in c) printf "    status %s: %d\n", k, c[k]}' "$out" >&2
}

print_final_report() {
  local accepted="$1" total_logged="$2" elapsed="$3"
  echo
  echo "=== DONE: $accepted accepted ($total_logged runs in ${elapsed}s) ==="
  echo "summary: $OUTDIR/summary.tsv"

  [ -f "$OUTDIR/exit_classification.tsv" ] || return 0
  local blocked gap unusable
  blocked=$(awk -F'\t' 'NR>1 && $3=="429"' "$OUTDIR/exit_classification.tsv" | wc -l)
  gap=$(awk -F'\t' 'NR>1 && $3=="200"' "$OUTDIR/exit_classification.tsv" | wc -l)
  unusable=$(awk -F'\t' 'NR>1 && $3!="200" && $3!="429"' "$OUTDIR/exit_classification.tsv" | wc -l)
  echo
  echo "=== EXIT CLASSIFICATION ==="
  echo "  gap (200, unblocked):  $gap"
  echo "  blocked (429):         $blocked"
  echo "  unusable/other:        $unusable"
  if [ "$gap" -gt 0 ]; then
    echo
    echo "  Unblocked exit IPs (report to dev team):"
    awk -F'\t' 'NR>1 && $3=="200" {print "    " $2 "  (port " $1 ")"}' "$OUTDIR/exit_classification.tsv"
  fi
}