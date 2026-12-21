# Journal

A journal run turns the synchronised data of one or more connections into
journal entries for a period: double-entry postings with the engine's
internal accounts, VAT rate, business partner and service period. Exports
read the entries of a run and map the internal accounts to their chart of
accounts.

It works in two stages. A data source's **normaliser** (`normalize_<source>`,
see [adapters](adapters.md)) maps its raw tables to three source-independent
tables, and `journal_write_entries` posts those as journal entries:

| Table | Holds |
| --- | --- |
| `billing_documents` | invoices, credit notes and their voids, signed by their effect on the receivable (a sale is positive, a void or refund negative) |
| `billing_lines` | one line per document, VAT rate and service period: gross (`presentment_amount`) and net (`presentment_net_amount`), signed like the document |
| `balance_transactions` | movements of the processor's balance (line 0) and their fees (lines 1 and up) |
| `journal_entries` | the postings, numbered per connection in order of occurrence (`per_connection_sequence_number`) |

Amounts are in minor units (cents) of `presentment_currency`.
`base_currency_amount` is set where the data source states the rate;
`journal-add-exchange-rates` fills the rest.

## Steps

The journal has no edge functions of its own (ground rules 2.3). An export
creates its run and [`export-run`](export.md#export-run) runs the steps
below with the caller's access token; the end-to-end tests run them on their
own through the test-only function `tests/functions/test-step`. A step that
fails stops `export-run` with `{ "code", "message" }`, for example one of the
codes below.

### Creating a run (`journal_run_create`)

`export_job_create` creates the run with the export job, through the
database function `journal_run_create`. Inputs: `period_start`, `period_end` (ISO 8601),
`connection_ids` (array), `base_currency` (optional, default `EUR`).

It returns the run:
`{ journal_run_id, status, done, period_start, period_end, documents_start, base_currency, expires_at, connections, entry_count }`.

Billing documents are collected from `documents_start`, 12 months before
`period_end` (or `period_start`, if earlier), so a PRAP file sees every
invoice and credit note whose service period can still be open at the end of
the period. Entries before `period_start` are for that purpose only; an export
of the period leaves them out. Balance movements are collected from
`period_start`.

Synchronise the connections first, for the whole window from
`documents_start` (the Stripe syncs, then `sync-stripe-details`; the
Shopify syncs, then `sync-shopify-order-transactions`). The run reads what
is stored; it doesn't check coverage.

### `journal-build-run`

Inputs: `journal_run_id`.

Builds the run one connection and one calendar month (UTC) at a time
(`journal_run_step`), so each step stays inside the 8 second statement
timeout. Months are built in order, and a step that fails changes nothing.
After `JOURNAL_TIME_BUDGET_MS` (default 25 seconds) it returns `done: false`:
`export-run` runs it again until `done` is true. It returns the run, with `entry_count`
per connection and in total.

### `journal-add-exchange-rates`

Inputs: `journal_run_id`. It runs once the run is built
(`FT138` before that).

1. **Merge order.** Numbers the entries of all connections in one order
   (`sequence_number`: time, then connection, then the per-connection
   number).
2. **One-hour rule.** An entry without a rate takes the rate of a later entry
   of the same receivable and currency, on any connection of the run, that is
   at most an hour later. An invoice paid minutes after it was finalised is
   then priced like its payment, instead of producing a tiny currency gain or
   loss.
3. **Official rates.** For each currency still unpriced it fetches the
   European Central Bank's reference rates (ECB Data Portal, series
   `EXR.D.<currency>.EUR.SP00.A`) from ten days before the first entry to the
   last. Where the ECB is unavailable or has no rates for the currency, it
   fetches them from frankfurter.dev instead, which republishes the same
   reference rates. The rates are cached per user in `exchange_rates`, with
   their source (`ecb` or `frankfurter_dev`). Each entry is priced at the
   latest rate on or before its day (UTC), since no rates are published on
   weekends and holidays. Entries in the base currency take their own amount.

