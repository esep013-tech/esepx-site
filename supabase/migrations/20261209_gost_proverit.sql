-- 09.12.2026: «Управление» → «Доступ к 1С» — новые ключи ЭЦП ждут проверки, «Проверить» / «Проверить все» без ожидания расписания
-- (карточка docs/tasks/2026-12-09-gost-proverit-iz-upravleniya.md; Жанна 08.12.2026 22:31 и ответы 22:39).
-- Кнопка ставит заявку процессу «Проверка ключа ЭЦП» в ту же очередь робота на компьютере ESEP (uipath_queue → orchestrator queue_kick → Orchestrator),
-- что и «↻ Обновить сейчас»: пауза, «компьютер занят», сторож, «Очередь робота» в «Запусках», заглушка теста UIPATH_FAKE — общие.
--   gost_check с фирмой — только эта фирма (аргумент процесса in_БИН → vault-gost.ps1 -List -Bin); без фирмы («Проверить все») — in_БИН = ''.
--   Заявки gost_check — только администратор ESEP; пользователям фирмы не показываются (uipath_queue_state, RLS).
-- Повторяемо: drop constraint if exists + add, create or replace без смены сигнатур, те же права. Тела — из последних версий
-- (20261208_stat_tolko_rekvizity.sql, 20261206_kn_pervym.sql, 20261209_gost_check.sql, 20261205_queue_close_run.sql, базы esep-test); изменённые места помечены «gost_check».
-- public.admin_badge не трогаем (боевое тело не сверено): число ключей на проверке кабинет берёт из admin_inbox_status.

-- ---------- таблица: новый код робота, заявка «все» без фирмы ----------
-- ошибка здесь не должна останавливать весь файл на сервере (одна транзакция): только notice
do $$ begin
  alter table public.uipath_queue drop constraint if exists uipath_queue_robot_chk;
  alter table public.uipath_queue add constraint uipath_queue_robot_chk check (robot_code in ('kn_monitoring', 'statistics', 'esf_diagnostics', 'gost_check'));
exception when others then raise notice 'uipath_queue_robot_chk не пересоздан: %', sqlerrm;
end $$;
do $$ begin
  alter table public.uipath_queue drop constraint if exists uipath_queue_firm_chk;
  alter table public.uipath_queue add constraint uipath_queue_firm_chk check (company_id is not null or kind = 'schedule' or robot_code = 'gost_check');
exception when others then raise notice 'uipath_queue_firm_chk не пересоздан: %', sqlerrm;
end $$;

-- пользователи фирмы заявки gost_check не видят (это админское); администратор — все
drop policy if exists uipath_queue_read on public.uipath_queue;
create policy uipath_queue_read on public.uipath_queue for select to authenticated using (
  (uipath_queue.robot_code <> 'gost_check'
   and exists (select 1 from public.memberships m where m.company_id = uipath_queue.company_id and m.user_id = (select auth.uid())))
  or coalesce((select public.am_i_admin()), false));

-- ---------- порядок очереди: gost_check сразу после плановых (проверка короткая, клиент ждёт); take и pos — одинаково ----------
create or replace function private.uipath_queue_pos(p_id uuid)
 returns int language sql stable security definer set search_path to '' as $$
  select n::int from (
    select q.id, row_number() over (order by (q.kind = 'schedule') desc, (q.robot_code = 'gost_check') desc,
                                     private.uipath_queue_ord(q.company_id, q.robot_code, q.kind::text, q.created_at),
                                     (q.robot_code = 'kn_monitoring') desc, q.created_at) n
      from public.uipath_queue q where q.status = 'queued') s where s.id = p_id
$$;
revoke all on function private.uipath_queue_pos(uuid) from public, anon, authenticated;

