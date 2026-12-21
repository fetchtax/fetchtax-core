#!/usr/bin/env bash
# Deploy fetchtax-core to one Supabase project (ground rules 7): migrations,
# edge function secrets and edge functions. Works against hosted Supabase,
# self-hosted Supabase and the local stack. Running it twice changes nothing.
#
# Required environment:
#   SUPABASE_DB_URL            Postgres URL for migrations only. On hosted
#                              Supabase use the session pooler address
#                              (port 5432), the direct address is IPv6 only.
#
# Optional:
#   SUPABASE_ACCESS_TOKEN and SUPABASE_PROJECT_REF
#                              deploy the edge functions and their secrets to
#                              hosted Supabase
#   SUPABASE_FUNCTIONS_DIR     copy the edge functions into this directory, the
#                              one mounted into a self-hosted edge runtime
#                              (volumes/functions in Supabase's docker setup)
#   ADAPTER_KEY_ENCRYPTION_KEY 32 random bytes, base64: encrypts the users' keys
#                              for data sources (ground rules 2.14, 2.10).
#                              Generate once with `openssl rand -base64 32` and
#                              keep it: connections stored with one key can't
#                              be read with another. Needed by every adapter.
#   ADAPTER_*                  every other variable starting with ADAPTER_ (for
#                              example a platform key) is stored as an edge
#                              function secret as well
#   ZIP_CHUNK_BYTES, SYNC_TIME_BUDGET_MS, JOURNAL_TIME_BUDGET_MS,
#   EXPORT_TIME_BUDGET_MS, ECB_BASE_URL, FRANKFURTER_BASE_URL,
#   STRIPE_PDF_URL_PREFIX, SHOPIFY_BULK_URL_PREFIX
#                              engine settings, stored as edge function secrets
#                              when set; see docs/deploy.md, "Settings", for their
#                              defaults
#   SUPABASE_CLI               command that runs the Supabase CLI
#                              (default: npx --yes supabase@3.7.0)
#
# Without SUPABASE_ACCESS_TOKEN or SUPABASE_FUNCTIONS_DIR the edge functions are
# not deployed; the local stack serves supabase/functions by itself.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

for name in SUPABASE_DB_URL; do
  if [ -z "${!name:-}" ]; then
    echo "deploy: $name is required" >&2
    exit 2
  fi
done
# Hosted Supabase's direct address (db.<ref>.supabase.co) is IPv6 only, and
# GitHub's runners and many networks have no IPv6 (ground rules 3.2).
if [[ "$SUPABASE_DB_URL" =~ @db\.[a-z0-9]+\.supabase\.co ]] && [ "${SUPABASE_DB_DIRECT:-}" != 1 ]; then
  echo "deploy: SUPABASE_DB_URL points at the direct address db.<ref>.supabase.co, which is IPv6 only." >&2
  echo "deploy: use the session pooler URI from the dashboard (Connect > Session pooler), e.g." >&2
  echo "deploy:   postgresql://postgres.<ref>:<password>@aws-0-<region>.pooler.supabase.com:5432/postgres" >&2
  echo "deploy: set SUPABASE_DB_DIRECT=1 to use the direct address anyway (needs IPv6 or the IPv4 add-on)." >&2
  exit 2
fi
read -r -a supabase_cli <<< "${SUPABASE_CLI:-npx --yes supabase@3.7.0}"
# Engine settings stored as edge function secrets when set (ground rules 2.10).
settings="ZIP_CHUNK_BYTES|SYNC_TIME_BUDGET_MS|JOURNAL_TIME_BUDGET_MS|EXPORT_TIME_BUDGET_MS|ECB_BASE_URL|FRANKFURTER_BASE_URL|STRIPE_PDF_URL_PREFIX|SHOPIFY_BULK_URL_PREFIX"
export DO_NOT_TRACK=1 SUPABASE_TELEMETRY_DISABLED=1

echo "==> 1/2 database migrations"
# Ground rules 3.2: the only direct Postgres connection, and only here.
"${supabase_cli[@]}" db push --remote="$SUPABASE_DB_URL" --yes

# Edge functions earlier versions deployed and this one doesn't have any more
# (ground rules 2.3: only what the integration calls). The pipeline removes
# them from a deployment that still has them.
retired_functions=(
  adapter-paypal adapter-shopify adapter-stripe
  journal-add-exchange-rates journal-build-run journal-create-run
  sync-paypal-transactions
  sync-shopify-balance-transactions sync-shopify-order-transactions sync-shopify-orders
  sync-stripe-balance-transactions sync-stripe-credit-notes sync-stripe-details
  sync-stripe-invoice-payments sync-stripe-invoices sync-stripe-voided-invoices
  zip-build-job zip-create-job
)

