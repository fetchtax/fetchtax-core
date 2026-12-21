-- A document whose lines don't add up to its total.
CREATE VIEW "public"."billing_documents_unbalanced" WITH (security_invoker=true) AS  SELECT d.run_id,
    d.connection_id,
    d.owner_id,
    d.source,
    d.source_entity_type,
    d.source_entity_id,
    d.document_kind,
    d.occurred_at,
    d.presentment_amount AS document_total,
    COALESCE(agg.line_total, (0)::numeric) AS line_total
   FROM (public.billing_documents d
     LEFT JOIN LATERAL ( SELECT sum(l.presentment_amount) AS line_total
           FROM public.billing_lines l
          WHERE ((l.run_id = d.run_id) AND (l.connection_id = d.connection_id) AND (l.source_entity_type = d.source_entity_type) AND (l.source_entity_id = d.source_entity_id) AND (l.document_kind = d.document_kind))) agg ON (true))
  WHERE ((d.presentment_amount)::numeric <> COALESCE(agg.line_total, (0)::numeric));

COMMENT ON VIEW "public"."billing_documents_unbalanced" IS 'Billing documents whose lines do not add up to their total; journal_write_entries refuses to post them.';

REVOKE ALL ON TABLE "public"."billing_documents_unbalanced" FROM "authenticated";

GRANT SELECT ON TABLE "public"."billing_documents_unbalanced" TO "authenticated";

REVOKE ALL ON TABLE "public"."billing_documents_unbalanced" FROM "anon";
