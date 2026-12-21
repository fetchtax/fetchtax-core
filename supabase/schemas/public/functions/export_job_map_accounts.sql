-- Applies the account rules to the entries of the job's next connection: each
-- side of an entry takes the external account, tax code and EU treatment of
-- the first rule, in rule order, whose conditions all match. The CTEs are
-- materialised so the matching runs once, not once per entry.
--
-- Nested loop and merge joins are off for this function, so its joins are
-- hash joins. A run's entries are written just before this step and have no
-- planner statistics yet, so the planner expects one row per run and joins
-- the entries to themselves in a way that grows with the square of their
-- number: 11 months of Stripe took over 8 s and hit the statement timeout.
-- A hash join on the full key stays linear.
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

REVOKE ALL ON FUNCTION "public"."export_job_map_accounts"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_map_accounts"(uuid) TO "authenticated";
