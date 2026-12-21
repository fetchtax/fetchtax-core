-- Exchange rates: pricing every journal entry of a run in its base currency.
--
-- See docs/journal.md#exchange-rates.
--
-- After a run is built, Journal - Add Exchange Rates
--   1. numbers the entries of all its connections in one order
--      (journal_merge_sequence_numbers),
--   2. applies the one-hour rule: an entry without a rate takes the rate of a
--      later entry of the same receivable within an hour, usually the payment
--      that the data source priced itself (journal_merge_implied_exchange_rates),
--   3. fetches the ECB reference rates the run still lacks
--      (journal_exchange_rate_gaps, exchange_rates_upsert) and
--   4. prices every remaining entry with the latest rate on or before its day
--      (journal_apply_official_exchange_rates).
--
-- exchange_rates  ECB reference rates, cached per user. The rates are public,
--                 but they are fetched at runtime, so they are not reference
--                 data (ground rules 3.8).
--
-- Data categories (ground rules 4):
--   exchange_rates  persistent
--
-- Limits and errors (ground rules 4.5-4.7):
--   exchange_rates_per_user_limit  at most 100,000 cached rates per user (FT136)
--   FT137 journal_exchange_rate_missing  an entry has no rate on or before its day
--   FT138 journal_run_not_complete       the run isn't built yet

create table public.exchange_rates (
  owner_id       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  base_currency  text not null,
  quote_currency text not null,
  rate_date      date not null,
  rate           numeric not null,
  source         text not null,
  fetched_at     timestamptz not null default now(),

  primary key (owner_id, base_currency, quote_currency, rate_date),
  constraint exchange_rates_base_currency_valid check (base_currency ~ '^[A-Z]{3}$'),
  constraint exchange_rates_quote_currency_valid check (quote_currency ~ '^[A-Z]{3}$'),
  constraint exchange_rates_currencies_differ check (base_currency <> quote_currency),
  constraint exchange_rates_rate_valid check (rate > 0),
  constraint exchange_rates_source_valid check (source in ('ecb', 'frankfurter_dev'))
);

comment on table public.exchange_rates is
  'category: persistent. Daily reference rates fetched for journal runs, cached per user: '
  'rate is base currency units per one quote currency unit on rate_date.';

alter table public.exchange_rates enable row level security;

create policy exchange_rates_select on public.exchange_rates
  for select to authenticated using (owner_id = (select auth.uid()));
create policy exchange_rates_insert on public.exchange_rates
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy exchange_rates_update on public.exchange_rates
  for update to authenticated using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy exchange_rates_delete on public.exchange_rates
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.exchange_rates from anon, authenticated;
grant select, insert, update, delete on public.exchange_rates to authenticated;

create function public.exchange_rates_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.owner_id from new_rows n) o
     where (select count(*) from public.exchange_rates r where r.owner_id = o.owner_id) > 100000
  ) then
    raise exception using errcode = 'FT136',
      message = 'exchange_rates_per_user_limit: a user has at most 100,000 cached exchange rates';
  end if;
  return null;
end;
$$;

create trigger exchange_rates_limit
  after insert on public.exchange_rates
  referencing new table as new_rows
  for each statement execute function public.exchange_rates_limit();

-- The order of all entries of a run, across its connections.
alter table public.journal_entries add column sequence_number integer;

-- ---------------------------------------------------------------------------
-- Functions
-- ---------------------------------------------------------------------------

-- A presentment amount priced at a rate (base units per presentment unit), in
-- the base currency's minor units. A non-zero amount never rounds to zero,
-- because the base amount must keep the presentment amount's sign.
create function public.exchange_rate_convert(p_amount bigint, p_rate numeric, p_currency text, p_base_currency text)
returns bigint
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select case
           when v.amount = 0 and p_amount <> 0 then sign(p_amount)::bigint
           else v.amount
         end
    from (select round(p_amount / public.currency_minor_unit_scale(p_currency) * p_rate
                       * public.currency_minor_unit_scale(p_base_currency))::bigint as amount) v;
$$;

