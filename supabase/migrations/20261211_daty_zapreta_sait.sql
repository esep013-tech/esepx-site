-- Даты запрета изменения 1С переключает сайт (решение Жанны 11.12.2026 10:01, карточка docs/tasks/2026-12-11-daty-zapreta-sait.md).
-- Робот «Диагностика поступлений и реализаций» просит robot-api: daty_off (запомнить исходные и выключить) / daty_restore (вернуть).
-- Здесь — память об исходных значениях по базе 1С. Возврат: робот сам в конце фирмы (daty_restore); сразу, как сервер узнал об ошибке
-- по фирме (robot-api error от «Диагностики») или об остановке («Остановить» с прерыванием, задание ушло в Stopped/Faulted — orchestrator);
-- страховка — сторож daty-watch раз в 2 минуты: база выключена, а идущего запуска «Диагностики» по ней нет (onec-enroll, действие daty_watch).
-- Возврат не удался (error) — повтор не чаще раза в 10 минут, первая ошибка случая — в «Управление → Ошибки».
-- Таблица и функции — только для сервера (service_role); в кабинет и ИИ ничего из этого не уходит.

create table if not exists private.daty_zapreta (
  base text primary key,                       -- адрес базы 1С, как private.onec_base
  use_was boolean,                             -- исходное «Использовать даты запрета изменения»
  full_was boolean,                            -- исходное «Применять дату запрета для полных прав»
  status text not null default 'off' check (status in ('off', 'restored', 'error')),
  run text,                                    -- кто выключил: запуск робота (его отметка) или 'check:<id администратора>'
  off_at timestamptz,                          -- когда выключили
  restored_at timestamptz,                     -- когда вернули
  touched_at timestamptz not null default now(),
  error text,                                  -- последняя ошибка возврата (без паролей)
  err_run uuid                                 -- запись в «Управление → Ошибки» об этой ошибке (одна на случай)
);
revoke all on table private.daty_zapreta from public, anon, authenticated;

-- состояние базы (null — записи нет)
create or replace function public.daty_get(p_base text)
 returns jsonb language sql stable security definer set search_path = '' as $function$
  select to_jsonb(d) from private.daty_zapreta d where d.base = p_base
$function$;

-- начать: записать исходные значения, если базу ещё никто не выключал (или прошлый раз вернули). Уже есть off / error —
-- исходные НЕ перезаписываются (в базе сейчас «выключено» самим сайтом). Возвращает запись с исходными, которые действуют.
create or replace function public.daty_begin(p_base text, p_use boolean, p_full boolean, p_run text)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare r jsonb;
begin
  insert into private.daty_zapreta as d (base, use_was, full_was, status, run, off_at, restored_at, touched_at, error, err_run)
  values (p_base, p_use, p_full, 'off', left(p_run, 100), now(), null, now(), null, null)
  on conflict (base) do update set use_was = excluded.use_was, full_was = excluded.full_was, status = 'off', run = excluded.run,
    off_at = now(), restored_at = null, touched_at = now(), error = null, err_run = null
   where d.status = 'restored';
  update private.daty_zapreta set touched_at = now(), run = coalesce(nullif(left(p_run, 100), ''), run) where base = p_base and status <> 'restored';
  select to_jsonb(d) into r from private.daty_zapreta d where d.base = p_base;
  return r;
end $function$;

-- итог возврата: ok — restored; иначе error с текстом. first = ошибка новая (в «Ошибки» ещё не писали).
create or replace function public.daty_done(p_base text, p_ok boolean, p_error text)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare d private.daty_zapreta;
begin
  select * into d from private.daty_zapreta where base = p_base for update;
  if not found then return jsonb_build_object('ok', false, 'first', false); end if;
  if p_ok then
    update private.daty_zapreta set status = 'restored', restored_at = now(), touched_at = now(), error = null, err_run = null where base = p_base;
    return jsonb_build_object('ok', true, 'first', false, 'was_error', d.status = 'error');
  end if;
  update private.daty_zapreta set status = 'error', touched_at = now(), error = left(p_error, 500) where base = p_base;
  return jsonb_build_object('ok', true, 'first', d.err_run is null);
end $function$;

-- ошибка в «Управление → Ошибки» (robot_runs, робот «Диагностика поступлений и реализаций»), фирмы — все действующие с этой базой
create or replace function public.daty_error_log(p_base text, p_text text)
 returns uuid language plpgsql security definer set search_path = '' as $function$
