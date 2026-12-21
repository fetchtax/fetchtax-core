-- Records a submitted bulk operation from Shopify's answer to
-- bulkOperationRunQuery. Returns {operation_id, status}.
CREATE OR REPLACE FUNCTION public.shopify_bulk_operation_submitted (
  p_connection_id uuid,
  p_range_start   timestamp with time zone,
  p_range_end     timestamp with time zone,
  p_query         text,
  p_response      jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_run    jsonb := p_response -> 'data' -> 'bulkOperationRunQuery';
  v_errors text;
  v_gid    text;
begin
  select string_agg(coalesce(e ->> 'message', e::text), '; ') into v_errors
    from jsonb_array_elements(case when jsonb_typeof(v_run -> 'userErrors') = 'array' then v_run -> 'userErrors' else '[]'::jsonb end) e;
  v_gid := v_run -> 'bulkOperation' ->> 'id';
  if v_errors is not null or v_gid is null then
    raise exception using errcode = 'FT163',
      message = format('shopify_bulk_submit_refused: %s', coalesce(v_errors, 'no bulk operation in the answer'));
  end if;

  insert into public.shopify_bulk_operations (connection_id, shopify_gid, range_start, range_end, query, status)
  values (p_connection_id, v_gid, p_range_start, p_range_end, p_query,
          coalesce(nullif(v_run -> 'bulkOperation' ->> 'status', ''), 'CREATED'));
  return jsonb_build_object('operation_id', v_gid, 'status', coalesce(v_run -> 'bulkOperation' ->> 'status', 'CREATED'));
end;
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_bulk_operation_submitted"(uuid, timestamp WITH time zone, timestamp WITH time zone, text, jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_bulk_operation_submitted"(uuid, timestamp WITH time zone, timestamp WITH time zone, text, jsonb) TO "authenticated";
