-- The next step of Shopify Sync - Orders for the orders updated from p_start
-- up to now (an order agreed in the period can be refunded long after it, so
-- the end is always now; p_end only has to follow p_start). What is left
-- uncovered within the last 15 minutes counts as done. One bulk
-- operation runs at a time per connection, one range of at most 31 days each:
--   {step: 'check', operation_id}         the open operation is due for a
--                                         status check
--   {step: 'wait', operation_id, retry_after_seconds}
--                                         the open operation is still running
--                                         and its next check isn't due yet
--                                         (shopify_bulk_check_interval)
--   {step: 'load', operation_id, url, offset, file_size}
--                                         its file has bytes left to load
--   {step: 'submit', range_start, range_end, query}
--                                         start the next range's operation
--   {step: 'done'}                        everything is covered
-- An operation whose file is loaded is closed here and its range recorded as
-- covered.
CREATE OR REPLACE FUNCTION public.shopify_orders_next_step (
  p_connection_id uuid,
  p_start         timestamp with time zone,
  p_end           timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_op     public.shopify_bulk_operations;
  v_now    timestamptz := date_trunc('second', now());
  v_start  timestamptz;
  v_end    timestamptz;
  v_failed integer;
  v_error  text;
  v_due    timestamptz;
begin
  if p_start is null or p_end is null or p_end <= p_start then
    raise exception using errcode = 'FT104', message = 'a sync period needs a start before its end';
  end if;
  if not exists (select 1 from public.connections c where c.id = p_connection_id and c.source = 'shopify') then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  loop
    select * into v_op
      from public.shopify_bulk_operations o
     where o.connection_id = p_connection_id
       and o.status in ('CREATED', 'RUNNING', 'CANCELING', 'COMPLETED')
     order by o.submitted_at desc
     limit 1
     for update;
    exit when not found;

    if v_op.status <> 'COMPLETED' then
      v_due := case when v_op.checked_at is null then v_op.submitted_at
                    else v_op.checked_at + public.shopify_bulk_check_interval(v_op.checked_at - v_op.submitted_at) end;
      if v_due <= now() then
        return jsonb_build_object('step', 'check', 'operation_id', v_op.shopify_gid);
      end if;
      return jsonb_build_object('step', 'wait', 'operation_id', v_op.shopify_gid,
                                'retry_after_seconds', ceil(extract(epoch from v_due - now()))::integer);
    end if;

    if v_op.url is null or v_op.loaded_bytes >= coalesce(v_op.file_size, 0) then
      update public.shopify_bulk_operations o
         set status = 'LOADED', finished_at = now()
       where o.connection_id = p_connection_id and o.shopify_gid = v_op.shopify_gid;
      perform public.sync_mark_covered(p_connection_id, 'shopify_orders', v_op.range_start, v_op.range_end);
    elsif v_op.completed_at < now() - interval '6 days' then
      -- Shopify's file links last a week. Rows already loaded are upserted
      -- again by the new operation, which changes nothing.
      update public.shopify_bulk_operations o
         set status = 'ABANDONED', finished_at = now()
       where o.connection_id = p_connection_id and o.shopify_gid = v_op.shopify_gid;
    else
      return jsonb_build_object('step', 'load', 'operation_id', v_op.shopify_gid, 'url', v_op.url,
                                'offset', v_op.loaded_bytes, 'file_size', v_op.file_size);
    end if;
  end loop;

  select r.range_start, r.range_end into v_start, v_end
    from public.sync_pending_ranges(p_connection_id, 'shopify_orders', date_trunc('second', least(p_start, v_now)), v_now, 744) r
   order by r.range_start
   limit 1;
  -- The end moves on with the clock, so a tail of the last 15 minutes counts
  -- as covered: the next sync picks it up.
  if v_start is null or v_end <= v_start or v_start > v_now - interval '15 minutes' then
    return jsonb_build_object('step', 'done');
  end if;

  -- A range whose operation keeps failing fails the sync, instead of being
  -- submitted again and again.
  select count(*), (array_agg(coalesce(o.error_code, o.status) order by o.submitted_at desc))[1]
    into v_failed, v_error
    from public.shopify_bulk_operations o
   where o.connection_id = p_connection_id
     and o.range_start = v_start
     and o.status in ('FAILED', 'CANCELED', 'EXPIRED')
     and o.submitted_at > now() - interval '1 day';
  if v_failed >= 3 then
    raise exception using errcode = 'FT157',
      message = format('shopify_bulk_operation_failed: the bulk operation for orders updated from %s failed %s times within a day (%s)',
                       v_start, v_failed, v_error);
  end if;

  return jsonb_build_object('step', 'submit', 'range_start', v_start, 'range_end', v_end,
                            'query', public.shopify_orders_query(v_start, v_end));
end;
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_orders_next_step"(uuid, timestamp WITH time zone, timestamp WITH time zone) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_orders_next_step"(uuid, timestamp WITH time zone, timestamp WITH time zone) TO "authenticated";
