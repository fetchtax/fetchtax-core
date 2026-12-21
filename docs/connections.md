# Connections

A connection is one data-source account of one user, for example a PayPal
REST app. The integration stores it once through `source-connect`; after
that, the syncs use it by id, on the user's behalf. How adapters
work as a whole is in [adapters.md](adapters.md); this page is the reference
for what is built.

## Tables

| Table | Category | Users can | Holds |
| --- | --- | --- | --- |
| `connections` | persistent | select, delete | `id`, `owner_id`, `source`, `settings` (jsonb, clear), `secrets` (jsonb, encrypted), `created_at`, `updated_at` |
| `sync_coverage` | persistent | select, insert, update, delete | per connection and entity, the periods already synchronised (`tstzmultirange`) |

Only `service_role` can insert, update or delete `connections` for any user
(ground rules 3.4 exception), and only `POST source-connect` and
`POST source-disconnect` do. A connection's
`id`, `owner_id` and `source` never change. Deleting a connection deletes its
coverage; `data-delete-all` deletes both.

`secrets` is `{ "v": 1, "iv": "…", "ct": "…" }`: AES-256-GCM with the edge
functions' `ADAPTER_KEY_ENCRYPTION_KEY`, bound to the connection's id and
owner, so a copied value can't be used for another connection or user.

## Storing a connection: `POST /functions/v1/source-connect`

Called by the integration, never by a user, with the Supabase secret key:

```sh
curl -X POST "$SUPABASE_URL/functions/v1/source-connect" \
  -H "apikey: $SUPABASE_SECRET_KEY" -H 'content-type: application/json' \
  -d '{"source":"paypal","owner_id":"<user id>","settings":{"mode":"live"},
       "credentials":{"client_id":"…","client_secret":"…"}}'
```

| Field | |
| --- | --- |
| `source` | the data source: `stripe`, `shopify` or `paypal` |
| `owner_id` | the user the connection belongs to |
| `connection_id` | optional: replace this existing connection's settings and credentials instead of creating one; it must be a connection of this owner and data source |
| `settings` | what the adapter needs in clear; see the adapter's page |
| `credentials` | what the adapter encrypts; see the adapter's page |

Answers `201 { "connection_id": "…" }` for a new connection, `200` for a
replaced one. The key is never stored. The engine doesn't check the
credentials: wrong ones make the first sync fail (ground rules 2.14).

## Removing a connection: `POST /functions/v1/source-disconnect`

Called by the integration, like `source-connect`, with the Supabase secret
key, for
example when a user removes an account or uninstalls an app:

```sh
curl -X POST "$SUPABASE_URL/functions/v1/source-disconnect" \
  -H "apikey: $SUPABASE_SECRET_KEY" -H 'content-type: application/json' \
  -d '{"owner_id":"<user id>","connection_id":"<connection id>"}'
```

It deletes the connection with everything the engine synchronised or derived
from it: its files (every object under `<owner>/<connection>/`, the archived
invoice PDFs today), its rows in every table with a `connection_id` (raw
data, coverage, journal entries, an unfinished export's syncs) and then the
connection itself. It works in batches of 1,000 files or 20,000 rows and
answers `200 { "connection_id", "status", "files_deleted", "rows_deleted" }`:
call again while `status` is `"more"`, until it is `"complete"`. Once the
connection is gone it answers `404 connection_not_found`, also for a
connection of another user. It needs no data source: the connection id says
which. Export ZIPs that already hold the
connection's data stay until they expire; `data-delete-all` removes them.

Users can still delete a `connections` row themselves; that removes its rows
through the foreign keys, but not its files.

## Using a connection

The syncs (`sync-<source>-<entity>`) use a connection through the adapter's
signing module, with the caller's access token; see
[adapters.md](adapters.md#how-a-request-flows). When the module refuses, the
sync answers with one of these codes; `source-connect` and
`source-disconnect` answer with them too, and with the header
`x-adapter-error`:

| Code | Status | Meaning |
| --- | --- | --- |
| `unauthorized` | 401 | no valid user access token |
| `bad_request` | 400 | malformed body, connection id or path, or an unknown `source` |
| `path_not_allowed` | 403 | method and path are not on the adapter's allowlist |
| `connection_not_found` | 404 | no such connection of this user (and, for a sync or `source-connect`, of this data source) |
| `secrets_invalid` | 409 | the secrets can't be decrypted (the encryption key changed): store the connection again |
| `connection_invalid` | 409 | the settings are not valid for the adapter: store the connection again |
| `upstream_auth_failed` | 502 | the data source refused the stored credentials |
| `forbidden` | 403 | `source-connect` or `source-disconnect` without the secret key |
| `store_failed` | 400 | `source-connect`: the database refused the row, for example a check below |

## Sync coverage

Syncs ask which parts of a period are still missing, and mark what
they stored:

- `sync_pending_ranges(connection_id, entity, period_start, period_end, max_hours default 24)`
  returns the missing pieces, at most `max_hours` long each (0: not cut), oldest first.
- `sync_mark_covered(connection_id, entity, start, end)` adds a piece; the
  end is cut at the current time, so the future is never covered.

## Checks

| Check | Error |
| --- | --- |
| Period end before start | `FT104` |
| Connection not found | `FT105` |
| Changing id, owner or source | `FT103` |