echo "==> 2/2 storage limit, edge function secrets and edge functions"
if [ -n "${SUPABASE_ACCESS_TOKEN:-}" ] && [ -n "${SUPABASE_PROJECT_REF:-}" ]; then
  # The project-wide upload limit must allow the largest bucket limit in the
  # migrations (the ZIP archive limit). Paid plans only; on the free plan this
  # fails and archives stay capped at the plan's limit.
  max_bucket_limit=3758096384
  if ! curl -sSf -o /dev/null -X PATCH "https://api.supabase.com/v1/projects/${SUPABASE_PROJECT_REF}/config/storage" \
      -H "Authorization: Bearer ${SUPABASE_ACCESS_TOKEN}" -H 'content-type: application/json' \
      -d "{\"fileSizeLimit\": ${max_bucket_limit}}"; then
    echo "warning: could not raise the project's upload limit to ${max_bucket_limit} bytes; see docs/deploy.md" >&2
  fi
  # Edge function secrets (ground rule 2.10), from a temporary env file so
  # they never appear on a command line.
  secrets_file="$(mktemp)"
  chmod 600 "$secrets_file"
  trap 'rm -f "$secrets_file"' EXIT
  while IFS='=' read -r name _; do
    # One line per secret: a PEM key loses its line breaks, which the
    # Shopify adapter ignores anyway.
    value="${!name}"
    [ -z "$value" ] && continue   # unset in the environment: the default applies
    printf '%s=%s\n' "$name" "${value//[$'\r\n']/}" >> "$secrets_file"
  done < <(env | grep -E "^(ADAPTER_[A-Z0-9_]+|${settings})=" | sort)
  if [ -z "${ADAPTER_KEY_ENCRYPTION_KEY:-}" ]; then
    echo "warning: ADAPTER_KEY_ENCRYPTION_KEY is not set; the adapters can't store or read connections" >&2
  fi
  if [ -s "$secrets_file" ]; then
    "${supabase_cli[@]}" secrets set --remote="$SUPABASE_PROJECT_REF" --env-file "$secrets_file" --yes
  fi
  rm -f "$secrets_file"
  for fn in supabase/functions/*/; do
    fn="$(basename "$fn")"
    [[ "$fn" == _* ]] && continue   # shared code, imported by the functions
    [[ "$fn" == test-* ]] && continue   # test-only, never deployed (ground rules 2.3)
    "${supabase_cli[@]}" functions deploy "$fn" --remote="$SUPABASE_PROJECT_REF" --use-api --no-verify-jwt --yes
  done
  # The slugs of the deployed functions, wherever the JSON output holds them.
  deployed="$("${supabase_cli[@]}" functions list --remote="$SUPABASE_PROJECT_REF" --output-format json \
    | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const walk=v=>{if(Array.isArray(v))v.forEach(walk);else if(v&&typeof v==="object"){if(typeof v.slug==="string")console.log(v.slug);Object.values(v).forEach(walk)}};walk(JSON.parse(s.slice(s.search(/[[{]/))))})')"
  for fn in "${retired_functions[@]}"; do
    if grep -qx "$fn" <<< "$deployed"; then
      "${supabase_cli[@]}" functions delete "$fn" --remote="$SUPABASE_PROJECT_REF"
    fi
  done
elif [ -n "${SUPABASE_FUNCTIONS_DIR:-}" ]; then
  # Shared code (_shared) is copied too; the functions import it with ../_shared.
  # Edge function secrets go into the functions container's environment; see
  # docs/deploy.md.
  for fn in "${retired_functions[@]}"; do
    rm -rf "${SUPABASE_FUNCTIONS_DIR:?}/$fn"
  done
  for fn in supabase/functions/*/; do
    fn="$(basename "$fn")"
    [[ "$fn" == test-* ]] && continue   # test-only, never deployed (ground rules 2.3)
    rm -rf "${SUPABASE_FUNCTIONS_DIR:?}/$fn"
    (cd supabase/functions && find "$fn" -type f -name '*.ts' ! -name '*_test.ts') | while read -r file; do
      mkdir -p "$SUPABASE_FUNCTIONS_DIR/$(dirname "$file")"
      cp "supabase/functions/$file" "$SUPABASE_FUNCTIONS_DIR/$file"
    done
    echo "copied $fn to $SUPABASE_FUNCTIONS_DIR/$fn"
  done
  echo "restart the functions container to load them"
else
  echo "skipped: no SUPABASE_ACCESS_TOKEN/SUPABASE_PROJECT_REF or SUPABASE_FUNCTIONS_DIR (the local stack serves supabase/functions itself)"
fi

echo "deploy: done"
