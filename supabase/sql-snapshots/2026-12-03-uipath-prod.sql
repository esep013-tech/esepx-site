-- НЕ ВЫПОЛНЯТЬ. Снимок функций боевой базы esep-cabinet на 03.12.2026 — только для чтения программистом.
-- Структура (боевая):
-- sync_requests: id uuid, robot_id uuid, company_ids uuid[], requested_by uuid, created_at timestamptz, taken_at timestamptz, job_id bigint, done_ids uuid[], finished_at timestamptz, note text, retry_of uuid
-- robot_runs: id, robot_id, company_ids uuid[], check_date date, source text, status text, requested_by, created_at, started_at, finished_at, note, resolved_at, resolved_by, beat, now_firms text, cont int, tries jsonb, lk uuid
-- robot_status: company_id, robot_id, key text, label text, at timestamptz
-- company_robots: company_id, robot_id, enabled, schedule text, created_at, status (enum), requested_by, activated_at, activated_by, is_trial, trial_until, settings jsonb   (поля gift — из ветки zakrytie-goda)
-- memberships: company_id, user_id, role (enum member_role), created_at, robot_ids uuid[]
-- companies: …, onec_url, archived_at, tax_regime, vat_payer, requisites jsonb, registry jsonb …
-- Telegram администратору: net.http_post на /functions/v1/tg-send, заголовок x-server-key = private.settings 'server_robot_key', тело {"admin_text": "..."} (см. sync_request_ask).
-- ВНИМАНИЕ: адрес https://tmmzufjavpczqgyxbgeh.supabase.co зашит в функциях — в новых брать из настроек (functions_url), как ты уже сделал.

CREATE OR REPLACE FUNCTION private.diag_schedule_kick(p_force boolean DEFAULT false)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; v_robot uuid; v_ids uuid[]; v_id uuid; v_key text;
begin
  if not p_force and not private.is_workday(v_today) then return 'выходной — не запускаю'; end if;
  select id into v_robot from public.robots where code = 'esf_diagnostics';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'робот не забрал запрос')
   where finished_at is null and taken_at is null and created_at < now() - interval '2 hours';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'закрыт по времени')
   where finished_at is null and taken_at is not null and taken_at < now() - interval '8 hours';
  if exists (select 1 from public.sync_requests where finished_at is null) then return 'синхронизация уже идёт — второй раз не запускаю'; end if;
  select array_agg(co.id order by co.name) into v_ids
    from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null and co.onec_url is not null
   where cr.robot_id = v_robot and cr.enabled and cr.status = 'active' and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now());
  if v_ids is null then return 'нет фирм с роботом'; end if;
  select v into v_key from private.settings where k = 'server_robot_key';
  insert into public.sync_requests(robot_id, company_ids, requested_by) values (v_robot, v_ids, null) returning id into v_id;
  perform net.http_post(url := 'https://tmmzufjavpczqgyxbgeh.supabase.co/functions/v1/orchestrator',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('action', 'diag_start', 'request_id', v_id), timeout_milliseconds := 60000);
  return 'запрошено фирм: ' || array_length(v_ids, 1);
end $function$;

CREATE OR REPLACE FUNCTION private.kn_plan_cycle(p_company uuid, p_force boolean DEFAULT false)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
-- 24.11.2026 (решения Жанны):
-- • «Мои документы» проверяются, пока отчёт не принят (без ограничения «срок + 7 дней»):
--   в день проверки — в первый проход, дальше каждый день в проход после 19:00 (до 23:30);
--   в дни без проверки — отдельная строка kn_cycle на сегодня (ls_only), только «Мои документы».
-- • ЛС: запрос в день проверки; если до 22:00 не обновился — запрос повторяется один раз (вместо правила 12 ч).
declare loc timestamp := now() at time zone 'Asia/Almaty';
  today date := loc::date;
  wk date := date_trunc('week', today)::date;
  days date[] := private.kn_cycle_days(p_company, today);
  cd date := private.kn_cycle_day(p_company, today);
  chk timestamp := case when loc::time >= time '19:00' then today + time '19:00' else today - 1 + time '19:00' end;
  c public.kn_cycle; rep jsonb; need_rep boolean; need_ls boolean; nxt date; side boolean := false;
