# PayPal adapter

Data source `paypal` (`"source": "paypal"` in `source-connect`). Reads a PayPal business account through the
REST API with the account's own REST app (client credentials).

## Connecting

| Field | Value |
| --- | --- |
| `settings.mode` | `live` (`api-m.paypal.com`) or `sandbox` (`api-m.sandbox.paypal.com`); required |
| `credentials.client_id` | the REST app's client id |
| `credentials.client_secret` | the REST app's secret |

The app needs the **Transaction search** feature. The adapter exchanges the
credentials for an OAuth access token on each cold start and keeps it in
memory until five minutes before it expires; neither the token nor the
secret ever leaves the edge function.

## Allowed requests

| Method | Path | Used for |
| --- | --- | --- |
| GET | `/v1/reporting/transactions` | Transaction Search |
| GET | `/v1/reporting/balances` | balances |

## Syncs

### `sync-paypal-transactions`

Inputs: `connection_id`, `period_start`, `period_end` (ISO 8601).
Output: `{ connection_id, entity: "paypal_transactions", done, rows_written, synced_until }`.

Stores the connection's transactions of the period in `paypal_transactions`,
in pieces of 31 days (the longest period Transaction Search accepts) and
pages of up to 500, through the signing module, so a quiet year takes twelve
requests. PayPal pages only by number, so a piece with more than two pages is
cut into as many smaller pieces as it has pages, each about one page. Time in
`sync_coverage` is skipped; a piece is added there only after its last page
is stored, so an interrupted sync repeats at most that piece, and pages are
upserted, so a repeated page changes nothing.

The period is cut at PayPal's `last_refreshed_datetime` (asked for at the
start of every request); `synced_until` says where. After
`SYNC_TIME_BUDGET_MS` (default 25 seconds) it stops and returns
`done: false`; `export-run` runs it again with the same inputs until `done` is true.

Transaction Search answers `404` with the name `INVALID_REQUEST` ("Data for
the given start date is not available.") when it holds no data for a start
date, for example more than three years back or after the refresh point.
For a piece of the period, that is the expected answer for "no
transactions": the piece is stored as empty and counts as synchronised. The
request for the refresh point starts a day back, so it is never after it.
Any other `404` is a failure.

A request to PayPal that fails for a transient reason (a network error, a
429 or a 5xx) is retried twice, with a pause. Any other error, including
PayPal refusing the credentials, fails the call with PayPal's code and
message (ground rules 2.11).

## Tables

| Table | Category | Holds |
| --- | --- | --- |
| `paypal_transactions` | persistent | one row per transaction and event code: `data` (PayPal's `transaction_details` entry, verbatim) and, derived from it, `transaction_id`, `event_code`, `initiated_at`; unique per connection |

`data-delete-all` deletes the transactions in batches of 20,000
(`data_delete_raw`), so it may return `status: "more"` several times for a
large account. Deleting a connection directly deletes its transactions in
one statement, which can hit the 8 s statement timeout for a connection with
several hundred thousand transactions; `data-delete-all` doesn't have that
problem.

## Data source limits

- Transaction Search accepts at most 31 days per request and returns
  transactions only up to `last_refreshed_datetime`, about three hours
  behind; the sync clamps periods to it.
- Pages hold at most 500 transactions.
- A start date with no data (seen more than three years back, and after
  `last_refreshed_datetime`) gets `404 INVALID_REQUEST` instead of an empty
  page.

## Tests

`tests/mock/paypal.mjs` stands in for PayPal: any `client_id` starting with
`e2e-` and the secret `<client_id>-secret`, one made-up transaction every six
hours from 2025-01-01, or every two minutes for a `client_id` starting with
`e2e-dense-` (to test paging). Like PayPal, it answers 404 for a start date
after the refresh point or more than three years back.
