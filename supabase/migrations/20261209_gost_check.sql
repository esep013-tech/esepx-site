-- Автопроверка ГОСТ-ключа ЭЦП компьютером ESEP (карточка docs/tasks/2026-12-08-gost-avtoproverka.md, решения Жанны 08.12.2026).
-- Компьютер ESEP (служебная страница + NCALayer, UiPath «Проверка ключа ЭЦП», ops/esep-pc/vault-gost.ps1) сам проверяет ГОСТ-ключ:
-- пароль подходит, владелец = эта фирма, срок не истёк. Верно — переключает сам (хранилище, срок в кабинет, задачи закрыты);
-- не верно — у клиента «⚠ Не принят: … — загрузите заново». Задачу администратору ESEP — только если робот не справился
-- (3 временные неудачи подряд или не проверил за 24 ч), ручная кнопка «Ключ проверен и переключён» остаётся.
-- Режимы: pending — у фирмы был ключ, новый ГОСТ ждёт (firm_secrets.status = 'check');
--         active  — ключа не было, ГОСТ сразу действующий, срок и пароль проверяются (status = 'ok', file.need_check = 'true').

alter table public.firm_secrets add column if not exists check_tries int not null default 0;
alter table public.firm_secrets add column if not exists check_at timestamptz;
alter table public.firm_secrets add column if not exists check_error text;

-- ошибка здесь не должна останавливать весь файл на сервере (sync.sh — одна транзакция): только notice
do $$ begin
  alter table public.secret_log drop constraint if exists secret_log_action_check;
  alter table public.secret_log add constraint secret_log_action_check check (action in ('upload','accepted','error','replaced','expired_wait','check_try'));
exception when others then raise notice 'secret_log_action_check не пересоздан: %', sqlerrm;
end $$;

