-- Задача робота закрывается сама, когда по всем фирмам всё получено без ошибок (карточка docs/tasks/2026-12-07-zadacha-robota-sama-zakryvaetsya.md).
-- Ответы Жанны 07.12.2026: так закрываются ВСЕ задачи цепочки «Роботы ДД.ММ · …» (1. Запрос ЛС, 2. Статистика, 3. Проверка КН,
-- 4. Диагностика поступлений и реализаций, 5. Доверенности под контролем, 6. Журнал отсутствующих оригиналов) — у каждой свой признак
-- «всё получено без ошибок»; пункт «не по плану сегодня» считается полученным; «Статистика» — формы к сдаче + «Мой профиль».
-- «Расчёты с контрагентами за <месяц>» (robot:dtkt:) не меняется.
-- Нужна 20261207_kn_points.sql (dev/kn-punkty: public.kn_points, public.kn_points_today). Идемпотентно (create or replace; триггеры — if not exists).
-- ВНИМАНИЕ: тела private.robot_task_mark, private.robot_task_hook, private.robot_tasks_make взяты из esep-test (pg_get_functiondef, 07.12.2026);
-- в репозитории их действующих тел не было. Перед выпуском сверить с db.esepx.kz — если там отличаются (названия задач), перенести отличия сюда.

-- ===== 1. Пункты «Мониторинга КН» на день — ядро без проверки прав (для триггеров и задачи) =====
-- Тот же расчёт, что был в public.kn_points_today (20261207_kn_points.sql); p_day — день плана. Отметки «сегодня» — «не раньше p_day»
-- (для страницы робота p_day = сегодня, то же самое). ВНИМАНИЕ: «что в плане сегодня» повторяет private.kn_plan_cycle — меняешь там, поправь здесь.
create or replace function private.kn_points_state(p_company uuid, p_day date)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare today date := p_day;   -- день плана (для задачи — день задачи; для страницы робота — сегодня)
  cd date := private.kn_cycle_day(p_company, today);
  c public.kn_cycle; s public.kn_cycle;
  pt jsonb;           -- kn_points фирмы: {step: {status, note, at}}
  rep boolean; in_kn boolean; in_ls boolean; in_rep boolean;
  rs_ls timestamptz; card_at timestamptz;
  pts jsonb := '[]'::jsonb; k text; p jsonb; r jsonb;
  dd constant text := 'Asia/Almaty';
