#!/usr/bin/env bash
# The per-worker vote pipeline.
# Sets: RESULT_STATUS, RESULT_CRED, RESULT_BODY, RESULT_VOTE_ID, RESULT_VOTED_AT

ensure_county_verified() {
  local proxy="$1" cookie_jar="$2" county="$3" dev_id="$4" tmp_dir="$5"

  local visit_status
  visit_status=$(curl -sS --max-time 10 --connect-timeout 5 \
    --proxy "$proxy" -b "$cookie_jar" -c "$cookie_jar" "${COMMON_HEADERS[@]}" \
    -o "$tmp_dir/visit.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/pages/public/$PAGE_ID/visit" \
    -H "Content-Type: application/json" \
    -d "{\"deviceId\":\"$dev_id\"}" 2>"$tmp_dir/visit_curl.err" || true)
  [ -z "$visit_status" ] && visit_status="000"
  if [[ "$visit_status" != "200" && "$visit_status" != "201" ]]; then
    echo "[ensure] FAIL visit: status=${visit_status}" >&2
    return 1
  fi

  local altcha_b64 rc=0
  altcha_b64=$(timeout --signal=TERM --kill-after=10 "$WORKER_SOLVER_TIMEOUT" \
    "$WORKER_SCRIPT" "$proxy" "$tmp_dir/challenge.json" 2>"$tmp_dir/solver.log") || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "[ensure] FAIL solver/worker.sh: exit=${rc}" >&2
    return 1
  fi
  if [ -z "$altcha_b64" ]; then
    echo "[ensure] FAIL solver: empty solution (see $tmp_dir/solver.log)" >&2
    return 1
  fi

  local verify_body verify_status
  verify_body=$(jq -nc --arg c "$county" --arg a "$altcha_b64" '{countyCode:$c, altcha:$a}')
  verify_status=$(curl -sS --max-time 15 --connect-timeout 5 \
    --proxy "$proxy" -b "$cookie_jar" -c "$cookie_jar" "${COMMON_HEADERS[@]}" \
    -o "$tmp_dir/post_verify.json" -w '%{http_code}' \
    -X POST "$API_ROOT/awards/public/county-verification" \
    -H "Content-Type: application/json" \
    -d "$verify_body" 2>"$tmp_dir/verify_curl.err" || true)
  [ -z "$verify_status" ] && verify_status="000"
  if [[ "$verify_status" != "200" && "$verify_status" != "201" ]]; then
    echo "[ensure] FAIL county-verification: status=${verify_status}" >&2
    return 1
  fi
  if ! jq -e --arg c "$county" '.countyCode == $c' "$tmp_dir/post_verify.json" >/dev/null 2>&1; then
    echo "[ensure] FAIL county-verification: countyCode mismatch" >&2
    return 1
  fi

  return 0
}

run_vote_pipeline() {
  local proxy="$1" cookie_jar="$2" county="$3" device_id="$4" tmp_dir="$5"
  RESULT_STATUS="000"
  RESULT_CRED=""
  RESULT_BODY=""
  RESULT_VOTE_ID="-"
  RESULT_VOTED_AT="-"

  local curl_proxy=(
    -sS --max-time 20 --connect-timeout 5
    --proxy "$proxy" -b "$cookie_jar" -c "$cookie_jar" "${COMMON_HEADERS[@]}"
  )

  local cred
  cred=$(curl "${curl_proxy[@]}" -X POST "$BASE/credential" \
    -H 'Content-Type: application/json' \
    -d "{\"deviceId\":\"$device_id\"}" 2>"$tmp_dir/cred_curl.err" \
    | jq -r '.credential // empty' 2>/dev/null || true)
  if [ -z "$cred" ]; then
    RESULT_STATUS="MINT_FAIL"
    return 0
  fi
  RESULT_CRED="$cred"

  local nv_status
  nv_status=$(curl "${curl_proxy[@]}" -o "$tmp_dir/nominee_view.json" -w '%{http_code}' \
    -X POST "$BASE/nominee-view" \
    -H 'Content-Type: application/json' \
    -d "$(jq -nc --arg c "$cred" '{credential:$c}')" 2>"$tmp_dir/nv_curl.err" || true)
  [ -z "$nv_status" ] && nv_status="000"
  if [[ "$nv_status" != "200" && "$nv_status" != "201" ]]; then
    RESULT_STATUS="$nv_status"
    [ "$nv_status" = "000" ] && RESULT_STATUS="NV_TIMEOUT"
    return 0
  fi

  local idem status body
  idem=$(uuidgen)
  status=$(curl "${curl_proxy[@]}" -o "$tmp_dir/vote_body.json" -w '%{http_code}' \
    -X POST "$BASE/vote" \
    -H 'Content-Type: application/json' \
    -H "Idempotency-Key: $idem" \
    -d "{\"recipientId\":\"$RECIPIENT\",\"deviceId\":\"$cred\",\"countyCode\":\"$county\"}" 2>"$tmp_dir/vote_curl.err" || true)
  [ -z "$status" ] && status="000"
  body=$(cat "$tmp_dir/vote_body.json" 2>/dev/null || echo '{}')

  RESULT_STATUS="$status"
  RESULT_BODY="$body"
  if [ "$status" = "201" ]; then
    RESULT_VOTE_ID=$(jq -r '.id // "-"' <<<"$body" 2>/dev/null || echo "-")
    RESULT_VOTED_AT=$(jq -r '.votedAt // "-"' <<<"$body" 2>/dev/null || echo "-")
  fi
  return 0
}

is_rotatable_failure() {
  local status="$1"
  case "$status" in
    429|409|000|NV_TIMEOUT|MINT_FAIL) return 0 ;;
    5??) return 0 ;;
    *) return 1 ;;
  esac
}