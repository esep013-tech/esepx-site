-- 03.12.2026 (решение Жанны, карточка docs/tasks/2026-12-03-uipath-samozapusk.md):
-- «↻ Обновить сейчас» у роботов на компьютере ESEP — сам пользователь, без администратора.
-- Кнопка ставит заявку в очередь (uipath_ask); раз в минуту cron зовёт orchestrator queue_kick:
-- компьютер свободен (нет активных заданий в папке, нет паузы) — запускает первую заявку.
-- Лимит: 1 раз в час на фирму+робота (кто бы ни нажал), одна открытая заявка на фирму+робота,
-- не больше 10 открытых от одного пользователя и 30 всего (private.settings uipath_queue_max).
-- Процесс на компьютере сам проверяет, сидит ли за ним человек; ответ busy_user → заявка снова в очереди через 5 мин.
-- Пауза: private.settings uipath_queue_pause = 'true' (кнопка в «Управлении» → «Запуски»).
-- Заглушка теста (секрет UIPATH_FAKE=1 у функции orchestrator, только esep-test): занято — uipath_fake_busy = 'true',
-- «за компьютером человек» — uipath_fake_user = 'true'; через 2 мин заявка закрывается «Обновлено (тест)».
-- Адрес функций: private.settings functions_url (в каждом проекте свой; не задан — cron молчит, см. конец файла).
-- «Диагностика» 07:00 тоже идёт через очередь: заявка kind = 'schedule' без фирмы (company_id null = все фирмы с роботом).
-- Сторож пишет администратору в Telegram только при private.settings uipath_queue_tg = 'true' (ставится только в боевом).

