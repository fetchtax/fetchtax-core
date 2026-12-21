# ZIP engine

The ZIP engine builds ZIP archives from files that are already in Supabase
Storage and stores the archive in Storage, where the [export](export.md) and
the integration pick it up. It doesn't create download links. It
is the first feature of fetchtax-core and follows
[ground-rules.md](ground-rules.md) throughout.

The source files belong to whoever stored them, usually another feature of
the engine, such as the export. The ZIP engine only reads them with the user's access token. It
never uploads, changes, deletes or expires them (ground rules 4.3).

## How the export uses it

The ZIP engine has no edge functions of its own (ground rules 2.3). It is
shared code in `supabase/functions/_shared/zip/` with two steps, which
[`export-run`](export.md#export-run) runs with the caller's access token: once
per package, `zip-create-job`, then `zip-build-job` until the archive is
complete. The end-to-end tests run each step on its own through the
test-only function `tests/functions/test-step`, with the inputs below. A step
that fails stops `export-run` with `{ "code", "message" }` (see
[Errors](#errors)).

| Step | Inputs |
| --- | --- |
| `zip-create-job` | `files`, `file_name` |
| `zip-build-job` | `job_id` |

1. **The source files** are in any Supabase Storage bucket the user can read.
   The ZIP engine doesn't care which bucket or path, as long as the user's
   access token can read the file under that bucket's storage policies.

2. **Create a job** with `zip-create-job`:

   ```json
   {
     "files": [
       { "bucket": "documents", "path": "<user id>/2026/jan.pdf", "name": "invoices/2026-01.pdf" },
       { "bucket": "documents", "path": "<user id>/readme.txt" }
     ],
     "file_name": "export.zip"
   }
   ```

   `files` lists the members in archive order. `name` is the path inside the
   archive and defaults to the last segment of `path`. `file_name` is optional
   and is stored with the job as the archive's display name, for whoever uses
   the archive. The job records each file's size and ETag
   and checks every limit, so an oversized job fails here, before any work.

   Returns `{ "job_id", "status": "building", "member_count",
   "archive_size", "expires_at", ... }`.

3. **Build the archive** with `zip-build-job` and `{ "job_id" }`:

   - `{ "status": "building", "phase", "offset", "archive_size",
     "members_checksummed", "member_count" }`: not finished yet. Run the step
     again; the build continues where it stopped. `phase` is `checksum` while the
     source files' checksums are computed and `write` while the archive is
     written.
   - `{ "status": "complete", "archive_bucket", "archive_path",
     "archive_size", "file_name", "member_count", "completed_at",
     "expires_at" }`: done. The archive is in Storage at
     `archive_bucket/archive_path`, readable with the user's access token.
     Running the step again on a complete job returns the same result.

   Each run is one bounded step (see [How the build works](#how-the-build-works)),
   so it takes seconds at most (ground rules 2.7). `export-run` runs it again
   until the status is `complete`.

4. **Clean up.** Finished archives expire after 14 days and unfinished jobs
   after 1 day. Expired data is hidden at once and deleted when the
   integration calls `data-purge-expired`. To remove a user, call
   `data-delete-all` and then delete the user from Supabase Auth. Both
   return `{ "status": "complete", "files_deleted",
   "rows_deleted" }`, or `"status": "more"` when more than 1000 files were
   due; then call again. Neither touches the source files: deleting those is
   up to whoever stored them.

## Limits

Enforced only in Supabase (ground rules 4.4); the edge functions don't repeat them.
All of them are checked when the job is created.

| Limit | Value | Enforced by | Error |
| --- | --- | --- | --- |
| Size of one source file | 100 MiB (104857600 bytes) | check constraint `zip_job_members_size_limit` | `23514` naming `zip_job_members_size_limit` |
| Files per job | 20000 | check constraint `zip_job_members_count_limit` | `23514` naming `zip_job_members_count_limit` |
| Size of the archive | 3.5 GiB (3758096384 bytes) | check constraint `zip_jobs_archive_size_limit`, and the `zip-archives` bucket limit | `23514` naming `zip_jobs_archive_size_limit` |

These limits keep every archive below 4 GiB and 65535 entries, so it never
needs ZIP64 records. On hosted Supabase the project's global upload limit
must be at least 3.5 GiB, or it caps the archive size first. The deploy
pipeline raises it; that needs a paid plan, and the free plan allows 50 MB.

Changing a limit means changing the constraint in `supabase/schemas/` and
generating its migration, adding the bucket limit to that migration by hand
(buckets are data, [schema changes](schema-changes.md)), and an update of
this table.

## Errors

A failed request to Supabase fails the call: the function answers with a
non-2xx status and `{ "code", "message" }` with the failed request's own code
and message (ground rules 2.11). A failure, including a hit limit or a
missing or invalid access token, is a bug in the integration or in the
engine, to fix in code.

The codes below are what Supabase returns for the failed request.

| Code | Meaning |
| --- | --- |
| `ZIP01` | Invalid input, for example no `files`, or a file without `bucket` and `path` |
| `ZIP02` | Job not found. Another user's job is "not found" too |
| `ZIP03` | The job is in the wrong state for this call |
| `ZIP04` | A recorded checksum would change: the source file changed |
| `ZIP05` | Attempt to change a job's or member's identity, or to create a job other than with `zip_job_create` |
| `ZIP07` | Source files that don't exist or that the user can't read; `details` lists them |
| `23514` | A limit or a naming rule; the message names the constraint (see Limits, and `zip_job_members_name_valid`, `zip_jobs_file_name_valid`) |
| `23505` | Two files with the same name (`zip_job_members_name_unique`) |

`zip-build-job` adds its own codes while it builds.
`job_not_found` means the job doesn't exist or belongs to someone else.
`source_missing`, `source_changed`, `layout_mismatch` and `archive_too_large`
are permanent and mark the job `failed`; create a new job. `job_failed` is
returned for a job that failed earlier. `storage_error` is transient: run
`zip-build-job` again. `unauthorized` means the access token is missing or
not valid.

File names in the archive must be relative paths: no leading or trailing `/`,
no empty, `.` or `..` segments, no backslashes or control characters, at most
1024 bytes. Non-ASCII names are stored as UTF-8 and flagged as such.

## Data

| Object | Category | Lifetime |
| --- | --- | --- |
| table `zip_jobs` | expiring | 1 day while building, 14 days once complete |
| table `zip_job_members` | expiring | same `expires_at` as its job |
| bucket `zip-archives` | expiring | each archive is recorded by its `zip_jobs` row |
| source files | not the engine's | whoever stored them decides |

Storage buckets have no comment field, so the bucket's category is recorded
here and in the migration.

Archives are stored at `<user id>/<job id>.zip`. Row level security limits
every user to their own rows and archives; the policies are in
`supabase/schemas/public/tables/zip_jobs.sql`, `zip_job_members.sql` and
`supabase/schemas/storage/tables/objects.sql`.

## How the build works

Edge functions run under a limit of about 2 seconds of CPU time per request,
so no request may do work proportional to the size of a file or of the
archive. Each `zip-build-job` step is bounded, and `export-run` repeats it,
over as many requests as it takes, until the archive is complete.

- `zip_job_create` (SQL, security invoker) looks up every source file in
  `storage.objects` with the user's rights, records its size and ETag,
  computes the archive size from the STORE layout and checks the limits. From
  then on the job's layout never changes.
- **Checksum phase.** The central directory and every local header need each
  file's CRC-32. A request continues the checksums of the next files, reading
  at most `ZIP_CHUNK_BYTES` (a setting, 24 MiB by default) and at most 500 files with
  HTTP range requests, and stores the running CRC register and offset per
  file in `zip_job_members`. A 100 MiB file therefore takes five requests, and
  no request computes more than 24 MiB of CRC: about 30 ms at the 900 MiB/s
  the slice-by-8 implementation reaches.
- **Write phase.** Once every checksum is known, each request writes the next
  chunk of the archive (24 MiB by default, always a multiple of 6 MiB) to a
  resumable (TUS) upload. It reads only the bytes of the source files that fall
  into that chunk, and takes the checksums from the database. The last chunk
  carries the central directory.
- Every range read checks the file's ETag and size against the values
  recorded when the job was created. A file that changes or disappears during
  the build fails the job with `source_changed` or `source_missing` instead of
  producing an archive that mixes two versions.
- Progress lives in the member rows and in the upload's offset, so any request
  can continue the build, and repeating one is safe: the bytes of any range
  are a pure function of the recorded files.
- Everything runs with the user's access token and the publishable key;
  Supabase checks the token on every request the function makes.

A chunk that would read more than 500 files is shortened to fewer 6 MiB units,
but never below one. A job whose files are so small that thousands of them fit
into 6 MiB still costs one HTTP request per file, spread over the requests
that write those bytes.

The archive is written with resumable (TUS) uploads, not S3 multipart
uploads: Supabase's S3 protocol accepts user tokens only when signed with the
legacy anon key, which ground rule 3.3 rules out.
