-- Stripe sync: the raw tables of the Stripe adapter (docs/adapters/stripe.md).
--
-- stripe_invoices, stripe_credit_notes, stripe_invoice_payments,
-- stripe_balance_transactions, stripe_tax_rates
--                      Stripe objects of a connection, verbatim in `data`,
--                      written by the Stripe Sync workflows with the user's
--                      token. Invoices and credit notes keep their complete
--                      line items (Stripe lists only the first ten).
-- stripe-invoice-pdfs  bucket with the archived invoice PDFs, under
--                      <owner_id>/<connection_id>/<invoice id>.pdf, each named
--                      by stripe_invoices.pdf_path.
--
-- Data categories (ground rules 4): all persistent, the bucket too.
--
-- Limits (ground rules 4.5-4.7), each with its own name:
--   <table>_data_size_limit        one object: invoices and credit notes 1 MiB,
--                                  balance transactions 128 KiB, others 64 KiB
--   <table>_per_connection_limit   at most 1,000,000 objects per table and
--                                  connection: FT120 invoices, FT121 credit
--                                  notes, FT122 invoice payments, FT123 balance
--                                  transactions, FT124 tax rates
--   stripe-invoice-pdfs            10 MiB per PDF (bucket file size limit)

-- The tax rate ids an invoice or credit note refers to.
create function public.stripe_tax_rate_ids(p_data jsonb)
returns text[]
language sql
immutable
parallel safe
set search_path = ''
as $$
  select coalesce(array(
    select distinct e -> 'tax_rate_details' ->> 'tax_rate'
      from jsonb_array_elements(
             case when jsonb_typeof(p_data -> 'total_taxes') = 'array'
                  then p_data -> 'total_taxes' else '[]'::jsonb end) e
     where e -> 'tax_rate_details' ->> 'tax_rate' is not null
     order by 1
  ), '{}'::text[]);
$$;

-- ---------------------------------------------------------------------------
-- stripe_invoices
-- ---------------------------------------------------------------------------

create table public.stripe_invoices (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  stripe_id        text generated always as (data ->> 'id') stored,
  created          timestamptz generated always as (to_timestamp((data ->> 'created')::double precision)) stored,
  status           text generated always as (data ->> 'status') stored,
  tax_rate_ids     text[] generated always as (public.stripe_tax_rate_ids(data)) stored,
  lines_has_more   boolean generated always as (coalesce((data -> 'lines' ->> 'has_more')::boolean, false)) stored,
  pdf_path         text,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, stripe_id),
  constraint stripe_invoices_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint stripe_invoices_data_size_limit check (octet_length(data::text) <= 1048576)
);

comment on table public.stripe_invoices is
  'category: persistent. Stripe invoices, verbatim in data, with their complete line items. pdf_path names the archived PDF in the stripe-invoice-pdfs bucket.';

create index stripe_invoices_owner_idx on public.stripe_invoices (owner_id);

create function public.stripe_invoices_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.stripe_invoices t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT120',
      message = 'stripe_invoices_per_connection_limit: a connection has at most 1,000,000 rows in stripe_invoices';
  end if;
  return null;
end;
$$;

create trigger stripe_invoices_limit
  after insert on public.stripe_invoices
  referencing new table as new_rows
  for each statement execute function public.stripe_invoices_limit();

alter table public.stripe_invoices enable row level security;

create policy stripe_invoices_select on public.stripe_invoices
  for select to authenticated using (owner_id = (select auth.uid()));
create policy stripe_invoices_insert on public.stripe_invoices
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy stripe_invoices_update on public.stripe_invoices
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy stripe_invoices_delete on public.stripe_invoices
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.stripe_invoices from anon, authenticated;
grant select, insert, update, delete on public.stripe_invoices to authenticated;
revoke execute on function public.stripe_invoices_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- stripe_credit_notes
-- ---------------------------------------------------------------------------

create table public.stripe_credit_notes (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  stripe_id        text generated always as (data ->> 'id') stored,
  created          timestamptz generated always as (to_timestamp((data ->> 'created')::double precision)) stored,
  invoice_id       text generated always as (data ->> 'invoice') stored,
  tax_rate_ids     text[] generated always as (public.stripe_tax_rate_ids(data)) stored,
  lines_has_more   boolean generated always as (coalesce((data -> 'lines' ->> 'has_more')::boolean, false)) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, stripe_id),
  constraint stripe_credit_notes_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint stripe_credit_notes_data_size_limit check (octet_length(data::text) <= 1048576)
);