-- ---------- таблица ----------
create table if not exists public.uipath_queue (
  id uuid primary key default gen_random_uuid(),
  company_id uuid references public.companies(id) on delete cascade,   -- null — плановая заявка по всем фирмам
  robot_code text not null,
  kind text not null default 'manual',
  requested_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  status text not null default 'queued',
  not_before timestamptz,               -- busy_user: не раньше этого времени
  tries int not null default 0,
  started_at timestamptz,
  finished_at timestamptz,
  job_id bigint,
  ref_id uuid,                          -- sync_requests.id / robot_runs.id
  fake boolean not null default false,  -- запущено заглушкой теста
  note text
);
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'uipath_queue_robot_chk') then
    alter table public.uipath_queue add constraint uipath_queue_robot_chk check (robot_code in ('kn_monitoring', 'statistics', 'esf_diagnostics'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'uipath_queue_kind_chk') then
    alter table public.uipath_queue add constraint uipath_queue_kind_chk check (kind in ('manual', 'schedule'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'uipath_queue_firm_chk') then
    alter table public.uipath_queue add constraint uipath_queue_firm_chk check (company_id is not null or kind = 'schedule');
  end if;
  if not exists (select 1 from pg_constraint where conname = 'uipath_queue_status_chk') then
    alter table public.uipath_queue add constraint uipath_queue_status_chk check (status in ('queued', 'started', 'done', 'error', 'cancelled'));
  end if;
end $$;
-- одна открытая заявка на фирму+робота
create unique index if not exists uipath_queue_open_uq on public.uipath_queue (company_id, robot_code) where status in ('queued', 'started');
create unique index if not exists uipath_queue_sched_uq on public.uipath_queue (robot_code) where company_id is null and status in ('queued', 'started');
create index if not exists uipath_queue_status_idx on public.uipath_queue (status, created_at);
create index if not exists uipath_queue_firm_idx on public.uipath_queue (company_id, robot_code, created_at desc);

alter table public.uipath_queue enable row level security;
revoke all on public.uipath_queue from anon, authenticated;
grant select on public.uipath_queue to authenticated;
grant all on public.uipath_queue to service_role;
drop policy if exists uipath_queue_read on public.uipath_queue;
create policy uipath_queue_read on public.uipath_queue for select to authenticated using (
  exists (select 1 from public.memberships m where m.company_id = uipath_queue.company_id and m.user_id = (select auth.uid()))
  or coalesce((select public.am_i_admin()), false));
-- пишут только функции ниже (security definer)

-- ---------- служебное ----------
create or replace function private.uipath_setting(p_k text)
 returns text language sql stable security definer set search_path to '' as $$
  select v from private.settings where k = p_k limit 1
$$;
revoke all on function private.uipath_setting(text) from public, anon, authenticated;

create or replace function private.uipath_setting_set(p_k text, p_v text)
 returns void language plpgsql security definer set search_path to '' as $$
begin
  update private.settings set v = p_v where k = p_k;
  if not found then insert into private.settings(k, v) values (p_k, p_v); end if;
end $$;
revoke all on function private.uipath_setting_set(text, text) from public, anon, authenticated;

-- место в очереди (1 — следующая); null — заявка не ждёт
create or replace function private.uipath_queue_pos(p_id uuid)
 returns int language sql stable security definer set search_path to '' as $$
  select n::int from (
    select q.id, row_number() over (order by (q.kind = 'schedule') desc, q.created_at) n
      from public.uipath_queue q where q.status = 'queued') s where s.id = p_id
$$;
revoke all on function private.uipath_queue_pos(uuid) from public, anon, authenticated;

-- ---------- кнопка «↻ Обновить сейчас» ----------
create or replace function public.uipath_ask(p_company uuid, p_robot text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); r record; last_at timestamptz; n int; mx int; nid uuid; busy boolean;
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  if p_robot not in ('kn_monitoring', 'statistics', 'esf_diagnostics') then raise exception 'Этого робота нельзя обновить по кнопке'; end if;
  -- роли как у «Запустить проверку»: владелец, главный бухгалтер, оператор 1С, сопровождение; руководитель — нет;
  -- администратор — только с ролью в фирме (в чужой фирме — из «Управления»)
  if not exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = me
                  and m.role::text in ('owner', 'chief_accountant', 'operator_1c', 'service')) then
    raise exception 'Нет прав: обновить данные робота могут владелец, главный бухгалтер, оператор 1С и сопровождение фирмы';
  end if;
  select co.name, co.onec_url, cr.status, cr.enabled, cr.is_trial, cr.trial_until into r
    from public.companies co
    join public.company_robots cr on cr.company_id = co.id
    join public.robots rb on rb.id = cr.robot_id and rb.code = p_robot
   where co.id = p_company and co.archived_at is null;
  if not found or not r.enabled then raise exception 'Робот не подключён к этой фирме'; end if;
  if r.status::text <> 'active' then raise exception 'Робот ещё настраивается — обновить можно, когда он будет готов к работе'; end if;
  if r.is_trial and r.trial_until is not null and r.trial_until <= now() then raise exception 'Пробный период робота закончился'; end if;
  if p_robot = 'esf_diagnostics' and r.onec_url is null then raise exception 'У фирмы не указана база 1С — синхронизировать не с чем'; end if;

  perform pg_advisory_xact_lock(hashtext('public.uipath_queue'));
  -- уже ждёт или идёт — вторую не ставим
  select q.id, q.status into r from public.uipath_queue q
   where q.company_id = p_company and q.robot_code = p_robot and q.status in ('queued', 'started') limit 1;
  if found then
    return jsonb_build_object('ok', true, 'again', true, 'id', r.id, 'status', r.status, 'position', private.uipath_queue_pos(r.id));
  end if;
  -- лимит: раз в час на фирму+робота, отсчёт от прошлого нажатия (убранные администратором и сбои робота не считаются)
  select max(q.created_at) into last_at from public.uipath_queue q
   where q.company_id = p_company and q.robot_code = p_robot and q.kind = 'manual' and q.status in ('queued', 'started', 'done');
  if last_at is not null and last_at > now() - interval '1 hour' then
    return jsonb_build_object('ok', false, 'limit', true, 'wait_until', last_at + interval '1 hour',
      'error', 'Обновлять можно раз в час — следующее обновление через ' || ceil(extract(epoch from (last_at + interval '1 hour' - now())) / 60)::int || ' мин.');
  end if;
  select count(*) into n from public.uipath_queue q where q.requested_by = me and q.status in ('queued', 'started');
  if n >= 10 then return jsonb_build_object('ok', false, 'error', 'У вас уже 10 заявок в очереди робота — дождитесь, пока они выполнятся'); end if;
  mx := coalesce(nullif(private.uipath_setting('uipath_queue_max'), '')::int, 30);
  select count(*) into n from public.uipath_queue q where q.status in ('queued', 'started');
  if n >= mx then return jsonb_build_object('ok', false, 'error', 'Очередь робота заполнена, попробуйте через час'); end if;

  insert into public.uipath_queue(company_id, robot_code, kind, requested_by) values (p_company, p_robot, 'manual', me) returning id into nid;
  busy := exists (select 1 from public.uipath_queue q where q.status = 'started')
       or coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true';
  return jsonb_build_object('ok', true, 'id', nid, 'status', 'queued', 'position', private.uipath_queue_pos(nid), 'busy', busy,
    'wait_until', now() + interval '1 hour');
end $function$;
revoke all on function public.uipath_ask(uuid, text) from public, anon;
grant execute on function public.uipath_ask(uuid, text) to authenticated;

-- состояние для кнопок: по фирме (или по всем своим фирмам, p_company = null) — последняя заявка на каждого робота
create or replace function public.uipath_queue_state(p_company uuid default null)
 returns jsonb language sql stable security definer set search_path to '' as $function$
  with my as (
    select m.company_id from public.memberships m where m.user_id = (select auth.uid())
      and (p_company is null or m.company_id = p_company)
  ), last as (
    select distinct on (q.company_id, q.robot_code) q.*
      from public.uipath_queue q join my on my.company_id = q.company_id
     where q.status <> 'cancelled' or q.created_at > now() - interval '1 day'
     order by q.company_id, q.robot_code, (q.status in ('queued', 'started')) desc, q.created_at desc
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', l.id, 'company_id', l.company_id, 'robot', l.robot_code, 'status', l.status, 'created_at', l.created_at,
    'started_at', l.started_at, 'finished_at', l.finished_at, 'not_before', l.not_before,
    'note', case when l.status in ('error', 'cancelled', 'queued') then l.note end,
    'position', case when l.status = 'queued' then private.uipath_queue_pos(l.id) end,
    'busy', l.status = 'queued' and (exists (select 1 from public.uipath_queue s where s.status = 'started')
                                     or coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true'),
    'wait_until', (select max(x.created_at) + interval '1 hour' from public.uipath_queue x
                    where x.company_id = l.company_id and x.robot_code = l.robot_code and x.kind = 'manual' and x.status in ('queued', 'started', 'done')
                      and x.created_at > now() - interval '1 hour')
  )), '[]'::jsonb) from last l
