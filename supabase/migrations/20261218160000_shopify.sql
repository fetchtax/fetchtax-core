-- Shopify sync and the Shopify normaliser (docs/adapters/shopify.md,
-- docs/journal.md).
--
-- shopify_orders, shopify_agreements, shopify_sales, shopify_sale_taxes
--                      the orders updated in a period with their sales
--                      agreements, sales and tax lines, verbatim in `data`,
--                      loaded from the JSONL file of a Shopify bulk operation
--                      by Shopify Sync - Orders
-- shopify_balance_transactions
--                      Shopify Payments balance transactions, written by
--                      Shopify Sync - Balance Transactions
-- shopify_order_transactions
--                      the order transactions that balance transactions refer
--                      to, for their presentment amount and settlement rate,
--                      written by Shopify Sync - Order Transactions
-- shopify_bulk_operations
--                      the bulk operations Shopify Sync - Orders started, with
--                      how far their file is loaded: a bulk operation runs for
--                      minutes, so the workflow submits it, checks it and loads
--                      its file in steps across calls (ground rules 2.7)
--
-- Data categories (ground rules 4): all persistent.
--
-- Limits (ground rules 4.5-4.7), each with its own name:
--   <table>_data_size_limit          one object is at most 64 KiB as text
--   <table>_per_connection_limit     at most 1,000,000 rows per table and
--                                    connection: FT150 orders, FT151
--                                    agreements, FT152 sales, FT153 sale taxes,
--                                    FT154 balance transactions, FT155 order
--                                    transactions
--   shopify_bulk_operations_per_connection_limit
--                                    at most 10,000 bulk operations per
--                                    connection (FT156)
--   shopify_bulk_file_limit          a bulk operation's file is at most 2 GiB
--                                    (FT158)
--   shopify_bulk_chunk_limit         one load step is at most 4 MiB of the
--                                    file (FT159)
--
-- Errors, each with its own code:
--   FT157  shopify_bulk_operation_failed  the bulk operation of a range failed
--                                         three times within a day
--   FT159  shopify_bulk_load_invalid      a load step that doesn't continue
--                                         where the last one ended
--   FT160  shopify_sale_currency_mismatch a sale in another currency than its
--                                         order's presentment currency
--   FT161  shopify_agreement_type_unknown an agreement type the normaliser
--                                         doesn't map
--   FT162  shopify_multiple_tax_lines     a sale with more than one tax line
--   FT163  shopify_bulk_submit_refused    Shopify refused to start the bulk
--                                         operation (its userErrors)

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Shopify's timestamps are ISO 8601 (2026-01-31T23:59:59Z), the same shape
-- paypal_timestamp parses by hand, because a text to timestamptz cast is not
-- immutable and generated columns need an immutable expression.
create function public.shopify_timestamp(p_value text)
returns timestamptz
language sql
immutable
strict
parallel safe
set search_path = ''
as $$
  select public.paypal_timestamp(p_value)
$$;

-- A Shopify MoneyV2 object ({amount, currencyCode}) in minor units.
create function public.shopify_money_minor(p_money jsonb)
returns bigint
language sql
immutable
parallel safe
set search_path = ''
as $$
  select case
    when p_money is null or jsonb_typeof(p_money) <> 'object' then null
    when nullif(p_money ->> 'amount', '') is null then null
    else round((p_money ->> 'amount')::numeric * public.currency_minor_unit_scale(p_money ->> 'currencyCode'))::bigint
  end;
$$;

-- The number of a Shopify id: 123 of gid://shopify/OrderTransaction/123 (also
-- with a query string) or of a bare 123.
create function public.shopify_id_number(p_value text)
returns bigint
language sql
immutable
parallel safe
set search_path = ''
as $$
  select (substring(p_value from '(\d{1,18})(?:\?.*)?$'))::bigint
$$;

-- Classifies a Shopify Payments balance transaction by its type.
create function public.shopify_balance_transaction_kind(p_type text)
returns text
language sql
immutable
security invoker
set search_path = ''
as $$
  select (case upper(coalesce(p_type, ''))
    when 'CHARGE'                              then 'receivable_settlement'
    when 'CHARGE_ADJUSTMENT'                   then 'receivable_settlement'
    when 'REFUND'                              then 'receivable_settlement'
    when 'REFUND_ADJUSTMENT'                   then 'receivable_settlement'
    when 'REFUND_FAILURE'                      then 'receivable_settlement'
    when 'DISPUTE_WITHDRAWAL'                  then 'receivable_settlement'
    when 'DISPUTE_REVERSAL'                    then 'receivable_settlement'
    when 'TRANSFER'                            then 'payout_transfer'
    when 'TRANSFER_CANCEL'                     then 'payout_transfer'
    when 'TRANSFER_FAILURE'                    then 'payout_transfer'
    when 'TRANSFER_REFUND'                     then 'payout_transfer'
    when 'RESERVED_FUNDS'                      then 'reserved_funds'
    when 'RESERVED_FUNDS_REVERSAL'             then 'reserved_funds'
    when 'RESERVED_FUNDS_WITHDRAWAL'           then 'reserved_funds'
    when 'RISK_WITHDRAWAL'                     then 'reserved_funds'
    when 'RISK_REVERSAL'                       then 'reserved_funds'
    when 'CHARGEBACK_HOLD'                     then 'reserved_funds'
    when 'CHARGEBACK_HOLD_RELEASE'             then 'reserved_funds'
    when 'STRIPE_FEE'                          then 'fee'
    when 'CHARGEBACK_FEE'                      then 'fee'
    when 'CHARGEBACK_FEE_REFUND'               then 'fee'
    when 'REFERRAL_FEE'                        then 'fee'
    when 'REFERRAL_FEE_TAX'                    then 'fee'
    when 'APPLICATION_FEE_REFUND'              then 'fee'
    when 'ACH_BANK_FAILURE_DEBIT_FEE'          then 'fee'
    when 'ACH_BANK_FAILURE_DEBIT_REVERSAL_FEE' then 'fee'
    when 'MARKETPLACE_FEE_CREDIT'              then 'fee'
    when 'MARKETPLACE_FEE_CREDIT_REVERSAL'     then 'fee'
    else 'unclassified'
  end)::text;
$$;

-- ---------------------------------------------------------------------------
-- shopify_orders
-- ---------------------------------------------------------------------------