-- Numbers the entries of a complete run in one order across its connections.
-- Returns {"entries": n}.
create function public.journal_merge_sequence_numbers(p_run_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_status text;
  v_count  integer;
begin
  select r.status into v_status from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;
  if v_status <> 'complete' then
    raise exception using errcode = 'FT138', message = 'journal_run_not_complete: build the run first (Journal - Build Run)';
  end if;

  with ordered as (
    select e.connection_id, e.per_connection_sequence_number,
           (row_number() over (order by e.occurred_at, c.position, e.per_connection_sequence_number))::integer as seq
      from public.journal_entries e
      join public.journal_run_connections c on c.run_id = e.run_id and c.connection_id = e.connection_id
     where e.run_id = p_run_id
  )
  update public.journal_entries e
     set sequence_number = o.seq
    from ordered o
   where e.run_id = p_run_id
     and e.connection_id = o.connection_id
     and e.per_connection_sequence_number = o.per_connection_sequence_number
     and e.sequence_number is distinct from o.seq;

  select count(*) into v_count from public.journal_entries e where e.run_id = p_run_id;
  return jsonb_build_object('entries', v_count);
end;
$$;

-- The one-hour rule, for the entries of one connection. An invoice is usually
-- paid within minutes of being finalised, so pricing it at the official rate
-- of the day while the payment carries the data source's own rate would
-- manufacture tiny currency gains and losses. Where a later entry of the same
-- receivable and currency, on any connection of the run, has a rate and is at
-- most an hour later, its rate is used. Returns {"implied": n}.
create function public.journal_merge_implied_exchange_rates(p_run_id uuid, p_connection_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_base  text;
  v_count integer;
begin
  select r.base_currency into v_base from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;

  with implied as (
    select t.connection_id, t.per_connection_sequence_number, t.presentment_amount, t.presentment_currency, src.exchange_rate
      from public.journal_entries t
     cross join lateral (
       select s.exchange_rate
         from public.journal_entries s
        where s.run_id = t.run_id
          and s.exchange_rate is not null
          and s.receivable_id = t.receivable_id
          and s.presentment_currency = t.presentment_currency
          and s.occurred_at >= t.occurred_at
          and s.occurred_at <= t.occurred_at + interval '1 hour'
        -- Nearest first, then the merged order, so the result doesn't depend
        -- on the physical row order.
        order by s.occurred_at, s.sequence_number, s.connection_id, s.per_connection_sequence_number
        limit 1
     ) src
     where t.run_id = p_run_id
       and t.connection_id = p_connection_id
       and t.exchange_rate is null
       and t.base_currency_amount is null
       and t.receivable_id is not null
  )
  update public.journal_entries e
     set exchange_rate        = i.exchange_rate,
         base_currency_amount = public.exchange_rate_convert(i.presentment_amount, i.exchange_rate, i.presentment_currency, v_base),
         exchange_rate_source = 'implied_by_later_journal_entry'
    from implied i
   where e.run_id = p_run_id
     and e.connection_id = i.connection_id
     and e.per_connection_sequence_number = i.per_connection_sequence_number;

  get diagnostics v_count = row_count;
  return jsonb_build_object('implied', v_count);
end;
$$;

-- The currencies of a run that the cached rates can't price yet, each with
-- the window of days to fetch. Covered means a rate on or up to ten days
-- before the entry's day (no publisher closes longer).
create function public.journal_exchange_rate_gaps(p_run_id uuid)
returns table (base_currency text, quote_currency text, from_date date, to_date date)
language sql
stable
security invoker
set search_path = ''
as $$
  with needed as (
    select distinct r.base_currency, e.presentment_currency as quote_currency,
           (e.occurred_at at time zone 'UTC')::date as rate_date
      from public.journal_entries e
      join public.journal_runs r on r.id = e.run_id
     where e.run_id = p_run_id
       and e.base_currency_amount is null
       and e.presentment_currency <> r.base_currency
  ),
  uncovered as (
    select n.*
      from needed n
     where not exists (
       select 1 from public.exchange_rates x
        where x.owner_id = (select auth.uid())
          and x.base_currency = n.base_currency
          and x.quote_currency = n.quote_currency
          and x.rate_date <= n.rate_date
          and x.rate_date > n.rate_date - 10)
  )
  select u.base_currency, u.quote_currency, min(u.rate_date) - 10, max(u.rate_date)
    from uncovered u
   group by u.base_currency, u.quote_currency
   order by u.quote_currency;
$$;

-- Caches rates: [{ base_currency, quote_currency, rate_date, rate, source }].
-- Inserts only, so a day already cached keeps its rate. Returns
-- {"stored": n}, the number of rates added.
create function public.exchange_rates_upsert(p_rows jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
begin
  insert into public.exchange_rates (base_currency, quote_currency, rate_date, rate, source)
  select distinct on (base_currency, quote_currency, rate_date) base_currency, quote_currency, rate_date, rate, source
    from (
      select upper(r ->> 'base_currency') as base_currency,
             upper(r ->> 'quote_currency') as quote_currency,
             (r ->> 'rate_date')::date as rate_date,
             (r ->> 'rate')::numeric as rate,
             r ->> 'source' as source
        from jsonb_array_elements(case when jsonb_typeof(p_rows) = 'array' then p_rows else '[]'::jsonb end) r
    ) parsed
   where parsed.rate > 0
   order by base_currency, quote_currency, rate_date, source
  on conflict (owner_id, base_currency, quote_currency, rate_date) do nothing;

  get diagnostics v_count = row_count;
  return jsonb_build_object('stored', v_count);
end;
$$;

-- Prices every entry of one connection that still has no base currency
-- amount: entries in the base currency at their own amount, the rest at the
-- latest cached rate on or before their day (no rates are published on
-- weekends and holidays). Fails if any entry of the connection is left
-- unpriced. Returns {"priced": n}.
create function public.journal_apply_official_exchange_rates(p_run_id uuid, p_connection_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_base    text;
  v_same    integer;
  v_priced  integer;
  v_missing integer;
begin
  select r.base_currency into v_base from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;

  update public.journal_entries e
     set base_currency_amount = e.presentment_amount
   where e.run_id = p_run_id and e.connection_id = p_connection_id
     and e.base_currency_amount is null
     and e.presentment_currency = v_base;
  get diagnostics v_same = row_count;

  with priced as (
    select e.per_connection_sequence_number, e.presentment_amount, e.presentment_currency, src.rate, src.source
      from public.journal_entries e
     cross join lateral (
       select x.rate, x.source
         from public.exchange_rates x
        where x.owner_id = (select auth.uid())
          and x.base_currency = v_base
          and x.quote_currency = e.presentment_currency
          and x.rate_date <= (e.occurred_at at time zone 'UTC')::date
        order by x.rate_date desc
        limit 1
     ) src
     where e.run_id = p_run_id and e.connection_id = p_connection_id
       and e.base_currency_amount is null
  )
  update public.journal_entries e
     set exchange_rate        = p.rate,
         base_currency_amount = public.exchange_rate_convert(p.presentment_amount, p.rate, p.presentment_currency, v_base),
         exchange_rate_source = p.source
    from priced p
   where e.run_id = p_run_id and e.connection_id = p_connection_id
     and e.per_connection_sequence_number = p.per_connection_sequence_number;
  get diagnostics v_priced = row_count;

  -- Either every entry has a base amount or the step fails: an incomplete
  -- export would only surface much later, in the ledger.
  select count(*) into v_missing
    from public.journal_entries e
   where e.run_id = p_run_id and e.connection_id = p_connection_id
     and e.base_currency_amount is null;
  if v_missing > 0 then
    raise exception using errcode = 'FT137',
      message = format('journal_exchange_rate_missing: connection %s: %s journal entries have no exchange rate on or before their day',
                       p_connection_id, v_missing);
  end if;

  return jsonb_build_object('priced', v_same + v_priced);
end;
$$;

-- ---------------------------------------------------------------------------
-- Clean-up: cached rates are persistent and go with Delete All.
-- ---------------------------------------------------------------------------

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

revoke execute on function
  public.exchange_rates_limit(),
  public.exchange_rate_convert(bigint, numeric, text, text),
  public.journal_merge_sequence_numbers(uuid),
  public.journal_merge_implied_exchange_rates(uuid, uuid),
  public.journal_exchange_rate_gaps(uuid),
  public.exchange_rates_upsert(jsonb),
  public.journal_apply_official_exchange_rates(uuid, uuid)
from public, anon;

grant execute on function
  public.exchange_rate_convert(bigint, numeric, text, text),
  public.journal_merge_sequence_numbers(uuid),
  public.journal_merge_implied_exchange_rates(uuid, uuid),
  public.journal_exchange_rate_gaps(uuid),
  public.exchange_rates_upsert(jsonb),
  public.journal_apply_official_exchange_rates(uuid, uuid)
to authenticated;
