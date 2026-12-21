# Deploying to a Supabase project

This guide deploys the engine to a Supabase project of your own, hosted at
[supabase.com](https://supabase.com) or self-hosted with Supabase's Docker
setup, with one pipeline. It is the deployment from scratch that
[ground rules](ground-rules.md) 7.5 refers to: if a step isn't here, it isn't
part of the deployment.

To try fetchtax on one machine with Docker, the stack and a web console
included, use the [quickstart](../quickstart/README.md) instead.

You need a Supabase project and a machine with Node.js 22 and `curl` (or
GitHub Actions, see step 3). The Supabase CLI is run
through `npx`, so it doesn't have to be installed.

## 1. Create the Supabase project

**Hosted Supabase**

1. Create a project at [supabase.com](https://supabase.com/dashboard).
2. In **Project Settings → API Keys**, note the **publishable key**
   (`sb_publishable_...`) for your application. The engine never needs the
   secret key.
3. The project's global upload limit must be at least 3.5 GiB, because the
   engine's archives can be that large ([limits](zip-engine.md#limits)).
   The pipeline sets it through the Management API; that needs a paid plan,
   and on the free plan archives stay capped at 50 MB.
4. In **Connect → Connection string**, copy the **session pooler** URI and put
   in the database password. It's only used to apply migrations. The direct
   connection address is IPv6 only and often unreachable.
5. Note the project ref (the subdomain of the project URL) and create a
   personal access token under **Account → Access Tokens**. Both are only used
   to deploy the edge functions and their secrets.
6. **Grant API access to new tables automatically** (Data API settings) can
   stay off, and should. The migrations grant the `authenticated` role
   exactly what it needs and give `anon` nothing; when you create the
   project, untick it or leave it as it is.
7. Generate the adapters' encryption key once and keep it safe, for example
   `openssl rand -base64 32`. It encrypts the users' data-source credentials
   ([connections](connections.md)); if it is lost or changed, every
   connection must be stored again.

**Self-hosted Supabase** (Supabase's Docker setup)

1. Set up Supabase as in its
   [self-hosting guide](https://supabase.com/docs/guides/self-hosting/docker),
   including the new API keys, so that `.env` has `SUPABASE_PUBLISHABLE_KEY`.
2. In the `storage` service, set `FILE_SIZE_LIMIT` to at least `3758096384`.
3. The edge runtime serves the functions in `volumes/functions`. The pipeline
   copies the engine's functions there when you set `SUPABASE_FUNCTIONS_DIR`
   to that directory (it must run on the Supabase host, or the directory must
   be mounted). Restart the functions service afterwards
   (`sh run.sh recreate functions`). The functions act with the caller's
   token, so the gateway's own JWT check can stay as it is.
   Add any [setting](#settings) you change, and `ADAPTER_KEY_ENCRYPTION_KEY` (32 random bytes, base64, for example
   `openssl rand -base64 32`) to the `functions` service's environment. It
   encrypts the users' data-source credentials; if it is lost or changed,
   every connection must be stored again. For Stripe, add the Connect
   platform keys as `ADAPTER_STRIPE_LIVE_SECRET_KEY` and
   `ADAPTER_STRIPE_SANDBOX_SECRET_KEY` there too
   ([Stripe adapter](adapters/stripe.md)); for a Shopify public app,
   `ADAPTER_SHOPIFY_APP_CLIENT_ID`, `ADAPTER_SHOPIFY_APP_KEY_ID` and
   `ADAPTER_SHOPIFY_APP_PRIVATE_KEY` ([Shopify adapter](adapters/shopify.md)).
4. The database URL is the Supavisor session URL from the guide, for example
   `postgres://postgres.<POOLER_TENANT_ID>:<POSTGRES_PASSWORD>@<host>:5432/postgres`.

## 2. Run the pipeline

```sh
export SUPABASE_DB_URL='postgresql://postgres.<ref>:<password>@<pooler-host>:5432/postgres'
# hosted Supabase: deploys the edge functions and their secrets
export SUPABASE_ACCESS_TOKEN='...' SUPABASE_PROJECT_REF='<ref>'
export ADAPTER_KEY_ENCRYPTION_KEY='<32 random bytes, base64>'
# optional, Stripe Connect platform keys: live mode, and the sandbox you test in
export ADAPTER_STRIPE_LIVE_SECRET_KEY='rk_live_...' ADAPTER_STRIPE_SANDBOX_SECRET_KEY='rk_test_...'
# optional, a Shopify public app: client id, key id and private key (PKCS #8 PEM)
export ADAPTER_SHOPIFY_APP_CLIENT_ID='...' ADAPTER_SHOPIFY_APP_KEY_ID='...' ADAPTER_SHOPIFY_APP_PRIVATE_KEY="$(cat app-key.pem)"
# optional, any setting to change from its default, for example
# export SYNC_TIME_BUDGET_MS=20000
# self-hosted Supabase instead:
# export SUPABASE_FUNCTIONS_DIR=/path/to/supabase/docker/volumes/functions

./scripts/deploy.sh
```

It applies the migrations, stores the edge function secrets and deploys the
edge functions. It also removes the functions that earlier versions deployed
and this one no longer has (`retired_functions` in the script), such as
`zip-create-job` and the `sync-*` functions, whose work now runs inside
`export-run`. Running it again changes nothing. See the header of [scripts/deploy.sh](../scripts/deploy.sh) for
every option.

## 3. Or run it from GitHub Actions

The [deploy workflow](../.github/workflows/deploy.yml) runs the same script. For
each target, create a GitHub environment (**Settings → Environments**) with:

- secrets `SUPABASE_DB_URL` and, on hosted Supabase,
  `SUPABASE_ACCESS_TOKEN`, `ADAPTER_KEY_ENCRYPTION_KEY` and optionally
  `ADAPTER_STRIPE_LIVE_SECRET_KEY`, `ADAPTER_STRIPE_SANDBOX_SECRET_KEY` and
  `ADAPTER_SHOPIFY_APP_PRIVATE_KEY` (self-hosted
  Supabase needs the key too, but in the functions service's environment,
  see step 1, because the pipeline can't set it there)
- variables `SUPABASE_PROJECT_REF` on hosted Supabase; optionally
  `ADAPTER_SHOPIFY_APP_CLIENT_ID` and `ADAPTER_SHOPIFY_APP_KEY_ID` with the
  Shopify public app's key, and any [setting](#settings) you change

Then start **Actions → deploy → Run workflow** with the environment's name.

## 4. Connect your application

Your application calls the engine's entry points with a user's access token.
[integration.md](integration.md) describes how.

## 5. Update

A deployment doesn't follow the repository by itself. To move it to a newer
version, run the pipeline again from that version:

1. Get the new code: `git pull` in your clone. If you deploy from a fork,
   update it first (**Sync fork** on its GitHub page).
2. Read what changed since your version
   (`git log --oneline <your commit>..HEAD`), especially new settings or
   adapter secrets (`ADAPTER_*`) that you want to set.
3. Run `./scripts/deploy.sh` with the same environment as before, or start
   **Actions → deploy → Run workflow** again on the updated branch. It applies
   only the new migrations and redeploys the edge functions; your data stays.
   On self-hosted Supabase, restart the functions service afterwards.

Migrations only go forward (ground rules 3.4): deploying an older version
doesn't undo them. Back up the database before an update if you may want to
go back (a `pg_dump`, or on paid hosted plans the daily backups). The
[quickstart](../quickstart/README.md#updating) has its own steps, including
GitHub Codespaces.

## Settings

Edge function secrets with defaults (ground rules 2.10). Set them only to
change a default: the pipeline stores the ones in its environment.

| Setting | Default | What it does |
| --- | --- | --- |
| `SYNC_TIME_BUDGET_MS` | 25000 | How long one sync request keeps starting pages or steps |
| `JOURNAL_TIME_BUDGET_MS` | 25000 | The same for `journal-build-run` |
| `EXPORT_TIME_BUDGET_MS` | 25000 | The same for `export-run` |
| `ZIP_CHUNK_BYTES` | 25165824 (24 MiB) | Work per `zip-build-job` request; a multiple of 6 MiB up to 48 MiB |
| `ECB_BASE_URL` | `https://data-api.ecb.europa.eu` | Where the ECB's reference rates are read |
| `FRANKFURTER_BASE_URL` | `https://api.frankfurter.dev` | The fallback for exchange rates |
| `STRIPE_PDF_URL_PREFIX` | `https://pay.stripe.com/` | The only links invoice PDFs are downloaded from |
| `SHOPIFY_BULK_URL_PREFIX` | `https://storage.googleapis.com/` | The only links Shopify bulk operation files are read from |

Budgets are at most 50000; a step started before the budget runs out still
finishes, within the 60 seconds a request may take. The adapters' secrets
(`ADAPTER_*`) are described with each [adapter](adapters.md).
