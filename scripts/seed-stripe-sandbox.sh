#!/usr/bin/env bash
# Seed a Stripe sandbox (test mode) with demo data for the quickstart's
# "Use demo data" option: one customer with a test card, one product with a
# monthly price, one subscription, and that subscription's first invoice paid
# with the test card (a simulated payment).
#
#   STRIPE_SEED_KEY=<test-mode key with write access> ./scripts/seed-stripe-sandbox.sh
#
# The key needs write access to customers, payment methods, products, prices,
# subscriptions, invoices and payment intents. The sandbox's secret key works
# too. Only test-mode keys are accepted. This key is for seeding only; the
# console itself uses a separate read-only rk_test_ key.
#
# Safe to run again: it reuses the demo customer, product and price and only
# creates a subscription when the demo customer has none.
set -euo pipefail

key="${STRIPE_SEED_KEY:-}"
api="${STRIPE_API_BASE:-https://api.stripe.com}"
currency="${STRIPE_SEED_CURRENCY:-eur}"
amount="${STRIPE_SEED_AMOUNT:-4900}"   # in cents

case "$key" in
  sk_test_*|rk_test_*) ;;
  "") echo "Set STRIPE_SEED_KEY to a test-mode Stripe key." >&2; exit 1 ;;
  *) echo "Refusing: STRIPE_SEED_KEY is not a test-mode key." >&2; exit 1 ;;
esac

stripe() {
  # stripe METHOD PATH [curl --data args...]
  local method="$1" path="$2"; shift 2
  local out
  out=$(curl -sS -X "$method" "$api$path" -u "$key:" "$@")
  if [ "$(jq -r 'has("error")' <<<"$out")" = "true" ]; then
    echo "Stripe error on $method $path: $(jq -r '.error.message' <<<"$out")" >&2
    exit 1
  fi
  printf '%s' "$out"
}

marker='fetchtax_demo'

# Customer
customer=$(stripe GET "/v1/customers?limit=100" | jq -r --arg m "$marker" \
  '[.data[] | select(.metadata[$m] == "true")][0].id // empty')
if [ -z "$customer" ]; then
  customer=$(stripe POST /v1/customers \
    --data-urlencode "name=Demo Kunde GmbH" \
    --data-urlencode "address[line1]=Musterstraße 1" \
    -d "address[postal_code]=10115" -d "address[city]=Berlin" -d "address[country]=DE" \
    -d "preferred_locales[]=de" \
    -d "metadata[$marker]=true" | jq -r .id)
  echo "Created customer $customer"
else
  echo "Reusing customer $customer"
fi

# Test card (Visa 4242), attached and set as the default for invoices
pm=$(stripe GET "/v1/customers/$customer/payment_methods?type=card&limit=1" | jq -r '.data[0].id // empty')
if [ -z "$pm" ]; then
  pm=$(stripe POST "/v1/payment_methods/pm_card_visa/attach" -d "customer=$customer" | jq -r .id)
  echo "Attached test card $pm"
fi
stripe POST "/v1/customers/$customer" -d "invoice_settings[default_payment_method]=$pm" >/dev/null

# Product and monthly price
product=$(stripe GET "/v1/products?limit=100&active=true" | jq -r --arg m "$marker" \
  '[.data[] | select(.metadata[$m] == "true")][0].id // empty')
if [ -z "$product" ]; then
  product=$(stripe POST /v1/products -d "name=fetchtax Demo-Abo" -d "metadata[$marker]=true" | jq -r .id)
  echo "Created product $product"
fi
price=$(stripe GET "/v1/prices?product=$product&active=true&limit=1" | jq -r '.data[0].id // empty')
if [ -z "$price" ]; then
  price=$(stripe POST /v1/prices -d "product=$product" -d "currency=$currency" \
    -d "unit_amount=$amount" -d "recurring[interval]=month" | jq -r .id)
  echo "Created price $price"
fi

# Subscription; its first invoice is charged to the test card right away
sub=$(stripe GET "/v1/subscriptions?customer=$customer&status=all&limit=1" | jq -r '.data[0].id // empty')
if [ -z "$sub" ]; then
  sub=$(stripe POST /v1/subscriptions -d "customer=$customer" -d "items[0][price]=$price" \
    -d "default_payment_method=$pm" -d "payment_behavior=error_if_incomplete" | jq -r .id)
  echo "Created subscription $sub"
else
  echo "Reusing subscription $sub"
fi

invoice=$(stripe GET "/v1/subscriptions/$sub?expand[]=latest_invoice" | jq -c \
  '.latest_invoice | {id, number, status, amount_paid, currency, created}')
echo "Subscription $sub, latest invoice: $invoice"
