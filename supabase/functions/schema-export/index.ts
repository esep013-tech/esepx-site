// ВРЕМЕННАЯ функция (03.12.2026): выгрузка СХЕМЫ кабинета (без данных клиентов) для тестового проекта esep-test.
// Отдаёт JSON {steps:[{name, sql}]}. Доступ — только с заголовком x-export-key = секрет EXPORT_KEY.
// Данные: только справочники (роботы, формы, КБК, ОКЭД, праздники, версия). Секреты (private.settings, vault), cron — не выгружаются.
// После переноса — отключить (вернуть 410) и удалить.
import postgres from 'npm:postgres@3.4.4';

const REF_TABLES = ['public.robots', 'public.tax_forms', 'public.kbk', 'public.oked', 'private.days_off', 'private.work_weekends', 'public.app_version', 'public.billing_settings'];

Deno.serve(async (req) => {
  const key = Deno.env.get('EXPORT_KEY') || (globalThis as any).EXPORT_KEY;
  if (!key || req.headers.get('x-export-key') !== key) return new Response('forbidden', { status: 403 });
  const sql = postgres(Deno.env.get('SUPABASE_DB_URL')!, { prepare: false });
  try {
    const one = async (q: string) => (await sql.unsafe(q)).map((r: any) => r.ddl as string);
    const S = `('public','private')`;
    const steps: { name: string; sql: string[] }[] = [];
    steps.push({ name: 'schemas', sql: [
      'create schema if not exists private',
      'create extension if not exists pgcrypto with schema extensions',
      'create extension if not exists "uuid-ossp" with schema extensions',
      'create extension if not exists pg_net',
      'create extension if not exists pg_cron',
    ] });
    steps.push({ name: 'sequences', sql: await one(`select format('create sequence if not exists %I.%I', schemaname, sequencename) ddl from pg_sequences where schemaname in ${S}`) });
    steps.push({ name: 'enums', sql: await one(`select format('create type %I.%I as enum (%s)', n.nspname, t.typname, (select string_agg(quote_literal(e.enumlabel), ',' order by e.enumsortorder) from pg_enum e where e.enumtypid=t.oid)) ddl
      from pg_type t join pg_namespace n on n.oid=t.typnamespace where n.nspname in ${S} and t.typtype='e'`) });
    steps.push({ name: 'tables', sql: await one(`select format('create table %I.%I (%s)', n.nspname, c.relname,
      (select string_agg(format('%I %s%s%s', a.attname, format_type(a.atttypid,a.atttypmod),
        case when a.attidentity in ('a','d') then ' generated '||case a.attidentity when 'a' then 'always' else 'by default' end||' as identity'
             when a.attgenerated='s' then ' generated always as ('||pg_get_expr(d.adbin,d.adrelid)||') stored'
             when d.adbin is not null then ' default '||pg_get_expr(d.adbin,d.adrelid) else '' end,
        case when a.attnotnull then ' not null' else '' end), ', ' order by a.attnum)
       from pg_attribute a left join pg_attrdef d on d.adrelid=a.attrelid and d.adnum=a.attnum where a.attrelid=c.oid and a.attnum>0 and not a.attisdropped)) ddl
      from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname in ${S} and c.relkind='r' order by n.nspname, c.relname`) });
    steps.push({ name: 'functions', sql: await one(`select pg_get_functiondef(p.oid) ddl from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where n.nspname in ${S} and p.prokind in ('f','p') and not exists (select 1 from pg_depend d where d.objid=p.oid and d.deptype='e')`) });
    steps.push({ name: 'keys', sql: await one(`select format('alter table %I.%I add constraint %I %s', n.nspname, c.relname, co.conname, pg_get_constraintdef(co.oid)) ddl
      from pg_constraint co join pg_class c on c.oid=co.conrelid join pg_namespace n on n.oid=c.relnamespace
      where n.nspname in ${S} and co.contype in ('p','u','c','x') order by case co.contype when 'p' then 0 else 1 end`) });
    steps.push({ name: 'foreign_keys', sql: await one(`select format('alter table %I.%I add constraint %I %s', n.nspname, c.relname, co.conname, pg_get_constraintdef(co.oid)) ddl
      from pg_constraint co join pg_class c on c.oid=co.conrelid join pg_namespace n on n.oid=c.relnamespace
      where n.nspname in ${S} and co.contype='f'`) });
    steps.push({ name: 'indexes', sql: await one(`select i.indexdef ddl from pg_indexes i where i.schemaname in ${S}
      and not exists (select 1 from pg_constraint co join pg_class ci on ci.oid=co.conindid where ci.relname=i.indexname)`) });
    steps.push({ name: 'triggers', sql: await one(`select pg_get_triggerdef(t.oid) ddl from pg_trigger t join pg_class c on c.oid=t.tgrelid join pg_namespace n on n.oid=c.relnamespace
      join pg_proc p on p.oid=t.tgfoid join pg_namespace pn on pn.oid=p.pronamespace
      where not t.tgisinternal and (n.nspname in ${S} or pn.nspname in ${S})`) });
    steps.push({ name: 'rls', sql: await one(`select format('alter table %I.%I enable row level security', n.nspname, c.relname) ddl
      from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname in ${S} and c.relkind='r' and c.relrowsecurity`) });
    steps.push({ name: 'policies', sql: await one(`select format('create policy %I on %I.%I as %s for %s to %s%s%s', policyname, schemaname, tablename, permissive, cmd,
      array_to_string(roles, ','), case when qual is not null then ' using ('||qual||')' else '' end, case when with_check is not null then ' with check ('||with_check||')' else '' end) ddl
      from pg_policies where schemaname in ${S}`) });
    // права: таблицы и функции — как в боевом проекте
    steps.push({ name: 'grants', sql: [
      ...(await one(`select format('revoke all on all tables in schema %I from anon, authenticated', s) ddl from unnest(array['public','private']) s`)),
      ...(await one(`select format('grant %s on %I.%I to %I', string_agg(privilege_type, ', '), table_schema, table_name, grantee) ddl
        from information_schema.role_table_grants where table_schema in ${S} and grantee in ('anon','authenticated','service_role') group by table_schema, table_name, grantee`)),
      ...(await one(`select format('revoke execute on function %s from public, anon, authenticated', p.oid::regprocedure) ddl
        from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname in ${S} and p.prokind='f'`)),
      ...(await one(`select format('grant execute on function %s to %I', p.oid::regprocedure, case when a.grantee=0 then 'public' else pg_get_userbyid(a.grantee) end) ddl
        from pg_proc p join pg_namespace n on n.oid=p.pronamespace cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
        where n.nspname in ${S} and p.prokind='f' and a.privilege_type='EXECUTE' and (a.grantee=0 or pg_get_userbyid(a.grantee) in ('anon','authenticated','service_role'))`)),
      'grant usage on schema public to anon, authenticated, service_role',
    ] });
    steps.push({ name: 'realtime', sql: await one(`select format('alter publication supabase_realtime add table %I.%I', schemaname, tablename) ddl from pg_publication_tables where pubname='supabase_realtime'`) });
    const data: string[] = [];
    for (const t of REF_TABLES) {
      const rows = await sql.unsafe(`select coalesce(json_agg(x), '[]'::json) j from ${t} x`);
      const j = JSON.stringify(rows[0].j);
      if (j !== '[]') data.push(`insert into ${t} select * from json_populate_recordset(null::${t}, ${'$json$' + j + '$json$'}) on conflict do nothing`);
    }
    steps.push({ name: 'reference_data', sql: data });
    return Response.json({ steps });
  } catch (e) {
    return Response.json({ error: String(e) }, { status: 500 });
  } finally { await sql.end(); }
});
