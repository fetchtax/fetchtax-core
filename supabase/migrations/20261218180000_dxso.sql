-- DATEV DXSO document packages (docs/export.md, "Document packages"): the
-- invoice PDFs of an export's entries, in ZIP packages of a document.xml plus
-- the PDFs, which the export's ZIP holds next to the booking files. Each
-- booking line links its document in field 20 (Beleglink, BEDI "<guid>").
--
-- New export steps, after plan_files:
--   plan_documents       freezes the documents and packs them into packages
--   write_package_xml    renders a package's document.xml into the exports bucket
--   package_zip_create   a ZIP job per package: document.xml and the PDFs
--   package_zip_build    builds the package ZIPs
-- then zip_create puts the files and the package ZIPs into the export's ZIP.
--
-- Limits, as in the live system: a package holds at most 2,500 documents and
-- 100,000,000 bytes of PDFs, so a package ZIP stays below the ZIP engine's
-- 100 MiB per file; a job has at most 999 packages.
--
-- Error codes:
--   FT165  export_document_missing  an entry's PDF isn't in Storage
--
-- Data categories (ground rules 3.2):
--   export_job_packages, export_job_documents  expiring, with their job's files
--   exports bucket, <user>/<job>/dxso/<n>/document.xml  expiring, recorded by export_job_packages
--   the package ZIPs                         zip-archives, recorded by zip_jobs

create extension if not exists "uuid-ossp" with schema extensions;

-- The guid of a document in an export job: stable for the job and the PDF, so
-- the Beleglink and the package agree without storing anything.
create function public.export_document_guid(p_job_id uuid, p_pdf_path text)
returns uuid
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select case when p_job_id is null or nullif(btrim(p_pdf_path), '') is null then null
              else extensions.uuid_generate_v5('f3f1b2c4-6a1e-5d7b-9c2f-8e4a1d0b5c63'::uuid, p_job_id::text || '/' || p_pdf_path)
         end;
$$;

alter table public.export_jobs add column documents_planned boolean not null default false;

create table public.export_job_packages (
  job_id         uuid not null,
  package_index  integer not null,
  owner_id       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  file_name      text not null,
  document_count integer not null,
  byte_size      bigint not null,
  xml_bucket     text not null default 'exports',
  xml_path       text not null,
  xml_byte_size  bigint,
  xml_stored_at  timestamptz,
  zip_job_id     uuid references public.zip_jobs (id) on delete set null,
  expires_at     timestamptz not null,

  primary key (job_id, package_index),
  constraint export_job_packages_job_fk foreign key (job_id, owner_id)
    references public.export_jobs (id, owner_id) on delete cascade,
  constraint export_job_packages_index_limit check (package_index between 1 and 999),
  constraint export_job_packages_document_limit check (document_count between 1 and 2500),
  constraint export_job_packages_size_limit check (byte_size between 0 and 100000000),
  constraint export_job_packages_xml_bucket_valid check (xml_bucket = 'exports'),
  constraint export_job_packages_stored_valid check (xml_stored_at is null or xml_byte_size is not null)
);

comment on table public.export_job_packages is
  'category: expiring. One DATEV DXSO package of an export job: its document.xml in the exports bucket at xml_path, '
  'and the ZIP job that packs it with the PDFs. expires_at is 1 day after the job was created.';

create index export_job_packages_owner_idx on public.export_job_packages (owner_id, expires_at);
create index export_job_packages_zip_idx on public.export_job_packages (zip_job_id);

create table public.export_job_documents (
  job_id        uuid not null,
  guid          uuid not null,
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  package_index integer not null,
  pdf_bucket    text not null default 'stripe-invoice-pdfs',
  pdf_path      text not null,
  byte_size     bigint not null,
  expires_at    timestamptz not null,

  primary key (job_id, guid),
  constraint export_job_documents_package_fk foreign key (job_id, package_index)
    references public.export_job_packages (job_id, package_index) on delete cascade,
  constraint export_job_documents_job_fk foreign key (job_id, owner_id)
    references public.export_jobs (id, owner_id) on delete cascade,
  constraint export_job_documents_pdf_bucket_valid check (pdf_bucket = 'stripe-invoice-pdfs')
);

