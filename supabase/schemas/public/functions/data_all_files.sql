-- Every file of the caller in the engine's own bucket, whether or not a row
-- still records it.
CREATE OR REPLACE FUNCTION public.data_all_files()
  RETURNS TABLE (
    bucket text,
    path   text
  )
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select o.bucket_id, o.name
    from storage.objects o
   where o.bucket_id in ('zip-archives', 'stripe-invoice-pdfs', 'exports')
     and (storage.foldername(o.name))[1] = (select auth.uid())::text;
$function$;

REVOKE ALL ON FUNCTION "public"."data_all_files"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."data_all_files"() TO "authenticated";
