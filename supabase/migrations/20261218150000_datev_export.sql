-- DATEV EXTF export: one ZIP per export job.
--
-- See docs/export.md.
--
-- An export job takes a period of whole calendar months (UTC), a set of
-- connections, the DATEV settings and the user's account rules. Export - Run
-- then does one bounded step after another, each recorded here, so any call
-- continues where the last one stopped (ground rules 2.7):
--
--   sync            the connections' sync workflows over the job's window
--   build_journal   Journal - Build Run
--   exchange_rates  Journal - Add Exchange Rates
--   map_accounts    the account rules, one connection at a time
--   plan_files      checks every exportable entry, plans one EXTF file per
--                   month and a README
--   write_file      renders one file and stores it in the exports bucket
--   zip_create      ZIP - Create Job over the stored files
--   zip_build       ZIP - Build Job, until the archive is complete
--
-- export_job_next_step names the next step; the workflow performs it and
-- records it with the function for that step.
--
-- eu_member_states        EU member states and when they joined or left
--                         (reference data, ground rules 3.8)
-- export_jobs             one export job and how far it got
-- export_job_syncs        the sync workflows a job runs, in order
-- export_job_account_rules the account rules, first match wins
-- export_job_files        the files of the archive, in the exports bucket
-- exports                 bucket with the rendered files, under
--                         <user id>/<job id>/<file name>
--
-- Data categories (ground rules 4): eu_member_states is reference data.
-- Everything else is expiring: a job, its rules and its files expire 1 day
-- after the job was created; a complete job then lives as long as its ZIP
-- (14 days). The rendered files expire after 1 day either way: the ZIP holds
-- them.
--
-- Limits (ground rules 4.5-4.7), each with its own name or code:
--   export_jobs_period_months          whole calendar months (UTC)
--   journal_runs_period_limit          at most 12 months (the job's journal run)
--   journal_run_connections_count_limit at most 20 connections
--   export_jobs_datev_consultant_number_valid  1001 to 9999999
--   export_jobs_datev_client_number_valid      1 to 99999
--   export_jobs_gl_account_length_valid        4 to 8
--   export_jobs_fiscal_year_start_month_valid  1 to 12
--   export_job_account_rules_count_limit       at most 1,000 rules
--   exports bucket                     100 MiB per file
--   FT139 export_jobs_per_user_limit   at most 10 unexpired jobs
--   FT140 export_entries_unmapped      an entry side has no external account
--   FT141 export_tax_code_unusable     the sides' tax codes differ, or one
--                                      isn't 1 to 4 digits, or is 49
--   FT142 export_eu_treatment_conflict the sides name different EU treatments
--   FT143 export_account_pair_unusable an account isn't digits, is longer
--                                      than gl_account_length + 1, is all
--                                      zeros, or both sides are the same
--   FT144 export_exchange_rate_unusable a foreign currency entry without a
--                                      rate, or one DATEV can't hold
--   FT145 export_tax_rate_unrepresentable  an EU treatment with a rate DATEV
--                                      can't hold, or OSS without a rate
--   FT146 export_oss_country_missing   an OSS entry without a country
--   FT147 export_month_entry_limit     at most 50,000 entries in one month
--   FT148 export_file_not_stored       the stored file isn't the rendered one
--   FT149 export_job_step_invalid      a step recorded out of order

-- ---------------------------------------------------------------------------
-- EU member states (reference)
-- ---------------------------------------------------------------------------

create table public.eu_member_states (
  country_code text primary key,
  valid_from   date not null,
  valid_to     date,

  constraint eu_member_states_country_code_valid check (country_code ~ '^[A-Z]{2}$'),
  constraint eu_member_states_validity_valid check (valid_to is null or valid_to > valid_from)
);

comment on table public.eu_member_states is
  'category: reference. EU member states by ISO 3166 code (GR for Greece), for the region conditions of '
  'account rules. valid_from inclusive, valid_to exclusive: the United Kingdom left the EU VAT area on 2021-01-01.';

insert into public.eu_member_states (country_code, valid_from, valid_to) values
  ('BE', '1958-01-01', null), ('DE', '1958-01-01', null), ('FR', '1958-01-01', null),
  ('IT', '1958-01-01', null), ('LU', '1958-01-01', null), ('NL', '1958-01-01', null),
  ('DK', '1973-01-01', null), ('IE', '1973-01-01', null), ('GB', '1973-01-01', '2021-01-01'),
  ('GR', '1981-01-01', null), ('ES', '1986-01-01', null), ('PT', '1986-01-01', null),
  ('AT', '1995-01-01', null), ('FI', '1995-01-01', null), ('SE', '1995-01-01', null),
  ('CY', '2004-05-01', null), ('CZ', '2004-05-01', null), ('EE', '2004-05-01', null),
  ('HU', '2004-05-01', null), ('LT', '2004-05-01', null), ('LV', '2004-05-01', null),
  ('MT', '2004-05-01', null), ('PL', '2004-05-01', null), ('SI', '2004-05-01', null),
  ('SK', '2004-05-01', null), ('BG', '2007-01-01', null), ('RO', '2007-01-01', null),
  ('HR', '2013-07-01', null);

alter table public.eu_member_states enable row level security;
create policy eu_member_states_select on public.eu_member_states for select to authenticated using (true);
revoke all on public.eu_member_states from anon, authenticated;
grant select on public.eu_member_states to authenticated;

-- ---------------------------------------------------------------------------
-- External accounts on journal entries
-- ---------------------------------------------------------------------------

alter table public.journal_entries
  add column debit_account_external   text,
  add column credit_account_external  text,
  add column debit_tax_code_external  text,
  add column credit_tax_code_external text,
  add column debit_eu_treatment       text,
  add column credit_eu_treatment      text,
  add constraint journal_entries_eu_treatment_valid check (
    (debit_eu_treatment is null or debit_eu_treatment in ('reverse_charge', 'oss'))
    and (credit_eu_treatment is null or credit_eu_treatment in ('reverse_charge', 'oss')));

comment on column public.journal_entries.debit_account_external is
  'The debit account in the export''s chart of accounts, from the first matching account rule. '
  'Likewise credit_account_external, the tax codes and EU treatments of both sides.';

-- ---------------------------------------------------------------------------
-- Export jobs
-- ---------------------------------------------------------------------------

create table public.export_jobs (
  id                       uuid primary key default gen_random_uuid(),
  owner_id                 uuid not null default auth.uid() references auth.users (id) on delete cascade,
  journal_run_id           uuid,
  period_start             timestamptz not null,
  period_end               timestamptz not null,
  base_currency            text not null,
  datev_consultant_number  integer not null,
  datev_client_number      integer not null,
  gl_account_length        integer not null,
  fiscal_year_start_month  integer not null,
  status                   text not null default 'building',
  rates_done               boolean not null default false,
  accounts_mapped          integer not null default 0,
  files_planned            boolean not null default false,
  zip_job_id               uuid references public.zip_jobs (id) on delete set null,
  archive_bucket           text,
  archive_path             text,
  created_at               timestamptz not null default now(),
  completed_at             timestamptz,
  expires_at               timestamptz not null default now() + interval '1 day',

  constraint export_jobs_id_owner_unique unique (id, owner_id),
  constraint export_jobs_run_fk foreign key (journal_run_id, owner_id)
    references public.journal_runs (id, owner_id) on delete set null (journal_run_id),
  constraint export_jobs_period_months check (
    period_end > period_start
    and period_start = date_trunc('month', period_start at time zone 'UTC') at time zone 'UTC'
    and period_end = date_trunc('month', period_end at time zone 'UTC') at time zone 'UTC'),
  constraint export_jobs_base_currency_valid check (base_currency ~ '^[A-Z]{3}$'),
  constraint export_jobs_datev_consultant_number_valid check (datev_consultant_number between 1001 and 9999999),
  constraint export_jobs_datev_client_number_valid check (datev_client_number between 1 and 99999),
  constraint export_jobs_gl_account_length_valid check (gl_account_length between 4 and 8),
  constraint export_jobs_fiscal_year_start_month_valid check (fiscal_year_start_month between 1 and 12),
  constraint export_jobs_status_valid check (status in ('building', 'complete')),
  constraint export_jobs_archive_valid check ((status = 'complete') = (archive_path is not null))
);

comment on table public.export_jobs is
  'category: expiring. One DATEV EXTF export: period, connections (through its journal run), DATEV settings '
  'and how far Export - Run got. expires_at is 1 day after creation; a complete job then expires with its ZIP.';

create index export_jobs_owner_expires_idx on public.export_jobs (owner_id, expires_at);
create index export_jobs_run_idx on public.export_jobs (journal_run_id);
create index export_jobs_zip_idx on public.export_jobs (zip_job_id);

create table public.export_job_syncs (
  job_id        uuid not null,
  position      integer not null,
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id uuid not null,
  workflow      text not null,
  period_start  timestamptz,
  period_end    timestamptz,
  done          boolean not null default false,
  expires_at    timestamptz not null,

  primary key (job_id, position),
  constraint export_job_syncs_job_fk foreign key (job_id, owner_id)
    references public.export_jobs (id, owner_id) on delete cascade,
  constraint export_job_syncs_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint export_job_syncs_workflow_valid check (workflow in (
    'stripe_invoices', 'stripe_voided_invoices', 'stripe_credit_notes',
    'stripe_invoice_payments', 'stripe_balance_transactions', 'stripe_details')),
  constraint export_job_syncs_period_valid check ((period_start is null) = (period_end is null))
);

comment on table public.export_job_syncs is
  'category: expiring. The sync workflows an export job runs before building its journal, in order. '
  'expires_at follows the job''s creation.';

create index export_job_syncs_owner_idx on public.export_job_syncs (owner_id, expires_at);
create index export_job_syncs_connection_idx on public.export_job_syncs (connection_id);

create table public.export_job_account_rules (
  job_id                           uuid not null,
  rule_index                       integer not null,
  owner_id                         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  internal_account                 text not null,
  external_account                 text not null,
  vat_rate                         numeric(9, 4),
  region_scope                     text,
  country_codes                    text[],
  business_partner_vat_id_provided boolean,
  external_tax_code                text,
  eu_treatment                     text,
  valid_from                       date,
  valid_to                         date,
  expires_at                       timestamptz not null,

  primary key (job_id, rule_index),
  constraint export_job_account_rules_job_fk foreign key (job_id, owner_id)
    references public.export_jobs (id, owner_id) on delete cascade,
  constraint export_job_account_rules_count_limit check (rule_index >= 0 and rule_index < 1000),
  constraint export_job_account_rules_internal_account_valid check (btrim(internal_account) <> ''),
  constraint export_job_account_rules_external_account_valid check (btrim(external_account) <> ''),
  constraint export_job_account_rules_tax_code_valid check (external_tax_code is null or btrim(external_tax_code) <> ''),
  constraint export_job_account_rules_region_scope_valid check (
    region_scope is null or region_scope in ('domestic', 'eu_other', 'third_country', 'countries')),
  constraint export_job_account_rules_country_codes_valid check (
    case when region_scope = 'countries'
         then country_codes is not null and array_length(country_codes, 1) >= 1
              and array_to_string(country_codes, ',') ~ '^[A-Z]{2}(,[A-Z]{2})*$'
         else country_codes is null end),
  constraint export_job_account_rules_eu_treatment_valid check (eu_treatment is null or eu_treatment in ('reverse_charge', 'oss')),
  constraint export_job_account_rules_validity_valid check (valid_from is null or valid_to is null or valid_from < valid_to)
);

comment on table public.export_job_account_rules is
  'category: expiring. An export job''s account rules: each side of each journal entry takes the first rule '
  '(lowest rule_index) whose conditions match. expires_at follows the job''s creation.';

create index export_job_account_rules_owner_idx on public.export_job_account_rules (owner_id, expires_at);

create table public.export_job_files (
  job_id      uuid not null,
  file_name   text not null,
  owner_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  position    integer not null,
  kind        text not null,
  period      text,
  entry_count integer,
  bucket      text not null default 'exports',
  path        text not null,
  byte_size   bigint,
  sha256      text,
  rendered_at timestamptz,
  stored_at   timestamptz,
  expires_at  timestamptz not null,

  primary key (job_id, file_name),
  constraint export_job_files_job_fk foreign key (job_id, owner_id)
    references public.export_jobs (id, owner_id) on delete cascade,
  constraint export_job_files_position_unique unique (job_id, position),
  constraint export_job_files_kind_valid check (kind in ('readme', 'extf')),
  constraint export_job_files_period_valid check ((kind = 'extf') = (period is not null) and (period is null or period ~ '^\d{6}$')),
  constraint export_job_files_bucket_valid check (bucket = 'exports'),
  constraint export_job_files_sha256_valid check (sha256 is null or sha256 ~ '^[0-9a-f]{64}$'),
  constraint export_job_files_stored_valid check (stored_at is null or rendered_at is not null)
);

comment on table public.export_job_files is
  'category: expiring. One file of an export job''s archive, stored in the exports bucket at path. '
  'expires_at is 1 day after the job was created; the ZIP keeps the content.';

create index export_job_files_owner_idx on public.export_job_files (owner_id, expires_at);

do $$
declare
  t text;
begin
  foreach t in array array['export_jobs', 'export_job_syncs', 'export_job_account_rules', 'export_job_files']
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

-- At most 10 unexpired export jobs per user.
create function public.export_jobs_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.owner_id from new_rows n) o
     where (select count(*) from public.export_jobs j
             where j.owner_id = o.owner_id and j.expires_at > now()) > 10
  ) then
    raise exception using errcode = 'FT139',
      message = 'export_jobs_per_user_limit: a user has at most 10 unexpired export jobs';
  end if;
  return null;
