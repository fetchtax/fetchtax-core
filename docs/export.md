# DATEV EXTF export

An export job turns the data of one or more connections for a period into
**one ZIP** in Supabase Storage: a DATEV EXTF booking file
(`EXTF_Buchungsstapel_<YYYYMM>.csv`) per month, the [PRAP file](#the-prap-file)
of deferred revenue, the DATEV DXSO
[document packages](#document-packages) with the invoice PDFs, and a
`README.txt`. The engine
doesn't offer the ZIP for download; the integration reads it from Storage (ground rules 4.3, and the [ZIP engine](zip-engine.md)).

Data sources: Stripe, Shopify and PayPal (the sources with a normaliser, see
[journal](journal.md)).

## Entry points

The integration calls them with `POST /functions/v1/<name>`, the user's
access token and a JSON body with the inputs (ground rules 2.4). A failure
answers with a non-2xx status and `{ "code", "message" }`, for example one of
the [errors](#errors) below.

| Function | Inputs |
| --- | --- |
| `export-create-job` | `period_start`, `period_end`, `connection_ids`, `datev`, `account_rules`, `base_currency` |
| `export-run` | `export_job_id` |

### `export-create-job`

- `period_start`, `period_end`: ISO 8601, whole calendar months in UTC
  (`2026-01-01T00:00:00Z` to `2026-04-01T00:00:00Z` is January to March),
  at most 12 months.
- `connection_ids`: the connections to export, at most 20.
- `datev`: `{ consultant_number, client_number, gl_account_length,
  fiscal_year_start_month }` (Beraternummer, Mandantennummer,
  Sachkontenlänge, first month of the fiscal year).
- `account_rules`: see [Account rules](#account-rules).
- `base_currency`: optional, default `EUR`.

Creates the job with its journal run and returns
`{ export_job_id, status: "building", done: false, step, journal_run_id, period_start, period_end, files, expires_at, ... }`.
Nothing runs yet.

### `export-run`

Call it with the `export_job_id` until it returns `done: true`. Each call
performs steps until `EXPORT_TIME_BUDGET_MS` (default 25 seconds) has passed;
every step is recorded in Supabase, so the next call continues where the last
one stopped (ground rules 2.7). Before calling again, wait
`retry_after_seconds`: it is 0 unless a sync is waiting for its data source.
A Shopify bulk operation is checked every 5 seconds in its first hour, within
the run; after that every minute, and after 10 hours every 5 minutes, and the
run returns at once with the time to the next check. Calling earlier works,
but only spends a request. A request that does a ZIP build step returns right
after it, because one such step may use most of a request's CPU time. `step`
says where the job is:

1. `sync`: runs the connections' syncs, in the same request (their code is
   imported, ground rules 2.2). Stripe: invoices, voided
   invoices and credit notes from 12 months before the end of the period (for
   the PRAP file), invoice payments and balance transactions over the period,
   then `sync-stripe-details`. Shopify: orders updated from 12 months
   before the end of the period up to now, balance transactions over the
   period, then `sync-shopify-order-transactions`. PayPal: its
   transactions over the period. Each until it returns `done`.
2. `build_journal`: `journal-build-run`.
3. `exchange_rates`: `journal-add-exchange-rates`.
4. `map_accounts`: applies the account rules, one connection at a time.
5. `plan_files`: checks every entry of the period (see [Errors](#errors)) and
   plans the files, with the PRAP file when revenue is deferred. A defect fails here, before any file is written: a booking
   file that leaves entries out is worse than none.
6. `plan_documents`: freezes the [documents](#document-packages) the entries
   link and packs them. A PDF missing from Storage fails here.
7. `write_file`: renders each file in Supabase and stores it in the `exports`
   bucket.
8. `write_package_xml`: renders each package's `document.xml` into the
   `exports` bucket.
9. `package_zip_create`, `package_zip_build`: a ZIP job per package
   (`document.xml` and its PDFs).
10. `zip_create`, `zip_build`: `zip-create-job` and `zip-build-job` for the
    files and the package ZIPs.

When the ZIP is complete it returns
`{ export_job_id, status: "complete", done: true, archive_bucket, archive_path, files, completed_at, expires_at, ... }`.
A complete job returns the same result again. Any failure fails the call
with the error of the step (ground rules 2.11); calling again
repeats that step, so a failure caused by data has to be fixed first (new
account rules need a new job).

## Account rules

Each side (debit, credit) of each journal entry takes the external account of
the first rule, in array order, whose conditions all match:

```json
{
  "internal_account": "revenue",
  "external_account": "8336",
  "vat_rate": 19,
  "region_scope": "eu_other",
  "country_codes": ["AT"],
  "business_partner_vat_id_provided": true,
  "external_tax_code": "3",
  "eu_treatment": "reverse_charge",
  "valid_from": "2026-01-01",
  "valid_to": "2027-01-01"
}
```

Only `internal_account` (one of the [journal's accounts](journal.md#accounts))
and `external_account` are required. The conditions:

| Field | Matches |
| --- | --- |
| `vat_rate` | the entry's VAT rate; never an entry without one |
| `region_scope` | `domestic` (DE), `eu_other` (another EU member state on the entry's day), `third_country`, or `countries` (with `country_codes`), from the business partner's country; never an entry without one |
| `business_partner_vat_id_provided` | whether the entry has a VAT id (`false` also matches entries without a business partner) |
| `valid_from`, `valid_to` | the entry's UTC day, from inclusive, to exclusive |
| `eu_treatment: "oss"` | only entries with a positive VAT rate |

A matched side carries the rule's `external_tax_code` (BU-Schlüssel) and
`eu_treatment` (`reverse_charge` or `oss`) into the booking line. Fields 40 and
41 hold the customer's VAT id (reverse charge) or the destination country
(OSS, `EL` for Greece) and the VAT rate.

EU member states and their dates are reference data in `eu_member_states`
(ground rules 3.7).

## The files

Each EXTF file is a DATEV Buchungsstapel, format 700, version 13, UTF-8 with a
byte order mark, CRLF line endings, 125 fields per line. Lines are in the
run's merged order (`sequence_number`). The postings are not locked
(Festschreibung 0). Entries before the period (the journal run also holds 12
months of earlier documents, for the PRAP file) and entries with a zero
amount are left out.

## The PRAP file

`PRAP_<YYYYMM>.csv`, named by the last month of the period, lists the
passive Rechnungsabgrenzung (deferred revenue) at the end of the period:
every entry of the journal run (which holds 12
months of documents before the period) whose service period ends after the
period, with a net amount. Only invoices and credit notes carry a service
period today (Stripe line items).

- Columns: `Ereignis` (Invoice, Invoice Void, Credit Note, Credit Note Void),
  `Rechnungsnr.`, `Geschäftspartner`, `GP-Land`, `Erlöskonto`,
  `Debitorkonto`, `Datum`, `Startdatum`, `Enddatum`, `Laufzeit` (months),
  `Netto` (in the base currency), `Rest` (what is left after the last month of
  the period), then one column per month for 24 months from that month on.
- Each month's share counts days 30E/360 (Excel's `DAYS360(...; TRUE)`), is
  rounded to the cent, and the last month takes the remainder, so the shares
  add up to `Netto`.
- UTF-8 with a byte order mark, `;` separated, CRLF; a text field starting
  with `=`, `+`, `-` or `@` gets an apostrophe so spreadsheets don't read it as
  a formula.
- No such entries, no file.

## Document packages

The invoice PDFs behind the booking lines go into DATEV DXSO packages (DATEV
XML interface, `Document_v060.xsd`), which the export's ZIP holds next to the
booking files as `documents_<consultant>_<client>_<NNN>.zip`. Each package is a
ZIP of a `document.xml` and the PDFs, named `<GUID>.pdf`. Each booking line
whose entry has a PDF links it in field 20 (Beleglink) as `BEDI "<GUID>"`, so
DATEV attaches the document to the posting. Transfer the packages before the
booking files.

- **Which documents.** Every PDF the entries of the period link: today the
  invoices `sync-stripe-details` archived (Shopify and PayPal have none).
- **The guid** is a UUID v5 of the job and the PDF's path, in upper case, so
  the booking file and the package agree without storing anything and the
  same invoice gets a new guid in a new job.
- **Packing**: in guid order, a package takes documents
  until the next would pass 2,500 documents or 100,000,000 bytes of PDFs; a
  job has at most 999 packages.
- Each package is built by the [ZIP engine](zip-engine.md) as a ZIP job of its
  own, whose archive the export's ZIP then holds. The package ZIPs stay in the
  `zip-archives` bucket until their ZIP jobs expire (14 days).
- Jobs without documents have no package.

## Data lifetime and limits

Export jobs, their syncs, rules, files, packages and documents are
expiring: 1 day after the job was created. A complete job then lives as long as its ZIP (14 days). The
rendered files and `document.xml` files in the `exports` bucket expire after
1 day either way; the ZIP
holds them. `data-purge-expired` deletes expired jobs and files,
`data-delete-all` all of them.

| Limit | Value | Error |
| --- | --- | --- |
| Period | whole calendar months (UTC) | check `export_jobs_period_months` |
| Period length | 12 months | check `journal_runs_period_limit` |
| DATEV settings | consultant 1001–9999999, client 1–99999, account length 4–8, month 1–12 | checks `export_jobs_datev_*`, `export_jobs_gl_account_length_valid`, `export_jobs_fiscal_year_start_month_valid` |
| Entries per month | 50,000 | `FT147` `export_month_entry_limit` |
| File size | 100 MiB | `exports` bucket limit |
| Documents per package | 2,500 documents, 100,000,000 bytes | a new package starts |
| Packages per job | 999 | check `export_job_packages_index_limit` |

The journal's own limits also apply ([journal](journal.md#data-lifetime-and-limits)).

## Errors

| Code | Name | Meaning |
| --- | --- | --- |
| `FT140` | `export_entries_unmapped` | a side of an entry matches no account rule |
| `FT141` | `export_tax_code_unusable` | the sides' tax codes differ, or one isn't 1 to 4 digits, or is 49 |
| `FT142` | `export_eu_treatment_conflict` | the sides name different EU treatments |
| `FT143` | `export_account_pair_unusable` | an account isn't digits, is longer than the account length + 1, is all zeros, or both sides are the same |
| `FT144` | `export_exchange_rate_unusable` | a foreign currency entry has no rate, or one DATEV can't hold |
| `FT145` | `export_tax_rate_unrepresentable` | an EU treatment with a rate DATEV can't hold, or OSS without a rate |
| `FT146` | `export_oss_country_missing` | an OSS entry has no country |
| `FT148` | `export_file_not_stored` | Storage doesn't hold the rendered file |
| `FT149` | `export_job_step_invalid` | a step was recorded out of order |
| `FT165` | `export_document_missing` | an entry's PDF isn't in Storage (for example deleted after the sync) |
| `FT166` | `export_prap_account_unexpected` | an entry with a service period credits neither revenue nor credit notes |
| `FT167` | `export_prap_period_too_long` | a service period runs past the PRAP file's 24 months |
| `FT105` | | job, journal run or ZIP job not found (or expired) |
