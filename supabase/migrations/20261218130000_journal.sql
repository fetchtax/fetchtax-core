-- Journal core and the Stripe normaliser.
--
-- See docs/journal.md.
--
-- A journal run turns the synchronised data of one or more connections into
-- journal entries for a period: first into source-independent billing
-- documents, billing lines and balance transactions (one normaliser per data
-- source, normalize_<source>), then into journal entries (double-entry
-- postings with internal accounts, VAT rate and business partner). Exports
-- read the entries of a run.
--
-- A run is built one connection and one calendar month (UTC) at a time by
-- journal_run_step, so each call stays well inside the 8 second statement
-- timeout of the authenticated role. The Journal - Build Run workflow calls it
-- until the run is complete.
--
-- journal_runs             one run: period, base currency, the window of
--                          billing documents (documents_start)
-- journal_run_connections  the connections of a run and how far each is built
-- billing_documents        invoices, credit notes and their voids, signed by
--                          their effect on the receivable
-- billing_lines            one line per document, VAT rate and service period
-- balance_transactions     movements of the processor's balance and their fees
-- journal_entries          the postings, numbered per connection in order
--
-- Data categories (ground rules 4): all expiring. A run and everything built
-- for it expire 1 day after the run was created.
--
-- Limits (ground rules 4.5-4.7), each with its own name:
--   journal_runs_period_limit             a period is at most 12 months
--   journal_runs_per_user_limit           at most 10 unexpired runs (FT130)
--   journal_run_connections_count_limit   at most 20 connections per run
--   journal_run_connections_source_valid  only data sources with a normaliser
--   journal_entries_per_connection_limit  at most 50,000 entries per connection
--
-- Errors raised while building, each with its own code:
--   FT131  stripe_lines_incomplete         an invoice or credit note still has
--                                          line items Stripe cut off: run
--                                          Stripe Sync - Details first
--   FT132  stripe_multiple_tax_rates       a line or shipping carries more than
--                                          one tax on a non-zero base
--   FT133  stripe_shipping_tax_rate_missing shipping tax without its rate
--   FT134  stripe_net_mismatch             line nets don't add up to
--                                          total_excluding_tax
--   FT135  billing_documents_unbalanced    a document's lines don't add up to
--                                          its total

-- ---------------------------------------------------------------------------
-- Stripe columns the normaliser looks up by
-- ---------------------------------------------------------------------------

-- The customer's EU VAT id: the eu_vat tax id whose country prefix matches the
-- billing address, else the first one.
create function public.stripe_eu_vat_id(p_data jsonb)
returns text
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select t ->> 'value'
    from jsonb_array_elements(
           case when jsonb_typeof(p_data -> 'customer_tax_ids') = 'array'
                then p_data -> 'customer_tax_ids'
                else '[]'::jsonb end) t
   where t ->> 'type' = 'eu_vat'
     and nullif(t ->> 'value', '') is not null
   order by (upper(left(t ->> 'value', 2))
               = upper(p_data -> 'customer_address' ->> 'country')) desc nulls last,
            t ->> 'value'
   limit 1;
$$;

-- A Unix timestamp field of a Stripe object, or null.
create function public.stripe_time(p_value text)
returns timestamptz
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select case when p_value ~ '^[0-9]{1,12}$' then to_timestamp(p_value::double precision) end;
$$;

alter table public.stripe_invoices
  add column finalized_at       timestamptz generated always as (public.stripe_time(data -> 'status_transitions' ->> 'finalized_at')) stored,
  add column voided_at          timestamptz generated always as (public.stripe_time(data -> 'status_transitions' ->> 'voided_at')) stored,
  add column customer_eu_vat_id text generated always as (public.stripe_eu_vat_id(data)) stored;

alter table public.stripe_credit_notes
  add column voided_at timestamptz generated always as (public.stripe_time(data ->> 'voided_at')) stored;

alter table public.stripe_invoice_payments
  add column payment_intent_id text generated always as (
    case when jsonb_typeof(data -> 'payment') = 'object'
         then nullif(data -> 'payment' ->> 'payment_intent', '') end) stored;

alter table public.stripe_balance_transactions
  add column payment_intent_id text generated always as (
    case when jsonb_typeof(data -> 'source') = 'object'
         then nullif(data -> 'source' ->> 'payment_intent', '') end) stored;

create index stripe_invoices_finalized_idx on public.stripe_invoices (connection_id, finalized_at) where finalized_at is not null;
create index stripe_invoices_voided_idx on public.stripe_invoices (connection_id, voided_at) where voided_at is not null;
create index stripe_credit_notes_created_idx on public.stripe_credit_notes (connection_id, created);
create index stripe_credit_notes_voided_idx on public.stripe_credit_notes (connection_id, voided_at) where voided_at is not null;
create index stripe_invoice_payments_intent_idx on public.stripe_invoice_payments (connection_id, payment_intent_id) where payment_intent_id is not null;
create index stripe_balance_transactions_created_idx on public.stripe_balance_transactions (connection_id, created);
create index stripe_balance_transactions_intent_idx on public.stripe_balance_transactions (connection_id, payment_intent_id) where payment_intent_id is not null;

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------

-- Minor units per major unit of a currency (ISO 4217 zero-decimal currencies).
create function public.currency_minor_unit_scale(p_currency text)
returns numeric
language sql
immutable
parallel safe
security invoker
set search_path = ''
as $$
  select case upper(coalesce(p_currency, ''))
           when 'BIF' then 1 when 'CLP' then 1 when 'DJF' then 1 when 'GNF' then 1
           when 'JPY' then 1 when 'KMF' then 1 when 'KRW' then 1 when 'MGA' then 1
           when 'PYG' then 1 when 'RWF' then 1 when 'VND' then 1 when 'VUV' then 1
           when 'XAF' then 1 when 'XOF' then 1 when 'XPF' then 1
           else 100
         end::numeric;
$$;

-- Classifies a Stripe balance transaction by its reporting category.
create function public.stripe_balance_transaction_kind(p_reporting_category text)
returns text
language sql
immutable
security invoker
set search_path = ''
as $$
  select (case
    when p_reporting_category in (
      'charge', 'charge_failure', 'dispute', 'dispute_reversal',
      'partial_capture_reversal', 'refund', 'refund_failure'
    ) then 'receivable_settlement'
    when p_reporting_category in (
      'climate_order_purchase', 'climate_order_refund', 'contribution'
    ) then 'contribution'
    when p_reporting_category in ('fee', 'fee_credit_funding') then 'fee'
    when p_reporting_category in ('advance', 'advance_funding') then 'financing_liability'
    when p_reporting_category like 'financing\_%' then 'financing_liability'
    when p_reporting_category like 'payment\_network\_reserve\_%' then 'reserved_funds'
    when p_reporting_category like 'payout\_minimum\_balance\_%' then 'reserved_funds'
    when p_reporting_category in ('payout', 'payout_reversal') then 'payout_transfer'
    when p_reporting_category in ('topup', 'topup_reversal') then 'topup_transfer'
    when p_reporting_category = 'risk_reserved_funds' then 'reserved_funds'
    else 'unclassified'
  end)::text;
$$;

-- The event type of a balance movement's journal entry: the movement itself
-- at line 0, its fees after.
create function public.balance_transaction_event_type(p_source text, p_source_transaction_type text, p_line_index integer)
returns text
language sql
immutable
security invoker
set search_path = ''
as $$
  select (case
    when p_source = 'stripe' and p_line_index = 0
      then 'balance_transaction.' || p_source_transaction_type
    when p_source = 'stripe'
      then 'balance_transaction.fee'
    when p_source = 'paypal' and p_line_index = 0
      then 'paypal_transaction.' || lower(p_source_transaction_type)
    when p_source = 'paypal'
      then 'paypal_transaction.fee'
    when p_line_index = 0
      then 'shopify_payment.' || lower(p_source_transaction_type)
    else 'shopify_payment.fee'
  end)::text;