begin
  if cd is not null then select * into c from public.kn_cycle where company_id = p_company and week = cd; end if;
  select * into s from public.kn_cycle where company_id = p_company and week = today and ls_only;   -- день «только Мои документы»
  select coalesce(jsonb_object_agg(x.step, jsonb_build_object('status', x.status, 'note', x.note, 'at', x.at, 'today', (x.at at time zone dd)::date >= today)), '{}'::jsonb)
    into pt from public.kn_points x where x.company_id = p_company;
  select max(m.at) into rs_ls from public.robot_status m join public.robots rb on rb.id = m.robot_id and rb.code = 'kn_monitoring'
   where m.company_id = p_company and m.key = 'ls_request';
  select co.kgd_card_at into card_at from public.companies co where co.id = p_company;
  -- тот же отбор отчётов, что в kn_plan_cycle
  rep := exists (select 1 from private.firm_tax_rows2(p_company) t
                  where t.state in ('open','maybe','overdue') or (t.state = 'none' and today <= t.due + 7));
  -- проверка КН в цикле не закрыта или закрыта сегодня
  in_kn := cd is not null and (c.company_id is null or c.kn_done_at is null or (c.kn_done_at at time zone dd)::date >= today);
  -- ЛС: только в настоящей строке цикла (в строке «только Мои документы» ls_done_at ставится сразу, без чтения)
  in_ls := cd is not null and not coalesce(c.ls_only, false)
           and (c.company_id is null or c.ls_done_at is null or (c.ls_done_at at time zone dd)::date >= today);
  in_rep := rep or (c.reports_done_at at time zone dd)::date >= today or (s.reports_done_at at time zone dd)::date >= today;

  foreach k in array array['ls', 'kgd', 'notices', 'profile', 'reports'] loop
    r := null;
    -- 1. своя запись пункта сегодня
    p := pt -> k;
    if p is not null and (p ->> 'today')::boolean then
      r := jsonb_build_object('state', case p ->> 'status' when 'done' then 'ok' when 'error' then 'err' else 'wait' end,
                              'at', p -> 'at', 'note', p -> 'note');
    end if;
    -- 2. то, что приходит от прежнего процесса
    if r is null and k in ('kgd', 'notices') then
      p := pt -> 'kn';
      if p is not null and (p ->> 'today')::boolean then
        r := jsonb_build_object('state', case p ->> 'status' when 'done' then 'ok' when 'error' then 'err' else 'wait' end,
                                'at', p -> 'at', 'note', p -> 'note');
      elsif (c.kn_done_at at time zone dd)::date >= today then
        r := jsonb_build_object('state', 'ok', 'at', c.kn_done_at);
      end if;
    elsif r is null and k = 'ls' then
      if not coalesce(c.ls_only, false) and (c.ls_done_at at time zone dd)::date >= today then
        r := jsonb_build_object('state', 'ok', 'at', c.ls_done_at);
      elsif in_ls then
        p := pt -> 'ls_request';
        if p is not null and (p ->> 'today')::boolean and p ->> 'status' = 'error' then
          r := jsonb_build_object('state', 'err', 'at', p -> 'at', 'note', coalesce(p ->> 'note', 'запрос ЛС не отправлен'));
        end if;
      end if;
    elsif r is null and k = 'profile' then
      if (card_at at time zone dd)::date >= today then r := jsonb_build_object('state', 'ok', 'at', card_at); end if;
    elsif r is null and k = 'reports' then
      if (c.reports_done_at at time zone dd)::date >= today then r := jsonb_build_object('state', 'ok', 'at', c.reports_done_at);
      elsif (s.reports_done_at at time zone dd)::date >= today then r := jsonb_build_object('state', 'ok', 'at', s.reports_done_at);
      end if;
    end if;
    -- 3. в плане и не прочитано — ждём; не в плане — когда читался в последний раз
    if r is null and ((k = 'ls' and in_ls) or (k in ('kgd', 'notices', 'profile') and in_kn) or (k = 'reports' and in_rep)) then
      r := jsonb_build_object('state', 'wait');
    end if;
    if r is null then
      r := jsonb_build_object('state', 'off', 'last_at', case k
        when 'ls' then greatest(
          (select max(x.ls_done_at) from public.kn_cycle x where x.company_id = p_company and not x.ls_only),
          case when pt -> 'ls' ->> 'status' = 'done' then (pt -> 'ls' ->> 'at')::timestamptz end)
        when 'profile' then greatest(card_at, case when pt -> 'profile' ->> 'status' = 'done' then (pt -> 'profile' ->> 'at')::timestamptz end)
        when 'reports' then greatest(
          (select max(x.reports_done_at) from public.kn_cycle x where x.company_id = p_company),
          case when pt -> 'reports' ->> 'status' = 'done' then (pt -> 'reports' ->> 'at')::timestamptz end)
        else greatest(
          (select max(x.kn_done_at) from public.kn_cycle x where x.company_id = p_company and not x.ls_only),
          case when pt -> k ->> 'status' = 'done' then (pt -> k ->> 'at')::timestamptz end,
          case when pt -> 'kn' ->> 'status' = 'done' then (pt -> 'kn' ->> 'at')::timestamptz end)
        end);
    end if;
    -- ЛС: когда запрошен (для «запрошен 00:10, ждём»)
    if k = 'ls' and r ->> 'state' = 'wait' and in_ls then
      r := r || jsonb_build_object('req_at', greatest(c.ls_requested_at,
             case when pt -> 'ls_request' ->> 'status' = 'done' then (pt -> 'ls_request' ->> 'at')::timestamptz end,
             case when (rs_ls at time zone dd)::date >= today then rs_ls end));
    end if;
    pts := pts || jsonb_build_array(jsonb_build_object('key', k) || jsonb_strip_nulls(r));
  end loop;
  return jsonb_build_object('date', today, 'points', pts);
