-- Request log (docs/request-log.md): what the integration asked the engine and
-- what the engine asked each data source, so a sync or export can be traced
-- afterwards with SQL, on any Supabase (ground rules 2.1), by the user it
-- belongs to.
--
--   engine_calls     one row per call of an entry-point function: the
--                    function, its inputs, how it ended (HTTP status, error
--                    code and message) and the scalar fields of its result
--                    (such as an export job's status and step). Written when
--                    the call starts and completed when it ends, so a call
--                    that was cut off stays without finished_at.
--   source_requests  one row per request (and per attempt) to a data source
--                    or a pre-signed link of one: what was asked, the answer's
--                    status, the number of records, the data source's error
--                    code and message, and whether it was retried.
--
-- Neither holds a credential or the content of a user's data (ground rules
-- 2.11): inputs, request paths, query parameters and GraphQL variables carry
-- ids, dates and cursors; a pre-signed link is recorded only by its origin.
--
-- Categories (ground rules 4):
--   engine_calls     expiring, 7 days
--   source_requests  expiring, 7 days
--
-- Limits (ground rules 4.5-4.7):
--   engine_calls_per_user_limit     FT168  100,000 unexpired calls per user
--   source_requests_per_user_limit  FT169  200,000 unexpired requests per user
--   engine_calls_inputs_size_limit, engine_calls_result_size_limit,
--   source_requests_request_size_limit, *_error_message_length

-- ---------------------------------------------------------------------------
-- engine_calls
-- ---------------------------------------------------------------------------

create table public.engine_calls (
  id            uuid primary key,
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  function_name text not null,
  inputs        jsonb not null default '{}'::jsonb,
  started_at    timestamptz not null default now(),
  finished_at   timestamptz,
  duration_ms   integer,
  http_status   integer,
  error_code    text,
  error_message text,
  result        jsonb,
  expires_at    timestamptz not null default now() + interval '7 days',

  constraint engine_calls_id_owner_unique unique (id, owner_id),
  constraint engine_calls_function_name_valid check (function_name ~ '^[a-z][a-z0-9-]{0,62}$'),
  constraint engine_calls_inputs_size_limit check (octet_length(inputs::text) <= 16384),
  constraint engine_calls_result_size_limit check (result is null or octet_length(result::text) <= 16384),
  constraint engine_calls_error_message_length check (error_message is null or length(error_message) <= 2000),
  constraint engine_calls_finished_valid check ((finished_at is null) = (http_status is null))
);

comment on table public.engine_calls is
  'category: expiring. One call of an entry-point edge function by the integration: inputs, outcome and the '
  'scalar fields of the result. Inserted when the call starts, completed when it ends. expires_at is 7 days '
  'after the call.';

create index engine_calls_owner_expires_idx on public.engine_calls (owner_id, expires_at);
create index engine_calls_owner_started_idx on public.engine_calls (owner_id, started_at);

-- At most 100,000 unexpired calls per user, checked once per statement.
create function public.engine_calls_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.owner_id from new_rows n) o
     where (select count(*) from public.engine_calls c
             where c.owner_id = o.owner_id and c.expires_at > now()) > 100000
  ) then
    raise exception using errcode = 'FT168',
      message = 'engine_calls_per_user_limit: a user has at most 100,000 unexpired engine calls; call data-purge-expired';
  end if;
  return null;
end;
$$;

create trigger engine_calls_limit
  after insert on public.engine_calls
  referencing new table as new_rows
  for each statement execute function public.engine_calls_limit();

-- ---------------------------------------------------------------------------
-- source_requests
-- ---------------------------------------------------------------------------

create table public.source_requests (
  id            bigint generated always as identity primary key,
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  call_id       uuid not null,
  connection_id uuid not null,
  source        text not null,
  requested_at  timestamptz not null,
  duration_ms   integer not null,
  attempt       integer not null,
  method        text not null,
  path          text not null,
  query         jsonb,
  body          jsonb,
  status        integer,
  outcome       text not null,
  records       integer,
  bytes         bigint,
  error_code    text,
  error_message text,
  expires_at    timestamptz not null default now() + interval '7 days',

  constraint source_requests_call_fk foreign key (call_id, owner_id)
    references public.engine_calls (id, owner_id) on delete cascade,
  constraint source_requests_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint source_requests_outcome_valid check (outcome in ('ok', 'expected', 'retry', 'failed')),
  constraint source_requests_attempt_valid check (attempt between 1 and 100),
  constraint source_requests_request_size_limit check (
    octet_length(coalesce(query::text, '') || coalesce(body::text, '') || path) <= 32768),
  constraint source_requests_error_message_length check (error_message is null or length(error_message) <= 2000)
);

comment on table public.source_requests is
  'category: expiring. One request (one attempt) to a data source or to a pre-signed link of one, made by an '
  'engine call: what was asked, the status, the number of records, the data source''s error, and whether it '
  'was retried. expires_at is 7 days after the request.';

create index source_requests_owner_expires_idx on public.source_requests (owner_id, expires_at);
create index source_requests_call_idx on public.source_requests (call_id);
create index source_requests_connection_idx on public.source_requests (connection_id, requested_at);

