#!/usr/bin/env bash
# End-to-end test run (ground rules 8.4): start a local Supabase stack and the
# data source mock in Docker, deploy with scripts/deploy.sh and run tests/e2e,
# which call the engine's edge functions over HTTP like an integration would.
# Every such call is checked against docs/openapi.yaml (tests/openapi).
# Used by CI and runnable locally with Docker, Node 22 and unzip.
#
#   ./scripts/e2e.sh            start, deploy, test, leave everything running
#   ./scripts/e2e.sh --down     stop the containers afterwards
#   E2E_TEST_FILES="tests/e2e/export.test.mjs" ./scripts/e2e.sh
#                               run only these test files
#
# Everything here is local and throwaway: the keys exist only inside these
# containers.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

MOCK_CONTAINER="${MOCK_CONTAINER:-fetchtax-e2e-mock}"
MOCK_PORT="${MOCK_PORT:-8090}"
read -r -a supabase_cli <<< "${SUPABASE_CLI:-npx --yes supabase@3.7.0}"
export DO_NOT_TRACK=1 SUPABASE_TELEMETRY_DISABLED=1

down=false
[ "${1:-}" = "--down" ] && down=true

# The test-only function that runs single engine steps (ground rules 2.3,
# 8.4): served by the local stack for this run only, never deployed.
rm -rf supabase/functions/test-step
cp -r tests/functions/test-step supabase/functions/test-step

cleanup() {
  rm -rf supabase/functions/test-step
  if $down; then
    docker rm -f "$MOCK_CONTAINER" >/dev/null 2>&1 || true
    "${supabase_cli[@]}" stop --no-backup >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# Adapter edge functions (ground rules 2.12): a throwaway encryption key and
# every data source pointed at the local mock server (tests/mock), so no test
# ever reaches a real Stripe, Shopify or PayPal account.
project_id="$(node -e 'const s=require("fs").readFileSync("supabase/config.jsonc","utf8");console.log(s.match(/"project_id":\s*"([^"]+)"/)[1])')"
network="supabase_network_${project_id}"
export ADAPTER_KEY_ENCRYPTION_KEY="${ADAPTER_KEY_ENCRYPTION_KEY:-$(node -e 'console.log(require("crypto").randomBytes(32).toString("base64"))')}"
for source in paypal stripe shopify; do
  export "ADAPTER_${source^^}_BASE_URL=http://${MOCK_CONTAINER}:8080/${source}"
done
# The platform keys tests/mock/stripe.mjs accepts, one per mode.
export ADAPTER_STRIPE_LIVE_SECRET_KEY=e2e-live-platform-key
export ADAPTER_STRIPE_SANDBOX_SECRET_KEY=e2e-sandbox-platform-key
# The Shopify public app the mock accepts: a throwaway key pair, the private
# key for the Shopify adapter (its base64 body on one line), the public key for
# tests/mock/shopify.mjs to check the client assertions against.
shopify_keys="$(node -e 'const {generateKeyPairSync}=require("crypto");const k=generateKeyPairSync("rsa",{modulusLength:2048});console.log(k.privateKey.export({type:"pkcs8",format:"der"}).toString("base64")+" "+k.publicKey.export({type:"spki",format:"der"}).toString("base64"))')"
export ADAPTER_SHOPIFY_APP_CLIENT_ID=e2e-shopify-app
export ADAPTER_SHOPIFY_APP_KEY_ID=e2e-key-1
export ADAPTER_SHOPIFY_APP_PRIVATE_KEY="${shopify_keys%% *}"
MOCK_SHOPIFY_APP_PUBLIC_KEY="${shopify_keys##* }"
# Engine settings (ground rules 2.10): small chunks and budgets, so the tests
# exercise resuming, and every outside source pointed at the mock.
export ZIP_CHUNK_BYTES=6291456 SYNC_TIME_BUDGET_MS=300 JOURNAL_TIME_BUDGET_MS=1000 EXPORT_TIME_BUDGET_MS=1000
export STRIPE_PDF_URL_PREFIX="http://${MOCK_CONTAINER}:8080/stripe/pdf/"
export ECB_BASE_URL="http://${MOCK_CONTAINER}:8080/ecb"
export FRANKFURTER_BASE_URL="http://${MOCK_CONTAINER}:8080/frankfurter"
export SHOPIFY_BULK_URL_PREFIX="http://${MOCK_CONTAINER}:8080/shopify/files/"

echo "==> local Supabase stack"
"${supabase_cli[@]}" start -x studio,realtime,imgproxy,mailpit,logflare,vector,supavisor,postgres-meta >/dev/null
status="$("${supabase_cli[@]}" status -o json 2>/dev/null)"
field() { printf '%s' "$status" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const j=JSON.parse(s.slice(s.indexOf("{")));process.stdout.write(j[process.argv[1]]??"")})' "$1"; }
API_URL="$(field API_URL)"
DB_URL="$(field DB_URL)"
PUBLISHABLE_KEY="$(field PUBLISHABLE_KEY)"
SECRET_KEY="$(field SECRET_KEY)"