comment on table public.export_job_documents is
  'category: expiring. One document (invoice PDF) of an export job, by the guid its booking lines link, '
  'and the package that holds it. expires_at is 1 day after the job was created.';

create index export_job_documents_owner_idx on public.export_job_documents (owner_id, expires_at);
create index export_job_documents_package_idx on public.export_job_documents (job_id, package_index);

do $$
declare
  t text;
begin
  foreach t in array array['export_job_packages', 'export_job_documents']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format($p$create policy %I on public.%I for select to authenticated
      using (owner_id = (select auth.uid()) and (expires_at > now() or (select public.include_expired())))$p$,
      t || '_select', t);
    execute format($p$create policy %I on public.%I for insert to authenticated
      with check (owner_id = (select auth.uid()))$p$, t || '_insert', t);
    execute format($p$create policy %I on public.%I for update to authenticated
      using (owner_id = (select auth.uid()) and expires_at > now())
      with check (owner_id = (select auth.uid()))$p$, t || '_update', t);
    execute format($p$create policy %I on public.%I for delete to authenticated
      using (owner_id = (select auth.uid()))$p$, t || '_delete', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- Storage: document.xml in the exports bucket
-- ---------------------------------------------------------------------------

update storage.buckets
   set allowed_mime_types = array['text/csv', 'text/plain', 'application/xml']
 where id = 'exports';

-- Only the document.xml files a building job planned, while they are unexpired.
create policy "exports insert package xml" on storage.objects for insert to authenticated
  with check (
    bucket_id = 'exports'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.export_job_packages p
                 where p.xml_bucket = 'exports' and p.xml_path = name and p.xml_stored_at is null and p.expires_at > now()));

create policy "exports update package xml" on storage.objects for update to authenticated
  using (bucket_id = 'exports' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (
    bucket_id = 'exports'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.export_job_packages p
                 where p.xml_bucket = 'exports' and p.xml_path = name and p.xml_stored_at is null and p.expires_at > now()));

-- ---------------------------------------------------------------------------
-- Steps
-- ---------------------------------------------------------------------------

create or replace function public.export_job_current_step(p_job_id uuid)
returns text
language sql
stable
security invoker
set search_path = ''
as $$
  select case
    when j.status = 'complete' then 'done'
    when exists (select 1 from public.export_job_syncs s where s.job_id = j.id and not s.done) then 'sync'
    when (select r.status from public.journal_runs r where r.id = j.journal_run_id) is distinct from 'complete' then 'build_journal'
    when not j.rates_done then 'exchange_rates'
    when j.accounts_mapped < (select count(*) from public.journal_run_connections c where c.run_id = j.journal_run_id) then 'map_accounts'
    when not j.files_planned then 'plan_files'
    when not j.documents_planned then 'plan_documents'
    when exists (select 1 from public.export_job_files f where f.job_id = j.id and f.stored_at is null) then 'write_file'
    when exists (select 1 from public.export_job_packages p where p.job_id = j.id and p.xml_stored_at is null) then 'write_package_xml'
    when exists (select 1 from public.export_job_packages p where p.job_id = j.id and p.zip_job_id is null) then 'package_zip_create'
    when exists (select 1 from public.export_job_packages p
                   join public.zip_jobs z on z.id = p.zip_job_id
                  where p.job_id = j.id and z.status <> 'complete') then 'package_zip_build'
    when j.zip_job_id is null then 'zip_create'
    else 'zip_build'
  end
  from public.export_jobs j
  where j.id = p_job_id;
$$;

