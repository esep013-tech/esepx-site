-- 05.12.2026: «↻ Обновить сейчас» у «Статистики» по одной фирме проверял все фирмы — процесс UiPath берёт фирмы через
-- robot-api firms, а не run_take (исправлено в robot-api v24: firms отдаёт фирмы задания заявки и переводит его в running).
-- Здесь: заявка закончилась (done / error / cancelled) — закрываем её задание robot_runs (uipath_queue.ref_id, робот statistics),
-- иначе оно остаётся «в работе». cancelled → error с пометкой. Остальное в uipath_queue_mark — без изменений (20261203_uipath_queue.sql).
-- Повторяемо: create or replace + те же права.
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
    -- задание «Статистики» заявки закрываем тем же итогом (05.12.2026)
    update public.robot_runs r
       set status = case when p_status = 'done' then 'done' else 'error' end,
           finished_at = now(),
           note = case when p_status = 'cancelled' then left('заявка очереди снята' || coalesce(': ' || p_note, ''), 300)
                       when p_status = 'error' then left(coalesce(p_note, r.note), 300)
                       else r.note end
      from public.uipath_queue q
      join public.robots rb on rb.code = 'statistics'
     where q.id = p_id and q.robot_code = 'statistics' and q.ref_id is not null and q.status in ('queued', 'started')
       and r.id = q.ref_id and r.robot_id = rb.id and r.status::text in ('queued', 'running');
    update public.uipath_queue set status = p_status, finished_at = now(), note = left(p_note, 300)
     where id = p_id and status in ('queued', 'started');
  else raise exception 'Неизвестное состояние %', p_status;
  end if;
end $function$;
revoke all on function public.uipath_queue_mark(uuid, text, bigint, text, int) from public, anon, authenticated;
grant execute on function public.uipath_queue_mark(uuid, text, bigint, text, int) to service_role;