declare v_robot uuid; v_ids uuid[]; v_names text; v_id uuid;
begin
  select id into v_robot from public.robots where code = 'esf_diagnostics';
  if v_robot is null then return null; end if;
  select coalesce(array_agg(c.id), '{}'), string_agg(c.name, ', ' order by c.name) into v_ids, v_names
    from public.companies c where c.archived_at is null and c.onec_url is not null and private.onec_base(c.onec_url) = p_base;
  insert into public.robot_runs (robot_id, company_ids, check_date, source, requested_by, status, started_at, finished_at, note)
  values (v_robot, v_ids, (now() + interval '5 hours')::date, 'schedule', null, 'error', now(), now(),
    left(coalesce(v_names || ': ', '') || p_text, 2000))
  returning id into v_id;
  update private.daty_zapreta set err_run = v_id where base = p_base;
  return v_id;
end $function$;

-- последний запуск робота, который просил даты запрета (для сторожа: «идёт ли ещё этот запуск»)
create or replace function public.daty_seen(p_run text)
 returns void language sql security definer set search_path = '' as $function$
  insert into private.settings (k, v) values ('daty_run', jsonb_build_object('run', left(coalesce(p_run, ''), 100), 'at', now())::text)
  on conflict (k) do update set v = excluded.v
$function$;

-- открытые базы (выключены сайтом или возврат не удался) и последний запуск робота.
-- daty_due — сторожу: выключена не меньше 2 минут (UiPath не сразу показывает новое задание); daty_open — при ошибке и остановке: все сразу.
-- Возврат не удался (error) — снова не раньше чем через 10 минут.
create or replace function public.daty_open()
 returns jsonb language sql stable security definer set search_path = '' as $function$
  select jsonb_build_object(
    'last', (select v::jsonb from private.settings where k = 'daty_run'),
    'items', coalesce((select jsonb_agg(jsonb_build_object('base', d.base, 'run', d.run, 'status', d.status, 'off_at', d.off_at) order by d.off_at)
      from private.daty_zapreta d where d.status = 'off' or (d.status = 'error' and d.touched_at < now() - interval '10 minutes')), '[]'::jsonb))
$function$;
create or replace function public.daty_due()
 returns jsonb language sql stable security definer set search_path = '' as $function$
  select jsonb_build_object(
    'last', (select v::jsonb from private.settings where k = 'daty_run'),
    'items', coalesce((select jsonb_agg(jsonb_build_object('base', d.base, 'run', d.run, 'status', d.status, 'off_at', d.off_at) order by d.off_at)
      from private.daty_zapreta d where (d.status = 'off' and d.off_at <= now() - interval '2 minutes')
         or (d.status = 'error' and d.touched_at < now() - interval '10 minutes')), '[]'::jsonb))
$function$;

revoke all on function public.daty_get(text) from public, anon, authenticated;
revoke all on function public.daty_begin(text, boolean, boolean, text) from public, anon, authenticated;
revoke all on function public.daty_done(text, boolean, text) from public, anon, authenticated;
revoke all on function public.daty_error_log(text, text) from public, anon, authenticated;
revoke all on function public.daty_seen(text) from public, anon, authenticated;
revoke all on function public.daty_due() from public, anon, authenticated;
revoke all on function public.daty_open() from public, anon, authenticated;
grant execute on function public.daty_get(text) to service_role;
grant execute on function public.daty_begin(text, boolean, boolean, text) to service_role;
grant execute on function public.daty_done(text, boolean, text) to service_role;
grant execute on function public.daty_error_log(text, text) to service_role;
grant execute on function public.daty_seen(text) to service_role;
grant execute on function public.daty_due() to service_role;
grant execute on function public.daty_open() to service_role;

-- сторож (страховка): есть что возвращать — зовём onec-enroll (daty_watch) с ключом сервера; нечего — запрос не уходит
create or replace function private.daty_watch_kick()
 returns bigint language plpgsql security definer set search_path = '' as $function$
declare v_key text; v_url text;
begin
  if not exists (select 1 from private.daty_zapreta where (status = 'off' and off_at <= now() - interval '2 minutes')
                   or (status = 'error' and touched_at < now() - interval '10 minutes')) then return null; end if;
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return null; end if;
  return net.http_post(url := v_url || '/onec-enroll',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := '{"action":"daty_watch"}'::jsonb, timeout_milliseconds := 120000);
end $function$;
revoke all on function private.daty_watch_kick() from public, anon, authenticated;

do $$ declare v_id bigint; begin
  select jobid into v_id from cron.job where jobname = 'daty-watch';
  if v_id is null then
    perform cron.schedule('daty-watch', '*/2 * * * *', 'select private.daty_watch_kick()');
  else
    perform cron.alter_job(v_id, schedule := '*/2 * * * *');
  end if;
end $$;

-- проверка:
--   select * from private.daty_zapreta;                         -- базы, исходные значения, статус
--   select public.daty_due();                                    -- что проверит сторож
--   select jobname, schedule from cron.job where jobname = 'daty-watch';
