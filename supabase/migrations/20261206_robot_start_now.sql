-- 06.12.2026 (замечание Жанны 14:40, карточка docs/tasks/2026-12-06-robot-start-now.md):
-- после «↻ Обновить сейчас» / «⟳ Сверить с госпорталами» предупреждение на компьютере ESEP появлялось через 30–60 с и больше:
-- заявка (uipath_ask / uipath_ask_mode) только ложилась в очередь, а запускал её cron uipath-queue-kick раз в минуту
-- (в среднем ~30 с ожидания, до 60 с), и только потом orchestrator queue_kick стартовал задание в Orchestrator.
-- Теперь: новая заявка сразу толкает orchestrator queue_kick (pg_net уходит после фиксации вставки), если на компьютере ESEP
-- нет заявки в работе и не включена пауза. Cron раз в минуту остаётся запасным (и сторожем) — ничего в нём не меняется.
-- Двойной запуск исключён как раньше: uipath_queue_take под той же блокировкой и не берёт заявку, пока есть started.
-- Повторяемо: create or replace, drop trigger if exists.

create or replace function private.uipath_queue_kick_now()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare v_key text; v_url text;
begin
  if coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true' then return null; end if;
  if exists (select 1 from public.uipath_queue q where q.status = 'started') then return null; end if;
  v_key := private.uipath_setting('server_robot_key');
  v_url := nullif(private.uipath_setting('functions_url'), '');
  if v_key is null or v_url is null then return null; end if;
  perform net.http_post(url := v_url || '/orchestrator',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('action', 'queue_kick'), timeout_milliseconds := 30000);
  return null;
exception when others then
  -- толчок не удался — заявка всё равно в очереди, её запустит cron в течение минуты
  return null;
end $function$;
revoke all on function private.uipath_queue_kick_now() from public, anon, authenticated;

drop trigger if exists uipath_queue_kick_now on public.uipath_queue;
create trigger uipath_queue_kick_now after insert on public.uipath_queue
  for each row when (new.status = 'queued' and new.not_before is null)
  execute function private.uipath_queue_kick_now();