$$;

-- The entity type a journal entry names, as exports know it.
create function public.journal_connection_entity_type(p_source text, p_source_entity_type text)
returns text
language sql
immutable
security invoker
set search_path = ''
as $$
  select (case
    when p_source_entity_type = 'agreement' then 'shopify_agreement'
    when p_source_entity_type = 'balance_transaction'
      then case p_source
             when 'stripe' then 'balance_transaction'
             when 'paypal' then 'paypal_balance_transaction'
             else 'shopify_balance_transaction'
           end
    else p_source_entity_type
  end)::text;
$$;

-- ---------------------------------------------------------------------------
-- Runs
-- ---------------------------------------------------------------------------

create table public.journal_runs (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users (id) on delete cascade,
  period_start    timestamptz not null,
  period_end      timestamptz not null,
  documents_start timestamptz not null,
  base_currency   text not null default 'EUR',
  status          text not null default 'building',
  created_at      timestamptz not null default now(),
  completed_at    timestamptz,
  expires_at      timestamptz not null default now() + interval '1 day',

  constraint journal_runs_id_owner_unique unique (id, owner_id),
  constraint journal_runs_period_valid check (period_end > period_start),
  constraint journal_runs_period_limit check (
    period_end <= ((period_start at time zone 'UTC') + interval '12 months') at time zone 'UTC'),
  constraint journal_runs_documents_start_valid check (documents_start <= period_start),
  constraint journal_runs_base_currency_valid check (base_currency ~ '^[A-Z]{3}$'),
  constraint journal_runs_status_valid check (status in ('building', 'complete'))
);

comment on table public.journal_runs is
  'category: expiring. One journal run: the journal entries of a set of connections for a period. '
  'Billing documents are collected from documents_start (12 months before period_end, for the PRAP file), '
  'balance movements from period_start. expires_at is 1 day after creation.';

create index journal_runs_owner_expires_idx on public.journal_runs (owner_id, expires_at);

create table public.journal_run_connections (
  run_id        uuid not null,
  connection_id uuid not null,
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  position      integer not null,
  source        text not null,
  next_month    date,
  entry_count   integer not null default 0,
  expires_at    timestamptz not null,

  primary key (run_id, connection_id),
  constraint journal_run_connections_owner_unique unique (run_id, connection_id, owner_id),
  constraint journal_run_connections_run_fk foreign key (run_id, owner_id)
    references public.journal_runs (id, owner_id) on delete cascade,
  constraint journal_run_connections_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint journal_run_connections_position_unique unique (run_id, position),
  constraint journal_run_connections_count_limit check (position >= 0 and position < 20),
  constraint journal_run_connections_source_valid check (source in ('stripe')),
  constraint journal_run_connections_month_valid check (next_month = date_trunc('month', next_month)::date)
);

comment on table public.journal_run_connections is
  'category: expiring. One connection of a journal run. next_month is the first calendar month (UTC) '
  'still to build, null once the connection is built. expires_at follows the run.';

create index journal_run_connections_owner_idx on public.journal_run_connections (owner_id, expires_at);
create index journal_run_connections_connection_idx on public.journal_run_connections (connection_id);

-- ---------------------------------------------------------------------------
-- Billing documents, billing lines, balance transactions
-- ---------------------------------------------------------------------------

