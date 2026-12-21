-- DATEV export: job creation and its limits, the step order, account rules,
-- the checks before any file is written, the EXTF and README files and the
-- exports bucket.
begin;
create extension if not exists pgtap with schema extensions;
select plan(28);

insert into auth.users (id, aud, role, email, instance_id)
values ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_a","mode":"live"}');

set local role authenticated;
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-00000000000a","role":"authenticated"}';

-- 2026-02-15 1771113600 (before the period), 03-05 1772668800, 03-10 1773100800,
-- 04-02 1775088000.
insert into public.stripe_invoices (connection_id, data)
select '00000000-0000-4000-8000-0000000000c1',
       jsonb_build_object('id', id, 'object', 'invoice', 'number', upper(id), 'created', t - 60, 'status', 'paid',
         'currency', 'eur', 'status_transitions', jsonb_build_object('finalized_at', t), 'total', amount,
         'total_excluding_tax', amount, 'customer_name', name, 'customer_address', jsonb_build_object('country', country),
         'customer_tax_ids', case when vat is null then '[]'::jsonb
                                  else jsonb_build_array(jsonb_build_object('type', 'eu_vat', 'value', vat)) end,
         'lines', jsonb_build_object('has_more', false,
           'data', jsonb_build_array(jsonb_build_object('id', 'il_' || id, 'amount', amount, 'taxes', '[]'::jsonb))))
  from (values ('in_feb', 1771113600, 300, 'DE', null, 'Alte GmbH'),
               ('in_de', 1772668800, 1190, 'DE', null, 'Müller "Mü" GmbH'),
               ('in_at', 1773100800, 1000, 'AT', 'ATU12345678', 'Wien AG'),
               ('in_us', 1775088000, 500, 'US', null, 'Acme Inc')) v(id, t, amount, country, vat, name);

create temporary table rules as select $$[
  {"internal_account":"revenue","external_account":"8336","region_scope":"eu_other","business_partner_vat_id_provided":true,"eu_treatment":"reverse_charge"},
  {"internal_account":"revenue","external_account":"8338","region_scope":"countries","country_codes":["us"]},
  {"internal_account":"revenue","external_account":"8400","external_tax_code":"3"},
  {"internal_account":"accounts_receivable","external_account":"10000"}
]$$::jsonb as r;
create temporary table datev as select '{"consultant_number":1234567,"client_number":12345,"gl_account_length":4,"fiscal_year_start_month":1}'::jsonb as d;
grant select on rules, datev to authenticated;

select throws_ok($$ select public.export_job_create('2026-03-02', '2026-05-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[],
                      (select d from datev), (select r from rules)) $$,
  '23514', null, 'a period of whole calendar months only');
select throws_ok($$ select public.export_job_create('2026-03-01', '2026-05-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[],
                      '{"consultant_number":99,"client_number":1,"gl_account_length":4,"fiscal_year_start_month":1}', '[]') $$,
  '23514', null, 'DATEV settings are checked');

create temporary table job as
select (public.export_job_create('2026-03-01', '2026-05-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[],
          (select d from datev), (select r from rules)) ->> 'export_job_id')::uuid as id;
grant select on job to authenticated;

select results_eq(
  $$ select workflow, period_start, period_end from public.export_job_syncs where job_id = (select id from job) order by position $$,
  $$ values ('stripe_invoices', '2025-05-01 00:00+00'::timestamptz, '2026-05-01 00:00+00'::timestamptz),
            ('stripe_voided_invoices', '2025-05-01 00:00+00', '2026-05-01 00:00+00'),
            ('stripe_credit_notes', '2025-05-01 00:00+00', '2026-05-01 00:00+00'),
            ('stripe_invoice_payments', '2026-03-01 00:00+00', '2026-05-01 00:00+00'),
            ('stripe_balance_transactions', '2026-03-01 00:00+00', '2026-05-01 00:00+00'),
            ('stripe_details', null, null) $$,
  'documents are synchronised 12 months back, money movements over the period, then the details');

select is(public.export_job_next_step((select id from job)) - 'journal_run_id' - 'export_job_id',
  jsonb_build_object('step', 'sync', 'position', 0, 'workflow', 'stripe_invoices', 'connection_id', '00000000-0000-4000-8000-0000000000c1',
                     'period_start', '2025-05-01T00:00:00+00:00', 'period_end', '2026-05-01T00:00:00+00:00'),
  'the first step is the first sync');
select throws_ok($$ select public.export_job_rates_done((select id from job)) $$, 'FT149', null, 'steps are recorded in order');

select public.export_job_sync_done((select id from job), 0, false);
select is(public.export_job_next_step((select id from job)) ->> 'position', '0', 'an unfinished sync is called again');
select public.export_job_sync_done((select id from job), s.position, true) from public.export_job_syncs s where s.job_id = (select id from job);
select is(public.export_job_next_step((select id from job)) ->> 'step', 'build_journal', 'then the journal is built');

do $$ begin
  while not (public.journal_run_step((select journal_run_id from public.export_jobs where id = (select id from job))) ->> 'done')::boolean loop end loop;
end $$;
select is(public.export_job_next_step((select id from job)) ->> 'step', 'exchange_rates', 'then the exchange rates');
select public.export_job_rates_done((select id from job));
select is(public.export_job_next_step((select id from job)) ->> 'connection_id', '00000000-0000-4000-8000-0000000000c1',
  'then the account rules, one connection at a time');
select is(public.export_job_map_accounts((select id from job)) ->> 'entries', '4', 'every entry of the connection is mapped');

