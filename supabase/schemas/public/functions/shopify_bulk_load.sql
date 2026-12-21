-- Stores one step of a bulk operation's file: the JSON objects of the lines in
-- bytes [p_offset, p_next_offset). A step that repeats one already stored
-- changes nothing; one that skips bytes is refused. Lines are sorted onto the
-- tables by their shape: no __parentId an order, a __typename ending in
-- Agreement an agreement, a SaleTax id a tax line, anything else a sale; the
-- tax lines inside a sale are stored as tax lines of that sale. Returns
-- {rows, loaded_bytes}.
CREATE OR REPLACE FUNCTION public.shopify_bulk_load (
  p_connection_id uuid,
  p_operation_id  text,
  p_offset        bigint,
  p_next_offset   bigint,
  p_lines         jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_op    public.shopify_bulk_operations;
  v_rows  integer := 0;
  v_count integer;
begin
  select * into v_op
    from public.shopify_bulk_operations o
   where o.connection_id = p_connection_id and o.shopify_gid = p_operation_id
   for update;
  if not found then
    raise exception using errcode = 'FT105', message = 'no bulk operation ' || coalesce(p_operation_id, '');
  end if;
  if v_op.status = 'LOADED' or (v_op.status = 'COMPLETED' and p_next_offset <= v_op.loaded_bytes) then
    return jsonb_build_object('rows', 0, 'loaded_bytes', v_op.loaded_bytes);
  end if;
  if v_op.status <> 'COMPLETED' or p_offset <> v_op.loaded_bytes or p_next_offset <= p_offset
     or p_next_offset > v_op.file_size or jsonb_typeof(p_lines) <> 'array' then
    raise exception using errcode = 'FT159',
      message = format('shopify_bulk_load_invalid: operation %s is %s with %s of %s bytes loaded; a step must continue there',
                       p_operation_id, v_op.status, v_op.loaded_bytes, v_op.file_size);
  end if;

  create temporary table if not exists shopify_bulk_lines (data jsonb, kind text) on commit drop;
  truncate shopify_bulk_lines;
  insert into shopify_bulk_lines (data, kind)
  select l, case
              when coalesce(l ->> '__parentId', '') = '' then 'order'
              when l ->> '__typename' like '%Agreement' then 'agreement'
              when l ->> 'id' like 'gid://shopify/SaleTax/%' then 'sale_tax'
              else 'sale'
            end
    from jsonb_array_elements(p_lines) l
   where jsonb_typeof(l) = 'object' and coalesce(l ->> 'id', '') <> '';
  insert into shopify_bulk_lines (data, kind)
  select t || jsonb_build_object('__parentId', s.data ->> 'id'), 'sale_tax'
    from shopify_bulk_lines s
   cross join lateral jsonb_array_elements(case when jsonb_typeof(s.data -> 'taxes') = 'array' then s.data -> 'taxes' else '[]'::jsonb end) t
   where s.kind = 'sale' and jsonb_typeof(t) = 'object' and coalesce(t ->> 'id', '') <> '';

  insert into public.shopify_orders as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'order'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  insert into public.shopify_agreements as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'agreement'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  insert into public.shopify_sales as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'sale'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  insert into public.shopify_sale_taxes as t (connection_id, data)
  select distinct on (l.data ->> 'id') p_connection_id, l.data from shopify_bulk_lines l where l.kind = 'sale_tax'
  on conflict (connection_id, shopify_gid) do update set data = excluded.data, synced_at = now();
  get diagnostics v_count = row_count; v_rows := v_rows + v_count;

  update public.shopify_bulk_operations o
     set loaded_bytes = p_next_offset
   where o.connection_id = p_connection_id and o.shopify_gid = p_operation_id;

  return jsonb_build_object('rows', v_rows, 'loaded_bytes', p_next_offset);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_bulk_load"(uuid, text, bigint, bigint, jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_bulk_load"(uuid, text, bigint, bigint, jsonb) TO "authenticated";
