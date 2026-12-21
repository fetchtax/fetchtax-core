-- Normalises the Stripe data of one connection for [p_from, p_to), a part of
-- the run's window: invoices finalised or voided and credit notes issued or
-- voided in it become billing documents and lines; balance transactions
-- created in it (and inside the run's period) become balance transactions
-- with their fees. Repeating it for the same range replaces what it wrote.
CREATE OR REPLACE FUNCTION public.normalize_stripe (
  p_run_id        uuid,
  p_connection_id uuid,
  p_from          timestamp with time zone,
  p_to            timestamp with time zone
)
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."normalize_stripe"(uuid, uuid, timestamp WITH time zone, timestamp WITH time zone) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."normalize_stripe"(uuid, uuid, timestamp WITH time zone, timestamp WITH time zone) TO "authenticated";
