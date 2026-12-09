#!/usr/bin/env bash
set -euo pipefail
source "${CODEVALID_ROOT:-.}/.codevalid/lib/cv.sh"

BASE_URL="${BASE_URL:-http://app:6713}"
DATABASE_URL="${DATABASE_URL:-postgresql://app:app@toxiproxy:5432/appdb}"
export BASE_URL DATABASE_URL
SUFFIX="$(date +%s%N)"
PASSWORD="Passw0rd!${SUFFIX: -6}"
CREATED_USER_IDS=()
CREATED_PRODUCT_IDS=()

sql() { psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -tAq -c "$1"; }

# register_and_login <label> -> sets USER_ID and TOKEN
register_and_login() {
  local email="cv_${1}_${SUFFIX}@example.com"
  cv_http POST /auth/register "{\"email\":\"$email\",\"password\":\"$PASSWORD\",\"name\":\"CV $1\"}"
  [ "$CV_HTTP_STATUS" = "201" ] || cv_fail "expected 201 registering $email got $CV_HTTP_STATUS: $CV_HTTP_BODY" $LINENO
  USER_ID=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.id')
  [[ "$USER_ID" =~ ^[0-9]+$ ]] || cv_fail "expected numeric user id registering $email got '$USER_ID'" $LINENO
  CREATED_USER_IDS+=("$USER_ID")
  cv_http POST /auth/login "{\"email\":\"$email\",\"password\":\"$PASSWORD\"}"
  [ "$CV_HTTP_STATUS" = "200" ] || cv_fail "expected 200 logging in $email got $CV_HTTP_STATUS: $CV_HTTP_BODY" $LINENO
  TOKEN=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.token')
  [ -n "$TOKEN" ] && [ "$TOKEN" != "null" ] || cv_fail "expected a token from login got none" $LINENO
}

# create_product <label> <price_cents> <stock> -> sets PRODUCT_ID
create_product() {
  PRODUCT_ID=$(sql "INSERT INTO products (sku, name, description, category, price_cents, stock) VALUES ('CV-${1}-${SUFFIX}', 'CV ${1} ${SUFFIX}', 'codevalid test', 'testing', ${2}, ${3}) RETURNING id;" | head -n1)
  [[ "$PRODUCT_ID" =~ ^[0-9]+$ ]] || cv_fail "expected numeric product id inserting product $1 got '$PRODUCT_ID'" $LINENO
  CREATED_PRODUCT_IDS+=("$PRODUCT_ID")
}

cleanup_all() {
  local u p
  for u in "${CREATED_USER_IDS[@]:-}"; do
    [ -n "$u" ] || continue
    sql "DELETE FROM order_items WHERE order_id IN (SELECT id FROM orders WHERE user_id = $u);" >/dev/null 2>&1 || true
    sql "DELETE FROM orders WHERE user_id = $u;" >/dev/null 2>&1 || true
    sql "DELETE FROM cart_items WHERE user_id = $u;" >/dev/null 2>&1 || true
    sql "DELETE FROM users WHERE id = $u;" >/dev/null 2>&1 || true
  done
  for p in "${CREATED_PRODUCT_IDS[@]:-}"; do
    [ -n "$p" ] || continue
    sql "DELETE FROM order_items WHERE product_id = $p;" >/dev/null 2>&1 || true
    sql "DELETE FROM cart_items WHERE product_id = $p;" >/dev/null 2>&1 || true
    sql "DELETE FROM products WHERE id = $p;" >/dev/null 2>&1 || true
  done
}
trap cleanup_all EXIT

# Given
cv_step Given "user B has an \$80.00 qualifying cart and user A is signed in with an empty cart" $LINENO
create_product p1 8000 10
P1="$PRODUCT_ID"
register_and_login userb
B_ID="$USER_ID"; B_TOKEN="$TOKEN"
cv_http POST /cart/items "{\"product_id\":$P1,\"quantity\":1}" 201 -H "Authorization: Bearer $B_TOKEN"
cv_http GET /cart "" 200 -H "Authorization: Bearer $B_TOKEN"
B_CART_BEFORE=$(printf '%s' "$CV_HTTP_BODY" | jq -c '{items: [.items[] | {product_id, quantity, unit_price_cents, line_total_cents}], item_count, subtotal_cents}')
B_SUB_BEFORE=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.subtotal_cents')
[ "$B_SUB_BEFORE" = "8000" ] || cv_fail "expected user B cart subtotal_cents 8000 before attempt got $B_SUB_BEFORE" $LINENO
register_and_login usera
A_ID="$USER_ID"; A_TOKEN="$TOKEN"
cv_http GET /cart "" 200 -H "Authorization: Bearer $A_TOKEN"
A_ITEMS=$(printf '%s' "$CV_HTTP_BODY" | jq '.items | length')
[ "$A_ITEMS" = "0" ] || cv_fail "expected user A cart to start empty got $A_ITEMS items" $LINENO

