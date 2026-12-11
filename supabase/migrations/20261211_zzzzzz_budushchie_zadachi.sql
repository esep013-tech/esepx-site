-- Будущие задачи (карточка docs/tasks/2026-12-11-budushchie-zadachi.md; Жанна 11.12.2026).
--   Повторы «Каждый месяц / квартал / полгода / год» создают следующую задачу за месяц до срока. Она лежит в свёрнутом блоке
--   «Будущие задачи» до user_tasks.show_from — момента, когда задача появлялась раньше (за lead рабочих дней до срока, at '9' — в 9:00).
--   Ежедневные и еженедельные повторы — как раньше (решение по вопросу карточки: «да», по умолчанию).
--   Перенос срока будущей (и любой созданной повтором) задачи — разовый: repeat_next / repeat_day / deadline_day не меняются,
--   show_from пересчитывается от нового срока (trigger task_show_follow). Дубль по периоду не создаётся (rep_date — период серии).
--   «Повторы и шаблоны» → «Изменить» — перенос постоянный, как раньше (task_series_reset). Удалили будущую задачу — повтор не
--   прекращается, этот период пропускается (task_delete). «Оплате налогов» комментарии — в день появления, не при создании заранее.
--   Приостановленные фирмы — сверка ещё раз в день появления (rep_sync). Отчёт робота фирму в будущей задаче не отмечает.
--   tasks_year_end: декабрьская задача уже создана заранее — ей дописываются правила конца года, вторая не создаётся.
-- Тела функций есть только в базе. Маленькие правки — вставкой по опоре (точный текст); tasks_repeat и tasks_year_end — целиком,
-- но только если их тело совпадает с тем, от которого писалась правка (md5 prosrc, сняты с esep-test 11.12.2026).
-- Не нашлась опора / тело другое — правка пропускается, след private.settings 'schema_warn:budushchie_<функция>' («Управление» → «Ошибки»),
-- файл не падает (sync.sh — одна транзакция на файл). Повторный запуск безопасен: уже исправленное не трогает (метка в теле).

alter table public.user_tasks add column if not exists show_from timestamptz;   -- null — видна сразу (все прежние задачи)
alter table public.user_tasks add column if not exists rep_date date;           -- период серии: repeat_next, от которого создана задача
alter table public.user_tasks add column if not exists rep_sync jsonb;          -- {in, susp}: фирмы повтора для сверки в день появления
create index if not exists user_tasks_series_rep on public.user_tasks (series_id, rep_date) where rep_date is not null;
create index if not exists user_tasks_rep_sync on public.user_tasks (show_from) where rep_sync is not null;

-- когда задача появляется в обычных разделах: за lead рабочих дней до base (по умолчанию 3), at '9' — в 9:00, иначе с начала дня (Алматы, +5)
create or replace function private.task_show_at(p_base date, p_opts jsonb)
 returns timestamptz language sql stable set search_path to ''
as $function$
  select ((private.minus_workdays(p_base, case when (p_opts->>'lead') ~ '^[0-5]$' then (p_opts->>'lead')::int else 3 end)
           + case when coalesce(p_opts->>'at', '') = '9' then time '09:00' else time '00:00' end) - interval '5 hours') at time zone 'UTC'
$function$;
revoke all on function private.task_show_at(date, jsonb) from public;

-- перенесли срок будущей задачи — дата появления считается от нового срока (раньше — значит раньше появится; уже прошла — задача сразу в обычных разделах)
create or replace function private.task_show_follow()
 returns trigger language plpgsql set search_path to ''
as $function$
begin
  if old.show_from > now() and new.show_from is not distinct from old.show_from
     and (new.due_date is distinct from old.due_date or new.deadline is distinct from old.deadline) and coalesce(new.due_date, new.deadline) is not null then
    new.show_from := private.task_show_at(coalesce(new.due_date, new.deadline), new.opts);
  end if;
  return new;
end $function$;
revoke all on function private.task_show_follow() from public;
drop trigger if exists task_show_follow on public.user_tasks;
create trigger task_show_follow before update of due_date, deadline on public.user_tasks for each row execute function private.task_show_follow();

