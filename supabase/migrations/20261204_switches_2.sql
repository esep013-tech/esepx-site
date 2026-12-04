-- 04.12.2026 — «Роботы и функции», правка после проверки кода (дополняет 20261204_switches.sql; идемпотентно).
-- Пауза робота закрывает и то, что уже ждёт в очереди: задания robot_runs в очереди — error, заявки uipath_queue (queued) —
-- cancelled, с пометкой «Робот временно недоступен». Задания, которые уже идут, останавливает сама функция робота.
create or replace function public.admin_switch_set(p_kind text, p_code text, p_off boolean)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := (select auth.uid()); v_title text; v_was boolean; v_id uuid; n_runs int := 0; n_q int := 0;
begin
  if me is null or not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_kind = 'robot' then
    select r.id, r.name, r.paused_at is not null into v_id, v_title, v_was from public.robots r where r.code = p_code;
    if v_title is null then raise exception 'Робот не найден'; end if;
    if v_was is distinct from p_off then
      update public.robots set paused_at = case when p_off then now() end, paused_by = case when p_off then me end where code = p_code;
    end if;
    if p_off then
      update public.robot_runs set status = 'error', finished_at = now(), note = 'Робот временно недоступен (пауза администратора ESEP)'
       where robot_id = v_id and status = 'queued';
      get diagnostics n_runs = row_count;
      update public.uipath_queue set status = 'cancelled', finished_at = now(), note = 'Робот временно недоступен (пауза администратора ESEP)'
       where robot_code = p_code and status = 'queued';
      get diagnostics n_q = row_count;
    end if;
  elsif p_kind = 'feature' then
    select f.title, f.off into v_title, v_was from public.app_features f where f.code = p_code;
    if v_title is null then raise exception 'Функция не найдена'; end if;
    if v_was is distinct from p_off then
      update public.app_features set off = p_off, updated_by = me, updated_at = now() where code = p_code;
    end if;
  else
    raise exception 'Неизвестный вид: %', p_kind;
  end if;
  if v_was is distinct from p_off then
    insert into public.app_switch_log (by, kind, code, title, off) values (me, p_kind, p_code, v_title, p_off);
  end if;
  return jsonb_build_object('ok', true, 'changed', v_was is distinct from p_off, 'runs_closed', n_runs, 'queue_closed', n_q);
end $function$;
revoke all on function public.admin_switch_set(text, text, boolean) from public, anon;
grant execute on function public.admin_switch_set(text, text, boolean) to authenticated;
