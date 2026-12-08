-- ЭЦП и пароли порталов через кабинет — «почтовый ящик» (карточка docs/tasks/2026-12-08-ecp-cherez-kabinet.md, решения Жанны 08.12.2026).
-- Браузер шифрует пароль и файл ключа открытым ключом компьютера ESEP (RSA-OAEP + AES-GCM); сервер хранит только шифротекст
-- до забора (private.secret_inbox) и то, что видно в кабинете (public.firm_secrets: маска, длина, срок и владелец ключа, статус).
-- Расшифровать сервер не может: закрытый ключ — только на компьютере ESEP (ops/esep-pc/inbox-keygen.ps1).
-- Разрешённые ключи компьютера ESEP — private.settings k='inbox_kids' (через запятую); задаётся после keygen, этим файлом не ставится.

-- ---------- конверты ----------
create table if not exists private.secret_inbox (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id) on delete cascade,
  kind text not null check (kind in ('ecp','esf','enbek','goszakup','egov','stat','ofd','edo','bank','mail')),
  kid text not null,
  env jsonb,                                  -- {v:1, kid, ek, iv, ct}; после приёма или отказа — null
  meta jsonb not null default '{}'::jsonb,    -- имя файла, срок, владелец (без секретов)
  status text not null default 'wait' check (status in ('wait','taken','done','error')),
  error_code text, error_text text,
  tries int not null default 0,
  created_by uuid, created_at timestamptz not null default now(),
  taken_at timestamptz, done_at timestamptz
);
-- на фирму и вид — один конверт в ожидании: новая загрузка заменяет незабранную
create unique index if not exists secret_inbox_one_wait on private.secret_inbox(company_id, kind) where status in ('wait','taken');
create index if not exists secret_inbox_status on private.secret_inbox(status, created_at);
alter table private.secret_inbox enable row level security;
revoke all on private.secret_inbox from public, anon, authenticated;

-- ---------- что видно в кабинете ----------
create table if not exists public.firm_secrets (
  company_id uuid not null references public.companies(id) on delete cascade,
  kind text not null check (kind in ('ecp','esf','enbek','goszakup','egov','stat','ofd','edo','bank','mail')),
  mask text, len int,
  file jsonb,                                 -- ЭЦП: {name, valid_from, valid_to, owner_iin, owner_bin, owner_name, org, alg, checked}
  prev jsonb,                                 -- ЭЦП: принятый ранее ключ, пока новый ждёт приёма ({file, accepted_at})
  status text not null default 'wait' check (status in ('wait','ok','error')),
  error_text text,
  uploaded_by uuid, uploaded_at timestamptz,
  accepted_at timestamptz, replaced_at timestamptz,
  primary key (company_id, kind)
);
alter table public.firm_secrets enable row level security;
revoke all on public.firm_secrets from public, anon, authenticated;

-- ---------- журнал без секретов ----------
create table if not exists public.secret_log (
  id bigserial primary key,
  company_id uuid not null references public.companies(id) on delete cascade,
  kind text not null,
  action text not null check (action in ('upload','accepted','error','replaced','expired_wait')),
  user_id uuid, at timestamptz not null default now(), note text
);
create index if not exists secret_log_company on public.secret_log(company_id, at desc);
alter table public.secret_log enable row level security;
revoke all on public.secret_log from public, anon, authenticated;