create or replace function public.uipath_queue_take(p_fake boolean default false)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare r public.uipath_queue;
begin
  -- та же блокировка, что в uipath_ask: два queue_kick одновременно не возьмут две заявки
  perform pg_advisory_xact_lock(hashtext('public.uipath_queue'));
  if exists (select 1 from public.uipath_queue where status = 'started') then return null; end if;
  select * into r from public.uipath_queue q
   where q.status = 'queued' and (q.not_before is null or q.not_before <= now())
   order by (q.kind = 'schedule') desc, (q.robot_code = 'gost_check') desc,
            private.uipath_queue_ord(q.company_id, q.robot_code, q.kind::text, q.created_at),
            (q.robot_code = 'kn_monitoring') desc, q.created_at
   limit 1 for update skip locked;
  if not found then return null; end if;
  update public.uipath_queue set status = 'started', started_at = now(), tries = tries + 1, fake = p_fake, job_id = null, note = null
   where id = r.id;
  return jsonb_build_object('id', r.id, 'company_id', r.company_id, 'robot', r.robot_code, 'requested_by', r.requested_by, 'kind', r.kind);
end $function$;
revoke all on function public.uipath_queue_take(boolean) from public, anon, authenticated;
grant execute on function public.uipath_queue_take(boolean) to service_role;

-- ---------- кнопки «Проверить» (p_company) / «Проверить все» (null) — только администратор ESEP ----------
create or replace function public.admin_gost_check_now(p_company uuid default null)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); v_list jsonb; v_it jsonb; r record; n int; mx int; nid uuid; busy boolean;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  v_list := public.gost_check_list();
  if jsonb_array_length(v_list) = 0 then
    return jsonb_build_object('ok', false, 'error', 'Ключей ЭЦП на проверке нет — проверять нечего');
  end if;
  if p_company is not null then
    select e.x into v_it from jsonb_array_elements(v_list) as e(x) where e.x->>'company_id' = p_company::text limit 1;
    if v_it is null then return jsonb_build_object('ok', false, 'error', 'Ключ этой фирмы уже не ждёт проверки'); end if;
    if length(regexp_replace(coalesce(v_it->>'bin', ''), '\D', '', 'g')) <> 12 then
      return jsonb_build_object('ok', false, 'error', 'У фирмы не указан БИН/ИИН — компьютер ESEP не найдёт её ключ');
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtext('public.uipath_queue'));
  -- уже ждёт (или идёт) «все» — вторую не ставим; одиночную при идущей «все» ставим: новый ключ мог прийти после её начала
  select q.id, q.status into r from public.uipath_queue q
   where q.robot_code = 'gost_check' and q.company_id is null and q.status in ('queued', 'started')
     and (p_company is null or q.status = 'queued') limit 1;
  if not found and p_company is not null then
    select q.id, q.status into r from public.uipath_queue q
     where q.robot_code = 'gost_check' and q.company_id = p_company and q.status in ('queued', 'started') limit 1;
  end if;
  if r.id is not null then
    return jsonb_build_object('ok', true, 'again', true, 'id', r.id, 'status', r.status, 'position', private.uipath_queue_pos(r.id));
  end if;
  mx := coalesce(nullif(private.uipath_setting('uipath_queue_max'), '')::int, 30);
  select count(*) into n from public.uipath_queue q where q.status in ('queued', 'started');
  if n >= mx then return jsonb_build_object('ok', false, 'error', 'Очередь робота заполнена — попробуйте позже'); end if;

  insert into public.uipath_queue(company_id, robot_code, kind, requested_by) values (p_company, 'gost_check', 'manual', me) returning id into nid;
  busy := exists (select 1 from public.uipath_queue q where q.status = 'started')
       or coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true';
  return jsonb_build_object('ok', true, 'id', nid, 'status', 'queued', 'position', private.uipath_queue_pos(nid), 'busy', busy);
end $function$;
revoke all on function public.admin_gost_check_now(uuid) from public, anon;
grant execute on function public.admin_gost_check_now(uuid) to authenticated;

