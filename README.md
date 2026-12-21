# fetchtax Open Source Edition

fetchtax Open Source Edition turns your Stripe, Shopify and PayPal data into
DATEV bookings that your tax advisor can import, with the invoices attached.

> fetchtax Open Source Edition is built and maintained by **HeyPragmatic
> GmbH**, the company behind fetchtax. Its transformation logic (the API calls, the
> normalisation and the DATEV file formats) comes from the engine that runs
> the hosted service at [share.fetch.tax](https://share.fetch.tax).

## Key capabilities

![The console of fetchtax Open Source Edition with Stripe, Shopify and PayPal demo accounts connected](docs/images/console.png)

- Reads invoices, payments, payouts and fees from **Stripe**, **Shopify** and
  **PayPal**, with read-only access.
- Builds a **DATEV EXTF export** for any period: booking files, a PRAP file
  for deferred revenue, and DATEV document packages with the invoice PDFs, in
  one ZIP.
- Converts foreign currencies with the ECB's reference rates.
- Maps your revenue, fees and payouts to your accounts, with SKR03 defaults to
  start from.
- Runs entirely on [Supabase](https://supabase.com): hosted (Free plan
  included) or self-hosted, with one pipeline to deploy it.
- Keeps every user's data apart with row level security, and deletes it on
  request.

## Quick start

**Try it in your browser.** One click starts the whole stack in a GitHub
Codespace, with demo data so you don't need your own accounts:

[![Open in GitHub Codespaces](https://github.com/codespaces/badge.svg)](https://codespaces.new/fetchtax/fetchtax-core?quickstart=1)

**Self-host the entire stack.** Run Supabase, the engine and the web console
on your own machine or server with Docker and one command:
[quickstart guide](quickstart/README.md).

**Deploy to hosted Supabase.** Deploy the engine to your own project at
supabase.com (or to an existing self-hosted Supabase) and connect your own
application: [deployment guide](docs/deploy.md).

## Components

fetchtax Open Source Edition has three components:

- **Frontend**: usually your own application. [Connecting your
  application](docs/integration.md) explains how it drives the engine and the
  adapters. To start quickly, use the [console](quickstart/README.md) that
  comes with it.
- **Transformation engine**: generates the DATEV files.
- **Adapters**: one per data source. Each reads the data from its source and
  provides it to the transformation engine.

## Interface

Your application drives fetchtax Open Source Edition through its web API:

- [Connecting your application](docs/integration.md): which calls to make, in
  which order.
- [API reference](https://fetchtax.github.io/fetchtax-core/): the request,
  response and errors of every call, generated from the
  [OpenAPI specification](docs/openapi.yaml).

## Security model

Only connecting and disconnecting a data source need privileged access. Your
application's server makes these rare calls with the Supabase secret key and
decides which account each user may use. Everything else, including every
export, runs with the signed-in user's own access token, and row level
security in the database keeps every user's rows and files apart. Connections are
read-only at the data source.

[Security model](docs/security.md) explains which parts are trusted and why.
To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Open Source Edition, hosted or enterprise

| | Open Source Edition | [Hosted](https://share.fetch.tax) | Enterprise |
| --- | --- | --- | --- |
| Who runs it | You | fetchtax | You, supported by fetchtax |
| Connecting data sources | API keys entered manually (for example a restricted Stripe key) | One-click connection, for example through the fetchtax Stripe app | One-click connection, like hosted |
| User and access management | Basic | Advanced | Custom |
| Booking rules | Account mapping form | Custom rules in natural language | As a customization |
| Support and maintenance | Your responsibility | Included | Included |
| Licensing | AGPL-3.0 | Standard terms | Custom |
| Price | Free | [Pricing](https://share.fetch.tax) | [Contact us](https://fetch.tax) |

Enterprise is fetchtax Open Source Edition with support, maintenance and
customization from the fetchtax team.

## Contributing

Contributions are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) for the
ground rules, the repository layout and how to run the tests.

## License

[GNU Affero General Public License v3.0](LICENSE). If you run a modified version
as a network service, you must offer its users the corresponding source.

The console shows the license, a no-warranty notice and a link to the source
code in its footer. A modified version must keep these notices and link to its
own source.
