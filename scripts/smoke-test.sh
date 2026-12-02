#!/usr/bin/env bash
# Smoke test against a deployed environment.
#
#   BASE_URL=https://... EXPECTED_VERSION=<git sha> ./scripts/smoke-test.sh          # read-only checks
#   ... API_KEY_SECRET_ID=payments/staging/api-key ./scripts/smoke-test.sh --write    # + creates one test payment
#
# CURL_INSECURE=1 skips TLS verification (only for the self-signed demo certificate).
set -euo pipefail

: "${BASE_URL:?BASE_URL is required}"
WRITE=0
[[ "${1:-}" == "--write" ]] && WRITE=1

CURL=(curl --silent --show-error --max-time 10 --proto '=https' --tlsv1.2)
[[ "${CURL_INSECURE:-0}" == "1" ]] && CURL+=(--insecure)

fail() { echo "SMOKE FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

# 1. Health, and the new version is the one answering. The ALB keeps routing to
#    old tasks for a short while after a deploy, so retry for up to ~3 minutes.
for attempt in $(seq 1 36); do
  body=$("${CURL[@]}" "$BASE_URL/health" || true)
  version=$(printf '%s' "$body" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
  if [[ -n "$body" && ( -z "${EXPECTED_VERSION:-}" || "$version" == "${EXPECTED_VERSION}" ) ]]; then
    pass "GET /health -> $body"
    break
  fi
  [[ $attempt -eq 36 ]] && fail "health/version check: got '$body', expected version '${EXPECTED_VERSION:-any}'"
  sleep 5
done

# 2. HTTP redirects to HTTPS.
http_url="http://${BASE_URL#https://}/health"
code=$(curl --silent --output /dev/null --max-time 10 --write-out '%{http_code}' "$http_url" || true)
[[ "$code" == "301" ]] || fail "expected 301 from $http_url, got $code"
pass "HTTP -> HTTPS redirect"

# 3. Unauthenticated write is refused (safe in production: nothing is stored).
code=$("${CURL[@]}" --output /dev/null --write-out '%{http_code}' -X POST "$BASE_URL/payments" \
  -H 'content-type: application/json' -H "Idempotency-Key: smoke-noauth-$RANDOM" \
  -d '{"amountMinor":100,"currency":"USD"}')
[[ "$code" == "401" ]] || fail "expected 401 without API key, got $code"
pass "POST /payments without API key -> 401"

if [[ $WRITE -eq 0 ]]; then
  echo "read-only smoke test passed"
  exit 0
fi

# 4. Write path (staging only): create, replay, conflict.
: "${API_KEY_SECRET_ID:?API_KEY_SECRET_ID is required for --write}"
API_KEY=$(aws secretsmanager get-secret-value --secret-id "$API_KEY_SECRET_ID" --query SecretString --output text)
[[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::$API_KEY"

key="smoke-${EXPECTED_VERSION:-local}-${GITHUB_RUN_ATTEMPT:-1}-$(date +%s)"
post() {
  "${CURL[@]}" --write-out '\n%{http_code}' -X POST "$BASE_URL/payments" \
    -H 'content-type: application/json' -H "x-api-key: $API_KEY" -H "Idempotency-Key: $key" -d "$1"
}

first=$(post '{"amountMinor":1234,"currency":"USD"}')
[[ "$(tail -n1 <<<"$first")" == "201" ]] || fail "create: $first"
pass "POST /payments -> 201 $(head -n1 <<<"$first")"

second=$(post '{"amountMinor":1234,"currency":"USD"}')
[[ "$(tail -n1 <<<"$second")" == "201" ]] || fail "replay status: $second"
[[ "$(head -n1 <<<"$second")" == "$(head -n1 <<<"$first")" ]] || fail "replay returned a different body"
pass "same Idempotency-Key + same body -> identical first answer"

third=$(post '{"amountMinor":9999,"currency":"USD"}')
[[ "$(tail -n1 <<<"$third")" == "422" ]] || fail "conflict: $third"
pass "same Idempotency-Key + different body -> 422"

echo "smoke test passed"