-- «Разноска выписок банка за …»: перенос срока и даты появления — и у спутника «Расчёты с контрагентами за …»
create or replace function private.dtkt_task_follow()
 returns trigger language plpgsql security definer set search_path to ''
as $function$
begin
  if new.auto_key is null and new.title ~* '^Разноска выписок банка за ' and (new.due_date is distinct from old.due_date or new.show_from is distinct from old.show_from) then
    -- крайний срок спутника: срок разноски сдвинули позже — сдвигается на столько же; срок никогда не позже крайнего
    update public.user_tasks set due_date = new.due_date, show_from = new.show_from,
           deadline = case when deadline is null or new.due_date is null then deadline
                           else greatest(private.next_workday(deadline + case when old.due_date is not null and new.due_date > old.due_date then new.due_date - old.due_date else 0 end), new.due_date) end,
           updated_at = now() where auto_key = 'robot:dtkt:' || new.id and status <> 'done';
  end if;
  return null;
exception when others then return null;
end $function$;
revoke all on function private.dtkt_task_follow() from public;
drop trigger if exists dtkt_task_follow on public.user_tasks;
create trigger dtkt_task_follow after update of due_date, show_from on public.user_tasks for each row execute function private.dtkt_task_follow();

-- правка тела вставкой по опоре: p_pairs — {найти, заменить, найти, заменить…} (точный текст, ровно одно вхождение); p_mark — метка «уже исправлено»
create or replace function pg_temp.bz_patch(p_sig text, p_key text, p_mark text, p_pairs text[]) returns void language plpgsql as $f$
declare d text; err text; i int := 1;
begin
  if to_regprocedure(p_sig) is null then err := 'функция ' || p_sig || ' не найдена';
  else
    d := pg_get_functiondef(to_regprocedure(p_sig));
    if position(p_mark in d) = 0 then
      while i < coalesce(array_length(p_pairs, 1), 0) and err is null loop
        if (length(d) - length(replace(d, p_pairs[i], ''))) / greatest(length(p_pairs[i]), 1) <> 1 then err := 'не найдена опора «' || left(p_pairs[i], 80) || '»';
        else d := replace(d, p_pairs[i], p_pairs[i + 1]); end if;
        i := i + 2;
      end loop;
      if err is null then begin execute d; exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end; end if;
    end if;
    if err is null and position(p_mark in pg_get_functiondef(to_regprocedure(p_sig))) = 0 then err := 'правки нет в теле функции'; end if;
  end if;
  if err is not null then
    insert into private.settings (k, v) values ('schema_warn:budushchie_' || p_key, to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261211_zzzzzz_budushchie_zadachi.sql: ' || err)
    on conflict (k) do update set v = excluded.v;
    raise notice 'budushchie_%: %', p_key, err;
  else
    delete from private.settings where k = 'schema_warn:budushchie_' || p_key;
  end if;
end $f$;

-- кабинет: дата появления задачи
select pg_temp.bz_patch('public.my_tasks()', 'my_tasks', '''show_from'', t.show_from', array[
  '''reg'', t.reg,', '''reg'', t.reg, ''show_from'', t.show_from,']);
select pg_temp.bz_patch('public.my_task_series()', 'my_task_series', '''show_from'', t.show_from', array[
  '''next'', t.repeat_next,', '''next'', t.repeat_next, ''rday'', t.repeat_day, ''show_from'', t.show_from,']);
-- утренняя сводка: будущие задачи не называем
select pg_temp.bz_patch('public.notify_digest_data(uuid,text)', 'notify_digest_data', 'u.show_from <= now()', array[
  'u.status <> ''done'' and greatest(u.due_date, u.deadline) <= d', 'u.status <> ''done'' and greatest(u.due_date, u.deadline) <= d and (u.show_from is null or u.show_from <= now())']);
-- отчёт робота не отмечает фирму в будущей задаче (иначе отчёт за этот месяц закроет фирму в задаче следующего)
select pg_temp.bz_patch('private.robot_task_mark(text,uuid)', 'robot_task_mark', 'show_from <= now()', array[
  'where auto_key = p_key for update;', 'where auto_key = p_key and (show_from is null or show_from <= now()) for update;']);
select pg_temp.bz_patch('private.dtkt_task_mark()', 'dtkt_task_mark', 't.show_from <= now()', array[
  'where t.auto_key like ''robot:dtkt:%'' and t.status in (''new'', ''work'')', 'where t.auto_key like ''robot:dtkt:%'' and t.status in (''new'', ''work'') and (t.show_from is null or t.show_from <= now())']);
-- спутник «Расчёты с контрагентами за …» будущей разноски — тоже будущий
select pg_temp.bz_patch('private.dtkt_task_make()', 'dtkt_task_make', 'new.show_from)', array[
  'need_review, auto_key)', 'need_review, auto_key, show_from)',
  '''robot:dtkt:'' || new.id)', '''robot:dtkt:'' || new.id, new.show_from)']);
-- перенос срока задачи, созданной повтором, — разовый: график серии (repeat_next, число месяца) не меняется
select pg_temp.bz_patch('public.task_save(uuid,text,text,uuid,date,boolean,uuid[],text,integer,time without time zone,integer)', 'task_save', 't.rep_date is not null', array[
  'repeat_day = rd, repeat_next = rn, updated_at = now() where id = p_id;',
  'repeat_day = case when t.rep_date is not null and t.repeat_kind is not distinct from rk and t.repeat_every = re then t.repeat_day else rd end,'
  || ' repeat_next = case when t.rep_date is not null and t.repeat_kind is not distinct from rk and t.repeat_every = re then t.repeat_next else rn end, updated_at = now() where id = p_id;']);
select pg_temp.bz_patch('public.task_set_deadline(uuid,date,boolean)', 'task_set_deadline', 't.rep_date is not null', array[
  'deadline_day = case when p_deadline is not null then extract(day from p_deadline)::int end,',
  'deadline_day = case when t.rep_date is not null and t.deadline_day is not null then t.deadline_day when p_deadline is not null then extract(day from p_deadline)::int end,']);
select pg_temp.bz_patch('public.task_set_opts(uuid,jsonb)', 'task_set_opts', 't.rep_date is not null', array[
  E'  if o is null then return; end if;\n',
  E'  if o is null then return; end if;\n'
  || E'  -- задача создана повтором и правила те же — даты не пересчитываем: перенос срока разовый (будущие задачи, 11.12.2026)\n'
  || E'  if t.rep_date is not null and o is not distinct from t.opts then\n'
  || E'    if pf is not null then update public.user_tasks set plan_min = nullif(least(pf * (select count(*) from public.user_task_firms f where f.task_id = p_task), 6000), 0) where id = p_task; end if;\n'
  || E'    return;\n  end if;\n']);

-- удалили будущую задачу повтора — повтор серии не прекращается: переходит к прошлой задаче серии, этот период пропускается
select pg_temp.bz_patch('public.task_delete(uuid)', 'task_delete', 'этот период пропускается', array[
  E'  delete from public.user_tasks where id = p_task and created_by = (select auth.uid());\n',
  E'  -- будущая задача повтора: повтор переходит к прошлой задаче серии (repeat_next — уже следующий период), этот период пропускается (11.12.2026)\n'
  || E'  update public.user_tasks z set repeat_kind = d.repeat_kind, repeat_every = d.repeat_every, repeat_day = d.repeat_day, repeat_next = d.repeat_next, updated_at = now()\n'
  || E'    from public.user_tasks d\n'
  || E'   where d.id = p_task and d.created_by = (select auth.uid()) and d.repeat_kind is not null and d.rep_date is not null and d.show_from > now()\n'
  || E'     and z.id = (select p.id from public.user_tasks p where p.series_id = d.series_id and p.id <> d.id order by coalesce(p.rep_date, p.due_date, p.deadline) desc nulls last, p.created_at desc limit 1);\n'
  || E'  delete from public.user_tasks where id = p_task and created_by = (select auth.uid());\n']);

-- «Повторы и шаблоны» → «Изменить»: перенос срока постоянный — меняет число повтора, как было до будущих задач
-- (окно самой задачи — разовый перенос). Кабинет вызывает после task_save / task_set_deadline / task_set_opts.
create or replace function public.task_series_reset(p_task uuid, p_due date, p_deadline date)
 returns void language plpgsql security definer set search_path to ''
as $function$
declare me uuid := (select auth.uid()); t record; rd int;
begin
  select * into t from public.user_tasks where id = p_task;
  if t.id is null or me is null or t.created_by <> me then raise exception 'Изменить задачу может только тот, кто её поставил'; end if;
  -- задача не из повтора (rep_date нет) — task_save уже пересчитал график; задача конца года — даты задаёт кабинет
  if t.repeat_kind is null or t.rep_date is null or p_due is null or (t.opts->>'ye') = '1' then return; end if;
  rd := case when t.repeat_kind = 'month' then extract(day from p_due)::int end;
  update public.user_tasks set repeat_day = rd, repeat_next = private.task_next(p_due, t.repeat_kind, t.repeat_every, rd),
         deadline_day = case when p_deadline is not null then extract(day from p_deadline)::int end, updated_at = now()
   where id = p_task;
  -- правила задачи (число месяца, с выходного назад, последний рабочий день) — пересчёт как раньше в task_set_opts
  if t.opts is not null then
    update public.user_tasks set rep_date = null where id = p_task;
    perform public.task_set_opts(p_task, t.opts);
    update public.user_tasks set rep_date = t.rep_date where id = p_task;
  end if;
end $function$;
revoke all on function public.task_series_reset(uuid, date, date) from public, anon, authenticated, service_role;
grant execute on function public.task_series_reset(uuid, date, date) to authenticated, service_role;

-- tasks_repeat целиком (новый параметр p_today — для проверки на тесте: select private.tasks_repeat('2026-12-26'))
do $$
declare err text; d text; old_md5 constant text := 'db5c5173a53c9e05107b3eab91bcce34';
  nb constant text := $nb$
create function private.tasks_repeat(p_today date default null)
 returns integer language plpgsql security definer set search_path to ''
as $function$
declare t record; nid uuid; n int := 0; today date := coalesce(p_today, (now() + interval '5 hours')::date);
  hh time := case when p_today is null then (now() + interval '5 hours')::time else time '23:59' end;
  a date; due date; dl date; m0 date; back boolean; per date; sf timestamptz; sid uuid; ex uuid; fin uuid[]; fsus uuid[];
begin
  -- задача конца года «Оплата налогов за декабрь»: 31 декабря прошло — крайний срок становится 25 января
  update public.user_tasks set deadline = private.next_workday(make_date(extract(year from deadline)::int + 1, 1, 25)), opts = opts || '{"ye_moved": true}'::jsonb, updated_at = now()
   where (opts->>'ye') = '1' and (opts->>'ye_moved') is null and status <> 'done' and private.task_kind(title) = 'tax' and deadline < today;
  -- будущая задача в день появления: фирмы повтора сверяются с отметкой «Сдача отчётности приостановлена» ещё раз
  -- (поставили — фирма убирается, сняли — добавляется); сверяются только фирмы, взятые повтором, ручная правка остаётся
  for t in select * from public.user_tasks where rep_sync is not null and (show_from is null or (show_from at time zone 'UTC' + interval '5 hours')::date <= today) for update loop
    delete from public.user_task_firms f using public.companies c
     where f.task_id = t.id and f.done_at is null and c.id = f.company_id
       and f.company_id::text in (select jsonb_array_elements_text(coalesce(t.rep_sync->'in', '[]'::jsonb)))
       and coalesce(c.reports_suspended, false) and (c.reports_suspended_until is null or c.reports_suspended_until >= today);
    insert into public.user_task_firms(task_id, company_id)
      select t.id, c.id from public.companies c
       where c.archived_at is null and c.id::text in (select jsonb_array_elements_text(coalesce(t.rep_sync->'susp', '[]'::jsonb)))
         and not (coalesce(c.reports_suspended, false) and (c.reports_suspended_until is null or c.reports_suspended_until >= today))
      on conflict do nothing;
    -- «Оплата налогов»: при создании заранее комментарии не копировались — фирме без комментария сейчас:
    -- из «Начисления зарплаты» за тот же месяц, нет — последний из прошлых задач серии
    if private.task_kind(t.title) = 'tax' then
      per := private.task_period(t.title, t.due_date, t.deadline);
      insert into public.user_task_comments(task_id, author_id, item, body, src)
      select t.id, k.author_id, k.item, k.body, k.src
        from public.user_task_firms f
        cross join lateral (
          select * from (
            select c.author_id, c.item, c.body, c.id as src, 1 as pr, c.created_at
              from public.user_task_comments c join public.user_tasks z on z.id = c.task_id
             where c.item = 'f:' || f.company_id::text and c.src is null and private.task_kind(z.title) = 'zp' and private.task_period(z.title, z.due_date, z.deadline, z.opts) = per
            union all
            select c.author_id, c.item, c.body, gen_random_uuid(), 2, c.created_at
              from public.user_task_comments c join public.user_tasks z on z.id = c.task_id
             where z.series_id = t.series_id and z.id <> t.id and z.created_at < t.created_at and c.item = 'f:' || f.company_id::text
          ) q order by q.pr, q.created_at desc limit 1) k
       where f.task_id = t.id and not exists (select 1 from public.user_task_comments c2 where c2.task_id = t.id and c2.item = 'f:' || f.company_id::text);
    end if;
    if (t.opts->>'pf') is not null then
      update public.user_tasks set plan_min = nullif(least((t.opts->>'pf')::int * (select count(*) from public.user_task_firms f where f.task_id = t.id), 6000), 0) where id = t.id;
    end if;
    update public.user_tasks set rep_sync = null where id = t.id;
  end loop;
  -- новая задача: ежедневная — в свой день; месяц / квартал / полгода / год — за месяц до срока, в «Будущих задачах» до show_from
  -- (show_from — прежнее правило появления: за 3 рабочих дня до начала (срока), lead 0 — в сам день срока, back — срок с выходного
  -- на предыдущий рабочий день, at '9' — не раньше 9:00); остальные — за 3 рабочих дня до начала (срока) или по lead, как раньше
  for t in select * from public.user_tasks where repeat_kind is not null and repeat_next is not null
             and case when repeat_kind = 'day' then repeat_next <= today
                      when repeat_kind = 'month' then (repeat_next - interval '1 month')::date <= today
                      when (opts->>'lead') ~ '^[0-5]$' then private.minus_workdays(case when (opts->>'back') = 'true' then private.prev_workday(repeat_next) else repeat_next end, (opts->>'lead')::int) <= today
                                                    and (coalesce(opts->>'at', '') <> '9' or hh >= time '09:00'
                                                         or (case when (opts->>'back') = 'true' then private.prev_workday(repeat_next) else repeat_next end) < today)
                      else private.minus_workdays(repeat_next, 3) <= today end for update loop
    a := t.repeat_next; back := coalesce((t.opts->>'back') = 'true', false); sid := coalesce(t.series_id, t.id);
    -- задача этого периода серии уже есть — второй не создаём, повтор переходит к ней
    select id into ex from public.user_tasks where series_id = sid and rep_date = a and id <> t.id limit 1;
    if ex is not null then
      update public.user_tasks set repeat_kind = t.repeat_kind, repeat_every = t.repeat_every, repeat_day = t.repeat_day,
             repeat_next = private.task_next(t.repeat_next, t.repeat_kind, t.repeat_every, t.repeat_day) where id = ex and repeat_kind is null;
      update public.user_tasks set repeat_kind = null, repeat_next = null where id = t.id;
      continue;
    end if;
    if t.due_date is null and t.deadline is not null then due := null; dl := a;                       -- только крайний срок
    elsif t.deadline is null then due := a; dl := null;
    elsif t.repeat_kind = 'month' and t.deadline_day is not null then
      -- крайний срок — то же число месяца, что и раньше; если оно раньше числа начала — в следующем месяце
      due := a; m0 := date_trunc('month', a)::date;
      if t.deadline_day < extract(day from a) then m0 := (m0 + interval '1 month')::date; end if;
      dl := m0 + (least(t.deadline_day, extract(day from (m0 + interval '1 month - 1 day'))::int) - 1);
    else due := a; dl := a + (t.deadline - t.due_date); end if;
    if t.repeat_kind = 'month' then
      if back then due := private.prev_workday(due); dl := private.prev_workday(dl);
      else due := private.next_workday(due); dl := private.next_workday(dl); end if;
    end if;
    sf := case when t.repeat_kind = 'month' then private.task_show_at(case when back then private.prev_workday(a) else a end, t.opts) end;
    -- фирмы повтора: приостановленные (на сегодня) не включаются; в день появления — сверка ещё раз (rep_sync)
    select coalesce(array_agg(q.company_id) filter (where not q.susp), '{}'), coalesce(array_agg(q.company_id) filter (where q.susp), '{}') into fin, fsus
      from (select f.company_id, coalesce(c.reports_suspended, false) and (c.reports_suspended_until is null or c.reports_suspended_until >= today) as susp
              from public.user_task_firms f join public.companies c on c.id = f.company_id and c.archived_at is null where f.task_id = t.id) q;
    insert into public.user_tasks(title, body, created_by, assignee_id, co_ids, due_date, deadline, deadline_day, deadline_time, due_time, plan_min, need_review, repeat_kind, repeat_every, repeat_day, repeat_next, series_id, checklist, opts, reg, show_from, rep_date, rep_sync)
      values (private.task_title_month(t.title, coalesce(due, dl), t.opts), t.body, t.created_by, t.assignee_id, t.co_ids, due, dl, t.deadline_day, case when dl is not null then t.deadline_time end, case when due is not null then t.due_time end, t.plan_min, t.need_review, t.repeat_kind, t.repeat_every, t.repeat_day,
              private.task_next(t.repeat_next, t.repeat_kind, t.repeat_every, t.repeat_day), sid,
              (select coalesce(jsonb_agg(x - 'done' || jsonb_build_object('done', false)), '[]'::jsonb) from jsonb_array_elements(case when jsonb_typeof(t.checklist) = 'array' then t.checklist else '[]' end) x), nullif(t.opts - 'ye' - 'period' - 'ye_moved', '{}'::jsonb), t.reg,
              sf, a, case when sf > now() then jsonb_build_object('in', to_jsonb(fin), 'susp', to_jsonb(fsus)) end)
      returning id into nid;
    insert into public.user_task_firms(task_id, company_id) select nid, x from unnest(fin) x on conflict do nothing;
    -- время на задачу — минут на фирму × число фирм
    if (t.opts->>'pf') is not null then
      update public.user_tasks set plan_min = nullif(least((t.opts->>'pf')::int * (select count(*) from public.user_task_firms f where f.task_id = nid), 6000), 0) where id = nid;
    end if;
    -- «Оплата налогов»: комментарий к фирме — из «Начисления зарплаты» за тот же месяц; нет — последний из прошлой задачи.
    -- Будущей задаче (появится позже) не копируем: их добавит сверка в день появления (rep_sync) — к тому времени будут свежие
    if private.task_kind(t.title) = 'tax' and coalesce(sf <= now(), true) then
      per := private.task_period(t.title, due, dl);
      insert into public.user_task_comments(task_id, author_id, item, body, src)
      select nid, k.author_id, k.item, k.body, k.src
        from public.user_task_firms f
        cross join lateral (
          select * from (
            select c.author_id, c.item, c.body, c.id as src, 1 as pr, c.created_at
              from public.user_task_comments c join public.user_tasks z on z.id = c.task_id
             where c.item = 'f:' || f.company_id::text and c.src is null and private.task_kind(z.title) = 'zp' and private.task_period(z.title, z.due_date, z.deadline, z.opts) = per
            union all
            select c.author_id, c.item, c.body, gen_random_uuid(), 2, c.created_at
              from public.user_task_comments c where c.task_id = t.id and c.item = 'f:' || f.company_id::text
          ) q order by q.pr, q.created_at desc limit 1) k
       where f.task_id = nid;
    end if;
    update public.user_tasks set repeat_kind = null, repeat_next = null where id = t.id;
    n := n + 1;
  end loop;
  return n;
end $function$
$nb$;
begin
  if to_regprocedure('private.tasks_repeat(date)') is not null then
    d := pg_get_functiondef(to_regprocedure('private.tasks_repeat(date)'));
    if position('rep_sync' in d) = 0 then err := 'есть tasks_repeat(date) без правки будущих задач'; end if;
  elsif to_regprocedure('private.tasks_repeat()') is null then err := 'функция tasks_repeat() не найдена';
  elsif (select md5(prosrc) from pg_proc where oid = to_regprocedure('private.tasks_repeat()')) <> old_md5 then
    err := 'тело tasks_repeat() отличается от esep-test — будущие задачи не включены, нужна сверка';
  else
    begin
      drop function private.tasks_repeat();
      execute nb;
      revoke all on function private.tasks_repeat(date) from public, anon, authenticated, service_role;
    exception when others then err := 'замена tasks_repeat не прошла: ' || sqlerrm; end;
  end if;
  if err is not null then
    insert into private.settings (k, v) values ('schema_warn:budushchie_tasks_repeat', to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261211_zzzzzz_budushchie_zadachi.sql: ' || err)
    on conflict (k) do update set v = excluded.v;
    raise notice 'budushchie_tasks_repeat: %', err;
  else delete from private.settings where k = 'schema_warn:budushchie_tasks_repeat'; end if;
end $$;

-- tasks_year_end целиком: задача за декабрь уже создана заранее (будущая) — дописать ей правила конца года, второй не создавать
do $$
declare err text; d text; old_md5 constant text := '56c8fd48f10afd0ebc7fff6221bbb5b9';
  nb constant text := $nb$
create or replace function private.tasks_year_end()
 returns integer language plpgsql security definer set search_path to ''
as $function$
declare t record; nid uuid; n int := 0; today date := (now() + interval '5 hours')::date; y int := extract(year from (now() + interval '5 hours'))::int;
  dec1 date := make_date(y, 12, 1); dl date := private.prev_workday(make_date(y, 12, 31)); k text; ttl text;
  note text := 'Задача создана заранее, вместе с ноябрьской: фирмам на общеустановленном режиме (ОУР) налоги за декабрь нужно оплатить в декабре, чтобы взять их на вычет по КПН/ИПН. Как только будут данные по зарплате за декабрь — начислите и оплатите налоги по ОУР до конца декабря. Фирмы на СНР — в обычные сроки: оплата до 25 января.';
begin
  if extract(month from today) not in (11, 12) then return 0; end if;
  -- будущие задачи (созданы повтором за месяц) за этот период: правила конца года — им, сразу видны в задачах (rep_sync сверит фирмы)
  for t in select * from public.user_tasks u where u.show_from is not null and u.rep_date is not null and u.repeat_every = 1 and u.status <> 'done' and coalesce(u.opts->>'ye', '') <> '1'
             and ((private.task_kind(u.title) = 'tax' and u.rep_date between make_date(y + 1, 1, 1) and make_date(y + 1, 1, 31))
               or (private.task_kind(u.title) = 'zp' and u.rep_date between dec1 and make_date(y, 12, 31))) for update loop
    k := private.task_kind(t.title);
    update public.user_tasks set title = private.task_title_month(t.title, case when k = 'tax' then make_date(y + 1, 1, 15) else make_date(y, 12, 15) end),
           body = note || coalesce(E'\n\n' || nullif(t.body, ''), ''), due_date = today, due_time = null, deadline = dl, deadline_time = coalesce(t.deadline_time, time '18:00'),
           show_from = null, opts = coalesce(t.opts, '{}'::jsonb) || jsonb_build_object('ye', '1', 'period', to_char(dec1, 'YYYY-MM-DD')), updated_at = now()
     where id = t.id;
    n := n + 1;
  end loop;
  -- задачи-носители повтора за ноябрь: налоги (следующая — январская, 1-го числа) и зарплата (следующая — декабрьская, 25-го)
  for t in select * from public.user_tasks u where u.repeat_kind = 'month' and u.repeat_every = 1 and u.repeat_next is not null and coalesce(u.opts->>'ye', '') <> '1'
             and ((private.task_kind(u.title) = 'tax' and u.repeat_next between make_date(y + 1, 1, 1) and make_date(y + 1, 1, 31))
               or (private.task_kind(u.title) = 'zp' and u.repeat_next between dec1 and make_date(y, 12, 31))) for update loop
    k := private.task_kind(t.title);
    ttl := private.task_title_month(t.title, case when k = 'tax' then make_date(y + 1, 1, 15) else make_date(y, 12, 15) end);
    insert into public.user_tasks(title, body, created_by, assignee_id, co_ids, due_date, deadline, deadline_day, deadline_time, plan_min, need_review, repeat_kind, repeat_every, repeat_day, repeat_next, series_id, checklist, opts, rep_date)
      values (ttl, note || coalesce(E'\n\n' || nullif(t.body, ''), ''), t.created_by, t.assignee_id, t.co_ids, today, dl, t.deadline_day, coalesce(t.deadline_time, time '18:00'), t.plan_min, t.need_review,
              t.repeat_kind, t.repeat_every, t.repeat_day, private.task_next(t.repeat_next, t.repeat_kind, t.repeat_every, t.repeat_day), coalesce(t.series_id, t.id),
              (select coalesce(jsonb_agg(x - 'done' || jsonb_build_object('done', false)), '[]'::jsonb) from jsonb_array_elements(case when jsonb_typeof(t.checklist) = 'array' then t.checklist else '[]' end) x),
              coalesce(t.opts, '{}'::jsonb) || jsonb_build_object('ye', '1', 'period', to_char(dec1, 'YYYY-MM-DD')), t.repeat_next)
      returning id into nid;
    insert into public.user_task_firms(task_id, company_id)
      select nid, f.company_id from public.user_task_firms f join public.companies c on c.id = f.company_id and c.archived_at is null
       where f.task_id = t.id and not (coalesce(c.reports_suspended, false) and (c.reports_suspended_until is null or c.reports_suspended_until >= today));
    if (t.opts->>'pf') is not null then
      update public.user_tasks set plan_min = nullif(least((t.opts->>'pf')::int * (select count(*) from public.user_task_firms f where f.task_id = nid), 6000), 0) where id = nid;
    end if;
    update public.user_tasks set repeat_kind = null, repeat_next = null where id = t.id;
    n := n + 1;
  end loop;
  return n;
end $function$
$nb$;
begin
  if to_regprocedure('private.tasks_year_end()') is null then err := 'функция tasks_year_end() не найдена';
  else
    d := pg_get_functiondef(to_regprocedure('private.tasks_year_end()'));
    if position('u.show_from is not null' in d) = 0 then
      if (select md5(prosrc) from pg_proc where oid = to_regprocedure('private.tasks_year_end()')) <> old_md5 then
        err := 'тело tasks_year_end() отличается от esep-test — декабрьская задача может задвоиться, нужна сверка';
      else
        begin execute nb; exception when others then err := 'замена tasks_year_end не прошла: ' || sqlerrm; end;
      end if;
    end if;
  end if;
  if err is not null then
    insert into private.settings (k, v) values ('schema_warn:budushchie_tasks_year_end', to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261211_zzzzzz_budushchie_zadachi.sql: ' || err)
    on conflict (k) do update set v = excluded.v;
    raise notice 'budushchie_tasks_year_end: %', err;
  else delete from private.settings where k = 'schema_warn:budushchie_tasks_year_end'; end if;
end $$;