comment on table public.stripe_credit_notes is
  'category: persistent. Stripe credit notes, verbatim in data, with their complete line items.';

create index stripe_credit_notes_owner_idx on public.stripe_credit_notes (owner_id);

create function public.stripe_credit_notes_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.stripe_credit_notes t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT121',
      message = 'stripe_credit_notes_per_connection_limit: a connection has at most 1,000,000 rows in stripe_credit_notes';
  end if;
  return null;
end;
$$;

create trigger stripe_credit_notes_limit
  after insert on public.stripe_credit_notes
  referencing new table as new_rows
  for each statement execute function public.stripe_credit_notes_limit();

alter table public.stripe_credit_notes enable row level security;

create policy stripe_credit_notes_select on public.stripe_credit_notes
  for select to authenticated using (owner_id = (select auth.uid()));
create policy stripe_credit_notes_insert on public.stripe_credit_notes
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy stripe_credit_notes_update on public.stripe_credit_notes
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy stripe_credit_notes_delete on public.stripe_credit_notes
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.stripe_credit_notes from anon, authenticated;
grant select, insert, update, delete on public.stripe_credit_notes to authenticated;
revoke execute on function public.stripe_credit_notes_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- stripe_invoice_payments
-- ---------------------------------------------------------------------------

create table public.stripe_invoice_payments (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  stripe_id        text generated always as (data ->> 'id') stored,
  created          timestamptz generated always as (to_timestamp((data ->> 'created')::double precision)) stored,
  invoice_id       text generated always as (data ->> 'invoice') stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, stripe_id),
  constraint stripe_invoice_payments_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint stripe_invoice_payments_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.stripe_invoice_payments is
  'category: persistent. Stripe invoice payments, verbatim in data.';

create index stripe_invoice_payments_owner_idx on public.stripe_invoice_payments (owner_id);

create function public.stripe_invoice_payments_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.stripe_invoice_payments t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT122',
      message = 'stripe_invoice_payments_per_connection_limit: a connection has at most 1,000,000 rows in stripe_invoice_payments';
  end if;
  return null;
end;
$$;

create trigger stripe_invoice_payments_limit
  after insert on public.stripe_invoice_payments
  referencing new table as new_rows
  for each statement execute function public.stripe_invoice_payments_limit();

alter table public.stripe_invoice_payments enable row level security;

create policy stripe_invoice_payments_select on public.stripe_invoice_payments
  for select to authenticated using (owner_id = (select auth.uid()));
create policy stripe_invoice_payments_insert on public.stripe_invoice_payments
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy stripe_invoice_payments_update on public.stripe_invoice_payments
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy stripe_invoice_payments_delete on public.stripe_invoice_payments
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.stripe_invoice_payments from anon, authenticated;
grant select, insert, update, delete on public.stripe_invoice_payments to authenticated;
revoke execute on function public.stripe_invoice_payments_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- stripe_balance_transactions
-- ---------------------------------------------------------------------------

create table public.stripe_balance_transactions (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  stripe_id        text generated always as (data ->> 'id') stored,
  created          timestamptz generated always as (to_timestamp((data ->> 'created')::double precision)) stored,
  type             text generated always as (data ->> 'type') stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, stripe_id),
  constraint stripe_balance_transactions_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint stripe_balance_transactions_data_size_limit check (octet_length(data::text) <= 131072)
);

comment on table public.stripe_balance_transactions is
  'category: persistent. Stripe balance transactions with their source object expanded, verbatim in data.';

create index stripe_balance_transactions_owner_idx on public.stripe_balance_transactions (owner_id);

create function public.stripe_balance_transactions_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.stripe_balance_transactions t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT123',
      message = 'stripe_balance_transactions_per_connection_limit: a connection has at most 1,000,000 rows in stripe_balance_transactions';
  end if;
  return null;
end;
$$;

create trigger stripe_balance_transactions_limit
  after insert on public.stripe_balance_transactions
  referencing new table as new_rows
  for each statement execute function public.stripe_balance_transactions_limit();

alter table public.stripe_balance_transactions enable row level security;

create policy stripe_balance_transactions_select on public.stripe_balance_transactions
  for select to authenticated using (owner_id = (select auth.uid()));
create policy stripe_balance_transactions_insert on public.stripe_balance_transactions
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy stripe_balance_transactions_update on public.stripe_balance_transactions
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy stripe_balance_transactions_delete on public.stripe_balance_transactions
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.stripe_balance_transactions from anon, authenticated;
grant select, insert, update, delete on public.stripe_balance_transactions to authenticated;
revoke execute on function public.stripe_balance_transactions_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- stripe_tax_rates
-- ---------------------------------------------------------------------------

