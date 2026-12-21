# Adapters

An adapter connects the engine to one data source, such as Stripe, Shopify
or PayPal. It reads the user's data from the data source and writes it to
Supabase, where the rest of the engine (journal entries, exports) picks it
up. Every adapter has the same interface, so adding a data source doesn't
change anything outside the adapter except a few lists that name every data
source, such as the registry `_shared/sources/index.ts`.

The binding rules are in [ground-rules.md](ground-rules.md), section
"Data sources and adapters" (rules 2.12 to 2.15). This guide explains them
and walks through adding a new adapter. Mollie is used throughout only as an
example of a data source: the engine has no Mollie adapter.

Built so far: [PayPal](adapters/paypal.md), [Stripe](adapters/stripe.md) and
[Shopify](adapters/shopify.md). The API of `source-connect` and
`source-disconnect`, the error codes and the remaining checks are in [connections.md](connections.md).

## The parts of an adapter

| Part | Name | Does |
| --- | --- | --- |
| Signing module | `_shared/sources/<source>.ts` | Checks what `source-connect` stores and signs the syncs' requests to the data source; the only code that sees a credential |
| Registry entry | `_shared/sources/index.ts` | Lets `source-connect` store connections of the data source |
| Syncs | `sync-<source>-<entity>`, one step per entity in `_shared/sync/<source>.ts`, which `export-run` runs | Read one entity for a period, page by page, and store it |
| Raw tables | `<source>_<entity>` | The data source's objects, verbatim |
| Normaliser | `normalize_<source>` | SQL that maps the raw tables to the shared, source independent tables |
| Mock API | `tests/mock/<source>.mjs` | A made-up, deterministic stand-in for the data source's API, for the end-to-end tests |

All adapters share two tables:

| Table | Category | Holds |
| --- | --- | --- |
| `connections` | persistent | one row per connected account: `owner_id`, `source`, `settings` (jsonb) and `secrets` (jsonb, encrypted) |
| `sync_coverage` | persistent | which periods of which entity are already synchronised |

`connections` has no label or other display data: the user interface is the
integration's. `settings` holds what the adapter needs in clear, such as the
connected Stripe account's id under a platform key or a shop's domain.
Only `source-connect`, called with the secret key, writes a connection, so
the integration vouches for the account in `settings` (rule 2.14).

## How a request flows

```
sync-<source>-<entity> ──(user token, connection_id, request)──▶ signing module (imported, same request)
                                                                    │ 1. read the connection with the user's token (RLS)
                                                                    │ 2. decrypt its secrets
                                                                    │ 3. check method and path against its allowlist
                                                                    │ 4. add authentication, choose host and account
                                                                    ▼
                                                                data source API
                                                                    │
sync code ◀──────────────────────── status, headers, body, unchanged ┘
```

The sync code never sees a credential: it hands the module a request
description and the connection id (`sourceFetch` in
`supabase/functions/_shared/adapter.ts`) and gets the data source's response
back. The module never decides what to fetch: paging, periods, retries on
rate limits and parsing stay in the sync, so the module stays small. It is
imported, not called over HTTP (rule 2.2).

The adapter's methods and paths, listed in the module, are its allowlist
(rule 2.15).

## Connecting: `source-connect` and `source-disconnect`

An adapter has no edge function of its own. Two entry points serve every
data source, and only the integration calls them, with the secret key
([connections.md](connections.md)):

- `source-connect` reads `source` from the body, looks the adapter up in the
  registry `_shared/sources/index.ts` and lets its signing module check and
  normalise `settings` and `credentials` (`connect` in the `AdapterSpec`).
  With a user key, the module gets the key in `credentials` and the entry
  point encrypts it into `secrets`; with a platform key, `settings` names the
  account the integration established, for example
  `{ "account_id": "acct_…" }`.
- `source-disconnect` needs no data source: it deletes the connection the id
  names, with its rows and files, whatever its source.

Neither checks a key: an invalid key or a missing permission fails the first
sync (rule 2.15).

### Secrets

The signing module and `source-connect` read their secrets from the edge
functions' environment:

| Secret | When |
| --- | --- |
| `ADAPTER_KEY_ENCRYPTION_KEY` | Shared by all adapters, encrypts `connections.secrets` |
| `ADAPTER_<SOURCE>_PLATFORM_KEY` (or similar) | Only for adapters with a platform key |
| `ADAPTER_<SOURCE>_BASE_URL` | Optional, points the adapter at the mock server in CI |

They are deployment inputs (rule 2.10), never in the repository.

## Syncs: `sync-<source>-<entity>`

One step per entity, for example `sync-mollie-payments`: a function in
`_shared/sync/<source>.ts`, not an edge function of its own (rule 2.3). The
[export](export.md) runs it inside `export-run` with the caller's access
token; the end-to-end tests run it on its own through the test-only function
`tests/functions/test-step` (`POST /functions/v1/test-step/sync-<source>-<entity>`).
All syncs have the same inputs and output.

Inputs:

| Input | Meaning |
| --- | --- |
| `connection_id` | The connection to synchronise |
| `period_start`, `period_end` | The period the caller needs, as ISO timestamps |

Output:

```json
{ "connection_id": "…", "entity": "mollie_payments", "done": false, "rows_written": 1200 }
```

