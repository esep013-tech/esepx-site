-- 06.12.2026 (замечание Жанны, карточка docs/tasks/2026-12-06-sverka-zapusk.md):
-- «⟳ Сверить с госпорталами» в фирме сразу сверяет по тому, что есть, и ставит в очередь робота (как «↻ Обновить сейчас»)
-- свежие данные по ЭТОЙ фирме: «Мониторинг КН» — только реквизиты из профиля кабинета налогоплательщика (режим requisites:
-- без проверки КН, «Моих документов» и ЛС), «Статистика» — обычная проверка фирмы (профиль она читает сама).
-- Очередь, лимиты и права — те же (uipath_ask → uipath_ask_mode); новое — поле uipath_queue.mode:
--   null        — обычная заявка «↻ Обновить сейчас»;
--   requisites  — только реквизиты (kn_monitoring): robot-api kn_plan отдаёт план «|РЕКВИЗИТЫ|», цикл КН не трогается.
-- Лимит «раз в час»: заявка «только реквизиты» ждёт час после любой заявки фирмы+робота (обычная тоже приносит реквизиты);
-- обычная «↻ Обновить сейчас» считает только обычные. Ждёт «только реквизиты», а нажали «↻ Обновить сейчас» — заявка
-- становится обычной (вторую не ставим).
-- Повторяемо: add column if not exists, create or replace, те же права.

alter table public.uipath_queue add column if not exists mode text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'uipath_queue_mode_chk') then
    alter table public.uipath_queue add constraint uipath_queue_mode_chk check (mode is null or (mode = 'requisites' and robot_code = 'kn_monitoring'));
  end if;
end $$;

-- ---------- кнопка «↻ Обновить сейчас» (uipath_ask) и «⟳ Сверить с госпорталами» (uipath_ask_mode, p_mode = 'requisites') ----------
-- логика одна — в uipath_ask_mode; uipath_ask(p_company, p_robot) остаётся с прежними параметрами и зовёт её с p_mode = null
create or replace function public.uipath_ask_mode(p_company uuid, p_robot text, p_mode text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); r record; last_at timestamptz; n int; mx int; nid uuid; busy boolean;
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  if p_robot not in ('kn_monitoring', 'statistics', 'esf_diagnostics') then raise exception 'Этого робота нельзя обновить по кнопке'; end if;
  if p_mode is not null and not (p_mode = 'requisites' and p_robot = 'kn_monitoring') then raise exception 'Неизвестный режим обновления'; end if;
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
  -- уже ждёт или идёт — вторую не ставим; ждёт «только реквизиты», а просят обычное обновление — заявка становится обычной
  select q.id, q.status, q.mode into r from public.uipath_queue q
   where q.company_id = p_company and q.robot_code = p_robot and q.status in ('queued', 'started') limit 1;
  if found then
    if p_mode is null and r.mode is not null and r.status = 'queued' then
      update public.uipath_queue set mode = null where id = r.id;
      r.mode := null;
    end if;
    return jsonb_build_object('ok', true, 'again', true, 'id', r.id, 'status', r.status, 'mode', r.mode, 'position', private.uipath_queue_pos(r.id));
  end if;
  -- лимит: раз в час на фирму+робота, отсчёт от прошлого нажатия (убранные администратором и сбои робота не считаются);
  -- «только реквизиты» — после любой заявки, обычная — после обычной
  select max(q.created_at) into last_at from public.uipath_queue q
   where q.company_id = p_company and q.robot_code = p_robot and q.kind = 'manual' and q.status in ('queued', 'started', 'done')
     and (p_mode is not null or q.mode is null);
  if last_at is not null and last_at > now() - interval '1 hour' then
    return jsonb_build_object('ok', false, 'limit', true, 'last_at', last_at, 'wait_until', last_at + interval '1 hour',
      'error', 'Обновлять можно раз в час — следующее обновление через ' || ceil(extract(epoch from (last_at + interval '1 hour' - now())) / 60)::int || ' мин.');
  end if;
  select count(*) into n from public.uipath_queue q where q.requested_by = me and q.status in ('queued', 'started');
  if n >= 10 then return jsonb_build_object('ok', false, 'error', 'У вас уже 10 заявок в очереди робота — дождитесь, пока они выполнятся'); end if;
  mx := coalesce(nullif(private.uipath_setting('uipath_queue_max'), '')::int, 30);
  select count(*) into n from public.uipath_queue q where q.status in ('queued', 'started');
  if n >= mx then return jsonb_build_object('ok', false, 'error', 'Очередь робота заполнена, попробуйте через час'); end if;

  insert into public.uipath_queue(company_id, robot_code, kind, requested_by, mode) values (p_company, p_robot, 'manual', me, p_mode) returning id into nid;
  busy := exists (select 1 from public.uipath_queue q where q.status = 'started')
       or coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true';
  return jsonb_build_object('ok', true, 'id', nid, 'status', 'queued', 'mode', p_mode, 'position', private.uipath_queue_pos(nid), 'busy', busy,
    'wait_until', now() + interval '1 hour');