select results_eq(
  $$ select e.connection_entity_id, e.debit_account_external, e.credit_account_external, e.credit_tax_code_external, e.credit_eu_treatment
       from public.journal_entries e join public.export_jobs j on j.journal_run_id = e.run_id
      where j.id = (select id from job) order by e.occurred_at $$,
  $$ values ('in_feb', '10000', '8400', '3', null::text),
            ('in_de', '10000', '8400', '3', null),
            ('in_at', '10000', '8336', null, 'reverse_charge'),
            ('in_us', '10000', '8338', null, null) $$,
  'first matching rule per side: EU with VAT id, listed countries, then the catch-all');

select is(public.export_job_next_step((select id from job)) ->> 'step', 'plan_files', 'then the files are planned');
select public.export_job_plan_files((select id from job));
select is(public.export_job_next_step((select id from job)) ->> 'step', 'plan_documents', 'then the documents (none here)');
select public.export_job_plan_documents((select id from job));
select results_eq(
  $$ select file_name, kind, period, entry_count, path from public.export_job_files where job_id = (select id from job) order by position $$,
  $$ values ('README.txt', 'readme', null::text, null::integer, '00000000-0000-4000-8000-00000000000a/' || (select id from job) || '/README.txt'),
            ('EXTF_Buchungsstapel_202603.csv', 'extf', '202603', 2, '00000000-0000-4000-8000-00000000000a/' || (select id from job) || '/EXTF_Buchungsstapel_202603.csv'),
            ('EXTF_Buchungsstapel_202604.csv', 'extf', '202604', 1, '00000000-0000-4000-8000-00000000000a/' || (select id from job) || '/EXTF_Buchungsstapel_202604.csv') $$,
  'a README and one file per month, without the entries before the period');

select is(public.export_job_next_step((select id from job)) ->> 'file_name', 'README.txt', 'files are written in order');
create temporary table readme as select public.export_job_render_file((select id from job), 'README.txt') as f;
grant select on readme to authenticated;
select ok((select f ->> 'text' from readme) like E'\uFEFFfetch.tax DATEV-Export%EXTF_Buchungsstapel_202603.csv  2 Buchungen%',
  'the README lists the files, UTF-8 with a byte order mark');

select throws_ok($$ select public.export_job_file_stored((select id from job), 'README.txt') $$, 'FT148', null,
  'a file counts as stored only once Storage holds it');
select throws_ok($$ insert into storage.objects (bucket_id, name, metadata)
                    values ('exports', '00000000-0000-4000-8000-00000000000a/' || (select id from job) || '/other.csv', '{"size":1}') $$,
  '42501', null, 'the bucket takes only planned files');
insert into storage.objects (bucket_id, name, metadata)
select 'exports', f.path, jsonb_build_object('size', f.byte_size)
  from public.export_job_files f where f.job_id = (select id from job) and f.file_name = 'README.txt';
select is(public.export_job_file_stored((select id from job), 'README.txt') ->> 'file_name', 'README.txt', 'stored');

create temporary table march as
select public.export_job_render_file((select id from job), 'EXTF_Buchungsstapel_202603.csv') ->> 'text' as t;
grant select on march to authenticated;
select ok((select split_part(t, E'\r\n', 1) from march) like E'\uFEFF"EXTF";700;21;"Buchungsstapel";13;%;;"";"";"";1234567;12345;20260101;4;20260301;20260331;"";"";1;0;0;"EUR";;"";;;"";;;"";""',
  'header: consultant, client, fiscal year, account length, the month and the base currency');
select is((select array_length(string_to_array(split_part(t, E'\r\n', 2), ';'), 1) from march), 125, '125 captions');
select is((select array_length(string_to_array(split_part(t, E'\r\n', 3), ';'), 1) from march), 125, '125 fields per posting');
select ok((select split_part(t, E'\r\n', 3) from march) like '11,90;"S";"EUR";;;"";10000;8400;"3";0503;"IN_DE";"";;"Rechnung ausgestellt - DE - Müller ""Mü"" GmbH";%',
  'amount, side, accounts, tax code, date, document number and text');
select is((select string_to_array(split_part(t, E'\r\n', 4), ';') from march)[40:41], array['"ATU12345678"', '00,00'],
  'reverse charge carries the customer''s VAT id and the rate');

-- Defects stop the job before any file: a side no rule matches, an unusable
-- tax code, an account DATEV can't book.
create function pg_temp.planned(p_rules jsonb) returns uuid language plpgsql as $f$
declare v uuid;
begin
  v := (public.export_job_create('2026-03-01', '2026-05-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[],
          '{"consultant_number":1234567,"client_number":12345,"gl_account_length":4,"fiscal_year_start_month":1}', p_rules) ->> 'export_job_id')::uuid;
  update public.export_job_syncs set done = true where job_id = v;
  while not (public.journal_run_step((select journal_run_id from public.export_jobs where id = v)) ->> 'done')::boolean loop end loop;
  perform public.export_job_rates_done(v);
  perform public.export_job_map_accounts(v);
  return v;
end $f$;
select throws_ok($$ select public.export_job_plan_files(pg_temp.planned('[{"internal_account":"revenue","external_account":"8400"}]')) $$,
  'FT140', null, 'every side needs an account');
select throws_ok($$ select public.export_job_plan_files(pg_temp.planned('[{"internal_account":"revenue","external_account":"8400","external_tax_code":"49"},
                                                                          {"internal_account":"accounts_receivable","external_account":"10000"}]')) $$,
  'FT141', null, 'tax code 49 is never usable');
select throws_ok($$ select public.export_job_plan_files(pg_temp.planned('[{"internal_account":"revenue","external_account":"840000"},
                                                                          {"internal_account":"accounts_receivable","external_account":"10000"}]')) $$,
  'FT143', null, 'accounts longer than the account length plus one');

select public.data_delete_all();
select is((select count(*)::int from public.export_jobs), 0, 'Delete All removes the export jobs');

select * from finish();
rollback;