create table public.stripe_tax_rates (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  stripe_id        text generated always as (data ->> 'id') stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, stripe_id),
  constraint stripe_tax_rates_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint stripe_tax_rates_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.stripe_tax_rates is
  'category: persistent. Stripe tax rates referenced by stored invoices and credit notes, verbatim in data.';

create index stripe_tax_rates_owner_idx on public.stripe_tax_rates (owner_id);

create function public.stripe_tax_rates_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.stripe_tax_rates t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT124',
      message = 'stripe_tax_rates_per_connection_limit: a connection has at most 1,000,000 rows in stripe_tax_rates';
  end if;
  return null;
end;
$$;

create trigger stripe_tax_rates_limit
  after insert on public.stripe_tax_rates
  referencing new table as new_rows
  for each statement execute function public.stripe_tax_rates_limit();

alter table public.stripe_tax_rates enable row level security;

create policy stripe_tax_rates_select on public.stripe_tax_rates
  for select to authenticated using (owner_id = (select auth.uid()));
create policy stripe_tax_rates_insert on public.stripe_tax_rates
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy stripe_tax_rates_update on public.stripe_tax_rates
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy stripe_tax_rates_delete on public.stripe_tax_rates
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.stripe_tax_rates from anon, authenticated;
grant select, insert, update, delete on public.stripe_tax_rates to authenticated;
revoke execute on function public.stripe_tax_rates_limit() from public, anon;

create index stripe_invoices_created_idx on public.stripe_invoices (connection_id, created);
create index stripe_invoice_payments_invoice_idx on public.stripe_invoice_payments (connection_id, invoice_id);

-- ---------------------------------------------------------------------------
-- stripe-invoice-pdfs
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('stripe-invoice-pdfs', 'stripe-invoice-pdfs', false, 10485760, array['application/pdf'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- Readable, writable and deletable under <owner_id>/<connection_id>/ of the
-- user's own Stripe connections.
create policy "stripe-invoice-pdfs select own" on storage.objects
  for select to authenticated
  using (bucket_id = 'stripe-invoice-pdfs' and (storage.foldername(name))[1] = (select auth.uid())::text);

create policy "stripe-invoice-pdfs insert own" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'stripe-invoice-pdfs'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.connections c
                 where c.id::text = (storage.foldername(name))[2] and c.source = 'stripe')
  );

create policy "stripe-invoice-pdfs update own" on storage.objects
  for update to authenticated
  using (bucket_id = 'stripe-invoice-pdfs' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (
    bucket_id = 'stripe-invoice-pdfs'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.connections c
                 where c.id::text = (storage.foldername(name))[2] and c.source = 'stripe')
  );