-- ---------- подготовка заявки: gost_check — аргумент процесса in_БИН (12 цифр фирмы или '' — все); остальное — как в 20261208_stat_tolko_rekvizity.sql ----------
create or replace function public.uipath_queue_prepare(p_id uuid)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare q public.uipath_queue; rid uuid; ref uuid; args jsonb := '{}'::jsonb; v_bin text;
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
  elsif q.robot_code = 'gost_check' then
    -- gost_check: БИН — из базы, только 12 цифр (в PowerShell подставляется как есть); у фирмы нет БИН — не запускаем «все» вместо неё
    if q.company_id is not null then
      select regexp_replace(coalesce(c.bin, ''), '\D', '', 'g') into v_bin from public.companies c where c.id = q.company_id;
      if length(coalesce(v_bin, '')) <> 12 then raise exception 'у фирмы не указан БИН/ИИН'; end if;
    end if;
    args := jsonb_build_object('in_БИН', coalesce(v_bin, ''));
  end if;
  update public.uipath_queue set ref_id = ref where id = p_id;
  return jsonb_build_object('robot', q.robot_code, 'mode', q.mode, 'ref_id', ref, 'args', args);
end $function$;
revoke all on function public.uipath_queue_prepare(uuid) from public, anon, authenticated;
grant execute on function public.uipath_queue_prepare(uuid) to service_role;

-- ---------- заглушка теста: gost_check — только закрыть заявку (ключи, robot_status, gost_checked не трогаем) ----------
create or replace function public.uipath_queue_fake_done(p_id uuid)
 returns void language plpgsql security definer set search_path to '' as $function$
declare q public.uipath_queue; rid uuid;
begin
  select * into q from public.uipath_queue where id = p_id and status = 'started' and fake;
  if not found then return; end if;
  if q.robot_code = 'gost_check' then
    update public.uipath_queue set status = 'done', finished_at = now(), note = 'проверка ключа ЭЦП (тест): ключи не трогали' where id = p_id;
    return;
  end if;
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

