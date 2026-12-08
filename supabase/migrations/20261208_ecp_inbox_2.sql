-- Почтовый ящик ЭЦП, решения Жанны 08.12.2026 ~14:05 (карточка docs/tasks/2026-12-08-ecp-cherez-kabinet.md):
-- A) ГОСТ-ключ, который компьютер ESEP не может проверить: если у фирмы уже есть ключ — старый НЕ заменяется, новый лежит в хранилище
--    «не проверен», у клиента «Принят, ждёт проверки ESEP», администратору ESEP — задача «Проверить ГОСТ-ключ … и переключить»;
--    ключа у фирмы ещё нет — ГОСТ-ключ сразу действующий. После ручной проверки администратор отмечает «Ключ проверен и переключён».
-- B) Отдельный ключ для компьютера ESEP: robot_keys.scope = 'inbox' — только inbox_take / inbox_done / inbox_error;
--    обычные ключи роботов (scope = 'robot') почтовый ящик не открывают, а ключ ящика не работает как ключ робота.

-- ---------- B: ключ компьютера ESEP ----------
alter table public.robot_keys add column if not exists scope text not null default 'robot';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'robot_keys_scope_chk') then
    alter table public.robot_keys add constraint robot_keys_scope_chk check (scope in ('robot','inbox'));
  end if;
end $$;

-- ключ робота (UiPath, Apps Script, задания компьютера ESEP кроме ящика) — только scope = 'robot'
create or replace function private.check_robot_key(p_key text)
returns boolean language plpgsql security definer set search_path = '' as $function$
declare ok boolean;
begin
  update public.robot_keys set last_used_at = now()
   where key_hash = encode(extensions.digest(p_key, 'sha256'), 'hex') and revoked_at is null and scope = 'robot'
  returning true into ok;
  return coalesce(ok, false);
end $function$;

-- вид ключа для robot-api: 'robot' | 'inbox' | null (нет / отозван)
create or replace function public.robot_api_key_scope(p_key text)
returns text language plpgsql security definer set search_path = '' as $function$
declare s text;
begin
  update public.robot_keys set last_used_at = now()
   where key_hash = encode(extensions.digest(p_key, 'sha256'), 'hex') and revoked_at is null
  returning scope into s;
  return s;
end $function$;
revoke all on function public.robot_api_key_scope(text) from public, anon, authenticated;
grant execute on function public.robot_api_key_scope(text) to service_role;

-- «Управление» → «Ключи для роботов» → «Ключ компьютера ESEP — почтовый ящик ЭЦП»
create or replace function public.admin_new_inbox_key(p_name text)
returns text language plpgsql security definer set search_path = '' as $function$
declare k text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  k := 'esep_' || encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.robot_keys(name, key_hash, key_hint, scope)
  values (coalesce(nullif(trim(p_name), ''), 'Компьютер ESEP — почтовый ящик ЭЦП'), encode(extensions.digest(k, 'sha256'), 'hex'), right(k, 4), 'inbox');
  return k;
end $function$;
revoke all on function public.admin_new_inbox_key(text) from public, anon;
grant execute on function public.admin_new_inbox_key(text) to authenticated;

-- ---------- A: ГОСТ-ключ «ждёт проверки ESEP» ----------
alter table public.firm_secrets drop constraint if exists firm_secrets_status_check;
alter table public.firm_secrets add constraint firm_secrets_status_check check (status in ('wait','ok','check','error'));