end $function$;
revoke all on function public.uipath_ask_mode(uuid, text, text) from public, anon;
grant execute on function public.uipath_ask_mode(uuid, text, text) to authenticated;

create or replace function public.uipath_ask(p_company uuid, p_robot text)
 returns jsonb language sql security definer set search_path to '' as $function$
  select public.uipath_ask_mode(p_company, p_robot, null)
$function$;
revoke all on function public.uipath_ask(uuid, text) from public, anon;
grant execute on function public.uipath_ask(uuid, text) to authenticated;

-- состояние для кнопок: + mode; «Нажать снова через …» у «↻ Обновить сейчас» — только по обычным заявкам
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
    'id', l.id, 'company_id', l.company_id, 'robot', l.robot_code, 'mode', l.mode, 'status', l.status, 'created_at', l.created_at,
    'started_at', l.started_at, 'finished_at', l.finished_at, 'not_before', l.not_before,
    'note', case when l.status in ('error', 'cancelled', 'queued') then l.note end,
    'position', case when l.status = 'queued' then private.uipath_queue_pos(l.id) end,
    'busy', l.status = 'queued' and (exists (select 1 from public.uipath_queue s where s.status = 'started')
                                     or coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true'),
    'wait_until', (select max(x.created_at) + interval '1 hour' from public.uipath_queue x
                    where x.company_id = l.company_id and x.robot_code = l.robot_code and x.kind = 'manual' and x.mode is null
                      and x.status in ('queued', 'started', 'done') and x.created_at > now() - interval '1 hour')
  )), '[]'::jsonb) from last l
$function$;
revoke all on function public.uipath_queue_state(uuid) from public, anon;
grant execute on function public.uipath_queue_state(uuid) to authenticated;

-- «Управление» → «Запуски»: у заявки «только реквизиты» — пометка в названии робота
create or replace function public.uipath_queue_admin()
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  if not coalesce((select public.am_i_admin()), false) then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'pause', coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true',
    'max', coalesce(nullif(private.uipath_setting('uipath_queue_max'), '')::int, 30),
    'items', (select coalesce(jsonb_agg(x order by x.ord, x.created_at desc), '[]'::jsonb) from (
      select q.id, q.company_id, coalesce(co.name, 'Все фирмы с роботом') as firm, q.robot_code as robot,
             rb.name || case when q.mode = 'requisites' then ' — только реквизиты (сверка с госпорталами)' else '' end as robot_name, q.kind, q.status,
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

-- подготовка заявки: «только реквизиты» — цикл КН не сбрасываем (kn_refresh_request не зовём); остальное — как в 20261205_queue_close_run.sql
create or replace function public.uipath_queue_prepare(p_id uuid)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare q public.uipath_queue; rid uuid; ref uuid; args jsonb := '{}'::jsonb;
begin
  select * into q from public.uipath_queue where id = p_id and status = 'started';
  if not found then raise exception 'Заявка не найдена'; end if;
  if q.robot_code = 'statistics' then
    select id into rid from public.robots where code = 'statistics';
    -- повтор после busy_user: используем прошлое задание (05.12.2026: и если робот успел перевести его в running через firms)
    select r.id into ref from public.robot_runs r where r.id = q.ref_id and r.status::text in ('queued', 'running');
    if ref is null then
    insert into public.robot_runs(robot_id, company_ids, check_date, source, requested_by, note)
      -- дата как у планового запуска «Статистики» — последний день прошлого месяца
      values (rid, array[q.company_id], (date_trunc('month', now() at time zone 'Asia/Almaty') - interval '1 day')::date, 'manual', q.requested_by, 'обновить сейчас (очередь робота)')
      returning id into ref;
    end if;
  elsif q.robot_code = 'kn_monitoring' then
    if q.mode is null then perform private.kn_refresh_request(q.company_id); end if;
    args := jsonb_build_object('ПоРасписанию', true);
  elsif q.robot_code = 'esf_diagnostics' then
    ref := private.uipath_sync_request(q.company_id, q.requested_by);
  end if;
  update public.uipath_queue set ref_id = ref where id = p_id;
  return jsonb_build_object('robot', q.robot_code, 'mode', q.mode, 'ref_id', ref, 'args', args);
end $function$;
revoke all on function public.uipath_queue_prepare(uuid) from public, anon, authenticated;
grant execute on function public.uipath_queue_prepare(uuid) to service_role;

notify pgrst, 'reload schema';