# When
cv_step When "user A attempts to apply SAVE10 to and remove a coupon from user B's cart" $LINENO
cv_http POST "/checkout?user_id=$B_ID" "{\"coupon_code\":\"SAVE10\",\"user_id\":$B_ID,\"userId\":$B_ID,\"cart_id\":$B_ID,\"customer_id\":$B_ID}" -H "Authorization: Bearer $A_TOKEN"
APPLY_STATUS="$CV_HTTP_STATUS"
APPLY_BODY="$CV_HTTP_BODY"
cv_http POST "/checkout?user_id=$B_ID" "{\"coupon_code\":null,\"user_id\":$B_ID,\"userId\":$B_ID,\"cart_id\":$B_ID,\"customer_id\":$B_ID}" -H "Authorization: Bearer $A_TOKEN"
REMOVE_STATUS="$CV_HTTP_STATUS"
REMOVE_BODY="$CV_HTTP_BODY"

# Then
cv_step Then "user B's cart, discount state, orders and product stock remain unchanged" $LINENO
case "$APPLY_STATUS" in
  2??) cv_fail "expected user A applying SAVE10 to user B's cart not to succeed got $APPLY_STATUS: $APPLY_BODY" $LINENO ;;
esac
case "$REMOVE_STATUS" in
  2??) cv_fail "expected user A removing coupon from user B's cart not to succeed got $REMOVE_STATUS: $REMOVE_BODY" $LINENO ;;
esac

cv_http GET /cart "" 200 -H "Authorization: Bearer $B_TOKEN"
B_CART_AFTER=$(printf '%s' "$CV_HTTP_BODY" | jq -c '{items: [.items[] | {product_id, quantity, unit_price_cents, line_total_cents}], item_count, subtotal_cents}')
[ "$B_CART_AFTER" = "$B_CART_BEFORE" ] || cv_fail "expected user B's cart unchanged ($B_CART_BEFORE) got $B_CART_AFTER" $LINENO
B_COUPON=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.coupon_code // .coupon // empty')
[ -z "$B_COUPON" ] || cv_fail "expected no coupon applied to user B's cart got '$B_COUPON'" $LINENO
B_DISC=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.discount_cents // 0')
[ "$B_DISC" = "0" ] || cv_fail "expected user B's cart discount_cents 0 got '$B_DISC'" $LINENO

cv_http GET /orders "" 200 -H "Authorization: Bearer $B_TOKEN"
B_ORDERS=$(printf '%s' "$CV_HTTP_BODY" | jq '.items | length')
[ "$B_ORDERS" = "0" ] || cv_fail "expected 0 orders for user B got $B_ORDERS: $CV_HTTP_BODY" $LINENO

cv_http GET /orders "" 200 -H "Authorization: Bearer $A_TOKEN"
A_ORDERS=$(printf '%s' "$CV_HTTP_BODY" | jq '.items | length')
[ "$A_ORDERS" = "0" ] || cv_fail "expected 0 orders for user A got $A_ORDERS: $CV_HTTP_BODY" $LINENO

DB_ORDERS=$(sql "SELECT count(*) FROM orders WHERE user_id IN ($A_ID, $B_ID);")
[ "$DB_ORDERS" = "0" ] || cv_fail "expected 0 order rows in DB for users A and B got $DB_ORDERS" $LINENO
DB_CART_QTY=$(sql "SELECT COALESCE(SUM(quantity), 0) FROM cart_items WHERE user_id = $B_ID AND product_id = $P1;")
[ "$DB_CART_QTY" = "1" ] || cv_fail "expected user B cart_items quantity 1 for product $P1 got $DB_CART_QTY" $LINENO

cv_http GET "/products/$P1" "" 200
STOCK=$(printf '%s' "$CV_HTTP_BODY" | jq -r '.stock')
[ "$STOCK" = "10" ] || cv_fail "expected product stock unchanged at 10 got $STOCK" $LINENO

# Cleanup
cv_step Cleanup "remove both test users, cart items and product" $LINENO
cleanup_all
trap - EXIT
echo "CODEVALID_TEST_ASSERTION_OK:api_67846883_15"
