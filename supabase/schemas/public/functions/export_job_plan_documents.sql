-- Freezes the documents the job's booking lines link (every entry of the
-- period with an archived PDF) and fills packages greedily, in guid order, as
-- the live system did: a package takes documents until the next one would
-- pass 2,500 documents or 100,000,000 bytes.
CREATE OR REPLACE FUNCTION public.export_job_plan_documents (
  p_job_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_job     public.export_jobs;
  v_missing integer;
  v_pkg     integer := 0;
  v_count   integer := 0;
  v_bytes   bigint := 0;
  v_prefix  text;
  r         record;
begin
  v_job := public.export_job_check_step(p_job_id, 'plan_documents');
  v_prefix := 'documents_' || v_job.datev_consultant_number || '_' || v_job.datev_client_number || '_';

  create temp table if not exists export_plan_documents (
    guid uuid primary key, pdf_path text, byte_size bigint, package_index integer) on commit drop;
  truncate pg_temp.export_plan_documents;

  insert into pg_temp.export_plan_documents (guid, pdf_path, byte_size)
  select public.export_document_guid(p_job_id, d.pdf_path), d.pdf_path, (o.metadata ->> 'size')::bigint
    from (select distinct e.pdf_path from public.export_job_entries(p_job_id) e where e.pdf_path is not null) d
    left join storage.objects o on o.bucket_id = 'stripe-invoice-pdfs' and o.name = d.pdf_path;

  select count(*) into v_missing from pg_temp.export_plan_documents where byte_size is null;
  if v_missing > 0 then
    raise exception using errcode = 'FT165',
      message = format('export_document_missing: %s documents of the period are not in Storage; run the sync again', v_missing);
  end if;

  for r in select * from pg_temp.export_plan_documents order by guid loop
    if v_pkg = 0 or v_count + 1 > 2500 or v_bytes + r.byte_size > 100000000 then
      v_pkg := v_pkg + 1;
      v_count := 0;
      v_bytes := 0;
    end if;
    v_count := v_count + 1;
    v_bytes := v_bytes + r.byte_size;
    update pg_temp.export_plan_documents x set package_index = v_pkg where x.guid = r.guid;
  end loop;

  insert into public.export_job_packages
    (job_id, package_index, file_name, document_count, byte_size, xml_path, expires_at)
  select p_job_id, x.package_index, v_prefix || lpad(x.package_index::text, 3, '0') || '.zip',
         count(*)::integer, sum(x.byte_size)::bigint,
         v_job.owner_id || '/' || p_job_id || '/dxso/' || x.package_index || '/document.xml', v_job.expires_at
    from pg_temp.export_plan_documents x
   group by x.package_index;

  insert into public.export_job_documents (job_id, guid, package_index, pdf_path, byte_size, expires_at)
  select p_job_id, x.guid, x.package_index, x.pdf_path, x.byte_size, v_job.expires_at
    from pg_temp.export_plan_documents x;

  update public.export_jobs j set documents_planned = true where j.id = p_job_id;
  drop table pg_temp.export_plan_documents;
  return public.export_job_summary(p_job_id);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_plan_documents"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_plan_documents"(uuid) TO "authenticated";