-- ---------- кнопки в фирме: gost_check не отдаём (админское) ----------
create or replace function public.uipath_queue_state(p_company uuid default null)
 returns jsonb language sql stable security definer set search_path to '' as $function$
  with my as (
    select m.company_id from public.memberships m where m.user_id = (select auth.uid())
      and (p_company is null or m.company_id = p_company)
  ), last as (
    select distinct on (q.company_id, q.robot_code) q.*
      from public.uipath_queue q join my on my.company_id = q.company_id
     where (q.status <> 'cancelled' or q.created_at > now() - interval '1 day') and q.robot_code <> 'gost_check'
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

-- ---------- «Управление» → «Запуски» → «Очередь робота»: gost_check — «Проверка ключа ЭЦП», без фирмы — «все фирмы» ----------
create or replace function public.uipath_queue_admin()
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  if not coalesce((select public.am_i_admin()), false) then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'pause', coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true',
    'max', coalesce(nullif(private.uipath_setting('uipath_queue_max'), '')::int, 30),
    'items', (select coalesce(jsonb_agg(x order by x.ord, x.created_at desc), '[]'::jsonb) from (
      select q.id, q.company_id,
             coalesce(co.name, case when q.robot_code = 'gost_check' then 'Все фирмы с ключом ЭЦП на проверке' else 'Все фирмы с роботом' end) as firm, q.robot_code as robot,
             coalesce(rb.name, case when q.robot_code = 'gost_check' then 'Проверка ключа ЭЦП' end, q.robot_code)
               || case when q.mode = 'requisites' then ' — только реквизиты (сверка с госпорталами)' else '' end as robot_name, q.kind, q.status,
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

-- ---------- состояние почтового ящика ЭЦП и ключей на проверке (тело — из 20261209_gost_check.sql) ----------
-- + у ключа: uploaded_at (когда клиент загрузил), queue — заявка gost_check фирмы (открытая или последняя за сутки);
-- + gost_all_queue — заявка «все», pause / busy очереди робота
create or replace function private.gost_queue_row(p_company uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', q.id, 'status', q.status, 'created_at', q.created_at, 'started_at', q.started_at, 'finished_at', q.finished_at,
           'not_before', q.not_before, 'note', q.note, 'fake', q.fake,
           'position', case when q.status = 'queued' then private.uipath_queue_pos(q.id) end)
    from public.uipath_queue q
   where q.robot_code = 'gost_check' and q.company_id is not distinct from p_company
     and (q.status in ('queued', 'started') or q.created_at > now() - interval '1 day')
   order by (q.status in ('queued', 'started')) desc, q.created_at desc limit 1
$$;
revoke all on function private.gost_queue_row(uuid) from public, anon, authenticated;

create or replace function public.admin_inbox_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'wait', (select count(*) from private.secret_inbox where status in ('wait','taken')),
    'old', (select count(*) from private.secret_inbox where status in ('wait','taken') and created_at < now() - interval '6 hours'),
    'oldest', (select min(created_at) from private.secret_inbox where status in ('wait','taken')),
    'last_take', (select max(taken_at) from private.secret_inbox),
    'temp_error', (select error_text from private.secret_inbox where status in ('wait','taken') and error_code is not null order by created_at desc limit 1),
    'kids', coalesce((select v from private.settings where k = 'inbox_kids'), ''),
    'inbox_keys', (select count(*) from public.robot_keys where scope = 'inbox' and revoked_at is null),
    'gost', coalesce((select jsonb_agg(jsonb_build_object('company_id', s.company_id, 'name', c.name, 'file', s.file->>'name', 'at', s.accepted_at,
                'uploaded_at', s.uploaded_at,
                'mode', case when s.status = 'check' then 'pending' else 'active' end, 'tries', s.check_tries, 'check_at', s.check_at, 'check_error', s.check_error,
                'queue', private.gost_queue_row(s.company_id))
              order by coalesce(s.uploaded_at, s.accepted_at))
              from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
              where s.kind = 'ecp' and (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'))), '[]'::jsonb),
    'gost_all_queue', private.gost_queue_row(null),
    'queue_pause', coalesce(private.uipath_setting('uipath_queue_pause'), '') = 'true',
    'queue_busy', exists (select 1 from public.uipath_queue q where q.status = 'started'));
end $$;
revoke all on function public.admin_inbox_status() from public, anon;
grant execute on function public.admin_inbox_status() to authenticated;

-- ---------- сторож очереди: в Telegram — «Проверка ключа ЭЦП», а не gost_check (тело — из 20261205_queue_close_run.sql, изменено только имя робота) ----------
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
                  || coalesce((select name from public.robots where code = r.robot_code), case when r.robot_code = 'gost_check' then 'Проверка ключа ЭЦП' end, r.robot_code)
                  || case when r.job_id is null then ': не принял запуск за 2 часа' else ': не закончил за 8 часов' end;
  end loop;
  -- заглушка теста, которую никто не закрыл (функция не вызывалась) — снять
  update public.uipath_queue set status = 'error', finished_at = now(), note = 'заглушка теста не закрыла заявку'
   where status = 'started' and fake and started_at < now() - interval '2 hours';
  for r in update public.uipath_queue q set status = 'cancelled', finished_at = now(), note = 'робот на компьютере ESEP был недоступен 6 часов — заявка снята, нажмите «Обновить сейчас» ещё раз'
            where q.status = 'queued' and q.created_at < now() - interval '6 hours' returning q.id, q.company_id, q.robot_code loop
    perform private.uipath_queue_run_close(r.id, 'cancelled', 'не начат за 6 часов');
    v_txt := v_txt || E'\n• ' || coalesce((select name from public.companies where id = r.company_id), 'все фирмы') || ' — '
                  || coalesce((select name from public.robots where code = r.robot_code), case when r.robot_code = 'gost_check' then 'Проверка ключа ЭЦП' end, r.robot_code) || ': не начат за 6 часов, снят';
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

notify pgrst, 'reload schema';
