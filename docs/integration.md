# Connecting your application

The engine is headless. Your application, the **integration**, signs users in
with Supabase Auth and calls six entry points over HTTP, in this order. The
[quickstart console](../quickstart/README.md) is an example.

1. [Connect a data source](#1-connect-a-data-source): `source-connect`
2. [Create an export job](#2-create-an-export-job): `export-create-job`
3. [Run the export job](#3-run-the-export-job): `export-run`
4. [Purge expired data](#4-purge-expired-data): `data-purge-expired`
5. [Disconnect a data source](#5-disconnect-a-data-source): `source-disconnect`
6. [Delete all of a user's data](#6-delete-all-of-a-users-data): `data-delete-all`

This page explains when to call what. The interface itself, with every
request, response, error and an example of each, is in the
**[API reference](https://fetchtax.github.io/fetchtax-core/)**. It is generated
from the OpenAPI 3.1 specification [openapi.yaml](openapi.yaml), which you can
import into Postman or generate a client from. CI checks every call of the
end-to-end tests against the specification, so it matches the engine.

## How to call the engine

Every call is `POST https://<project>.supabase.co/functions/v1/<name>` with a
JSON body. Steps 1 and 5 use the Supabase secret key and name the user in the
body; they run on your server only. All other steps use the user's access
token and the publishable key:

```sh
curl -X POST "https://<ref>.supabase.co/functions/v1/export-run" \
  -H "Authorization: Bearer <user access token>" \
  -H "apikey: sb_publishable_..." \
  -H "content-type: application/json" \
  -d '{"export_job_id": "..."}'
```

- Each call answers with one JSON object. A failure answers with a non-2xx
  status and `{ "code", "message" }`.
- The user's access token must stay valid for 60 seconds after each call.

## What you can rely on

The interface is the entry points, as the API reference documents them, and
Supabase's own APIs, such as Auth. Only a change to one of these is a breaking
change.

The database schema and the storage layout may change at any time, so don't
read the engine's tables, call its database functions or build storage paths
yourself. Read a file from Supabase Storage only at a bucket and path that an
entry point returned, and use both exactly as returned.

## Resuming work and retries

No call takes longer than 60 seconds. When work remains, the answer says so:
`done: false` from `export-run`, `status: "more"` from the deleting calls.
Call again with the same body until it is finished, after
`retry_after_seconds` where the answer gives it:

```js
let job;
do {
  if (job) await sleep(job.retry_after_seconds * 1000);
  job = await callEngine("export-run", token, { export_job_id });
} while (!job.done);
```

Repeating a call is always safe: every step is recorded, so the next call
continues where the last one stopped, and repeating a step does no harm.
That makes a network error or a timeout on your side safe to retry
too. A failure with an error code is different: it is a bug or a problem
with the data, and the same call fails again until that is fixed (for example
an account rule that matches no entry needs a new job with new rules).

## 1. Connect a data source

**When:** a user adds a Stripe, Shopify or PayPal account.

`source-connect` stores the account's credentials for the user, encrypted,
and returns its `connection_id`. Store the id with your user: the other calls
need it, and no entry point lists a user's connections. The body names the
data source in `source` (`stripe`, `shopify` or `paypal`). Your application
decides which account a user may use, for example with a form for an API key or an OAuth flow. Each
data source's fields are in the spec (`sourceConnect`, one request schema per
data source) and on the [adapter's page](adapters.md).

## 2. Create an export job

**When:** a user asks for a DATEV export of a period.

`export-create-job` takes the period, the `connection_ids`, the DATEV settings
and the account rules, and returns the `export_job_id`. Nothing runs yet. How
the account rules match is explained in [export](export.md#account-rules).

## 3. Run the export job

**When:** right after step 2, and again until the job is done.

`export-run` syncs the data, builds the bookings and writes the ZIP. Call it
with the `export_job_id` until it answers `done: true`, as in
[resuming work](#resuming-work-and-retries). The final answer names the ZIP's
`archive_bucket` and `archive_path`; your application downloads it from
Supabase Storage with the user's token, for example through a signed URL.
What the steps do and the errors they can fail with are in
[export](export.md#export-run).

## 4. Purge expired data

**When:** on a schedule of your own, for example daily, and whenever you need
to be sure that no expired data is left.

`data-purge-expired` deletes everything of the user's that is past
its expiry date, such as old export ZIPs. The engine has no schedules of its own.
Call it again while it answers `status: "more"`.

## 5. Disconnect a data source

**When:** a user removes an account, or no longer needs it.

`source-disconnect` deletes the connection and everything the engine synced
from it. It takes only the `owner_id` and the `connection_id`, not the data
source. Call it again while it answers `status: "more"`. See
[connections](connections.md#removing-a-connection-post-functionsv1source-disconnect).

## 6. Delete all of a user's data

**When:** the user is no longer needed.

`data-delete-all` deletes all of the user's files and rows. Call it again
while it answers `status: "more"`, then delete the user from Supabase Auth
with the secret key.
