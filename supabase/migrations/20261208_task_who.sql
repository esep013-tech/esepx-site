-- my_tasks: «с кем задача и кто поставил» (карточка docs/tasks/2026-12-08-zadacha-kto.md, замечание Жанны 08.12.2026).
-- src  — откуда задача кабинета/робота: первая часть auto_key (stat, govreq, knp, oked, pay, trial…), у robot: — 'robot:<вид>'; кабинет переводит в «поставил кабинет» / «поставил робот «…»».
-- also — у задач кабинета, раздаваемых каждому отдельно (auto_key кончается id исполнителя), имена остальных, у кого открыта такая же задача
--        (для «Реквизиты из статистики» / «Реквизиты от роботов» — та же фирма; у сделанной — те, кому её раздали тем же разом). Только люди из фирм задачи, где состоит и сам пользователь
--        (администратор ESEP видит всех); только имя — без почты и телефона.
-- Тело my_tasks есть только в базе — правка заменой строки, как в 20261208_task_auto_flag.sql; повторно не добавляет.
do $$
declare d text;
begin
  d := pg_get_functiondef('public.my_tasks()'::regprocedure);
  if position('''also'',' in d) = 0 then
    if position('''ak'', t.auto_key is not null,' in d) = 0 then raise notice 'my_tasks: не найдено место для src/also — пропущено';
    else
      d := replace(d, '''ak'', t.auto_key is not null,', '''ak'', t.auto_key is not null,'
        || ' ''src'', case when t.auto_key like ''robot:%'' then ''robot:'' || split_part(t.auto_key, '':'', 2) else nullif(split_part(t.auto_key, '':'', 1), '''') end,'
        || ' ''also'', case when t.auto_key is not null and right(t.auto_key, 37) = '':'' || t.assignee_id::text then coalesce((select jsonb_agg(distinct coalesce(nullif(btrim(p2.full_name), ''''), ''Без имени''))'
        || '   from public.user_tasks t2 join public.profiles p2 on p2.id = t2.assignee_id'
        || '  where t2.id <> t.id and t2.assignee_id <> t.assignee_id and t2.auto_key is not null'
        || '    and case when t.auto_key ~ ''^(govreq|stat):'' then t2.auto_key ~ (''^(govreq|stat):'' || split_part(t.auto_key, '':'', 2) || '':'')'
        || '             else left(t2.auto_key, length(t.auto_key) - 36) = left(t.auto_key, length(t.auto_key) - 36) end'
        || '    and ((t.status <> ''done'' and t2.status <> ''done'') or (t.status = ''done'' and left(t2.auto_key, length(t.auto_key) - 36) = left(t.auto_key, length(t.auto_key) - 36)))'
        || '    and (exists (select 1 from public.platform_admins pa where pa.user_id = (select auth.uid()))'
        || '         or exists (select 1 from public.user_task_firms f'
        || '                     join public.memberships m1 on m1.company_id = f.company_id and m1.user_id = (select auth.uid())'
        || '                     join public.memberships m2 on m2.company_id = f.company_id and m2.user_id = t2.assignee_id'
        || '                    where f.task_id = t.id))), ''[]''::jsonb) else ''[]''::jsonb end,');
      execute d;
    end if;
  end if;
end $$;
