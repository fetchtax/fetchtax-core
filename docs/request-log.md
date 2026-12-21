# Request log

The engine records what it was asked and what it asked the data sources, in
two tables of the user it works for:

- **`engine_calls`**: one row per call of an entry-point function by the
  integration (the quickstart console or any other application). It holds
  the function, its inputs, how the call ended and the scalar fields of its
  result, such as an export job's `status`, `step` and `done`. A series of
  `export-run` calls therefore shows every step the job went through.
- **`source_requests`**: one row per request to a data source (Stripe,
  Shopify, PayPal) made during a call, and per attempt when a request is
  retried. It holds what was asked, the answer's status, how many records came
  back and the data source's error, if any.

Both are written with the user's access token like every other row, so the
user (or the integration on the user's behalf) reads them through the Data
API, and in Supabase Studio's SQL editor:

```sql
-- The last calls, newest first
select started_at, function_name, http_status, error_code, result, inputs
  from engine_calls order by started_at desc limit 50;

-- What one connection asked its data source
select requested_at, method, path, query, status, outcome, records, error_code, error_message
  from source_requests where connection_id = '<connection id>' order by id;

-- Rate limits and other failures of the last day
select requested_at, source, path, status, outcome, error_code, error_message
  from source_requests
 where outcome in ('retry', 'failed') and requested_at > now() - interval '1 day'
 order by id;
```

## engine_calls

| Column | Meaning |
| --- | --- |
| `id` | The call's id; `source_requests.call_id` refers to it |
| `function_name` | The entry point, for example `export-run` |
| `inputs` | The JSON inputs. A value longer than 2 KiB as JSON, such as a long list of account rules, is replaced by its kind and length |
| `started_at`, `finished_at`, `duration_ms` | When the call ran. A call that was cut off (for example by the platform's time limit) stays without `finished_at` |
| `http_status`, `error_code`, `error_message` | How it ended: 200, or the failure's status, code and message (ground rules 2.11) |
| `result` | The result's strings, numbers, booleans and nulls, and `<name>_count` for each list (for example `files_count`) |

The row is written when the call starts, before anything else, and completed
when it ends. If the token is invalid, that first write fails and the call
fails with Supabase's error, as it would at any first Supabase request
(ground rules 2.5).

## source_requests

| Column | Meaning |
| --- | --- |
| `call_id`, `connection_id`, `source` | The call that made the request, and for which connection |
| `requested_at`, `duration_ms`, `attempt` | When it was sent, how long the answer took, and which attempt it was (1 to 3) |
| `method`, `path`, `query`, `body` | What was asked: the API path, the query parameters, and the JSON body (Shopify's GraphQL query and variables). A pre-signed link (a Shopify bulk file, a Stripe invoice PDF) is recorded only by its origin, because the rest of the link is a credential |
| `status` | The HTTP status, or null when no answer came (a network error, or the adapter refused the request or the connection's key) |
| `outcome` | `ok`, `expected` (a non-2xx answer the data source documents as a normal result, such as PayPal's 404 for a period it holds no data for), `retry` (a transient failure that is tried again: a network error, a 429, a 5xx or Shopify throttling), or `failed` (the call stops with this error) |
| `records` | How many records the answer holds: a Stripe list's data, a PayPal page's transactions, a Shopify page's nodes. Null where nothing is counted, such as a single bulk operation status |
| `bytes` | The size of the answer |
| `error_code`, `error_message` | The data source's own code and message, also for a GraphQL error in a 200 answer |

Requests are written in batches of 50 and when the call ends. A call that the
platform cuts off loses the requests of its last batch; its `engine_calls`
row stays without `finished_at`.

## What is and isn't recorded

Nothing in either table is a credential or the content of a user's data
(ground rules 2.9): inputs, paths, query parameters and GraphQL variables
carry ids, dates, cursors and counts, never a response body. Request headers,
which carry the authentication, are not recorded.

Not recorded here:

- `source-connect` and `source-disconnect`, which the integration calls
  with the secret key: they belong to no user's token (ground rules
  3.10), so only the platform's function logs show them.
- Requests to the engine's own Supabase (Data API, Storage) and to the public
  exchange-rate sources (ECB, frankfurter.dev).

## Supabase's own logs

Supabase records every edge function invocation on its own: on hosted
Supabase under **Edge Functions → Logs** and in the Logs Explorer
(`function_edge_logs` for each request's method, path, status and duration,
`function_logs` for what a function prints); in the quickstart with
`docker compose logs -f functions`. They complement the request log but don't
replace it: they show no inputs or results and nothing about the data source
requests, only the operator sees them, they aren't tied to a user, and how
long they are kept depends on the plan (7 days on Pro, less on Free) or on
the self-hosted setup. The engine prints only unexpected errors there
(ground rules 2.9).

## Data lifetime and limits

Both tables are expiring: a row expires 7 days after it was written.
`data-purge-expired` deletes expired rows, `data-delete-all` all of them (in
batches with the synchronised data), and disconnecting a connection deletes
its requests.

The engine stores error messages cut to 1,500 characters.
