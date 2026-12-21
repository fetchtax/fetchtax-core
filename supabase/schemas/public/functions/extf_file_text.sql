-- The text of one month's Buchungsstapel, with the Beleglink (field 20).
CREATE OR REPLACE FUNCTION public.extf_file_text (
  p_job_id uuid,
  p_period text
)
  RETURNS text
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
declare
  v_job      public.export_jobs;
  v_month    date := to_date(p_period || '01', 'YYYYMMDD');
  v_fy_start date;
  v_base     text;
  v_body     text;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  v_base := v_job.base_currency;
  v_fy_start := make_date(
    case when extract(month from v_month)::integer >= v_job.fiscal_year_start_month
         then extract(year from v_month)::integer else extract(year from v_month)::integer - 1 end,
    v_job.fiscal_year_start_month, 1);

  -- Ordered by the run's merged order (time, then connection).
  select string_agg(line, E'\r\n' order by seq) into v_body
  from (
    select e.sequence_number as seq,
      array_to_string(
        array[
          /*  1 Umsatz              */ public.extf_amount(e.presentment_amount, e.presentment_currency),
          /*  2 Soll/Haben          */ case when e.presentment_amount < 0 then '"H"' else '"S"' end,
          /*  3 WKZ Umsatz          */ '"' || e.presentment_currency || '"',
          /*  4 Kurs                */ case when e.presentment_currency <> v_base
                                            then replace(to_char(round(1 / e.exchange_rate, 6), 'FM9990.000000'), '.', ',')
                                            else '' end,
          /*  5 Basis-Umsatz        */ case when e.presentment_currency <> v_base
                                            then public.extf_amount(e.base_currency_amount, v_base) else '' end,
          /*  6 WKZ Basis-Umsatz    */ case when e.presentment_currency <> v_base then '"' || v_base || '"' else '""' end,
          /*  7 Konto               */ e.debit_account_external,
          /*  8 Gegenkonto          */ e.credit_account_external,
          /*  9 BU-Schlüssel        */ '"' || coalesce(e.debit_tax_code_external, e.credit_tax_code_external, '') || '"',
          /* 10 Belegdatum          */ to_char(e.occurred_at at time zone 'UTC', 'DDMM'),
          /* 11 Belegfeld 1         */ public.extf_document_number(e.receivable_id),
          /* 12 Belegfeld 2         */ '""',
          /* 13 Skonto              */ '',
          /* 14 Buchungstext        */ public.extf_text(concat_ws(' - ',
                                         nullif(btrim(case e.event_type
                                           when 'invoice.finalized'  then 'Rechnung ausgestellt'
                                           when 'invoice.voided'     then 'Rechnung storniert'
                                           when 'credit_note.issued' then 'Gutschrift ausgestellt'
                                           when 'credit_note.voided' then 'Gutschrift storniert'
                                           else e.event_description end), ''),
                                         e.business_partner_country,
                                         nullif(btrim(e.business_partner_name), '')), 60),
          /* 15 Postensperre        */ '',
          /* 16 Diverse Adressnr.   */ '""',
          /* 17 Geschäftspartnerbank*/ '',
          /* 18 Sachverhalt         */ '',
          /* 19 Zinssperre          */ '',
          -- DATEV resolves BEDI "<guid>" to the document of that guid in the
          -- job's DXSO packages.
          /* 20 Beleglink           */ case when e.pdf_path is not null
                                            then public.extf_text('BEDI "' || upper(public.export_document_guid(p_job_id, e.pdf_path)::text) || '"', 210)
                                            else '""' end
        ]
        || array_fill('""'::text, array[16])   -- 21..36 Beleginfo
        || array[
          /* 37 KOST1               */ '""',
          /* 38 KOST2               */ '""',
          /* 39 Kost-Menge          */ '',
          -- OSS: the B2C customer has no VAT id, so field 40 holds the
          -- destination country alone, in its VAT id form (EL for Greece).
          /* 40 EU-Land u. UStID    */ case coalesce(e.debit_eu_treatment, e.credit_eu_treatment)
                                            when 'reverse_charge' then public.extf_text(e.business_partner_vat_id, 15)
                                            when 'oss' then public.extf_text(
                                              case e.business_partner_country when 'GR' then 'EL' else e.business_partner_country end, 15)
                                            else '""' end,
          /* 41 EU-Steuersatz       */ case when coalesce(e.debit_eu_treatment, e.credit_eu_treatment) is not null and e.vat_rate is not null
                                            then replace(to_char(e.vat_rate, 'FM00.00'), '.', ',') else '' end,
          /* 42 Abw. Versteuerung   */ '""',
          /* 43..47                 */ '', '', '', '', '',
          /* 48 Zusatzinfo Art 1    */ case when e.credit_note_number is not null then public.extf_text('Gutschrift-Nr.', 20) else '""' end,
          /* 49 Zusatzinfo Inhalt 1 */ case when e.credit_note_number is not null then public.extf_text(e.credit_note_number, 210) else '""' end
        ]
        || array_fill('""'::text, array[38])   -- 50..87 Zusatzinformation 2..20
        || array[
          /* 88  */ '', /* 89  */ '', /* 90  */ '', /* 91  */ '""',
          /* 92  */ '', /* 93  */ '', /* 94  */ '', /* 95  */ '""',
          /* 96  */ '""', /* 97 */ '', /* 98 */ '""',
          /* 99  */ '', /* 100 */ '', /* 101 */ '',
          /* 102 */ '""', /* 103 */ '""', /* 104 */ '',
          /* 105 */ '""', /* 106 */ '', /* 107 */ '""', /* 108 */ '',
          /* 109 */ '""', /* 110 */ '""', /* 111 */ '', /* 112 */ '""',
          /* 113 */ '',
          /* 114 Festschreibung */ '0',
          /* 115 */ '', /* 116 */ '', /* 117 */ '',
          /* 118 */ '""', /* 119 */ '', /* 120 */ '""', /* 121 */ '""',
          /* 122 */ '', /* 123 */ '""', /* 124 */ '', /* 125 */ ''
        ], ';') as line
      from public.export_job_entries(p_job_id) e
     where to_char(e.occurred_at at time zone 'UTC', 'YYYYMM') = p_period
  ) lines;

  -- Header, format 700 / Buchungsstapel version 13. Festschreibung (field 21
  -- here, 114 on each line) is 0: the engine only suggests postings.
  return array_to_string(array[
      '"EXTF"', '700', '21', '"Buchungsstapel"', '13',
      to_char(v_job.created_at at time zone 'UTC', 'YYYYMMDDHH24MISSMS'),
      '', '""', '""', '""',
      v_job.datev_consultant_number::text, v_job.datev_client_number::text,
      to_char(v_fy_start, 'YYYYMMDD'),
      v_job.gl_account_length::text,
      to_char(v_month, 'YYYYMMDD'),
      to_char((v_month + interval '1 month - 1 day')::date, 'YYYYMMDD'),
      '""', '""', '1', '0', '0', '"' || v_base || '"',
      '', '""', '', '', '""', '', '', '""', '""'
    ], ';')
    || E'\r\n' || public.extf_caption_line()
    || E'\r\n' || coalesce(v_body, '')
    || E'\r\n';
end;
$function$;

REVOKE ALL ON FUNCTION "public"."extf_file_text"(uuid, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."extf_file_text"(uuid, text) TO "authenticated";