-- ---------- задача администраторам «Проверить ГОСТ-ключ … и переключить» (одна на фирму и загрузку) ----------
create or replace function private.ecp_gost_task(p_company uuid, p_reason text)
returns int language plpgsql security definer set search_path = '' as $$
declare c record; s public.firm_secrets; a record; tid uuid; n int := 0;
begin
  select id, name into c from public.companies where id = p_company;
  select * into s from public.firm_secrets where company_id = p_company and kind = 'ecp';
  if c.id is null or s.company_id is null then return 0; end if;
  for a in select user_id from public.platform_admins loop
    tid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
    values ('Проверить ГОСТ-ключ фирмы ' || c.name || ' и переключить',
            'Клиент загрузил ключ ЭЦП ГОСТ (' || coalesce(nullif(s.file->>'name', ''), 'файл ключа') || '). Компьютер ESEP не смог его проверить: '
              || coalesce(nullif(p_reason, ''), 'причина не указана') || '. '
              || case when s.status = 'check' then 'Роботы пока работают со старым ключом. Проверить вход новым ключом, в записи фирмы в хранилище перенести «Пароль ГОСТ-ключа (не проверен)» в пароль и «Путь к ГОСТ-ключу (не проверен)» в «Путь к ЭЦП» (файл — из папки «не проверен» в папку фирмы, старый — в архив; ops/esep-pc/README.md, шаг 7), '
                     else 'Ключ уже действующий — проверить вход им и срок, ' end
              || 'потом [«Управление» → «Ошибки»](#admin/errors) → «Ключ проверен и переключён». Фирма: [«Настройки фирмы»](#f-' || c.id || '/team).',
            a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false,
            'ecp:gost:' || c.id || ':' || to_char(coalesce(s.uploaded_at, s.accepted_at, now()), 'YYYYMMDDHH24MISS') || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into tid;
    if tid is not null then insert into public.user_task_firms(task_id, company_id) values (tid, c.id); n := n + 1; end if;
  end loop;
  return n;
end $$;
revoke all on function private.ecp_gost_task(uuid, text) from public, anon, authenticated;

-- ---------- общее тело «ключ проверен — переключить» (администратор кнопкой или компьютер ESEP) ----------
-- p_file — только несекретное: valid_from, valid_to, owner_iin, owner_bin, owner_name, org, alg, issuer, serial
create or replace function private.ecp_gost_apply(p_company uuid, p_file jsonb, p_user uuid, p_note text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.firm_secrets; v_file jsonb := '{}'::jsonb; k text; v_to date; v_rep boolean;
begin
  select * into s from public.firm_secrets where company_id = p_company and kind = 'ecp' for update;
  if s.company_id is null then raise exception 'У фирмы нет ключа ЭЦП'; end if;
  if p_file is not null and jsonb_typeof(p_file) = 'object' then
    foreach k in array array['valid_from','valid_to','owner_iin','owner_bin','owner_name','org','alg','issuer','serial'] loop
      if p_file ? k and jsonb_typeof(p_file->k) = 'string' and btrim(p_file->>k) <> '' then v_file := v_file || jsonb_build_object(k, left(btrim(p_file->>k), 200)); end if;
    end loop;
  end if;
  if v_file ? 'valid_to' and (v_file->>'valid_to') !~ '^\d{4}-\d{2}-\d{2}$' then v_file := v_file - 'valid_to'; end if;
  if v_file ? 'valid_from' and (v_file->>'valid_from') !~ '^\d{4}-\d{2}-\d{2}$' then v_file := v_file - 'valid_from'; end if;
  v_rep := s.status = 'check' and s.prev is not null;
  update public.firm_secrets set status = 'ok', error_text = null, accepted_at = case when status = 'check' then now() else accepted_at end,
    replaced_at = case when v_rep then now() else replaced_at end, prev = null,
    file = (coalesce(file, '{}'::jsonb) - 'need_check') || v_file || jsonb_build_object('checked', 'true'),
    check_tries = 0, check_at = now(), check_error = null
  where company_id = p_company and kind = 'ecp';
  if v_file ? 'valid_to' then
    v_to := (v_file->>'valid_to')::date;
    update public.companies set eds_valid_until = v_to, eds_checked_at = now() where id = p_company;
  end if;
  insert into public.secret_log(company_id, kind, action, user_id, note) values (p_company, 'ecp', case when v_rep then 'replaced' else 'accepted' end, p_user, p_note);
  update public.user_tasks set status = 'done', done_at = now() where auto_key like 'ecp:gost:' || p_company || ':%' and status <> 'done';
  return jsonb_build_object('ok', true, 'replaced', v_rep, 'valid_to', v_to);
end $$;
revoke all on function private.ecp_gost_apply(uuid, jsonb, uuid, text) from public, anon, authenticated;

-- администратор проверил ГОСТ-ключ сам (запасной путь): у клиента «Принят», срок (если указан) — в профиль фирмы, задачи закрыты
create or replace function public.admin_ecp_gost_done(p_company uuid, p_valid_to date)
returns void language plpgsql security definer set search_path = '' as $$
declare s public.firm_secrets;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select * into s from public.firm_secrets where company_id = p_company and kind = 'ecp';
  if not (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true')) then raise exception 'У фирмы нет ключа, который ждёт проверки'; end if;
  perform private.ecp_gost_apply(p_company, case when p_valid_to is null then '{}'::jsonb else jsonb_build_object('valid_to', to_char(p_valid_to, 'YYYY-MM-DD')) end,
    auth.uid(), 'ГОСТ-ключ проверен администратором и переключён');
end $$;
revoke all on function public.admin_ecp_gost_done(uuid, date) from public, anon;
grant execute on function public.admin_ecp_gost_done(uuid, date) to authenticated;

-- ---------- компьютер ESEP: кого проверять ----------
create or replace function public.gost_check_list()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', s.company_id, 'bin', c.bin, 'name', c.name, 'short_no', c.short_no,
      'file_name', s.file->>'name', 'mode', case when s.status = 'check' then 'pending' else 'active' end,
      'uploaded_at', s.uploaded_at, 'tries', s.check_tries, 'check_at', s.check_at) order by s.uploaded_at), '[]'::jsonb)
  from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
  where s.kind = 'ecp' and (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'));
$$;
revoke all on function public.gost_check_list() from public, anon, authenticated;
grant execute on function public.gost_check_list() to service_role;

-- код итога проверки — по-русски (для задачи администратору; как gostCodeRu в robot-api/gost.ts)
create or replace function private.gost_code_ru(p_code text)
returns text language sql immutable set search_path = '' as $$
  select case p_code
    when 'bad_password' then 'пароль не подходит к ключу' when 'wrong_owner' then 'ключ выписан не на эту фирму'
    when 'expired' then 'срок ключа закончился' when 'revoked' then 'ключ отозван' when 'bad_file' then 'файл не читается как ключ ЭЦП'
    when 'not_yet' then 'ключ ещё не начал действовать' when 'ncalayer' then 'NCALayer не ответил' when 'canceled' then 'окно NCALayer закрыто без подписи'
    when 'bad_answer' then 'непонятный ответ NCALayer' when 'robot_error' then 'ошибка робота' when 'vault_error' then 'ошибка хранилища ESEP'
    when 'vault_nothing' then 'в хранилище нет непроверенного ключа' when 'portal_down' then 'портал не отвечает' when 'temp' then 'временная ошибка'
    else coalesce(p_code, '') end;
$$;
revoke all on function private.gost_code_ru(text) from public, anon, authenticated;

-- ---------- компьютер ESEP: итог проверки ----------
-- p_ok = true — ключ открылся паролем, владелец = фирма, срок действует (robot-api уже сверил; здесь — ещё раз владелец и срок);
-- p_code — окончательные: bad_password, wrong_owner, expired, revoked, bad_file; остальное — временная неудача (портал, NCALayer, робот).
create or replace function public.gost_checked(p_company uuid, p_ok boolean, p_file jsonb, p_code text, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.firm_secrets; v_bin text; v_mode text; v_code text := coalesce(nullif(btrim(p_code), ''), 'temp'); v_msg text; r jsonb; v_task int := 0;
begin
  select * into s from public.firm_secrets where company_id = p_company and kind = 'ecp' for update;
  if s.company_id is null or not (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true')) then
    -- повтор после уже записанного итога — не ошибка
    return jsonb_build_object('ok', true, 'already', true, 'status', s.status);
  end if;
  v_mode := case when s.status = 'check' then 'pending' else 'active' end;
  select regexp_replace(coalesce(bin, ''), '\D', '', 'g') into v_bin from public.companies where id = p_company;
  if p_ok then
    -- ещё раз на сервере: владелец и срок. В ключе есть БИН организации — сверяется только он (ключ ТОО на ИП-руководителя — не ключ ИП),
    -- БИН нет — ИИН владельца (ИП)
    if length(coalesce(v_bin, '')) <> 12 then
      p_ok := false; v_code := 'robot_error'; p_text := 'у фирмы нет БИН/ИИН';
    elsif (coalesce(p_file->>'owner_bin', '') <> '' and p_file->>'owner_bin' <> v_bin)
       or (coalesce(p_file->>'owner_bin', '') = '' and coalesce(p_file->>'owner_iin', '') <> v_bin) then
      p_ok := false; v_code := 'wrong_owner';
      p_text := 'ключ выписан на ' || coalesce('БИН ' || nullif(p_file->>'owner_bin', ''), 'ИИН ' || nullif(p_file->>'owner_iin', ''), 'неизвестного владельца') || ', а фирма — ' || v_bin;
    elsif coalesce(p_file->>'valid_to', '') !~ '^\d{4}-\d{2}-\d{2}$' then
      p_ok := false; v_code := 'robot_error'; p_text := 'нет срока ключа';
    elsif (p_file->>'valid_to')::date < (now() at time zone 'Asia/Almaty')::date then
      p_ok := false; v_code := 'expired'; p_text := 'срок ключа закончился ' || to_char((p_file->>'valid_to')::date, 'DD.MM.YYYY');
    elsif coalesce(p_file->>'valid_from', '') ~ '^\d{4}-\d{2}-\d{2}$' and (p_file->>'valid_from')::date > (now() at time zone 'Asia/Almaty')::date then
      -- ещё не начал действовать — временная неудача (проверка повторится)
      p_ok := false; v_code := 'not_yet'; p_text := 'ключ начнёт действовать ' || to_char((p_file->>'valid_from')::date, 'DD.MM.YYYY');
    end if;
  end if;
  if p_ok then
    r := private.ecp_gost_apply(p_company, p_file, null, 'ГОСТ-ключ проверен автоматически (компьютер ESEP)');
    return r || jsonb_build_object('result', 'ok', 'mode', v_mode, 'company_id', p_company, 'short_no', (select short_no from public.companies where id = p_company));
  end if;
  if v_code in ('bad_password','wrong_owner','expired','revoked','bad_file') then
    v_msg := case v_code
      when 'bad_password' then 'пароль не подходит к ключу'
      when 'wrong_owner' then coalesce(nullif(left(btrim(p_text), 300), ''), 'ключ выписан не на эту фирму')
      when 'expired' then coalesce(nullif(left(btrim(p_text), 300), ''), 'срок ключа закончился')
      when 'revoked' then 'ключ отозван'
      else 'файл не читается как ключ ЭЦП' end;
    -- error_text — только причина (кабинет допишет «— загрузите заново»); про прежний ключ кабинет пишет по file.gost_rejected:
    -- pending — у фирмы снова прежний ключ (file = прежний, его срок), active — ключа больше нет (поля в хранилище очищены)
    update public.firm_secrets set status = 'error', error_text = v_msg,
      file = case when v_mode = 'pending' and s.prev ? 'file' and jsonb_typeof(s.prev->'file') = 'object' then (s.prev->'file') || jsonb_build_object('gost_rejected', 'pending')
                  else (coalesce(file, '{}'::jsonb) - 'need_check') || jsonb_build_object('gost_rejected', v_mode) end,
      prev = null, check_tries = 0, check_at = now(), check_error = v_code
    where company_id = p_company and kind = 'ecp';
    insert into public.secret_log(company_id, kind, action, note) values (p_company, 'ecp', 'error', 'ГОСТ-ключ не принят (компьютер ESEP): ' || v_code);
    update public.user_tasks set status = 'done', done_at = now() where auto_key like 'ecp:gost:' || p_company || ':%' and status <> 'done';
    return jsonb_build_object('ok', true, 'result', 'rejected', 'code', v_code, 'mode', v_mode, 'company_id', p_company, 'text', v_msg,
      'short_no', (select short_no from public.companies where id = p_company));
  end if;
  -- временная неудача: статус не меняется; после 3 подряд — задача администраторам (ручной путь, как раньше)
  update public.firm_secrets set check_tries = check_tries + 1, check_at = now(), check_error = left(v_code || coalesce(': ' || nullif(btrim(p_text), ''), ''), 300)
  where company_id = p_company and kind = 'ecp' returning check_tries into v_task;
  insert into public.secret_log(company_id, kind, action, note) values (p_company, 'ecp', 'check_try', left('попытка ' || v_task || ': ' || v_code, 200));
  if v_task >= 3 then
    v_task := private.ecp_gost_task(p_company, 'попыток ' || (select check_tries from public.firm_secrets where company_id = p_company and kind = 'ecp') || ', последняя ошибка — ' || private.gost_code_ru(v_code));
    return jsonb_build_object('ok', true, 'result', 'temp', 'code', v_code, 'mode', v_mode, 'tries', (select check_tries from public.firm_secrets where company_id = p_company and kind = 'ecp'), 'task', v_task > 0);
  end if;
  return jsonb_build_object('ok', true, 'result', 'temp', 'code', v_code, 'mode', v_mode, 'tries', v_task, 'task', false);
end $$;
revoke all on function public.gost_checked(uuid, boolean, jsonb, text, text) from public, anon, authenticated;
grant execute on function public.gost_checked(uuid, boolean, jsonb, text, text) to service_role;

-- ---------- inbox_done: ГОСТ-ключ без задачи администратору (проверит компьютер ESEP); need_check — для «ключа не было» ----------
create or replace function public.inbox_done(p_id uuid, p_file jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_inbox; s public.firm_secrets; v_file jsonb := '{}'::jsonb; k text; v_to date; v_rep boolean := false;
  v_pend boolean := false;
begin
  select * into r from private.secret_inbox where id = p_id for update;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'Конверт не найден'); end if;
  if r.status not in ('wait','taken') then return jsonb_build_object('ok', false, 'error', 'Конверт уже обработан: ' || r.status); end if;
  if p_file is not null and jsonb_typeof(p_file) = 'object' then
    foreach k in array array['name','valid_from','valid_to','owner_iin','owner_bin','owner_name','org','alg','checked','need_check'] loop
      if p_file ? k and jsonb_typeof(p_file->k) in ('string','boolean') then v_file := v_file || jsonb_build_object(k, left(p_file->>k, 200)); end if;
    end loop;
    v_pend := r.kind = 'ecp' and coalesce(p_file->>'pending', '') = 'true';
  end if;
  if r.kind <> 'ecp' or v_pend then v_file := v_file - 'need_check'; end if;
  update private.secret_inbox set status = 'done', env = null, done_at = now(), error_code = null, error_text = null where id = p_id;
  select * into s from public.firm_secrets where company_id = r.company_id and kind = r.kind;
  if r.kind = 'ecp' then
    -- новый ключ: прежняя проверка ГОСТ-ключа и её задачи больше не нужны
    update public.user_tasks set status = 'done', done_at = now() where auto_key like 'ecp:gost:' || r.company_id || ':%' and status <> 'done';
  end if;
  if v_pend then
    -- ГОСТ-ключ при прежнем ключе: прежний остаётся действующим (prev), новый проверит компьютер ESEP («Проверка ключа ЭЦП»)
    update public.firm_secrets set status = 'check', error_text = null, accepted_at = now(), check_tries = 0, check_at = null, check_error = null,
      file = (coalesce(file, '{}'::jsonb) - 'need_check' - 'gost_rejected') || r.meta || v_file
    where company_id = r.company_id and kind = 'ecp';
    insert into public.secret_log(company_id, kind, action, note) values (r.company_id, 'ecp', 'accepted', 'ГОСТ-ключ — проверяется компьютером ESEP');
    return jsonb_build_object('ok', true, 'company_id', r.company_id, 'kind', r.kind, 'pending', true,
      'short_no', (select short_no from public.companies where id = r.company_id));
  end if;
  v_rep := r.kind = 'ecp' and s.prev is not null;
  update public.firm_secrets set status = 'ok', error_text = null, accepted_at = now(), check_tries = 0, check_at = null, check_error = null,
    file = case when r.kind = 'ecp' then (coalesce(file, '{}'::jsonb) - 'need_check' - 'gost_rejected') || r.meta || v_file end,
    replaced_at = case when v_rep then now() else replaced_at end, prev = null
  where company_id = r.company_id and kind = r.kind;
  if r.kind = 'ecp' then
    select (file->>'valid_to') into k from public.firm_secrets where company_id = r.company_id and kind = 'ecp';
    if k ~ '^\d{4}-\d{2}-\d{2}$' then
      v_to := k::date;
      update public.companies set eds_valid_until = v_to, eds_checked_at = now() where id = r.company_id;
    end if;
  end if;
  insert into public.secret_log(company_id, kind, action, note) values (r.company_id, r.kind, case when v_rep then 'replaced' else 'accepted' end,
    nullif(v_file->>'name', '') || case when v_file->>'need_check' = 'true' then ' — ГОСТ, срок проверит компьютер ESEP' else '' end);
  return jsonb_build_object('ok', true, 'company_id', r.company_id, 'kind', r.kind, 'replaced', v_rep, 'valid_to', v_to,
    'need_check', coalesce(v_file->>'need_check', '') = 'true',
    'short_no', (select short_no from public.companies where id = r.company_id));
end $$;
revoke all on function public.inbox_done(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.inbox_done(uuid, jsonb) to service_role;

-- ---------- «Управление → Ошибки»: ГОСТ-ключи на проверке — режим, попытки, последняя ошибка ----------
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
                'mode', case when s.status = 'check' then 'pending' else 'active' end, 'tries', s.check_tries, 'check_at', s.check_at, 'check_error', s.check_error)
              order by s.accepted_at)
              from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
              where s.kind = 'ecp' and (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'))), '[]'::jsonb));
end $$;
revoke all on function public.admin_inbox_status() from public, anon;
grant execute on function public.admin_inbox_status() to authenticated;

-- ---------- раз в час: + ГОСТ-ключ не проверен за 24 ч — задача администраторам ----------
create or replace function private.secret_inbox_tick()
returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  for r in select id, company_id, kind from private.secret_inbox where status in ('wait','taken') and created_at < now() - interval '7 days' loop
    update private.secret_inbox set status = 'error', env = null, done_at = now(), error_code = 'expired_wait',
      error_text = 'компьютер ESEP не принял за 7 дней' where id = r.id;
    update public.firm_secrets set status = 'error', error_text = 'не принят за 7 дней — загрузите заново' where company_id = r.company_id and kind = r.kind;
    insert into public.secret_log(company_id, kind, action) values (r.company_id, r.kind, 'expired_wait');
  end loop;
  for r in select s.company_id from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
           where s.kind = 'ecp' and (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'))
             and coalesce(s.accepted_at, s.uploaded_at) < now() - interval '24 hours' loop
    perform private.ecp_gost_task(r.company_id, 'не проверен за 24 часа (не запускалась «Проверка ключа ЭЦП» или нет связи)');
  end loop;
end $$;
revoke all on function private.secret_inbox_tick() from public, anon, authenticated;
