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
CREATE OR REPLACE FUNCTION public.prap_file_text (
  p_job_id uuid
)
  RETURNS text
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."prap_file_text"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."prap_file_text"(uuid) TO "authenticated";