create or replace function public.export_job_summary(p_job_id uuid)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  select jsonb_build_object(
    'export_job_id', j.id,
    'status', j.status,
    'done', j.status = 'complete',
    'step', case when j.status = 'complete' then 'done' else public.export_job_current_step(j.id) end,
    'period_start', j.period_start,
    'period_end', j.period_end,
    'base_currency', j.base_currency,
    'journal_run_id', j.journal_run_id,
    'zip_job_id', j.zip_job_id,
    'archive_bucket', j.archive_bucket,
    'archive_path', j.archive_path,
    'files', coalesce((
      select jsonb_agg(jsonb_build_object(
               'file_name', f.file_name, 'kind', f.kind, 'period', f.period,
               'entry_count', f.entry_count, 'byte_size', f.byte_size, 'stored', f.stored_at is not null)
             order by f.position)
        from public.export_job_files f where f.job_id = j.id), '[]'::jsonb)
      || coalesce((
      select jsonb_agg(jsonb_build_object(
               'file_name', p.file_name, 'kind', 'dxso', 'period', null,
               'entry_count', p.document_count, 'byte_size', z.archive_size,
               'stored', z.status is not distinct from 'complete')
             order by p.package_index)
        from public.export_job_packages p
        left join public.zip_jobs z on z.id = p.zip_job_id
       where p.job_id = j.id), '[]'::jsonb),
    'documents', (select count(*) from public.export_job_documents d where d.job_id = j.id),
    'created_at', j.created_at,
    'completed_at', j.completed_at,
    'expires_at', j.expires_at)
  from public.export_jobs j
  where j.id = p_job_id;
$$;