$function$;
revoke all on function public.uipath_queue_state(uuid) from public, anon;
grant execute on function public.uipath_queue_state(uuid) to authenticated;

-- ---------- «Управление» → «Запуски»: очередь, убрать, пауза (только администратор) ----------
create or replace function public.uipath_queue_admin()
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  if not coalesce((select public.am_i_admin()), false) then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'pause', coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true',
    'max', coalesce(nullif(private.uipath_setting('uipath_queue_max'), '')::int, 30),
    'items', (select coalesce(jsonb_agg(x order by x.ord, x.created_at desc), '[]'::jsonb) from (
      select q.id, q.company_id, coalesce(co.name, 'Все фирмы с роботом') as firm, q.robot_code as robot, rb.name as robot_name, q.kind, q.status,
             q.created_at, q.started_at, q.finished_at, q.not_before, q.note, q.tries, q.fake,
             p.full_name as who, case when q.status = 'queued' then private.uipath_queue_pos(q.id) end as position,
             case q.status when 'started' then 0 when 'queued' then 1 else 2 end as ord
        from public.uipath_queue q
        left join public.companies co on co.id = q.company_id
        left join public.robots rb on rb.code = q.robot_code
        left join public.profiles p on p.id = q.requested_by
       where q.status in ('queued', 'started') or q.created_at > now() - interval '2 days'
       order by case q.status when 'started' then 0 when 'queued' then 1 else 2 end, q.created_at desc
       limit 60) x));
end $function$;
revoke all on function public.uipath_queue_admin() from public, anon;
grant execute on function public.uipath_queue_admin() to authenticated;

create or replace function public.uipath_queue_cancel(p_id uuid)
 returns boolean language plpgsql security definer set search_path to '' as $function$
begin
  if not coalesce((select public.am_i_admin()), false) then raise exception 'Только для администратора ESEP'; end if;
  update public.uipath_queue set status = 'cancelled', finished_at = now(), note = 'убрано из очереди администратором'
   where id = p_id and status = 'queued';
  return found;
end $function$;
revoke all on function public.uipath_queue_cancel(uuid) from public, anon;
grant execute on function public.uipath_queue_cancel(uuid) to authenticated;

create or replace function public.uipath_queue_pause(p_on boolean)
 returns boolean language plpgsql security definer set search_path to '' as $function$
begin
  if not coalesce((select public.am_i_admin()), false) then raise exception 'Только для администратора ESEP'; end if;
  perform private.uipath_setting_set('uipath_queue_pause', case when p_on then 'true' else 'false' end);
  return p_on;
end $function$;
revoke all on function public.uipath_queue_pause(boolean) from public, anon;
grant execute on function public.uipath_queue_pause(boolean) to authenticated;

-- ---------- для функции orchestrator (только service_role) ----------
-- настройки и заявки, которые сейчас «на компьютере»
create or replace function public.uipath_queue_cfg()
 returns jsonb language sql stable security definer set search_path to '' as $function$
  select jsonb_build_object(
    'pause', coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true',
    'fake_busy', coalesce(private.uipath_setting('uipath_fake_busy'), '') = 'true',
    'fake_user', coalesce(private.uipath_setting('uipath_fake_user'), '') = 'true',
    'queued', (select count(*) from public.uipath_queue q where q.status = 'queued' and (q.not_before is null or q.not_before <= now())),
    'started', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'company_id', q.company_id, 'robot', q.robot_code,
                  'job_id', q.job_id, 'started_at', q.started_at, 'fake', q.fake, 'ref_id', q.ref_id)), '[]'::jsonb)
                  from public.uipath_queue q where q.status = 'started'))
