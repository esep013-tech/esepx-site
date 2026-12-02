-- 02.12.2026 (решение Жанны):
-- 1) вместе с задачей «Разноска выписок банка за <месяц>» создаётся задача «Расчёты с контрагентами за <месяц>»
--    (срок как у разноски, крайний срок 18:00; фирмы — где подключён робот «Расчёты с контрагентами»);
-- 2) галочку по фирме в ней ставит кабинет, когда робот ДтКт отчитался по фирме (events);
-- 3) my_tasks отдаёт код робота задачи — в задаче кнопка «Запустить проверку».

create or replace function private.dtkt_task_make()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare tid uuid; per text; rb uuid; adm uuid;
begin
  if new.auto_key is not null or new.title !~* '^Разноска выписок банка за ' then return new; end if;
  per := regexp_replace(new.title, '^Разноска выписок банка за\s+', '', 'i');
  select id into rb from public.robots where code = 'counterparty_debts';
  select v::uuid into adm from private.settings where k = 'robot_tasks_user';
  insert into public.user_tasks(title, body, created_by, assignee_id, due_date, deadline, deadline_time, need_review, auto_key)
  values ('Расчёты с контрагентами за ' || per,
          'Робот «Расчёты с контрагентами» проверяет расчёты с контрагентами за ' || per || '. Кнопка «Запустить проверку» — в задаче. Галочки по фирмам ставит кабинет, когда робот отработал по фирме; фирма без галочки — робот по ней не прошёл. Отчёт — [«Расчёты с контрагентами»](#debts).',
          new.created_by, new.assignee_id, new.due_date, coalesce(new.deadline, new.due_date), '18:00', false, 'robot:dtkt:' || new.id)
  on conflict (auto_key) where auto_key is not null do nothing returning id into tid;
  if tid is not null then
    insert into public.user_task_firms(task_id, company_id)
      select tid, co.id from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null and co.onec_url is not null
       where cr.robot_id = rb and cr.enabled and cr.status = 'active'
         and (new.assignee_id = adm or exists (select 1 from public.memberships m where m.company_id = co.id and m.user_id = new.assignee_id));
    if not exists (select 1 from public.user_task_firms where task_id = tid) then delete from public.user_tasks where id = tid; end if;
  end if;
  return new;
exception when others then return new;
end $function$;

drop trigger if exists dtkt_task_make on public.user_tasks;
create trigger dtkt_task_make after insert on public.user_tasks for each row execute function private.dtkt_task_make();

-- отметка фирмы в задачах ДтКт: робот записал отчёт по фирме
create or replace function private.dtkt_task_mark()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare k text;
begin
  if new.company_id is null or new.robot_id is distinct from (select id from public.robots where code = 'counterparty_debts') then return new; end if;
  for k in select t.auto_key from public.user_tasks t join public.user_task_firms f on f.task_id = t.id and f.company_id = new.company_id and f.done_at is null
            where t.auto_key like 'robot:dtkt:%' and t.status in ('new', 'work') loop
    perform private.robot_task_mark(k, new.company_id);
  end loop;
  return new;
exception when others then return new;
end $function$;

drop trigger if exists dtkt_task_mark on public.events;
create trigger dtkt_task_mark after insert on public.events for each row execute function private.dtkt_task_mark();

-- my_tasks: + 'robot' — код робота задачи от кабинета (для кнопки «Запустить проверку»)
do $$ declare d text; begin
  d := pg_get_functiondef('public.my_tasks'::regproc);
  if position('''robot'',' in d) = 0 then
    d := replace(d, '''opts'', t.opts,', '''opts'', t.opts, ''robot'', case split_part(t.auto_key, '':'', 2) when ''diag'' then ''esf_diagnostics'' when ''poa'' then ''powers_of_attorney'' when ''docs'' then ''missing_docs'' when ''dtkt'' then ''counterparty_debts'' end,');
    execute d;
  end if;
end $$;

-- 02.12.2026: названия задач — как роботы в кабинете («Расчёты с контрагентами за <месяц>»; понедельник: 4. Диагностика поступлений и реализаций, 5. Доверенности под контролем, 6. Журнал отсутствующих оригиналов); применено replace в функциях.