end $function$;
revoke all on function private.kn_points_state(uuid, date) from public, anon, authenticated;

-- страница робота: проверка прав + ядро; ответ прежний {date, late, points}
create or replace function public.kn_points_today(p_company uuid)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare loc timestamp := now() at time zone 'Asia/Almaty';
begin
  if not (private.is_member(p_company) or private.is_admin()) then raise exception 'Нет доступа к фирме'; end if;
  return private.kn_points_state(p_company, loc::date) || jsonb_build_object('late', loc::time >= time '23:30');
end $function$;
revoke all on function public.kn_points_today(uuid) from public, anon;
grant execute on function public.kn_points_today(uuid) to authenticated, service_role;

comment on function private.kn_plan_cycle(uuid, boolean) is
  'План дня «Мониторинга КН». Логика «что в плане сегодня» повторена в private.kn_points_state (только чтение) — меняешь здесь, поправь и там.';

-- ===== 2. Получено ли по фирме всё без ошибок — по виду задачи =====
-- p_kind: ls | kn | stat | diag | poa | docs; p_day — день задачи (due_date).
-- {ok, miss:[{key, name, state:'err'|'wait', note}]}: ok — галочку можно ставить; miss — чего не хватает (названия — как на странице робота).
--   ls    — запрос лицевого счёта отправлен (kn_cycle.ls_requested_at / ls_done_at или пункт ls_request = done с дня задачи);
--   kn    — все пункты плана дня «Мониторинга КН» (kn_points_state) прочитаны; «не по плану» (off) не мешает;
--   stat  — «Формы к сдаче» (robot_status.stat_check) и «Профиль» (companies.stat_card_at) с дня задачи;
--   diag / poa / docs — отчёт робота по фирме (robot_status diag / poa / missing_docs) с дня задачи.
-- Ошибка робота (robot_runs status = error с этой фирмой, с дня задачи, не отмеченная «разобрано» — resolved_at): пункт не получен — «err» с текстом ошибки;
-- всё получено, но позже пришла ошибка именно по этой фирме (одна фирма в записи) — тоже не готово.
create or replace function private.robot_task_firm_state(p_kind text, p_company uuid, p_day date) returns jsonb
language plpgsql stable security definer set search_path to '' as $function$
declare miss jsonb := '[]'::jsonb; st jsonb; x jsonb; c public.kn_cycle; p public.kn_points; rcode text; skey text;
  t0 timestamptz := (p_day::timestamp at time zone 'Asia/Almaty'); a1 timestamptz; a2 timestamptz; rid uuid;
  e_note text; e_at timestamptz; e1_at timestamptz; e1_note text;
