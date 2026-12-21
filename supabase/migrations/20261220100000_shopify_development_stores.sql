-- Shopify development stores (docs/adapters/shopify.md, docs/journal.md).
--
-- A development store only has test orders and test payments, so leaving
-- tests out (as the normaliser does for live shops, where test orders are
-- checkout trials) would leave it with nothing to export. Shopify Sync -
-- Orders now also reads the shop and its plan into shopify_shops, and
-- normalize_shopify keeps test orders and test balance transactions of a
-- connection whose shop is a development store.
--
-- shopify_shops      the connected shop, verbatim in `data` as the shop
--                    query returns it, one row per connection, read again by
--                    every orders sync
--
-- Data category (ground rules 4): persistent.
--
-- Limits (ground rules 4.5-4.7):
--   shopify_shops_data_size_limit    the object is at most 64 KiB as text
--   primary key (connection_id)      one row per connection

create table public.shopify_shops (
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id    uuid not null primary key,
  data             jsonb not null,
  shopify_gid      text generated always as (data ->> 'id') stored,
  -- A partner development store (partnerDevelopment), or one of the
  -- development plans Shopify names in publicDisplayName ("Development" for
  -- stores from the Partner Dashboard, "App Development" for stores from the
  -- Dev Dashboard).
  is_development   boolean generated always as (
                     coalesce((data -> 'plan' ->> 'partnerDevelopment')::boolean, false)
                     or coalesce(data -> 'plan' ->> 'publicDisplayName', '') in ('Development', 'App Development')) stored,
  synced_at        timestamptz not null default now(),

  constraint shopify_shops_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint shopify_shops_data_size_limit check (octet_length(data::text) <= 65536)
);

comment on table public.shopify_shops is
  'category: persistent. The connected Shopify shop with its plan, verbatim in data, one row per connection; is_development decides whether the normaliser keeps test orders and test payments.';

create index shopify_shops_owner_idx on public.shopify_shops (owner_id);

alter table public.shopify_shops enable row level security;

create policy shopify_shops_select on public.shopify_shops
  for select to authenticated using (owner_id = (select auth.uid()));
create policy shopify_shops_insert on public.shopify_shops
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy shopify_shops_update on public.shopify_shops
  for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy shopify_shops_delete on public.shopify_shops
  for delete to authenticated using (owner_id = (select auth.uid()));

revoke all on public.shopify_shops from anon, authenticated;
grant select, insert, update, delete on public.shopify_shops to authenticated;

-- ---------------------------------------------------------------------------
-- Shopify normaliser: tests count in development stores
-- ---------------------------------------------------------------------------

-- As before (20261218160000_shopify.sql), except that test orders and test
-- transactions are left out only when the connection's shop isn't a
-- development store. A connection whose shop hasn't been read yet counts as
-- a live shop.
create or replace function public.normalize_shopify(p_run_id uuid, p_connection_id uuid, p_from timestamptz, p_to timestamptz)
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
  v_dev     boolean;
begin
  select * into v_run from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;
  v_base := v_run.base_currency;
  v_expires := v_run.expires_at;
  -- A development store only has tests: they count there.
  v_dev := coalesce((select s.is_development from public.shopify_shops s where s.connection_id = p_connection_id), false);

  -- The agreements of this range, of orders that aren't tests (any order in
  -- a development store).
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
     and (v_dev or not o.is_test);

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
    and (v_dev or not b.is_test)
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
