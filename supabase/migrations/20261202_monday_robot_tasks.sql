-- 02.12.2026 (решение Жанны): понедельничная цепочка роботов как в Битриксе —
-- 1. Запрос ЛС · 2. Статистика · 3. Проверка КН · 4. Поступления и реализации · 5. Доверенности · 6. Оригиналы.
-- Задачи 4–6 создаются вместе с остальными в ночь на понедельник; галочку по фирме ставит кабинет,
-- когда робот отчитался по фирме (robot_status). Доверенности и оригиналы запускаются по понедельникам в 10:00 (Алматы).

create or replace function private.robot_tasks_make(p_day date default ((now() at time zone 'Asia/Almaty'))::date, p_stat boolean default null)
 returns integer language plpgsql security definer set search_path to '' as $function$
declare me uuid; kn uuid; st uuid; tid uuid; n int := 0; dm text := to_char(p_day, 'DD.MM');
  do_stat boolean := coalesce(p_stat, extract(isodow from p_day) = 1);
  firms uuid[]; r record; m record;
  note text := 'Галочки по фирмам ставит кабинет, когда робот ответил по фирме. Все фирмы отмечены — задача приходит на проверку. Фирма без галочки — робот по ней не отработал.';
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
    -- 4–6: серверные роботы по 1С
    for m in select * from (values
        ('esf_diagnostics', 'diag', '4. Поступления и реализации'),
        ('powers_of_attorney', 'poa', '5. Доверенности'),
        ('missing_docs', 'docs', '6. Оригиналы')) v(code, k, t) loop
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
  for r in select * from public.kn_cycle where week = p_day and not ls_only loop
    if r.ls_requested_at is not null or r.ls_done_at is not null then perform private.robot_task_mark('robot:ls:' || p_day, r.company_id); end if;
    if r.ls_done_at is not null and r.kn_done_at is not null then perform private.robot_task_mark('robot:kn:' || p_day, r.company_id); end if;
  end loop;
  for r in select s.company_id, s.key from public.robot_status s
            where s.key in ('stat_check', 'diag', 'poa', 'missing_docs') and (s.at at time zone 'Asia/Almaty')::date >= p_day loop
    perform private.robot_task_mark('robot:' || case r.key when 'stat_check' then 'stat' when 'missing_docs' then 'docs' else r.key end || ':' || p_day, r.company_id);
  end loop;
  return n;
end $function$;

create or replace function private.robot_task_hook()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare k text; pfx text;
begin
  begin
    if tg_table_name = 'kn_cycle' then
      if not new.ls_only then
        if new.ls_requested_at is not null or new.ls_done_at is not null then perform private.robot_task_mark('robot:ls:' || new.week, new.company_id); end if;
        if new.ls_done_at is not null and new.kn_done_at is not null then perform private.robot_task_mark('robot:kn:' || new.week, new.company_id); end if;
      end if;
    elsif tg_table_name = 'robot_status' then
      pfx := case new.key when 'stat_check' then 'stat' when 'diag' then 'diag' when 'poa' then 'poa' when 'missing_docs' then 'docs' end;
      if pfx is not null then
        select auto_key into k from public.user_tasks
         where auto_key like 'robot:' || pfx || ':%' and status in ('new', 'work')
           and due_date between (new.at at time zone 'Asia/Almaty')::date - 6 and (new.at at time zone 'Asia/Almaty')::date
         order by due_date desc limit 1;
        if k is not null then perform private.robot_task_mark(k, new.company_id); end if;
      end if;
    end if;
  exception when others then null;
  end;
  return new;
end $function$;

-- запуск доверенностей и оригиналов по понедельникам в 10:00 Алматы (05:00 UTC)
create or replace function private.robots_monday_10()
 returns void language plpgsql security definer set search_path to '' as $function$
declare r record; v_ids uuid[]; v_today date := (now() at time zone 'Asia/Almaty')::date;
begin
  for r in select id from public.robots where code in ('powers_of_attorney', 'missing_docs') and is_active loop
    select array_agg(cr.company_id) into v_ids from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null and co.onec_url is not null
     where cr.robot_id = r.id and cr.status = 'active' and cr.enabled and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now());
    if v_ids is not null and not exists (select 1 from public.robot_runs x where x.robot_id = r.id and x.status in ('queued', 'running')) then
      insert into public.robot_runs(robot_id, company_ids, check_date, source, requested_by) values (r.id, v_ids, v_today, 'schedule', null);
    end if;
  end loop;
end $function$;

select cron.schedule('robots-monday-10', '0 5 * * 1', 'select private.robots_monday_10()');