begin
  if p_kind = 'kn' then
    st := private.kn_points_state(p_company, p_day);
    for x in select v from jsonb_array_elements(coalesce(st -> 'points', '[]'::jsonb)) v where v ->> 'state' in ('err', 'wait') loop
      miss := miss || jsonb_build_array(jsonb_build_object('key', x ->> 'key',
        'name', case x ->> 'key' when 'ls' then 'Лицевой счёт' when 'kgd' then 'Сообщения КГД' when 'notices' then 'Уведомления'
                                 when 'profile' then 'Профиль' when 'reports' then 'Налоговые отчёты' else x ->> 'key' end,
        'state', x ->> 'state', 'note', x ->> 'note'));
    end loop;
    return jsonb_build_object('ok', jsonb_array_length(miss) = 0, 'miss', miss);
  elsif p_kind = 'ls' then
    select * into c from public.kn_cycle where company_id = p_company and week = p_day and not ls_only;
    select * into p from public.kn_points where company_id = p_company and step = 'ls_request' and at >= t0;
    if c.ls_requested_at is not null or c.ls_done_at is not null or p.status = 'done' then return jsonb_build_object('ok', true, 'miss', miss); end if;
    return jsonb_build_object('ok', false, 'miss', jsonb_build_array(jsonb_build_object('key', 'ls_request', 'name', 'Запрос лицевого счёта',
      'state', case when p.status = 'error' or c.last_error like 'ls_request:%' then 'err' else 'wait' end,
      'note', coalesce(p.note, case when c.last_error like 'ls_request:%' then trim(substr(c.last_error, 12)) end))));
  end if;
  rcode := case p_kind when 'stat' then 'statistics' when 'diag' then 'esf_diagnostics' when 'poa' then 'powers_of_attorney' when 'docs' then 'missing_docs' end;
  skey := case p_kind when 'stat' then 'stat_check' when 'diag' then 'diag' when 'poa' then 'poa' when 'docs' then 'missing_docs' end;
  if rcode is null then return jsonb_build_object('ok', false, 'miss', miss); end if;
  select rb.id into rid from public.robots rb where rb.code = rcode;
  select s.at into a1 from public.robot_status s where s.company_id = p_company and s.robot_id = rid and s.key = skey and s.at >= t0;
  if p_kind = 'stat' then select co.stat_card_at into a2 from public.companies co where co.id = p_company and co.stat_card_at >= t0; end if;
  -- последняя ошибка робота по фирме с дня задачи (любая запись с фирмой) и последняя — только по этой фирме
  select coalesce(r.finished_at, r.created_at), r.note into e_at, e_note from public.robot_runs r
   where r.robot_id = rid and r.status = 'error' and r.resolved_at is null and p_company = any(r.company_ids) and coalesce(r.finished_at, r.created_at) >= t0
   order by coalesce(r.finished_at, r.created_at) desc limit 1;
  select coalesce(r.finished_at, r.created_at), r.note into e1_at, e1_note from public.robot_runs r
   where r.robot_id = rid and r.status = 'error' and r.resolved_at is null and r.company_ids = array[p_company] and coalesce(r.finished_at, r.created_at) >= t0
   order by coalesce(r.finished_at, r.created_at) desc limit 1;
  if a1 is null then miss := miss || jsonb_build_array(jsonb_build_object('key', skey,
       'name', case p_kind when 'stat' then 'Формы к сдаче' else 'Отчёт робота' end,
       'state', case when e_at is not null then 'err' else 'wait' end, 'note', case when e_at is not null then coalesce(nullif(e_note, ''), 'ошибка робота') end)); end if;
  if p_kind = 'stat' and a2 is null then miss := miss || jsonb_build_array(jsonb_build_object('key', 'stat_profile', 'name', 'Профиль',
       'state', case when e_at is not null then 'err' else 'wait' end, 'note', case when e_at is not null then coalesce(nullif(e_note, ''), 'ошибка робота') end)); end if;
  if jsonb_array_length(miss) = 0 and e1_at is not null and e1_at > greatest(a1, coalesce(a2, a1)) then
    miss := jsonb_build_array(jsonb_build_object('key', 'error', 'name', 'Ошибка робота', 'state', 'err', 'note', coalesce(nullif(e1_note, ''), 'ошибка')));
  end if;
  return jsonb_build_object('ok', jsonb_array_length(miss) = 0, 'miss', miss);
end $function$;
revoke all on function private.robot_task_firm_state(text, uuid, date) from public, anon, authenticated;

