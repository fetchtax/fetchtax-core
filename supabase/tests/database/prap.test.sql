-- The PRAP file: which entries it holds, its 30E/360 monthly shares, the
-- checks before it is planned, and how it is planned and rendered.
begin;
create extension if not exists pgtap with schema extensions;
select plan(10);

insert into auth.users (id, aud, role, email, instance_id)
values ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_a","mode":"live"}');

set local role authenticated;
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-00000000000a","role":"authenticated"}';

-- in_year: 2025-12-03, service 2025-12-01 to 2026-12-01, 120.00 (before the period)
-- in_q:    2026-04-10, service 2026-04-15 to 2026-07-15, 90.00
-- in_done: 2026-03-05, service 2026-03-01 to 2026-04-01 (over before the end)
-- in_none: 2026-03-06, no service period
insert into public.stripe_invoices (connection_id, data)
select '00000000-0000-4000-8000-0000000000c1',
       jsonb_build_object('id', id, 'object', 'invoice', 'number', upper(id), 'created', t - 60, 'status', 'paid',
         'currency', 'eur', 'status_transitions', jsonb_build_object('finalized_at', t), 'total', amount,
         'total_excluding_tax', amount, 'customer_name', name, 'customer_address', jsonb_build_object('country', 'DE'),
         'customer_tax_ids', '[]'::jsonb,
         'lines', jsonb_build_object('has_more', false,
           'data', jsonb_build_array(jsonb_build_object('id', 'il_' || id, 'amount', amount, 'taxes', '[]'::jsonb,
                     'period', case when ps is null then null else jsonb_build_object('start', ps, 'end', pe) end))))
  from (values ('in_year', 1764720000, 12000, 'Jahres GmbH', 1764547200, 1796083200),
               ('in_q', 1775779200, 9000, '=Formel AG', 1776211200, 1784073600),
               ('in_done', 1772668800, 500, 'Kurz KG', 1772323200, 1775001600),
               ('in_none', 1772755200, 700, 'Ohne KG', null, null)) v(id, t, amount, name, ps, pe);

create temporary table job as
select (public.export_job_create('2026-03-01', '2026-05-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[],
          '{"consultant_number":1234567,"client_number":12345,"gl_account_length":4,"fiscal_year_start_month":1}',
          '[{"internal_account":"revenue","external_account":"8400","external_tax_code":"3"},
            {"internal_account":"accounts_receivable","external_account":"10000"}]') ->> 'export_job_id')::uuid as id;
grant select on job to authenticated;
update public.export_job_syncs set done = true where job_id = (select id from job);
do $$ begin
  while not (public.journal_run_step((select journal_run_id from public.export_jobs where id = (select id from job))) ->> 'done')::boolean loop end loop;
end $$;
select public.export_job_rates_done((select id from job));
select public.export_job_map_accounts((select id from job));

select results_eq(
  $$ select receivable_id from public.export_prap_entries((select id from job)) order by occurred_at $$,
  $$ values ('IN_YEAR'), ('IN_Q') $$,
  'entries whose service period runs past the period, including those from before it');

create function pg_temp.fails_with(p_sql text) returns void language plpgsql as $f$
begin
  execute p_sql;
  perform public.export_job_plan_files((select id from job));
end;
$f$;
select throws_ok($$ select pg_temp.fails_with('update public.journal_entries set service_period_end = ''2028-05-02''
                      where receivable_id = ''IN_Q''') $$,
  'FT167', null, 'a service period past the 24 month columns stops the job');
select throws_ok($$ select pg_temp.fails_with('update public.journal_entries set credit_account_external = null
                      where receivable_id = ''IN_YEAR''') $$,
  'FT140', null, 'a deferred entry from before the period needs its accounts too');
select throws_ok($$ select pg_temp.fails_with('update public.journal_entries set credit_account = ''gift_card_liability''
                      where receivable_id = ''IN_Q''') $$,
  'FT166', null, 'only revenue and credit notes are deferred');

select public.export_job_plan_files((select id from job));
select results_eq(
  $$ select file_name, kind, entry_count, position from public.export_job_files where job_id = (select id from job) order by position $$,
  $$ values ('README.txt', 'readme', null::integer, 0),
            ('EXTF_Buchungsstapel_202603.csv', 'extf', 2, 1),
            ('EXTF_Buchungsstapel_202604.csv', 'extf', 1, 2),
            ('PRAP_202604.csv', 'prap', 2, 3) $$,
  'the PRAP file is named by the last month of the period and follows the booking files');
select public.export_job_plan_documents((select id from job));

create temporary table prap as
select public.export_job_render_file((select id from job), 'PRAP_202604.csv') as f;
grant select on prap to authenticated;
select is((select f ->> 'content_type' from prap), 'text/csv', 'a CSV');
select is((select split_part(f ->> 'text', E'\r\n', 1) from prap),
  E'\uFEFFEreignis;Rechnungsnr.;Geschäftspartner;GP-Land;Erlöskonto;Debitorkonto;Datum;Startdatum;Enddatum;Laufzeit;Netto;Rest;'
  || '04.2026;05.2026;06.2026;07.2026;08.2026;09.2026;10.2026;11.2026;12.2026;01.2027;02.2027;03.2027;'
  || '04.2027;05.2027;06.2027;07.2027;08.2027;09.2027;10.2027;11.2027;12.2027;01.2028;02.2028;03.2028',
  'header: 24 months from the last month of the period, UTF-8 with a byte order mark');
select is((select split_part(f ->> 'text', E'\r\n', 2) from prap),
  'Invoice;"IN_YEAR";"Jahres GmbH";"DE";"8400";"10000";03.12.2025;01.12.2025;01.12.2026;12,00;120,00;70,00;'
  || '10,00;10,00;10,00;10,00;10,00;10,00;10,00;10,00;' || array_to_string(array_fill('0,00'::text, array[16]), ';'),
  'a year from before the period: 10.00 a month, 70.00 left after April');
select is((select split_part(f ->> 'text', E'\r\n', 3) from prap),
  'Invoice;"IN_Q";"''=Formel AG";"DE";"8400";"10000";10.04.2026;15.04.2026;15.07.2026;3,00;90,00;74,00;'
  || '16,00;30,00;30,00;14,00;' || array_to_string(array_fill('0,00'::text, array[20]), ';'),
  '30E/360 days per month, the last month takes the remainder; a leading = is defused');

create temporary table readme as select public.export_job_render_file((select id from job), 'README.txt') ->> 'text' as t;
grant select on readme to authenticated;
select ok((select t from readme) like '%PRAP_202604.csv  2 Positionen%', 'the README lists the PRAP file');

select * from finish();
rollback;
