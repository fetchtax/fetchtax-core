# Security policy

## Reporting a vulnerability

Please don't report security vulnerabilities in public issues, discussions
or pull requests.

Report them privately through GitHub instead: open the repository's
**Security** tab and choose **Report a vulnerability**, or go directly to
[the new advisory form](https://github.com/HeyPragmatic/fetchtax-core/security/advisories/new).

Please include:

- what an attacker could do, and which user's data or which key it reaches;
- the steps to reproduce it, ideally against the [quickstart](quickstart/README.md)
  or the local test stack with made-up data;
- the commit you tested.

We will confirm that we received your report, keep you informed while we fix
it, and credit you in the advisory if you wish. Please give us reasonable
time to release a fix before you disclose the issue.

## Scope

In scope: the engine (`supabase/`), the deployment pipeline (`scripts/`)
and the example integration in `quickstart/`. The design they are meant to
uphold is described in the [security model](docs/security.md). A way for one
user to read, change or delete another user's data, or to reach a key
without using `source-connect` or `source-disconnect`, is exactly what we
want to hear about.

Out of scope: your own application that drives the engine, and weaknesses
that need the Supabase secret key, the database password or edge function
secrets to begin with.