-- ===== 3. Отметить фирму в открытых задачах вида p_kind, если по ней всё получено (вызывают триггеры) =====
create or replace function private.robot_task_check(p_kind text, p_company uuid) returns void
language plpgsql security definer set search_path to '' as $function$
declare t record; today date := (now() at time zone 'Asia/Almaty')::date;
begin
  for t in select ut.auto_key, ut.due_date from public.user_tasks ut join public.user_task_firms f on f.task_id = ut.id and f.company_id = p_company and f.done_at is null
            where ut.auto_key like 'robot:' || p_kind || ':%' and ut.status in ('new', 'work') and ut.due_date between today - 6 and today loop
    if coalesce((private.robot_task_firm_state(p_kind, p_company, t.due_date) ->> 'ok')::boolean, false) then
      perform private.robot_task_mark(t.auto_key, p_company);
    end if;
  end loop;
end $function$;
revoke all on function private.robot_task_check(text, uuid) from public, anon, authenticated;

-- ===== 4. robot_task_mark — тело из esep-test; 07.12.2026: задачи цепочки «Роботы ДД.ММ» при всех отмеченных фирмах закрываются сами =====
-- (раньше — «на проверку»). Только когда отметку ставит робот (сюда), не при ручной галочке; после «Вернуть в работу» / «Возобновить» задача
-- снова закроется сама, только когда робот отметит ещё одну фирму. «Расчёты с контрагентами» (robot:dtkt:) — как прежде.
create or replace function private.robot_task_mark(p_key text, p_company uuid)
 returns void language plpgsql security definer set search_path to '' as $function$
declare tid uuid; left_n int; t record; auto boolean := p_key ~ '^robot:(ls|kn|stat|diag|poa|docs):';
begin
  select id, status, created_by into t from public.user_tasks where auto_key = p_key for update;
  tid := t.id;
  if tid is null then return; end if;
  update public.user_task_firms set done_at = now() where task_id = tid and company_id = p_company and done_at is null;
  if not found then return; end if;
  select count(*) into left_n from public.user_task_firms where task_id = tid and done_at is null;
  if auto and left_n = 0 and t.status in ('new', 'work') then
    update public.user_tasks set status = 'done', done_at = now(), done_ids = '{}', updated_at = now() where id = tid;
    insert into public.user_task_comments(task_id, author_id, item, body)
    values (tid, t.created_by, 'sys', 'задача закрыта сама: по всем фирмам робот получил все данные без ошибок');
    return;
  end if;
  update public.user_tasks set status = case when left_n = 0 and status in ('new', 'work') then 'review' when status = 'new' then 'work' else status end, updated_at = now()
   where id = tid;
end $function$;
revoke all on function private.robot_task_mark(text, uuid) from public, anon, authenticated;

-- ===== 5. robot_task_hook — тело из esep-test; 07.12.2026: галочка — только по правилу robot_task_firm_state =====
-- Новые места вызова: kn_points (пункты «Мониторинга КН») и companies.stat_card_at («Мой профиль» статистики).
-- Ошибки внутри не роняют запись робота.
create or replace function private.robot_task_hook()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare pfx text;
begin
  begin
    if tg_table_name = 'kn_cycle' then
      if not new.ls_only then perform private.robot_task_check('ls', new.company_id); perform private.robot_task_check('kn', new.company_id); end if;
    elsif tg_table_name = 'kn_points' then
      perform private.robot_task_check('ls', new.company_id); perform private.robot_task_check('kn', new.company_id);
    elsif tg_table_name = 'companies' then
      perform private.robot_task_check('stat', new.id);
    elsif tg_table_name = 'robot_status' then
      pfx := case new.key when 'stat_check' then 'stat' when 'diag' then 'diag' when 'poa' then 'poa' when 'missing_docs' then 'docs' end;
      if pfx is not null then perform private.robot_task_check(pfx, new.company_id); end if;
    end if;
  exception when others then null;
  end;
  return new;
end $function$;
revoke all on function private.robot_task_hook() from public, anon, authenticated;

