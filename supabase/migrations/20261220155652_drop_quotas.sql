SET local check_function_bodies = off;

DROP TRIGGER "connections_limit" ON "public"."connections";

DROP TRIGGER "engine_calls_limit" ON "public"."engine_calls";

DROP TRIGGER "exchange_rates_limit" ON "public"."exchange_rates";

DROP TRIGGER "export_jobs_limit" ON "public"."export_jobs";

DROP TRIGGER "journal_runs_limit" ON "public"."journal_runs";

DROP TRIGGER "paypal_transactions_limit" ON "public"."paypal_transactions";

DROP TRIGGER "shopify_agreements_limit" ON "public"."shopify_agreements";

DROP TRIGGER "shopify_balance_transactions_limit" ON "public"."shopify_balance_transactions";

DROP TRIGGER "shopify_bulk_operations_limit" ON "public"."shopify_bulk_operations";

DROP TRIGGER "shopify_order_transactions_limit" ON "public"."shopify_order_transactions";

DROP TRIGGER "shopify_orders_limit" ON "public"."shopify_orders";

DROP TRIGGER "shopify_sale_taxes_limit" ON "public"."shopify_sale_taxes";

DROP TRIGGER "shopify_sales_limit" ON "public"."shopify_sales";

DROP TRIGGER "source_requests_limit" ON "public"."source_requests";

DROP TRIGGER "stripe_balance_transactions_limit" ON "public"."stripe_balance_transactions";

DROP TRIGGER "stripe_credit_notes_limit" ON "public"."stripe_credit_notes";

DROP TRIGGER "stripe_invoice_payments_limit" ON "public"."stripe_invoice_payments";

DROP TRIGGER "stripe_invoices_limit" ON "public"."stripe_invoices";

DROP TRIGGER "stripe_tax_rates_limit" ON "public"."stripe_tax_rates";

ALTER TABLE "public"."connections"
  DROP CONSTRAINT "connections_secrets_size_limit";

ALTER TABLE "public"."connections"
  DROP CONSTRAINT "connections_settings_size_limit";

ALTER TABLE "public"."engine_calls"
  DROP CONSTRAINT "engine_calls_error_message_length";

ALTER TABLE "public"."engine_calls"
  DROP CONSTRAINT "engine_calls_inputs_size_limit";

ALTER TABLE "public"."engine_calls"
  DROP CONSTRAINT "engine_calls_result_size_limit";

ALTER TABLE "public"."export_job_account_rules"
  DROP CONSTRAINT "export_job_account_rules_count_limit";

ALTER TABLE "public"."journal_entries"
  DROP CONSTRAINT "journal_entries_per_connection_limit";

ALTER TABLE "public"."journal_run_connections"
  DROP CONSTRAINT "journal_run_connections_count_limit";

ALTER TABLE "public"."paypal_transactions"
  DROP CONSTRAINT "paypal_transactions_data_size_limit";

ALTER TABLE "public"."shopify_agreements"
  DROP CONSTRAINT "shopify_agreements_data_size_limit";

ALTER TABLE "public"."shopify_balance_transactions"
  DROP CONSTRAINT "shopify_balance_transactions_data_size_limit";

ALTER TABLE "public"."shopify_bulk_operations"
  DROP CONSTRAINT "shopify_bulk_file_limit";

ALTER TABLE "public"."shopify_order_transactions"
  DROP CONSTRAINT "shopify_order_transactions_data_size_limit";

ALTER TABLE "public"."shopify_orders"
  DROP CONSTRAINT "shopify_orders_data_size_limit";

ALTER TABLE "public"."shopify_sale_taxes"
  DROP CONSTRAINT "shopify_sale_taxes_data_size_limit";

ALTER TABLE "public"."shopify_sales"
  DROP CONSTRAINT "shopify_sales_data_size_limit";

ALTER TABLE "public"."shopify_shops"
  DROP CONSTRAINT "shopify_shops_data_size_limit";

ALTER TABLE "public"."source_requests"
  DROP CONSTRAINT "source_requests_error_message_length";

ALTER TABLE "public"."source_requests"
  DROP CONSTRAINT "source_requests_request_size_limit";

ALTER TABLE "public"."stripe_balance_transactions"
  DROP CONSTRAINT "stripe_balance_transactions_data_size_limit";

ALTER TABLE "public"."stripe_credit_notes"
  DROP CONSTRAINT "stripe_credit_notes_data_size_limit";

ALTER TABLE "public"."stripe_invoice_payments"
  DROP CONSTRAINT "stripe_invoice_payments_data_size_limit";

ALTER TABLE "public"."stripe_invoices"
  DROP CONSTRAINT "stripe_invoices_data_size_limit";

ALTER TABLE "public"."stripe_tax_rates"
  DROP CONSTRAINT "stripe_tax_rates_data_size_limit";

DROP FUNCTION "public"."connections_limit"();

DROP FUNCTION "public"."engine_calls_limit"();

DROP FUNCTION "public"."exchange_rates_limit"();

DROP FUNCTION "public"."export_jobs_limit"();

DROP FUNCTION "public"."journal_runs_limit"();

DROP FUNCTION "public"."paypal_transactions_limit"();

DROP FUNCTION "public"."shopify_agreements_limit"();

DROP FUNCTION "public"."shopify_balance_transactions_limit"();

DROP FUNCTION "public"."shopify_bulk_operations_limit"();

DROP FUNCTION "public"."shopify_order_transactions_limit"();

DROP FUNCTION "public"."shopify_orders_limit"();

DROP FUNCTION "public"."shopify_sale_taxes_limit"();

DROP FUNCTION "public"."shopify_sales_limit"();

DROP FUNCTION "public"."source_requests_limit"();

DROP FUNCTION "public"."stripe_balance_transactions_limit"();

DROP FUNCTION "public"."stripe_credit_notes_limit"();

DROP FUNCTION "public"."stripe_invoice_payments_limit"();

DROP FUNCTION "public"."stripe_invoices_limit"();

DROP FUNCTION "public"."stripe_tax_rates_limit"();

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

CREATE OR REPLACE FUNCTION public.sync_pending_ranges (
  p_connection_id uuid,
  p_entity        text,
  p_start         timestamp with time zone,
  p_end           timestamp with time zone,
  p_max_hours     integer                  DEFAULT 24
)
  RETURNS TABLE (
    range_start timestamp with time zone,
    range_end   timestamp with time zone
  )
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
declare
  v_gaps tstzmultirange;
  v_step interval;
begin
  if p_start is null or p_end is null or p_end < p_start then
    raise exception using errcode = 'FT104', message = 'a sync period needs a start before its end';
  end if;
  if not exists (select 1 from public.connections c where c.id = p_connection_id) then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  v_gaps := tstzmultirange(tstzrange(p_start, p_end, '[)'))
    - coalesce((select s.covered from public.sync_coverage s
                 where s.connection_id = p_connection_id and s.entity = p_entity),
               '{}'::tstzmultirange);

  if coalesce(p_max_hours, 0) <= 0 then
    return query
      select lower(r), upper(r) from unnest(v_gaps) r where not isempty(r) order by lower(r);
    return;
  end if;

  v_step := make_interval(hours => p_max_hours);
  return query
    select s, least(s + v_step, upper(r))
      from unnest(v_gaps) r,
           lateral generate_series(lower(r), upper(r) - interval '1 microsecond', v_step) s
     where not isempty(r)
     order by s;
end;
$function$;

-- Invoice PDFs have no size quota of their own (ground rule 4.4); the
-- project's global upload limit applies.
update storage.buckets
   set file_size_limit = null
 where id = 'stripe-invoice-pdfs';
