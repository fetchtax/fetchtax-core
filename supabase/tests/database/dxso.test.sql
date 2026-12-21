-- DATEV DXSO document packages: the documents of an export, how they are
-- packed, the Beleglink in the booking file, document.xml and the package
-- ZIP jobs' member lists.
begin;
create extension if not exists pgtap with schema extensions;
select plan(15);

insert into auth.users (id, aud, role, email, instance_id)
values ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_a","mode":"live"}');

set local role authenticated;
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-00000000000a","role":"authenticated"}';

-- Three invoices in March 2026 with archived PDFs, one before the period.
insert into public.stripe_invoices (connection_id, data, pdf_path)
select '00000000-0000-4000-8000-0000000000c1',
       jsonb_build_object('id', id, 'object', 'invoice', 'number', upper(id), 'created', t - 60, 'status', 'paid',
         'currency', 'eur', 'status_transitions', jsonb_build_object('finalized_at', t), 'total', 1000,
         'total_excluding_tax', 1000, 'customer_name', 'Kunde', 'customer_address', jsonb_build_object('country', 'DE'),
         'customer_tax_ids', '[]'::jsonb,
         'lines', jsonb_build_object('has_more', false,
           'data', jsonb_build_array(jsonb_build_object('id', 'il_' || id, 'amount', 1000, 'taxes', '[]'::jsonb)))),
       '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/' || id || '.pdf'
  from (values ('in_feb', 1771113600), ('in_1', 1772668800), ('in_2', 1772755200), ('in_3', 1772841600)) v(id, t);

-- 40,000,000 bytes each: two fit a package, the third starts the next.
insert into storage.objects (bucket_id, name, metadata)
select 'stripe-invoice-pdfs', '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/' || id || '.pdf',
       '{"size":40000000}'
  from (values ('in_1'), ('in_2')) v(id);

