# Shopify adapter

Data source `shopify` (`"source": "shopify"` in `source-connect`). Reads a Shopify shop through the Admin
GraphQL API, version `2026-07`, with either of two apps.

## Connecting

| Field | Value |
| --- | --- |
| `settings.shop` | the shop's `myshopify.com` subdomain, for example `my-shop` (stored in lower case) |
| `settings.app` | `custom` or `public` |
| `credentials` | `custom`: `{ "client_id", "client_secret" }`; `public`: none |

- **Custom app** (a user key, ground rules 2.14): an app the merchant created
  in their own shop. Its client id and secret are stored encrypted in
  `connections.secrets`.
- **Public app** (a platform key): the deployment's own Shopify app, which
  the merchant installed. The integration runs the installation and calls
  `source-connect` with the shop; that is how it vouches that the user may read
  this shop. The app's credentials are edge function secrets:

| Secret | Value |
| --- | --- |
| `ADAPTER_SHOPIFY_APP_CLIENT_ID` | the app's client id |
| `ADAPTER_SHOPIFY_APP_KEY_ID` | the id (`kid`) of the public key registered for the app in the Shopify Dev Dashboard |
| `ADAPTER_SHOPIFY_APP_PRIVATE_KEY` | the matching RSA private key, PKCS #8 PEM (line breaks optional, so its base64 body on one line works too) |

Both get an access token from the shop's client credentials grant
(`POST https://<shop>.myshopify.com/admin/oauth/access_token`): the custom app
with its client secret, the public app with a client assertion, an RS256 JWT
signed with the private key (`iss` and `sub` the client id, `aud` the token
URL, valid for 60 seconds, a new `jti` every time, because Shopify accepts
each one only once). The token is cached in memory per connection until five
minutes before it expires, and sent as `X-Shopify-Access-Token`. Redirects of
the token request aren't followed. Without the public app's secrets, public
app connections are refused (`not_configured`).

The public app needs the scopes `read_orders`, `read_all_orders` (without it,
Shopify silently returns only the last 60 days of orders) and
`read_shopify_payments_payouts`; a custom app the same. Nothing checks this
in advance: a missing scope fails the sync with Shopify's answer, except
`read_all_orders`, whose absence the API doesn't report.

## Allowed requests

Only `POST /admin/api/2026-07/graphql.json` on the connection's own shop,
with a JSON body `{ "query", "variables" }`. The adapter doesn't read the
GraphQL document: the apps only get read scopes, so Shopify itself refuses
any change to the shop.

Answers pass through unchanged. Shopify reports GraphQL errors, throttling
included, with status 200, so the syncs read them: after each GraphQL call,
they wait 2 seconds and call again when Shopify throttled it (up to ten
times), and fail the call with `graphql_error` on any other error (ground
rules 2.11).

## Syncs

All take `connection_id`; the first two also take
`period_start` and `period_end` (ISO 8601). Each returns `done: false` after
`SYNC_TIME_BUDGET_MS` (default 25 seconds); `export-run` runs it again with the same inputs
until `done` is true. A request that fails for a transient reason (a network
error, a 429 or a 5xx) is retried twice, with a pause; any other error fails
the call with the data source's code and message (ground rules 2.11).

| Sync | Stores | Coverage entity |
| --- | --- | --- |
| `sync-shopify-orders` | orders updated from `period_start` up to now, with their agreements, sales and tax lines | `shopify_orders` |
| `sync-shopify-balance-transactions` | Shopify Payments balance transactions processed in the period | `shopify_balance_transactions` |
| `sync-shopify-order-transactions` | the order transactions those balance transactions refer to | |

**Orders.** Orders are read with a bulk operation, which Shopify runs for
seconds to minutes and which writes its result to a JSONL file. The sync
works in steps recorded in `shopify_bulk_operations`, so no request waits
for long (ground rules 2.7). `shopify_orders_next_step` names the next one:

1. `submit`: start a bulk operation for the next range of at most 31 days of
   order updates that `sync_coverage` doesn't cover yet;
2. `check`: ask for the operation's status (`node(id:)`) and record it.
   While it runs, the checks back off: every 5 seconds in its first hour,
   then every minute, and every 5 minutes after 10 hours
   (`shopify_bulk_check_interval`). A wait of up to 10 seconds is waited out
   within the request; a longer one ends the request with `done: false` and
   `retry_after_seconds`, the time to wait before calling again;
3. `load`: read the result file in pieces of 1 MiB with HTTP range requests
   and store the complete lines of each piece (`shopify_bulk_load`), which
   records how many bytes are loaded; a piece stored twice changes nothing;
4. once the file is loaded (or the operation found nothing), the range is
   recorded as covered and the next range follows.

