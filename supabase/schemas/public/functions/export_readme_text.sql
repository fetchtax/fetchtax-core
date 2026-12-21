-- The README of the archive, with the document packages and the PRAP file.
CREATE OR REPLACE FUNCTION public.export_readme_text (
  p_job_id uuid
)
  RETURNS text
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."export_readme_text"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_readme_text"(uuid) TO "authenticated";