$function$;
revoke all on function public.uipath_queue_cfg() from public, anon, authenticated;
grant execute on function public.uipath_queue_cfg() to service_role;

-- взять следующую заявку (сначала плановые, потом ручные; по времени); блокировка — без двойного запуска
create or replace function public.uipath_queue_take(p_fake boolean default false)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare r public.uipath_queue;
begin
  -- та же блокировка, что в uipath_ask: два queue_kick одновременно не возьмут две заявки
  perform pg_advisory_xact_lock(hashtext('public.uipath_queue'));
  if exists (select 1 from public.uipath_queue where status = 'started') then return null; end if;
  select * into r from public.uipath_queue q
   where q.status = 'queued' and (q.not_before is null or q.not_before <= now())
   order by (q.kind = 'schedule') desc, q.created_at
   limit 1 for update skip locked;
  if not found then return null; end if;
  update public.uipath_queue set status = 'started', started_at = now(), tries = tries + 1, fake = p_fake, job_id = null, note = null
   where id = r.id;
  return jsonb_build_object('id', r.id, 'company_id', r.company_id, 'robot', r.robot_code, 'requested_by', r.requested_by, 'kind', r.kind);
end $function$;
revoke all on function public.uipath_queue_take(boolean) from public, anon, authenticated;
grant execute on function public.uipath_queue_take(boolean) to service_role;

-- ---------- что робот возьмёт из кабинета по заявке ----------
-- «Мониторинг КН» по одной фирме: КН и «Мои документы» заново; ЛС — только если сегодня ещё не запрашивался (раз в день, решение 25.11.2026).
-- По образцу ls_refresh_request, без проверки can_run_uipath — права уже проверил uipath_ask.
-- Сами «Мои документы» заново даёт kn_plan_cycle, пока заявка фирмы на компьютере (ниже).
create or replace function private.kn_refresh_request(p_company uuid)
 returns int language plpgsql security definer set search_path to '' as $function$
declare today date := (now() at time zone 'Asia/Almaty')::date; r jsonb; cd date;
begin
  if not exists (select 1 from public.companies c where c.id = p_company and c.archived_at is null)
     or not exists (select 1 from public.kn_cycle k where k.company_id = p_company) then return 0; end if;
  -- КН (уведомления) текущего цикла — заново
  cd := private.kn_cycle_day(p_company, today);
  if cd is not null then
    update public.kn_cycle set kn_done_at = null, tries = 0, last_error = null, updated_at = now()
     where company_id = p_company and week = cd and not ls_only and kn_done_at is not null;
  end if;
  -- ЛС запрашивается один раз в день (решение Жанны 25.11.2026): сегодня уже запрошен или получен — не трогаем
  if exists (select 1 from public.kn_cycle k where k.company_id = p_company
              and ((k.ls_requested_at at time zone 'Asia/Almaty')::date = today
                   or (k.ls_requested_at is not null and (k.ls_done_at at time zone 'Asia/Almaty')::date = today))) then
    return 1;
  end if;
  r := private.kn_plan_cycle(p_company, false);
  -- ЛС и так ещё в работе (недельный цикл идёт) — не трогаем; «Мои документы» kn_plan_cycle даст сам, пока заявка на компьютере.
  -- (в отличие от ls_refresh_request смотрим не на done: пока заявка started, план фирмы не done из-за «Моих документов»)
  if coalesce((r->>'ls_process')::boolean, false) then return 1; end if;
  if cd = today then
    update public.kn_cycle set ls_requested_at = null, ls_done_at = null, tries = 0, last_error = null, updated_at = now()
      where company_id = p_company and week = (select max(week) from public.kn_cycle where company_id = p_company and not ls_only);
  else
    insert into public.kn_cycle(company_id, week, ls_only) values (p_company, today, true)
      on conflict (company_id, week) do update set ls_requested_at = null, ls_done_at = null, tries = 0, last_error = null, updated_at = now()
      where public.kn_cycle.ls_only;
  end if;
  return 1;
end $function$;
revoke all on function private.kn_refresh_request(uuid) from public, anon, authenticated;

-- «Диагностика»: запрос синхронизации с ИС ЭСФ (sync_requests) по одной фирме или (p_company null) по всем фирмам с роботом —
-- проверки как в sync_request_create / diag_schedule_kick; робот заберёт его через sync_take
create or replace function private.uipath_sync_request(p_company uuid, p_user uuid)
 returns uuid language plpgsql security definer set search_path to '' as $function$
