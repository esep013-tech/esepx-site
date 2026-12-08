-- 08.12.2026 (Жанна 15:42: «При проверке реквизитов в статистике проверяются и отчёты»; карточка docs/tasks/2026-12-08-stat-tolko-rekvizity.md):
-- «⟳ Сверить с госпорталами» — заявка «Статистике» тоже в режиме requisites: робот читает только «Мой профиль» кабинета статистики,
-- отчёты не проверяет (robot-api v30: firms / jobs / run_take отдают mode = 'requisites' и у фирмы only_requisites = true).
-- Отчёты «Статистики» — по расписанию и «↻ Обновить сейчас», как раньше.
-- Тела функций — из 20261206_bez_limita.sql (uipath_ask_mode) и 20261206_sverka_zapusk.sql (uipath_queue_prepare), изменено только:
--   • mode = 'requisites' разрешён для kn_monitoring и statistics;
--   • задание robot_runs заявки «только реквизиты» — с пометкой «сверка с госпорталами: только реквизиты».
-- Повторяемо: drop constraint if exists + add, create or replace, те же права.

alter table public.uipath_queue drop constraint if exists uipath_queue_mode_chk;
alter table public.uipath_queue add constraint uipath_queue_mode_chk
  check (mode is null or (mode = 'requisites' and robot_code in ('kn_monitoring', 'statistics')));

create or replace function public.uipath_ask_mode(p_company uuid, p_robot text, p_mode text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); r record; n int; mx int; nid uuid; busy boolean;
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  if p_robot not in ('kn_monitoring', 'statistics', 'esf_diagnostics') then raise exception 'Этого робота нельзя обновить по кнопке'; end if;
  if p_mode is not null and not (p_mode = 'requisites' and p_robot in ('kn_monitoring', 'statistics')) then raise exception 'Неизвестный режим обновления'; end if;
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

-- подготовка заявки: «только реквизиты» у «Статистики» — то же задание robot_runs на одну фирму, с пометкой; остальное — как в 20261206_sverka_zapusk.sql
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
      values (rid, array[q.company_id], (date_trunc('month', now() at time zone 'Asia/Almaty') - interval '1 day')::date, 'manual', q.requested_by,
              case when q.mode = 'requisites' then 'сверка с госпорталами: только реквизиты (очередь робота)' else 'обновить сейчас (очередь робота)' end)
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