end;
$$;

create trigger export_jobs_limit
  after insert on public.export_jobs
  referencing new table as new_rows
  for each statement execute function public.export_jobs_limit();

-- ---------------------------------------------------------------------------
-- Storage: the exports bucket
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('exports', 'exports', false, 104857600, array['text/csv', 'text/plain']);

comment on column public.export_job_files.path is
  'Path in the exports bucket (category: expiring, rows in export_job_files): <user id>/<job id>/<file name>.';

create policy "exports select own" on storage.objects for select to authenticated
  using (bucket_id = 'exports' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- Only the files a building job planned, while they are unexpired.
create policy "exports insert planned" on storage.objects for insert to authenticated
  with check (
    bucket_id = 'exports'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.export_job_files f
                 where f.bucket = 'exports' and f.path = name and f.stored_at is null and f.expires_at > now()));

create policy "exports update planned" on storage.objects for update to authenticated
  using (bucket_id = 'exports' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (
    bucket_id = 'exports'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.export_job_files f
                 where f.bucket = 'exports' and f.path = name and f.stored_at is null and f.expires_at > now()));

create policy "exports delete own" on storage.objects for delete to authenticated
  using (bucket_id = 'exports' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- ---------------------------------------------------------------------------
-- Creating a job
-- ---------------------------------------------------------------------------

-- The step a job is at, without its details.
create function public.export_job_current_step(p_job_id uuid)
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
    when exists (select 1 from public.export_job_files f where f.job_id = j.id and f.stored_at is null) then 'write_file'
    when j.zip_job_id is null then 'zip_create'
    else 'zip_build'
  end
  from public.export_jobs j
  where j.id = p_job_id;
$$;

create function public.export_job_summary(p_job_id uuid)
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
        from public.export_job_files f where f.job_id = j.id), '[]'::jsonb),
    'created_at', j.created_at,
    'completed_at', j.completed_at,
    'expires_at', j.expires_at)
  from public.export_jobs j
  where j.id = p_job_id;
