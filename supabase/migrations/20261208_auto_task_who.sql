-- my_auto_tasks: «с кем задача» у задач кабинета (карточка docs/tasks/2026-12-08-avtozadachi-stolbik.md, замечание Жанны 08.12.2026).
-- also — имена остальных людей, у кого есть эта же задача кабинета хотя бы по одной из её фирм:
--   eds / fno — все люди фирмы (кабинет ставит их каждому в фирме);
--   stat      — только те, кто видит робота «Статистика» в этой фирме (владелец, без ограничения роботов или «Статистика» в списке);
--   ls        — только те, кто запускает роботов UiPath (как и сама задача).
--   Администратор ESEP — так же, по членству в фирме. Заблокированные и в архиве — нет. Только имя, без почты и телефона.
-- Тело my_auto_tasks есть только в базе — правка вставкой фрагмента между 'kind', min(kind), и 'items', jsonb_agg( .
-- Повторный запуск заменяет фрагмент целиком. Нет места — notice, без ошибки.

do $$
declare d text; a text := '''kind'', min(kind),'; g text := '''items'', jsonb_agg('; i int; j int;
  frag text := ' ''also'', (select coalesce(jsonb_agg(distinct coalesce(nullif(btrim(p.full_name), ''''), ''Без имени'')), ''[]''::jsonb)'
    || ' from public.memberships m join public.profiles p on p.id = m.user_id and p.blocked_at is null and p.archived_at is null'
    || ' where m.company_id = any(array_agg(rows.company_id)) and m.user_id <> (select auth.uid())'
    || ' and (min(rows.kind) <> ''stat'' or m.role = ''owner'' or m.robot_ids is null'
    || '      or exists (select 1 from public.robots r where r.code = ''statistics'' and r.id = any(m.robot_ids))'
    || '      or exists (select 1 from public.platform_admins pa where pa.user_id = m.user_id))'
    || ' and (min(rows.kind) <> ''ls'' or p.can_run_uipath or exists (select 1 from public.platform_admins pa where pa.user_id = m.user_id))),'
    || E'\n      ';
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'my_auto_tasks' limit 1;
  if d is null then raise notice 'my_auto_tasks: функция не найдена — пропущено'; return; end if;
  i := position(a in d); j := position(g in d);
  if i = 0 or j = 0 or j < i then raise notice 'my_auto_tasks: не найдено место для also — пропущено'; return; end if;
  d := left(d, i + length(a) - 1) || frag || substr(d, j);
  execute d;
end $$;