declare v_robot uuid; v_ids uuid[]; v_id uuid; v_busy timestamptz;
begin
  select id into v_robot from public.robots where code = 'esf_diagnostics';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'робот не забрал запрос')
   where finished_at is null and taken_at is null and created_at < now() - interval '2 hours';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'закрыт по времени')
   where finished_at is null and taken_at is not null and taken_at < now() - interval '8 hours';
  select max(created_at) into v_busy from public.sync_requests where finished_at is null;
  if v_busy is not null then
    raise exception 'синхронизация с ИС ЭСФ уже идёт (с %) — дождитесь, пока робот закончит', to_char(v_busy at time zone 'Asia/Almaty', 'HH24:MI');
  end if;
  select array_agg(co.id order by co.name) into v_ids
    from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null and co.onec_url is not null
   where cr.robot_id = v_robot and cr.enabled and cr.status = 'active' and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now())
     and (p_company is null or co.id = p_company);
  if v_ids is null then raise exception 'робот «Диагностика поступлений и реализаций» у фирмы не готов к работе или не указан адрес 1С'; end if;
  insert into public.sync_requests(robot_id, company_ids, requested_by) values (v_robot, v_ids, p_user) returning id into v_id;
  return v_id;
end $function$;
revoke all on function private.uipath_sync_request(uuid, uuid) from public, anon, authenticated;

-- подготовить данные для робота по заявке:
--   statistics      — задание robot_runs на одну фирму (робот заберёт через run_take);
--   kn_monitoring   — private.kn_refresh_request, запуск с ПоРасписанию = true (робот берёт только то, что попросил кабинет);
--   esf_diagnostics — private.uipath_sync_request (фирма или все фирмы для плановой заявки) → sync_take.
create or replace function public.uipath_queue_prepare(p_id uuid)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare q public.uipath_queue; rid uuid; ref uuid; args jsonb := '{}'::jsonb;
begin
  select * into q from public.uipath_queue where id = p_id and status = 'started';
  if not found then raise exception 'Заявка не найдена'; end if;
  if q.robot_code = 'statistics' then
    select id into rid from public.robots where code = 'statistics';
    -- повтор после busy_user: робот прошлое задание не брал — используем его же
    select r.id into ref from public.robot_runs r where r.id = q.ref_id and r.status::text = 'queued';
    if ref is null then
    insert into public.robot_runs(robot_id, company_ids, check_date, source, requested_by, note)
      -- дата как у планового запуска «Статистики» — последний день прошлого месяца
      values (rid, array[q.company_id], (date_trunc('month', now() at time zone 'Asia/Almaty') - interval '1 day')::date, 'manual', q.requested_by, 'обновить сейчас (очередь робота)')
      returning id into ref;
    end if;
  elsif q.robot_code = 'kn_monitoring' then
    perform private.kn_refresh_request(q.company_id);
    args := jsonb_build_object('ПоРасписанию', true);
  elsif q.robot_code = 'esf_diagnostics' then
    ref := private.uipath_sync_request(q.company_id, q.requested_by);
  end if;
  update public.uipath_queue set ref_id = ref where id = p_id;
  return jsonb_build_object('robot', q.robot_code, 'ref_id', ref, 'args', args);
end $function$;
revoke all on function public.uipath_queue_prepare(uuid) from public, anon, authenticated;
grant execute on function public.uipath_queue_prepare(uuid) to service_role;

-- запрос синхронизации заявки закрыть (заявка закончилась, снята или ушла на повтор)
create or replace function private.uipath_queue_sync_close(p_id uuid, p_note text)
 returns void language plpgsql security definer set search_path to '' as $function$
begin
  update public.sync_requests s set finished_at = now(), note = coalesce(s.note, p_note)
    from public.uipath_queue q
   where q.id = p_id and q.robot_code = 'esf_diagnostics' and s.id = q.ref_id and s.finished_at is null;
end $function$;
revoke all on function private.uipath_queue_sync_close(uuid, text) from public, anon, authenticated;

-- отметка заявки: started (номер задания) / done / error / retry (p_retry_min — снова в очередь через N мин)
create or replace function public.uipath_queue_mark(p_id uuid, p_status text, p_job bigint default null, p_note text default null, p_retry_min int default null)
 returns void language plpgsql security definer set search_path to '' as $function$
begin
  if p_retry_min is not null then
    perform private.uipath_queue_sync_close(p_id, left(coalesce(p_note, 'повтор позже'), 200));
    update public.uipath_queue set status = 'queued', not_before = now() + make_interval(mins => p_retry_min),
           started_at = null, job_id = null, note = left(p_note, 300)
     where id = p_id and status = 'started';
  elsif p_status = 'started' then
    update public.uipath_queue set job_id = p_job, note = left(p_note, 300) where id = p_id and status = 'started';
  elsif p_status in ('done', 'error', 'cancelled') then
    perform private.uipath_queue_sync_close(p_id, case when p_status = 'done' then null else left(coalesce(p_note, p_status), 200) end);
    update public.uipath_queue set status = p_status, finished_at = now(), note = left(p_note, 300)
     where id = p_id and status in ('queued', 'started');
  else raise exception 'Неизвестное состояние %', p_status;
  end if;
