-- Пароль «Робота» 1С — этап 2: подключение в один клик (docs/tasks/2026-12-09-parol-robota-1c.md, решения Жанны 09.12.2026).
-- Обработка «Подключение ESEP» в 1С клиента по одноразовому коду получает от сервера пароль «Робота», ставит его сама и сообщает «готово»;
-- сервер проверяет OData новым паролем и только тогда считает пароль базы рабочим. Пароль не видит никто из людей.
-- Код подключения: в базе только sha256 (сам код — у пользователя в кабинете), живёт 30 минут, выдаётся один раз (claim).
-- Таблица закрыта: читают и пишут только серверные функции (service role) через onec_enroll_*; кабинет видит статус (onec_cred_status).
-- Идемпотентно, без DROP.

-- временный пароль (выдан обработке, ещё не проверен сервером): шифротекст + отпечаток ключа и когда выдан
alter table private.onec_cred add column if not exists tmp_kid text;
alter table private.onec_cred add column if not exists tmp_at timestamptz;
-- логин временного пароля (AAD шифрования): переносится в login только вместе с паролем (замечание 5 контролёра)
alter table private.onec_cred add column if not exists tmp_login text;

create table if not exists private.onec_enroll (
  id uuid primary key default gen_random_uuid(),
  code_hash text not null unique,                -- sha256(код) в hex; сам код не хранится
  company_id uuid not null references public.companies(id) on delete cascade,
  base text not null,                            -- адрес базы (private.onec_base) на момент выдачи кода
  created_by uuid,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,               -- +30 минут: до этого обработка должна забрать пароль (claim)
  opened_at timestamptz,                         -- обработка открылась в 1С и сообщила об этом
  claimed_at timestamptz,                        -- пароль выдан обработке
  done_at timestamptz,                           -- сервер проверил OData новым паролем
  step text not null default 'new' check (step in ('new','opened','not_admin','claimed','ok','error','cancelled')),
  error_text text,
  info jsonb                                     -- что сделала обработка (снятые профили и т. п.); без паролей
);
create index if not exists onec_enroll_company on private.onec_enroll (company_id, created_at desc);
create index if not exists onec_enroll_base on private.onec_enroll (base);
alter table private.onec_enroll enable row level security;
revoke all on private.onec_enroll from public, anon, authenticated;

-- ---------- сервер (только service role) ----------
-- новый код: не больше 5 в час на фирму; прежние незавершённые коды этой базы гасятся
create or replace function public.onec_enroll_start(p_company uuid, p_user uuid, p_hash text, p_base text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_n int; v_exp timestamptz := now() + interval '30 minutes';
begin
  if p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false, 'error', 'Неверный код'); end if;
  if p_base is null or p_base is distinct from private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес 1С записан неверно'); end if;
  select count(*) into v_n from private.onec_enroll where company_id = p_company and created_at > now() - interval '1 hour';
  if v_n >= 5 then return jsonb_build_object('ok', false, 'error', 'Слишком много попыток подключения за час — попробуйте позже'); end if;
  -- пароль привязан к базе: если эту базу используют и другие фирмы, где у пользователя нет req_edit, — только администратор ESEP
  -- (иначе фирма X, вписавшая адрес базы клиента Y, получила бы роботов по базе Y; замечание 3 контролёра, то же правило, что в onec_url_guard)
  if p_user is not null and not exists (select 1 from public.platform_admins where user_id = p_user)
     and exists (select 1 from public.companies co
                  where co.archived_at is null and private.onec_base(co.onec_url) = p_base
                    and not exists (select 1 from public.memberships m where m.company_id = co.id and m.user_id = p_user and public.role_can(m.role::text, 'req_edit'))) then
    return jsonb_build_object('ok', false, 'error', 'Эту 1С используют и другие фирмы — подключить её может администратор ESEP. Напишите в ESEP.');
  end if;
  update private.onec_enroll set step = 'cancelled'
   where base = p_base and step in ('new','opened','not_admin','claimed','error');
  insert into private.onec_enroll (code_hash, company_id, base, created_by, expires_at) values (p_hash, p_company, p_base, p_user, v_exp);
  return jsonb_build_object('ok', true, 'expires_at', v_exp);