-- триггеры — только если их ещё нет (повторный прогон ничего не меняет)
do $$
begin
  if not exists (select 1 from pg_trigger where tgname = 'robot_task_hook' and tgrelid = 'public.kn_points'::regclass) then
    create trigger robot_task_hook after insert or update on public.kn_points for each row execute function private.robot_task_hook();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'robot_task_hook_stat' and tgrelid = 'public.companies'::regclass) then
    create trigger robot_task_hook_stat after update of stat_card_at on public.companies for each row
      when (new.stat_card_at is distinct from old.stat_card_at) execute function private.robot_task_hook();
  end if;
end $$;

-- ===== 6. robot_tasks_make — тело из esep-test (pg_get_functiondef 07.12.2026); изменены только текст note и отметки в конце =====
create or replace function private.robot_tasks_make(p_day date default ((now() at time zone 'Asia/Almaty'::text))::date, p_stat boolean default null::boolean)
 returns integer language plpgsql security definer set search_path to '' as $function$
declare me uuid; kn uuid; st uuid; tid uuid; n int := 0; dm text := to_char(p_day, 'DD.MM');
  do_stat boolean := coalesce(p_stat, extract(isodow from p_day) = 1);
  firms uuid[]; r record; m record;
  note text := 'Галочки по фирмам ставит кабинет, когда робот получил по фирме все данные без ошибок (у «Мониторинга КН» — лицевой счёт, сообщения КГД, уведомления, профиль, налоговые отчёты по плану дня; у «Статистики» — формы к сдаче и «Мой профиль»). Все фирмы отмечены — задача закрывается сама. Фирма без галочки — под ней видно, чего не хватает.';
begin
  select v::uuid into me from private.settings where k = 'robot_tasks_user';
  if me is null then return 0; end if;
  select id into kn from public.robots where code = 'kn_monitoring';
  select id into st from public.robots where code = 'statistics';
  select coalesce(array_agg(co.id), '{}') into firms
    from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null
   where cr.robot_id = kn and cr.enabled and cr.status = 'active' and private.kn_cycle_day(co.id, p_day) = p_day;
  if cardinality(firms) > 0 then
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
      values ('Роботы ' || dm || ' · 1. Запрос ЛС', note, me, me, p_day, true, 'robot:ls:' || p_day)
      on conflict (auto_key) where auto_key is not null do nothing returning id into tid;
    if tid is not null then insert into public.user_task_firms(task_id, company_id) select tid, unnest(firms); n := n + 1; end if;
    tid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
      values ('Роботы ' || dm || ' · 3. Проверка КН (ЛС обработан, уведомления)', note, me, me, p_day, true, 'robot:kn:' || p_day)
      on conflict (auto_key) where auto_key is not null do nothing returning id into tid;
    if tid is not null then insert into public.user_task_firms(task_id, company_id) select tid, unnest(firms); n := n + 1; end if;
  end if;
  if do_stat then
    tid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
      values ('Роботы ' || dm || ' · 2. Статистика', note, me, me, p_day, true, 'robot:stat:' || p_day)
      on conflict (auto_key) where auto_key is not null do nothing returning id into tid;
    if tid is not null then
      insert into public.user_task_firms(task_id, company_id)
        select tid, co.id from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null
         where cr.robot_id = st and cr.enabled and cr.status = 'active';
      n := n + 1;
    end if;
    for m in select * from (values
        ('esf_diagnostics', 'diag', '4. Диагностика поступлений и реализаций'),
        ('powers_of_attorney', 'poa', '5. Доверенности под контролем'),
        ('missing_docs', 'docs', '6. Журнал отсутствующих оригиналов')) v(code, k, t) loop
      tid := null;
      select coalesce(array_agg(co.id), '{}') into firms
        from public.company_robots cr join public.robots rb on rb.id = cr.robot_id and rb.code = m.code
        join public.companies co on co.id = cr.company_id and co.archived_at is null and co.onec_url is not null
       where cr.enabled and cr.status = 'active' and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now());
      if cardinality(firms) = 0 then continue; end if;
      insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
        values ('Роботы ' || dm || ' · ' || m.t, note, me, me, p_day, true, 'robot:' || m.k || ':' || p_day)
        on conflict (auto_key) where auto_key is not null do nothing returning id into tid;
      if tid is not null then insert into public.user_task_firms(task_id, company_id) select tid, unnest(firms); n := n + 1; end if;
    end loop;
  end if;
  -- 07.12.2026: галочки, которые уже можно поставить, — по тому же правилу, что триггеры (robot_task_firm_state)
  for r in select tf.company_id, t.auto_key, split_part(t.auto_key, ':', 2) k from public.user_tasks t join public.user_task_firms tf on tf.task_id = t.id and tf.done_at is null
            where t.auto_key in ('robot:ls:' || p_day, 'robot:kn:' || p_day, 'robot:stat:' || p_day, 'robot:diag:' || p_day, 'robot:poa:' || p_day, 'robot:docs:' || p_day)
              and t.status in ('new', 'work') loop
    if coalesce((private.robot_task_firm_state(r.k, r.company_id, p_day) ->> 'ok')::boolean, false) then perform private.robot_task_mark(r.auto_key, r.company_id); end if;
  end loop;
  return n;