$$;

-- Creates a job, its journal run, its sync plan and its account rules.
-- p_datev: { consultant_number, client_number, gl_account_length,
-- fiscal_year_start_month }. p_account_rules: an array of rules, first match
-- wins: { internal_account, external_account, vat_rate, region_scope,
-- country_codes, business_partner_vat_id_provided, external_tax_code,
-- eu_treatment, valid_from, valid_to }, all but the first two optional.
create function public.export_job_create(
  p_period_start   timestamptz,
  p_period_end     timestamptz,
  p_connection_ids uuid[],
  p_datev          jsonb,
  p_account_rules  jsonb,
  p_base_currency  text default 'EUR'
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_run_id uuid;
  v_run    public.journal_runs;
  v_job    public.export_jobs;
begin
  v_run_id := (public.journal_run_create(p_period_start, p_period_end, p_connection_ids, p_base_currency) ->> 'journal_run_id')::uuid;
  select r.* into v_run from public.journal_runs r where r.id = v_run_id;

  insert into public.export_jobs (
    journal_run_id, period_start, period_end, base_currency,
    datev_consultant_number, datev_client_number, gl_account_length, fiscal_year_start_month)
  values (
    v_run.id, v_run.period_start, v_run.period_end, v_run.base_currency,
    (p_datev ->> 'consultant_number')::integer, (p_datev ->> 'client_number')::integer,
    (p_datev ->> 'gl_account_length')::integer, (p_datev ->> 'fiscal_year_start_month')::integer)
  returning * into v_job;

  -- Stripe: the documents over the journal's whole window (12 months back,
  -- for the PRAP file), the money movements over the period, then Details.
  insert into public.export_job_syncs (job_id, position, connection_id, workflow, period_start, period_end, expires_at)
  select v_job.id, (c.position * 10 + w.ord - 1)::integer, c.connection_id, w.workflow,
         case when w.span = 'documents' then v_run.documents_start
              when w.span = 'period' then v_run.period_start end,
         case when w.span is not null then v_run.period_end end,
         v_job.expires_at
    from public.journal_run_connections c
    join (values
        ('stripe', 1, 'stripe_invoices', 'documents'),
        ('stripe', 2, 'stripe_voided_invoices', 'documents'),
        ('stripe', 3, 'stripe_credit_notes', 'documents'),
        ('stripe', 4, 'stripe_invoice_payments', 'period'),
        ('stripe', 5, 'stripe_balance_transactions', 'period'),
        ('stripe', 6, 'stripe_details', null)) as w(source, ord, workflow, span)
      on w.source = c.source
   where c.run_id = v_run.id;

  insert into public.export_job_account_rules (
    job_id, rule_index, internal_account, external_account, vat_rate, region_scope, country_codes,
    business_partner_vat_id_provided, external_tax_code, eu_treatment, valid_from, valid_to, expires_at)
  select v_job.id, (r.ord - 1)::integer,
         r.rule ->> 'internal_account', r.rule ->> 'external_account',
         (r.rule ->> 'vat_rate')::numeric, r.rule ->> 'region_scope',
         case when jsonb_typeof(r.rule -> 'country_codes') = 'array'
              then array(select upper(x) from jsonb_array_elements_text(r.rule -> 'country_codes') x) end,
         (r.rule ->> 'business_partner_vat_id_provided')::boolean,
         r.rule ->> 'external_tax_code', r.rule ->> 'eu_treatment',
         (r.rule ->> 'valid_from')::date, (r.rule ->> 'valid_to')::date,
         v_job.expires_at
    from jsonb_array_elements(coalesce(p_account_rules, '[]'::jsonb)) with ordinality as r(rule, ord);

  return public.export_job_summary(v_job.id);
