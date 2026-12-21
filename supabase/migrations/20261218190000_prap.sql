-- PRAP file (docs/export.md, "The PRAP file"): passive Rechnungsabgrenzung,
-- the revenue of invoices and credit notes whose service period runs past the
-- end of the export's period, spread over the months it belongs to. Ported
-- from the live system's SQL.
--
-- plan_files now also plans PRAP_<YYYYMM>.csv (named by the last month of the
-- period) when the job's journal run, which holds 12 months of documents
-- before the period, has such entries; write_file renders it like any other
-- file.
--
-- Error codes:
--   FT166  export_prap_account_unexpected  an entry with a service period credits
--                                          neither revenue nor credit notes
--   FT167  export_prap_period_too_long     a service period runs past the file's
--                                          24 month columns
-- Unmapped and unpriced deferred entries fail with FT140 and FT144, as in the
-- booking files.

alter table public.export_job_files drop constraint export_job_files_kind_valid;
alter table public.export_job_files
  add constraint export_job_files_kind_valid check (kind in ('readme', 'extf', 'prap'));

-- The rows of the PRAP file: entries of the run, including the 12 months of
-- documents before the period, whose service period ends after the last day
-- of the period (UTC dates), with a net amount.
create function public.export_prap_entries(p_job_id uuid)
returns setof public.journal_entries
language sql
stable
security invoker
set search_path = ''
as $$
  select e.*
    from public.export_jobs j
    join public.journal_entries e on e.run_id = j.journal_run_id
   where j.id = p_job_id
     and e.service_period_end is not null
     and (e.service_period_end at time zone 'UTC')::date > (j.period_end at time zone 'UTC')::date
     and e.presentment_net_amount <> 0;
$$;

