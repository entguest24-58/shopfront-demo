#!/usr/bin/env bash
set -euo pipefail
source "${CODEVALID_ROOT:-.}/.codevalid/lib/cv.sh"

BASE_URL="${BASE_URL:-http://app:6713}"
DATABASE_URL="${DATABASE_URL:-postgresql://app:app@toxiproxy:5432/appdb}"
export BASE_URL DATABASE_URL

SUFFIX="$(date +%s%N)"
NAME="CV9971 Customer ${SUFFIX}"
EMAIL="cv9971_cust_${SUFFIX}@example.com"
PASSWORD="Passw0rd${SUFFIX: -4}"

sql() { psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -tAq -c "$1"; }
cleanup_users() { sql "DELETE FROM users WHERE email LIKE '%cv9971_%_${SUFFIX}@example.com' OR name LIKE 'CV9971 % ${SUFFIX}';" >/dev/null || true; }
trap cleanup_users EXIT

# Given
cv_step Given "a registered, signed-in customer account" $LINENO
cv_prereq "register customer" $LINENO
cv_http POST /auth/register "{\"name\":\"$NAME\",\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}"
[ "$CV_HTTP_STATUS" = "201" ] || cv_fail "expected 201 registering customer got $CV_HTTP_STATUS" $LINENO
USER_ID=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.id')
cv_prereq "log in as customer" $LINENO
cv_http POST /auth/login "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" 200
TOKEN=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.token')
[ -n "$TOKEN" ] && [ "$TOKEN" != "null" ] || cv_fail "expected login token got none" $LINENO
ROLE_BEFORE=$(sql "SELECT role FROM users WHERE id = ${USER_ID};")
[ "$ROLE_BEFORE" = "customer" ] || cv_fail "expected starting role customer got '$ROLE_BEFORE'" $LINENO

# When
cv_step When "the customer tries to set their own role to admin via profile update" $LINENO
cv_http PATCH /auth/me '{"role":"admin"}' -H "Authorization: Bearer $TOKEN"
echo "PATCH /auth/me status: $CV_HTTP_STATUS"

# Then
cv_step Then "the account's role is still customer" $LINENO
cv_http GET /auth/me "" 200 -H "Authorization: Bearer $TOKEN"
ROLE_API=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.role')
ROLE_DB=$(sql "SELECT role FROM users WHERE id = ${USER_ID};")
[ "$ROLE_API" = "customer" ] || cv_fail "expected role customer after customer self-promotion attempt got '$ROLE_API' (GET /auth/me)" $LINENO
[ "$ROLE_DB" = "customer" ] || cv_fail "expected stored role customer after customer self-promotion attempt got '$ROLE_DB'" $LINENO

# Cleanup
cv_step Cleanup "remove the test customer" $LINENO
cleanup_users
trap - EXIT

echo "CODEVALID_TEST_ASSERTION_OK:api_99713607_10"