end;
$$;

-- ---------------------------------------------------------------------------
-- Steps
-- ---------------------------------------------------------------------------

-- The next step of a job, with what the workflow needs to perform it. A job
-- whose ZIP is complete is completed here. Returns { step: 'done', ... } with
-- the summary once complete.
create function public.export_job_next_step(p_job_id uuid)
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
  elsif v_step = 'zip_create' then
    select v_out || jsonb_build_object(
             'zip_file_name', 'fetchtax-export-' || to_char(v_job.period_start at time zone 'UTC', 'YYYYMM')
                              || '-' || to_char((v_job.period_end at time zone 'UTC') - interval '1 day', 'YYYYMM') || '.zip',
             'files', jsonb_agg(jsonb_build_object('bucket', f.bucket, 'path', f.path, 'name', f.file_name) order by f.position))
      into v_out
      from public.export_job_files f
     where f.job_id = p_job_id;
  elsif v_step = 'zip_build' then
    v_out := v_out || jsonb_build_object('zip_job_id', v_job.zip_job_id);
  elsif v_step = 'done' then
    v_out := v_out || jsonb_build_object('summary', public.export_job_summary(p_job_id));
  end if;

  return v_out;
end;
$$;

create function public.export_job_check_step(p_job_id uuid, p_step text)
returns public.export_jobs
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job public.export_jobs;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'export job not found';
  end if;
  if public.export_job_current_step(p_job_id) is distinct from p_step then
    raise exception using errcode = 'FT149',
      message = format('export_job_step_invalid: the job is not at step %s', p_step);
  end if;
  return v_job;
end;
$$;