-- ---------- загрузка из кабинета ----------
create or replace function public.secret_put(p_company uuid, p_kind text, p_kid text, p_env jsonb, p_mask text, p_len int, p_meta jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_kids text[]; v_meta jsonb := '{}'::jsonb; v_old public.firm_secrets; v_k text; v_id uuid;
begin
  if auth.uid() is null then raise exception 'Войдите в кабинет'; end if;
  -- право «менять реквизиты» у этой фирмы (владелец, главный бухгалтер, сопровождение); администратор ESEP — по своей роли в фирме
  if not public.firm_can(p_company, 'req_edit') then
    raise exception 'Нет права менять реквизиты этой фирмы — ключ ЭЦП и пароли передают владелец, главный бухгалтер или сопровождение';
  end if;
  if not exists (select 1 from public.companies where id = p_company and archived_at is null) then raise exception 'Фирма в архиве — загрузка недоступна'; end if;
  if p_kind is null or p_kind not in ('ecp','esf','enbek','goszakup','egov','stat','ofd','edo','bank','mail') then raise exception 'Неизвестный вид пароля'; end if;
  select coalesce(array_agg(btrim(x)), '{}') into v_kids
    from unnest(string_to_array(coalesce((select st.v from private.settings st where st.k = 'inbox_kids'), ''), ',')) x where btrim(x) <> '';
  if p_kid is null or not (p_kid = any(v_kids)) then
    raise exception 'Ключ шифрования устарел или приём ещё не включён — обновите страницу (Ctrl+F5) и попробуйте снова';
  end if;
  if p_env is null or jsonb_typeof(p_env) <> 'object' or (p_env->>'v') is distinct from '1' or (p_env->>'kid') is distinct from p_kid
     or coalesce(p_env->>'ek', '') !~ '^[A-Za-z0-9+/=]{100,}$' or coalesce(p_env->>'iv', '') !~ '^[A-Za-z0-9+/=]{16}$'
     or coalesce(p_env->>'ct', '') !~ '^[A-Za-z0-9+/=]{24,}$' then
    raise exception 'Данные зашифрованы неверно — обновите страницу и попробуйте снова';
  end if;
  if length(p_env::text) > 65536 then raise exception 'Файл ключа слишком большой'; end if;
  -- маска: столько знаков, сколько в пароле; открыты только первый и последний (у паролей до 2 знаков — только звёздочки);
  -- первый / последний знак пароля сам может быть «*»
  if p_len is null or p_len < 1 or p_len > 128 or char_length(coalesce(p_mask, '')) <> p_len
     or not ((p_len <= 2 and p_mask ~ '^\*+$') or (p_len >= 3 and p_mask ~ '^.\*+.$')) then
    raise exception 'Маска пароля неверная';
  end if;
  -- в meta — только несекретные поля, короткие строки
  if p_meta is not null and jsonb_typeof(p_meta) = 'object' then
    foreach v_k in array array['name','valid_from','valid_to','owner_iin','owner_bin','owner_name','org','alg','checked'] loop
      if p_meta ? v_k and jsonb_typeof(p_meta->v_k) in ('string','boolean') then v_meta := v_meta || jsonb_build_object(v_k, left(p_meta->>v_k, 200)); end if;
    end loop;
  end if;
  if p_kind = 'ecp' and coalesce(v_meta->>'name', '') = '' then raise exception 'Нет имени файла ключа'; end if;
  if v_meta ? 'valid_to' and (v_meta->>'valid_to') !~ '^\d{4}-\d{2}-\d{2}$' then v_meta := v_meta - 'valid_to'; end if;
  if v_meta ? 'valid_from' and (v_meta->>'valid_from') !~ '^\d{4}-\d{2}-\d{2}$' then v_meta := v_meta - 'valid_from'; end if;
  if p_kind <> 'ecp' then v_meta := '{}'::jsonb; end if;

  -- незабранный конверт той же фирмы и вида заменяется (шифротекст стирается, строка остаётся с пометкой «заменён»)
  update private.secret_inbox set status = 'error', env = null, done_at = now(), error_code = 'replaced', error_text = 'заменён новой загрузкой'
    where company_id = p_company and kind = p_kind and status in ('wait','taken');
  begin
    insert into private.secret_inbox(company_id, kind, kid, env, meta, created_by) values (p_company, p_kind, p_kid, p_env, v_meta, auth.uid()) returning id into v_id;
  exception when unique_violation then
    -- одновременная загрузка (две вкладки): вторая не проходит
    raise exception 'Это уже загружается из другой вкладки или другим пользователем — обновите страницу и проверьте статус';
  end;

  select * into v_old from public.firm_secrets where company_id = p_company and kind = p_kind;
  insert into public.firm_secrets as s (company_id, kind, mask, len, file, prev, status, error_text, uploaded_by, uploaded_at, accepted_at, replaced_at)
  values (p_company, p_kind, p_mask, p_len, case when p_kind = 'ecp' then v_meta end,
          case when v_old.status = 'ok' and p_kind = 'ecp' then jsonb_build_object('file', v_old.file, 'accepted_at', v_old.accepted_at) else v_old.prev end,
          'wait', null, auth.uid(), now(), null, null)
  on conflict (company_id, kind) do update set mask = excluded.mask, len = excluded.len, file = excluded.file, prev = excluded.prev,
    status = 'wait', error_text = null, uploaded_by = excluded.uploaded_by, uploaded_at = excluded.uploaded_at, accepted_at = null;
  insert into public.secret_log(company_id, kind, action, user_id, note) values (p_company, p_kind, 'upload', auth.uid(), nullif(v_meta->>'name', ''));
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;
revoke all on function public.secret_put(uuid, text, text, jsonb, text, int, jsonb) from public, anon;
grant execute on function public.secret_put(uuid, text, text, jsonb, text, int, jsonb) to authenticated;

-- ---------- показ в кабинете: срок ЭЦП — всем пользователям фирмы, маска — только тем, кто меняет реквизиты (решение Жанны 08.12.2026) ----------
create or replace function public.firm_secrets_get(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_edit boolean;
begin
  if auth.uid() is null or not exists (select 1 from public.memberships where company_id = p_company and user_id = auth.uid()) then
    return '[]'::jsonb;
  end if;
  v_edit := public.firm_can(p_company, 'req_edit');
  return coalesce((select jsonb_agg(jsonb_build_object(
      'kind', s.kind,
      'mask', case when v_edit then s.mask end,
      'len', case when v_edit then s.len end,
      -- ИИН и ФИО владельца ключа — только тем, кто меняет реквизиты; остальным — срок
      'file', case when v_edit then s.file else s.file - 'owner_iin' - 'owner_bin' - 'owner_name' end,
      'prev', case when v_edit or s.prev is null then s.prev else jsonb_build_object('file', jsonb_build_object('valid_to', s.prev->'file'->'valid_to')) end,
      'status', s.status, 'error_text', s.error_text,
      'uploaded_at', s.uploaded_at, 'uploaded_by', p.full_name, 'accepted_at', s.accepted_at, 'replaced_at', s.replaced_at) order by s.kind)
    from public.firm_secrets s left join public.profiles p on p.id = s.uploaded_by
    where s.company_id = p_company and (v_edit or s.kind = 'ecp')), '[]'::jsonb);
end $$;
revoke all on function public.firm_secrets_get(uuid) from public, anon;
grant execute on function public.firm_secrets_get(uuid) to authenticated;

-- ---------- компьютер ESEP (robot-api, ключ робота; только service role) ----------
-- выдать конверты: ожидающие и взятые, но не подтверждённые за 15 минут
create or replace function public.inbox_take(p_limit int default 20)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with t as (
    select i.id from private.secret_inbox i
    where i.status = 'wait' or (i.status = 'taken' and i.taken_at < now() - interval '15 minutes')
    order by i.created_at limit greatest(1, least(coalesce(p_limit, 20), 100)) for update skip locked
  ), u as (
    update private.secret_inbox i set status = 'taken', taken_at = now(), tries = i.tries + 1 from t where i.id = t.id
    returning i.id, i.company_id, i.kind, i.kid, i.env, i.meta, i.created_at
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'company_id', u.company_id, 'bin', c.bin, 'name', c.name, 'short_no', c.short_no,
      'kind', u.kind, 'kid', u.kid, 'env', u.env, 'meta', u.meta) order by u.created_at), '[]'::jsonb)
    into v from u join public.companies c on c.id = u.company_id;
  return v;