Orders are selected by `updated_at`, because an order agreed in a period is
updated again by every later refund or edit; so the end is always now, and
`period_end` only has to follow `period_start`. As now moves on while the
sync runs, whatever is left uncovered within the last 15 minutes counts as
done; the next sync picks it up. The lines of the file are
sorted onto the tables by their shape: no `__parentId` is an order, a
`__typename` ending in `Agreement` an agreement, a `SaleTax` id a tax line,
anything else a sale; the tax lines inside a sale (`taxes`) are stored as rows
of that sale. Orders and agreements read again replace the stored version.
The file link is pre-signed, so the sync fetches it directly, without
credentials (ground rules 2.13); only links starting with the setting
`SHOPIFY_BULK_URL_PREFIX` (default `https://storage.googleapis.com/`) are
fetched. A file link expires after a week; an operation whose file isn't
loaded after six days is abandoned and its range submitted again. An
operation that fails is submitted again, but a range that fails three times
within a day fails the sync (`FT157`).

**The shop.** Once the orders are complete, `sync-shopify-orders` also reads
the shop and its plan (`shop { id name myshopifyDomain plan { ... } }`) into
`shopify_shops`, one row per connection, replaced by every finished sync.
`is_development` is true for a development store: `plan.partnerDevelopment`,
or a `plan.publicDisplayName` of `Development` (Partner Dashboard) or
`App Development` (Dev Dashboard). A development store can only take test
orders and test payments, so the normaliser keeps tests for it and leaves
them out everywhere else (live shops place test orders while setting up
checkout).

**Balance transactions** are read 100 per page, oldest first
(`sortKey: PROCESSED_AT`), over the whole part of the period that isn't
covered yet. After each page, the time from the start to the second of the
page's newest transaction is recorded as covered, so an interrupted sync
repeats at most one page. A shop without Shopify Payments has none.

**Order transactions**: a balance transaction of a payment in another
currency than the balance names its order transaction
(`sourceOrderTransactionId`), whose presentment amount and settlement rate
the normaliser uses. They are fetched 50 at a time with `nodes(ids:)`. One
Shopify answers `null` for (its order was deleted) is stored as
`{ "id": ..., "missing": true }`, so it isn't asked for again; that payment is
then priced at the official rate.

The normaliser, `normalize_shopify`, is described in
[journal](../journal.md#shopify).

## Tables

All persistent, with `data` holding Shopify's object verbatim, a unique
`(connection_id, shopify_gid)` (`shopify_gid` is `data.id`) and columns
derived from `data`.

| Table | Derived columns |
| --- | --- |
| `shopify_orders` | `order_name`, `created_at`, `processed_at`, `updated_at`, `presentment_currency`, `is_test`, `billing_country`, `shipping_country`, `customer_name`, `customer_vat_id` |
| `shopify_agreements` | `order_gid`, `agreement_type`, `happened_at` |
| `shopify_sales` | `agreement_gid`, `sale_type`, `currency`, `total_amount_minor` |
| `shopify_sale_taxes` | `sale_gid`, `currency`, `tax_amount_minor`, `rate_percentage`, `channel_liable` |
| `shopify_balance_transactions` | `transaction_type`, `transaction_date`, `currency`, `amount_minor`, `fee_minor`, `is_test`, `associated_order_gid`, `source_order_transaction_id` |
| `shopify_order_transactions` | `legacy_id`, `order_gid`, `presentment_currency`, `presentment_amount_minor`, `settlement_currency`, `settlement_currency_rate` |
| `shopify_shops` | `is_development` (one row per connection, the primary key) |
| `shopify_bulk_operations` | the engine's record of each bulk operation: range, query, status, file size and link, `loaded_bytes` |

Errors:

| Error | Code |
| --- | --- |
| A load step that doesn't continue where the last ended | `FT159` `shopify_bulk_load_invalid` |
| A range whose bulk operation failed three times within a day | `FT157` `shopify_bulk_operation_failed` |
| Shopify refused to start a bulk operation (`userErrors`) | `FT163` `shopify_bulk_submit_refused` |

`data-delete-all` deletes the rows in batches (`data_delete_raw`).

## Tests

`tests/mock/shopify.mjs` stands in for Shopify: the custom app
`e2e-shopify-client` / `e2e-shopify-secret`, the public app `e2e-shopify-app`
with a key pair that `scripts/e2e.sh` generates for each run (the mock
checks the signature and refuses a reused `jti`), bulk operations whose files
it serves with range requests, and made-up orders (EUR with VAT, USD
untaxed, gift cards, refunds), balance transactions and order transactions,
generated from a counter. Shop names choose special cases: `slow` (a bulk
operation still runs at the first check), `big` (files over 1 MiB with
multi-byte text), `nopay` (no Shopify Payments), `devstore` (a development
store whose orders and payments are all tests).
