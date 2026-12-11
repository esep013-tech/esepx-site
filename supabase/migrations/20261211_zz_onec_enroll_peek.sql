-- Подключение 1С в один шаг (docs/tasks/2026-12-11-podkl-odin-shag.md), доработка по проверке контролёра 11.12.2026.
-- 1) Второй лимит кодов: не больше 30 любых кодов в час на фирму (и не открытые), кроме уже действующего «10 дошедших до 1С в час».
--    Администратора ESEP (platform_admins) лимиты не касаются. Остальная логика — как в 20261211_zz_onec_enroll_parallel_limit.sql.
-- 2) peek — помощник ESEP (esep-open-1c.js) до запуска 1С спрашивает сервер: код живой (new/opened/not_admin, не истёк, пароль не выдан)
--    и выдан именно на этот адрес базы? Ответ только да/нет, код не тратится. Без входа в кабинет, поэтому лимиты:
--    не больше 20 проверок за 10 минут с одного IP (в базе — только sha256 IP, одна строка на IP) и не больше 10 проверок на один код.
-- Имя файла идёт после 20261211_zz_onec_enroll_parallel_limit.sql (LC_ALL=C). Идемпотентно: create or replace, if not exists.

create or replace function public.onec_enroll_start(p_company uuid, p_user uuid, p_hash text, p_base text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_n int; v_all int; v_exp timestamptz := now() + interval '30 minutes';
begin
  if p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false, 'error', 'Неверный код'); end if;
  if p_base is null or p_base is distinct from private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес 1С записан неверно'); end if;
  if p_user is null or not exists (select 1 from public.platform_admins where user_id = p_user) then
    select count(*) filter (where opened_at is not null or claimed_at is not null), count(*) into v_n, v_all
      from private.onec_enroll
     where company_id = p_company and created_at > now() - interval '1 hour';
    if v_n >= 10 or v_all >= 30 then return jsonb_build_object('ok', false, 'error', 'Слишком много попыток подключения за час — попробуйте позже'); end if;
  end if;
  if p_user is not null and not exists (select 1 from public.platform_admins where user_id = p_user)
     and exists (select 1 from public.companies co
                  where co.archived_at is null and private.onec_base(co.onec_url) = p_base
                    and not exists (select 1 from public.memberships m where m.company_id = co.id and m.user_id = p_user and public.role_can(m.role::text, 'req_edit'))) then
    return jsonb_build_object('ok', false, 'error', 'Эту 1С используют и другие фирмы — подключить её может администратор ESEP. Напишите в ESEP.');
  end if;
  -- выданные, но не использованные коды остаются живыми (их мог унести скачанный помощник или открытая ссылка)
  update private.onec_enroll set step = 'cancelled'
   where base = p_base and step in ('claimed','error');
  insert into private.onec_enroll (code_hash, company_id, base, created_by, expires_at) values (p_hash, p_company, p_base, p_user, v_exp);
  return jsonb_build_object('ok', true, 'expires_at', v_exp);
end $$;

-- сколько раз помощник проверял код (лимит 10 на код)
alter table private.onec_enroll add column if not exists peeks int not null default 0;

-- проверки помощника по IP: одна строка на IP (только sha256 IP) — начало окна 10 минут и сколько проверок в нём
create table if not exists private.onec_peek_rate (
  ip_hash text primary key,
  win_at timestamptz not null default now(),
  n int not null default 0
);
alter table private.onec_peek_rate enable row level security;
revoke all on private.onec_peek_rate from public, anon, authenticated;

-- ok = true только если код живой и выдан на этот адрес; иначе false (без причины). Лимит превышен — тоже false.
create or replace function public.onec_enroll_peek(p_hash text, p_base text, p_ip_hash text)
returns boolean language plpgsql security definer set search_path = '' as $$
declare v_n int; v_ok boolean := false;
begin
  if p_hash !~ '^[0-9a-f]{64}$' or p_base is null or (p_ip_hash is not null and p_ip_hash !~ '^[0-9a-f]{64}$') then return false; end if;
  -- IP не определён (p_ip_hash null) — без общего счётчика, только лимит на код
  if p_ip_hash is not null then
    insert into private.onec_peek_rate as r (ip_hash, win_at, n) values (p_ip_hash, now(), 1)
    on conflict (ip_hash) do update
       set win_at = case when r.win_at < now() - interval '10 minutes' then now() else r.win_at end,
           n = case when r.win_at < now() - interval '10 minutes' then 1 else r.n + 1 end
    returning r.n into v_n;
    if v_n > 20 then return false; end if;
  end if;
  update private.onec_enroll e set peeks = e.peeks + 1
   where e.code_hash = p_hash and e.peeks < 10
     and e.step in ('new','opened','not_admin') and e.claimed_at is null and e.expires_at > now()
     and lower(e.base) = lower(p_base)
  returning true into v_ok;
  return coalesce(v_ok, false);
end $$;
revoke all on function public.onec_enroll_peek(text, text, text) from public, anon, authenticated;
grant execute on function public.onec_enroll_peek(text, text, text) to service_role;
