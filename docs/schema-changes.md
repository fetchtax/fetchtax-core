# Changing the database schema

The schema is declared in `supabase/schemas/` (ground rule 3.4). Each file
holds one object as it is now:

| Path | What it holds |
| --- | --- |
| `public/tables/<table>.sql` | The table with its constraints, indexes, triggers, row level security policies, comment and grants |
| `public/functions/<function>.sql` | The function with its grants |
| `public/views/<view>.sql` | The view with its grants |
| `storage/tables/objects.sql` | The storage policies of the engine's buckets |
| `_cluster/extensions/<extension>.sql` | Extensions the engine uses |

`supabase/migrations/` holds what the pipeline deploys. Every migration from
now on is generated from these files, so a pull request shows the change twice:
as a small diff of the schema file, which is what to review, and as the
generated migration, which repeats a changed function in full.

## Making a change

You need Docker, the local stack running (`supabase start`) and the CLI
version the scripts pin (`npx --yes supabase@3.7.0`, written as `supabase`
below).

1. Edit the files in `supabase/schemas/`. Add a column at the end of its
   table. A new table, view or function gets its own file in the folder of
   its kind, named after it; put its comment, policies and explicit grants
   (`revoke all ... from anon, authenticated`, then the grants to
   `authenticated`) in the same file.
2. Generate the migration:

   ```sh
   supabase db schema declarative sync --name <what_changes>
   ```

   It builds one database from the migrations and one from the schema files
   and writes the difference to
   `supabase/migrations/<timestamp>_<what_changes>.sql`. Answer yes to apply
   it to the local database, or pass `--no-apply`.
3. Read the generated migration. If it drops or recreates something you
   didn't mean to change, fix the schema files and generate it again.
4. Add what the schema files can't express to the migration by hand (below).
5. Run the tests: `supabase db reset` followed by `supabase test db`, or
   `./scripts/e2e.sh` for everything.
6. Commit the schema files and the migration together.

To redo a migration that isn't merged yet, delete it, run `supabase db reset`
and generate it again. A merged migration is never edited (ground rule 3.4);
a later change gets a new one.

## What goes into the migration by hand

The diff only compares schemas, not rows. These are hand-written statements
in the migration that changes them, and they are not in the schema files:

- **Reference data** (ground rule 3.7), such as the rows of
  `eu_member_states`: `insert`, `update` or `delete` statements.
- **Storage buckets** and their settings, such as the file size limit:
  `insert into storage.buckets ...` or `update storage.buckets ...`.

## Checks

`./scripts/e2e.sh`, and so CI, runs
`supabase db schema declarative sync --exit-code` before the tests. It fails
when the schema files and the migrations describe different schemas: a change
to the files without its migration, a migration written by hand, or a
generated migration edited beyond the additions above.

Don't regenerate the files with `supabase db schema declarative generate`. It
rewrites every file in its own layout and drops the explanatory comments
above the statements. Edit the files by hand instead.
