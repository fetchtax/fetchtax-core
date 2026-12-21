set client_min_messages = warning;
-- Test-only fixtures for tests/e2e, applied by scripts/e2e.sh to the local
-- stack. Never part of a deployment.
--
-- The ZIP engine reads source files that other features stored. In the tests
-- that "other feature" is this bucket: each user uploads to their own prefix
-- and can read only their own files.
insert into storage.buckets (id, name, public, file_size_limit)
values ('e2e-sources', 'e2e-sources', false, 209715200)
on conflict (id) do nothing;

drop policy if exists "e2e-sources own" on storage.objects;
create policy "e2e-sources own" on storage.objects
  for all to authenticated
  using (bucket_id = 'e2e-sources' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'e2e-sources' and (storage.foldername(name))[1] = (select auth.uid())::text);