end $$;

-- принято: шифротекст удалить, у фирмы «Принят», для ЭЦП — срок в профиль фирмы
create or replace function public.inbox_done(p_id uuid, p_file jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_inbox; s public.firm_secrets; v_file jsonb := '{}'::jsonb; k text; v_to date; v_rep boolean := false;
begin
  select * into r from private.secret_inbox where id = p_id for update;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'Конверт не найден'); end if;
  if r.status not in ('wait','taken') then return jsonb_build_object('ok', false, 'error', 'Конверт уже обработан: ' || r.status); end if;
  if p_file is not null and jsonb_typeof(p_file) = 'object' then
    foreach k in array array['name','valid_from','valid_to','owner_iin','owner_bin','owner_name','org','alg','checked'] loop
      if p_file ? k and jsonb_typeof(p_file->k) in ('string','boolean') then v_file := v_file || jsonb_build_object(k, left(p_file->>k, 200)); end if;
    end loop;
  end if;
  update private.secret_inbox set status = 'done', env = null, done_at = now(), error_code = null, error_text = null where id = p_id;
  select * into s from public.firm_secrets where company_id = r.company_id and kind = r.kind;
  v_rep := r.kind = 'ecp' and s.prev is not null;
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

-- не принято: окончательные причины — шифротекст удалить и показать клиенту; временные — конверт снова ждёт
create or replace function public.inbox_error(p_id uuid, p_code text, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_inbox; v_final boolean; v_msg text;
begin
  select * into r from private.secret_inbox where id = p_id for update;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'Конверт не найден'); end if;
  if r.status not in ('wait','taken') then return jsonb_build_object('ok', false, 'error', 'Конверт уже обработан: ' || r.status); end if;
  v_final := coalesce(p_code, '') in ('bad_password','wrong_owner','expired','bad_file','not_found_vault','bad_env');
  if v_final then
    v_msg := case p_code
      when 'bad_password' then 'пароль не подходит к ключу'
      when 'wrong_owner' then coalesce(nullif(left(btrim(p_text), 300), ''), 'ключ выписан не на эту фирму')
      when 'expired' then coalesce(nullif(left(btrim(p_text), 300), ''), 'срок ключа закончился')
      when 'bad_file' then 'файл не читается как ключ ЭЦП'
      when 'not_found_vault' then 'фирмы нет в хранилище ESEP — напишите в поддержку'
      else 'данные не расшифровались — загрузите заново' end;
    update private.secret_inbox set status = 'error', env = null, done_at = now(), error_code = p_code, error_text = v_msg where id = p_id;
    update public.firm_secrets set status = 'error', error_text = v_msg where company_id = r.company_id and kind = r.kind;
    insert into public.secret_log(company_id, kind, action, note) values (r.company_id, r.kind, 'error', p_code);
  else
    update private.secret_inbox set status = 'wait', taken_at = null, error_code = coalesce(nullif(p_code, ''), 'temp'),
      error_text = left(coalesce(p_text, ''), 500) where id = p_id;
  end if;
  return jsonb_build_object('ok', true, 'final', v_final);
