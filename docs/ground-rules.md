# Ground rules

These rules bind every change in this repository. A change that breaks one
first changes this document, in its own pull request. Every rule binds except
a "should": deviate from that only with a reason written in the pull request.

## 1. Scope

1. fetchtax-core is a headless engine: one Supabase project (database,
   Storage and edge functions) and no other server, runtime or workflow tool.
2. It works without the share.fetch.tax frontend. Any application or test
   harness, "the integration", drives it over HTTP, through the interface in
   rules 6.8 to 6.10.
3. The engine only knows "the current user". The integration decides what a
   user is: a person, a workspace, a client or anything else.
4. The repository is the source of truth. Every Supabase object (tables,
   functions, policies, buckets, edge functions) is defined here and
   deployable from scratch. Nothing is configured by hand in a dashboard.
5. The code is licensed under AGPL-3.0. The repository holds no secrets and
   no personal data; `scripts/check-secrets.sh` enforces this in CI.
6. `quickstart/` may hold one **example integration**: a Docker self-hosting
   setup (Supabase's Docker Compose stack at a pinned release, the engine
   deployed by the pipeline, and a small web console). It is not part of the
   engine, so rule 1.1 and sections 2 to 5 don't apply to it. Like any
   integration, it uses only the engine's entry points and keeps the secret
   key on its server side, and the engine never depends on it. Rule 1.5 applies to it, and CI tests it from scratch.

## 2. Edge functions

1. The engine's code runs only as Supabase Edge Functions (Deno, TypeScript)
   and as SQL in the database. It runs the same on hosted Supabase (Free plan
   included), self-hosted Supabase and the local stack, and uses no feature
   only one of them has.
2. An edge function never calls another edge function of the engine. Shared
   code lives in `supabase/functions/_shared/` and is imported.
3. The engine deploys only functions that the integration calls: one
   **entry point** per operation, named `<area>-<action>` in lowercase (for
   example `export-run`, `data-delete-all`). The steps of an operation, such as a sync or building a
   journal or a ZIP archive, are shared code that the entry point imports.
   Functions that only serve tests live in `tests/` and are never deployed.
4. Entry points take `POST` with a JSON body and return one JSON object. Each
   feature documents their inputs and results.
5. Every call carries a user's access token (`Authorization: Bearer <token>`)
   and the publishable key (`apikey`), except calls to `source-connect` and
   `source-disconnect` (rule 3.10). The function makes all its Supabase calls with that token and
   doesn't check it itself or rely on `verify_jwt`: Supabase checks it on
   every call, so an invalid token fails the first one.
6. Only a call from the integration starts the engine: no schedules, no cron,
   no database webhooks, and no endpoints for data sources or other third
   parties.
7. Every request responds within 60 seconds and stays within the hosted
   platform's limits (Free plan: 150 seconds wall clock, 2 seconds of CPU,
   256 MB of memory). Longer work is resumable: it stores its progress in
   Supabase after each step, the response says whether work remains, the
   next request continues where the last one stopped, and repeating a step is
   safe. Time budgets are settings (rule 2.10) whose defaults respect these
   limits.
8. A function holds at most one data source response or one stored file piece
   in memory at a time, and streams bodies where it can.
9. Logs never contain access or refresh tokens, API keys, passwords,
   credentials of connected services, signed download links or the content of
   a user's data. Ids, counts, sizes and error messages may be logged.
10. The Supabase URL and keys come from the platform's environment
    (`SUPABASE_URL`, `SUPABASE_PUBLISHABLE_KEYS`). Every other setting, such
    as a time budget or a data source's base URL, is an edge function secret
    with a documented default; code never hard-codes a deployment's value.
    Edge function secrets, including platform keys and the key that encrypts
    user keys (rule 2.14), are deployment secrets, passed to the pipeline
    (rule 7.2) and never in the repository.