echo "==> data source mock"
docker rm -f "$MOCK_CONTAINER" >/dev/null 2>&1 || true
docker run -d --name "$MOCK_CONTAINER" --network "$network" -p "${MOCK_PORT}:8080" \
  -e MOCK_SHOPIFY_APP_PUBLIC_KEY="$MOCK_SHOPIFY_APP_PUBLIC_KEY" \
  -v "$root/tests/mock:/mock:ro" node:22-alpine node /mock/server.mjs >/dev/null
MOCK_URL="http://localhost:${MOCK_PORT}"
for _ in $(seq 1 30); do
  curl -sf "$MOCK_URL/_health" >/dev/null && break
  sleep 1
done
curl -sf "$MOCK_URL/_health" >/dev/null || { docker logs "$MOCK_CONTAINER" | tail -50; exit 1; }

echo "==> schema files match the migrations (ground rules 8.5)"
set +e
"${supabase_cli[@]}" db schema declarative sync --exit-code
schema_status=$?
set -e
if [ "$schema_status" = 2 ]; then
  echo "supabase/schemas/ and supabase/migrations/ describe different schemas." >&2
  echo "Generate the missing migration (docs/schema-changes.md) or fix the schema files." >&2
  exit 1
elif [ "$schema_status" != 0 ]; then
  exit "$schema_status"
fi

echo "==> pgTAP"
"${supabase_cli[@]}" test db

deploy() {
  SUPABASE_DB_URL="$DB_URL" SUPABASE_CLI="${supabase_cli[*]}" ./scripts/deploy.sh
}

echo "==> deploy"
deploy

echo "==> deploy again: nothing may change"
again="$(deploy 2>&1)"
if ! grep -q "up to date" <<< "$again"; then
  echo "a second deploy changed something:" >&2
  echo "$again" >&2
  exit 1
fi

echo "==> test fixtures (test-only, never deployed)"
docker exec -i "supabase_db_${project_id}" psql -q -v ON_ERROR_STOP=1 -U postgres -d postgres < tests/e2e/fixtures.sql

echo "==> end-to-end tests, every engine call checked against docs/openapi.yaml"
npm ci --prefix tests/openapi --no-audit --no-fund --silent
coverage="$(mktemp)"
MOCK_URL="$MOCK_URL" SUPABASE_URL="$API_URL" SUPABASE_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" SUPABASE_SECRET_KEY="$SECRET_KEY" \
  OPENAPI_COVERAGE_FILE="$coverage" \
  node --import ./tests/openapi/check.mjs --test --test-reporter=spec ${E2E_TEST_FILES:-tests/e2e/*.test.mjs}
# Only a full run calls every operation.
[ -n "${E2E_TEST_FILES:-}" ] || node tests/openapi/coverage.mjs "$coverage"
rm -f "$coverage"