create table public.billing_documents (
  run_id                   uuid not null,
  connection_id            uuid not null,
  owner_id                 uuid not null default auth.uid() references auth.users (id) on delete cascade,
  source                   text not null,
  source_entity_type       text not null,
  source_entity_id         text not null,
  document_kind            text not null,
  source_event_type        text not null,
  occurred_at              timestamptz not null,
  entity_rank              smallint not null,
  tie_break                text not null,
  presentment_currency     text not null,
  presentment_amount       bigint not null,
  base_currency_amount     bigint,
  exchange_rate            numeric,
  exchange_rate_source     text,
  receivable_id            text,
  credit_note_number       text,
  business_partner_name    text,
  business_partner_country text,
  business_partner_vat_id  text,
  event_description        text,
  pdf_path                 text,
  expires_at               timestamptz not null,

  primary key (run_id, connection_id, source_entity_type, source_entity_id, document_kind),
  constraint billing_documents_run_connection_fk foreign key (run_id, connection_id, owner_id)
    references public.journal_run_connections (run_id, connection_id, owner_id) on delete cascade,
  constraint billing_documents_document_kind_valid check (document_kind in ('sale', 'sale_void', 'refund', 'refund_void')),
  constraint billing_documents_source_entity_type_valid check (source_entity_type in ('invoice', 'credit_note', 'agreement')),
  constraint billing_documents_exchange_rate_source_valid check (exchange_rate_source is null or exchange_rate_source in ('stripe', 'shopify')),
  constraint billing_documents_sign_valid check (base_currency_amount is null or sign(base_currency_amount) = sign(presentment_amount)),
  constraint billing_documents_country_valid check (business_partner_country is null or business_partner_country ~ '^[A-Z]{2}$'),
  constraint billing_documents_vat_id_valid check (business_partner_vat_id is null or business_partner_vat_id ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$')
);

comment on table public.billing_documents is
  'category: expiring. A billing document of a journal run: an invoice, credit note or one of their voids, '
  'with its total signed by its effect on the receivable. expires_at follows the run.';

create index billing_documents_month_idx on public.billing_documents (run_id, connection_id, occurred_at);
create index billing_documents_owner_idx on public.billing_documents (owner_id);

create table public.billing_lines (
  run_id                 uuid not null,
  connection_id          uuid not null,
  owner_id               uuid not null default auth.uid() references auth.users (id) on delete cascade,
  source_entity_type     text not null,
  source_entity_id       text not null,
  document_kind          text not null,
  line_index             integer not null,
  line_kind              text not null,
  presentment_amount     bigint not null,
  base_currency_amount   bigint,
  vat_rate               numeric,
  service_period_start   timestamptz,
  service_period_end     timestamptz,
  presentment_net_amount bigint,
  expires_at             timestamptz not null,

  primary key (run_id, connection_id, source_entity_type, source_entity_id, document_kind, line_index),
  constraint billing_lines_document_fk foreign key (run_id, connection_id, source_entity_type, source_entity_id, document_kind)
    references public.billing_documents (run_id, connection_id, source_entity_type, source_entity_id, document_kind) on delete cascade,
  constraint billing_lines_line_kind_valid check (line_kind in ('tax_line', 'untaxed', 'gift_card', 'marketplace_liable_vat')),
  constraint billing_lines_sign_valid check (base_currency_amount is null or sign(base_currency_amount) = sign(presentment_amount)),
  constraint billing_lines_service_period_valid check (
    (service_period_start is null and service_period_end is null)
    or (service_period_start is not null and service_period_end is not null
        and service_period_end > service_period_start and presentment_net_amount is not null))
);

comment on table public.billing_lines is
  'category: expiring. One line of a billing document per VAT rate and service period, gross '
  '(presentment_amount) and net, signed like the document. expires_at follows the run.';

create index billing_lines_owner_idx on public.billing_lines (owner_id);

create table public.balance_transactions (
  run_id                   uuid not null,
  connection_id            uuid not null,
  owner_id                 uuid not null default auth.uid() references auth.users (id) on delete cascade,
  source                   text not null,
  source_entity_id         text not null,
  line_index               integer not null,
  transaction_kind         text not null,
  source_transaction_type  text not null,
  occurred_at              timestamptz not null,
  entity_rank              smallint not null,
  tie_break                text not null,
  presentment_currency     text not null,
  presentment_amount       bigint not null,
  base_currency_amount     bigint,
  exchange_rate            numeric,
  exchange_rate_source     text,
  receivable_id            text,
  business_partner_name    text,
  business_partner_country text,
  business_partner_vat_id  text,
  event_description        text,
  expires_at               timestamptz not null,

  primary key (run_id, connection_id, source_entity_id, line_index),
  constraint balance_transactions_run_connection_fk foreign key (run_id, connection_id, owner_id)
    references public.journal_run_connections (run_id, connection_id, owner_id) on delete cascade,
  constraint balance_transactions_source_valid check (source in ('stripe', 'shopify', 'paypal')),
  constraint balance_transactions_kind_valid check (transaction_kind in (
    'receivable_settlement', 'fee', 'payout_transfer', 'topup_transfer', 'reserved_funds',
    'financing_liability', 'contribution', 'unclassified')),
  constraint balance_transactions_exchange_rate_source_valid check (exchange_rate_source is null or exchange_rate_source in ('stripe', 'shopify', 'paypal')),
  constraint balance_transactions_sign_valid check (base_currency_amount is null or sign(base_currency_amount) = sign(presentment_amount)),
  -- A fee is owed to the processor, not by the customer of the transaction.
  constraint balance_transactions_fee_attribution_valid check (
    line_index = 0 or (receivable_id is null and business_partner_name is null
                       and business_partner_country is null and business_partner_vat_id is null)),
  constraint balance_transactions_country_valid check (business_partner_country is null or business_partner_country ~ '^[A-Z]{2}$'),
  constraint balance_transactions_vat_id_valid check (business_partner_vat_id is null or business_partner_vat_id ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$')
);

comment on table public.balance_transactions is
  'category: expiring. A movement of the processor''s balance in a journal run (line 0) and its fees '
  '(lines 1 and up). expires_at follows the run.';

create index balance_transactions_month_idx on public.balance_transactions (run_id, connection_id, occurred_at);
create index balance_transactions_owner_idx on public.balance_transactions (owner_id);

-- ---------------------------------------------------------------------------
-- Journal entries
-- ---------------------------------------------------------------------------

create table public.journal_entries (
  run_id                         uuid not null,
  connection_id                  uuid not null,
  owner_id                       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  per_connection_sequence_number integer not null,
  occurred_at                    timestamptz not null,
  event_type                     text not null,
  connection_entity_type         text not null,
  connection_entity_id           text not null,
  presentment_amount             bigint not null,
  presentment_currency           text not null,
  base_currency_amount           bigint,
  exchange_rate                  numeric(18, 10),
  exchange_rate_source           text,
  vat_rate                       numeric(9, 4),
  receivable_id                  text,
  credit_note_number             text,
  business_partner_name          text,
  business_partner_country       text,
  business_partner_vat_id        text,
  event_description              text,
  debit_account                  text not null,
  credit_account                 text not null,
  pdf_path                       text,
  service_period_start           timestamptz,
  service_period_end             timestamptz,
  presentment_net_amount         bigint,
  expires_at                     timestamptz not null,

  primary key (run_id, connection_id, per_connection_sequence_number),
  constraint journal_entries_run_connection_fk foreign key (run_id, connection_id, owner_id)
    references public.journal_run_connections (run_id, connection_id, owner_id) on delete cascade,
  constraint journal_entries_per_connection_limit check (per_connection_sequence_number between 1 and 50000),
  constraint journal_entries_debit_account_valid check (debit_account in (
    'accounts_receivable', 'revenue', 'voided_revenue', 'credit_notes', 'voided_credit_notes',
    'stripe_balance', 'stripe_fees', 'stripe_financing_liabilities', 'stripe_reserved_funds',
    'transfer_stripe_payouts', 'transfer_stripe_topups',
    'shopify_balance', 'shopify_fees', 'shopify_reserved_funds', 'transfer_shopify_payouts',
    'paypal_balance', 'paypal_fees', 'paypal_reserved_funds', 'transfer_paypal_payouts', 'transfer_paypal_topups',
    'contributions', 'gift_card_liability', 'revenue_marketplace_liable_vat', 'needs_clarification')),
  constraint journal_entries_credit_account_valid check (credit_account in (
    'accounts_receivable', 'revenue', 'voided_revenue', 'credit_notes', 'voided_credit_notes',
    'stripe_balance', 'stripe_fees', 'stripe_financing_liabilities', 'stripe_reserved_funds',
    'transfer_stripe_payouts', 'transfer_stripe_topups',
    'shopify_balance', 'shopify_fees', 'shopify_reserved_funds', 'transfer_shopify_payouts',
    'paypal_balance', 'paypal_fees', 'paypal_reserved_funds', 'transfer_paypal_payouts', 'transfer_paypal_topups',
    'contributions', 'gift_card_liability', 'revenue_marketplace_liable_vat', 'needs_clarification')),
  constraint journal_entries_exchange_rate_source_valid check (exchange_rate_source is null or exchange_rate_source in (
    'stripe', 'shopify', 'paypal', 'implied_by_later_journal_entry', 'ecb', 'frankfurter_dev')),
  constraint journal_entries_sign_valid check (base_currency_amount is null or sign(base_currency_amount) = sign(presentment_amount)),
  constraint journal_entries_country_valid check (business_partner_country is null or business_partner_country ~ '^[A-Z]{2}$'),
  constraint journal_entries_vat_id_valid check (business_partner_vat_id is null or business_partner_vat_id ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$'),
  constraint journal_entries_service_period_valid check (
    (service_period_start is null and service_period_end is null)
    or (service_period_start is not null and service_period_end is not null
        and service_period_end > service_period_start and presentment_net_amount is not null))
);

comment on table public.journal_entries is
  'category: expiring. One posting of a journal run, numbered per connection in the order of occurrence '
  '(per_connection_sequence_number). Accounts are the engine''s internal accounts; exports map them. '
  'expires_at follows the run.';

create index journal_entries_month_idx on public.journal_entries (run_id, connection_id, occurred_at);
create index journal_entries_receivable_idx on public.journal_entries (run_id, receivable_id) where receivable_id is not null;
create index journal_entries_owner_idx on public.journal_entries (owner_id);

-- A document whose lines don't add up to its total.
create view public.billing_documents_unbalanced
with (security_invoker = true)
as
select d.run_id, d.connection_id, d.owner_id, d.source, d.source_entity_type, d.source_entity_id,
       d.document_kind, d.occurred_at,
       d.presentment_amount as document_total,
       coalesce(agg.line_total, 0) as line_total
  from public.billing_documents d
  left join lateral (
    select sum(l.presentment_amount) as line_total
      from public.billing_lines l
     where l.run_id = d.run_id and l.connection_id = d.connection_id
       and l.source_entity_type = d.source_entity_type and l.source_entity_id = d.source_entity_id
       and l.document_kind = d.document_kind) agg on true
 where d.presentment_amount <> coalesce(agg.line_total, 0);

comment on view public.billing_documents_unbalanced is
  'Billing documents whose lines do not add up to their total; journal_write_entries refuses to post them.';

-- ---------------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------------

do $$
declare
  t text;
begin
  foreach t in array array['journal_runs', 'journal_run_connections', 'billing_documents',
                           'billing_lines', 'balance_transactions', 'journal_entries']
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

revoke all on public.billing_documents_unbalanced from anon, authenticated;
grant select on public.billing_documents_unbalanced to authenticated;

-- At most 10 unexpired runs per user.
create function public.journal_runs_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.owner_id from new_rows n) o
     where (select count(*) from public.journal_runs r
             where r.owner_id = o.owner_id and r.expires_at > now()) > 10
  ) then
    raise exception using errcode = 'FT130',
      message = 'journal_runs_per_user_limit: a user has at most 10 unexpired journal runs';
  end if;
  return null;
end;
$$;

create trigger journal_runs_limit
  after insert on public.journal_runs
  referencing new table as new_rows
  for each statement execute function public.journal_runs_limit();

-- ---------------------------------------------------------------------------
-- Creating and building a run
-- ---------------------------------------------------------------------------

create function public.journal_run_summary(p_run_id uuid)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  select jsonb_build_object(
    'journal_run_id', r.id,
    'status', r.status,
    'done', r.status = 'complete',
    'period_start', r.period_start,
    'period_end', r.period_end,
    'documents_start', r.documents_start,
    'base_currency', r.base_currency,
    'expires_at', r.expires_at,
    'connections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'connection_id', c.connection_id, 'source', c.source,
               'done', c.next_month is null, 'entry_count', c.entry_count) order by c.position)
        from public.journal_run_connections c where c.run_id = r.id), '[]'::jsonb),
    'entry_count', coalesce((select sum(c.entry_count) from public.journal_run_connections c where c.run_id = r.id), 0))
  from public.journal_runs r
  where r.id = p_run_id;