11. Functions validate inputs only as far as they need to read them, and
    don't translate or recover from errors. A failed request to Supabase or a
    data source is a hard error: the function stops and responds with a
    non-2xx status and `{ code, message }` carrying the failed request's code
    and message (for example a limit's `FT...` code). A failure is a bug, in
    the integration or the engine, fixed in code, not by an error handler.
    "Failed" means unexpected: a non-2xx answer that the data source
    documents as a normal result, such as "no data for this period", is not a
    failure. Two things are allowed: retrying a transient failure (a network
    error, a 429 or a 5xx) a few times with a pause, and, for an external
    public source with a documented fallback, asking the fallback, which then
    fails like any other request (exchange rates: ECB, then frankfurter.dev).

### Data sources and adapters

Data sources are the services the engine reads a user's data from, such as
Stripe, Shopify and PayPal. An **adapter** connects the engine to one data
source; [adapters.md](adapters.md) describes how to write one.

12. Two entry points serve every data source: `source-connect` stores a
    connection for the data source its body names, and `source-disconnect`
    removes a connection, whatever its data source. An adapter consists of:
    - a **signing module**, `_shared/sources/<source>.ts`, which checks what
      `source-connect` stores for its data source and which sync code
      imports;
    - its entry in the registry of data sources, `_shared/sources/index.ts`,
      the one list that `source-connect` reads;
    - one sync step per entity of the data source, in
      `_shared/sync/<source>.ts`, which `export-run` runs;
    - the tables those syncs write and the SQL that normalises them.

    Every adapter has the same interface, so the rest of the engine doesn't
    depend on which data sources exist, and adding one adds no edge
    function.
13. Only the signing module authenticates to the data source. Sync code hands
    it a request description and a connection id; the module reads the
    connection with the user's access token (so the user must be allowed to
    use it), decrypts the secrets, adds the authentication, sends the request
    and returns the response. Sync code never sees a credential of a data
    source, persistent or short-lived, and never calls a data source's API
    itself, except for links that need no authentication, such as pre-signed
    download links.
14. Connections are stored in one table, `connections`, owned by the user:
    the data source, `settings` (what the adapter needs in clear, such as the
    connected account's id under a platform key) and `secrets` (encrypted with
    a key only the edge functions hold, so the user's token alone can't read
    them in clear). Users can read and delete their connections but not write
    them. Only `source-connect` and `source-disconnect` write and remove them
    (rule 3.10), so the integration vouches for which account a user may use.
    - A **user key** (an API key, a client id and secret, or a refresh token
      that the user provides) is stored in `secrets`. It reaches the engine
      only through `source-connect` and is never logged or returned.
    - A **platform key** (a key of the deployment, such as a Stripe Connect
      platform key) is an edge function secret. The integration establishes
      which account the user may use, for example with an OAuth flow, and
      passes it to `source-connect` in `settings`.
15. The signing module sends requests only to its own data source's API
    host, for the account the connection allows, and doesn't inspect or
    change request or response bodies. Connections get only read permissions
    at the data source, so the data source refuses any change. Nothing checks
    a key in advance: an invalid key or a missing permission fails the sync
    with the data source's answer (rule 2.11).

## 3. Supabase

1. At runtime, all access goes through the Supabase APIs (Data API, Storage
   API and Edge Functions), with the user's access token and the publishable
   key (exception: rule 3.10). Nothing in the engine opens a Postgres
   connection.
2. Only the deployment pipeline connects to Postgres directly, to apply
   migrations (rule 7.3). The database password is a deployment secret and
   never reaches a runtime component.
3. The engine uses the current API keys (publishable and secret), not the
   legacy `anon` and `service_role` keys. Only the integration holds the
   secret key, to manage users and to call `source-connect` and
   `source-disconnect` (rule 3.10).
   Edge functions are never given the secret key, a database password or any
   other credential that bypasses row level security.
4. The database schema is declared in `supabase/schemas/`: one file per
   table, view or function, with its comments, policies, triggers and grants,
   in the layout that `supabase db schema declarative generate` writes, each
   holding the object as it is now. A schema change edits these files and,
   in the same pull request, adds the migration that
   `supabase db schema declarative sync` generates from them to
   `supabase/migrations/` ([schema-changes.md](schema-changes.md)).
   - A generated migration may be edited before it is merged, only to add
     what the files can't express. A merged migration is never edited.
   - Rows that only migrations write (the content of reference tables, rule
     3.7) and storage buckets with their settings are not in the schema
     files. They are hand-written in the migration that changes them.
   - Schema files grant every privilege the engine needs explicitly, to
     `authenticated` only, and never rely on default privileges. The one
     exception: `service_role` gets `select`, `insert` and `update` on
     `connections`, for `source-connect` and `source-disconnect` (rule 3.10). The engine works
     whether or not the project grants API access to new tables
     automatically; that setting should stay off.