end $$;

-- код по хешу (для report / claim / finish): живой — не погашен, не завершён; для claim — ещё и не истёк (30 минут), для finish — 24 часа после выдачи пароля
create or replace function public.onec_enroll_get(p_hash text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('company_id', e.company_id, 'base', e.base, 'step', e.step, 'expires_at', e.expires_at,
    'claimed_at', e.claimed_at, 'expired', e.expires_at < now(),
    'finish_late', e.claimed_at is not null and e.claimed_at < now() - interval '24 hours')
  from private.onec_enroll e where e.code_hash = p_hash and e.step not in ('cancelled','ok');
$$;

-- сообщение обработки: открылась / не администратор / ошибка (текст до 500 знаков, info — без паролей)
create or replace function public.onec_enroll_report(p_hash text, p_step text, p_error text, p_info jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if p_step not in ('opened','not_admin','error') then return jsonb_build_object('ok', false); end if;
  update private.onec_enroll set
      -- после выдачи пароля шаг не меняется (иначе код пропадёт из onec_enroll_tmp/last и новый пароль потеряется; круг 2, замечание 4)
      step = case when claimed_at is not null or (p_step = 'opened' and step = 'error') then step else p_step end,
      opened_at = coalesce(opened_at, now()),
      error_text = case when p_step = 'opened' then error_text else left(p_error, 500) end,
      info = coalesce(p_info, info)
   where code_hash = p_hash and step in ('new','opened','not_admin','claimed','error')
     and ((claimed_at is null and expires_at > now() - interval '30 minutes') or claimed_at > now() - interval '24 hours')
  returning id into v_id;
  return jsonb_build_object('ok', v_id is not null);
end $$;

-- выдача пароля обработке: один раз, пока код не истёк, и только для той базы, к которой выдан код (после «не та база» — можно в нужной).
-- Пароль (уже зашифрованный функцией) пишется как временный; рабочий пароль базы (если был) не трогается до проверки (finish).
create or replace function public.onec_enroll_claim(p_hash text, p_base text, p_login text, p_ct text, p_iv text, p_kid text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e private.onec_enroll;
begin
  update private.onec_enroll set claimed_at = now(), step = 'claimed', opened_at = coalesce(opened_at, now()), error_text = null
   where code_hash = p_hash and claimed_at is null and step in ('new','opened','not_admin','error') and expires_at > now() and base = p_base
  returning * into e;
  if e.id is null then return jsonb_build_object('ok', false); end if;
  insert into private.onec_cred as c (base, login, tmp_ct, tmp_iv, tmp_kid, tmp_at, tmp_login, status)
  values (p_base, p_login, decode(p_ct, 'base64'), decode(p_iv, 'base64'), p_kid, now(), p_login, 'tmp')
  on conflict (base) do update set tmp_ct = excluded.tmp_ct, tmp_iv = excluded.tmp_iv, tmp_kid = excluded.tmp_kid, tmp_at = now(), tmp_login = excluded.tmp_login,
    status = case when c.status = 'ok' then 'ok' else 'tmp' end;
  return jsonb_build_object('ok', true, 'company_id', e.company_id);
end $$;

-- временный пароль для проверки сервером (finish): только пока код в шаге claimed/error и выдан не позже 30 минут назад
create or replace function public.onec_enroll_tmp(p_hash text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('base', c.base, 'login', coalesce(c.tmp_login, c.login), 'ct', encode(c.tmp_ct, 'base64'), 'iv', encode(c.tmp_iv, 'base64'), 'kid', c.tmp_kid)
  from private.onec_enroll e join private.onec_cred c on c.base = e.base
  where e.code_hash = p_hash and e.step in ('claimed','error') and e.claimed_at > now() - interval '24 hours' and c.tmp_ct is not null;
$$;

-- итог проверки: ok — временный пароль становится рабочим паролем базы, журнал и сообщение фирмам этой базы; иначе — ошибка у кода
create or replace function public.onec_enroll_finish(p_hash text, p_ok boolean, p_error text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e private.onec_enroll; v_rep boolean;
begin
  select * into e from private.onec_enroll where code_hash = p_hash and step in ('claimed','error') and claimed_at > now() - interval '24 hours';
  if e.id is null then return jsonb_build_object('ok', false); end if;
  if not p_ok then
    update private.onec_enroll set step = 'error', error_text = left(p_error, 500) where id = e.id;
    return jsonb_build_object('ok', true);
  end if;
  select exists (select 1 from private.onec_cred where base = e.base and status = 'ok' and ct is not null) into v_rep;
  update private.onec_cred set login = coalesce(tmp_login, login), ct = tmp_ct, iv = tmp_iv, kid = tmp_kid, tmp_ct = null, tmp_iv = null, tmp_kid = null, tmp_at = null, tmp_login = null,
         status = 'ok', error_text = null, set_at = now(), set_by = e.created_by, checked_at = now()
   where base = e.base and tmp_ct is not null;
  if not found then return jsonb_build_object('ok', false); end if;
  update private.onec_enroll set step = 'ok', done_at = now(), error_text = null where id = e.id;
  insert into public.secret_log(company_id, kind, action, user_id, note)
  select co.id, 'onec', case when v_rep then 'replaced' else 'accepted' end, e.created_by, 'Пароль «Робота» 1С задан обработкой «Подключение ESEP»'
  from public.companies co where private.onec_base(co.onec_url) = e.base;
  insert into public.events (company_id, title, body, severity, status)
  select co.id, 'Роботы ESEP подключены к 1С',
         'В 1С создан пользователь «Робот» с отдельным паролем, его не знает никто из людей. Роботы ESEP работают с 1С этой фирмы.', 'info', 'new'
  from public.companies co where private.onec_base(co.onec_url) = e.base and co.archived_at is null;
  return jsonb_build_object('ok', true, 'replaced', v_rep);
end $$;

-- «Проверить ещё раз» из кабинета (замечание 2 контролёра): последний код фирмы, по которому пароль уже выдан, а проверка не прошла.
-- Временный пароль живёт до удачной проверки, нового подключения или 24 часов.
create or replace function public.onec_enroll_last(p_company uuid)
returns text language sql stable security definer set search_path = '' as $$
  select e.code_hash from private.onec_enroll e
  where e.company_id = p_company and e.step in ('claimed','error') and e.claimed_at > now() - interval '24 hours'
  order by e.created_at desc limit 1;
$$;
-- «Проверить ещё раз» с ограничением частоты (круг 2, замечание 7): не чаще раза в 30 секунд и не больше 10 в час на код —
-- каждая проверка — вход «Робота» в 1С; при блокировке после неудачных попыток частые нажатия заблокировали бы «Робота».
alter table private.onec_enroll add column if not exists recheck_at timestamptz;
alter table private.onec_enroll add column if not exists recheck_n int not null default 0;
alter table private.onec_enroll add column if not exists recheck_from timestamptz;
create or replace function public.onec_enroll_recheck(p_company uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e private.onec_enroll;
begin
  select * into e from private.onec_enroll
   where company_id = p_company and step in ('claimed','error') and claimed_at > now() - interval '24 hours'
   order by created_at desc limit 1 for update;
  if e.id is null then return jsonb_build_object('ok', false, 'error', 'Проверять нечего — нажмите «Подключить роботов ESEP» ещё раз'); end if;
  if e.recheck_at > now() - interval '30 seconds' then return jsonb_build_object('ok', false, 'error', 'Проверка уже была только что — подождите полминуты'); end if;
  if e.recheck_from > now() - interval '1 hour' and e.recheck_n >= 10 then return jsonb_build_object('ok', false, 'error', 'Слишком много проверок за час — попробуйте позже или напишите в ESEP'); end if;
  update private.onec_enroll set recheck_at = now(),
    recheck_n = case when recheck_from > now() - interval '1 hour' then recheck_n + 1 else 1 end,
    recheck_from = case when recheck_from > now() - interval '1 hour' then recheck_from else now() end
   where id = e.id;
  return jsonb_build_object('ok', true, 'hash', e.code_hash);
end $$;
revoke all on function public.onec_enroll_recheck(uuid) from public, anon, authenticated;
grant execute on function public.onec_enroll_recheck(uuid) to service_role;
-- замечание к рабочему паролю базы (пароль принят, но, например, нет права OData) — видно в статусе
create or replace function public.onec_cred_warn(p_base text, p_text text)
returns void language sql security definer set search_path = '' as $$
  update private.onec_cred set error_text = left(p_text, 500) where base = p_base and status = 'ok';
$$;
-- onec_cred_put (пароль задан администратором): дочищает и новые временные поля
create or replace function public.onec_cred_put(p_base text, p_login text, p_ct text, p_iv text, p_kid text, p_by uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_rep boolean;
begin
  if p_base is null or p_base is distinct from private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес базы не https или не нормализован'); end if;
  if coalesce(p_login, '') = '' or coalesce(p_ct, '') = '' or coalesce(p_iv, '') = '' then return jsonb_build_object('ok', false, 'error', 'Нет логина или пароля'); end if;
  select exists (select 1 from private.onec_cred where base = p_base and status = 'ok') into v_rep;
  insert into private.onec_cred as c (base, login, ct, iv, kid, tmp_ct, tmp_iv, status, error_text, set_at, set_by, checked_at)
  values (p_base, p_login, decode(p_ct, 'base64'), decode(p_iv, 'base64'), p_kid, null, null, 'ok', null, now(), p_by, now())
  on conflict (base) do update set login = excluded.login, ct = excluded.ct, iv = excluded.iv, kid = excluded.kid,
    tmp_ct = null, tmp_iv = null, tmp_kid = null, tmp_at = null, tmp_login = null, status = 'ok', error_text = null, set_at = now(), set_by = excluded.set_by, checked_at = now();
  insert into public.secret_log(company_id, kind, action, user_id, note)
  select co.id, 'onec', case when v_rep then 'replaced' else 'accepted' end, p_by, 'Пароль «Робота» 1С задан'
  from public.companies co where private.onec_base(co.onec_url) = p_base;
  return jsonb_build_object('ok', true, 'replaced', v_rep);
end $$;
revoke all on function public.onec_enroll_last(uuid) from public, anon, authenticated;
revoke all on function public.onec_cred_warn(text, text) from public, anon, authenticated;
grant execute on function public.onec_enroll_last(uuid) to service_role;
grant execute on function public.onec_cred_warn(text, text) to service_role;
revoke all on function public.onec_enroll_start(uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function public.onec_enroll_get(text) from public, anon, authenticated;
revoke all on function public.onec_enroll_report(text, text, text, jsonb) from public, anon, authenticated;
revoke all on function public.onec_enroll_claim(text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.onec_enroll_tmp(text) from public, anon, authenticated;
revoke all on function public.onec_enroll_finish(text, boolean, text) from public, anon, authenticated;
grant execute on function public.onec_enroll_start(uuid, uuid, text, text) to service_role;
grant execute on function public.onec_enroll_get(text) to service_role;
grant execute on function public.onec_enroll_report(text, text, text, jsonb) to service_role;
grant execute on function public.onec_enroll_claim(text, text, text, text, text, text) to service_role;
grant execute on function public.onec_enroll_tmp(text) to service_role;
grant execute on function public.onec_enroll_finish(text, boolean, text) to service_role;

-- ---------- статус для кабинета: без пароля и без маски ----------
-- видят все участники фирмы (руководитель и оператор 1С — только статус) и администратор ESEP; can_connect — у кого кнопка «Подключить»
-- status: none — не подключён; common — работает на общем пароле (связь есть, своего пароля нет); tmp; ok; error; not_https.
create or replace function public.onec_cred_status(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_url text; v_chk jsonb; v_base text; c private.onec_cred; v_name text; e private.onec_enroll; v_enr jsonb; v_st text;
begin
  if auth.uid() is null or not (private.is_admin() or private.is_member(p_company)) then return null; end if;
  select onec_url, onec_check into v_url, v_chk from public.companies where id = p_company;
  select * into e from private.onec_enroll where company_id = p_company order by created_at desc limit 1;
  if e.id is not null then
    v_enr := jsonb_build_object('step', e.step, 'created_at', e.created_at, 'expires_at', e.expires_at, 'opened_at', e.opened_at,
      'claimed_at', e.claimed_at, 'done_at', e.done_at, 'error_text', e.error_text, 'info', e.info,
      'stale', (e.step in ('new','opened','not_admin') and e.expires_at < now()) or (e.step in ('claimed','error') and e.claimed_at < now() - interval '24 hours'),
      'can_recheck', e.step in ('claimed','error') and e.claimed_at > now() - interval '24 hours');
  end if;
  if v_url is null then return jsonb_build_object('status', 'none', 'can_connect', false, 'enroll', v_enr); end if;
  v_base := private.onec_base(v_url);
  if v_base is null then return jsonb_build_object('status', 'not_https', 'can_connect', false, 'enroll', v_enr); end if;
  select * into c from private.onec_cred where base = v_base;
  v_st := case when c.base is not null and c.status = 'ok' then 'ok'
               when coalesce((v_chk->>'ok')::boolean, false) then 'common'
               when c.base is not null then c.status else 'none' end;
  if c.set_by is not null then select full_name into v_name from public.profiles where id = c.set_by; end if;
  return jsonb_build_object('status', v_st, 'set_at', c.set_at, 'set_by_name', v_name, 'checked_at', c.checked_at, 'error_text', c.error_text,
    'can_connect', private.is_admin() or public.firm_can(p_company, 'req_edit'), 'enroll', v_enr,
    'base_path', substr(v_base, 9));
end $$;
revoke all on function public.onec_cred_status(uuid) from public, anon;
grant execute on function public.onec_cred_status(uuid) to authenticated;

-- ---------- «Управление» → «Доступ к 1С» → «Пароли «Робота»» (только администратор) ----------
create or replace function public.onec_cred_admin()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((
    select jsonb_agg(x order by x->>'base') from (
      select jsonb_build_object('base', b.base, 'status', coalesce(c.status, case when b.common then 'common' else 'none' end),
        'set_at', c.set_at, 'firms', b.firms,
        'enroll', (select jsonb_build_object('step', e.step, 'at', e.created_at, 'error_text', e.error_text)
                     from private.onec_enroll e where e.base = b.base order by e.created_at desc limit 1)) x
      from (select private.onec_base(co.onec_url) base, bool_or(coalesce((co.onec_check->>'ok')::boolean, false)) common,
                   jsonb_agg(jsonb_build_object('id', co.id, 'name', co.name) order by co.name) firms
              from public.companies co where co.archived_at is null and private.onec_base(co.onec_url) is not null group by 1) b
      left join private.onec_cred c on c.base = b.base) t), '[]'::jsonb);
end $$;
revoke all on function public.onec_cred_admin() from public, anon;
grant execute on function public.onec_cred_admin() to authenticated;

-- ---------- смена адреса 1С на базу, к которой уже подключён «Робот» (замечание 5 контролёра) ----------
-- Пароль привязан к базе: фирма, вписавшая адрес чужой подключённой базы, работала бы с её паролем.
-- Поэтому пользователь может поставить такой адрес, только если он владелец/главбух/сопровождение всех фирм этой базы; иначе — администратор ESEP.
create or replace function private.onec_url_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_base text;
begin
  if auth.uid() is null or private.is_admin() then return new; end if;   -- сервер и администратор ESEP
  v_base := private.onec_base(new.onec_url);
  if v_base is null then return new; end if;
  if tg_op = 'UPDATE' and v_base is not distinct from private.onec_base(old.onec_url) then return new; end if;
  if exists (select 1 from private.onec_cred where base = v_base and status = 'ok')
     and exists (select 1 from public.companies co
                  where co.id <> new.id and private.onec_base(co.onec_url) = v_base
                    and not exists (select 1 from public.memberships m where m.company_id = co.id and m.user_id = auth.uid() and public.role_can(m.role::text, 'req_edit'))) then
    raise exception 'Эта 1С уже подключена к роботам ESEP у другой фирмы. Поставить такой адрес может администратор ESEP — напишите в ESEP.';
  end if;
  return new;
end $$;
do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'companies_onec_url_guard' and tgrelid = 'public.companies'::regclass) then
    create trigger companies_onec_url_guard before insert or update of onec_url on public.companies
      for each row execute function private.onec_url_guard();
  end if;
end $$;
