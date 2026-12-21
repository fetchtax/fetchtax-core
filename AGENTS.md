# Instructions for coding agents

Follow [docs/ground-rules.md](docs/ground-rules.md). They are binding for every
change in this repository. If a task would break one of them, stop and say so
instead of working around it.

Run `./scripts/check-secrets.sh` before committing.

Database changes edit `supabase/schemas/` and generate the migration from it,
as [docs/schema-changes.md](docs/schema-changes.md) describes. Never write a
schema migration by hand.