$$;

-- Creates a run for the caller's connections. Billing documents are collected
-- from 12 months before period_end (or period_start, if earlier), so the PRAP
-- file sees every document whose service period can still be open at the end
-- of the period.
create function public.journal_run_create(
  p_period_start   timestamptz,
  p_period_end     timestamptz,
  p_connection_ids uuid[],
  p_base_currency  text default 'EUR'
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_run     public.journal_runs;
  v_ids     uuid[];
  v_missing uuid;
begin
  if p_period_start is null or p_period_end is null or p_period_end <= p_period_start then
    raise exception using errcode = 'FT104', message = 'the period must end after it starts';
  end if;

  select array_agg(x.id order by x.ord) into v_ids
    from (select distinct on (u.id) u.id, u.ord
            from unnest(p_connection_ids) with ordinality as u(id, ord)
           where u.id is not null
           order by u.id, u.ord) x;

  select u.id into v_missing
    from unnest(coalesce(v_ids, '{}')) as u(id)
   where not exists (select 1 from public.connections c where c.id = u.id)
   limit 1;
  if v_missing is not null or v_ids is null then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  insert into public.journal_runs (period_start, period_end, documents_start, base_currency)
  values (
    p_period_start, p_period_end,
    least(p_period_start, ((p_period_end at time zone 'UTC') - interval '12 months') at time zone 'UTC'),
    upper(coalesce(p_base_currency, 'EUR')))
  returning * into v_run;

  insert into public.journal_run_connections (run_id, connection_id, position, source, next_month, expires_at)
  select v_run.id, c.id, u.ord - 1, c.source,
         date_trunc('month', v_run.documents_start at time zone 'UTC')::date, v_run.expires_at
    from unnest(v_ids) with ordinality as u(id, ord)
    join public.connections c on c.id = u.id;

  return public.journal_run_summary(v_run.id);
end;
$$;

-- Builds one calendar month (UTC) of one connection of the run: normalises
-- the source data of that month and writes its journal entries. Months are
-- built in order, so entries are numbered in order of occurrence. Returns the
-- run's summary; done is true once every connection is built.
create function public.journal_run_step(p_run_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_run  public.journal_runs;
  v_conn public.journal_run_connections;
  v_from timestamptz;
  v_to   timestamptz;
begin
  select * into v_run from public.journal_runs r where r.id = p_run_id for update;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;

  select * into v_conn
    from public.journal_run_connections c
   where c.run_id = p_run_id and c.next_month is not null
   order by c.position
   limit 1;

  if found then
    v_from := greatest(v_run.documents_start, v_conn.next_month::timestamp at time zone 'UTC');
    v_to := least(v_run.period_end, (v_conn.next_month + interval '1 month') at time zone 'UTC');

    case v_conn.source
      when 'stripe' then perform public.normalize_stripe(p_run_id, v_conn.connection_id, v_from, v_to);
    end case;
    perform public.journal_write_entries(p_run_id, v_conn.connection_id, v_from, v_to);

    update public.journal_run_connections c
       set next_month = case when v_to >= v_run.period_end then null
                             else (v_conn.next_month + interval '1 month')::date end,
           entry_count = coalesce((select max(e.per_connection_sequence_number)
                                     from public.journal_entries e
                                    where e.run_id = p_run_id and e.connection_id = v_conn.connection_id), 0)
     where c.run_id = p_run_id and c.connection_id = v_conn.connection_id;
  end if;

  if not exists (select 1 from public.journal_run_connections c
                  where c.run_id = p_run_id and c.next_month is not null) then
    update public.journal_runs r
       set status = 'complete', completed_at = coalesce(r.completed_at, now())
     where r.id = p_run_id;
  end if;

  return public.journal_run_summary(p_run_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- Journal entries from billing documents and balance transactions
-- ---------------------------------------------------------------------------

-- Writes the journal entries of one connection for [p_from, p_to), numbered on
-- from the entries before p_from. Refuses documents whose lines don't add up.
create function public.journal_write_entries(p_run_id uuid, p_connection_id uuid, p_from timestamptz, p_to timestamptz)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_unbalanced integer;
  v_offset     integer;
  v_expires    timestamptz;
  v_count      integer;
begin
  -- A document whose lines don't add up to its total would ship a booking
  -- that doesn't add up, so this refuses rather than writing one.
  select count(*) into v_unbalanced
    from public.billing_documents_unbalanced u
   where u.run_id = p_run_id and u.connection_id = p_connection_id
     and u.occurred_at >= p_from and u.occurred_at < p_to;
  if v_unbalanced > 0 then
    raise exception using errcode = 'FT135',
      message = format('billing_documents_unbalanced: connection %s: %s billing documents do not balance against their lines',
                       p_connection_id, v_unbalanced);
  end if;

  select c.expires_at into v_expires
    from public.journal_run_connections c
   where c.run_id = p_run_id and c.connection_id = p_connection_id;

  delete from public.journal_entries e
   where e.run_id = p_run_id and e.connection_id = p_connection_id
     and e.occurred_at >= p_from;

  select coalesce(max(e.per_connection_sequence_number), 0) into v_offset
    from public.journal_entries e
   where e.run_id = p_run_id and e.connection_id = p_connection_id;

  insert into public.journal_entries (
    run_id, connection_id, owner_id, per_connection_sequence_number,
    occurred_at, event_type, connection_entity_type, connection_entity_id,
    presentment_amount, presentment_currency, base_currency_amount,
    exchange_rate, exchange_rate_source, vat_rate,
    receivable_id, credit_note_number,
    business_partner_name, business_partner_country, business_partner_vat_id,
    event_description, debit_account, credit_account, pdf_path,
    service_period_start, service_period_end, presentment_net_amount, expires_at
  )
  with postings as (
    -- Billing documents. The debit side is always the receivable and the
    -- sign carries the direction, so only the credit side is decided here:
    -- from the line where the line itself names a position (a multi-purpose
    -- voucher, a marketplace-liable supply), from the document otherwise.
    select
      d.run_id, d.connection_id, d.owner_id,
      d.occurred_at, d.entity_rank, d.tie_break,
      d.source_event_type as order_event_type, l.line_index,
      d.source_event_type as event_type,
      public.journal_connection_entity_type(d.source, d.source_entity_type) as connection_entity_type,
      d.source_entity_id as connection_entity_id,
      l.presentment_amount, d.presentment_currency, l.base_currency_amount,
      d.exchange_rate, d.exchange_rate_source, l.vat_rate,
      d.receivable_id, d.credit_note_number,
      d.business_partner_name, d.business_partner_country, d.business_partner_vat_id,
      d.event_description,
      'accounts_receivable'::text as debit_account,
      (case l.line_kind
         when 'gift_card'              then 'gift_card_liability'
         when 'marketplace_liable_vat' then 'revenue_marketplace_liable_vat'
         else case d.document_kind
                when 'sale'        then 'revenue'
                when 'sale_void'   then 'voided_revenue'
                when 'refund'      then 'credit_notes'
                when 'refund_void' then 'voided_credit_notes'
              end
       end)::text as credit_account,
      d.pdf_path,
      l.service_period_start, l.service_period_end, l.presentment_net_amount
    from public.billing_lines l
    join public.billing_documents d
      on  d.run_id             = l.run_id
      and d.connection_id      = l.connection_id
      and d.source_entity_type = l.source_entity_type
      and d.source_entity_id   = l.source_entity_id
      and d.document_kind      = l.document_kind
    where d.run_id = p_run_id and d.connection_id = p_connection_id
      and d.occurred_at >= p_from and d.occurred_at < p_to

    union all

    -- Balance movements. The anchor is the processor's own clearing account
    -- and the classification names the counter side. A key no chart of
    -- accounts defines is caught by the check constraints of journal_entries.
    select
      b.run_id, b.connection_id, b.owner_id,
      b.occurred_at, b.entity_rank, b.tie_break,
      public.balance_transaction_event_type(b.source, b.source_transaction_type, 0),
      b.line_index,
      public.balance_transaction_event_type(b.source, b.source_transaction_type, b.line_index),
      public.journal_connection_entity_type(b.source, 'balance_transaction'),
      b.source_entity_id,
      b.presentment_amount, b.presentment_currency, b.base_currency_amount,
      b.exchange_rate, b.exchange_rate_source, null::numeric,
      b.receivable_id, null::text,
      b.business_partner_name, b.business_partner_country, b.business_partner_vat_id,
      b.event_description,
      (b.source || '_balance')::text,
      (case b.transaction_kind
         when 'receivable_settlement' then 'accounts_receivable'
         when 'fee'                   then b.source || '_fees'
         when 'payout_transfer'       then 'transfer_' || b.source || '_payouts'
         when 'topup_transfer'        then 'transfer_' || b.source || '_topups'
         when 'reserved_funds'        then b.source || '_reserved_funds'
         when 'financing_liability'   then b.source || '_financing_liabilities'
         when 'contribution'          then 'contributions'
         else                              'needs_clarification'
       end)::text,
      null::text,
      null::timestamptz, null::timestamptz, null::bigint
    from public.balance_transactions b
    where b.run_id = p_run_id and b.connection_id = p_connection_id
      and b.occurred_at >= p_from and b.occurred_at < p_to
  ),
  postable as (
    -- A posting worth nothing is not a posting (a free trial line, a
    -- zero-rated zero-base line). Dropping them here keeps the numbering free
    -- of gaps.
    select * from postings where presentment_amount <> 0
  )
  select
    p.run_id, p.connection_id, p.owner_id,
    v_offset + (row_number() over (
      order by p.occurred_at, p.entity_rank, p.tie_break, p.order_event_type, p.line_index))::integer,
    p.occurred_at, p.event_type, p.connection_entity_type, p.connection_entity_id,
    p.presentment_amount, p.presentment_currency, p.base_currency_amount,
    p.exchange_rate, p.exchange_rate_source, p.vat_rate,
    p.receivable_id, p.credit_note_number,
    p.business_partner_name, p.business_partner_country, p.business_partner_vat_id,
    p.event_description,
    -- A receivable posting nobody can match to a receivable can't be cleared,
    -- so it goes to needs_clarification for manual processing instead.
    (case when p.debit_account = 'accounts_receivable' and nullif(btrim(p.receivable_id), '') is null
          then 'needs_clarification' else p.debit_account end)::text,
    (case when p.credit_account = 'accounts_receivable' and nullif(btrim(p.receivable_id), '') is null
          then 'needs_clarification' else p.credit_account end)::text,
    p.pdf_path,
    p.service_period_start, p.service_period_end, p.presentment_net_amount,
    v_expires
  from postable p;

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- Stripe normaliser
-- ---------------------------------------------------------------------------

-- Normalises the Stripe data of one connection for [p_from, p_to), a part of
-- the run's window: invoices finalised or voided and credit notes issued or
-- voided in it become billing documents and lines; balance transactions
-- created in it (and inside the run's period) become balance transactions
-- with their fees. Repeating it for the same range replaces what it wrote.
create function public.normalize_stripe(p_run_id uuid, p_connection_id uuid, p_from timestamptz, p_to timestamptz)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_run     public.journal_runs;
  v_expires timestamptz;
  v_base    text;
  v_bad     integer;
  v_count   integer;
begin
  select * into v_run from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;
  v_base := v_run.base_currency;
  v_expires := v_run.expires_at;

  -- Deleting the documents removes their lines through the cascade, so a
  -- repeat can't leave a stale line behind a fresh amount.
  delete from public.billing_documents d
   where d.run_id = p_run_id and d.connection_id = p_connection_id
     and d.source_entity_type in ('invoice', 'credit_note')
     and d.occurred_at >= p_from and d.occurred_at < p_to;

  -- Invoices: finalised (a sale) and voided (its reversal).
  insert into public.billing_documents (
    run_id, connection_id, owner_id, source, source_entity_type, source_entity_id,
    document_kind, source_event_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    receivable_id, business_partner_name, business_partner_country, business_partner_vat_id,
    event_description, pdf_path, expires_at
  )
  select
    p_run_id, i.connection_id, i.owner_id, 'stripe', 'invoice', i.stripe_id,
    i.document_kind, i.source_event_type, i.occurred_at, 1, i.stripe_id,
    upper(i.data ->> 'currency'),
    -- Stripe reports a void at the invoice's own positive total. This table
    -- signs by the effect on the receivable, so the void is negated.
    i.sgn * (i.data ->> 'total')::bigint,
    case when upper(i.data ->> 'currency') = v_base then i.sgn * (i.data ->> 'total')::bigint end,
    nullif(i.data ->> 'number', ''),
    nullif(i.data ->> 'customer_name', ''),
    -- Shipping before billing, because goods are taxed where they are
    -- delivered: the invoice's shipping details, then the customer's shipping
    -- address (the order the invoice PDF uses), then the billing address.
    coalesce(
      case when i.data -> 'shipping_details' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'shipping_details' -> 'address' ->> 'country') end,
      case when i.data -> 'customer_shipping' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'customer_shipping' -> 'address' ->> 'country') end,
      case when i.data -> 'customer_address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'customer_address' ->> 'country') end),
    i.customer_eu_vat_id,
    nullif(i.data ->> 'description', ''),
    -- Only the finalised invoice PDF is immutable enough to be the accounting
    -- document; Stripe regenerates credit note PDFs when they change.
    case when i.document_kind = 'sale' then nullif(i.pdf_path, '') end,
    v_expires
  from (
    select i.connection_id, i.owner_id, i.stripe_id, i.data, i.customer_eu_vat_id, i.pdf_path,
           'invoice.finalized' as source_event_type, i.finalized_at as occurred_at, 'sale' as document_kind, 1 as sgn
      from public.stripe_invoices i
     where i.connection_id = p_connection_id and i.finalized_at >= p_from and i.finalized_at < p_to
    union all
    select i.connection_id, i.owner_id, i.stripe_id, i.data, i.customer_eu_vat_id, i.pdf_path,
           'invoice.voided', i.voided_at, 'sale_void', -1
      from public.stripe_invoices i
     where i.connection_id = p_connection_id and i.voided_at >= p_from and i.voided_at < p_to
  ) as i;

  -- Credit notes: issued (a refund) and voided (its reversal).
  insert into public.billing_documents (
    run_id, connection_id, owner_id, source, source_entity_type, source_entity_id,
    document_kind, source_event_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    receivable_id, credit_note_number,
    business_partner_name, business_partner_country, business_partner_vat_id,
    event_description, expires_at
  )
  select
    p_run_id, c.connection_id, c.owner_id, 'stripe', 'credit_note', c.stripe_id,
    c.document_kind, c.source_event_type, c.occurred_at, 2, c.stripe_id,
    upper(c.data ->> 'currency'),
    c.sgn * (c.data ->> 'total')::bigint,
    case when upper(c.data ->> 'currency') = v_base then c.sgn * (c.data ->> 'total')::bigint end,
    nullif(i.data ->> 'number', ''),
    nullif(c.data ->> 'number', ''),
    nullif(i.data ->> 'customer_name', ''),
    coalesce(
      case when i.data -> 'shipping_details' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'shipping_details' -> 'address' ->> 'country') end,
      case when i.data -> 'customer_shipping' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'customer_shipping' -> 'address' ->> 'country') end,
      case when i.data -> 'customer_address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'customer_address' ->> 'country') end),
    i.customer_eu_vat_id,
    nullif(c.data ->> 'memo', ''),
    v_expires
  from (
    select n.connection_id, n.owner_id, n.stripe_id, n.data, n.invoice_id,
           'credit_note.issued' as source_event_type, n.created as occurred_at, 'refund' as document_kind, -1 as sgn
      from public.stripe_credit_notes n
     where n.connection_id = p_connection_id and n.created >= p_from and n.created < p_to
    union all
    select n.connection_id, n.owner_id, n.stripe_id, n.data, n.invoice_id,
           'credit_note.voided', n.voided_at, 'refund_void', 1
      from public.stripe_credit_notes n
     where n.connection_id = p_connection_id and n.voided_at >= p_from and n.voided_at < p_to
  ) as c
  left join public.stripe_invoices i
    on i.connection_id = c.connection_id and i.stripe_id = c.invoice_id;

  -- The documents just collected, with their Stripe data, for the checks and
  -- the lines below.
  create temporary table if not exists pg_temp.normalize_stripe_docs (
    source_entity_type text, source_entity_id text, document_kind text, presentment_currency text,
    f integer, doc jsonb, lines_has_more boolean, credited_invoice jsonb
  ) on commit drop;
  truncate pg_temp.normalize_stripe_docs;

  insert into pg_temp.normalize_stripe_docs
  select bd.source_entity_type, bd.source_entity_id, bd.document_kind, bd.presentment_currency,
         case when bd.document_kind in ('sale', 'refund_void') then 1 else -1 end,
         coalesce(i.data, c.data),
         coalesce(i.lines_has_more, c.lines_has_more, false),
         ci.data
    from public.billing_documents bd
    left join public.stripe_invoices i
      on bd.source_entity_type = 'invoice'
     and i.connection_id = bd.connection_id and i.stripe_id = bd.source_entity_id
    left join public.stripe_credit_notes c
      on bd.source_entity_type = 'credit_note'
     and c.connection_id = bd.connection_id and c.stripe_id = bd.source_entity_id
    left join public.stripe_invoices ci
      on bd.source_entity_type = 'credit_note'
     and ci.connection_id = bd.connection_id and ci.stripe_id = c.invoice_id
   where bd.run_id = p_run_id and bd.connection_id = p_connection_id
     and bd.source_entity_type in ('invoice', 'credit_note')
     and bd.occurred_at >= p_from and bd.occurred_at < p_to;

  -- Line items Stripe cut off are fetched by Stripe Sync - Details. Without
  -- them the lines can't add up.
  select count(*) into v_bad from pg_temp.normalize_stripe_docs d where d.lines_has_more;
  if v_bad > 0 then
    raise exception using errcode = 'FT131',
      message = format('stripe_lines_incomplete: connection %s: %s invoices or credit notes still have line items to fetch (run Stripe Sync - Details)',
                       p_connection_id, v_bad);
  end if;

  -- A line item, or a document's shipping, carrying more than one tax entry
  -- with a non-zero taxable amount has no single rate to book its net at.
  -- Entries with a zero taxable amount contribute nothing and are ignored.
  select count(*) into v_bad
    from pg_temp.normalize_stripe_docs d
   cross join lateral (
     select l.line -> 'taxes' as taxes
       from jsonb_array_elements(
              case when jsonb_typeof(d.doc -> 'lines' -> 'data') = 'array'
                   then d.doc -> 'lines' -> 'data' else '[]'::jsonb end) l(line)
     union all
     select d.doc -> 'shipping_cost' -> 'taxes'
   ) x
   where (select count(*)
            from jsonb_array_elements(
                   case when jsonb_typeof(x.taxes) = 'array' then x.taxes else '[]'::jsonb end) as tx(tax)
           where coalesce((tx.tax ->> 'taxable_amount')::bigint, 0) <> 0) > 1;
  if v_bad > 0 then
    raise exception using errcode = 'FT132',
      message = format('stripe_multiple_tax_rates: connection %s: %s line items or shipping costs carry more than one tax rate on a non-zero base',
                       p_connection_id, v_bad);
  end if;

  -- Shipping that carries tax but no tax entry naming its rate (shipping
  -- taxes are only returned when the sync expands them). Booking it at rate 0
  -- would misstate the VAT.
  select count(*) into v_bad
    from pg_temp.normalize_stripe_docs d
   cross join lateral (select d.doc -> 'shipping_cost' as sc) s
   where jsonb_typeof(s.sc) = 'object'
     and coalesce((s.sc ->> 'amount_tax')::bigint, 0) <> 0
     and not exists (
       select 1
         from jsonb_array_elements(
                case when jsonb_typeof(s.sc -> 'taxes') = 'array' then s.sc -> 'taxes' else '[]'::jsonb end) as tx(tax)
        where coalesce((tx.tax ->> 'taxable_amount')::bigint, 0) <> 0);
  if v_bad > 0 then
    raise exception using errcode = 'FT133',
      message = format('stripe_shipping_tax_rate_missing: connection %s: %s documents carry shipping tax without the tax rate that produced it',
                       p_connection_id, v_bad);
  end if;

  -- Lines. One per document, tax rate and service period, from Stripe's line
  -- items plus the document's shipping:
  --
  --   net   = amount - sum(pretax_credit_amounts) - sum(taxes with tax_behavior inclusive)
  --   gross = net + sum(all taxes of the line)
  --
  -- pretax_credit_amounts already holds the discounts, so discount_amounts is
  -- not read. Only inclusive taxes are subtracted, because exclusive taxes are
  -- not part of amount. taxable_amount is never read for amounts: on
  -- inclusive-tax lines taxable_amount + tax can be a cent off the line's own
  -- amount, and taking gross from the amount keeps every document exact.
  --
  -- The rate is that of the line's one tax entry with a non-zero taxable
  -- amount, or 0 if there is none. A credit note line takes the service period
  -- of the invoice line it credits, or none if that invoice isn't stored.
  -- Zero-length periods (one-off items) are stored as no period. Shipping is
  -- its own line without a period: gross amount_total, net amount_total -
  -- amount_tax, whatever the tax behaviour.
  --
  -- Every jsonb_array_elements has an explicit column alias: its output column
  -- is named value, so a bare alias could resolve to a column of an outer
  -- query and turn an inner sum() into an aggregate of the outer one.
  --
  -- Everything is signed like the document, so a void or credit note is
  -- negative.
  insert into public.billing_lines (
    run_id, connection_id, owner_id, source_entity_type, source_entity_id, document_kind,
    line_index, line_kind, presentment_amount, base_currency_amount, vat_rate,
    service_period_start, service_period_end, presentment_net_amount, expires_at
  )
  with items as (
    select
      d.source_entity_type, d.source_entity_id, d.document_kind, d.presentment_currency, d.f,
      li.ord, li.line,
      case when jsonb_typeof(li.line -> 'taxes') = 'array' then li.line -> 'taxes' else '[]'::jsonb end as taxes,
      case d.source_entity_type
        when 'invoice' then li.line -> 'period'
        else (select il.line -> 'period'
                from jsonb_array_elements(
                       case when jsonb_typeof(d.credited_invoice -> 'lines' -> 'data') = 'array'
                            then d.credited_invoice -> 'lines' -> 'data' else '[]'::jsonb end) as il(line)
               where il.line ->> 'id' = li.line ->> 'invoice_line_item'
               limit 1)
      end as period
    from pg_temp.normalize_stripe_docs d
    cross join lateral jsonb_array_elements(
      case when jsonb_typeof(d.doc -> 'lines' -> 'data') = 'array'
           then d.doc -> 'lines' -> 'data' else '[]'::jsonb end) with ordinality as li(line, ord)
  ),
  raw as (
    select
      it.source_entity_type, it.source_entity_id, it.document_kind, it.presentment_currency, it.f,
      it.ord as src_ord,
      (it.line ->> 'amount')::bigint
        - coalesce((select sum((pc.credit ->> 'amount')::bigint)
                      from jsonb_array_elements(
                             case when jsonb_typeof(it.line -> 'pretax_credit_amounts') = 'array'
                                  then it.line -> 'pretax_credit_amounts' else '[]'::jsonb end) as pc(credit)), 0)
        - coalesce((select sum((tx.tax ->> 'amount')::bigint)
                      from jsonb_array_elements(it.taxes) as tx(tax)
                     where tx.tax ->> 'tax_behavior' = 'inclusive'), 0) as net,
      coalesce((select sum((tx.tax ->> 'amount')::bigint) from jsonb_array_elements(it.taxes) as tx(tax)), 0) as tax,
      rt.entry is not null as has_tax,
      case when rt.entry is null then 0 else (nullif(tr.data ->> 'percentage', ''))::numeric end as vat_rate,
      case when pe.e > pe.s then pe.s end as service_period_start,
      case when pe.e > pe.s then pe.e end as service_period_end
    from items it
    left join lateral (
      select tx.tax as entry from jsonb_array_elements(it.taxes) as tx(tax)
       where coalesce((tx.tax ->> 'taxable_amount')::bigint, 0) <> 0
       limit 1
    ) rt on true
    left join public.stripe_tax_rates tr
      on tr.connection_id = p_connection_id
     and tr.stripe_id = rt.entry -> 'tax_rate_details' ->> 'tax_rate'
    cross join lateral (
      select public.stripe_time(it.period ->> 'start') as s,
             public.stripe_time(it.period ->> 'end') as e
    ) pe

    union all

    select
      d.source_entity_type, d.source_entity_id, d.document_kind, d.presentment_currency, d.f,
      null::bigint,
      (s.sc ->> 'amount_total')::bigint - coalesce((s.sc ->> 'amount_tax')::bigint, 0),
      coalesce((s.sc ->> 'amount_tax')::bigint, 0),
      st.entry is not null,
      case when st.entry is null then 0 else (nullif(st.entry -> 'rate' ->> 'percentage', ''))::numeric end,
      null::timestamptz,
      null::timestamptz
    from pg_temp.normalize_stripe_docs d
    cross join lateral (select d.doc -> 'shipping_cost' as sc) s
    left join lateral (
      select tx.tax as entry
        from jsonb_array_elements(
               case when jsonb_typeof(s.sc -> 'taxes') = 'array' then s.sc -> 'taxes' else '[]'::jsonb end) as tx(tax)
       where coalesce((tx.tax ->> 'taxable_amount')::bigint, 0) <> 0
       limit 1
    ) st on true
    where jsonb_typeof(s.sc) = 'object'
      and coalesce((s.sc ->> 'amount_total')::bigint, 0) <> 0
  ),
  grouped as (
    select
      source_entity_type, source_entity_id, document_kind, presentment_currency, f,
      vat_rate, service_period_start, service_period_end,
      bool_or(has_tax)       as has_tax,
      sum(net)::bigint       as net,
      sum(net + tax)::bigint as gross,
      min(src_ord)           as first_ord
    from raw
    group by source_entity_type, source_entity_id, document_kind, presentment_currency, f,
             vat_rate, service_period_start, service_period_end
  )
  select
    p_run_id, p_connection_id, v_run.owner_id,
    g.source_entity_type, g.source_entity_id, g.document_kind,
    -- Taxed lines first, then by service period. Only the order inside a
    -- document matters: it orders the document's journal entries.
    (row_number() over (
       partition by g.source_entity_type, g.source_entity_id, g.document_kind
       order by g.has_tax desc, g.service_period_start nulls last, g.service_period_end,
                g.vat_rate nulls last, g.first_ord nulls last))::integer,
    case when g.has_tax then 'tax_line' else 'untaxed' end,
    g.f * g.gross,
    case when g.presentment_currency = v_base then g.f * g.gross end,
    g.vat_rate,
    g.service_period_start, g.service_period_end,
    g.f * g.net,
    v_expires
  from grouped g;

  -- The lines' nets must add up to Stripe's total_excluding_tax. A departure
  -- means a line shape the formulas above don't cover. The gross side is
  -- checked against the total by journal_write_entries.
  select count(*) into v_bad
    from pg_temp.normalize_stripe_docs d
   cross join lateral (
     select coalesce(sum(l.presentment_net_amount), 0) as net
       from public.billing_lines l
      where l.run_id = p_run_id and l.connection_id = p_connection_id
        and l.source_entity_type = d.source_entity_type and l.source_entity_id = d.source_entity_id
        and l.document_kind = d.document_kind
   ) n
   where n.net is distinct from d.f * (d.doc ->> 'total_excluding_tax')::bigint;
  if v_bad > 0 then
    raise exception using errcode = 'FT134',
      message = format('stripe_net_mismatch: connection %s: %s documents whose line nets do not add up to total_excluding_tax',
                       p_connection_id, v_bad);
  end if;

  -- Balance transactions and their fees, only inside the run's period.
  delete from public.balance_transactions b
   where b.run_id = p_run_id and b.connection_id = p_connection_id
     and b.occurred_at >= p_from and b.occurred_at < p_to;

  insert into public.balance_transactions (
    run_id, connection_id, owner_id, source, source_entity_id, line_index,
    transaction_kind, source_transaction_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    exchange_rate, exchange_rate_source,
    receivable_id, business_partner_name, business_partner_country, business_partner_vat_id,
    event_description, expires_at
  )
  select
    p_run_id, b.connection_id, b.owner_id, 'stripe', b.stripe_id, 0,
    public.stripe_balance_transaction_kind(rc.category), rc.category,
    b.created, 3,
    -- Oldest first, then by id within a second.
    lpad(extract(epoch from b.created)::bigint::text, 12, '0') || b.stripe_id,
    -- The charge's or refund's own currency and amount when it differs from
    -- the balance currency; the balance amount otherwise.
    upper(coalesce(nullif(src.currency, b.data ->> 'currency'), b.data ->> 'currency')),
    case
      when src.currency is not null and src.currency <> (b.data ->> 'currency') and src.amount is not null
      then case when (b.data ->> 'amount')::bigint < 0 then -abs(src.amount) else abs(src.amount) end
      else (b.data ->> 'amount')::bigint
    end,
    case when upper(b.data ->> 'currency') = v_base then (b.data ->> 'amount')::bigint end,
    (nullif(b.data ->> 'exchange_rate', ''))::numeric,
    case when nullif(b.data ->> 'exchange_rate', '') is not null then 'stripe' end,
    nullif(i.data ->> 'number', ''),
    -- The invoice names the counterparty when there is one. Otherwise the
    -- charge does: a name before an email, the payer's own details before the
    -- receipt address.
    coalesce(
      nullif(i.data ->> 'customer_name', ''),
      nullif(btrim(ch.charge -> 'billing_details' ->> 'name'), ''),
      nullif(btrim(ch.charge -> 'payment_method_details' -> 'paypal' ->> 'payer_name'), ''),
      nullif(btrim(ch.charge -> 'billing_details' ->> 'email'), ''),
      nullif(btrim(ch.charge -> 'payment_method_details' -> 'paypal' ->> 'payer_email'), ''),
      nullif(btrim(ch.charge ->> 'receipt_email'), '')),
    -- The invoice before the charge, as for the name; within each, shipping
    -- before billing.
    coalesce(
      case when i.data -> 'shipping_details' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'shipping_details' -> 'address' ->> 'country') end,
      case when i.data -> 'customer_shipping' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'customer_shipping' -> 'address' ->> 'country') end,
      case when i.data -> 'customer_address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(i.data -> 'customer_address' ->> 'country') end,
      case when ch.charge -> 'shipping' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(ch.charge -> 'shipping' -> 'address' ->> 'country') end,
      case when ch.charge -> 'billing_details' -> 'address' ->> 'country' ~ '^[A-Za-z]{2}$'
           then upper(ch.charge -> 'billing_details' -> 'address' ->> 'country') end),
    i.customer_eu_vat_id,
    nullif(b.data ->> 'description', ''),
    v_expires
  from public.stripe_balance_transactions b
  cross join lateral (
    select coalesce(nullif(b.data ->> 'reporting_category', ''), 'unknown') as category
  ) rc
  cross join lateral (
    select case when jsonb_typeof(b.data -> 'source') = 'object' then nullif(b.data -> 'source' ->> 'currency', '') end as currency,
           case when jsonb_typeof(b.data -> 'source') = 'object' then (nullif(b.data -> 'source' ->> 'amount', ''))::bigint end as amount
  ) src
  left join lateral (
    select ip.invoice_id
      from public.stripe_invoice_payments ip
     where ip.connection_id = b.connection_id
       and ip.payment_intent_id = b.payment_intent_id
     order by ip.created, ip.stripe_id
     limit 1
  ) pay on b.payment_intent_id is not null
  left join public.stripe_invoices i
    on i.connection_id = b.connection_id and i.stripe_id = pay.invoice_id
  -- The charge behind the transaction, for the counterparty fallback. A
  -- refund's source carries no billing details, so it is resolved to the
  -- charge's own balance transaction through the shared payment intent, the
  -- oldest charge winning.
  left join lateral (
    select case b.data -> 'source' ->> 'object'
             when 'charge' then b.data -> 'source'
             when 'refund' then (
               select c.data -> 'source'
                 from public.stripe_balance_transactions c
                where c.connection_id = b.connection_id
                  and b.payment_intent_id is not null
                  and c.payment_intent_id = b.payment_intent_id
                  and c.data -> 'source' ->> 'object' = 'charge'
                order by c.created, c.stripe_id
                limit 1)
           end as charge
  ) ch on true
  where b.connection_id = p_connection_id
    and b.created >= greatest(p_from, v_run.period_start)
    and b.created < least(p_to, v_run.period_end);

  -- Fees, one row each beside the transaction at line 0. A fee is owed by the
  -- business to the processor, so these rows carry no attribution.
  insert into public.balance_transactions (
    run_id, connection_id, owner_id, source, source_entity_id, line_index,
    transaction_kind, source_transaction_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    exchange_rate, exchange_rate_source, event_description, expires_at
  )
  select
    t.run_id, t.connection_id, t.owner_id, 'stripe', t.source_entity_id, f.ord::integer,
    'fee', t.source_transaction_type, t.occurred_at, t.entity_rank, t.tie_break,
    fc.currency,
    -(f.fee ->> 'amount')::bigint,
    case when fc.currency = v_base then -(f.fee ->> 'amount')::bigint end,
    -- A fee is charged in the balance's settlement currency, which need not
    -- be the transaction's. A rate that prices one doesn't price the other, so
    -- it is carried only where the currencies agree.
    case when fc.currency = t.presentment_currency then t.exchange_rate end,
    case when fc.currency = t.presentment_currency then t.exchange_rate_source end,
    nullif(f.fee ->> 'description', ''),
    v_expires
  from public.balance_transactions t
  join public.stripe_balance_transactions b
    on b.connection_id = t.connection_id and b.stripe_id = t.source_entity_id
  cross join lateral jsonb_array_elements(
    case when jsonb_typeof(b.data -> 'fee_details') = 'array' then b.data -> 'fee_details' else '[]'::jsonb end)
    with ordinality as f(fee, ord)
  cross join lateral (
    select upper(coalesce(nullif(f.fee ->> 'currency', ''), b.data ->> 'currency')) as currency
  ) fc
  where t.run_id = p_run_id and t.connection_id = p_connection_id
    and t.source = 'stripe' and t.line_index = 0
    and t.occurred_at >= p_from and t.occurred_at < p_to;

  select count(*) into v_count
    from pg_temp.normalize_stripe_docs;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- Clean-up (ground rules 5): journal runs are expiring. Purge Expired deletes