### Ownership and access

5. Every row belongs to exactly one user, except in reference tables: its
   table has `owner_id uuid not null default auth.uid() references
   auth.users (id) on delete cascade`, or references a parent row that has
   one, with `on delete cascade`.
6. Every table has row level security enabled and policies for every
   operation the engine needs, including delete (section 5). Outside
   reference tables, they restrict access to `owner_id = (select
   auth.uid())`. A table without a policy is an error, not a locked table.
7. Data that belongs to no user is allowed only as **reference data**:
   public facts that are the same for every user and that anyone could look
   up, such as the EU member states and their accession dates. A reference
   table has no `owner_id`, users can only read it (a `select` policy for
   `authenticated` and no other grants), and only migrations write it. Data
   from a user, a user's connected service or a call at runtime is never
   reference data, even if it is public, because no user may write rows that
   other users read.
8. Database functions are `security invoker`. A `security definer` function
   needs an amendment to these rules that names it and explains why the
   user's own rights aren't enough.
9. Storage buckets are private. Every object path starts with the owner's
   user id (`<user_id>/...`), and storage policies restrict each user to
   their own prefix.
10. Edge functions act with the caller's access token and never use the
    secret key, except `source-connect` and `source-disconnect`. These accept
    only calls made with the secret key, which the integration sends:
    `source-connect` writes `connections`, and `source-disconnect` deletes a
    connection of the owner the integration names, with its rows and files. They never
    store the key or use it for anything else.

## 4. Data lifetime and limits

### Categories

Every table and every kind of stored file belongs to exactly one category,
which the table or bucket comment states (`category: expiring`,
`category: persistent` or `category: reference`).

| Category | Meaning | Example | `expires_at` |
| --- | --- | --- | --- |
| expiring | Kept until a set date. | The state of a resumable ZIP build (1 day), a finished ZIP file (14 days) | Required |
| persistent | Kept until the user is deleted. | Synchronised accounting data | Not present |
| reference | Public data that belongs to no user (rule 3.7). Never stored as files. | EU member states | Not present |

1. Rows in expiring tables have `expires_at timestamptz not
   null`. Row level security hides rows whose `expires_at` has passed, so
   expired data is unusable even before it is deleted.
2. Every file the engine stores has a row in a table of the same category
   that records its bucket, path, size and `expires_at`.