begin
  if cd is null and p_force then cd := today; side := true; end if;
  select coalesce(jsonb_agg(jsonb_build_object('form', r.form_code, 'name', r.form_name, 'period_key', r.period_key,
           'period_text', private.kn_period_text(r.period_key), 'due', r.due, 'state', r.state,
           'conditional', r.state in ('maybe','none'))), '[]'::jsonb)
    into rep
  from private.firm_tax_rows2(p_company) r
  where r.state in ('open','maybe','overdue') or (r.state = 'none' and today <= r.due + 7);
  if cd is null then
    select min(d) into nxt from unnest(days) d where d > today;
    if jsonb_array_length(rep) > 0 and loc::time >= time '19:00' then
      insert into public.kn_cycle(company_id, week, ls_only, ls_done_at, kn_done_at) values (p_company, today, true, now(), now()) on conflict do nothing;
      select * into c from public.kn_cycle where company_id = p_company and week = today;
      if c.reports_done_at is null or (c.reports_done_at at time zone 'Asia/Almaty') < chk then
        return jsonb_build_object('week', wk, 'run_day', today, 'pay_day', false, 'done', false, 'ls_request', false, 'ls_process', false, 'kn', false,
                                  'reports', rep, 'note', 'только «Мои документы»: есть несданные отчёты', 'tries', c.tries, 'last_error', c.last_error);
      end if;
    end if;
    return jsonb_build_object('week', wk, 'run_day', nxt, 'pay_day', nxt is distinct from wk, 'done', true, 'ls_request', false, 'ls_process', false, 'kn', false, 'reports', '[]'::jsonb,
                              'note', 'на этой неделе проверка ' || coalesce(to_char(nxt, 'DD.MM'), '—'));
  end if;
  if p_force then update public.kn_cycle set kn_done_at = null, reports_done_at = null, tries = 0, last_error = null where company_id = p_company and week = cd; end if;
  insert into public.kn_cycle(company_id, week, ls_only, ls_done_at) values (p_company, cd, side, case when side then now() end) on conflict do nothing;
  select * into c from public.kn_cycle where company_id = p_company and week = cd;
  need_rep := jsonb_array_length(rep) > 0 and (c.reports_done_at is null or (cd < today or loc::time >= time '19:00') and (c.reports_done_at at time zone 'Asia/Almaty') < chk);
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

CREATE OR REPLACE FUNCTION private.run_watchdog()
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare r record;
begin
  for r in select x.id, x.cont, b.code from public.robot_runs x join public.robots b on b.id = x.robot_id
            where x.status = 'running' and b.executor = 'server' and coalesce(x.beat, x.started_at, x.created_at) < now() - interval '2 minutes' loop
    if r.code = 'counterparty_debts' and r.cont < 60 then perform private.run_resume_kick(r.id);
    else update public.robot_runs set status = 'error', finished_at = now(), now_firms = null,
           note = concat_ws('; ', nullif(note, ''), 'робот прервался: превышено время работы') where id = r.id;
    end if;
  end loop;
end $function$;

CREATE OR REPLACE FUNCTION public.ls_refresh_request()
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare me uuid := (select auth.uid()); today date := (now() at time zone 'Asia/Almaty')::date; f record; n int := 0; r jsonb;
begin
  if me is null or not public.can_run_uipath() then raise exception 'Запуск робота вам не разрешён'; end if;
  for f in select c.id from public.companies c join public.memberships m on m.company_id = c.id and m.user_id = me
           where c.archived_at is null and exists (select 1 from public.kn_cycle k where k.company_id = c.id) loop
    r := private.kn_plan_cycle(f.id, false);
    if not coalesce((r->>'done')::boolean, false) then continue; end if;
    if (r->>'run_day')::date = today then
      update public.kn_cycle set ls_requested_at = null, ls_done_at = null, tries = 0, last_error = null, updated_at = now()
        where company_id = f.id and week = (select max(week) from public.kn_cycle where company_id = f.id and not ls_only);
    else
      insert into public.kn_cycle(company_id, week, ls_only) values (f.id, today, true)
        on conflict (company_id, week) do update set ls_requested_at = null, ls_done_at = null, tries = 0, last_error = null, updated_at = now()
        where public.kn_cycle.ls_only;
    end if;
    n := n + 1;
  end loop;
  return jsonb_build_object('firms', n);
end $function$;

CREATE OR REPLACE FUNCTION public.server_robot_key_ok(p_key text)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ select exists (select 1 from private.settings where k = 'server_robot_key' and v = p_key) $function$;

