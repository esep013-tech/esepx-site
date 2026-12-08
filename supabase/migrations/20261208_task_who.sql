-- my_tasks: «с кем задача и кто поставил» (карточка docs/tasks/2026-12-08-zadacha-kto.md, замечание Жанны 08.12.2026).
-- src    — откуда задача кабинета/робота: первая часть auto_key (stat, govreq, knp, oked, pay, trial…), у robot: — 'robot:<вид>';
--          кабинет переводит в «поставил кабинет» / «поставил робот «…»».
-- also   — у задач кабинета, раздаваемых каждому отдельно (auto_key кончается id исполнителя), имена остальных, у кого открыта такая же задача
--          (для «Реквизиты из статистики» / «Реквизиты от роботов» — та же фирма; у сделанной — те, кому её раздали тем же разом).
--          Только люди из фирм задачи, где состоит и сам пользователь (администратор ESEP — так же, без обхода); только имя — без почты и телефона.
-- co_who — соисполнители с id (кабинет пишет «Вы» по id, а не по имени — тёзки); видят, как и co, только постановщик и исполнитель.
-- Тело my_tasks есть только в базе — правка вставкой фрагмента между 'ak' и 'gov'. Повторный запуск заменяет фрагмент целиком
-- (на тесте и в бою — один и тот же код). Нет места — notice, без ошибки.

-- поиск «такой же задачи» по началу auto_key (like 'префикс%')
create index if not exists user_tasks_auto_key_pat on public.user_tasks (auto_key text_pattern_ops) where auto_key is not null;

do $$
declare d text; a text := '''ak'', t.auto_key is not null,'; g text := ' ''gov'', case'; i int; j int;
  frag text := ' ''src'', case when t.auto_key like ''robot:%'' then ''robot:'' || split_part(t.auto_key, '':'', 2) else nullif(split_part(t.auto_key, '':'', 1), '''') end,'
    || ' ''co_who'', case when t.created_by = (select auth.uid()) or t.assignee_id = (select auth.uid()) then coalesce((select jsonb_agg(jsonb_build_object(''id'', p.id, ''n'', coalesce(nullif(btrim(p.full_name), ''''), ''Без имени'')) order by p.full_name) from public.profiles p where p.id = any(t.co_ids)), ''[]''::jsonb) else ''[]''::jsonb end,'
    || ' ''also'', case when t.auto_key is not null and right(t.auto_key, 37) = '':'' || t.assignee_id::text then coalesce((select jsonb_agg(distinct coalesce(nullif(btrim(p2.full_name), ''''), ''Без имени''))'
    || '   from public.user_tasks t2 join public.profiles p2 on p2.id = t2.assignee_id'
    || '  where t2.id <> t.id and t2.assignee_id <> t.assignee_id'
    -- грубое окно по началу ключа — чтобы работал индекс user_tasks_auto_key_pat (like с вычисляемым образцом индекс не берёт)
    || '    and t2.auto_key ~>=~ case when t.auto_key ~ ''^(govreq|stat):'' then ''govreq:'' else split_part(t.auto_key, '':'', 1) || '':'' end'
    || '    and t2.auto_key ~<~ case when t.auto_key ~ ''^(govreq|stat):'' then ''stat:~'' else split_part(t.auto_key, '':'', 1) || '':~'' end'
    || '    and ((t.status = ''done'' and t2.auto_key like left(t.auto_key, length(t.auto_key) - 36) || ''%'')'
    || '      or (t.status <> ''done'' and t2.status <> ''done'' and t.auto_key !~ ''^(govreq|stat):'' and t2.auto_key like left(t.auto_key, length(t.auto_key) - 36) || ''%'')'
    || '      or (t.status <> ''done'' and t2.status <> ''done'' and t.auto_key ~ ''^(govreq|stat):'''
    || '          and (t2.auto_key like ''govreq:'' || split_part(t.auto_key, '':'', 2) || '':%'' or t2.auto_key like ''stat:'' || split_part(t.auto_key, '':'', 2) || '':%'')))'
    || '    and exists (select 1 from public.user_task_firms f'
    || '                  join public.memberships m1 on m1.company_id = f.company_id and m1.user_id = (select auth.uid())'
    || '                  join public.memberships m2 on m2.company_id = f.company_id and m2.user_id = t2.assignee_id'
    || '                 where f.task_id = t.id)), ''[]''::jsonb) else ''[]''::jsonb end,';
begin
  d := pg_get_functiondef('public.my_tasks()'::regprocedure);
  i := position(a in d); j := position(g in d);
  if i = 0 or j = 0 or j < i then raise notice 'my_tasks: не найдено место для src/co_who/also — пропущено'; return; end if;
  d := left(d, i + length(a) - 1) || frag || substr(d, j);
  execute d;
end $$;
