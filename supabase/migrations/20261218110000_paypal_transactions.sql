-- PayPal sync: the raw table of the PayPal adapter (docs/adapters/paypal.md).
--
-- paypal_transactions  PayPal Transaction Search results, verbatim, one row
--                      per transaction and event code. Written by
--                      `PayPal Sync - Transactions` with the user's token.
--
-- Also adds data_delete_raw(), which deletes the user's raw data-source rows
-- in batches, so Data - Delete All stays under the statement timeout however
-- much a user synchronised. Every later raw table is added to it.
--
-- Data categories (ground rules 4):
--   paypal_transactions  persistent
--
-- Limits (ground rules 4.5-4.7), each with its own name:
--   paypal_transactions_data_size_limit  one transaction is at most 64 KiB as text
--   paypal_transactions_per_connection_limit
--                                        a connection has at most 1,000,000
--                                        transactions (FT110)

-- PayPal's timestamps look like 2026-01-31T23:59:59+0000 (also Z or +01:00).
-- Parsed by hand: a text to timestamptz cast is not immutable, and generated
-- columns need an immutable expression. Null for anything else.
create function public.paypal_timestamp(p_value text)
returns timestamptz
language sql
immutable
strict
parallel safe
set search_path = ''
as $$
  select timezone('UTC',
           make_timestamp(m[1]::int, m[2]::int, m[3]::int, m[4]::int, m[5]::int, m[6]::double precision)
           - case when m[7] in ('Z', 'z') then interval '0'
                  else make_interval(hours => (m[8] || m[9])::int, mins => (m[8] || m[10])::int) end)
    from regexp_match(p_value,
           '^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2}(?:\.\d+)?)(Z|z|([+-])(\d{2}):?(\d{2}))$') m
$$;

create table public.paypal_transactions (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  transaction_id   text generated always as (data -> 'transaction_info' ->> 'transaction_id') stored,
  event_code       text generated always as (data -> 'transaction_info' ->> 'transaction_event_code') stored,
  initiated_at     timestamptz generated always as (
                     public.paypal_timestamp(data -> 'transaction_info' ->> 'transaction_initiation_date')) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, transaction_id, event_code),
  constraint paypal_transactions_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint paypal_transactions_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.paypal_transactions is
  'category: persistent. PayPal Transaction Search results of a connection, verbatim in data. '
  'Upserted page by page by PayPal Sync - Transactions; deleted with the connection.';

create index paypal_transactions_owner_idx on public.paypal_transactions (owner_id);
create index paypal_transactions_initiated_idx on public.paypal_transactions (connection_id, initiated_at);

-- At most 1,000,000 transactions per connection, checked once per statement
-- (a sync page is one statement of up to 500 rows).
create function public.paypal_transactions_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.paypal_transactions t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT110',
      message = 'paypal_transactions_per_connection_limit: a connection has at most 1,000,000 PayPal transactions';
  end if;
  return null;
end;
$$;

create trigger paypal_transactions_limit
  after insert on public.paypal_transactions
  referencing new table as new_rows
  for each statement execute function public.paypal_transactions_limit();

alter table public.paypal_transactions enable row level security;

create policy paypal_transactions_select on public.paypal_transactions
  for select to authenticated
  using (owner_id = (select auth.uid()));

create policy paypal_transactions_insert on public.paypal_transactions
  for insert to authenticated
  with check (owner_id = (select auth.uid()));

create policy paypal_transactions_update on public.paypal_transactions
  for update to authenticated
  using (owner_id = (select auth.uid()))
  with check (owner_id = (select auth.uid()));

create policy paypal_transactions_delete on public.paypal_transactions
  for delete to authenticated
  using (owner_id = (select auth.uid()));

revoke all on public.paypal_transactions from anon, authenticated;
grant select, insert, update, delete on public.paypal_transactions to authenticated;

-- ---------------------------------------------------------------------------
-- Deleting raw data in batches
-- ---------------------------------------------------------------------------

-- Deletes up to p_limit of the user's raw data-source rows and returns how
-- many it deleted; fewer than p_limit means none are left. Data - Delete All
-- calls it until then, before data_delete_all, which deletes the
-- connections. Every raw table is listed here.
create function public.data_delete_raw(p_limit integer default 20000)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_limit integer := least(greatest(coalesce(p_limit, 20000), 1), 50000);
  v_count integer;
begin
  delete from public.paypal_transactions t
   where t.ctid in (select p.ctid from public.paypal_transactions p
                     where p.owner_id = (select auth.uid()) limit v_limit);
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

revoke execute on function
  public.paypal_transactions_limit(),
  public.data_delete_raw(integer)
from public, anon;

grant execute on function public.data_delete_raw(integer) to authenticated;