CREATE OR REPLACE FUNCTION public.sync_request_ask(p_company uuid)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare me uuid := (select auth.uid()); nm text; who text; v_key text; recent timestamptz; msg text;
begin
  if me is null then raise exception 'Войдите в кабинет' using errcode = '42501'; end if;
  if not exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = me) and not coalesce((select public.am_i_admin()), false) then
    raise exception 'Нет доступа к этой фирме' using errcode = '42501'; end if;
  select max(created_at) into recent from public.feedback where kind = 'request' and company_id = p_company and status <> 'done' and body like 'Синхронизация с ИС ЭСФ%';
  if recent > now() - interval '1 hour' then return jsonb_build_object('ok', true, 'again', true); end if;
  select name into nm from public.companies where id = p_company;
  select coalesce(nullif(btrim(full_name), ''), email) into who from public.profiles where id = me;
  insert into public.feedback(kind, body, company_id, user_id) values ('request', 'Синхронизация с ИС ЭСФ: прошу синхронизировать фирму «' || nm || '» (диагностика поступлений и реализаций) и обновить отчёт.', p_company, me);
  msg := '🔄 Запрос на синхронизацию с ИС ЭСФ' || E'\nФирма: ' || nm || E'\nОт: ' || coalesce(who, '—') || E'\nЗапустить: Управление → Запуск и отчёты → «Синхронизация с ИС ЭСФ (для диагностики)».';
  select v into v_key from private.settings where k = 'server_robot_key';
  perform net.http_post(url := 'https://tmmzufjavpczqgyxbgeh.supabase.co/functions/v1/tg-send',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('admin_text', msg), timeout_milliseconds := 5000);
  return jsonb_build_object('ok', true);
end $function$;

CREATE OR REPLACE FUNCTION public.sync_request_create(p_companies uuid[])
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare v_robot uuid; v_ok uuid[] := '{}'; v_skip jsonb := '[]'; c record; v_why text; v_id uuid; v_busy record;
begin
  if not public.can_run_uipath() then raise exception 'Запуск синхронизации с ИС ЭСФ вам не разрешён — обратитесь к администратору ESEP'; end if;
  select id into v_robot from public.robots where code = 'esf_diagnostics';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'робот не забрал запрос')
   where finished_at is null and taken_at is null and created_at < now() - interval '2 hours';
  update public.sync_requests set finished_at = now(), note = coalesce(note, 'закрыт по времени')
   where finished_at is null and taken_at is not null and taken_at < now() - interval '8 hours';
  select s.id, s.created_at, s.taken_at into v_busy from public.sync_requests s where s.finished_at is null order by s.created_at desc limit 1;
  if found then raise exception 'Синхронизация уже запущена в % — дождитесь, пока робот закончит', to_char(v_busy.created_at at time zone 'Asia/Qyzylorda', 'HH24:MI'); end if;
  for c in select co.id, co.name, co.archived_at, co.onec_url, cr.enabled, cr.status
             from public.companies co left join public.company_robots cr on cr.company_id = co.id and cr.robot_id = v_robot
            where co.id = any(coalesce(p_companies, '{}')) order by co.name loop
    v_why := case
      when not private.has_role(c.id, array['owner','chief_accountant','service','operator_1c']::public.member_role[]) then 'нет права запускать'
      when c.archived_at is not null then 'фирма в архиве'
      when c.enabled is not true then 'робот не подключён'
      when c.status <> 'active' then 'робот ещё настраивается'
      when c.onec_url is null then 'не указан адрес 1С'
      else null end;
    if v_why is null then v_ok := v_ok || c.id; else v_skip := v_skip || jsonb_build_object('name', c.name, 'why', v_why); end if;
  end loop;
  if array_length(v_ok, 1) is not null then
    insert into public.sync_requests(robot_id, company_ids, requested_by) values (v_robot, v_ok, auth.uid()) returning id into v_id;
  end if;
  return jsonb_build_object('id', v_id, 'queued', coalesce(array_length(v_ok, 1), 0), 'skipped', v_skip);
end $function$;

CREATE OR REPLACE FUNCTION public.sync_take(p_robot_code text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare v_robot uuid; s record; v_firms jsonb;
begin
  select id into v_robot from public.robots where code = p_robot_code;
  delete from public.robot_stops where robot_id = v_robot;
  select * into s from public.sync_requests r
   where r.robot_id = v_robot and r.finished_at is null and r.taken_at is null and r.created_at > now() - interval '2 hours'
   order by r.created_at limit 1 for update skip locked;
  if not found then return jsonb_build_object('ok', true, 'request_id', null, 'firms', '[]'::jsonb); end if;
  update public.sync_requests set taken_at = now() where id = s.id;
  select coalesce(jsonb_agg(jsonb_build_object('bin', co.bin, 'onec_url', co.onec_url, 'name', co.name) order by co.name), '[]'::jsonb)
    into v_firms from public.companies co where co.id = any(s.company_ids);
  return jsonb_build_object('ok', true, 'request_id', s.id, 'firms', v_firms);
end $function$;