It returns
`{ journal_run_id, entry_count, implied, currencies_fetched, currencies_from_fallback, rates_stored, priced }`.
A second call fetches nothing. An unavailable ECB is expected and doesn't fail
the run (the one exception to ground rule 2.11); a failed frankfurter.dev
request does. The run also fails (`FT137`) if any entry is left without a
rate, for example a currency neither source publishes.

The reference rates are against the euro only. With another base currency, a
run can only use the rates the data source states and the one-hour rule.

Amounts are converted with each currency's minor unit (JPY has none), rounded
to the nearest minor unit, and a non-zero amount never becomes 0.

The rates come from `ECB_BASE_URL` and `FRANKFURTER_BASE_URL` (settings,
defaults `https://data-api.ecb.europa.eu` and `https://api.frankfurter.dev`);
the end-to-end tests point them at mocks, where the ECB is always unavailable
for CHF. The requests carry no credentials.

## Accounts

The debit side of a billing document is `accounts_receivable`; the credit side
is `revenue`, `voided_revenue`, `credit_notes` or `voided_credit_notes`
(`gift_card_liability` and `revenue_marketplace_liable_vat` where the line
says so). A balance movement debits `<source>_balance` and credits, by its
kind, `accounts_receivable`, `<source>_fees`, `transfer_<source>_payouts`,
`transfer_<source>_topups`, `<source>_reserved_funds`,
`<source>_financing_liabilities`, `contributions` or `needs_clarification`.
A receivable posting without a receivable id (an invoice number) can't be
cleared, so it goes to `needs_clarification` instead. Postings worth zero are
left out.

## Stripe

`normalize_stripe`:

- **Documents.** An invoice is a sale when it is finalised and a `sale_void`
  when it is voided; a credit note is a `refund` when issued and a
  `refund_void` when voided. The business partner is the invoice's customer
  name, the country is taken from the shipping details, then the customer's
  shipping address, then the billing address, and the VAT id is the
  customer's `eu_vat` tax id (the one matching the country first). Only the
  sale links the invoice PDF that `sync-stripe-details` archived.
- **Lines.** One per document, tax rate and service period: net = `amount`
  minus `pretax_credit_amounts` minus inclusive taxes, gross = net plus all
  taxes of the line. Shipping is its own line. A credit note line takes the
  service period of the invoice line it credits.
- **Balance transactions** of the period, classified by
  `reporting_category`, with Stripe's exchange rate, the receivable of the
  invoice their payment intent paid, and their fees. Transactions in the same
  second are ordered by id.

It refuses data it can't post faithfully, with its own error code:

| Code | Name | Meaning |
| --- | --- | --- |
| `FT131` | `stripe_lines_incomplete` | an invoice or credit note still has line items Stripe cut off: run `sync-stripe-details` first |
| `FT132` | `stripe_multiple_tax_rates` | a line or shipping carries more than one tax on a non-zero base |
| `FT133` | `stripe_shipping_tax_rate_missing` | shipping tax without the rate that produced it |
| `FT134` | `stripe_net_mismatch` | the lines' nets don't add up to `total_excluding_tax` |
| `FT135` | `billing_documents_unbalanced` | a document's lines don't add up to its total (any source) |

## Shopify

`normalize_shopify`:

