# Stripe adapter

Data source `stripe` (`"source": "stripe"` in `source-connect`). Reads a Stripe account in one of two ways:
with the account's own restricted key, or, for an account that the
integration connected to its Stripe Connect platform, with the platform's key.

## Connecting with the account's own key

| Field | Value |
| --- | --- |
| `credentials.api_key` | a restricted key of the account, `rk_live_...` or `rk_test_...` |
| `settings` | none needed; stored as `{ "auth": "account_key", "mode": "live" \| "sandbox" }`, the mode taken from the key |

This is a user key (ground rules 2.14): it is stored encrypted in
`connections.secrets` and sent as the bearer token, without a
`Stripe-Account` header. Only restricted keys are accepted, because a secret
key (`sk_`) can also write (ground rules 2.15). Create one in the Stripe
Dashboard (**Developers → API keys → Create restricted key**) with read
access to what the [allowed requests](#allowed-requests) read (invoices,
credit notes, invoice payments, balance transactions and tax rates) and no
write access. Nothing checks the
permissions in advance: a missing one fails the sync with Stripe's answer.

## Connecting through Stripe Connect

| Field | Value |
| --- | --- |
| `settings.account_id` | the connected account, `acct_...` |
| `settings.mode` | `live` or `sandbox`: whether the account is a live account or one in the platform's sandbox; required |
| `credentials` | none |

The integration connects the account with its own Stripe Connect OAuth flow
and calls `source-connect` with the account id it got back; that is how it vouches
that the user may read this account (ground rules 2.14).

Live mode and sandboxes are separate at Stripe: a sandbox's keys can't make
requests on live connected accounts, and a live key can't reach a sandbox's
accounts. So the deployment holds one platform key per mode, as edge function
secrets: `ADAPTER_STRIPE_LIVE_SECRET_KEY` (`sk_live_`/`rk_live_`) and
`ADAPTER_STRIPE_SANDBOX_SECRET_KEY` (`sk_test_`/`rk_test_`, of the sandbox the
test accounts live in), and each connection's `mode` picks one. A read-only
restricted key is enough. Without the key for a mode, requests for accounts
of that mode are refused (`not_configured`). An account stored with the wrong
mode fails its first sync with Stripe's own error. Every request carries the
`Stripe-Account` header.

Either way, every request carries the pinned `Stripe-Version`
`2026-07-29.dahlia`.

## Allowed requests

| Method | Path |
| --- | --- |
| GET | `/v1/invoices`, `/v1/invoices/{id}`, `/v1/invoices/{id}/lines` |
| GET | `/v1/credit_notes`, `/v1/credit_notes/{id}/lines` |
| GET | `/v1/invoice_payments`, `/v1/balance_transactions` |
| GET | `/v1/tax_rates/{id}` |

## Syncs

All take `connection_id`; the list syncs also take
`period_start` and `period_end` (ISO 8601). Each returns `done: false` after
`SYNC_TIME_BUDGET_MS` (default 25 seconds); `export-run` runs it again with the same inputs
until `done` is true. A request that fails for a transient reason (a network
error, a 429 or a 5xx) is retried twice, with a pause; any other error fails
the call with the data source's code and message (ground rules 2.11).

| Sync | Stores | Coverage entity |
| --- | --- | --- |
| `sync-stripe-invoices` | invoices created in the period | `stripe_invoices` |
| `sync-stripe-voided-invoices` | void invoices created from four years before the period to its end, replacing the stored version | `stripe_invoices_voided` |
| `sync-stripe-credit-notes` | credit notes created in the period | `stripe_credit_notes` |
| `sync-stripe-invoice-payments` | invoice payments created in the period | `stripe_invoice_payments` |
| `sync-stripe-balance-transactions` | balance transactions created in the period, with `source` expanded | `stripe_balance_transactions` |
| `sync-stripe-details` | what the lists leave out, see below | |

Each list sync reads the whole part of the period that isn't in
`sync_coverage` yet as one list, 100 objects per page, newest first, so a
quiet account takes one request however long the period is. After each page
it upserts the objects and records the time from the page's oldest object to
the end as covered, so an interrupted sync repeats at most one page. The next
page asks for objects created before the second after that oldest object, so
objects sharing that second are read again (and counted again in
`rows_written`); if all 100 objects on a page share one second, it pages on
with Stripe's `starting_after` cursor instead. `sync-stripe-voided-invoices` filters by status, which Stripe doesn't sort by date, so it pages
with the cursor and records its range only after the last page. Invoices and credit notes expand
`shipping_cost.taxes`, which the normaliser needs.

`sync-stripe-details` runs after the list syncs. One piece of work at a
time, as `stripe_sync_next_work` hands it out, it:

1. fetches referenced objects that aren't stored: tax rates of invoices and
   credit notes, and invoices that invoice payments pay;
2. completes the line items that Stripe cuts off after ten, 100 at a time
   (`stripe_append_lines`);
3. downloads each invoice's `invoice_pdf` and stores it in the
   `stripe-invoice-pdfs` bucket at `<owner_id>/<connection_id>/<invoice>.pdf`,
   recorded in `stripe_invoices.pdf_path`. The link is public, so it is
   fetched directly, without credentials (ground rules 2.13). Only links
   starting with the setting `STRIPE_PDF_URL_PREFIX` (default
   `https://pay.stripe.com/`) are downloaded: the link is stored data the user
   can change, and any other link fails the call (`pdf_link_refused`).

The normaliser, `normalize_stripe`, is described in [journal](../journal.md#stripe).

How far back the export needs invoices and credit notes (12 months for the
PRAP file) is the export's decision: it runs the syncs
with that period.

## Tables

All persistent, with `data` holding Stripe's object verbatim, a unique
`(connection_id, stripe_id)` and columns derived from `data`.

| Table | Derived columns |
| --- | --- |
| `stripe_invoices` | `created`, `status`, `tax_rate_ids`, `lines_has_more`, `finalized_at`, `voided_at`, `customer_eu_vat_id`; plus `pdf_path` |
| `stripe_credit_notes` | `created`, `invoice_id`, `tax_rate_ids`, `lines_has_more`, `voided_at` |
| `stripe_invoice_payments` | `created`, `invoice_id`, `payment_intent_id` |
| `stripe_balance_transactions` | `created`, `type`, `payment_intent_id` |
| `stripe_tax_rates` | |

`data-delete-all` deletes the rows in batches (`data_delete_raw`) and the
PDFs with the user's other files. Deleting a connection directly deletes its
rows by cascade, in one statement, but leaves its PDFs in the bucket until
`data-delete-all`.

## Tests

`tests/mock/stripe.mjs` stands in for Stripe: the sandbox platform key
`e2e-sandbox-platform-key` reaches accounts starting with `acct_e2e`, the live
key `e2e-live-platform-key` accounts starting with `acct_livee2e`, an
account's own restricted key `rk_test_e2e<x>` (`rk_live_livee2e<x>`) only the
account `acct_e2e<x>` (`acct_livee2e<x>`), and made-up
invoices, credit notes, payments and balance transactions generated from the
account id and the time, including cut-off line items, void invoices and
payments of invoices outside the period.