end $function$;
revoke all on function public.uipath_queue_mark(uuid, text, bigint, text, int) from public, anon, authenticated;
grant execute on function public.uipath_queue_mark(uuid, text, bigint, text, int) to service_role;

-- заглушка теста: заявка «выполнена» — тихая отметка «Обновлено (тест)» в карточке робота фирмы;
-- у «Диагностики» — как после настоящей синхронизации: серверная проверка по 1С (robot_runs, как robot-api sync_done).
-- Плановая заявка без фирмы — только закрывается.
create or replace function public.uipath_queue_fake_done(p_id uuid)
 returns void language plpgsql security definer set search_path to '' as $function$
declare q public.uipath_queue; rid uuid;
begin
  select * into q from public.uipath_queue where id = p_id and status = 'started' and fake;
  if not found then return; end if;
  select id into rid from public.robots where code = q.robot_code;
  update public.uipath_queue set status = 'done', finished_at = now(), note = 'Обновлено (тест)' where id = p_id;
  -- то, что подготовил uipath_queue_prepare, закрываем как после настоящего робота
  -- синхронизация «прошла» по всем фирмам запроса — второй круг (sync_finish_alert) не нужен
  update public.sync_requests set done_ids = company_ids where id = q.ref_id and q.robot_code = 'esf_diagnostics' and finished_at is null;
  perform private.uipath_queue_sync_close(p_id, null);
  if q.robot_code = 'statistics' and q.ref_id is not null then
    update public.robot_runs set status = 'done', started_at = coalesce(started_at, now()), finished_at = now(), note = 'Обновлено (тест)'
     where id = q.ref_id and status::text in ('queued', 'running');
  end if;
  if q.company_id is null then return; end if;
  insert into public.robot_status(company_id, robot_id, key, label, at)
    values (q.company_id, rid, 'queue_test', 'Обновлено (тест)', now())
    on conflict (company_id, robot_id, key) do update set label = excluded.label, at = excluded.at;
  if q.robot_code = 'esf_diagnostics' then
    insert into public.robot_runs(robot_id, company_ids, check_date, source, requested_by, note)
      values (rid, array[q.company_id], (now() at time zone 'Asia/Almaty')::date, 'schedule', null, 'после синхронизации с ИС ЭСФ (тест)');
  end if;
end $function$;
revoke all on function public.uipath_queue_fake_done(uuid) from public, anon, authenticated;
grant execute on function public.uipath_queue_fake_done(uuid) to service_role;

-- ---------- «Мониторинг КН»: ручное обновление в плане робота ----------
-- Пока заявка фирмы «на компьютере» (started), «Мои документы» проверяются заново в любое время дня, в т. ч. в дни без проверки.
-- Фирма уже обновлена вручную сегодня (заявка done) — вечерний проход после 19:00 её пропускает (ответ Жанны №1, 03.12.2026).
-- Остальное — как в боевой private.kn_plan_cycle на 03.12.2026 (снимок supabase/sql-snapshots/2026-12-03-uipath-prod.sql).
create or replace function private.kn_plan_cycle(p_company uuid, p_force boolean default false)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
-- 24.11.2026 (решения Жанны):
-- • «Мои документы» проверяются, пока отчёт не принят (без ограничения «срок + 7 дней»):
--   в день проверки — в первый проход, дальше каждый день в проход после 19:00 (до 23:30);
--   в дни без проверки — отдельная строка kn_cycle на сегодня (ls_only), только «Мои документы».
-- • ЛС: запрос в день проверки; если до 22:00 не обновился — запрос повторяется один раз (вместо правила 12 ч).
-- 03.12.2026: «↻ Обновить сейчас» (uipath_queue) — см. выше.
declare loc timestamp := now() at time zone 'Asia/Almaty';
  today date := loc::date;
  wk date := date_trunc('week', today)::date;
  days date[] := private.kn_cycle_days(p_company, today);
  cd date := private.kn_cycle_day(p_company, today);
  chk timestamp := case when loc::time >= time '19:00' then today + time '19:00' else today - 1 + time '19:00' end;
  c public.kn_cycle; rep jsonb; need_rep boolean; need_ls boolean; nxt date; side boolean := false;
  man_at timestamptz;   -- ручная заявка фирмы сейчас на компьютере: с какого времени
  man_done boolean;     -- сегодня фирму уже обновили вручную