- **Documents.** Every sales agreement of an order that isn't a test, dated
  its `happenedAt`: an order or order edit is a `sale`
  (`shopify_order.agreed`, `shopify_order.edited`), a refund or return a
  `refund` (`shopify_order.refunded`). Shopify signs refund sales negative
  already. The receivable is `Shopify` followed by the order name
  (`Shopify#1001`): an order name is not an invoice number, so Shopify
  receivables get a namespace of their own. Belegfeld 1 of the DATEV export
  reads `Shopify-1001`. The business partner
  is the customer's name if stored, otherwise `Shopify-Kunde <customer
  number>` (the sync reads no protected customer data), the country is the
  shipping country, then the billing country, and the VAT id the purchasing
  company location's tax registration id.
- **Lines.** Each sale is classified once, in this order: a gift card sale
  (`gift_card`, to `gift_card_liability`, rate 0); a sale whose tax line the
  sales channel is liable for (`marketplace_liable_vat`, to
  `revenue_marketplace_liable_vat`, rate 0, without the channel's VAT); a
  sale with one tax line (`tax_line`, its rate); an untaxed sale (`untaxed`,
  rate 0). Lines are summed per kind and rate, gross and net (gross minus
  Shopify's tax lines). The document's total is the sum of its lines, so a
  marketplace-liable sale counts without the VAT the channel remits.
- **Balance transactions** of the period that aren't tests, classified by
  `type` (`shopify_balance_transaction_kind`), with their fee as line 1.
  A payment in another currency than the balance carries its order
  transaction's own amount and currency, and Shopify's settlement rate when
  the balance is in the base currency. Transactions in the same second are
  ordered by Shopify's id.
- **Development stores.** Tests are left out only in live shops. When the
  connection's shop is a development store (`shopify_shops.is_development`,
  see [Shopify](adapters/shopify.md)), test orders and test balance
  transactions count like real ones, so a development store can be
  exported. A shop not read yet counts as live.

It refuses data it can't post faithfully:

| Code | Name | Meaning |
| --- | --- | --- |
| `FT160` | `shopify_sale_currency_mismatch` | a sale isn't in its order's presentment currency |
| `FT161` | `shopify_agreement_type_unknown` | an agreement type other than order, edit, refund or return |
| `FT162` | `shopify_multiple_tax_lines` | a sale with more than one tax line, which has no single rate |

## PayPal

`normalize_paypal`: PayPal has no documents;
every transaction of the period is a balance movement.

- **Balance transactions.** Each transaction, classified by its event code
  (`paypal_balance_transaction_kind`: payments, refunds and chargebacks
  settle receivables; fees, top-ups, payouts and reserves; anything else is
  `unclassified` and posts to `needs_clarification`), with its fee as
  line 1. The receivable is the merchant's `invoice_id`; the business
  partner the payer's name and the shipping, then the payer's country.
- **Currency conversion.** A payment in another currency comes with two
  conversion legs (`T0200`-`T0202`) referring to it. They aren't booked; they
  give the rate (the converted amount over the amount converted), which
  prices the payment and its fee when the target is the base currency and
  both legs are at least 100 minor units. Otherwise the official rates
  price it.
- Transactions in the same second are ordered by PayPal's id.

| Code | Name | Meaning |
| --- | --- | --- |
| `FT164` | `paypal_amount_unreadable` | a transaction without a readable amount |

## Data lifetime and limits

All journal tables are expiring: a run and everything built for it expire one
day after the run was created. Cached exchange rates (`exchange_rates`) are
persistent and per user, kept until the user is deleted. `data-purge-expired` deletes expired runs,
`data-delete-all` deletes all of them (the rows in batches).

| Limit | Value | Error |
| --- | --- | --- |
| Period of a run | 12 months | check `journal_runs_period_limit` |
| Data sources | those with a normaliser (Stripe, Shopify, PayPal) | check `journal_run_connections_source_valid` |
| Period end before start | | `FT104` |
| Connection or run not found | | `FT105` |
| An entry without an exchange rate | | `FT137` `journal_exchange_rate_missing` |
| Exchange rates before the run is built | | `FT138` `journal_run_not_complete` |

## Adding a data source

Write `normalize_<source>(run_id, connection_id, from, to)`, which replaces
the source's billing documents and balance transactions of `[from, to)`, add
its branch to `journal_run_step` and its name to
`journal_run_connections_source_valid`, in `supabase/schemas/`, and generate
the migration ([schema changes](schema-changes.md)).