-- принято: p_file.pending = 'true' — ГОСТ-ключ не проверен, у фирмы есть прежний: прежний остаётся действующим (prev), срок не меняется,
-- администраторам ESEP — задача; иначе — как раньше
create or replace function public.inbox_done(p_id uuid, p_file jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_inbox; s public.firm_secrets; v_file jsonb := '{}'::jsonb; k text; v_to date; v_rep boolean := false;
  v_pend boolean := false; c record; a record; tid uuid;
begin
  select * into r from private.secret_inbox where id = p_id for update;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'Конверт не найден'); end if;
  if r.status not in ('wait','taken') then return jsonb_build_object('ok', false, 'error', 'Конверт уже обработан: ' || r.status); end if;
  if p_file is not null and jsonb_typeof(p_file) = 'object' then
    foreach k in array array['name','valid_from','valid_to','owner_iin','owner_bin','owner_name','org','alg','checked'] loop
      if p_file ? k and jsonb_typeof(p_file->k) in ('string','boolean') then v_file := v_file || jsonb_build_object(k, left(p_file->>k, 200)); end if;
    end loop;
    v_pend := r.kind = 'ecp' and coalesce(p_file->>'pending', '') = 'true';
  end if;
  update private.secret_inbox set status = 'done', env = null, done_at = now(), error_code = null, error_text = null where id = p_id;
  select * into s from public.firm_secrets where company_id = r.company_id and kind = r.kind;
  if v_pend then
    update public.firm_secrets set status = 'check', error_text = null, accepted_at = now(),
      file = coalesce(file, '{}'::jsonb) || r.meta || v_file
    where company_id = r.company_id and kind = 'ecp';
    insert into public.secret_log(company_id, kind, action, note) values (r.company_id, 'ecp', 'accepted', 'ГОСТ-ключ не проверен — ждёт проверки ESEP');
    select id, name, bin into c from public.companies where id = r.company_id;
    for a in select user_id from public.platform_admins loop
      tid := null;
      insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
      values ('Проверить ГОСТ-ключ фирмы ' || c.name || ' и переключить',
              'Клиент загрузил ключ ЭЦП ГОСТ (' || coalesce(nullif(v_file->>'name', ''), 'файл ключа') || '). Компьютер ESEP его не проверил — роботы пока работают со старым ключом. '
                || 'Проверить вход новым ключом, в записи фирмы в хранилище перенести «Пароль ГОСТ-ключа (не проверен)» в пароль и «Путь к ГОСТ-ключу (не проверен)» в «Путь к ЭЦП» '
                || '(файл — из папки «не проверен» в папку фирмы, старый — в архив; ops/esep-pc/README.md, шаг 7), '
                || 'потом [«Управление» → «Ошибки»](#admin/errors) → «Ключ проверен и переключён». Фирма: [«Настройки фирмы»](#f-' || c.id || '/team).',
              a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'ecp:gost:' || c.id || ':' || r.id || ':' || a.user_id)
      on conflict (auto_key) where auto_key is not null do nothing returning id into tid;
      if tid is not null then insert into public.user_task_firms(task_id, company_id) values (tid, c.id); end if;
    end loop;
    return jsonb_build_object('ok', true, 'company_id', r.company_id, 'kind', r.kind, 'pending', true,
      'short_no', (select short_no from public.companies where id = r.company_id));
  end if;
  v_rep := r.kind = 'ecp' and s.prev is not null;
  -- принят действующий ключ (в т. ч. новый вместо ГОСТ-ключа, ждавшего проверки): задачи «Проверить ГОСТ-ключ» этой фирмы больше не нужны
  if r.kind = 'ecp' then
    update public.user_tasks set status = 'done', done_at = now() where auto_key like 'ecp:gost:' || r.company_id || ':%' and status <> 'done';
  end if;
  update public.firm_secrets set status = 'ok', error_text = null, accepted_at = now(),
    file = case when r.kind = 'ecp' then coalesce(file, '{}'::jsonb) || r.meta || v_file end,
    replaced_at = case when v_rep then now() else replaced_at end, prev = null
  where company_id = r.company_id and kind = r.kind;
  if r.kind = 'ecp' then
    select (file->>'valid_to') into k from public.firm_secrets where company_id = r.company_id and kind = 'ecp';
    if k ~ '^\d{4}-\d{2}-\d{2}$' then
      v_to := k::date;
      update public.companies set eds_valid_until = v_to, eds_checked_at = now() where id = r.company_id;
    end if;
  end if;
  insert into public.secret_log(company_id, kind, action, note) values (r.company_id, r.kind, case when v_rep then 'replaced' else 'accepted' end, nullif(v_file->>'name', ''));
  return jsonb_build_object('ok', true, 'company_id', r.company_id, 'kind', r.kind, 'replaced', v_rep, 'valid_to', v_to,
    'short_no', (select short_no from public.companies where id = r.company_id));
end $$;
revoke all on function public.inbox_done(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.inbox_done(uuid, jsonb) to service_role;

-- администратор проверил ГОСТ-ключ и переключил его в хранилище: у клиента «Принят», срок (если указан) — в профиль фирмы, задачи закрыты
create or replace function public.admin_ecp_gost_done(p_company uuid, p_valid_to date)
returns void language plpgsql security definer set search_path = '' as $$
declare s public.firm_secrets;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select * into s from public.firm_secrets where company_id = p_company and kind = 'ecp' for update;
  if s.status is distinct from 'check' then raise exception 'У фирмы нет ключа, который ждёт проверки'; end if;
  update public.firm_secrets set status = 'ok', accepted_at = now(), replaced_at = case when prev is not null then now() else replaced_at end, prev = null,
    file = case when p_valid_to is null then file else coalesce(file, '{}'::jsonb) || jsonb_build_object('valid_to', to_char(p_valid_to, 'YYYY-MM-DD'), 'checked', 'true') end
  where company_id = p_company and kind = 'ecp';
  if p_valid_to is not null then update public.companies set eds_valid_until = p_valid_to, eds_checked_at = now() where id = p_company; end if;
  insert into public.secret_log(company_id, kind, action, user_id, note) values (p_company, 'ecp', 'replaced', auth.uid(), 'ГОСТ-ключ проверен администратором и переключён');
  update public.user_tasks set status = 'done', done_at = now() where auto_key like 'ecp:gost:' || p_company || ':%' and status <> 'done';
end $$;
revoke all on function public.admin_ecp_gost_done(uuid, date) from public, anon;
grant execute on function public.admin_ecp_gost_done(uuid, date) to authenticated;

-- «Управление → Ошибки»: ещё список ГОСТ-ключей, ждущих проверки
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
    'gost', coalesce((select jsonb_agg(jsonb_build_object('company_id', s.company_id, 'name', c.name, 'file', s.file->>'name', 'at', s.accepted_at) order by s.accepted_at)
              from public.firm_secrets s join public.companies c on c.id = s.company_id where s.kind = 'ecp' and s.status = 'check'), '[]'::jsonb));
end $$;
revoke all on function public.admin_inbox_status() from public, anon;
grant execute on function public.admin_inbox_status() to authenticated;