begin
  select max(q.started_at) into man_at from public.uipath_queue q
   where q.company_id = p_company and q.robot_code = 'kn_monitoring' and q.status = 'started';
  man_done := exists (select 1 from public.uipath_queue q
   where q.company_id = p_company and q.robot_code = 'kn_monitoring' and q.kind = 'manual' and q.status = 'done'
     and (q.finished_at at time zone 'Asia/Almaty')::date = today);
  if cd is null and p_force then cd := today; side := true; end if;
  select coalesce(jsonb_agg(jsonb_build_object('form', r.form_code, 'name', r.form_name, 'period_key', r.period_key,
           'period_text', private.kn_period_text(r.period_key), 'due', r.due, 'state', r.state,
           'conditional', r.state in ('maybe','none'))), '[]'::jsonb)
    into rep
  from private.firm_tax_rows2(p_company) r
  where r.state in ('open','maybe','overdue') or (r.state = 'none' and today <= r.due + 7);
  if cd is null then
    select min(d) into nxt from unnest(days) d where d > today;
    if jsonb_array_length(rep) > 0 and ((loc::time >= time '19:00' and not man_done) or man_at is not null) then
      insert into public.kn_cycle(company_id, week, ls_only, ls_done_at, kn_done_at) values (p_company, today, true, now(), now()) on conflict do nothing;
      select * into c from public.kn_cycle where company_id = p_company and week = today;
      if c.reports_done_at is null or (man_at is not null and c.reports_done_at < man_at)
         or (man_at is null and (c.reports_done_at at time zone 'Asia/Almaty') < chk) then
        return jsonb_build_object('week', wk, 'run_day', today, 'pay_day', false, 'done', false, 'ls_request', false, 'ls_process', false, 'kn', false,
                                  'reports', rep, 'note', case when man_at is not null then 'только «Мои документы»: обновить сейчас' else 'только «Мои документы»: есть несданные отчёты' end,
                                  'tries', c.tries, 'last_error', c.last_error);
      end if;
    end if;
    return jsonb_build_object('week', wk, 'run_day', nxt, 'pay_day', nxt is distinct from wk, 'done', true, 'ls_request', false, 'ls_process', false, 'kn', false, 'reports', '[]'::jsonb,
                              'note', 'на этой неделе проверка ' || coalesce(to_char(nxt, 'DD.MM'), '—'));
  end if;
  if p_force then update public.kn_cycle set kn_done_at = null, reports_done_at = null, tries = 0, last_error = null where company_id = p_company and week = cd; end if;
  insert into public.kn_cycle(company_id, week, ls_only, ls_done_at) values (p_company, cd, side, case when side then now() end) on conflict do nothing;
  select * into c from public.kn_cycle where company_id = p_company and week = cd;
  need_rep := jsonb_array_length(rep) > 0 and (c.reports_done_at is null
    or (man_at is not null and c.reports_done_at < man_at)
    or (not man_done and (cd < today or loc::time >= time '19:00') and (c.reports_done_at at time zone 'Asia/Almaty') < chk));
  need_ls := c.ls_done_at is null;
  return jsonb_build_object(
    'week', wk, 'run_day', cd, 'pay_day', cd <> wk,
    'ls_request', need_ls and (c.ls_requested_at is null
                               or (loc::time >= time '22:00' and (c.ls_requested_at at time zone 'Asia/Almaty') < today + time '21:00')),
    'ls_process', need_ls,
    'kn', c.kn_done_at is null,
    'reports', case when need_rep then rep else '[]'::jsonb end,
    'done', not need_ls and c.kn_done_at is not null and not need_rep,
    'tries', c.tries, 'last_error', c.last_error);
end $function$;

-- ---------- «Диагностика» по расписанию (07:00, второй круг) — через ту же очередь ----------
-- Плановая заявка без фирмы (все фирмы с роботом); первой в очереди, но не перебивает работающего робота.
-- Возвращаемые тексты — как раньше (их читает private.sync_finish_alert и журнал cron).
create or replace function private.diag_schedule_kick(p_force boolean default false)
 returns text language plpgsql security definer set search_path to '' as $function$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; v_robot uuid; v_n int;
begin
  if not p_force and not private.is_workday(v_today) then return 'выходной — не запускаю'; end if;
  select id into v_robot from public.robots where code = 'esf_diagnostics';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'робот не забрал запрос')
   where finished_at is null and taken_at is null and created_at < now() - interval '2 hours';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'закрыт по времени')
   where finished_at is null and taken_at is not null and taken_at < now() - interval '8 hours';
  if exists (select 1 from public.sync_requests where finished_at is null) then return 'синхронизация уже идёт — второй раз не запускаю'; end if;
  if exists (select 1 from public.uipath_queue where company_id is null and robot_code = 'esf_diagnostics' and status in ('queued', 'started')) then
    return 'плановая синхронизация уже в очереди робота';
  end if;
  select count(*) into v_n
    from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null and co.onec_url is not null
   where cr.robot_id = v_robot and cr.enabled and cr.status = 'active' and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now());
  if v_n = 0 then return 'нет фирм с роботом'; end if;
  insert into public.uipath_queue(company_id, robot_code, kind, requested_by, note) values (null, 'esf_diagnostics', 'schedule', null, 'по расписанию');
  return 'запрошено фирм: ' || v_n || ' (через очередь робота)';
