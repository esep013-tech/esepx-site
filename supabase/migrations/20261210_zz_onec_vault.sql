-- Пароль «Робота» 1С — копия в хранилище ESEP (Vaultwarden на компьютере ESEP), часть А карточки docs/tasks/2026-12-10-robot-v-vault-i-kopii.md
-- (решения Жанны 10.12.2026). Сервер, когда пароль базы стал рабочим, шифрует его открытым ключом компьютера ESEP (тот же ключ и формат,
-- что у почтового ящика ЭЦП: RSA-OAEP SHA-256 + AES-256-GCM, AAD = onec|<база>|<kid>) и кладёт конверт сюда — одна строка на базу.
-- Компьютер ESEP (vault-inbox.ps1, ключ почтового ящика, robot-api onec_vault_take / done / error) пишет запись «1С Робот — <база>»
-- в отдельную коллекцию «1С Робот» и подтверждает; конверт стирается. Открытым текстом пароль здесь не лежит; клиентам ничего не выдаётся.
-- Файл с «zz» — после 20261210_secret_out.sql: он тоже пересоздаёт secret_log_action_check.

-- ---------- очередь конвертов на базу ----------
create table if not exists private.onec_vault_inbox (
  base text primary key,                        -- нормализованный адрес базы (private.onec_base)
  id uuid not null default gen_random_uuid(),   -- новый на каждый конверт: done/error по старому конверту новый не трогают
  kid text not null,
  env jsonb,                                    -- {v, kid, ek, iv, ct}; после приёма или окончательного отказа — null
  firms text,                                   -- названия фирм базы через запятую (несекретно, для заметки записи)
  status text not null default 'wait' check (status in ('wait','taken','done','error')),
  tries int not null default 0,
  error_code text, error_text text,
  created_at timestamptz not null default now(), taken_at timestamptz, done_at timestamptz
);
alter table private.onec_vault_inbox enable row level security;
revoke all on private.onec_vault_inbox from public, anon, authenticated;

alter table private.onec_cred add column if not exists vault_at timestamptz;   -- когда компьютер ESEP последний раз принял копию
alter table private.onec_cred add column if not exists vault_err text;         -- почему копия не ушла / не принята (без пароля)

-- журнал фирм базы: «копия пароля «Робота» принята в хранилище ESEP» (action vault_copy; пароль не пишется)
do $$ begin
  alter table public.secret_log drop constraint if exists secret_log_action_check;
  alter table public.secret_log add constraint secret_log_action_check check (action in ('upload','accepted','error','replaced','expired_wait','check_try',
    'out_request','out_approved','out_rejected','out_ready','out_downloaded','out_expired','out_cancelled','out_error','vault_copy'));
exception when others then raise notice 'secret_log_action_check не пересоздан: %', sqlerrm;
end $$;

-- ---------- сервер (только service role) ----------
-- названия фирм базы (действующие) — для заметки записи
create or replace function public.onec_vault_firms(p_base text)
returns text language sql stable security definer set search_path = '' as $$
  select string_agg(co.name, ', ' order by co.name) from public.companies co
  where co.archived_at is null and private.onec_base(co.onec_url) = p_base;
$$;

