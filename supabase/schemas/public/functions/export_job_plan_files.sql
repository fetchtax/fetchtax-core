-- Checks every exportable entry and plans the files: one EXTF file per month
-- with entries, the PRAP file, then the README. Fails with the first defect found, before
-- any file is written: a booking file that leaves entries out is worse than
-- none.
CREATE OR REPLACE FUNCTION public.export_job_plan_files (
  p_job_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_job public.export_jobs;
  v_max integer;
  v_bad integer;
  v_txt text;
  v_m0       date;
  v_prap     integer;
  v_unmapped integer;
  v_unpriced integer;
  v_account  integer;
  v_overflow integer;
begin
  v_job := public.export_job_check_step(p_job_id, 'plan_files');
  v_max := v_job.gl_account_length + 1;

  create temp table if not exists export_plan_entries on commit drop as
    select * from public.journal_entries limit 0;
  truncate pg_temp.export_plan_entries;
  insert into pg_temp.export_plan_entries select * from public.export_job_entries(p_job_id);

  select count(*) into v_bad from pg_temp.export_plan_entries
   where debit_account_external is null or credit_account_external is null;
  if v_bad > 0 then
    raise exception using errcode = 'FT140',
      message = format('export_entries_unmapped: %s entries have a side no account rule matches', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where (e.debit_tax_code_external is not null and e.credit_tax_code_external is not null
          and e.debit_tax_code_external <> e.credit_tax_code_external)
      or coalesce(e.debit_tax_code_external, e.credit_tax_code_external) ~ '^0*49$'
      or coalesce(e.debit_tax_code_external, e.credit_tax_code_external) !~ '^\d{1,4}$';
  if v_bad > 0 then
    raise exception using errcode = 'FT141',
      message = format('export_tax_code_unusable: %s entries have no usable tax code (BU-Schlüssel)', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where e.debit_eu_treatment is not null and e.credit_eu_treatment is not null
     and e.debit_eu_treatment <> e.credit_eu_treatment;
  if v_bad > 0 then
    raise exception using errcode = 'FT142',
      message = format('export_eu_treatment_conflict: %s entries have different EU treatments on their sides', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where length(e.debit_account_external) > v_max or length(e.credit_account_external) > v_max
      or e.debit_account_external !~ '^\d+$' or e.debit_account_external ~ '^0+$'
      or e.credit_account_external !~ '^\d+$' or e.credit_account_external ~ '^0+$'
      or e.debit_account_external = e.credit_account_external;
  if v_bad > 0 then
    raise exception using errcode = 'FT143',
      message = format('export_account_pair_unusable: %s entries have an account DATEV cannot book', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where e.presentment_currency <> v_job.base_currency
     and (e.exchange_rate is null or e.exchange_rate = 0 or e.base_currency_amount is null
          or 1 / e.exchange_rate >= 10000);
  if v_bad > 0 then
    raise exception using errcode = 'FT144',
      message = format('export_exchange_rate_unusable: %s foreign currency entries have no rate DATEV can hold', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where coalesce(e.debit_eu_treatment, e.credit_eu_treatment) is not null
     and ((e.vat_rate is not null and (e.vat_rate >= 100 or e.vat_rate <> round(e.vat_rate, 2)))
          or (coalesce(e.debit_eu_treatment, e.credit_eu_treatment) = 'oss' and coalesce(e.vat_rate, 0) <= 0));
  if v_bad > 0 then
    raise exception using errcode = 'FT145',
      message = format('export_tax_rate_unrepresentable: %s entries have an EU treatment with a rate DATEV cannot hold', v_bad);
  end if;

  select count(*) into v_bad from pg_temp.export_plan_entries e
   where coalesce(e.debit_eu_treatment, e.credit_eu_treatment) = 'oss' and e.business_partner_country is null;
  if v_bad > 0 then
    raise exception using errcode = 'FT146',
      message = format('export_oss_country_missing: %s OSS entries have no destination country', v_bad);
  end if;

  select max(n) into v_bad from (
    select count(*) n from pg_temp.export_plan_entries e group by to_char(e.occurred_at at time zone 'UTC', 'YYYYMM')) m;
  if v_bad > 50000 then
    raise exception using errcode = 'FT147',
      message = format('export_month_entry_limit: a month has %s entries, at most 50,000 fit one file', v_bad);
  end if;

  insert into public.export_job_files (job_id, file_name, position, kind, period, entry_count, path, expires_at)
  select p_job_id, m.file_name, (row_number() over (order by m.period))::integer, 'extf', m.period, m.n,
         v_job.owner_id || '/' || p_job_id || '/' || m.file_name, v_job.expires_at
    from (select to_char(e.occurred_at at time zone 'UTC', 'YYYYMM') as period,
                 'EXTF_Buchungsstapel_' || to_char(e.occurred_at at time zone 'UTC', 'YYYYMM') || '.csv' as file_name,
                 count(*)::integer as n
            from pg_temp.export_plan_entries e
           group by 1, 2) m;

  insert into public.export_job_files (job_id, file_name, position, kind, path, expires_at)
  values (p_job_id, 'README.txt', 0, 'readme', v_job.owner_id || '/' || p_job_id || '/README.txt', v_job.expires_at);

  -- The PRAP file, when revenue of the run (with its 12 months of documents
  -- before the period) is still deferred at the end of the period.
  v_m0 := ((v_job.period_end at time zone 'UTC') - interval '1 month')::date;
  select count(*),
         count(*) filter (where e.debit_account_external is null or e.credit_account_external is null),
         count(*) filter (where e.presentment_currency <> v_job.base_currency
                            and (e.exchange_rate is null or e.exchange_rate = 0)),
         count(*) filter (where e.credit_account not in ('revenue', 'voided_revenue', 'credit_notes', 'voided_credit_notes')),
         count(*) filter (where (e.service_period_end at time zone 'UTC')::date > (v_m0 + interval '24 months')::date)
    into v_prap, v_unmapped, v_unpriced, v_account, v_overflow
    from public.export_prap_entries(p_job_id) e;
  if v_unmapped > 0 then
    raise exception using errcode = 'FT140',
      message = format('export_entries_unmapped: %s deferred revenue entries have a side no account rule matches', v_unmapped);
  end if;
  if v_unpriced > 0 then
    raise exception using errcode = 'FT144',
      message = format('export_exchange_rate_unusable: %s foreign currency deferred revenue entries have no rate', v_unpriced);
  end if;
  if v_account > 0 then
    raise exception using errcode = 'FT166',
      message = format('export_prap_account_unexpected: %s entries with a service period credit neither revenue nor credit notes', v_account);
  end if;
  if v_overflow > 0 then
    raise exception using errcode = 'FT167',
      message = format('export_prap_period_too_long: %s service periods run past the 24 months of the PRAP file', v_overflow);
  end if;
  if v_prap > 0 then
    insert into public.export_job_files (job_id, file_name, position, kind, entry_count, path, expires_at)
    select p_job_id, 'PRAP_' || to_char(v_m0, 'YYYYMM') || '.csv', max(f.position) + 1, 'prap', v_prap,
           v_job.owner_id || '/' || p_job_id || '/PRAP_' || to_char(v_m0, 'YYYYMM') || '.csv', v_job.expires_at
      from public.export_job_files f where f.job_id = p_job_id;
  end if;

  update public.export_jobs j set files_planned = true where j.id = p_job_id;
  drop table pg_temp.export_plan_entries;
  return public.export_job_summary(p_job_id);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_plan_files"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_plan_files"(uuid) TO "authenticated";
