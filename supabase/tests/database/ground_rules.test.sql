-- Checks that hold for every table and function in the engine (ground rules
-- 3.5-3.8 and 4). They cover future tables too, so a new table that forgets
-- row level security, an owner or its category fails here.
begin;
create extension if not exists pgtap with schema extensions;
select plan(7);

select is(
  (select array_agg(c.relname::text order by c.relname)
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity),
  null,
  'every public table has row level security enabled'
);

select is(
  (select array_agg(c.relname::text order by c.relname)
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'r'
      and coalesce(obj_description(c.oid, 'pg_class'), '') !~ 'category: (temporary|expiring|persistent|reference)'),
  null,
  'every public table states its data category in its comment'
);

select is(
  (select array_agg(c.relname::text order by c.relname)
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'r'
      and obj_description(c.oid, 'pg_class') ~ 'category: (temporary|expiring)'
      and not exists (
        select 1 from pg_attribute a
         where a.attrelid = c.oid and a.attname = 'expires_at' and a.attnotnull and not a.attisdropped)),
  null,
  'every temporary and expiring table has expires_at not null'
);

select is(
  (select array_agg(c.relname::text order by c.relname)
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'r'
      and coalesce(obj_description(c.oid, 'pg_class'), '') !~ 'category: reference'
      and not exists (
        select 1 from pg_constraint k
          join pg_attribute a on a.attrelid = k.conrelid and a.attnum = any (k.conkey)
         where k.conrelid = c.oid and k.contype = 'f' and a.attname = 'owner_id'
           and k.confrelid = 'auth.users'::regclass and k.confdeltype = 'c')),
  null,
  'every public table has owner_id referencing auth.users on delete cascade'
);

select is(
  (select array_agg(c.relname::text || ':' || cmd order by c.relname, cmd)
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    cross join unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE']) as cmd
    where n.nspname = 'public' and c.relkind = 'r'
      -- Users always read and delete their rows (ground rules 3.6, 5). They
      -- may be denied insert and update entirely (connections, reference
      -- tables), but a privilege without a policy is an error.
      and (cmd in ('SELECT', 'DELETE') or has_table_privilege('authenticated', c.oid, cmd))
      and not (cmd = 'DELETE' and coalesce(obj_description(c.oid, 'pg_class'), '') ~ 'category: reference')
      and not exists (select 1 from pg_policies p
                       where p.schemaname = 'public' and p.tablename = c.relname
                         and (p.cmd = cmd or p.cmd = 'ALL'))),
  null,
  'every public table has a policy for select and delete, and for every other operation users may do'
);

select is(
  (select array_agg(p.proname::text order by p.proname)
     from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef),
  null,
  'no function in public is security definer'
);

-- Migrations grant explicitly and only to authenticated (ground rules 3.4),
-- so signed-out callers get nothing, whatever the project's default
-- privileges are.
select is(
  (select array_agg(distinct c.relname::text order by c.relname::text)
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r', 'v', 'm', 'S')
      and case when c.relkind = 'S' then has_sequence_privilege('anon', c.oid, 'usage,select,update')
               else has_table_privilege('anon', c.oid, 'select,insert,update,delete') end),
  null,
  'anon has no privileges on any public table, view or sequence'
);

select * from finish();
rollback;
