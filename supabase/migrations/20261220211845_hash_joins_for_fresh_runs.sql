SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION public.export_job_map_accounts (
  p_job_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  SET enable_nestloop TO 'off'
  SET enable_mergejoin TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION public.journal_apply_official_exchange_rates (
  p_run_id        uuid,
  p_connection_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  SET enable_nestloop TO 'off'
  SET enable_mergejoin TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION public.journal_merge_implied_exchange_rates (
  p_run_id        uuid,
  p_connection_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  SET enable_nestloop TO 'off'
  SET enable_mergejoin TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION public.journal_merge_sequence_numbers (
  p_run_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  SET enable_nestloop TO 'off'
  SET enable_mergejoin TO 'off'
  AS $function$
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
$function$;