create temporary table job as
select (public.export_job_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[],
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
select public.export_job_plan_files((select id from job));

select is(public.export_job_next_step((select id from job)) ->> 'step', 'plan_documents', 'documents are planned after the files');
select throws_ok($$ select public.export_job_plan_documents((select id from job)) $$, 'FT165', null,
  'a document missing from Storage stops the job');

insert into storage.objects (bucket_id, name, metadata)
values ('stripe-invoice-pdfs', '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/in_3.pdf', '{"size":40000000}');
select public.export_job_plan_documents((select id from job));

select results_eq(
  $$ select d.guid, d.pdf_path from public.export_job_documents d where d.job_id = (select id from job) order by d.pdf_path $$,
  $$ select public.export_document_guid((select id from job), p), p
       from unnest(array['00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/in_1.pdf',
                         '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/in_2.pdf',
                         '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/in_3.pdf']) p order by p $$,
  'one document per PDF of the period, by its guid; none before the period');
select results_eq(
  $$ select package_index, file_name, document_count, byte_size, xml_path from public.export_job_packages
      where job_id = (select id from job) order by package_index $$,
  $$ values (1, 'documents_1234567_12345_001.zip', 2, 80000000::bigint,
             '00000000-0000-4000-8000-00000000000a/' || (select id from job) || '/dxso/1/document.xml'),
            (2, 'documents_1234567_12345_002.zip', 1, 40000000::bigint,
             '00000000-0000-4000-8000-00000000000a/' || (select id from job) || '/dxso/2/document.xml') $$,
  'packages are filled up to 100,000,000 bytes');
select is((select array_agg(package_index order by guid) from public.export_job_documents where job_id = (select id from job)),
  array[1, 1, 2], 'in guid order');
select isnt(public.export_document_guid((select id from job), 'x'), public.export_document_guid(gen_random_uuid(), 'x'),
  'a guid belongs to its job');

select is(public.export_job_next_step((select id from job)) ->> 'step', 'write_file', 'then the files are written');

-- The booking file links each invoice's document.
create temporary table march as
select public.export_job_render_file((select id from job), 'EXTF_Buchungsstapel_202603.csv') ->> 'text' as t;
grant select on march to authenticated;
select is(
  (select array_agg((string_to_array(l, ';'))[20] order by n) from march, unnest(string_to_array(t, E'\r\n')) with ordinality u(l, n)
    where n >= 3 and l <> ''),
  (select array_agg('"BEDI ""' || upper(d.guid::text) || '"""' order by d.pdf_path)
     from public.export_job_documents d where d.job_id = (select id from job)),
  'field 20 links each posting''s document: BEDI "<GUID>"');

create temporary table readme as select public.export_job_render_file((select id from job), 'README.txt') ->> 'text' as t;
grant select on readme to authenticated;
select ok((select t from readme) like '%documents_1234567_12345_001.zip  2 Belege%documents_1234567_12345_002.zip  1 Belege%',
  'the README lists the packages');

-- Store the files.
insert into storage.objects (bucket_id, name, metadata)
select 'exports', f.path, jsonb_build_object('size', f.byte_size)
  from public.export_job_files f where f.job_id = (select id from job);
select public.export_job_file_stored((select id from job), f.file_name) from public.export_job_files f where f.job_id = (select id from job);

select is(public.export_job_next_step((select id from job)) ->> 'package_index', '1', 'then each package''s document.xml');
create temporary table xml as select public.export_job_render_package_xml((select id from job), 1) as x;
grant select on xml to authenticated;
select ok((select x ->> 'text' from xml) like
            '<?xml version="1.0" encoding="utf-8"?>%<archive xmlns="http://xml.datev.de/bedi/tps/document/v06.0"%'
            || '<document guid="' || (select upper(min(guid::text)) from public.export_job_documents where job_id = (select id from job))
            || '" type="2" processID="1">%<extension xsi:type="File" name="'
            || (select upper(min(guid::text)) from public.export_job_documents where job_id = (select id from job)) || '.pdf"/>%',
  'document.xml names each document and its PDF by guid, in upper case');

select throws_ok($$ insert into storage.objects (bucket_id, name, metadata)
                    values ('exports', '00000000-0000-4000-8000-00000000000a/' || (select id from job) || '/dxso/9/document.xml', '{"size":1}') $$,
  '42501', null, 'the bucket takes only planned document.xml files');
select public.export_job_render_package_xml((select id from job), 2);
insert into storage.objects (bucket_id, name, metadata)
select 'exports', p.xml_path, jsonb_build_object('size', p.xml_byte_size)
  from public.export_job_packages p where p.job_id = (select id from job);
select public.export_job_package_xml_stored((select id from job), p.package_index)
  from public.export_job_packages p where p.job_id = (select id from job);

create temporary table zipstep as select public.export_job_next_step((select id from job)) as s;
grant select on zipstep to authenticated;
select is((select s ->> 'step' from zipstep), 'package_zip_create', 'then a ZIP job per package');
select is((select s -> 'files' from zipstep),
  (select jsonb_build_array(jsonb_build_object('bucket', 'exports', 'path', p.xml_path, 'name', 'document.xml'))
          || jsonb_agg(jsonb_build_object('bucket', 'stripe-invoice-pdfs', 'path', d.pdf_path, 'name', upper(d.guid::text) || '.pdf') order by d.guid)
     from public.export_job_packages p join public.export_job_documents d using (job_id, package_index)
    where p.job_id = (select id from job) and p.package_index = 1
    group by p.xml_path),
  'document.xml, then the package''s PDFs named by guid');

select public.export_job_package_zip_created((select id from job), p.package_index,
         (public.zip_job_create((select s -> 'files' from zipstep), p.file_name) ->> 'job_id')::uuid)
  from public.export_job_packages p where p.job_id = (select id from job) and p.package_index = 1;
select throws_ok($$ select public.export_job_package_zip_created((select id from job), 1,
                      (select zip_job_id from public.export_job_packages where job_id = (select id from job) and package_index = 1)) $$,
  'FT149', null, 'a package gets one ZIP job');

select * from finish();
rollback;
