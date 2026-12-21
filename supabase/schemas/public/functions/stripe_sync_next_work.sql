-- The next pieces of detail work for a connection, after its lists are
-- stored, at most p_limit, in this order (objects first, because a fetched
-- invoice can bring lines and a PDF):
--   object  a referenced object that isn't stored yet: a tax rate of an
--           invoice or credit note, or the invoice of an invoice payment.
--           Fetch `path` and upsert the object into `target_table`.
--   lines   an invoice or credit note whose line items are cut off. Fetch
--           `path` (100 lines after `starting_after`) and pass them to
--           stripe_append_lines.
--   pdf     an invoice whose PDF isn't archived. Download `url` and store it
--           at `storage_path`, then set pdf_path.
CREATE OR REPLACE FUNCTION public.stripe_sync_next_work (
  p_connection_id uuid,
  p_limit         integer DEFAULT 10
)
  RETURNS TABLE (
    kind           text,
    stripe_id      text,
    path           text,
    target_table   text,
    starting_after text,
    url            text,
    storage_path   text
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
select w.* from (
  (
    select 'object', r.id, '/v1/tax_rates/' || r.id, 'stripe_tax_rates', null::text, null::text, null::text
      from (select distinct unnest(i.tax_rate_ids) id from public.stripe_invoices i where i.connection_id = p_connection_id
            union
            select distinct unnest(c.tax_rate_ids) from public.stripe_credit_notes c where c.connection_id = p_connection_id) r
     where not exists (select 1 from public.stripe_tax_rates t where t.connection_id = p_connection_id and t.stripe_id = r.id)
    union all
    select distinct 'object', p.invoice_id, '/v1/invoices/' || p.invoice_id, 'stripe_invoices', null, null, null
      from public.stripe_invoice_payments p
     where p.connection_id = p_connection_id
       and p.invoice_id is not null
       and not exists (select 1 from public.stripe_invoices i where i.connection_id = p_connection_id and i.stripe_id = p.invoice_id)
    limit greatest(coalesce(p_limit, 10), 1)
  )
  union all
  (
    select 'lines', x.stripe_id, x.path, x.tbl, x.data -> 'lines' -> 'data' -> -1 ->> 'id', null, null
      from (select i.stripe_id, '/v1/invoices/' || i.stripe_id || '/lines' path, 'stripe_invoices' tbl, i.data
              from public.stripe_invoices i where i.connection_id = p_connection_id and i.lines_has_more
            union all
            select c.stripe_id, '/v1/credit_notes/' || c.stripe_id || '/lines', 'stripe_credit_notes', c.data
              from public.stripe_credit_notes c where c.connection_id = p_connection_id and c.lines_has_more) x
    limit greatest(coalesce(p_limit, 10), 1)
  )
  union all
  (
    select 'pdf', i.stripe_id, null, 'stripe_invoices', null, i.data ->> 'invoice_pdf',
           i.owner_id || '/' || i.connection_id || '/' || i.stripe_id || '.pdf'
      from public.stripe_invoices i
     where i.connection_id = p_connection_id
       and i.pdf_path is null
       and coalesce(i.data ->> 'invoice_pdf', '') <> ''
       and not i.lines_has_more
    limit greatest(coalesce(p_limit, 10), 1)
  )
) w (kind, stripe_id, path, target_table, starting_after, url, storage_path)
order by case w.kind when 'object' then 1 when 'lines' then 2 else 3 end, w.stripe_id
limit greatest(coalesce(p_limit, 10), 1)
$function$;

REVOKE ALL ON FUNCTION "public"."stripe_sync_next_work"(uuid, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."stripe_sync_next_work"(uuid, integer) TO "authenticated";
