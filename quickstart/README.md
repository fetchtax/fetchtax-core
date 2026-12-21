# Quickstart: your first DATEV export

This sets up fetchtax-core on one machine with Docker: Supabase's official
self-hosting stack, the engine deployed into it, and the **fetchtax
console**, a small web UI where you sign in, connect your data sources, define
your account mapping and download DATEV exports. It takes about 15 minutes,
most of it downloading.

## Try it in your browser

[![Open in GitHub Codespaces](https://github.com/codespaces/badge.svg)](https://codespaces.new/HeyPragmatic/fetchtax-core?quickstart=1)

The button starts a GitHub Codespace: a cloud machine that runs this whole
quickstart for you, with nothing to install. Choose **Create codespace**, wait
until the creation log says `fetchtax is running` (about 10 minutes the first
time), and the console opens in a new tab (or open the **Ports** tab and the
*fetchtax console* address). Then continue with [step 2](#2-create-your-account),
and choose **Use demo data** in step 3 if you don't want to use your own
accounts yet.

- Codespaces are free for personal GitHub accounts up to GitHub's monthly
  quota (at the time of writing, 120 core hours, which is 30 hours of the
  4-core machine this needs, and 15 GB of storage; the Docker images take
  about 10 GB of it). Stop the codespace when you're done
  (github.com/codespaces) so it doesn't use up the quota; your data stays
  until you delete it.
- The console's address is private to your GitHub account: nobody else can
  open it unless you make the port public. Don't.
- A codespace is for trying fetchtax. For real bookkeeping, install it on a
  machine you control (below).

The console is an example of an integration (see
[ground rules](../docs/ground-rules.md), section 6), not part of the engine.
It is meant for trying fetchtax and for single-company use on a machine you
control. For a product with many users, write your own integration.

## What you need

- A Linux or macOS machine (or Windows with WSL 2) with **Docker** and Docker
  Compose v2, **git**, **openssl** and **curl**. 4 GB of free memory and 10 GB
  of disk are enough.
- Read-only API access to at least one data source:
  - **PayPal:** a REST app of your business account with *Transaction search*
    enabled ([developer.paypal.com](https://developer.paypal.com/dashboard/applications),
    Apps & Credentials, Live). You need its client ID and secret.
  - **Shopify:** an app for your own shop, created in the Shopify Dev
    Dashboard and installed in the shop, with the scopes `read_orders`,
    `read_all_orders` and `read_shopify_payments_payouts`. You need its client
    ID and client secret, and your shop's `myshopify.com` name.
  - **Stripe:** a restricted key of your account (Dashboard, **Developers →
    API keys → Create restricted key**) with read access to invoices, credit
    notes, invoice payments, balance transactions and tax rates, and no write
    access ([Stripe adapter](../docs/adapters/stripe.md)). An `rk_test_` key
    of a sandbox works for trying it out.
- Your DATEV **Beraternummer** and **Mandantennummer**, and the account
  numbers your tax advisor wants (or the SKR03 defaults as a start).

## 1. Install and start

(In a codespace this already happened; go on with step 2.)

```sh
git clone https://github.com/HeyPragmatic/fetchtax-core.git
cd fetchtax-core
./quickstart/install.sh
```

The first run downloads Supabase's self-hosting setup (a pinned release) into
`quickstart/supabase/`, generates all of its passwords and keys into
`quickstart/supabase/.env`, starts the stack, applies the engine's migrations
and deploys its edge functions. When it is done it prints:

```
fetchtax is running.

  Console          http://localhost:3000
  Supabase Studio  http://localhost:8000
```

Keep `quickstart/supabase/.env` safe and private: it holds every key of the
installation, including `ADAPTER_KEY_ENCRYPTION_KEY`, which encrypts your
data-source keys. If it is lost, every data source must be connected again.

## 2. Create your account

Open [http://localhost:3000](http://localhost:3000), enter an email and a
password and choose **Create account**. The quickstart turns email
confirmation off, so no mail server is needed.

## 3. Connect a data source

**Just trying it out?** Choose **Use demo data**. The console connects demo
accounts that the fetchtax project provides: a Stripe sandbox, a Shopify
development store and a PayPal sandbox, all with made-up orders and read-only
keys. The SKR03 defaults and example DATEV numbers are already filled in, and
it sets the export period to months with demo data, so you can go straight to
[step 5](#5-export-and-download). Remove the demo connections whenever you
like; they never see your own data. See [Demo data](#demo-data) for how it
works.

To use your own accounts:

Under **1. Data sources**, open **Add PayPal**, **Add Shopify** or **Add
Stripe** and paste the keys. They are encrypted with your installation's key before they are
stored, and only the engine's edge functions can read them. Nothing checks
the keys right away: wrong keys or a missing permission make the first export
fail with the data source's own error message.

## 4. DATEV settings and account mapping

Under **2. DATEV settings and accounts**:

1. Enter the Beraternummer, Mandantennummer, Sachkontenlänge (usually 4)
   and the first month of the fiscal year. The console starts with the
   placeholders 1234567 and 12345 (a Beraternummer has up to 7 digits, a
   Mandantennummer up to 5); replace them with your own numbers.
2. Adapt the account rules. They start as default rules for SKR03; the
   console fills them in whenever there are no rules yet, so reloading the
   page after removing every rule brings the defaults back. fetchtax books everything on its own internal accounts
   (`revenue`, `paypal_fees`, `transfer_paypal_payouts`, …); each rule maps
   one of them to a DATEV account, optionally only for a VAT rate, a region,
   customers with a VAT id, and so on. The first matching rule wins, so put
   specific rules above general ones. See
   [account rules](../docs/export.md#account-rules).

**The defaults are not tax advice.** Review every account and condition with
your tax advisor before importing anything into DATEV. They include no OSS
rule; if you use the One-Stop-Shop, add one per revenue account right after
its reverse-charge rule (region *Other EU*, EU treatment *OSS*, account 8331,
BU 280), and set its validity to your OSS registration.

The settings and rules are saved in your browser. Use **Download as JSON** to
keep a copy or move them to another browser, and **Import JSON** to load them.

## 5. Export and download

Under **3. Export**, choose the months and the data sources and choose
**Start export**. The console reads your data sources, builds the bookings,
adds ECB exchange rates for foreign currencies, applies your rules and builds
the ZIP. Keep the tab open: a month of a small shop takes a minute or two; a
year of a large Shopify store can take much longer, because Shopify prepares
its data in the background. If you close the tab, choose **Continue** next
time.

When it is done, choose **Download ZIP**. It holds:

- `EXTF_Buchungsstapel_<YYYYMM>.csv`: one DATEV booking batch per month, for
  import in DATEV Rechnungswesen (or by your tax advisor);
- `PRAP_<YYYYMM>.csv`, if there is deferred revenue;
- `documents_*.zip`: invoice PDFs as DATEV document packages, if there are
  any (Stripe), to be transferred *before* the booking batches;
- `README.txt`.

Exports can be downloaded for 14 days.

### When an export fails

The console shows the engine's error code. The common ones:

| Code | Meaning | What to do |
| --- | --- | --- |
| `FT140` | A booking matches no account rule | Add a rule for the internal account named in the message, then export again |
| `FT143` | An account number doesn't fit the Sachkontenlänge | Fix the account or the length |
| `upstream_auth_failed`, `401`/`403` from the data source | The data source refused the keys | Remove the data source and connect it again with the right keys and permissions |

All codes are listed in [export.md](../docs/export.md#errors) and the
linked pages.

## Demo data

The demo keys are not in this repository (no keys are, see the
[ground rules](../docs/ground-rules.md), rule 1.5). The console's server reads
them from `FETCHTAX_DEMO_KEYS_URL` when someone chooses **Use demo data**, and
connects every data source in the file that the user hasn't connected yet. The
keys never reach the browser. The fetchtax project publishes such a file as a
[GitHub gist](https://gist.github.com/nahne/b628eb8e2b05c923ed90a095bb80000d)
and can replace its keys at any time without a new release (GitHub may serve
the previous version for a few minutes); if it is unavailable,
**Use demo data** shows an error and everything else works as before.

To use your own sandboxes, or turn demo data off, set `FETCHTAX_DEMO_KEYS_URL`
in `quickstart/supabase/.env` (empty turns it off) and run
`./quickstart/install.sh` again. The file looks like this:

```json
{
  "period": { "from": "2026-01", "to": "2026-03" },
  "sources": {
    "stripe": { "credentials": { "api_key": "<rk_test_... restricted key of a Stripe sandbox>" } },
    "shopify": {
      "settings": { "shop": "<development store, without .myshopify.com>" },
      "credentials": { "client_id": "<app client ID>", "client_secret": "<app client secret>" }
    },
    "paypal": { "credentials": { "client_id": "<sandbox app client ID>", "client_secret": "<sandbox app secret>" } }
  }
}
```

- `period`: the months the demo accounts have data for (the console's
  default export period).
- `sources`: any of `stripe`, `shopify` and `paypal`, with the same keys and
  permissions as in [What you need](#what-you-need). Only sandboxes: the
  console refuses a Stripe key that isn't `rk_test_`, and always connects
  PayPal in sandbox mode. Anyone who can reach the URL can read the keys, so
  give them read access only, to accounts with nothing but made-up data.

## Day to day

| | |
| --- | --- |
| Stop | `./quickstart/install.sh --down` (your data stays) |
| Start again | `./quickstart/install.sh` |
| Update | `git pull`, then `./quickstart/install.sh` (see [Updating](#updating)) |
| Logs | `cd quickstart/supabase && docker compose logs -f functions fetchtax-console` |
| Back up | the Postgres data in `quickstart/supabase/volumes/db/data`, the files in `volumes/storage`, and `.env` (in a codespace, the Docker volumes `supabase_fetchtax-db-data` and `supabase_fetchtax-storage`) |
| Remove everything | `cd quickstart/supabase && docker compose down -v`, then delete `quickstart/supabase/` |

**Delete my account** at the bottom of the console deletes your connections,
all synchronised data, all exports and the account itself.

## Updating

When a change is merged into fetchtax-core, an installation doesn't change by
itself. You get the new version by pulling the code and running `install.sh`
again, on your own machine and in a codespace alike.

### What an update changes

`install.sh` restarts the stack and runs the deployment again, so an update:

- applies the engine's new database migrations, if there are any;
- deploys the new edge functions and restarts the edge runtime;
- rebuilds and restarts the console.

It keeps your data: accounts, connections, synchronised data and exports stay,
and so does `quickstart/supabase/.env` with your keys and settings. The
console's DATEV settings and rules live in your browser and stay too.

It doesn't change the Supabase stack itself. `install.sh` sets up Supabase
only on the first run, at the release pinned then; when fetchtax pins a newer
one, an existing installation keeps its own. Upgrade Supabase itself with
Supabase's [self-hosting guide](https://supabase.com/docs/guides/self-hosting/docker).

### On your own machine

1. **Let running exports finish**, or note them: restarting interrupts them,
   and you choose **Continue** in the console afterwards.
2. **Back up** (recommended). Migrations only go forward: going back to an
   older version doesn't undo them, so a backup is the only way back. Stop
   the stack and copy the database and the files:

   ```sh
   ./quickstart/install.sh --down
   sudo tar -czf ~/fetchtax-backup-$(date +%F).tgz -C quickstart/supabase .env volumes/db/data volumes/storage
   ```

3. **Get the new version.** In the repository folder:

   ```sh
   git pull
   ```

   If you changed files that belong to the repository, for example adapter
   secrets in `docker-compose.fetchtax.yml`, set your changes aside first and
   put them back afterwards: `git stash`, `git pull`, `git stash pop`. Files
   in `quickstart/supabase/` aren't part of the repository and never conflict.

4. **Run the installer again:**

   ```sh
   ./quickstart/install.sh
   ```

   It prints `fetchtax is running.` when the new version is up. Reload the
   console tab.

`git log -1` shows the version you are on.

### In a GitHub Codespace

The codespace holds its own copy of the repository, from the day it was
created. To update it:

1. Open the codespace (github.com/codespaces) and its **Terminal**
   (**☰ → Terminal → New Terminal** if none is open).
2. Run:

   ```sh
   git pull
   ./quickstart/install.sh
   ```

3. Reload the console tab when it prints `fetchtax is running.`

If you created the codespace from your own fork, update the fork first
(**Sync fork** on its GitHub page), or pull from the original repository:
`git pull https://github.com/HeyPragmatic/fetchtax-core.git main`.

Stopping and starting a codespace runs `install.sh` again but doesn't pull
new code. A new codespace starts with the latest version, but without the
data of the old one.

To back up a codespace before updating, copy its Docker volumes:

```sh
./quickstart/install.sh --down
docker run --rm -v supabase_fetchtax-db-data:/db -v supabase_fetchtax-storage:/storage -v "$PWD":/backup alpine \
  tar -czf /backup/fetchtax-backup.tgz /db /storage
cp quickstart/supabase/.env fetchtax-backup.env
```

and download both files (right-click them in the Explorer, **Download**).

### If an update fails

`install.sh` stops with the step that failed and the command for its logs,
usually `docker logs fetchtax-deploy`. A failed update doesn't delete data,
and running `install.sh` again is safe: the deployment skips what is already
applied. Migrations that ran before the failure stay applied, though.

To go back to the version you had, stop the stack, restore your backup (put
the copied `volumes/db/data` and `volumes/storage` back, or the Docker
volumes in a codespace), check out the previous version
(`git checkout <commit>`, the one `git log -1` showed before) and run
`./quickstart/install.sh`. Without a backup, going back to older code
over newer migrations isn't supported.

## Running it on a server

The quickstart listens on plain HTTP on `localhost`. Before you open it to a
network:

- put it behind HTTPS (Supabase's setup has Caddy and nginx overrides, see
  `quickstart/supabase/README.md`), and set `SUPABASE_PUBLIC_URL`,
  `API_EXTERNAL_URL` and `SITE_URL` in `.env`;
- turn email confirmation back on (`ENABLE_EMAIL_AUTOCONFIRM=false`) with an
  SMTP server, or `DISABLE_SIGNUP=true` once your accounts exist, because
  anyone who reaches the console can otherwise create an account;
- change `DASHBOARD_USERNAME` and `DASHBOARD_PASSWORD` for Supabase Studio, or
  don't expose port 8000 at all.

Follow Supabase's [self-hosting guide](https://supabase.com/docs/guides/self-hosting/docker)
for everything about the Supabase stack itself.

## Settings

Set these in `quickstart/supabase/.env` and run `./quickstart/install.sh`
again:

| Variable | Default | |
| --- | --- | --- |
| `FETCHTAX_CONSOLE_PORT` | `3000` | the console's port |
| `FETCHTAX_CONSOLE_SOURCES` | `paypal,shopify,stripe` | data sources the console offers |
| `FETCHTAX_DEMO_KEYS_URL` | the fetchtax project's demo keys | where **Use demo data** reads its keys ([Demo data](#demo-data)); empty turns it off |
| `SUPABASE_SELF_HOSTED_REF` (environment, first run only) | `self-hosted/v0.8.6` | Supabase release to set up |

Engine settings ([deployment guide](../docs/deploy.md#settings)) and other adapter secrets go
into the `functions` service's environment, in
[docker-compose.fetchtax.yml](docker-compose.fetchtax.yml).

## How it fits together

```
browser ──> fetchtax-console :3000 ──> Supabase API gateway ──> Auth, Data API, Storage,
            (UI, secret key for         (Supabase's compose)     edge functions (the engine)
             source-connect/-disconnect)
```

- [../.devcontainer/](../.devcontainer/devcontainer.json) runs install.sh
  in GitHub Codespaces, with Docker inside the codespace.
- [install.sh](install.sh) sets up Supabase with its own `setup.sh` and adds
  [docker-compose.fetchtax.yml](docker-compose.fetchtax.yml) to it.
- `fetchtax-deploy` runs the repository's pipeline
  ([scripts/deploy.sh](../scripts/deploy.sh)) on every start, then exits.
- [console/](console/) is a Deno server and a plain HTML/JavaScript page. The
  page calls the engine directly with your access token, through the
  console's server on the same origin. Only connecting and removing data
  sources and deleting the account go through the server's own routes,
  because they need the Supabase secret key, which never reaches the browser.

`./scripts/quickstart-e2e.sh` runs this whole guide against mock data sources;
CI runs it on every pull request.