How it works:

1. Ask `sync_pending_ranges` which parts of the period this entity hasn't
   covered yet.
2. For each part, page through the data source with the signing module, and
   upsert each page into the raw table as it arrives.
3. Mark what is stored covered with `sync_mark_covered`: after the part's
   last page, or after each page where the data source lists by time.
4. Stop starting pages once `SYNC_TIME_BUDGET_MS` (25 seconds by default)
   has passed and return `done: false`. The next run of the step
   continues with the first part that isn't covered (rule 2.7). Repeating a
   page is safe because every write is an upsert. A sync that has to wait for
   the data source returns `retry_after_seconds`.

A request that fails for a transient reason (a network error, a 429 or a
5xx) is retried twice, with a pause; any other failure stops the sync with
the data source's code and message (rule 2.11).

Sync code sends its requests through `sourceJson` (and pre-signed links
through `fetchPublic`) in `_shared/sync/common.ts`, which record every
attempt in the [request log](request-log.md): what was asked, the status, the
number of records (give `inspect` a function that counts them) and the data
source's error.

The [export](export.md) runs a connection's syncs itself, in the order its
`export_job_create` plans them; adding an adapter adds its syncs to the
export's dispatch table (`SYNCS` in `_shared/export.ts`).

## Raw tables and the normaliser

Each entity has a raw table `<source>_<entity>` with `owner_id`,
`connection_id`, the data source's id and the object as `data jsonb`. Keeping
the objects verbatim means a fix in the normaliser never needs a new sync.

The normaliser is SQL, `normalize_<source>(run_id, connection_id, from, to)`,
that reads the raw tables of one connection for one part of a journal run
and writes the shared, source independent tables: `billing_documents`,
`billing_lines` and `balance_transactions` ([journal](journal.md)). Journal entries and exports only read those. The
normaliser must work in bounded batches, because the user's role has an
8 second statement timeout.

## Adding an adapter: Mollie as an example

The engine doesn't support Mollie. It stands in for whichever data source you
add: replace `mollie` with your source's name.

1. **Decide the authentication.** Mollie offers API keys per profile and
   OAuth through Mollie Connect. An API key is a user key: the user pastes it,
   and the adapter stores it encrypted. Mollie Connect would be a platform
   key, with the integration's OAuth flow passing the organisation's id to
   `source-connect`. Start with one; the other can be added to the same
   signing module later.
2. **List the entities** the accounting needs, for example payments, refunds,
   chargebacks, settlements and invoices, and the API paths for each. These
   paths are the signing module's allowlist.
3. **Declare the raw tables** `mollie_payments`, `mollie_refunds`, … in
   `supabase/schemas/public/tables/` with their policies, comments
   (`category: persistent`) and grants to `authenticated`, add
   `mollie` to the allowed values of `connections.source` and
   `sync_coverage`'s jobs, and generate the migration
   ([schema changes](schema-changes.md)).
4. **Write the signing module** `supabase/functions/_shared/sources/mollie.ts`
   (an `AdapterSpec`: its routes, `connect` and `authorize`) and add it to
   the registry `supabase/functions/_shared/sources/index.ts`, so that
   `source-connect` accepts `"source": "mollie"`. The adapter gets no edge
   function (rule 2.12).
5. **Write one sync per entity** in `_shared/sync/mollie.ts`, by copying an
   existing one and changing the paths, the paging (Mollie pages with a
   `from` cursor and `_links.next`) and the target table. Add each sync to
   `STEPS` in `tests/functions/test-step/index.ts` so the end-to-end tests
   can run it on its own. Syncs get no edge function (rule 2.3).
6. **Add the syncs** to the export: `SYNCS` in `_shared/export.ts` and the
   plan in `export_job_create`.
7. **Write `normalize_mollie`** and add it to `journal_run_step` ([journal](journal.md#adding-a-data-source)).
8. **Write a mock** of the API in `tests/mock/mollie.mjs` (made-up,
   deterministic data; register it in `tests/mock/server.mjs`, point
   `ADAPTER_MOLLIE_BASE_URL` at it in `scripts/e2e.sh`) and add the tests:
   pgTAP for the tables' policies, Deno tests for the signing
   module's allowlist and key handling, and an end-to-end test that syncs
   a period against the mock server and checks the rows.
9. **Document the adapter** in `docs/adapters/mollie.md`: its entities, its
   authentication and anything the data source does unusually. Add its
   request schema to [openapi.yaml](openapi.yaml): a `MollieConnectRequest`
   with `source: mollie`, listed in `ConnectRequest`'s `oneOf` and
   discriminator mapping. Add `mollie` to `ALL_SOURCES` in
   `quickstart/console/server.ts` if the console should offer it.

## What an adapter can't do

- **IP allowlists.** Edge functions have no fixed outbound IP address, so a
  data source that only accepts requests from allowlisted IPs needs a proxy
  with a fixed address between the engine and the data source.
- **Large files.** An edge function holds one response or file piece in
  memory at a time (rule 2.8). Bulk exports that the data source offers as
  pre-signed links (Shopify's bulk operations) are fetched by the sync
  directly, piece by piece with range requests.
- **Webhooks from the data source.** The engine has no webhook triggers
  (rule 2.6). Adapters pull data when they are called.