create table public.shopify_orders (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  shopify_gid      text generated always as (data ->> 'id') stored,
  order_name       text generated always as (nullif(data ->> 'name', '')) stored,
  created_at       timestamptz generated always as (public.shopify_timestamp(data ->> 'createdAt')) stored,
  processed_at     timestamptz generated always as (public.shopify_timestamp(data ->> 'processedAt')) stored,
  updated_at       timestamptz generated always as (public.shopify_timestamp(data ->> 'updatedAt')) stored,
  presentment_currency text generated always as (nullif(data ->> 'presentmentCurrencyCode', '')) stored,
  is_test          boolean generated always as (coalesce((data ->> 'test')::boolean, false)) stored,
  billing_country  text generated always as (nullif(data -> 'billingAddress' ->> 'countryCodeV2', '')) stored,
  shipping_country text generated always as (nullif(data -> 'shippingAddress' ->> 'countryCodeV2', '')) stored,
  customer_name    text generated always as (coalesce(nullif(data -> 'billingAddress' ->> 'name', ''),
                                                      nullif(data -> 'customer' ->> 'displayName', ''))) stored,
  customer_vat_id  text generated always as (nullif(data -> 'purchasingEntity' -> 'location' ->> 'taxRegistrationId', '')) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, shopify_gid),
  constraint shopify_orders_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_orders_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.shopify_orders is
  'category: persistent. Shopify orders, verbatim in data, as the Orders bulk export lists them (without their agreements, which are rows of shopify_agreements).';

create index shopify_orders_owner_idx on public.shopify_orders (owner_id);

create function public.shopify_orders_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.shopify_orders t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT150',
      message = 'shopify_orders_per_connection_limit: a connection has at most 1,000,000 rows in shopify_orders';
  end if;
  return null;
end;
$$;

create trigger shopify_orders_limit
  after insert on public.shopify_orders
  referencing new table as new_rows
  for each statement execute function public.shopify_orders_limit();

alter table public.shopify_orders enable row level security;

create policy shopify_orders_select on public.shopify_orders
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_orders_insert on public.shopify_orders
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_orders_update on public.shopify_orders
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_orders_delete on public.shopify_orders
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_orders from anon, authenticated;
grant select, insert, update, delete on public.shopify_orders to authenticated;
revoke execute on function public.shopify_orders_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- shopify_agreements
-- ---------------------------------------------------------------------------

create table public.shopify_agreements (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  shopify_gid      text generated always as (data ->> 'id') stored,
  order_gid        text generated always as (nullif(data ->> '__parentId', '')) stored,
  agreement_type   text generated always as (nullif(data ->> '__typename', '')) stored,
  happened_at      timestamptz generated always as (public.shopify_timestamp(data ->> 'happenedAt')) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, shopify_gid),
  constraint shopify_agreements_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_agreements_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.shopify_agreements is
  'category: persistent. Sales agreements of Shopify orders (order, edit, refund, return), verbatim in data; __parentId is the order.';

create index shopify_agreements_owner_idx on public.shopify_agreements (owner_id);

create function public.shopify_agreements_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.shopify_agreements t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT151',
      message = 'shopify_agreements_per_connection_limit: a connection has at most 1,000,000 rows in shopify_agreements';
  end if;
  return null;
end;
$$;

create trigger shopify_agreements_limit
  after insert on public.shopify_agreements
  referencing new table as new_rows
  for each statement execute function public.shopify_agreements_limit();

alter table public.shopify_agreements enable row level security;

create policy shopify_agreements_select on public.shopify_agreements
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_agreements_insert on public.shopify_agreements
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_agreements_update on public.shopify_agreements
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_agreements_delete on public.shopify_agreements
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_agreements from anon, authenticated;
grant select, insert, update, delete on public.shopify_agreements to authenticated;
revoke execute on function public.shopify_agreements_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- shopify_sales
-- ---------------------------------------------------------------------------

create table public.shopify_sales (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  shopify_gid      text generated always as (data ->> 'id') stored,
  agreement_gid    text generated always as (nullif(data ->> '__parentId', '')) stored,
  sale_type        text generated always as (nullif(data ->> '__typename', '')) stored,
  currency         text generated always as (nullif(data -> 'totalAmount' -> 'presentmentMoney' ->> 'currencyCode', '')) stored,
  total_amount_minor bigint generated always as (public.shopify_money_minor(data -> 'totalAmount' -> 'presentmentMoney')) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, shopify_gid),
  constraint shopify_sales_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_sales_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.shopify_sales is
  'category: persistent. Sales of Shopify agreements, verbatim in data; __parentId is the agreement. Their taxes are rows of shopify_sale_taxes.';

create index shopify_sales_owner_idx on public.shopify_sales (owner_id);

create function public.shopify_sales_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.shopify_sales t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT152',
      message = 'shopify_sales_per_connection_limit: a connection has at most 1,000,000 rows in shopify_sales';
  end if;
  return null;
end;
$$;

create trigger shopify_sales_limit
  after insert on public.shopify_sales
  referencing new table as new_rows
  for each statement execute function public.shopify_sales_limit();

alter table public.shopify_sales enable row level security;

create policy shopify_sales_select on public.shopify_sales
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_sales_insert on public.shopify_sales
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_sales_update on public.shopify_sales
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_sales_delete on public.shopify_sales
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_sales from anon, authenticated;
grant select, insert, update, delete on public.shopify_sales to authenticated;
revoke execute on function public.shopify_sales_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- shopify_sale_taxes
-- ---------------------------------------------------------------------------

create table public.shopify_sale_taxes (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  shopify_gid      text generated always as (data ->> 'id') stored,
  sale_gid         text generated always as (nullif(data ->> '__parentId', '')) stored,
  currency         text generated always as (nullif(data -> 'amount' -> 'presentmentMoney' ->> 'currencyCode', '')) stored,
  tax_amount_minor bigint generated always as (public.shopify_money_minor(data -> 'amount' -> 'presentmentMoney')) stored,
  rate_percentage  numeric generated always as ((nullif(data -> 'taxLine' ->> 'ratePercentage', ''))::numeric) stored,
  channel_liable   boolean generated always as (coalesce((data -> 'taxLine' ->> 'channelLiable')::boolean, false)) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, shopify_gid),
  constraint shopify_sale_taxes_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_sale_taxes_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.shopify_sale_taxes is
  'category: persistent. Tax lines of Shopify sales, verbatim in data; __parentId is the sale.';

create index shopify_sale_taxes_owner_idx on public.shopify_sale_taxes (owner_id);

create function public.shopify_sale_taxes_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.shopify_sale_taxes t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT153',
      message = 'shopify_sale_taxes_per_connection_limit: a connection has at most 1,000,000 rows in shopify_sale_taxes';
  end if;
  return null;
end;
$$;

create trigger shopify_sale_taxes_limit
  after insert on public.shopify_sale_taxes
  referencing new table as new_rows
  for each statement execute function public.shopify_sale_taxes_limit();

alter table public.shopify_sale_taxes enable row level security;