-- положить конверт: kid — только разрешённый ключ компьютера ESEP (inbox_kids); база — с рабочим паролем; новый конверт заменяет незабранный.
-- p_ct_sha (из onec_vault_need, «Отправить копии в хранилище»): конверт сделан из этого шифротекста пароля; пароль базы тем временем сменили
-- (новое подключение) — отказ stale, чтобы старый пароль не лёг поверх нового (проверка кода части А, мелочь 3). Строка базы блокируется.
create or replace function public.onec_vault_put_checked(p_base text, p_kid text, p_env jsonb, p_ct_sha text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_kids text[]; c private.onec_cred;
begin
  if p_base is null or p_base is distinct from private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес базы не https или не нормализован'); end if;
  select coalesce(array_agg(btrim(x)), '{}') into v_kids
    from unnest(string_to_array(coalesce((select st.v from private.settings st where st.k = 'inbox_kids'), ''), ',')) x where btrim(x) <> '';
  if coalesce(p_kid, '') = '' or not (p_kid = any (v_kids)) then
    update private.onec_cred set vault_err = 'ключ компьютера ESEP ' || coalesce(p_kid, '—') || ' не разрешён (inbox_kids)' where base = p_base;
    return jsonb_build_object('ok', false, 'error', 'Ключ компьютера ESEP не разрешён');
  end if;
  if p_env is null or jsonb_typeof(p_env) <> 'object' or coalesce(p_env->>'kid', '') <> p_kid
     or coalesce(p_env->>'ek', '') = '' or coalesce(p_env->>'iv', '') = '' or coalesce(p_env->>'ct', '') = '' or length(p_env::text) > 20000 then
    return jsonb_build_object('ok', false, 'error', 'Конверт неверного вида');
  end if;
  select * into c from private.onec_cred where base = p_base for update;
  if c.base is null or c.status <> 'ok' or c.ct is null then
    return jsonb_build_object('ok', false, 'error', 'У базы нет рабочего пароля «Робота»');
  end if;
  if p_ct_sha is not null and p_ct_sha <> encode(sha256(c.ct), 'hex') then
    return jsonb_build_object('ok', false, 'stale', true, 'error', 'Пароль базы уже сменён — копию нового пароля отправило подключение');
  end if;
  insert into private.onec_vault_inbox as i (base, id, kid, env, firms, status, tries, error_code, error_text, created_at, taken_at, done_at)
  values (p_base, gen_random_uuid(), p_kid, p_env, public.onec_vault_firms(p_base), 'wait', 0, null, null, now(), null, null)
  on conflict (base) do update set id = excluded.id, kid = excluded.kid, env = excluded.env, firms = excluded.firms, status = 'wait', tries = 0,
    error_code = null, error_text = null, created_at = now(), taken_at = null, done_at = null;
  update private.onec_cred set vault_err = null where base = p_base;
  return jsonb_build_object('ok', true);
end $$;
-- прежний вызов (без проверки гонки) — обёртка над onec_vault_put_checked
create or replace function public.onec_vault_put(p_base text, p_kid text, p_env jsonb)
returns jsonb language sql security definer set search_path = '' as $$
  select public.onec_vault_put_checked(p_base, p_kid, p_env, null);
$$;

-- копия не ушла (нет ключа, ошибка шифрования) — строка у базы в «Управлении», подключение 1С это не ломает
create or replace function public.onec_vault_put_error(p_base text, p_text text)
returns void language sql security definer set search_path = '' as $$
  update private.onec_cred set vault_err = left(coalesce(p_text, 'ошибка'), 300) where base = p_base;
$$;

-- «нужна копия» (одно правило для onec_vault_need, admin_onec_vault_status.missing и кнопки в «Доступ к 1С»; проверка кода части А, п. 1):
-- рабочий пароль есть, ждущего конверта нет, и копии нет, или она старше пароля (пароль сменили, новая копия не дошла), или последняя попытка с ошибкой
create or replace function private.onec_vault_needs(c private.onec_cred)
returns boolean language sql stable set search_path = '' as $$
  select c.status = 'ok' and c.ct is not null
    and (c.vault_at is null or c.vault_at < c.set_at or c.vault_err is not null)
    and not exists (select 1 from private.onec_vault_inbox i where i.base = c.base and i.status in ('wait','taken'));
$$;

-- базы, которым нужна копия, — для «Отправить копии в хранилище» (шифротекст ONEC_KEY, не пароль; ct_sha — защита от гонки с новым подключением)
create or replace function public.onec_vault_need()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('base', c.base, 'login', c.login, 'ct', encode(c.ct, 'base64'), 'iv', encode(c.iv, 'base64'), 'kid', c.kid,
      'ct_sha', encode(sha256(c.ct), 'hex')) order by c.base), '[]'::jsonb)
  from private.onec_cred c
  where private.onec_vault_needs(c);
$$;