end $function$;
revoke all on function private.diag_schedule_kick(boolean) from public, anon, authenticated;

-- ---------- cron: сторож + толчок orchestrator раз в минуту ----------
create or replace function private.uipath_queue_kick()
 returns int language plpgsql security definer set search_path to '' as $function$
declare v_key text; v_url text; v_txt text := ''; r record;
begin
  v_key := private.uipath_setting('server_robot_key');
  v_url := nullif(private.uipath_setting('functions_url'), '');
  -- сторож: запуск не дошёл до робота (нет номера задания) дольше 2 ч — ошибка; задание с номером закрывает queue_kick по его
  -- состоянию, сторож — только страховка через 8 ч (как у синхронизации с ИС ЭСФ в боевом: taken_at + 8 ч);
  -- ждёт в очереди дольше 6 ч — робот был недоступен
  for r in update public.uipath_queue q set status = 'error', finished_at = now(),
                   note = case when q.job_id is null then 'робот на компьютере ESEP не принял запуск за 2 часа' else 'робот на компьютере ESEP не закончил за 8 часов' end
            where q.status = 'started' and not q.fake
              and ((q.job_id is null and q.started_at < now() - interval '2 hours') or q.started_at < now() - interval '8 hours')
            returning q.id, q.company_id, q.robot_code, q.job_id loop
    perform private.uipath_queue_sync_close(r.id, case when r.job_id is null then 'робот не принял запуск за 2 часа' else 'робот не закончил за 8 часов' end);
    v_txt := v_txt || E'\n• ' || coalesce((select name from public.companies where id = r.company_id), 'все фирмы') || ' — '
                  || coalesce((select name from public.robots where code = r.robot_code), r.robot_code)
                  || case when r.job_id is null then ': не принял запуск за 2 часа' else ': не закончил за 8 часов' end;
  end loop;
  -- заглушка теста, которую никто не закрыл (функция не вызывалась) — снять
  update public.uipath_queue set status = 'error', finished_at = now(), note = 'заглушка теста не закрыла заявку'
   where status = 'started' and fake and started_at < now() - interval '2 hours';
  for r in update public.uipath_queue q set status = 'cancelled', finished_at = now(), note = 'робот на компьютере ESEP был недоступен 6 часов — заявка снята, нажмите «Обновить сейчас» ещё раз'
            where q.status = 'queued' and q.created_at < now() - interval '6 hours' returning q.company_id, q.robot_code loop
    v_txt := v_txt || E'\n• ' || coalesce((select name from public.companies where id = r.company_id), 'все фирмы') || ' — '
                  || coalesce((select name from public.robots where code = r.robot_code), r.robot_code) || ': не начат за 6 часов, снят';
  end loop;
  -- администратору в Telegram — только где это включено (боевой: uipath_queue_tg = 'true'); в тесте не пишем
  if v_txt <> '' and v_key is not null and v_url is not null and coalesce(private.uipath_setting('uipath_queue_tg'), '') = 'true' then
    perform net.http_post(url := v_url || '/tg-send',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
      body := jsonb_build_object('admin_text', '⚠ Очередь робота на компьютере ESEP' || v_txt || E'\nПроверьте, что компьютер ESEP включён и робот подключён. Управление → Запуски.'),
      timeout_milliseconds := 5000);
  end if;
  if not exists (select 1 from public.uipath_queue where status = 'started')
     and not exists (select 1 from public.uipath_queue where status = 'queued' and (not_before is null or not_before <= now())) then
    return 0;
  end if;
  if v_key is null or v_url is null then return 0; end if;
  perform net.http_post(url := v_url || '/orchestrator',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('action', 'queue_kick'), timeout_milliseconds := 30000);
  return 1;
end $function$;
revoke all on function private.uipath_queue_kick() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from cron.job where jobname = 'uipath-queue-kick') then
    perform cron.schedule('uipath-queue-kick', '* * * * *', 'select private.uipath_queue_kick()');
  end if;
end $$;

-- ---------- настройки по проектам (выполнить руками, значения у каждого проекта свои) ----------
-- esep-test:
--   select private.uipath_setting_set('functions_url', 'https://ovupvwfxkueisrdputys.supabase.co/functions/v1');
--   server_robot_key в private.settings должен быть; секрет функции orchestrator UIPATH_FAKE=1; uipath_queue_tg НЕ ставить.
--   проверка «робот занят» / «за компьютером человек»:
--   select private.uipath_setting_set('uipath_fake_busy', 'true');  -- 'false' — свободен
--   select private.uipath_setting_set('uipath_fake_user', 'true');  -- 'false' — человека нет
-- esep-cabinet (при выпуске):
--   select private.uipath_setting_set('functions_url', 'https://tmmzufjavpczqgyxbgeh.supabase.co/functions/v1');
--   select private.uipath_setting_set('uipath_queue_tg', 'true');