create policy shopify_sale_taxes_select on public.shopify_sale_taxes
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_sale_taxes_insert on public.shopify_sale_taxes
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_sale_taxes_update on public.shopify_sale_taxes
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_sale_taxes_delete on public.shopify_sale_taxes
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_sale_taxes from anon, authenticated;
grant select, insert, update, delete on public.shopify_sale_taxes to authenticated;
revoke execute on function public.shopify_sale_taxes_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- shopify_balance_transactions
-- ---------------------------------------------------------------------------

create table public.shopify_balance_transactions (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  shopify_gid      text generated always as (data ->> 'id') stored,
  transaction_type text generated always as (nullif(data ->> 'type', '')) stored,
  transaction_date timestamptz generated always as (public.shopify_timestamp(data ->> 'transactionDate')) stored,
  currency         text generated always as (nullif(data -> 'amount' ->> 'currencyCode', '')) stored,
  amount_minor     bigint generated always as (public.shopify_money_minor(data -> 'amount')) stored,
  fee_minor        bigint generated always as (public.shopify_money_minor(data -> 'fee')) stored,
  is_test          boolean generated always as (coalesce((data ->> 'test')::boolean, false)) stored,
  associated_order_gid text generated always as (nullif(data -> 'associatedOrder' ->> 'id', '')) stored,
  source_order_transaction_id bigint generated always as (public.shopify_id_number(data ->> 'sourceOrderTransactionId')) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, shopify_gid),
  constraint shopify_balance_transactions_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_balance_transactions_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.shopify_balance_transactions is
  'category: persistent. Shopify Payments balance transactions, verbatim in data.';

create index shopify_balance_transactions_owner_idx on public.shopify_balance_transactions (owner_id);

create function public.shopify_balance_transactions_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.shopify_balance_transactions t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT154',
      message = 'shopify_balance_transactions_per_connection_limit: a connection has at most 1,000,000 rows in shopify_balance_transactions';
  end if;
  return null;
end;
$$;

create trigger shopify_balance_transactions_limit
  after insert on public.shopify_balance_transactions
  referencing new table as new_rows
  for each statement execute function public.shopify_balance_transactions_limit();

alter table public.shopify_balance_transactions enable row level security;

create policy shopify_balance_transactions_select on public.shopify_balance_transactions
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_balance_transactions_insert on public.shopify_balance_transactions
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_balance_transactions_update on public.shopify_balance_transactions
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_balance_transactions_delete on public.shopify_balance_transactions
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_balance_transactions from anon, authenticated;
grant select, insert, update, delete on public.shopify_balance_transactions to authenticated;
revoke execute on function public.shopify_balance_transactions_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- shopify_order_transactions
-- ---------------------------------------------------------------------------

create table public.shopify_order_transactions (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null,
  data             jsonb not null,
  shopify_gid      text generated always as (data ->> 'id') stored,
  legacy_id        bigint generated always as (public.shopify_id_number(data ->> 'id')) stored,
  order_gid        text generated always as (nullif(data -> 'order' ->> 'id', '')) stored,
  presentment_currency text generated always as (nullif(data -> 'amountSet' -> 'presentmentMoney' ->> 'currencyCode', '')) stored,
  presentment_amount_minor bigint generated always as (public.shopify_money_minor(data -> 'amountSet' -> 'presentmentMoney')) stored,
  settlement_currency text generated always as (nullif(data ->> 'settlementCurrency', '')) stored,
  settlement_currency_rate numeric generated always as ((nullif(data ->> 'settlementCurrencyRate', ''))::numeric) stored,
  synced_at        timestamptz not null default now(),

  primary key (connection_id, shopify_gid),
  constraint shopify_order_transactions_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_order_transactions_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.shopify_order_transactions is
  'category: persistent. Shopify order transactions that balance transactions refer to, verbatim in data, for their presentment amount and settlement rate. {"id": ..., "missing": true} marks one Shopify no longer returns.';

create index shopify_order_transactions_owner_idx on public.shopify_order_transactions (owner_id);

create function public.shopify_order_transactions_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.shopify_order_transactions t where t.connection_id = c.connection_id) > 1000000
  ) then
    raise exception using errcode = 'FT155',
      message = 'shopify_order_transactions_per_connection_limit: a connection has at most 1,000,000 rows in shopify_order_transactions';
  end if;
  return null;
end;
$$;

create trigger shopify_order_transactions_limit
  after insert on public.shopify_order_transactions
  referencing new table as new_rows
  for each statement execute function public.shopify_order_transactions_limit();

alter table public.shopify_order_transactions enable row level security;

create policy shopify_order_transactions_select on public.shopify_order_transactions
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_order_transactions_insert on public.shopify_order_transactions
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_order_transactions_update on public.shopify_order_transactions
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_order_transactions_delete on public.shopify_order_transactions
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_order_transactions from anon, authenticated;
grant select, insert, update, delete on public.shopify_order_transactions to authenticated;
revoke execute on function public.shopify_order_transactions_limit() from public, anon;

-- ---------------------------------------------------------------------------
-- shopify_bulk_operations
-- ---------------------------------------------------------------------------

create table public.shopify_bulk_operations (
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id uuid not null,
  shopify_gid   text not null,
  range_start   timestamptz not null,
  range_end     timestamptz not null,
  query         text not null,
  status        text not null,
  error_code    text,
  object_count  bigint,
  file_size     bigint,
  url           text,
  loaded_bytes  bigint not null default 0,
  submitted_at  timestamptz not null default now(),
  checked_at    timestamptz,
  completed_at  timestamptz,
  finished_at   timestamptz,

  primary key (connection_id, shopify_gid),
  constraint shopify_bulk_operations_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_bulk_operations_range_valid check (range_end > range_start),
  -- Shopify's statuses, and the engine's own: LOADED (the file is stored and
  -- the range covered) and ABANDONED (the file link expired before it was
  -- loaded, or Shopify no longer knows the operation; the range is submitted
  -- again).
  constraint shopify_bulk_operations_status_valid check (status in (
    'CREATED', 'RUNNING', 'CANCELING', 'COMPLETED', 'FAILED', 'CANCELED', 'EXPIRED', 'LOADED', 'ABANDONED')),
  constraint shopify_bulk_file_limit check (file_size is null or file_size <= 2147483648),
  constraint shopify_bulk_operations_loaded_valid check (loaded_bytes >= 0 and loaded_bytes <= coalesce(file_size, 0))
);

comment on table public.shopify_bulk_operations is
  'category: persistent. The bulk operations Shopify Sync - Orders started, one per range of order updates, '
  'with their status and how many bytes of their result file are loaded.';

create index shopify_bulk_operations_owner_idx on public.shopify_bulk_operations (owner_id);
create index shopify_bulk_operations_open_idx on public.shopify_bulk_operations (connection_id, submitted_at)
  where status in ('CREATED', 'RUNNING', 'CANCELING', 'COMPLETED');