-- At most 200,000 unexpired requests per user, checked once per statement (a
-- call writes its requests in batches).
create function public.source_requests_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.owner_id from new_rows n) o
     where (select count(*) from public.source_requests r
             where r.owner_id = o.owner_id and r.expires_at > now()) > 200000
  ) then
    raise exception using errcode = 'FT169',
      message = 'source_requests_per_user_limit: a user has at most 200,000 unexpired data source requests; call data-purge-expired';
  end if;
  return null;
end;
$$;

create trigger source_requests_limit
  after insert on public.source_requests
  referencing new table as new_rows
  for each statement execute function public.source_requests_limit();

-- ---------------------------------------------------------------------------
-- Row level security (ground rules 3.6, 3.7, 4.1)
-- ---------------------------------------------------------------------------

alter table public.engine_calls enable row level security;
alter table public.source_requests enable row level security;

create policy engine_calls_select on public.engine_calls
  for select to authenticated
  using (owner_id = (select auth.uid()) and (expires_at > now() or (select public.include_expired())));

create policy engine_calls_insert on public.engine_calls
  for insert to authenticated
  with check (owner_id = (select auth.uid()));

create policy engine_calls_update on public.engine_calls
  for update to authenticated
  using (owner_id = (select auth.uid()) and expires_at > now())
  with check (owner_id = (select auth.uid()));

create policy engine_calls_delete on public.engine_calls
  for delete to authenticated
  using (owner_id = (select auth.uid()));

create policy source_requests_select on public.source_requests
  for select to authenticated
  using (owner_id = (select auth.uid()) and (expires_at > now() or (select public.include_expired())));

create policy source_requests_insert on public.source_requests
  for insert to authenticated
  with check (owner_id = (select auth.uid()));

create policy source_requests_delete on public.source_requests
  for delete to authenticated
  using (owner_id = (select auth.uid()));

-- service_role keeps its privileges, as on every table but connections: the
-- adapters' disconnect route deletes a connection's rows with the secret key.
revoke all on public.engine_calls, public.source_requests from anon, authenticated;
grant select, insert, update, delete on public.engine_calls to authenticated;
grant select, insert, delete on public.source_requests to authenticated;
-- Inserting into an identity column needs no privilege on its sequence, so
-- the default privileges on it are revoked too (ground rules 3.5).
revoke all on sequence public.source_requests_id_seq from anon, authenticated;

-- ---------------------------------------------------------------------------
-- Clean-up (ground rules 5)
-- ---------------------------------------------------------------------------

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
  delete from public.source_requests r where r.expires_at <= now();
  delete from public.engine_calls c where c.expires_at <= now();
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

-- The request log can be large, so Data - Delete All removes it in batches
-- with the raw data-source rows, before data_delete_all.
create or replace function public.data_delete_raw(p_limit integer default 20000)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_left  integer := least(greatest(coalesce(p_limit, 20000), 1), 50000);
  v_count integer;
  v_total integer := 0;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.source_requests t
   where t.ctid in (select p.ctid from public.source_requests p where p.owner_id = (select auth.uid()) limit v_left);
  get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  delete from public.engine_calls t
   where t.ctid in (select p.ctid from public.engine_calls p where p.owner_id = (select auth.uid()) limit v_left);
  get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  delete from public.journal_entries t
   where t.ctid in (select p.ctid from public.journal_entries p where p.owner_id = (select auth.uid()) limit v_left);
  get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  if v_left > 0 then
    delete from public.billing_lines t
     where t.ctid in (select p.ctid from public.billing_lines p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.billing_documents t
     where t.ctid in (select p.ctid from public.billing_documents p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.balance_transactions t
     where t.ctid in (select p.ctid from public.balance_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_sale_taxes t
     where t.ctid in (select p.ctid from public.shopify_sale_taxes p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_sales t
     where t.ctid in (select p.ctid from public.shopify_sales p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_agreements t
     where t.ctid in (select p.ctid from public.shopify_agreements p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_orders t
     where t.ctid in (select p.ctid from public.shopify_orders p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_order_transactions t
     where t.ctid in (select p.ctid from public.shopify_order_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_balance_transactions t
     where t.ctid in (select p.ctid from public.shopify_balance_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_bulk_operations t
     where t.ctid in (select p.ctid from public.shopify_bulk_operations p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.paypal_transactions t
     where t.ctid in (select p.ctid from public.paypal_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_balance_transactions t
     where t.ctid in (select p.ctid from public.stripe_balance_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_invoice_payments t
     where t.ctid in (select p.ctid from public.stripe_invoice_payments p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_credit_notes t
     where t.ctid in (select p.ctid from public.stripe_credit_notes p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_invoices t
     where t.ctid in (select p.ctid from public.stripe_invoices p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_tax_rates t
     where t.ctid in (select p.ctid from public.stripe_tax_rates p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count;
  end if;
  return v_total;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------

revoke execute on function
  public.engine_calls_limit(),
  public.source_requests_limit()
from public, anon;