end $function$;
revoke all on function private.robot_tasks_make(date, boolean) from public, anon, authenticated;

-- ===== 7. Для кабинета: чего не хватает по фирмам задачи без галочки =====
-- {<company_id>: {ok, miss:[…]}} — только задачи цепочки «Роботы ДД.ММ»; видит тот, кто видит задачу (постановщик, исполнитель, соисполнитель) или администратор ESEP
create or replace function public.robot_task_points(p_task uuid) returns jsonb
language plpgsql stable security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); t record; k text; res jsonb := '{}'::jsonb; f record;
begin
  select * into t from public.user_tasks where id = p_task;
  if t.id is null or me is null or not (t.created_by = me or t.assignee_id = me or me = any(t.co_ids) or private.is_admin()) then raise exception 'Задача не найдена'; end if;
  if coalesce(t.auto_key, '') !~ '^robot:(ls|kn|stat|diag|poa|docs):' then return res; end if;
  k := split_part(t.auto_key, ':', 2);
  for f in select company_id from public.user_task_firms where task_id = p_task and done_at is null loop
    res := res || jsonb_build_object(f.company_id::text, private.robot_task_firm_state(k, f.company_id, t.due_date));
  end loop;
  return res;
end $function$;
revoke all on function public.robot_task_points(uuid) from public, anon;
grant execute on function public.robot_task_points(uuid) to authenticated, service_role;

-- ===== 8. my_tasks: признак rpts — вид задачи цепочки «Роботы ДД.ММ» (ls, kn, stat, diag, poa, docs) =====
-- Тело my_tasks есть только в базе — правка заменой строки, как в 20261202_dtkt_task_and_run_button.sql; повторно не добавляет.
do $$
declare d text;
begin
  d := pg_get_functiondef('public.my_tasks()'::regprocedure);
  if position('''rpts'',' in d) = 0 then
    -- нужного места нет — не ошибка: пропускаем (строки «не получено» в задаче тогда не появятся), остальные файлы применяются дальше
    if position('''robot'', case split_part(t.auto_key' in d) = 0 then raise notice 'my_tasks: не найдено место для признака rpts — пропущено';
    else
      d := replace(d, '''robot'', case split_part(t.auto_key', '''rpts'', case when t.auto_key ~ ''^robot:(ls|kn|stat|diag|poa|docs):'' then split_part(t.auto_key, '':'', 2) end, ''robot'', case split_part(t.auto_key');
      execute d;
    end if;
  end if;
end $$;