create function public.shopify_bulk_operations_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if exists (
    select 1
      from (select distinct n.connection_id from new_rows n) c
     where (select count(*) from public.shopify_bulk_operations t where t.connection_id = c.connection_id) > 10000
  ) then
    raise exception using errcode = 'FT156',
      message = 'shopify_bulk_operations_per_connection_limit: a connection has at most 10,000 bulk operations';
  end if;
  return null;
end;
$$;

create trigger shopify_bulk_operations_limit
  after insert on public.shopify_bulk_operations
  referencing new table as new_rows
  for each statement execute function public.shopify_bulk_operations_limit();

alter table public.shopify_bulk_operations enable row level security;

create policy shopify_bulk_operations_select on public.shopify_bulk_operations
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_bulk_operations_insert on public.shopify_bulk_operations
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_bulk_operations_update on public.shopify_bulk_operations
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_bulk_operations_delete on public.shopify_bulk_operations
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_bulk_operations from anon, authenticated;
grant select, insert, update, delete on public.shopify_bulk_operations to authenticated;
revoke execute on function public.shopify_bulk_operations_limit() from public, anon;

create index shopify_agreements_happened_idx on public.shopify_agreements (connection_id, happened_at);
create index shopify_agreements_order_idx on public.shopify_agreements (connection_id, order_gid);
create index shopify_sales_agreement_idx on public.shopify_sales (connection_id, agreement_gid);
create index shopify_sale_taxes_sale_idx on public.shopify_sale_taxes (connection_id, sale_gid);
create index shopify_balance_transactions_date_idx on public.shopify_balance_transactions (connection_id, transaction_date);
create index shopify_balance_transactions_source_idx on public.shopify_balance_transactions (connection_id, source_order_transaction_id)
  where source_order_transaction_id is not null;
create index shopify_order_transactions_legacy_idx on public.shopify_order_transactions (connection_id, legacy_id);

-- ---------------------------------------------------------------------------
-- Functions Shopify Sync - Orders calls
-- ---------------------------------------------------------------------------