end $$;

revoke all on function public.inbox_take(int) from public, anon, authenticated;
revoke all on function public.inbox_done(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.inbox_error(uuid, text, text) from public, anon, authenticated;
grant execute on function public.inbox_take(int) to service_role;
grant execute on function public.inbox_done(uuid, jsonb) to service_role;
grant execute on function public.inbox_error(uuid, text, text) to service_role;

-- ---------- «Управление → Ошибки»: состояние почтового ящика (только администратор ESEP, без секретов) ----------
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
    'kids', coalesce((select v from private.settings where k = 'inbox_kids'), ''));
end $$;
revoke all on function public.admin_inbox_status() from public, anon;
grant execute on function public.admin_inbox_status() to authenticated;

-- ---------- раз в час: конверт ждёт больше 7 дней — шифротекст удаляется, у фирмы «Не принят — загрузите заново» ----------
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
end $$;
revoke all on function private.secret_inbox_tick() from public, anon, authenticated;

do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') and not exists (select 1 from cron.job where jobname = 'secret-inbox-tick') then
    perform cron.schedule('secret-inbox-tick', '17 * * * *', 'select private.secret_inbox_tick()');
  end if;
end $$;

-- ---------- «Требует решения»: ключ ЭЦП не принят — у тех, кто меняет реквизиты ----------
create or replace function public.my_secret_errors()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', s.company_id, 'name', c.name, 'kind', s.kind, 'error_text', s.error_text, 'at', s.uploaded_at) order by c.name), '[]'::jsonb)
  from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
  where s.status = 'error' and public.firm_can(s.company_id, 'req_edit');
