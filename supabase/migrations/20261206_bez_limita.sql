-- Лимит «раз в час» на «↻ Обновить сейчас» и «⟳ Сверить с госпорталами» убран (решение Жанны 06.12.2026 17:19):
-- защита уже есть — вторая заявка по фирме+роботу не ставится, 10 заявок на человека, общий предел очереди,
-- компьютер ESEP перед запуском проверяет, что робот свободен и за компьютером никто не работает.
-- Тела функций — из 20261206_sverka_zapusk.sql без блока лимита; wait_until в uipath_queue_state — всегда null (кабинет не показывает «снова через …»).
create or replace function public.uipath_ask_mode(p_company uuid, p_robot text, p_mode text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); r record; n int; mx int; nid uuid; busy boolean;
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
  select count(*) into n from public.uipath_queue q where q.requested_by = me and q.status in ('queued', 'started');
  if n >= 10 then return jsonb_build_object('ok', false, 'error', 'У вас уже 10 заявок в очереди робота — дождитесь, пока они выполнятся'); end if;
  mx := coalesce(nullif(private.uipath_setting('uipath_queue_max'), '')::int, 30);
  select count(*) into n from public.uipath_queue q where q.status in ('queued', 'started');
  if n >= mx then return jsonb_build_object('ok', false, 'error', 'Очередь робота заполнена, попробуйте через час'); end if;

  insert into public.uipath_queue(company_id, robot_code, kind, requested_by, mode) values (p_company, p_robot, 'manual', me, p_mode) returning id into nid;
  busy := exists (select 1 from public.uipath_queue q where q.status = 'started')
       or coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true';
  return jsonb_build_object('ok', true, 'id', nid, 'status', 'queued', 'mode', p_mode, 'position', private.uipath_queue_pos(nid), 'busy', busy);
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
    'wait_until', null
  )), '[]'::jsonb) from last l
$function$;
revoke all on function public.uipath_queue_state(uuid) from public, anon;
grant execute on function public.uipath_queue_state(uuid) to authenticated;
