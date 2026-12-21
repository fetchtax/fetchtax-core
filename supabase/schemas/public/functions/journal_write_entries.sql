-- Writes the journal entries of one connection for [p_from, p_to), numbered on
-- from the entries before p_from. Refuses documents whose lines don't add up.
CREATE OR REPLACE FUNCTION public.journal_write_entries (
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
$function$;

REVOKE ALL ON FUNCTION "public"."journal_write_entries"(uuid, uuid, timestamp WITH time zone, timestamp WITH time zone) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_write_entries"(uuid, uuid, timestamp WITH time zone, timestamp WITH time zone) TO "authenticated";