-- The bulk query for the orders updated in [p_start, p_end): each order with
-- its agreements, their sales and the sales' tax lines. An order agreed in a
-- period is updated again by every later refund or edit, so selecting by
-- updated_at brings back the order with all its agreements. Protected
-- customer data (names, emails) is not read.
create function public.shopify_orders_query(p_start timestamptz, p_end timestamptz)
returns text
language sql
immutable
set search_path = ''
as $$
  select format(
    '{ orders(query: "updated_at:>=''%s'' AND updated_at:<''%s''") { edges { node { '
    'id name createdAt processedAt updatedAt currencyCode presentmentCurrencyCode taxesIncluded taxExempt test '
    'billingAddress { company countryCodeV2 } shippingAddress { countryCodeV2 } customer { id } '
    'purchasingEntity { __typename ... on PurchasingCompany { company { id name } location { id name taxRegistrationId } } } '
    'agreements { edges { node { id __typename reason happenedAt ... on RefundAgreement { refund { id } } '
    'sales { edges { node { id __typename actionType lineType quantity '
    'totalAmount { presentmentMoney { amount currencyCode } } '
    'totalTaxAmount { presentmentMoney { amount currencyCode } } '
    'taxes { id amount { presentmentMoney { amount currencyCode } } '
    'taxLine { rate ratePercentage title channelLiable source } } '
    '} } } } } } } } } }',
    to_char(p_start at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
    to_char(p_end at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
$$;

-- How long to wait between status checks of a running bulk operation, by its
-- age: Shopify can take hours on a busy shop, so checks back off.
create function public.shopify_bulk_check_interval(p_age interval)
returns interval
language sql
immutable
set search_path = ''
as $$
  select case
    when p_age < interval '1 hour'   then interval '5 seconds'
    when p_age < interval '10 hours' then interval '1 minute'
    else interval '5 minutes'
  end;
$$;

-- The next step of Shopify Sync - Orders for the orders updated from p_start
-- up to now (an order agreed in the period can be refunded long after it, so
-- the end is always now; p_end only has to follow p_start). What is left
-- uncovered within the last 15 minutes counts as done. One bulk
-- operation runs at a time per connection, one range of at most 31 days each:
--   {step: 'check', operation_id}         the open operation is due for a
--                                         status check
--   {step: 'wait', operation_id, retry_after_seconds}
--                                         the open operation is still running
--                                         and its next check isn't due yet
--                                         (shopify_bulk_check_interval)
--   {step: 'load', operation_id, url, offset, file_size}
--                                         its file has bytes left to load
--   {step: 'submit', range_start, range_end, query}
--                                         start the next range's operation
--   {step: 'done'}                        everything is covered
-- An operation whose file is loaded is closed here and its range recorded as
-- covered.
create function public.shopify_orders_next_step(p_connection_id uuid, p_start timestamptz, p_end timestamptz)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_op     public.shopify_bulk_operations;
  v_now    timestamptz := date_trunc('second', now());
  v_start  timestamptz;
  v_end    timestamptz;
  v_failed integer;
  v_error  text;
  v_due    timestamptz;
begin
  if p_start is null or p_end is null or p_end <= p_start then
    raise exception using errcode = 'FT104', message = 'a sync period needs a start before its end';
  end if;
  if not exists (select 1 from public.connections c where c.id = p_connection_id and c.source = 'shopify') then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  loop
    select * into v_op
      from public.shopify_bulk_operations o
     where o.connection_id = p_connection_id
       and o.status in ('CREATED', 'RUNNING', 'CANCELING', 'COMPLETED')
     order by o.submitted_at desc
     limit 1
     for update;
    exit when not found;

    if v_op.status <> 'COMPLETED' then
      v_due := case when v_op.checked_at is null then v_op.submitted_at
                    else v_op.checked_at + public.shopify_bulk_check_interval(v_op.checked_at - v_op.submitted_at) end;
      if v_due <= now() then
        return jsonb_build_object('step', 'check', 'operation_id', v_op.shopify_gid);
      end if;
      return jsonb_build_object('step', 'wait', 'operation_id', v_op.shopify_gid,
                                'retry_after_seconds', ceil(extract(epoch from v_due - now()))::integer);
    end if;

    if v_op.url is null or v_op.loaded_bytes >= coalesce(v_op.file_size, 0) then
      update public.shopify_bulk_operations o
         set status = 'LOADED', finished_at = now()
       where o.connection_id = p_connection_id and o.shopify_gid = v_op.shopify_gid;
      perform public.sync_mark_covered(p_connection_id, 'shopify_orders', v_op.range_start, v_op.range_end);
    elsif v_op.completed_at < now() - interval '6 days' then
      -- Shopify's file links last a week. Rows already loaded are upserted
      -- again by the new operation, which changes nothing.
      update public.shopify_bulk_operations o
         set status = 'ABANDONED', finished_at = now()
       where o.connection_id = p_connection_id and o.shopify_gid = v_op.shopify_gid;
    else
      return jsonb_build_object('step', 'load', 'operation_id', v_op.shopify_gid, 'url', v_op.url,
                                'offset', v_op.loaded_bytes, 'file_size', v_op.file_size);
    end if;
  end loop;

  select r.range_start, r.range_end into v_start, v_end
    from public.sync_pending_ranges(p_connection_id, 'shopify_orders', date_trunc('second', least(p_start, v_now)), v_now, 744) r
   order by r.range_start
   limit 1;
  -- The end moves on with the clock, so a tail of the last 15 minutes counts
  -- as covered: the next sync picks it up.
  if v_start is null or v_end <= v_start or v_start > v_now - interval '15 minutes' then
    return jsonb_build_object('step', 'done');
  end if;

  -- A range whose operation keeps failing fails the sync, instead of being
  -- submitted again and again.
  select count(*), (array_agg(coalesce(o.error_code, o.status) order by o.submitted_at desc))[1]
    into v_failed, v_error
    from public.shopify_bulk_operations o
   where o.connection_id = p_connection_id
     and o.range_start = v_start
     and o.status in ('FAILED', 'CANCELED', 'EXPIRED')
     and o.submitted_at > now() - interval '1 day';
  if v_failed >= 3 then
    raise exception using errcode = 'FT157',
      message = format('shopify_bulk_operation_failed: the bulk operation for orders updated from %s failed %s times within a day (%s)',
                       v_start, v_failed, v_error);
  end if;

  return jsonb_build_object('step', 'submit', 'range_start', v_start, 'range_end', v_end,
                            'query', public.shopify_orders_query(v_start, v_end));
end;
$$;

-- Records a submitted bulk operation from Shopify's answer to
-- bulkOperationRunQuery. Returns {operation_id, status}.
create function public.shopify_bulk_operation_submitted(
  p_connection_id uuid,
  p_range_start   timestamptz,
  p_range_end     timestamptz,
  p_query         text,
  p_response      jsonb
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_run    jsonb := p_response -> 'data' -> 'bulkOperationRunQuery';
  v_errors text;
  v_gid    text;
begin
  select string_agg(coalesce(e ->> 'message', e::text), '; ') into v_errors
    from jsonb_array_elements(case when jsonb_typeof(v_run -> 'userErrors') = 'array' then v_run -> 'userErrors' else '[]'::jsonb end) e;
  v_gid := v_run -> 'bulkOperation' ->> 'id';
  if v_errors is not null or v_gid is null then
    raise exception using errcode = 'FT163',
      message = format('shopify_bulk_submit_refused: %s', coalesce(v_errors, 'no bulk operation in the answer'));
  end if;

  insert into public.shopify_bulk_operations (connection_id, shopify_gid, range_start, range_end, query, status)
  values (p_connection_id, v_gid, p_range_start, p_range_end, p_query,
          coalesce(nullif(v_run -> 'bulkOperation' ->> 'status', ''), 'CREATED'));
  return jsonb_build_object('operation_id', v_gid, 'status', coalesce(v_run -> 'bulkOperation' ->> 'status', 'CREATED'));
end;
$$;

-- Records what Shopify answers about a bulk operation (node(id:)). Returns
-- {operation_id, status, running}.
create function public.shopify_bulk_operation_checked(p_connection_id uuid, p_operation_id text, p_response jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_node   jsonb := p_response -> 'data' -> 'node';
  v_status text;
begin
  v_status := case when jsonb_typeof(v_node) = 'object' then upper(v_node ->> 'status') else 'ABANDONED' end;
  update public.shopify_bulk_operations o
     set status       = v_status,
         error_code   = nullif(v_node ->> 'errorCode', ''),
         object_count = (nullif(v_node ->> 'objectCount', ''))::bigint,
         file_size    = coalesce((nullif(v_node ->> 'fileSize', ''))::bigint, 0),
         url          = nullif(v_node ->> 'url', ''),
         checked_at   = now(),
         completed_at = case when v_status = 'COMPLETED' then coalesce(o.completed_at, now()) end,
         finished_at  = case when v_status in ('FAILED', 'CANCELED', 'EXPIRED', 'ABANDONED') then now() end
   where o.connection_id = p_connection_id
     and o.shopify_gid = p_operation_id
     and o.status in ('CREATED', 'RUNNING', 'CANCELING');
  if not found then
    raise exception using errcode = 'FT105', message = 'no running bulk operation ' || coalesce(p_operation_id, '');
  end if;
  return jsonb_build_object('operation_id', p_operation_id, 'status', v_status,
                            'running', v_status in ('CREATED', 'RUNNING', 'CANCELING'));
end;
$$;

-- Stores one step of a bulk operation's file: the JSON objects of the lines in
-- bytes [p_offset, p_next_offset). A step that repeats one already stored
-- changes nothing; one that skips bytes is refused. Lines are sorted onto the
-- tables by their shape: no __parentId an order, a __typename ending in
-- Agreement an agreement, a SaleTax id a tax line, anything else a sale; the
-- tax lines inside a sale are stored as tax lines of that sale. Returns
-- {rows, loaded_bytes}.
create function public.shopify_bulk_load(
  p_connection_id uuid,
  p_operation_id  text,
  p_offset        bigint,
  p_next_offset   bigint,
  p_lines         jsonb
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_op    public.shopify_bulk_operations;
  v_rows  integer := 0;
  v_count integer;
begin
  select * into v_op
    from public.shopify_bulk_operations o
   where o.connection_id = p_connection_id and o.shopify_gid = p_operation_id
   for update;
  if not found then
    raise exception using errcode = 'FT105', message = 'no bulk operation ' || coalesce(p_operation_id, '');
  end if;
  if p_next_offset - p_offset > 4194304 then
    raise exception using errcode = 'FT159', message = 'shopify_bulk_chunk_limit: one load step is at most 4 MiB';
  end if;
  if v_op.status = 'LOADED' or (v_op.status = 'COMPLETED' and p_next_offset <= v_op.loaded_bytes) then
    return jsonb_build_object('rows', 0, 'loaded_bytes', v_op.loaded_bytes);
  end if;
  if v_op.status <> 'COMPLETED' or p_offset <> v_op.loaded_bytes or p_next_offset <= p_offset
     or p_next_offset > v_op.file_size or jsonb_typeof(p_lines) <> 'array' then
    raise exception using errcode = 'FT159',
      message = format('shopify_bulk_load_invalid: operation %s is %s with %s of %s bytes loaded; a step must continue there',
                       p_operation_id, v_op.status, v_op.loaded_bytes, v_op.file_size);
  end if;

  create temporary table if not exists shopify_bulk_lines (data jsonb, kind text) on commit drop;
  truncate shopify_bulk_lines;
  insert into shopify_bulk_lines (data, kind)
  select l, case
              when coalesce(l ->> '__parentId', '') = '' then 'order'
              when l ->> '__typename' like '%Agreement' then 'agreement'
              when l ->> 'id' like 'gid://shopify/SaleTax/%' then 'sale_tax'
              else 'sale'
            end
    from jsonb_array_elements(p_lines) l
   where jsonb_typeof(l) = 'object' and coalesce(l ->> 'id', '') <> '';
  insert into shopify_bulk_lines (data, kind)
  select t || jsonb_build_object('__parentId', s.data ->> 'id'), 'sale_tax'
    from shopify_bulk_lines s
   cross join lateral jsonb_array_elements(case when jsonb_typeof(s.data -> 'taxes') = 'array' then s.data -> 'taxes' else '[]'::jsonb end) t
   where s.kind = 'sale' and jsonb_typeof(t) = 'object' and coalesce(t ->> 'id', '') <> '';

  insert into public.shopify_orders as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'order'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  insert into public.shopify_agreements as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'agreement'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  insert into public.shopify_sales as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'sale'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  insert into public.shopify_sale_taxes as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'sale_tax'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  update public.shopify_bulk_operations o
     set loaded_bytes = p_next_offset
   where o.connection_id = p_connection_id and o.shopify_gid = p_operation_id;

  return jsonb_build_object('rows', v_rows, 'loaded_bytes', p_next_offset);
end;
$$;

-- ---------------------------------------------------------------------------
-- Functions Shopify Sync - Order Transactions calls
-- ---------------------------------------------------------------------------

-- The order transactions that stored balance transactions refer to and that
-- aren't stored yet, as Shopify ids, at most p_limit.
create function public.shopify_sync_next_missing_order_transactions(p_connection_id uuid, p_limit integer default 50)
returns table (shopify_gid text)
language sql
stable
security invoker
set search_path = ''
as $$
  select 'gid://shopify/OrderTransaction/' || m.id
    from (select distinct b.source_order_transaction_id as id
            from public.shopify_balance_transactions b
           where b.connection_id = p_connection_id
             and b.source_order_transaction_id is not null
             and not exists (select 1 from public.shopify_order_transactions t
                              where t.connection_id = p_connection_id
                                and t.legacy_id = b.source_order_transaction_id)) m
   order by m.id
   limit least(greatest(coalesce(p_limit, 50), 1), 250);
$$;

-- ---------------------------------------------------------------------------
-- Shopify normaliser
-- ---------------------------------------------------------------------------

-- Normalises the Shopify data of one connection for [p_from, p_to), a part of
-- the run's window: agreements (orders, edits, refunds, returns) that happened
-- in it become billing documents with one line per line kind and VAT rate;
-- Shopify Payments balance transactions in it (and inside the run's period)
-- become balance transactions with their fee. Test orders and test
-- transactions are left out. Repeating it for the same range replaces what it
-- wrote.
create function public.normalize_shopify(p_run_id uuid, p_connection_id uuid, p_from timestamptz, p_to timestamptz)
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

  -- The agreements of this range, of orders that aren't tests.
  create temporary table if not exists normalize_shopify_agreements (
    shopify_gid text, agreement_type text, happened_at timestamptz, owner_id uuid, order_data jsonb,
    order_name text, presentment_currency text, customer_name text, shipping_country text,
    billing_country text, customer_vat_id text
  ) on commit drop;
  truncate normalize_shopify_agreements;
  insert into normalize_shopify_agreements
  select a.shopify_gid, a.agreement_type, a.happened_at, a.owner_id, o.data,
         o.order_name, upper(o.presentment_currency), o.customer_name, o.shipping_country,
         o.billing_country, o.customer_vat_id
    from public.shopify_agreements a
    join public.shopify_orders o on o.connection_id = a.connection_id and o.shopify_gid = a.order_gid
   where a.connection_id = p_connection_id
     and a.happened_at >= p_from and a.happened_at < p_to
     and not o.is_test;

  -- billing_lines carry no currency: every sale of an agreement must be in
  -- its order's presentment currency.
  select count(*) into v_bad
    from normalize_shopify_agreements a
    join public.shopify_sales s on s.connection_id = p_connection_id and s.agreement_gid = a.shopify_gid
   where s.currency is not null and upper(s.currency) is distinct from a.presentment_currency;
  if v_bad > 0 then
    raise exception using errcode = 'FT160',
      message = format('shopify_sale_currency_mismatch: connection %s: %s sales are not in their order''s presentment currency',
                       p_connection_id, v_bad);
  end if;

  -- Which position a new agreement type belongs to is a question for the
  -- code, not for the bookkeeping.
  select count(*) into v_bad
    from normalize_shopify_agreements a
   where coalesce(a.agreement_type, '') not in ('OrderAgreement', 'OrderEditAgreement', 'RefundAgreement', 'ReturnAgreement');
  if v_bad > 0 then
    raise exception using errcode = 'FT161',
      message = format('shopify_agreement_type_unknown: connection %s: %s agreements have a type the normaliser does not map',
                       p_connection_id, v_bad);
  end if;

  -- A sale with two tax lines has no single rate, and Shopify doesn't split
  -- its net between them.
  select count(*) into v_bad
    from normalize_shopify_agreements a
    join public.shopify_sales s on s.connection_id = p_connection_id and s.agreement_gid = a.shopify_gid
   where (select count(*) from public.shopify_sale_taxes t
           where t.connection_id = p_connection_id and t.sale_gid = s.shopify_gid) > 1;
  if v_bad > 0 then
    raise exception using errcode = 'FT162',
      message = format('shopify_multiple_tax_lines: connection %s: %s sales carry more than one tax line',
                       p_connection_id, v_bad);
  end if;

  delete from public.billing_documents d
   where d.run_id = p_run_id and d.connection_id = p_connection_id
     and d.source_entity_type = 'agreement'
     and d.occurred_at >= p_from and d.occurred_at < p_to;

  -- Every sale, classified once. Precedence: a gift card (no VAT for anyone),
  -- then a tax line the sales channel is liable for (the marketplace remits
  -- the VAT, so the business's position is the net at rate 0), then a plain
  -- tax line, then untaxed.
  create temporary table if not exists normalize_shopify_sales (
    agreement_gid text, line_kind text, vat_rate numeric, amount bigint, net_amount bigint
  ) on commit drop;
  truncate normalize_shopify_sales;
  insert into normalize_shopify_sales
  select s.agreement_gid,
         case
           when s.sale_type = 'GiftCardSale' then 'gift_card'
           when tx.channel_liable then 'marketplace_liable_vat'
           when tx.tax_count = 1 then 'tax_line'
           else 'untaxed'
         end,
         case
           when tx.channel_liable then 0
           when tx.tax_count = 1 then tx.rate_percentage
           else 0
         end,
         -- Shopify signs refund and return sales negative already, which is
         -- this table's convention.
         case when tx.channel_liable and s.sale_type is distinct from 'GiftCardSale'
              then coalesce(s.total_amount_minor, 0) - tx.tax_total
              else coalesce(s.total_amount_minor, 0) end,
         coalesce(s.total_amount_minor, 0) - tx.tax_total
    from normalize_shopify_agreements a
    join public.shopify_sales s on s.connection_id = p_connection_id and s.agreement_gid = a.shopify_gid
   cross join lateral (
     select count(*)::integer as tax_count,
            min(t.rate_percentage) as rate_percentage,
            coalesce(bool_or(t.channel_liable), false) as channel_liable,
            coalesce(sum(t.tax_amount_minor), 0)::bigint as tax_total
       from public.shopify_sale_taxes t
      where t.connection_id = p_connection_id and t.sale_gid = s.shopify_gid
   ) tx;

  insert into public.billing_documents (
    run_id, connection_id, owner_id, source, source_entity_type, source_entity_id,
    document_kind, source_event_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    receivable_id, business_partner_name, business_partner_country, business_partner_vat_id,
    event_description, expires_at
  )
  select
    p_run_id, p_connection_id, a.owner_id, 'shopify', 'agreement', a.shopify_gid,
    ev.document_kind, ev.source_event_type, a.happened_at, 1, a.shopify_gid,
    a.presentment_currency,
    -- The receivable is what the lines add up to: without the VAT a sales
    -- channel is liable for, which the business never receives.
    agg.total,
    case when a.presentment_currency = v_base then agg.total end,
    a.order_name,
    -- New orders carry no customer name (protected customer data is not
    -- read), so the customer's number stands in; it opens the customer in the
    -- Shopify admin. A guest checkout has neither.
    coalesce(nullif(a.customer_name, ''),
             'Shopify-Kunde ' || substring(a.order_data -> 'customer' ->> 'id' from '/Customer/([0-9]+)$')),
    -- Shipping before billing, because goods are taxed where they are
    -- delivered. Merchants type the addresses, so they are filtered.
    coalesce(case when a.shipping_country ~ '^[A-Za-z]{2}$' then upper(a.shipping_country) end,
             case when a.billing_country ~ '^[A-Za-z]{2}$' then upper(a.billing_country) end),
    case when upper(a.customer_vat_id) ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$' then upper(a.customer_vat_id) end,
    ev.event_description,
    v_expires
  from normalize_shopify_agreements a
  cross join lateral (
    select coalesce(sum(s.amount), 0)::bigint as total from normalize_shopify_sales s where s.agreement_gid = a.shopify_gid
  ) agg
  cross join lateral (
    values (
      case a.agreement_type
        when 'OrderAgreement'     then 'shopify_order.agreed'
        when 'OrderEditAgreement' then 'shopify_order.edited'
        else 'shopify_order.refunded'
      end,
      case when a.agreement_type in ('OrderAgreement', 'OrderEditAgreement') then 'sale' else 'refund' end,
      case a.agreement_type
        when 'OrderAgreement'     then 'Shopify Bestellung'
        when 'OrderEditAgreement' then 'Shopify Bestelländerung'
        when 'RefundAgreement'    then 'Shopify Erstattung'
        else 'Shopify Retoure'
      end
    )
  ) as ev(source_event_type, document_kind, event_description);

  insert into public.billing_lines (
    run_id, connection_id, owner_id, source_entity_type, source_entity_id, document_kind,
    line_index, line_kind, presentment_amount, base_currency_amount, vat_rate,
    presentment_net_amount, expires_at
  )
  select
    d.run_id, d.connection_id, d.owner_id, 'agreement', d.source_entity_id, d.document_kind,
    (row_number() over (partition by d.source_entity_id order by g.line_kind, g.vat_rate nulls last))::integer,
    g.line_kind, g.amount,
    case when d.presentment_currency = v_base then g.amount end,
    g.vat_rate, g.net_amount, v_expires
  from (
    select s.agreement_gid, s.line_kind, s.vat_rate, sum(s.amount)::bigint as amount, sum(s.net_amount)::bigint as net_amount
      from normalize_shopify_sales s
     group by s.agreement_gid, s.line_kind, s.vat_rate
  ) g
  join public.billing_documents d
    on d.run_id = p_run_id and d.connection_id = p_connection_id
   and d.source_entity_type = 'agreement' and d.source_entity_id = g.agreement_gid;

  -- Balance transactions and their fee, only inside the run's period.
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
    p_run_id, b.connection_id, b.owner_id, 'shopify', b.shopify_gid, 0,
    public.shopify_balance_transaction_kind(b.transaction_type),
    coalesce(nullif(b.transaction_type, ''), 'unknown'),
    b.transaction_date, 3,
    -- Oldest first, then by Shopify's id within a second.
    lpad(extract(epoch from b.transaction_date)::bigint::text, 12, '0')
      || lpad(coalesce(public.shopify_id_number(b.shopify_gid), 0)::text, 20, '0'),
    -- A payment in another currency than the balance: the order transaction's
    -- own amount and currency, priced at Shopify's settlement rate.
    upper(case when fx.cross_currency then ot.presentment_currency else b.currency end),
    case when fx.cross_currency
         then case when b.amount_minor < 0 then -abs(ot.presentment_amount_minor) else abs(ot.presentment_amount_minor) end
         else b.amount_minor end,
    case when upper(b.currency) = v_base then b.amount_minor end,
    -- The settlement rate converts into the balance currency, so it prices
    -- the entry only where that is the base currency.
    case when fx.cross_currency and upper(b.currency) = v_base then ot.settlement_currency_rate end,
    case when fx.cross_currency and upper(b.currency) = v_base and ot.settlement_currency_rate is not null then 'shopify' end,
    nullif(b.data -> 'associatedOrder' ->> 'name', ''),
    coalesce(nullif(o.customer_name, ''),
             'Shopify-Kunde ' || substring(o.data -> 'customer' ->> 'id' from '/Customer/([0-9]+)$')),
    coalesce(case when o.shipping_country ~ '^[A-Za-z]{2}$' then upper(o.shipping_country) end,
             case when o.billing_country ~ '^[A-Za-z]{2}$' then upper(o.billing_country) end),
    case when upper(o.customer_vat_id) ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$' then upper(o.customer_vat_id) end,
    case upper(coalesce(b.transaction_type, ''))
      when 'CHARGE'   then 'Shopify Zahlungseingang'
      when 'REFUND'   then 'Shopify Erstattung'
      when 'TRANSFER' then 'Shopify Auszahlung'
      else 'Shopify Zahlungsvorgang ' || coalesce(nullif(b.transaction_type, ''), 'unknown')
    end,
    v_expires
  from public.shopify_balance_transactions b
  -- Left joins: an order transaction Shopify no longer returns leaves the
  -- rate to the official rates, and an order that isn't stored leaves the
  -- business partner empty.
  left join public.shopify_order_transactions ot
    on ot.connection_id = b.connection_id and ot.legacy_id = b.source_order_transaction_id
  left join public.shopify_orders o
    on o.connection_id = b.connection_id and o.shopify_gid = b.associated_order_gid
  cross join lateral (
    select ot.presentment_currency is not null and ot.presentment_amount_minor is not null
       and upper(ot.presentment_currency) <> upper(b.currency) as cross_currency
  ) fx
  where b.connection_id = p_connection_id
    and not b.is_test
    and b.amount_minor is not null
    and b.transaction_date >= greatest(p_from, v_run.period_start)
    and b.transaction_date < least(p_to, v_run.period_end);

  -- Shopify puts the fee on the transaction itself, so there is one fee row,
  -- at line 1, in the balance currency.
  insert into public.balance_transactions (
    run_id, connection_id, owner_id, source, source_entity_id, line_index,
    transaction_kind, source_transaction_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    exchange_rate, exchange_rate_source, event_description, expires_at
  )
  select
    t.run_id, t.connection_id, t.owner_id, 'shopify', t.source_entity_id, 1,
    'fee', t.source_transaction_type, t.occurred_at, t.entity_rank, t.tie_break,
    upper(b.currency), -b.fee_minor,
    case when upper(b.currency) = v_base then -b.fee_minor end,
    case when upper(b.currency) = t.presentment_currency then t.exchange_rate end,
    case when upper(b.currency) = t.presentment_currency then t.exchange_rate_source end,
    'Shopify Gebühr',
    v_expires
  from public.balance_transactions t
  join public.shopify_balance_transactions b
    on b.connection_id = t.connection_id and b.shopify_gid = t.source_entity_id
  where t.run_id = p_run_id and t.connection_id = p_connection_id
    and t.source = 'shopify' and t.line_index = 0
    and t.occurred_at >= p_from and t.occurred_at < p_to
    and coalesce(b.fee_minor, 0) <> 0;

  select count(*) into v_count from normalize_shopify_agreements;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- Journal runs and export jobs know Shopify
-- ---------------------------------------------------------------------------

alter table public.journal_run_connections drop constraint journal_run_connections_source_valid;
alter table public.journal_run_connections
  add constraint journal_run_connections_source_valid check (source in ('stripe', 'shopify'));

create or replace function public.journal_run_step(p_run_id uuid)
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
      when 'shopify' then perform public.normalize_shopify(p_run_id, v_conn.connection_id, v_from, v_to);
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

alter table public.export_job_syncs drop constraint export_job_syncs_workflow_valid;
alter table public.export_job_syncs add constraint export_job_syncs_workflow_valid check (workflow in (
  'stripe_invoices', 'stripe_voided_invoices', 'stripe_credit_notes',
  'stripe_invoice_payments', 'stripe_balance_transactions', 'stripe_details',
  'shopify_orders', 'shopify_balance_transactions', 'shopify_order_transactions'));

create or replace function public.export_job_create(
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

  -- Per source: the documents over the journal's whole window (12 months
  -- back, for the PRAP file), the money movements over the period, then what
  -- they refer to. Stripe: lists, then Details. Shopify: orders (updated up
  -- to now), balance transactions, then their order transactions.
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
        ('stripe', 6, 'stripe_details', null),
        ('shopify', 1, 'shopify_orders', 'documents'),
        ('shopify', 2, 'shopify_balance_transactions', 'period'),
        ('shopify', 3, 'shopify_order_transactions', null)) as w(source, ord, workflow, span)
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
-- export_job_map_accounts: materialised steps
-- ---------------------------------------------------------------------------

-- Unchanged but for "as materialized". Right after a run is built its entries
-- have no planner statistics yet, and the planner then re-ran the inlined
-- matching for every entry: a Shopify month of ~1,100 entries took 9 s and hit
-- the 8 s statement timeout. Materialised, it takes well under a second.
create or replace function public.export_job_map_accounts(p_job_id uuid)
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

  with sides as materialized (
    select e.per_connection_sequence_number as seq, e.occurred_at, e.vat_rate,
           e.business_partner_country as country, e.business_partner_vat_id as vat_id,
           s.side, s.internal_account
      from public.journal_entries e
     cross join lateral (values ('debit', e.debit_account), ('credit', e.credit_account)) as s(side, internal_account)
     where e.run_id = v_job.journal_run_id and e.connection_id = v_conn
  ),
  matched as materialized (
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
  winners as materialized (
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
-- Deleting: the raw Shopify rows in batches too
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
  public.shopify_timestamp(text),
  public.shopify_money_minor(jsonb),
  public.shopify_id_number(text),
  public.shopify_balance_transaction_kind(text),
  public.shopify_orders_query(timestamptz, timestamptz),
  public.shopify_bulk_check_interval(interval),
  public.shopify_orders_next_step(uuid, timestamptz, timestamptz),
  public.shopify_bulk_operation_submitted(uuid, timestamptz, timestamptz, text, jsonb),
  public.shopify_bulk_operation_checked(uuid, text, jsonb),
  public.shopify_bulk_load(uuid, text, bigint, bigint, jsonb),
  public.shopify_sync_next_missing_order_transactions(uuid, integer),
  public.normalize_shopify(uuid, uuid, timestamptz, timestamptz)
from public, anon;

grant execute on function
  public.shopify_timestamp(text),
  public.shopify_money_minor(jsonb),
  public.shopify_id_number(text),
  public.shopify_balance_transaction_kind(text),
  public.shopify_orders_query(timestamptz, timestamptz),
  public.shopify_bulk_check_interval(interval),
  public.shopify_orders_next_step(uuid, timestamptz, timestamptz),
  public.shopify_bulk_operation_submitted(uuid, timestamptz, timestamptz, text, jsonb),
  public.shopify_bulk_operation_checked(uuid, text, jsonb),
  public.shopify_bulk_load(uuid, text, bigint, bigint, jsonb),
  public.shopify_sync_next_missing_order_transactions(uuid, integer),
  public.normalize_shopify(uuid, uuid, timestamptz, timestamptz)
to authenticated;
