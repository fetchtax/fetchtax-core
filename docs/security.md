# Security model

fetchtax Open Source Edition holds payment and accounting data of many users
in one Supabase project. It is built so that almost nothing it does needs
more than the rights of the user it works for. This page explains which
parts are trusted with more.

## In short

- **Connecting and disconnecting a data source** are the only privileged
  operations. Your application's server calls `source-connect` and
  `source-disconnect` with the Supabase secret key. These calls are rare:
  once when a user connects an account, once when they remove it.
- **Everything else runs as the user.** Exports, syncs, journals, ZIP
  archives and deletions carry the signed-in user's access token, and the
  database's row level security limits every row and file to its owner.
- **Connections are read-only at the data source.** The engine's requests
  can't change anything in a user's Stripe, Shopify or PayPal account.

## Keys and who holds them

| Key | Held by | What it allows |
| --- | --- | --- |
| A user's access token | Your application, for the signed-in user | That user's own rows and files, nothing else |
| Publishable key | Public, sent with every call | Nothing on its own |
| Supabase secret key | Your application's server; Supabase also puts it in every edge function's environment | Bypasses row level security; the engine uses it only in `source-connect` and `source-disconnect`, and only as the caller sent it |
| Platform keys (for example a Stripe Connect platform key or a Shopify public app's key) | Edge function secrets | Reading every account connected to the deployment's platform app |
| `ADAPTER_KEY_ENCRYPTION_KEY` | Edge function secrets | Decrypting the user keys stored in `connections.secrets` |
| Database password | The deployment pipeline; Supabase also puts a database URL with it in every edge function's environment | Everything in the database; the engine uses it only to apply migrations |

A platform key is global by nature: one Stripe Connect platform key reaches
every Stripe account connected to it, and one Shopify app key every shop
that installed the app. That is why deciding *which* account a user may use
is the privileged step, and why it is kept out of the everyday code path.

## The privileged operations

`source-connect` stores a connection: the data source, the account it may
use (for example a Stripe account id under the platform key) and, for a user
key, the encrypted credentials. `source-disconnect` deletes a connection with
everything synchronised from it. Both accept only calls made with the secret
key (ground rules 3.10). Users can read and delete their own connections but
never write them, so a user can't point a connection at an account your
application didn't vouch for.

Your application decides which account a user may use, for example through
an OAuth flow or by letting the user paste a restricted key of their own
account. That decision, and keeping the secret key on your server, are your
application's part of the security model ([integration](integration.md)).

## Everyday work runs with the user's rights

Every other entry point (`export-create-job`, `export-run`,
`data-purge-expired`, `data-delete-all`) makes all its Supabase calls with
the caller's access token. They never use the secret key or the database
password (ground rules 3.1 to 3.3). In the database:

- Every row belongs to one user (`owner_id`), and every table has row level
  security with policies that restrict it to `owner_id = auth.uid()`
  (ground rules 3.5 and 3.6). The only exception is public reference data,
  such as the EU member states, which users can read but not write.
- Every database function is `security invoker`, so it runs with the
  caller's rights. There are no `security definer` functions (ground rules
  3.8).
- Storage buckets are private, and every file path starts with its owner's
  user id; storage policies restrict each user to their own prefix
  (ground rules 3.9).