$$;
revoke all on function public.my_secret_errors() from public, anon;
grant execute on function public.my_secret_errors() to authenticated;

-- ---------- реквизиты: текст отказа про пароли — по-новому (пароли — в хранилище ESEP через «Доступы к порталам») ----------
create or replace function public.firm_requisites_save(p_company uuid, p_req jsonb, p_tags text[])
returns void language plpgsql security definer set search_path to 'public', 'private' as $function$
begin
  if not private.has_role(p_company, array['owner','chief_accountant','service']::member_role[]) then
    raise exception 'Менять реквизиты могут владелец, главный бухгалтер и сопровождение — у вас нет доступа';
  end if;
  if p_req is null or jsonb_typeof(p_req) <> 'object' then raise exception 'Реквизиты переданы в неверном виде'; end if;
  if length(p_req::text) > 60000 then raise exception 'Слишком много данных в реквизитах — сократите примечания'; end if;
  -- пароли открытым текстом в реквизитах не храним: поле или портал с названием «пароль», «password», «пин-код» не сохраняется
  if exists (
    select 1 from jsonb_array_elements(coalesce(p_req->'extra','[]'::jsonb) || coalesce(p_req->'portals_x','[]'::jsonb)) r
    where (r->>0) ~* '(парол|password|passwd|пин.?код|pin.?code)'
  ) then
    raise exception 'Пароль в поле реквизитов не сохраняется — пароли хранятся в зашифрованном хранилище ESEP: «Доступы к порталам» → «Задать пароль»';
  end if;
  update public.companies set requisites = p_req,
    tags = coalesce((select array_agg(distinct btrim(t)) from unnest(coalesce(p_tags, '{}'::text[])) t where btrim(t) <> '' and length(btrim(t)) <= 40), '{}'::text[])
  where id = p_company;
end $function$;

-- ---------- срок ЭЦП: предупреждение везде за 30 дней (решение Жанны 08.12.2026): автозадача (было 7) и сводка Telegram (было 14) ----------
do $$ declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'my_auto_tasks' limit 1;
  if d is not null and position('my.eds_valid_until <= today.d + 7)' in d) > 0 then
    execute replace(d, 'my.eds_valid_until <= today.d + 7)', 'my.eds_valid_until <= today.d + 30)');
  elsif d is null or position('my.eds_valid_until <= today.d + 30)' in d) = 0 then
    raise notice 'my_auto_tasks: строка срока ЭЦП (+ 7) не найдена — порог 30 дней поставить вручную';
  end if;
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'notify_digest_data' limit 1;
  if d is not null and position('c.eds_valid_until <= d + 14' in d) > 0 then
    execute replace(d, 'c.eds_valid_until <= d + 14', 'c.eds_valid_until <= d + 30');
  elsif d is null or position('c.eds_valid_until <= d + 30' in d) = 0 then
    raise notice 'notify_digest_data: строка срока ЭЦП (+ 14) не найдена — порог 30 дней поставить вручную';
  end if;
end $$;
