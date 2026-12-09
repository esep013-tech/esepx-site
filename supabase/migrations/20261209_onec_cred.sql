-- Отдельный пароль пользователя «Робот» у каждой базы 1С — этап 1: хранилище (docs/tasks/2026-12-09-parol-robota-1c.md, решения Жанны 09.12.2026).
-- Пароль хранится зашифрованным (AES-256-GCM, AAD = адрес базы + логин); ключ ONEC_KEY — только в окружении функций, в базе его нет.
-- Таблица закрыта: читают и пишут только серверные функции (service role) через onec_cred_get / onec_cred_put.
-- Пользователи видят только статус (onec_cred_status) — без пароля и без маски. Пользователь изменений пока не видит (кабинет — этап 2).
-- Журнал — public.secret_log, kind = 'onec', действия из уже разрешённых ('accepted' — задан, 'replaced' — заменён, 'error'). Пароли в журнал не пишутся.

-- адрес базы: https, хост в нижнем регистре без :443, путь как есть, без «#…» и «/» на конце; не https — null. Повторяет onecBase в _shared/onec_auth.ts.
create or replace function private.onec_base(p_url text)
returns text language plpgsql immutable set search_path = '' as $$
declare u text; m text[];
begin
  u := regexp_replace(regexp_replace(btrim(coalesce(p_url, '')), '#.*$', ''), '/+$', '');
  m := regexp_match(u, '^[hH][tT][tT][pP][sS]://([^/?#@[:space:]]+)(/[^?#[:space:]]*)?$');
  if m is null then return null; end if;
  return 'https://' || regexp_replace(lower(m[1]), ':443$', '') || regexp_replace(coalesce(m[2], ''), '/+$', '');
end $$;

create table if not exists private.onec_cred (
  base text primary key,                       -- нормализованный адрес базы (private.onec_base)
  login text not null default 'Робот',
  ct bytea, iv bytea, kid text,                -- постоянный пароль: шифротекст, вектор, отпечаток ключа
  tmp_ct bytea, tmp_iv bytea,                  -- временный пароль до первого входа ESEP (этап 2–3); после смены — null
  status text not null default 'tmp' check (status in ('tmp','ok','error','common')),
  error_text text,
  set_at timestamptz, set_by uuid, checked_at timestamptz
);
alter table private.onec_cred enable row level security;
revoke all on private.onec_cred from public, anon, authenticated;

-- ---------- сервер (только service role) ----------
-- пароль базы для функций; плюс выключатель общего пароля (private.settings onec_common_off = 'true')
create or replace function public.onec_cred_get(p_base text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare c private.onec_cred; v_off boolean;
begin
  select coalesce((select v from private.settings where k = 'onec_common_off'), 'false') = 'true' into v_off;
  select * into c from private.onec_cred where base = p_base;
  if c.base is null then return jsonb_build_object('status', null, 'common_off', v_off); end if;
  return jsonb_build_object('status', c.status, 'login', c.login, 'kid', c.kid, 'common_off', v_off,
    'ct', case when c.status = 'ok' then encode(c.ct, 'base64') end,
    'iv', case when c.status = 'ok' then encode(c.iv, 'base64') end);
end $$;

-- сохранить постоянный пароль (уже зашифрованный функцией); статус ok, временный стирается
create or replace function public.onec_cred_put(p_base text, p_login text, p_ct text, p_iv text, p_kid text, p_by uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_rep boolean;
begin
  if p_base is null or p_base <> private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес базы не https или не нормализован'); end if;
  if coalesce(p_login, '') = '' or coalesce(p_ct, '') = '' or coalesce(p_iv, '') = '' then return jsonb_build_object('ok', false, 'error', 'Нет логина или пароля'); end if;
  select exists (select 1 from private.onec_cred where base = p_base and status = 'ok') into v_rep;
  insert into private.onec_cred as c (base, login, ct, iv, kid, tmp_ct, tmp_iv, status, error_text, set_at, set_by, checked_at)
  values (p_base, p_login, decode(p_ct, 'base64'), decode(p_iv, 'base64'), p_kid, null, null, 'ok', null, now(), p_by, now())
  on conflict (base) do update set login = excluded.login, ct = excluded.ct, iv = excluded.iv, kid = excluded.kid,
    tmp_ct = null, tmp_iv = null, status = 'ok', error_text = null, set_at = now(), set_by = excluded.set_by, checked_at = now();
  insert into public.secret_log(company_id, kind, action, user_id, note)
  select co.id, 'onec', case when v_rep then 'replaced' else 'accepted' end, p_by, 'Пароль «Робота» 1С задан'
  from public.companies co where private.onec_base(co.onec_url) = p_base;
  return jsonb_build_object('ok', true, 'replaced', v_rep);
end $$;

revoke all on function public.onec_cred_get(text) from public, anon, authenticated;
revoke all on function public.onec_cred_put(text, text, text, text, text, uuid) from public, anon, authenticated;
grant execute on function public.onec_cred_get(text) to service_role;
grant execute on function public.onec_cred_put(text, text, text, text, text, uuid) to service_role;

-- ---------- статус для кабинета (этап 2): без пароля и без маски ----------
-- видят участники фирмы с правом req_edit (владелец, главный бухгалтер, сопровождение) и администратор ESEP; остальным — null
create or replace function public.onec_cred_status(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_url text; v_base text; c private.onec_cred; v_name text;
begin
  if auth.uid() is null or not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then return null; end if;
  select onec_url into v_url from public.companies where id = p_company;
  if v_url is null then return jsonb_build_object('status', 'none'); end if;
  v_base := private.onec_base(v_url);
  if v_base is null then return jsonb_build_object('status', 'not_https'); end if;
  select * into c from private.onec_cred where base = v_base;
  if c.base is null then return jsonb_build_object('status', 'none'); end if;
  select full_name into v_name from public.profiles where id = c.set_by;
  return jsonb_build_object('status', c.status, 'set_at', c.set_at, 'set_by_name', v_name, 'checked_at', c.checked_at, 'error_text', c.error_text);
end $$;
revoke all on function public.onec_cred_status(uuid) from public, anon;
grant execute on function public.onec_cred_status(uuid) to authenticated;