-- компьютер ESEP забирает конверты (как inbox_take): повтор через 15 минут без ответа
create or replace function public.onec_vault_take(p_limit int default 20)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with t as (
    select i.base from private.onec_vault_inbox i
    where i.env is not null and (i.status = 'wait' or (i.status = 'taken' and i.taken_at < now() - interval '15 minutes'))
    order by i.created_at limit greatest(1, least(coalesce(p_limit, 20), 100)) for update skip locked
  ), u as (
    update private.onec_vault_inbox i set status = 'taken', taken_at = now(), tries = i.tries + 1 from t where i.base = t.base
    returning i.id, i.base, i.kid, i.env, i.firms, i.created_at
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'base', u.base, 'kid', u.kid, 'env', u.env, 'firms', u.firms) order by u.created_at), '[]'::jsonb)
    into v from u;
  return v;
end $$;

-- принято: конверт стёрт, у базы «копия в хранилище» с датой, журнал фирм базы — без пароля
create or replace function public.onec_vault_done(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.onec_vault_inbox;
begin
  select * into r from private.onec_vault_inbox where id = p_id for update;
  if r.base is null then return jsonb_build_object('ok', false, 'error', 'Конверт не найден или уже заменён новым'); end if;
  if r.status not in ('wait','taken') then return jsonb_build_object('ok', false, 'error', 'Конверт уже обработан: ' || r.status); end if;
  update private.onec_vault_inbox set status = 'done', env = null, done_at = now(), error_code = null, error_text = null where id = p_id;
  update private.onec_cred set vault_at = now(), vault_err = null where base = r.base;
  insert into public.secret_log(company_id, kind, action, note)
  select co.id, 'onec', 'vault_copy', 'Копия пароля «Робота» 1С принята в хранилище ESEP'
  from public.companies co where private.onec_base(co.onec_url) = r.base and co.archived_at is null;
  return jsonb_build_object('ok', true);
end $$;

-- не принято: bad_env (подменён, не для этой базы, чужой ключ) — окончательно, конверт стёрт; остальное — снова ждёт
create or replace function public.onec_vault_error(p_id uuid, p_code text, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.onec_vault_inbox; v_final boolean;
begin
  select * into r from private.onec_vault_inbox where id = p_id for update;
  if r.base is null then return jsonb_build_object('ok', false, 'error', 'Конверт не найден или уже заменён новым'); end if;
  if r.status not in ('wait','taken') then return jsonb_build_object('ok', false, 'error', 'Конверт уже обработан: ' || r.status); end if;
  v_final := coalesce(p_code, '') in ('bad_env');
  if v_final then
    update private.onec_vault_inbox set status = 'error', env = null, done_at = now(), error_code = p_code,
      error_text = 'конверт не расшифровался или не для этой базы' where id = p_id;
    update private.onec_cred set vault_err = 'компьютер ESEP не принял копию: конверт не расшифровался — «Отправить копии в хранилище»' where base = r.base;
  else
    update private.onec_vault_inbox set status = 'wait', taken_at = null, error_code = coalesce(nullif(p_code, ''), 'temp'),
      error_text = left(coalesce(p_text, ''), 500) where id = p_id;
  end if;
  return jsonb_build_object('ok', true, 'final', v_final);
end $$;

revoke all on function public.onec_vault_firms(text) from public, anon, authenticated;
revoke all on function public.onec_vault_put(text, text, jsonb) from public, anon, authenticated;
revoke all on function public.onec_vault_put_checked(text, text, jsonb, text) from public, anon, authenticated;
revoke all on function private.onec_vault_needs(private.onec_cred) from public, anon, authenticated;
revoke all on function public.onec_vault_put_error(text, text) from public, anon, authenticated;
revoke all on function public.onec_vault_need() from public, anon, authenticated;
revoke all on function public.onec_vault_take(int) from public, anon, authenticated;
revoke all on function public.onec_vault_done(uuid) from public, anon, authenticated;
revoke all on function public.onec_vault_error(uuid, text, text) from public, anon, authenticated;
grant execute on function public.onec_vault_firms(text) to service_role;
grant execute on function public.onec_vault_put(text, text, jsonb) to service_role;
grant execute on function public.onec_vault_put_checked(text, text, jsonb, text) to service_role;
grant execute on function public.onec_vault_put_error(text, text) to service_role;
grant execute on function public.onec_vault_need() to service_role;
grant execute on function public.onec_vault_take(int) to service_role;
grant execute on function public.onec_vault_done(uuid) to service_role;
grant execute on function public.onec_vault_error(uuid, text, text) to service_role;

-- ---------- «Управление» (только администратор, только чтение) ----------
-- «Ошибки»: копии паролей «Робота» ждут дольше 6 ч (компьютер ESEP выключен / нет связи), отказы, базы без копии
create or replace function public.admin_onec_vault_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'wait', (select count(*) from private.onec_vault_inbox where status in ('wait','taken')),
    'old', (select count(*) from private.onec_vault_inbox where status in ('wait','taken') and created_at < now() - interval '6 hours'),
    'oldest', (select min(created_at) from private.onec_vault_inbox where status in ('wait','taken')),
    'last_take', (select max(taken_at) from private.onec_vault_inbox),
    'temp_error', (select error_text from private.onec_vault_inbox where status in ('wait','taken') and error_code is not null order by created_at desc limit 1),
    'failed', (select count(*) from private.onec_cred where status = 'ok' and vault_err is not null),
    'missing', (select count(*) from private.onec_cred c where private.onec_vault_needs(c) and c.vault_err is null));   -- базы с ошибкой — в failed
end $$;
revoke all on function public.admin_onec_vault_status() from public, anon;
grant execute on function public.admin_onec_vault_status() to authenticated;

-- «Доступ к 1С» → «Пароли «Робота»»: плюс «Копия в хранилище» (vault: done + дата / wait / error + текст)
create or replace function public.onec_cred_admin()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((
    select jsonb_agg(x order by x->>'base') from (
      select jsonb_build_object('base', b.base, 'status', coalesce(c.status, case when b.common then 'common' else 'none' end),
        'set_at', c.set_at, 'firms', b.firms,
        'enroll', (select jsonb_build_object('step', e.step, 'at', e.created_at, 'error_text', e.error_text)
                     from private.onec_enroll e where e.base = b.base order by e.created_at desc limit 1),
        'vault', case when c.status = 'ok' then jsonb_build_object('at', c.vault_at, 'error', c.vault_err, 'need', private.onec_vault_needs(c), 'old', c.vault_at < c.set_at,
                   'wait', (select i.created_at from private.onec_vault_inbox i where i.base = b.base and i.status in ('wait','taken')),
                   'wait_error', (select i.error_text from private.onec_vault_inbox i where i.base = b.base and i.status in ('wait','taken') and i.error_code is not null)) end) x
      from (select private.onec_base(co.onec_url) base, bool_or(coalesce((co.onec_check->>'ok')::boolean, false)) common,
                   jsonb_agg(jsonb_build_object('id', co.id, 'name', co.name) order by co.name) firms
              from public.companies co where co.archived_at is null and private.onec_base(co.onec_url) is not null group by 1) b
      left join private.onec_cred c on c.base = b.base) t), '[]'::jsonb);
end $$;
revoke all on function public.onec_cred_admin() from public, anon;
grant execute on function public.onec_cred_admin() to authenticated;

-- ---------- текст сообщения фирмам после подключения (ответ Жанны 10.12.2026) ----------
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
         'В 1С создан пользователь «Робот» с отдельным паролем. Пароль задаёт сервер ESEP, вам и сотрудникам не показывается; копия — в защищённом хранилище ESEP. Роботы ESEP работают с 1С этой фирмы.', 'info', 'new'
  from public.companies co where private.onec_base(co.onec_url) = e.base and co.archived_at is null;
  return jsonb_build_object('ok', true, 'replaced', v_rep);
end $$;
revoke all on function public.onec_enroll_finish(text, boolean, text) from public, anon, authenticated;
grant execute on function public.onec_enroll_finish(text, boolean, text) to service_role;
