-- Records what Shopify answers about a bulk operation (node(id:)). Returns
-- {operation_id, status, running}.
CREATE OR REPLACE FUNCTION public.shopify_bulk_operation_checked (
  p_connection_id uuid,
  p_operation_id  text,
  p_response      jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_node   jsonb := p_response -> 'data' -> 'node';
  v_status text;
begin
  v_status := case when jsonb_typeof(v_node) = 'object' then upper(v_node ->> 'status') else 'ABANDONED' end;
  update public.shopify_bulk_operations o
     set status       = v_status,
         error_code   = nullif(v_node ->> 'errorCode', ''),
         object_count = (nullif(v_node ->> 'objectCount', ''))::bigint,
         file_size    = coalesce((nullif(v_node ->> 'fileSize', ''))::bigint, 0),
         url          = nullif(v_node ->> 'url', ''),
         checked_at   = now(),
         completed_at = case when v_status = 'COMPLETED' then coalesce(o.completed_at, now()) end,
         finished_at  = case when v_status in ('FAILED', 'CANCELED', 'EXPIRED', 'ABANDONED') then now() end
   where o.connection_id = p_connection_id
     and o.shopify_gid = p_operation_id
     and o.status in ('CREATED', 'RUNNING', 'CANCELING');
  if not found then
    raise exception using errcode = 'FT105', message = 'no running bulk operation ' || coalesce(p_operation_id, '');
  end if;
  return jsonb_build_object('operation_id', p_operation_id, 'status', v_status,
                            'running', v_status in ('CREATED', 'RUNNING', 'CANCELING'));
end;
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_bulk_operation_checked"(uuid, text, jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_bulk_operation_checked"(uuid, text, jsonb) TO "authenticated";