-- Records a sync workflow's result. done = false leaves it to be called again.
create function public.export_job_sync_done(p_job_id uuid, p_position integer, p_done boolean)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform public.export_job_check_step(p_job_id, 'sync');
  update public.export_job_syncs s set done = coalesce(p_done, false)
   where s.job_id = p_job_id and s.position = p_position;
  return jsonb_build_object('export_job_id', p_job_id, 'position', p_position, 'done', coalesce(p_done, false));
end;
$$;

-- Records that Journal - Add Exchange Rates succeeded.
create function public.export_job_rates_done(p_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform public.export_job_check_step(p_job_id, 'exchange_rates');
  update public.export_jobs j set rates_done = true where j.id = p_job_id;
  return jsonb_build_object('export_job_id', p_job_id, 'rates_done', true);
end;
$$;

-- Records the ZIP job ZIP - Create Job made for the job's files.
create function public.export_job_zip_created(p_job_id uuid, p_zip_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform public.export_job_check_step(p_job_id, 'zip_create');
  if not exists (select 1 from public.zip_jobs z where z.id = p_zip_job_id) then
    raise exception using errcode = 'FT105', message = 'ZIP job not found';
  end if;
  update public.export_jobs j set zip_job_id = p_zip_job_id where j.id = p_job_id;
  return jsonb_build_object('export_job_id', p_job_id, 'zip_job_id', p_zip_job_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- Account rules
-- ---------------------------------------------------------------------------

-- Maps the journal entries of one connection of the job's run to external
-- accounts. Each side takes the first rule (lowest rule_index) that matches
-- its internal account and every condition the rule sets:
--   vat_rate        the entry's VAT rate (never matches an entry without one)
--   region_scope    domestic (DE), eu_other, third_country or countries
--                   (country_codes), from the business partner's country on
--                   the entry's UTC day (never matches an entry without one)
--   business_partner_vat_id_provided  whether the entry has a VAT id
--   valid_from/valid_to  the entry's UTC day, from inclusive, to exclusive
--   eu_treatment oss     only matches a positive VAT rate
-- Both sides are mapped independently.
create function public.export_job_map_accounts(p_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job   public.export_jobs;
  v_conn  uuid;
  v_count integer;
begin
  v_job := public.export_job_check_step(p_job_id, 'map_accounts');
  select c.connection_id into v_conn
    from public.journal_run_connections c
   where c.run_id = v_job.journal_run_id and c.position = v_job.accounts_mapped;

  with sides as (
    select e.per_connection_sequence_number as seq, e.occurred_at, e.vat_rate,
           e.business_partner_country as country, e.business_partner_vat_id as vat_id,
           s.side, s.internal_account
      from public.journal_entries e
     cross join lateral (values ('debit', e.debit_account), ('credit', e.credit_account)) as s(side, internal_account)
     where e.run_id = v_job.journal_run_id and e.connection_id = v_conn
  ),
  matched as (
    select distinct on (s.seq, s.side)
           s.seq, s.side, r.external_account, r.external_tax_code, r.eu_treatment
      from sides s
      join public.export_job_account_rules r
        on r.job_id = p_job_id
       and r.internal_account = s.internal_account
       and (r.vat_rate is null or (s.vat_rate is not null and s.vat_rate = r.vat_rate))
       and (r.region_scope is null
            or (s.country is not null
                and case r.region_scope
                      when 'domestic' then s.country = 'DE'
                      when 'countries' then s.country = any (r.country_codes)
                      when 'eu_other' then s.country <> 'DE' and exists (
                        select 1 from public.eu_member_states m
                         where m.country_code = s.country
                           and m.valid_from <= (s.occurred_at at time zone 'UTC')::date
                           and (m.valid_to is null or (s.occurred_at at time zone 'UTC')::date < m.valid_to))
                      when 'third_country' then s.country <> 'DE' and not exists (
                        select 1 from public.eu_member_states m
                         where m.country_code = s.country
                           and m.valid_from <= (s.occurred_at at time zone 'UTC')::date
                           and (m.valid_to is null or (s.occurred_at at time zone 'UTC')::date < m.valid_to))
                    end))
       and (r.business_partner_vat_id_provided is null
            or r.business_partner_vat_id_provided = (s.vat_id is not null))
       and (r.valid_from is null or (s.occurred_at at time zone 'UTC')::date >= r.valid_from)
       and (r.valid_to is null or (s.occurred_at at time zone 'UTC')::date < r.valid_to)
       and (r.eu_treatment is distinct from 'oss' or coalesce(s.vat_rate, 0) > 0)
     order by s.seq, s.side, r.rule_index
  ),
  winners as (
    select m.seq,
           max(m.external_account)  filter (where m.side = 'debit')  as debit_account,
           max(m.external_account)  filter (where m.side = 'credit') as credit_account,
           max(m.external_tax_code) filter (where m.side = 'debit')  as debit_tax_code,
           max(m.external_tax_code) filter (where m.side = 'credit') as credit_tax_code,
           max(m.eu_treatment)      filter (where m.side = 'debit')  as debit_eu_treatment,
           max(m.eu_treatment)      filter (where m.side = 'credit') as credit_eu_treatment
      from matched m
     group by m.seq
  )
  update public.journal_entries e
     set debit_account_external   = w.debit_account,
         credit_account_external  = w.credit_account,
         debit_tax_code_external  = w.debit_tax_code,
         credit_tax_code_external = w.credit_tax_code,
         debit_eu_treatment       = w.debit_eu_treatment,
         credit_eu_treatment      = w.credit_eu_treatment
    from (select e2.per_connection_sequence_number as seq from public.journal_entries e2
           where e2.run_id = v_job.journal_run_id and e2.connection_id = v_conn) a
    left join winners w on w.seq = a.seq
   where e.run_id = v_job.journal_run_id and e.connection_id = v_conn
     and e.per_connection_sequence_number = a.seq;
  get diagnostics v_count = row_count;

  update public.export_jobs j set accounts_mapped = accounts_mapped + 1 where j.id = p_job_id;
  return jsonb_build_object('export_job_id', p_job_id, 'connection_id', v_conn, 'entries', v_count);
end;
$$;

-- ---------------------------------------------------------------------------
-- EXTF files
-- ---------------------------------------------------------------------------

-- The entries an export books: those of the period (the run also holds
-- earlier billing documents, for the PRAP file) with a non-zero amount.
create function public.export_job_entries(p_job_id uuid)
returns setof public.journal_entries
language sql
stable
security invoker
set search_path = ''
as $$
  select e.*
    from public.export_jobs j
    join public.journal_entries e on e.run_id = j.journal_run_id
   where j.id = p_job_id
     and e.occurred_at >= j.period_start and e.occurred_at < j.period_end
     and e.presentment_amount <> 0;
$$;

-- An amount in DATEV's format: absolute, two decimals, decimal comma.
create function public.extf_amount(p_minor bigint, p_currency text)
returns text
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select replace(to_char(round(abs(p_minor)::numeric / public.currency_minor_unit_scale(p_currency), 2),
                         'FM9999999990.00'), '.', ',');
$$;

-- A text field: quoted, control characters as spaces, at most p_max characters.
create function public.extf_text(p_value text, p_max integer)
returns text
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select '"' || replace(left(btrim(regexp_replace(coalesce(p_value, ''), '[[:cntrl:]]+', ' ', 'g')), p_max),
                        '"', '""') || '"';
$$;

-- Belegfeld 1: at most 36 characters of A-Z a-z 0-9 _ $ & % * + / -, umlauts
-- and accents folded, anything else as -.
create function public.extf_document_number(p_value text)
returns text
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select '"' || left(regexp_replace(
           translate(coalesce(p_value, ''),
                     'äöüÄÖÜßáàâéèêíìîóòôúùûñçÁÀÂÉÈÊÍÌÎÓÒÔÚÙÛÑÇ',
                     'aouAOUsaaaeeeiiiooouuuncAAAEEEIIIOOOUUUNC'),
           '[^A-Za-z0-9_$&%*+/-]', '-', 'g'), 36) || '"';
$$;

-- The column captions of a Buchungsstapel, format version 13 (125 fields).
create function public.extf_caption_line()
returns text
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select 'Umsatz (ohne Soll/Haben-Kz);Soll/Haben-Kennzeichen;WKZ Umsatz;Kurs;Basis-Umsatz;WKZ Basis-Umsatz;Konto;Gegenkonto (ohne BU-Schlüssel);BU-Schlüssel;Belegdatum;Belegfeld 1;Belegfeld 2;Skonto;Buchungstext;Postensperre;Diverse Adressnummer;Geschäftspartnerbank;Sachverhalt;Zinssperre;Beleglink;'
      || (select string_agg(format('Beleginfo - Art %s;Beleginfo - Inhalt %s', i, i), ';' order by i) from generate_series(1, 8) i) || ';'
      || 'KOST1 - Kostenstelle;KOST2 - Kostenstelle;Kost-Menge;EU-Land u. UStID (Bestimmung);EU-Steuersatz (Bestimmung);Abw. Versteuerungsart;Sachverhalt L+L;Funktionsergänzung L+L;BU 49 Hauptfunktionstyp;BU 49 Hauptfunktionsnummer;BU 49 Funktionsergänzung;'
      || (select string_agg(format('Zusatzinformation - Art %s;Zusatzinformation- Inhalt %s', i, i), ';' order by i) from generate_series(1, 20) i) || ';'
      || 'Stück;Gewicht;Zahlweise;Forderungsart;Veranlagungsjahr;Zugeordnete Fälligkeit;Skontotyp;Auftragsnummer;Buchungstyp;USt-Schlüssel (Anzahlungen);EU-Land (Anzahlungen);Sachverhalt L+L (Anzahlungen);EU-Steuersatz (Anzahlungen);Erlöskonto (Anzahlungen);Herkunft-Kz;Buchungs GUID;KOST-Datum;SEPA-Mandatsreferenz;Skontosperre;Gesellschaftername;Beteiligtennummer;Identifikationsnummer;Zeichnernummer;Postensperre bis;Bezeichnung SoBil-Sachverhalt;Kennzeichen SoBil-Buchung;Festschreibung;Leistungsdatum;Datum Zuord. Steuerperiode;Fälligkeit;Generalumkehr (GU);Steuersatz;Land;Abrechnungsreferenz;BVV-Position;EU-Land u. UStID (Ursprung);EU-Steuersatz (Ursprung);Abw. Skontokonto';
$$;

-- Checks every exportable entry and plans the files: one EXTF file per month
-- with entries, then the README. Fails with the first defect found, before
-- any file is written: a booking file that leaves entries out is worse than
-- none.
create function public.export_job_plan_files(p_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job public.export_jobs;
  v_max integer;
  v_bad integer;
  v_txt text;
begin
  v_job := public.export_job_check_step(p_job_id, 'plan_files');
  v_max := v_job.gl_account_length + 1;

  create temp table if not exists export_plan_entries on commit drop as
    select * from public.journal_entries limit 0;
  truncate pg_temp.export_plan_entries;
  insert into pg_temp.export_plan_entries select * from public.export_job_entries(p_job_id);

  select count(*) into v_bad from pg_temp.export_plan_entries
   where debit_account_external is null or credit_account_external is null;
  if v_bad > 0 then
    raise exception using errcode = 'FT140',
      message = format('export_entries_unmapped: %s entries have a side no account rule matches', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where (e.debit_tax_code_external is not null and e.credit_tax_code_external is not null
          and e.debit_tax_code_external <> e.credit_tax_code_external)
      or coalesce(e.debit_tax_code_external, e.credit_tax_code_external) ~ '^0*49$'
      or coalesce(e.debit_tax_code_external, e.credit_tax_code_external) !~ '^\d{1,4}$';
  if v_bad > 0 then
    raise exception using errcode = 'FT141',
      message = format('export_tax_code_unusable: %s entries have no usable tax code (BU-Schlüssel)', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where e.debit_eu_treatment is not null and e.credit_eu_treatment is not null
     and e.debit_eu_treatment <> e.credit_eu_treatment;
  if v_bad > 0 then
    raise exception using errcode = 'FT142',
      message = format('export_eu_treatment_conflict: %s entries have different EU treatments on their sides', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where length(e.debit_account_external) > v_max or length(e.credit_account_external) > v_max
      or e.debit_account_external !~ '^\d+$' or e.debit_account_external ~ '^0+$'
      or e.credit_account_external !~ '^\d+$' or e.credit_account_external ~ '^0+$'
      or e.debit_account_external = e.credit_account_external;
  if v_bad > 0 then
    raise exception using errcode = 'FT143',
      message = format('export_account_pair_unusable: %s entries have an account DATEV cannot book', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where e.presentment_currency <> v_job.base_currency
     and (e.exchange_rate is null or e.exchange_rate = 0 or e.base_currency_amount is null
          or 1 / e.exchange_rate >= 10000);
  if v_bad > 0 then
    raise exception using errcode = 'FT144',
      message = format('export_exchange_rate_unusable: %s foreign currency entries have no rate DATEV can hold', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where coalesce(e.debit_eu_treatment, e.credit_eu_treatment) is not null
     and ((e.vat_rate is not null and (e.vat_rate >= 100 or e.vat_rate <> round(e.vat_rate, 2)))
          or (coalesce(e.debit_eu_treatment, e.credit_eu_treatment) = 'oss' and coalesce(e.vat_rate, 0) <= 0));
  if v_bad > 0 then
    raise exception using errcode = 'FT145',
      message = format('export_tax_rate_unrepresentable: %s entries have an EU treatment with a rate DATEV cannot hold', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where coalesce(e.debit_eu_treatment, e.credit_eu_treatment) = 'oss' and e.business_partner_country is null;
  if v_bad > 0 then
    raise exception using errcode = 'FT146',
      message = format('export_oss_country_missing: %s OSS entries have no destination country', v_bad);
  end if;

  select max(n) into v_bad from (
    select count(*) n from pg_temp.export_plan_entries e group by to_char(e.occurred_at at time zone 'UTC', 'YYYYMM')) m;
  if v_bad > 50000 then
    raise exception using errcode = 'FT147',
      message = format('export_month_entry_limit: a month has %s entries, at most 50,000 fit one file', v_bad);
  end if;

  insert into public.export_job_files (job_id, file_name, position, kind, period, entry_count, path, expires_at)
  select p_job_id, m.file_name, (row_number() over (order by m.period))::integer, 'extf', m.period, m.n,
         v_job.owner_id || '/' || p_job_id || '/' || m.file_name, v_job.expires_at
    from (select to_char(e.occurred_at at time zone 'UTC', 'YYYYMM') as period,
                 'EXTF_Buchungsstapel_' || to_char(e.occurred_at at time zone 'UTC', 'YYYYMM') || '.csv' as file_name,
                 count(*)::integer as n
            from pg_temp.export_plan_entries e
           group by 1, 2) m;

  insert into public.export_job_files (job_id, file_name, position, kind, path, expires_at)
  values (p_job_id, 'README.txt', 0, 'readme', v_job.owner_id || '/' || p_job_id || '/README.txt', v_job.expires_at);

  update public.export_jobs j set files_planned = true where j.id = p_job_id;
  drop table pg_temp.export_plan_entries;
  return public.export_job_summary(p_job_id);
end;
$$;

-- The text of one month's Buchungsstapel.
create function public.extf_file_text(p_job_id uuid, p_period text)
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
          /* 20 Beleglink           */ '""'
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

-- The README of the archive.
create function public.export_readme_text(p_job_id uuid)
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
    'Import: DATEV Rechnungswesen, Bestand > Importieren > Stapelverarbeitung (ASCII-Daten).',
    'Die Buchungen sind nicht festgeschrieben (Festschreibung 0) und vor der Übernahme zu prüfen.',
    'The postings are not locked (Festschreibung 0); review them before taking them over.',
    '')
  from public.export_jobs j
  where j.id = p_job_id;
$$;

-- Renders the job's next unstored file and records its size and checksum.
-- Returns { file_name, bucket, path, content_type, text }; the workflow
-- uploads text as UTF-8 and then calls export_job_file_stored.
create function public.export_job_render_file(p_job_id uuid, p_file_name text)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_file  public.export_job_files;
  v_text  text;
  v_bytes bytea;
begin
  perform public.export_job_check_step(p_job_id, 'write_file');
  select * into v_file from public.export_job_files f
   where f.job_id = p_job_id and f.file_name = p_file_name and f.stored_at is null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: no such file to write';
  end if;

  -- UTF-8 with a byte order mark: DATEV reads files without one as
  -- Windows-1252.
  v_text := case v_file.kind
              when 'extf' then E'\uFEFF' || public.extf_file_text(p_job_id, v_file.period)
              else E'\uFEFF' || public.export_readme_text(p_job_id) end;
  v_bytes := convert_to(v_text, 'UTF8');

  update public.export_job_files f
     set byte_size = octet_length(v_bytes), sha256 = encode(sha256(v_bytes), 'hex'), rendered_at = now()
   where f.job_id = p_job_id and f.file_name = p_file_name;

  return jsonb_build_object(
    'file_name', v_file.file_name, 'bucket', v_file.bucket, 'path', v_file.path,
    'content_type', case v_file.kind when 'extf' then 'text/csv' else 'text/plain' end,
    'text', v_text);
end;
$$;

-- Records a file as stored once Storage holds it with the rendered size.
create function public.export_job_file_stored(p_job_id uuid, p_file_name text)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_file public.export_job_files;
  v_size bigint;
begin
  perform public.export_job_check_step(p_job_id, 'write_file');
  select * into v_file from public.export_job_files f
   where f.job_id = p_job_id and f.file_name = p_file_name and f.rendered_at is not null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: the file was not rendered';
  end if;
  select (o.metadata ->> 'size')::bigint into v_size
    from storage.objects o where o.bucket_id = v_file.bucket and o.name = v_file.path;
  if v_size is distinct from v_file.byte_size then
    raise exception using errcode = 'FT148',
      message = format('export_file_not_stored: %s holds %s bytes, %s were rendered', v_file.path, v_size, v_file.byte_size);
  end if;
  update public.export_job_files f set stored_at = now()
   where f.job_id = p_job_id and f.file_name = p_file_name;
  return jsonb_build_object('export_job_id', p_job_id, 'file_name', p_file_name, 'byte_size', v_size);
end;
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
     where f.expires_at <= now();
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

create or replace function public.data_all_files()
returns table (bucket text, path text)
language sql
security invoker
set search_path = ''
as $$
  select o.bucket_id, o.name
    from storage.objects o
   where o.bucket_id in ('zip-archives', 'stripe-invoice-pdfs', 'exports')
     and (storage.foldername(o.name))[1] = (select auth.uid())::text;
$$;

create or replace function public.data_delete_all()
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.export_jobs j where j.owner_id = (select auth.uid());
  delete from public.zip_job_members m where m.owner_id = (select auth.uid());
  delete from public.zip_jobs j where j.owner_id = (select auth.uid());
  get diagnostics v_count = row_count;
  delete from public.journal_runs r where r.owner_id = (select auth.uid());
  delete from public.exchange_rates x where x.owner_id = (select auth.uid());
  delete from public.sync_coverage s where s.owner_id = (select auth.uid());
  delete from public.connections c where c.owner_id = (select auth.uid());
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------

revoke execute on function
  public.export_jobs_limit(),
  public.export_job_summary(uuid),
  public.export_job_create(timestamptz, timestamptz, uuid[], jsonb, jsonb, text),
  public.export_job_current_step(uuid),
  public.export_job_next_step(uuid),
  public.export_job_check_step(uuid, text),
  public.export_job_sync_done(uuid, integer, boolean),
  public.export_job_rates_done(uuid),
  public.export_job_zip_created(uuid, uuid),
  public.export_job_map_accounts(uuid),
  public.export_job_entries(uuid),
  public.extf_amount(bigint, text),
  public.extf_text(text, integer),
  public.extf_document_number(text),
  public.extf_caption_line(),
  public.export_job_plan_files(uuid),
  public.extf_file_text(uuid, text),
  public.export_readme_text(uuid),
  public.export_job_render_file(uuid, text),
  public.export_job_file_stored(uuid, text)
from public, anon;

grant execute on function
  public.export_job_summary(uuid),
  public.export_job_create(timestamptz, timestamptz, uuid[], jsonb, jsonb, text),
  public.export_job_current_step(uuid),
  public.export_job_next_step(uuid),
  public.export_job_check_step(uuid, text),
  public.export_job_sync_done(uuid, integer, boolean),
  public.export_job_rates_done(uuid),
  public.export_job_zip_created(uuid, uuid),
  public.export_job_map_accounts(uuid),
  public.export_job_entries(uuid),
  public.extf_amount(bigint, text),
  public.extf_text(text, integer),
  public.extf_document_number(text),
  public.extf_caption_line(),
  public.export_job_plan_files(uuid),
  public.extf_file_text(uuid, text),
  public.export_readme_text(uuid),
  public.export_job_render_file(uuid, text),
  public.export_job_file_stored(uuid, text)
to authenticated;
