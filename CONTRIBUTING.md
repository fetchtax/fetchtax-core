# Contributing

Thank you for helping. Before you change anything, read the
[ground rules](docs/ground-rules.md). They are binding for every change, and a
change that breaks one must change the rules first, in its own pull request.

## The ground rules in short

- Runs only on Supabase: SQL in the database and Deno edge functions, the same on hosted (Free plan included), self-hosted and local Supabase.
- Is driven by your application, which calls its entry-point edge functions (`POST /functions/v1/<area>-<action>`) with a user's access token. No schedules, no webhooks.
- Every request answers within 60 seconds; longer work is resumable and says when to call again.
- Uses only the Supabase APIs at runtime, with the user's access token; only the adapters' connect and disconnect routes take the secret key, from your server.
- Every row and file belongs to a user and is protected by row level security.
- All data is expiring, persistent or public reference data. The only limits are those of the file formats the engine writes. Two entry points delete a user's expired data or all of it.
- One pipeline deploys to any Supabase project.

## Repository layout

| Path | What it is |
| --- | --- |
| `supabase/schemas/` | The database schema as it is now: one file per table, view and function, with its policies and grants ([schema changes](docs/schema-changes.md)) |
| `supabase/migrations/` | The migrations the pipeline deploys, generated from `supabase/schemas/`, plus storage buckets and reference data |
| `supabase/functions/<area>-<action>/` | The entry-point functions an application calls ([integration](docs/integration.md)) |
| `docs/openapi.yaml` | The OpenAPI 3.1 specification of the entry points and the adapters' routes |
| `supabase/functions/adapter-*/` | Each adapter's function with its `connect` and `disconnect` routes ([connections](docs/connections.md)) |
| `supabase/functions/_shared/` | The code behind them, imported by the functions, with Deno unit tests |
| `supabase/tests/database/` | pgTAP tests |
| `tests/e2e/`, `tests/mock/` | End-to-end tests and mock data-source APIs (made-up data) |
| `tests/openapi/` | Checks of `docs/openapi.yaml`: its examples, and every end-to-end call against it |
| `scripts/deploy.sh` | The deployment pipeline |
| `scripts/e2e.sh` | End-to-end tests against local Supabase in Docker |
| `quickstart/` | Self-hosting with Docker and an example web console, not part of the engine ([quickstart](quickstart/README.md)) |
| `scripts/quickstart-e2e.sh`, `tests/quickstart/` | End-to-end test of the quickstart |

## Database changes

Edit the files in `supabase/schemas/` and generate the migration from them, as
[docs/schema-changes.md](docs/schema-changes.md) describes. Never write a
schema migration by hand.

## Adding a data source

Each data source is an adapter. [docs/adapters.md](docs/adapters.md) describes
the parts of an adapter and walks through adding one.

## Debugging

Every call of an entry point, and every request the engine makes to a data
source during it, is recorded for the user in `engine_calls` and
`source_requests` for 7 days ([request log](docs/request-log.md)).

## Testing

- `deno test --allow-env --allow-run --allow-read --allow-write _shared/` in
  `supabase/functions`: unit tests of the ZIP writer, the adapters and the
  request handling.
- `./scripts/e2e.sh --down`: starts a local Supabase stack in Docker, runs
  the pgTAP tests, deploys with the pipeline (twice, to check that the second
  run changes nothing), starts the data-source mock from `tests/mock`, and
  runs the end-to-end tests, which call the entry points over HTTP. No test
  reaches a real Stripe, Shopify or PayPal account. Every call to an entry
  point or adapter route is checked against `docs/openapi.yaml`, and a full
  run fails unless each operation in it succeeded at least once. Needs
  Docker, Node.js 22 and `unzip`.
- `node --test tests/openapi/*.test.mjs` (after `npm ci --prefix
  tests/openapi`): the spec's examples match its schemas. CI also lints the
  spec with Redocly.

- `./scripts/quickstart-e2e.sh --down`: the [quickstart](quickstart/README.md)
  from scratch, then a first export through its console, against the same
  mocks. `deno test --allow-read` in `quickstart/console` unit-tests the
  console's server.

CI runs all of them on every pull request.


## Before you open a pull request

- Run `./scripts/check-secrets.sh`. The repository must not contain secrets or
  personal data, and CI runs the same check.
- Add tests with every feature (ground rules, section 8).
- By contributing, you agree that your contribution is licensed under the
  [AGPL-3.0](LICENSE).