3. A feature that reads files someone else stored (for example the ZIP
   engine reading the export's files) doesn't own them. It reads them with
   the caller's access token, records only what it needs to detect changes
   (such as size and ETag), and never changes, deletes or expires them.

### Limits

4. The engine sets no quotas. A job too large for the platform fails with
   the platform's error (rule 2.11). The only limits are those of a file
   format the engine writes, such as a ZIP archive without ZIP64 records or
   the number of entries in a DATEV file. They are enforced only in Supabase
   (a check constraint, trigger or function that rejects the write, or a
   bucket file size limit), never repeated in edge functions, and each raises
   a distinct error listed in the feature's documentation.

## 5. Deleting data

Two entry points delete data. Both act only on the current user, with the
user's access token. They delete files through the Storage API first, because
deleting rows doesn't delete files, then rows through `security invoker`
database functions.

1. **`data-purge-expired`** deletes the user's expiring data past its
   `expires_at`. It is idempotent and may be called at any time.
2. **`data-delete-all`** deletes all of the user's files and rows, in every
   category, so nothing of the user's is left in the engine's tables or
   buckets. Files the engine only read (rule 4.3) are not the engine's to
   delete.

Deleting the user from Supabase Auth is the integration's job (rule 6.6).
Any row left then disappears through `on delete cascade`.

## 6. Responsibilities of the integration

The integration is responsible for:

1. **Users:** creating, managing and deleting users in Supabase Auth, and
   deciding what a user represents.
2. **Access tokens:** signing users in, refreshing their sessions, and
   passing with every call an access token that stays valid for at least 60
   seconds after the call starts.
3. **Resuming work:** calling a function again while it reports that work
   remains, waiting as long as it asks.
4. **Downloading results:** asking the engine, with the user's access token,
   for a link to a finished export's ZIP, and downloading the ZIP from it.
   The integration doesn't need to know which bucket or path the engine
   stores the ZIP at. The link is signed by Supabase Storage, works without
   an access token, and expires, at the latest when the export does (rule
   4.1). The integration asks for a new one when it needs it.
5. **Clean-up:** calling `data-purge-expired` whenever it needs to guarantee
   that no expired data remains, for example on a schedule of its own.
6. **Deleting a user:** calling `data-delete-all`, then deleting the user
   from Supabase Auth.
7. **Connecting data sources:** letting users connect their accounts, for
   example with a form for an API key or an OAuth flow, establishing which
   account a user may use, and storing the connection through
   `source-connect` (rules 2.14 and 3.10).

### The interface

8. The integration uses only two things: the engine's entry points, as
   [openapi.yaml](openapi.yaml) describes them, and Supabase Auth. It doesn't
   call the Data API or the Storage API and doesn't connect to Postgres. The
   one thing it fetches from Storage is a link that an entry point returned
   (rule 6.4), which it uses as it is.
9. Whatever an integration needs has an entry point. Entry points don't
   return buckets, paths or table names. The request log
   ([request-log.md](request-log.md)) is for the operator to debug with, for
   example in Supabase Studio, and not part of the interface.
10. Only a change to the entry points' names, inputs, results or documented
    errors can break an integration. The database schema, including its
    functions, and the storage layout are internal and may change in any
    release. The engine doesn't block direct access, because its own functions
    use the same APIs with the user's token (rule 3.1): row level security
    still limits a user to their own rows and files, but such access is
    unsupported.

## 7. Deployment

1. One pipeline deploys the whole engine to any Supabase project, the same
   way to hosted Supabase, self-hosted Supabase and a local stack in Docker.
   It is a script that runs locally, with a GitHub Actions workflow that
   calls it.
2. Its inputs are the database URL, a Supabase access token and project ref
   (for edge functions on hosted Supabase), and the edge function secrets
   (rule 2.10).
3. It applies the migrations with `supabase db push --remote=<db-url>`, sets
   the edge function secrets, deploys the edge functions and deletes the
   engine's edge functions that a release retired, which it lists by name.
   Running it twice changes nothing.
4. The deployment guide, [deploy.md](deploy.md), linked from the README,
   describes how to deploy from scratch: create a Supabase project, then run
   the pipeline. A step that isn't in it isn't part of the deployment. The
   quickstart (rule 1.6) has its own guide.
5. The pipeline pins one stable Supabase CLI release, never a pre-release,
   and uses only commands and flags that CLI v4 keeps (for example
   `--remote=<db-url>`, not the deprecated `--db-url`). A new CLI version is
   a version bump in the scripts, tested in CI like any change.

## 8. Testing

1. Every feature ships with tests, and CI must pass before merging.
2. Database: pgTAP tests (`supabase test db`) for every table's policies,
   including that one user can never read, change or delete another user's
   rows or files, and that every limit (rule 4.4) is enforced.
3. Edge functions: Deno unit tests.
4. End to end: CI starts a local Supabase stack in Docker, deploys it with
   the pipeline, creates two test users, calls the entry points over HTTP
   like an integration and checks the results, for example a built ZIP with
   `unzip -t`. A step tested on its own, such as one sync or a ZIP limit, is
   called through a test-only function (rule 2.3). The adapters point at a
   mock server that answers from recorded responses, so CI needs no account
   at any data source.
5. Schema: CI builds one database from `supabase/migrations/` and one from
   `supabase/schemas/` and fails if their schemas differ
   (`supabase db schema declarative sync --exit-code`).