create or replace function public.export_job_next_step(p_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job  public.export_jobs;
  v_step text;
  v_zip  public.zip_jobs;
  v_out  jsonb;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'export job not found';
  end if;
  if v_job.journal_run_id is null and v_job.status <> 'complete' then
    raise exception using errcode = 'FT105', message = 'the export job''s journal run expired';
  end if;

  v_step := public.export_job_current_step(p_job_id);

  if v_step = 'zip_build' then
    select * into v_zip from public.zip_jobs z where z.id = v_job.zip_job_id;
    if not found then
      raise exception using errcode = 'FT105', message = 'the export job''s ZIP job expired';
    end if;
    if v_zip.status = 'complete' then
      update public.export_jobs j
         set status = 'complete', completed_at = now(),
             archive_bucket = v_zip.archive_bucket, archive_path = v_zip.archive_path,
             expires_at = v_zip.expires_at
       where j.id = p_job_id;
      v_step := 'done';
    end if;
  end if;

  v_out := jsonb_build_object('step', v_step, 'export_job_id', p_job_id, 'journal_run_id', v_job.journal_run_id);

  if v_step = 'sync' then
    select v_out || jsonb_build_object(
             'position', s.position, 'workflow', s.workflow, 'connection_id', s.connection_id,
             'period_start', s.period_start, 'period_end', s.period_end)
      into v_out
      from public.export_job_syncs s
     where s.job_id = p_job_id and not s.done
     order by s.position
     limit 1;
  elsif v_step = 'map_accounts' then
    select v_out || jsonb_build_object('connection_id', c.connection_id)
      into v_out
      from public.journal_run_connections c
     where c.run_id = v_job.journal_run_id and c.position = v_job.accounts_mapped;
  elsif v_step = 'write_file' then
    select v_out || jsonb_build_object('file_name', f.file_name, 'bucket', f.bucket, 'path', f.path)
      into v_out
      from public.export_job_files f
     where f.job_id = p_job_id and f.stored_at is null
     order by f.position
     limit 1;
  elsif v_step = 'write_package_xml' then
    select v_out || jsonb_build_object('package_index', p.package_index)
      into v_out
      from public.export_job_packages p
     where p.job_id = p_job_id and p.xml_stored_at is null
     order by p.package_index
     limit 1;
  elsif v_step = 'package_zip_create' then
    -- document.xml first, then the PDFs named by their guid in upper case,
    -- exactly as document.xml names them.
    select v_out || jsonb_build_object(
             'package_index', p.package_index,
             'zip_file_name', p.file_name,
             'files', jsonb_build_array(jsonb_build_object('bucket', p.xml_bucket, 'path', p.xml_path, 'name', 'document.xml'))
                      || (select jsonb_agg(jsonb_build_object('bucket', d.pdf_bucket, 'path', d.pdf_path,
                                                              'name', upper(d.guid::text) || '.pdf') order by d.guid)
                            from public.export_job_documents d
                           where d.job_id = p.job_id and d.package_index = p.package_index))
      into v_out
      from public.export_job_packages p
     where p.job_id = p_job_id and p.zip_job_id is null
     order by p.package_index
     limit 1;
  elsif v_step = 'package_zip_build' then
    select v_out || jsonb_build_object('package_index', p.package_index, 'zip_job_id', p.zip_job_id)
      into v_out
      from public.export_job_packages p
      join public.zip_jobs z on z.id = p.zip_job_id
     where p.job_id = p_job_id and z.status <> 'complete'
     order by p.package_index
     limit 1;
  elsif v_step = 'zip_create' then
    select v_out || jsonb_build_object(
             'zip_file_name', 'fetchtax-export-' || to_char(v_job.period_start at time zone 'UTC', 'YYYYMM')
                              || '-' || to_char((v_job.period_end at time zone 'UTC') - interval '1 day', 'YYYYMM') || '.zip',
             'files', jsonb_agg(m.file order by m.ord))
      into v_out
      from (select f.position as ord, jsonb_build_object('bucket', f.bucket, 'path', f.path, 'name', f.file_name) as file
              from public.export_job_files f
             where f.job_id = p_job_id
            union all
            select 100000 + p.package_index, jsonb_build_object('bucket', z.archive_bucket, 'path', z.archive_path, 'name', p.file_name)
              from public.export_job_packages p
              join public.zip_jobs z on z.id = p.zip_job_id
             where p.job_id = p_job_id) m;
  elsif v_step = 'zip_build' then
    v_out := v_out || jsonb_build_object('zip_job_id', v_job.zip_job_id);
  elsif v_step = 'done' then
    v_out := v_out || jsonb_build_object('summary', public.export_job_summary(p_job_id));
  end if;

  return v_out;
end;
$$;

-- ---------------------------------------------------------------------------
-- Planning the packages
-- ---------------------------------------------------------------------------

-- Freezes the documents the job's booking lines link (every entry of the
-- period with an archived PDF) and fills packages greedily, in guid order, as
-- the live system did: a package takes documents until the next one would
-- pass 2,500 documents or 100,000,000 bytes.
create function public.export_job_plan_documents(p_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job     public.export_jobs;
  v_missing integer;
  v_pkg     integer := 0;
  v_count   integer := 0;
  v_bytes   bigint := 0;
  v_prefix  text;
  r         record;
begin
  v_job := public.export_job_check_step(p_job_id, 'plan_documents');
  v_prefix := 'documents_' || v_job.datev_consultant_number || '_' || v_job.datev_client_number || '_';

  create temp table if not exists export_plan_documents (
    guid uuid primary key, pdf_path text, byte_size bigint, package_index integer) on commit drop;
  truncate pg_temp.export_plan_documents;

  insert into pg_temp.export_plan_documents (guid, pdf_path, byte_size)
  select public.export_document_guid(p_job_id, d.pdf_path), d.pdf_path, (o.metadata ->> 'size')::bigint
    from (select distinct e.pdf_path from public.export_job_entries(p_job_id) e where e.pdf_path is not null) d
    left join storage.objects o on o.bucket_id = 'stripe-invoice-pdfs' and o.name = d.pdf_path;

  select count(*) into v_missing from pg_temp.export_plan_documents where byte_size is null;
  if v_missing > 0 then
    raise exception using errcode = 'FT165',
      message = format('export_document_missing: %s documents of the period are not in Storage; run the sync again', v_missing);
  end if;

  for r in select * from pg_temp.export_plan_documents order by guid loop
    if v_pkg = 0 or v_count + 1 > 2500 or v_bytes + r.byte_size > 100000000 then
      v_pkg := v_pkg + 1;
      v_count := 0;
      v_bytes := 0;
    end if;
    v_count := v_count + 1;
    v_bytes := v_bytes + r.byte_size;
    update pg_temp.export_plan_documents x set package_index = v_pkg where x.guid = r.guid;
  end loop;

  insert into public.export_job_packages
    (job_id, package_index, file_name, document_count, byte_size, xml_path, expires_at)
  select p_job_id, x.package_index, v_prefix || lpad(x.package_index::text, 3, '0') || '.zip',
         count(*)::integer, sum(x.byte_size)::bigint,
         v_job.owner_id || '/' || p_job_id || '/dxso/' || x.package_index || '/document.xml', v_job.expires_at
    from pg_temp.export_plan_documents x
   group by x.package_index;

  insert into public.export_job_documents (job_id, guid, package_index, pdf_path, byte_size, expires_at)
  select p_job_id, x.guid, x.package_index, x.pdf_path, x.byte_size, v_job.expires_at
    from pg_temp.export_plan_documents x;

  update public.export_jobs j set documents_planned = true where j.id = p_job_id;
  drop table pg_temp.export_plan_documents;
  return public.export_job_summary(p_job_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- document.xml
-- ---------------------------------------------------------------------------

-- The document.xml of one package (DATEV XML interface, Document v06.0), as
-- the live system wrote it: one document of type 2 per PDF, named by its
-- guid in upper case.
create function public.export_package_xml_text(p_job_id uuid, p_package_index integer)
returns text
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_job  public.export_jobs;
  v_body text;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  select string_agg(
           '    <document guid="' || upper(d.guid::text) || '" type="2" processID="1">'
           || E'\n      <extension xsi:type="File" name="' || upper(d.guid::text) || '.pdf"/>'
           || E'\n    </document>', E'\n' order by d.guid)
    into v_body
    from public.export_job_documents d
   where d.job_id = p_job_id and d.package_index = p_package_index;

  return '<?xml version="1.0" encoding="utf-8"?>' || E'\n'
      || '<archive xmlns="http://xml.datev.de/bedi/tps/document/v06.0"' || E'\n'
      || '         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"' || E'\n'
      || '         xsi:schemaLocation="http://xml.datev.de/bedi/tps/document/v06.0 Document_v060.xsd"' || E'\n'
      || '         version="6.0" generatingSystem="fetch.tax">' || E'\n'
      || '  <header>' || E'\n'
      || '    <date>' || to_char(v_job.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS') || '</date>' || E'\n'
      || '  </header>' || E'\n'
      || '  <content>' || E'\n'
      || coalesce(v_body, '') || E'\n'
      || '  </content>' || E'\n'
      || '</archive>' || E'\n';
end;
$$;

-- Renders the document.xml of a package and records its size. Returns
-- { package_index, bucket, path, content_type, text }; export-run uploads text
-- as UTF-8 and then calls export_job_package_xml_stored.
create function public.export_job_render_package_xml(p_job_id uuid, p_package_index integer)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_pkg  public.export_job_packages;
  v_text text;
begin
  perform public.export_job_check_step(p_job_id, 'write_package_xml');
  select * into v_pkg from public.export_job_packages p
   where p.job_id = p_job_id and p.package_index = p_package_index and p.xml_stored_at is null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: no such package to write';
  end if;
  v_text := public.export_package_xml_text(p_job_id, p_package_index);
  update public.export_job_packages p set xml_byte_size = octet_length(convert_to(v_text, 'UTF8'))
   where p.job_id = p_job_id and p.package_index = p_package_index;
  return jsonb_build_object('package_index', p_package_index, 'bucket', v_pkg.xml_bucket, 'path', v_pkg.xml_path,
                            'content_type', 'application/xml', 'text', v_text);
end;
$$;

create function public.export_job_package_xml_stored(p_job_id uuid, p_package_index integer)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_pkg  public.export_job_packages;
  v_size bigint;
begin
  perform public.export_job_check_step(p_job_id, 'write_package_xml');
  select * into v_pkg from public.export_job_packages p
   where p.job_id = p_job_id and p.package_index = p_package_index and p.xml_byte_size is not null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: the package''s document.xml was not rendered';
  end if;
  select (o.metadata ->> 'size')::bigint into v_size
    from storage.objects o where o.bucket_id = v_pkg.xml_bucket and o.name = v_pkg.xml_path;
  if v_size is distinct from v_pkg.xml_byte_size then
    raise exception using errcode = 'FT148',
      message = format('export_file_not_stored: %s holds %s bytes, %s were rendered', v_pkg.xml_path, v_size, v_pkg.xml_byte_size);
  end if;
  update public.export_job_packages p set xml_stored_at = now()
   where p.job_id = p_job_id and p.package_index = p_package_index;
  return jsonb_build_object('export_job_id', p_job_id, 'package_index', p_package_index, 'byte_size', v_size);
end;
$$;

-- Records the ZIP job zip-create-job made for a package.
create function public.export_job_package_zip_created(p_job_id uuid, p_package_index integer, p_zip_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform public.export_job_check_step(p_job_id, 'package_zip_create');
  if not exists (select 1 from public.zip_jobs z where z.id = p_zip_job_id) then
    raise exception using errcode = 'FT105', message = 'ZIP job not found';
  end if;
  update public.export_job_packages p set zip_job_id = p_zip_job_id
   where p.job_id = p_job_id and p.package_index = p_package_index and p.zip_job_id is null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: the package already has a ZIP job';
  end if;
  return jsonb_build_object('export_job_id', p_job_id, 'package_index', p_package_index, 'zip_job_id', p_zip_job_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- Booking file and README
-- ---------------------------------------------------------------------------

-- The Buchungsstapel, now with the Beleglink (field 20).
create or replace function public.extf_file_text(p_job_id uuid, p_period text)
returns text
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_job      public.export_jobs;
  v_month    date := to_date(p_period || '01', 'YYYYMMDD');
  v_fy_start date;
  v_base     text;
  v_body     text;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  v_base := v_job.base_currency;
  v_fy_start := make_date(
    case when extract(month from v_month)::integer >= v_job.fiscal_year_start_month
         then extract(year from v_month)::integer else extract(year from v_month)::integer - 1 end,
    v_job.fiscal_year_start_month, 1);

  -- Ordered by the run's merged order (time, then connection).
  select string_agg(line, E'\r\n' order by seq) into v_body
  from (
    select e.sequence_number as seq,
      array_to_string(
        array[
          /*  1 Umsatz              */ public.extf_amount(e.presentment_amount, e.presentment_currency),
          /*  2 Soll/Haben          */ case when e.presentment_amount < 0 then '"H"' else '"S"' end,
          /*  3 WKZ Umsatz          */ '"' || e.presentment_currency || '"',
          /*  4 Kurs                */ case when e.presentment_currency <> v_base
                                            then replace(to_char(round(1 / e.exchange_rate, 6), 'FM9990.000000'), '.', ',')
                                            else '' end,
          /*  5 Basis-Umsatz        */ case when e.presentment_currency <> v_base
                                            then public.extf_amount(e.base_currency_amount, v_base) else '' end,
          /*  6 WKZ Basis-Umsatz    */ case when e.presentment_currency <> v_base then '"' || v_base || '"' else '""' end,
          /*  7 Konto               */ e.debit_account_external,
          /*  8 Gegenkonto          */ e.credit_account_external,
          /*  9 BU-Schlüssel        */ '"' || coalesce(e.debit_tax_code_external, e.credit_tax_code_external, '') || '"',
          /* 10 Belegdatum          */ to_char(e.occurred_at at time zone 'UTC', 'DDMM'),
          /* 11 Belegfeld 1         */ public.extf_document_number(e.receivable_id),
          /* 12 Belegfeld 2         */ '""',
          /* 13 Skonto              */ '',
          /* 14 Buchungstext        */ public.extf_text(concat_ws(' - ',
                                         nullif(btrim(case e.event_type
                                           when 'invoice.finalized'  then 'Rechnung ausgestellt'
                                           when 'invoice.voided'     then 'Rechnung storniert'
                                           when 'credit_note.issued' then 'Gutschrift ausgestellt'
                                           when 'credit_note.voided' then 'Gutschrift storniert'
                                           else e.event_description end), ''),
                                         e.business_partner_country,
                                         nullif(btrim(e.business_partner_name), '')), 60),
          /* 15 Postensperre        */ '',
          /* 16 Diverse Adressnr.   */ '""',
          /* 17 Geschäftspartnerbank*/ '',
          /* 18 Sachverhalt         */ '',
          /* 19 Zinssperre          */ '',
          -- DATEV resolves BEDI "<guid>" to the document of that guid in the
          -- job's DXSO packages.
          /* 20 Beleglink           */ case when e.pdf_path is not null
                                            then public.extf_text('BEDI "' || upper(public.export_document_guid(p_job_id, e.pdf_path)::text) || '"', 210)
                                            else '""' end
        ]
        || array_fill('""'::text, array[16])   -- 21..36 Beleginfo
        || array[
          /* 37 KOST1               */ '""',
          /* 38 KOST2               */ '""',
          /* 39 Kost-Menge          */ '',
          -- OSS: the B2C customer has no VAT id, so field 40 holds the
          -- destination country alone, in its VAT id form (EL for Greece).
          /* 40 EU-Land u. UStID    */ case coalesce(e.debit_eu_treatment, e.credit_eu_treatment)
                                            when 'reverse_charge' then public.extf_text(e.business_partner_vat_id, 15)
                                            when 'oss' then public.extf_text(
                                              case e.business_partner_country when 'GR' then 'EL' else e.business_partner_country end, 15)
                                            else '""' end,
          /* 41 EU-Steuersatz       */ case when coalesce(e.debit_eu_treatment, e.credit_eu_treatment) is not null and e.vat_rate is not null
                                            then replace(to_char(e.vat_rate, 'FM00.00'), '.', ',') else '' end,
          /* 42 Abw. Versteuerung   */ '""',
          /* 43..47                 */ '', '', '', '', '',
          /* 48 Zusatzinfo Art 1    */ case when e.credit_note_number is not null then public.extf_text('Gutschrift-Nr.', 20) else '""' end,
          /* 49 Zusatzinfo Inhalt 1 */ case when e.credit_note_number is not null then public.extf_text(e.credit_note_number, 210) else '""' end
        ]
        || array_fill('""'::text, array[38])   -- 50..87 Zusatzinformation 2..20
        || array[
          /* 88  */ '', /* 89  */ '', /* 90  */ '', /* 91  */ '""',
          /* 92  */ '', /* 93  */ '', /* 94  */ '', /* 95  */ '""',
          /* 96  */ '""', /* 97 */ '', /* 98 */ '""',
          /* 99  */ '', /* 100 */ '', /* 101 */ '',
          /* 102 */ '""', /* 103 */ '""', /* 104 */ '',
          /* 105 */ '""', /* 106 */ '', /* 107 */ '""', /* 108 */ '',
          /* 109 */ '""', /* 110 */ '""', /* 111 */ '', /* 112 */ '""',
          /* 113 */ '',
          /* 114 Festschreibung */ '0',
          /* 115 */ '', /* 116 */ '', /* 117 */ '',
          /* 118 */ '""', /* 119 */ '', /* 120 */ '""', /* 121 */ '""',
          /* 122 */ '', /* 123 */ '""', /* 124 */ '', /* 125 */ ''
        ], ';') as line
      from public.export_job_entries(p_job_id) e
     where to_char(e.occurred_at at time zone 'UTC', 'YYYYMM') = p_period
  ) lines;

  -- Header, format 700 / Buchungsstapel version 13. Festschreibung (field 21
  -- here, 114 on each line) is 0: the engine only suggests postings.
  return array_to_string(array[
      '"EXTF"', '700', '21', '"Buchungsstapel"', '13',
      to_char(v_job.created_at at time zone 'UTC', 'YYYYMMDDHH24MISSMS'),
      '', '""', '""', '""',
      v_job.datev_consultant_number::text, v_job.datev_client_number::text,
      to_char(v_fy_start, 'YYYYMMDD'),
      v_job.gl_account_length::text,
      to_char(v_month, 'YYYYMMDD'),
      to_char((v_month + interval '1 month - 1 day')::date, 'YYYYMMDD'),
      '""', '""', '1', '0', '0', '"' || v_base || '"',
      '', '""', '', '', '""', '', '', '""', '""'
    ], ';')
    || E'\r\n' || public.extf_caption_line()
    || E'\r\n' || coalesce(v_body, '')
    || E'\r\n';
end;
$$;

-- The README of the archive, now with the document packages.
create or replace function public.export_readme_text(p_job_id uuid)
returns text
language sql
stable
security invoker
set search_path = ''
as $$
  select concat_ws(E'\r\n',
    'fetch.tax DATEV-Export / DATEV export',
    '',
    'Zeitraum / Period: ' || to_char(j.period_start at time zone 'UTC', 'YYYY-MM-DD')
      || ' - ' || to_char((j.period_end at time zone 'UTC') - interval '1 day', 'YYYY-MM-DD'),
    'Beraternummer / Consultant number: ' || j.datev_consultant_number,
    'Mandantennummer / Client number: ' || j.datev_client_number,
    'Sachkontenlänge / G/L account length: ' || j.gl_account_length,
    'Basiswährung / Base currency: ' || j.base_currency,
    'Export-Job: ' || j.id,
    '',
    'Buchungsstapel (DATEV-Format EXTF 700, Version 13, UTF-8):',
    coalesce((select string_agg('  ' || f.file_name || '  ' || f.entry_count || ' Buchungen / postings', E'\r\n' order by f.position)
                from public.export_job_files f where f.job_id = j.id and f.kind = 'extf'),
             '  keine / none'),
    '',
    'Belegpakete / Document packages (DATEV XML-Schnittstelle, DXSO):',
    coalesce((select string_agg('  ' || p.file_name || '  ' || p.document_count || ' Belege / documents', E'\r\n' order by p.package_index)
                from public.export_job_packages p where p.job_id = j.id),
             '  keine / none'),
    '',
    'Import: DATEV Rechnungswesen, Bestand > Importieren > Stapelverarbeitung (ASCII-Daten).',
    'Die Belegpakete zuerst übertragen: der Beleglink (BEDI) jeder Buchung verweist auf ihren Beleg.',
    'Transfer the document packages first: each posting''s Beleglink (BEDI) refers to its document.',
    'Die Buchungen sind nicht festgeschrieben (Festschreibung 0) und vor der Übernahme zu prüfen.',
    'The postings are not locked (Festschreibung 0); review them before taking them over.',
    '')
  from public.export_jobs j
  where j.id = p_job_id;
$$;

-- ---------------------------------------------------------------------------
-- Clean-up (ground rules 5)
-- ---------------------------------------------------------------------------

create or replace function public.data_expired_files()
returns table (bucket text, path text)
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  return query
    select o.bucket_id, o.name
      from storage.objects o
      join public.zip_jobs j
        on o.bucket_id = j.archive_bucket and o.name = j.archive_path
     where j.expires_at <= now()
    union all
    select o.bucket_id, o.name
      from storage.objects o
      join public.export_job_files f
        on o.bucket_id = f.bucket and o.name = f.path
     where f.expires_at <= now()
    union all
    select o.bucket_id, o.name
      from storage.objects o
      join public.export_job_packages p
        on o.bucket_id = p.xml_bucket and o.name = p.xml_path
     where p.expires_at <= now();
end;
$$;

create or replace function public.data_purge_expired()
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
  v_more  integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.export_job_documents d where d.expires_at <= now();
  delete from public.export_job_packages p where p.expires_at <= now();
  delete from public.export_job_files f where f.expires_at <= now();
  delete from public.export_job_account_rules r where r.expires_at <= now();
  delete from public.export_job_syncs s where s.expires_at <= now();
  delete from public.export_jobs j where j.expires_at <= now();
  get diagnostics v_count = row_count;
  delete from public.zip_job_members m where m.expires_at <= now();
  delete from public.zip_jobs j where j.expires_at <= now();
  get diagnostics v_more = row_count;
  v_count := v_count + v_more;
  delete from public.journal_runs r where r.expires_at <= now();
  get diagnostics v_more = row_count;
  return v_count + v_more;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------

revoke execute on function
  public.export_document_guid(uuid, text),
  public.export_job_plan_documents(uuid),
  public.export_package_xml_text(uuid, integer),
  public.export_job_render_package_xml(uuid, integer),
  public.export_job_package_xml_stored(uuid, integer),
  public.export_job_package_zip_created(uuid, integer, uuid)
from public, anon;

grant execute on function
  public.export_document_guid(uuid, text),
  public.export_job_plan_documents(uuid),
  public.export_package_xml_text(uuid, integer),
  public.export_job_render_package_xml(uuid, integer),
  public.export_job_package_xml_stored(uuid, integer),
  public.export_job_package_zip_created(uuid, integer, uuid)
to authenticated;