-- expired runs, Delete All deletes all of them, and their rows go with them.
-- ---------------------------------------------------------------------------

create or replace function public.data_purge_expired()
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
  v_runs  integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.zip_job_members m where m.expires_at <= now();
  delete from public.zip_jobs j where j.expires_at <= now();
  get diagnostics v_count = row_count;
  delete from public.journal_runs r where r.expires_at <= now();
  get diagnostics v_runs = row_count;
  return v_count + v_runs;
end;
$$;

-- Journal rows can be many, so they are deleted in batches before the raw rows.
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
  delete from public.sync_coverage s where s.owner_id = (select auth.uid());
  delete from public.connections c where c.owner_id = (select auth.uid());
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------

revoke execute on function
  public.stripe_eu_vat_id(jsonb),
  public.stripe_time(text),
  public.currency_minor_unit_scale(text),
  public.stripe_balance_transaction_kind(text),
  public.balance_transaction_event_type(text, text, integer),
  public.journal_connection_entity_type(text, text),
  public.journal_runs_limit(),
  public.journal_run_summary(uuid),
  public.journal_run_create(timestamptz, timestamptz, uuid[], text),
  public.journal_run_step(uuid),
  public.journal_write_entries(uuid, uuid, timestamptz, timestamptz),
  public.normalize_stripe(uuid, uuid, timestamptz, timestamptz)
from public, anon;

grant execute on function
  public.stripe_eu_vat_id(jsonb),
  public.stripe_time(text),
  public.currency_minor_unit_scale(text),
  public.stripe_balance_transaction_kind(text),
  public.balance_transaction_event_type(text, text, integer),
  public.journal_connection_entity_type(text, text),
  public.journal_run_summary(uuid),
  public.journal_run_create(timestamptz, timestamptz, uuid[], text),
  public.journal_run_step(uuid),
  public.journal_write_entries(uuid, uuid, timestamptz, timestamptz),
  public.normalize_stripe(uuid, uuid, timestamptz, timestamptz)
to authenticated;
