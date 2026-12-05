-- 05.12.2026: «↻ Обновить сейчас» у «Статистики» по одной фирме проверял все фирмы — процесс UiPath берёт фирмы через
-- robot-api firms, а не run_take (исправлено в robot-api v24: при запуске из фирмы робот видит только эту фирму).
-- Здесь — задание «Статистики» (robot_runs, uipath_queue.ref_id) живёт вместе с заявкой:
--   • private.uipath_queue_run_close — закрыть задание заявки (done / error; cancelled → error с пометкой);
--     вызывают uipath_queue_mark (done / error / cancelled) и сторож private.uipath_queue_kick (2 ч / 8 ч / 6 ч в очереди);
--   • повтор (busy_user, p_retry_min): задание из running снова в queued (started_at = null),
--     uipath_queue_prepare берёт прошлое задание и в статусе running;
-- Остальная логика mark / prepare / kick — без изменений (20261203_uipath_queue.sql). Повторяемо: create or replace + те же права.

create or replace function private.uipath_queue_run_close(p_id uuid, p_status text, p_note text)
 returns void language plpgsql security definer set search_path to '' as $function$
begin
  update public.robot_runs r
     set status = case when p_status = 'done' then 'done' else 'error' end,
         finished_at = now(),
         note = case when p_status = 'cancelled' then left('заявка очереди снята' || coalesce(': ' || p_note, ''), 300)
                     when p_status = 'error' then left(coalesce(p_note, r.note), 300)
                     else r.note end
    from public.uipath_queue q
    join public.robots rb on rb.code = 'statistics'
   where q.id = p_id and q.robot_code = 'statistics' and q.ref_id is not null
     and r.id = q.ref_id and r.robot_id = rb.id and r.status::text in ('queued', 'running');
end $function$;
revoke all on function private.uipath_queue_run_close(uuid, text, text) from public, anon, authenticated;

create or replace function public.uipath_queue_mark(p_id uuid, p_status text, p_job bigint default null, p_note text default null, p_retry_min int default null)
 returns void language plpgsql security definer set search_path to '' as $function$
begin
  if p_retry_min is not null then
    perform private.uipath_queue_sync_close(p_id, left(coalesce(p_note, 'повтор позже'), 200));
    -- задание «Статистики» снова ждёт робота (05.12.2026)
    update public.robot_runs r set status = 'queued', started_at = null
      from public.uipath_queue q
     where q.id = p_id and q.status = 'started' and q.robot_code = 'statistics' and r.id = q.ref_id and r.status::text = 'running';
    update public.uipath_queue set status = 'queued', not_before = now() + make_interval(mins => p_retry_min),
           started_at = null, job_id = null, note = left(p_note, 300)
     where id = p_id and status = 'started';
  elsif p_status = 'started' then
    update public.uipath_queue set job_id = p_job, note = left(p_note, 300) where id = p_id and status = 'started';
  elsif p_status in ('done', 'error', 'cancelled') then
    perform private.uipath_queue_sync_close(p_id, case when p_status = 'done' then null else left(coalesce(p_note, p_status), 200) end);
    -- задание «Статистики» заявки закрываем тем же итогом (05.12.2026); только пока заявка открыта
    if exists (select 1 from public.uipath_queue where id = p_id and status in ('queued', 'started')) then
      perform private.uipath_queue_run_close(p_id, p_status, p_note);
    end if;
    update public.uipath_queue set status = p_status, finished_at = now(), note = left(p_note, 300)
     where id = p_id and status in ('queued', 'started');
  else raise exception 'Неизвестное состояние %', p_status;
  end if;
end $function$;
revoke all on function public.uipath_queue_mark(uuid, text, bigint, text, int) from public, anon, authenticated;
grant execute on function public.uipath_queue_mark(uuid, text, bigint, text, int) to service_role;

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
    perform private.uipath_queue_run_close(r.id, 'error', case when r.job_id is null then 'робот не принял запуск за 2 часа' else 'робот не закончил за 8 часов' end);
    v_txt := v_txt || E'\n• ' || coalesce((select name from public.companies where id = r.company_id), 'все фирмы') || ' — '
                  || coalesce((select name from public.robots where code = r.robot_code), r.robot_code)
                  || case when r.job_id is null then ': не принял запуск за 2 часа' else ': не закончил за 8 часов' end;
  end loop;
  -- заглушка теста, которую никто не закрыл (функция не вызывалась) — снять
  update public.uipath_queue set status = 'error', finished_at = now(), note = 'заглушка теста не закрыла заявку'
   where status = 'started' and fake and started_at < now() - interval '2 hours';
  for r in update public.uipath_queue q set status = 'cancelled', finished_at = now(), note = 'робот на компьютере ESEP был недоступен 6 часов — заявка снята, нажмите «Обновить сейчас» ещё раз'
            where q.status = 'queued' and q.created_at < now() - interval '6 hours' returning q.id, q.company_id, q.robot_code loop
    perform private.uipath_queue_run_close(r.id, 'cancelled', 'не начат за 6 часов');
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