create policy "stripe-invoice-pdfs delete own" on storage.objects
  for delete to authenticated
  using (bucket_id = 'stripe-invoice-pdfs' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- ---------------------------------------------------------------------------
-- Functions the Stripe Sync workflows call
-- ---------------------------------------------------------------------------

-- The next pieces of detail work for a connection, after its lists are
-- stored, at most p_limit, in this order (objects first, because a fetched
-- invoice can bring lines and a PDF):
--   object  a referenced object that isn't stored yet: a tax rate of an
--           invoice or credit note, or the invoice of an invoice payment.
--           Fetch `path` and upsert the object into `target_table`.
--   lines   an invoice or credit note whose line items are cut off. Fetch
--           `path` (100 lines after `starting_after`) and pass them to
--           stripe_append_lines.
--   pdf     an invoice whose PDF isn't archived. Download `url` and store it
--           at `storage_path`, then set pdf_path.
create function public.stripe_sync_next_work(p_connection_id uuid, p_limit integer default 10)
returns table (kind text, stripe_id text, path text, target_table text, starting_after text, url text, storage_path text)
language sql
stable
security invoker
set search_path = ''
as $$
select w.* from (
  (
    select 'object', r.id, '/v1/tax_rates/' || r.id, 'stripe_tax_rates', null::text, null::text, null::text
      from (select distinct unnest(i.tax_rate_ids) id from public.stripe_invoices i where i.connection_id = p_connection_id
            union
            select distinct unnest(c.tax_rate_ids) from public.stripe_credit_notes c where c.connection_id = p_connection_id) r
     where not exists (select 1 from public.stripe_tax_rates t where t.connection_id = p_connection_id and t.stripe_id = r.id)
    union all
    select distinct 'object', p.invoice_id, '/v1/invoices/' || p.invoice_id, 'stripe_invoices', null, null, null
      from public.stripe_invoice_payments p
     where p.connection_id = p_connection_id
       and p.invoice_id is not null
       and not exists (select 1 from public.stripe_invoices i where i.connection_id = p_connection_id and i.stripe_id = p.invoice_id)
    limit greatest(coalesce(p_limit, 10), 1)
  )
  union all
  (
    select 'lines', x.stripe_id, x.path, x.tbl, x.data -> 'lines' -> 'data' -> -1 ->> 'id', null, null
      from (select i.stripe_id, '/v1/invoices/' || i.stripe_id || '/lines' path, 'stripe_invoices' tbl, i.data
              from public.stripe_invoices i where i.connection_id = p_connection_id and i.lines_has_more
            union all
            select c.stripe_id, '/v1/credit_notes/' || c.stripe_id || '/lines', 'stripe_credit_notes', c.data
              from public.stripe_credit_notes c where c.connection_id = p_connection_id and c.lines_has_more) x
    limit greatest(coalesce(p_limit, 10), 1)
  )
  union all
  (
    select 'pdf', i.stripe_id, null, 'stripe_invoices', null, i.data ->> 'invoice_pdf',
           i.owner_id || '/' || i.connection_id || '/' || i.stripe_id || '.pdf'
      from public.stripe_invoices i
     where i.connection_id = p_connection_id
       and i.pdf_path is null
       and coalesce(i.data ->> 'invoice_pdf', '') <> ''
       and not i.lines_has_more
    limit greatest(coalesce(p_limit, 10), 1)
  )
) w (kind, stripe_id, path, target_table, starting_after, url, storage_path)
order by case w.kind when 'object' then 1 when 'lines' then 2 else 3 end, w.stripe_id
limit greatest(coalesce(p_limit, 10), 1)
$$;

-- Appends a page of line items to an invoice or credit note and records
-- whether more follow.
create function public.stripe_append_lines(
  p_connection_id uuid,
  p_target_table  text,
  p_stripe_id     text,
  p_lines         jsonb,
  p_has_more      boolean
)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_lines jsonb := case when jsonb_typeof(p_lines) = 'array' then p_lines else '[]'::jsonb end;
  -- An empty page ends the list even if Stripe says more follow, so a
  -- connection can never loop on one object.
  v_more  boolean := coalesce(p_has_more, false) and jsonb_array_length(v_lines) > 0;
begin
  if p_target_table = 'stripe_invoices' then
    update public.stripe_invoices t
       set data = jsonb_set(jsonb_set(t.data, '{lines,data}', coalesce(t.data -> 'lines' -> 'data', '[]'::jsonb) || v_lines, true),
                            '{lines,has_more}', to_jsonb(v_more), true),
           synced_at = now()
     where t.connection_id = p_connection_id and t.stripe_id = p_stripe_id;
  elsif p_target_table = 'stripe_credit_notes' then
    update public.stripe_credit_notes t
       set data = jsonb_set(jsonb_set(t.data, '{lines,data}', coalesce(t.data -> 'lines' -> 'data', '[]'::jsonb) || v_lines, true),
                            '{lines,has_more}', to_jsonb(v_more), true),
           synced_at = now()
     where t.connection_id = p_connection_id and t.stripe_id = p_stripe_id;
  else
    raise exception using errcode = '22023', message = 'p_target_table must be stripe_invoices or stripe_credit_notes';
  end if;
  if not found then
    raise exception using errcode = 'FT105', message = 'object not found';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Deleting: raw rows in batches, PDFs listed for Data - Delete All
-- ---------------------------------------------------------------------------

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
  delete from public.paypal_transactions t
   where t.ctid in (select p.ctid from public.paypal_transactions p where p.owner_id = (select auth.uid()) limit v_left);
  get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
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

create or replace function public.data_all_files()
returns table (bucket text, path text)
language sql
security invoker
set search_path = ''
as $$
  select o.bucket_id, o.name
    from storage.objects o
   where o.bucket_id in ('zip-archives', 'stripe-invoice-pdfs')
     and (storage.foldername(o.name))[1] = (select auth.uid())::text;
$$;

revoke execute on function
  public.stripe_sync_next_work(uuid, integer),
  public.stripe_append_lines(uuid, text, text, jsonb, boolean)
from public, anon;

grant execute on function
  public.stripe_sync_next_work(uuid, integer),
  public.stripe_append_lines(uuid, text, text, jsonb, boolean)
to authenticated;