-- The PRAP file (passive Rechnungsabgrenzung), as the live system wrote it:
-- one line per entry with its net amount in the base currency, what is left
-- after the last month of the period (Rest), and its share in each of the 24
-- months from that month on. Without the byte order mark.
--
-- Shares: f(d) = 360 y + 30 m + min(day, 30) is 30E/360 (Excel's
-- DAYS360(...; TRUE)), so f(end) - f(start) counts the days of a period with an
-- exclusive end and the months of a period add up to its total. A period from
-- the 30th to the 31st counts 0 days and its whole net goes to that month.
-- Each month's share is rounded to the cent and the last month with days takes
-- the remainder, so the shares add up to the net amount. Text fields are
-- quoted, without control characters, and a leading = + - @ gets an
-- apostrophe so spreadsheets never read a customer name as a formula.
create function public.prap_file_text(p_job_id uuid)
returns text
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_job    public.export_jobs;
  v_base   text;
  v_scale  numeric;
  v_m0     date;
  v_header text;
  v_body   text;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  v_base  := v_job.base_currency;
  v_scale := public.currency_minor_unit_scale(v_base);
  v_m0    := ((v_job.period_end at time zone 'UTC') - interval '1 month')::date;

  select 'Ereignis;Rechnungsnr.;Geschäftspartner;GP-Land;Erlöskonto;Debitorkonto;'
         || 'Datum;Startdatum;Enddatum;Laufzeit;Netto;Rest;'
         || string_agg(to_char(v_m0 + make_interval(months => g.k), 'MM.YYYY'), ';' order by g.k)
    into v_header
    from generate_series(0, 23) as g(k);

  with e as (
    select x.connection_id                  as k_conn,
           x.per_connection_sequence_number as k_seq,
           x.occurred_at,
           x.sequence_number,
           x.credit_account,
           x.receivable_id,
           x.business_partner_name,
           x.business_partner_country,
           x.credit_account_external,
           x.debit_account_external,
           case when x.presentment_currency = v_base then x.presentment_net_amount
                else round(x.presentment_net_amount * x.exchange_rate)::bigint end as netto,
           (x.service_period_start at time zone 'UTC')::date as ds,
           (x.service_period_end   at time zone 'UTC')::date as de
      from public.export_prap_entries(p_job_id) x
  ),
  t as (
    select e.*,
           (extract(year from e.de)::int * 360 + extract(month from e.de)::int * 30 + least(extract(day from e.de)::int, 30))
         - (extract(year from e.ds)::int * 360 + extract(month from e.ds)::int * 30 + least(extract(day from e.ds)::int, 30))
             as total_days
      from e
  ),
  md as (
    select t.k_conn, t.k_seq, t.netto, mo.m1,
           case when t.total_days = 0
                then case when mo.m1 = date_trunc('month', t.ds)::date then 1 else 0 end
                else (extract(year from p.hi)::int * 360 + extract(month from p.hi)::int * 30 + least(extract(day from p.hi)::int, 30))
                   - (extract(year from p.lo)::int * 360 + extract(month from p.lo)::int * 30 + least(extract(day from p.lo)::int, 30))
           end as days,
           greatest(t.total_days, 1) as total
      from t
     cross join lateral (
           select g.m::date as m1
             from generate_series(date_trunc('month', t.ds), date_trunc('month', t.de), interval '1 month') as g(m)) mo
     cross join lateral (
           select greatest(t.ds, mo.m1) as lo,
                  least(t.de, (mo.m1 + interval '1 month')::date) as hi) p
  ),
  r as (
    select md.*,
           round(md.netto::numeric * md.days / md.total)::bigint as rounded,
           row_number() over (partition by md.k_conn, md.k_seq order by md.m1 desc) as from_last
      from md
     where md.days > 0
  ),
  sh as (
    select r.k_conn, r.k_seq, r.m1,
           case when r.from_last = 1
                then r.netto - (sum(r.rounded) over (partition by r.k_conn, r.k_seq) - r.rounded)
                else r.rounded end as share
      from r
  ),
  agg as (
    select sh.k_conn, sh.k_seq, sum(sh.share) filter (where sh.m1 <= v_m0) as through_m0
      from sh
     group by sh.k_conn, sh.k_seq
  ),
  cols as (
    select t.k_conn, t.k_seq,
           string_agg(replace(to_char(coalesce(sh.share, 0)::numeric / v_scale, 'FM999999999990.00'), '.', ','),
                      ';' order by g.k) as months
      from t
     cross join generate_series(0, 23) as g(k)
      left join sh
        on sh.k_conn = t.k_conn and sh.k_seq = t.k_seq
       and sh.m1 = (v_m0 + make_interval(months => g.k))::date
     group by t.k_conn, t.k_seq
  ),
  lines as (
    select t.occurred_at, t.sequence_number,
           array_to_string(
             array[
               case t.credit_account
                 when 'revenue'             then 'Invoice'
                 when 'voided_revenue'      then 'Invoice Void'
                 when 'credit_notes'        then 'Credit Note'
                 when 'voided_credit_notes' then 'Credit Note Void' end
             ]
             || q.fields
             || array[
               to_char(t.occurred_at at time zone 'UTC', 'DD.MM.YYYY'),
               to_char(t.ds, 'DD.MM.YYYY'),
               to_char(t.de, 'DD.MM.YYYY'),
               replace(to_char(round(t.total_days::numeric / 30, 2), 'FM9990.00'), '.', ','),
               replace(to_char(t.netto::numeric / v_scale, 'FM999999999990.00'), '.', ','),
               replace(to_char((t.netto - coalesce(a.through_m0, 0))::numeric / v_scale, 'FM999999999990.00'), '.', ','),
               c.months
             ],
             ';') as line
      from t
      join cols c on c.k_conn = t.k_conn and c.k_seq = t.k_seq
      left join agg a on a.k_conn = t.k_conn and a.k_seq = t.k_seq
     cross join lateral (
           select array_agg('"' || replace(case when cl.v ~ '^[=+@-]' then '''' || cl.v else cl.v end, '"', '""') || '"'
                            order by u.i) as fields
             from unnest(array[t.receivable_id,
                               t.business_partner_name,
                               t.business_partner_country,
                               t.credit_account_external,
                               t.debit_account_external]) with ordinality as u(raw, i)
            cross join lateral (
                  select btrim(regexp_replace(coalesce(u.raw, ''), '[[:cntrl:]]+', ' ', 'g')) as v) cl) q
  )
  select string_agg(l.line, E'\r\n' order by l.occurred_at, l.sequence_number)
    into v_body
    from lines l;

  return v_header || E'\r\n' || coalesce(v_body, '') || E'\r\n';
end;
$$;

-- Plans the files, now with the PRAP file.
create or replace function public.export_job_plan_files(p_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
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
$$;

-- Renders a file, now also the PRAP file.
create or replace function public.export_job_render_file(p_job_id uuid, p_file_name text)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_file  public.export_job_files;
  v_text  text;
  v_bytes bytea;
begin
  perform public.export_job_check_step(p_job_id, 'write_file');
  select * into v_file from public.export_job_files f
   where f.job_id = p_job_id and f.file_name = p_file_name and f.stored_at is null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: no such file to write';
  end if;

  -- UTF-8 with a byte order mark: DATEV reads files without one as
  -- Windows-1252.
  v_text := case v_file.kind
              when 'extf' then E'\uFEFF' || public.extf_file_text(p_job_id, v_file.period)
              when 'prap' then E'\uFEFF' || public.prap_file_text(p_job_id)
              else E'\uFEFF' || public.export_readme_text(p_job_id) end;
  v_bytes := convert_to(v_text, 'UTF8');

  update public.export_job_files f
     set byte_size = octet_length(v_bytes), sha256 = encode(sha256(v_bytes), 'hex'), rendered_at = now()
   where f.job_id = p_job_id and f.file_name = p_file_name;

  return jsonb_build_object(
    'file_name', v_file.file_name, 'bucket', v_file.bucket, 'path', v_file.path,
    'content_type', case when v_file.kind in ('extf', 'prap') then 'text/csv' else 'text/plain' end,
    'text', v_text);
end;
$$;

-- The README of the archive, now with the PRAP file.
create or replace function public.export_readme_text(p_job_id uuid)
returns text
language sql
stable
security invoker
set search_path = ''
as $$
  select concat_ws(E'\r\n',
    'fetch.tax DATEV-Export / DATEV export',
    '',
    'Zeitraum / Period: ' || to_char(j.period_start at time zone 'UTC', 'YYYY-MM-DD')
      || ' - ' || to_char((j.period_end at time zone 'UTC') - interval '1 day', 'YYYY-MM-DD'),
    'Beraternummer / Consultant number: ' || j.datev_consultant_number,
    'Mandantennummer / Client number: ' || j.datev_client_number,
    'Sachkontenlänge / G/L account length: ' || j.gl_account_length,
    'Basiswährung / Base currency: ' || j.base_currency,
    'Export-Job: ' || j.id,
    '',
    'Buchungsstapel (DATEV-Format EXTF 700, Version 13, UTF-8):',
    coalesce((select string_agg('  ' || f.file_name || '  ' || f.entry_count || ' Buchungen / postings', E'\r\n' order by f.position)
                from public.export_job_files f where f.job_id = j.id and f.kind = 'extf'),
             '  keine / none'),
    '',
    'Passive Rechnungsabgrenzung / Deferred revenue (PRAP) zum Ende des Zeitraums / at the end of the period:',
    coalesce((select string_agg('  ' || f.file_name || '  ' || f.entry_count || ' Positionen / entries', E'\r\n' order by f.position)
                from public.export_job_files f where f.job_id = j.id and f.kind = 'prap'),
             '  keine / none'),
    '',
    'Belegpakete / Document packages (DATEV XML-Schnittstelle, DXSO):',
    coalesce((select string_agg('  ' || p.file_name || '  ' || p.document_count || ' Belege / documents', E'\r\n' order by p.package_index)
                from public.export_job_packages p where p.job_id = j.id),
             '  keine / none'),
    '',
    'Import: DATEV Rechnungswesen, Bestand > Importieren > Stapelverarbeitung (ASCII-Daten).',
    'Die Belegpakete zuerst übertragen: der Beleglink (BEDI) jeder Buchung verweist auf ihren Beleg.',
    'Transfer the document packages first: each posting''s Beleglink (BEDI) refers to its document.',
    'Die Buchungen sind nicht festgeschrieben (Festschreibung 0) und vor der Übernahme zu prüfen.',
    'The postings are not locked (Festschreibung 0); review them before taking them over.',
    '')
  from public.export_jobs j
  where j.id = p_job_id;
$$;

revoke execute on function
  public.export_prap_entries(uuid),
  public.prap_file_text(uuid)
from public, anon;

grant execute on function
  public.export_prap_entries(uuid),
  public.prap_file_text(uuid)
to authenticated;
