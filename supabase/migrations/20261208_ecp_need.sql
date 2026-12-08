-- Напоминание загрузить ключ ЭЦП — у фирм, где подключены роботы, которым он нужен
-- (карточка docs/tasks/2026-12-08-ecp-napominanie.md, вариант 1; ответы Жанны 08.12.2026 17:50).
--   • companies.ecp_vault_at — когда компьютер ESEP последний раз видел ключ фирмы в хранилище (vault-sync.ps1 → robot-api vault_report;
--     только БИН и время, без паролей и путей). Пишет только service role; из кабинета не меняется (триггер guard_ecp_vault).
--   • Роботы с ЭЦП: «Мониторинг кабинета налогоплательщика», «Статистика», «Диагностика поступлений и реализаций» (Жанна: «вроде все»).
--     Правило — одно место, private.ecp_robots: needs_access пересекается с {tax_cabinet, stat_cabinet, esf} или код esf_diagnostics
--     (у неё в каталоге needs_access = {1c}; каталог не трогаем — иначе поменяется «Для работы нужно» и готовность доступов).
--   • Робот считается, как только подключён и включён (enabled), в том числе ждёт настройки и пробный (решение Жанны 08.12.2026).
--   • Ключ есть: firm_secrets.ecp в статусе wait / ok / check, или ecp_vault_at, или eds_checked_at за 45 дней.
--   • Закрывающиеся (в КНП ликвидация, прекращение, снятие с учёта) — не напоминаем. Приостановленные — напоминаем
--     («Мониторинг КН» и «Статистика» работают всегда; остальные — пока пользователь их не выключил).
--   • Пока компьютер ESEP не прислал отчёт о ключах за последние 2 суток — напоминаний нет (защита от ложной волны при выпуске).
-- Повторяемо: add column if not exists, create or replace (новые функции), drop trigger if exists + create.

alter table public.companies add column if not exists ecp_vault_at timestamptz;

-- ecp_vault_at из кабинета не меняется: только service role (robot-api) и функции базы
create or replace function private.guard_ecp_vault()
returns trigger language plpgsql set search_path = '' as $$
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then
    if tg_op = 'INSERT' then new.ecp_vault_at := null; else new.ecp_vault_at := old.ecp_vault_at; end if;
  end if;
  return new;
end $$;
drop trigger if exists guard_ecp_vault on public.companies;
create trigger guard_ecp_vault before insert or update on public.companies for each row execute function private.guard_ecp_vault();

-- одно правило «роботу нужен ключ ЭЦП» (код и доступы каталога)
create or replace function private.robot_needs_ecp(p_code text, p_access text[])
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(p_access, '{}'::text[]) && array['tax_cabinet', 'stat_cabinet', 'esf']::text[] or p_code = 'esf_diagnostics';
$$;

-- коды действующих роботов, которым нужен ключ ЭЦП — для кабинета («Для работы нужно: … ключ ЭЦП (для ИС ЭСФ)», только информация)
create or replace function public.ecp_robot_codes()
returns text[] language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(r.code order by r.sort_order), '{}'::text[]) from public.robots r where r.is_active and private.robot_needs_ecp(r.code, r.needs_access);
$$;

-- подключённые и включённые роботы фирмы, которые входят по ЭЦП: [{code, name}] по порядку каталога
create or replace function private.ecp_robots(p_company uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('code', r.code, 'name', r.name) order by r.sort_order, r.name), '[]'::jsonb)
  from public.company_robots cr join public.robots r on r.id = cr.robot_id
  where cr.company_id = p_company and cr.enabled and r.is_active
    and private.robot_needs_ecp(r.code, r.needs_access);
$$;

-- ключ ЭЦП у ESEP есть (загружен через кабинет, лежит в хранилище или робот недавно прочитал его срок)
create or replace function private.ecp_known(p_company uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.firm_secrets s where s.company_id = p_company and s.kind = 'ecp' and s.status in ('wait', 'ok', 'check'))
      or exists (select 1 from public.companies c where c.id = p_company
                 and (c.ecp_vault_at is not null or c.eds_checked_at > now() - interval '45 days'));
$$;

-- фирма закрывается: в КНП (kgd_card.status) текущая строка «ликвидация / прекращение / закрыт / снят» — как knpState в кабинете
create or replace function private.ecp_closing(p_company uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.companies c,
      jsonb_array_elements(case when jsonb_typeof(c.kgd_card->'status') = 'array' then c.kgd_card->'status' else '[]'::jsonb end) x
    where c.id = p_company
      and coalesce(x->>'name', '') ~* '(статус|ликвидац)'
      and coalesce(x->>'value', '') ~* '(ликвидац|прекращ|закрыт|снят)'
      -- срок «по» прошёл — строка уже не текущая; сравнение строкой (кривая дата вроде 2026-02-30 функцию не роняет)
      and not (coalesce(x->>'to', '') ~ '^\d{4}-\d{2}-\d{2}$' and (x->>'to') <= to_char(now() at time zone 'Asia/Almaty', 'YYYY-MM-DD')));
$$;

-- компьютер ESEP прислал отчёт о ключах в хранилище за последние 2 суток
create or replace function private.ecp_vault_live()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((select max(ecp_vault_at) from public.companies) > now() - interval '2 days', false);
$$;

revoke all on function private.robot_needs_ecp(text, text[]) from public, anon, authenticated;
revoke all on function public.ecp_robot_codes() from public, anon;
grant execute on function public.ecp_robot_codes() to authenticated;
revoke all on function private.ecp_robots(uuid) from public, anon, authenticated;
revoke all on function private.ecp_known(uuid) from public, anon, authenticated;
revoke all on function private.ecp_closing(uuid) from public, anon, authenticated;
revoke all on function private.ecp_vault_live() from public, anon, authenticated;

-- «Требует решения»: мои фирмы (право менять реквизиты), где роботам нужен ключ ЭЦП, а его нет
create or replace function public.my_ecp_missing()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not private.ecp_vault_live() then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('company_id', q.id, 'name', q.name, 'robots', q.robots, 'suspended', q.susp) order by q.name)
    from (select c.id, c.name, private.ecp_robots(c.id) robots,
                 -- приостановлена с учётом срока «до» (как fgSuspended в кабинете)
                 coalesce(c.reports_suspended, false) and (c.reports_suspended_until is null
                   or c.reports_suspended_until >= (now() at time zone 'Asia/Almaty')::date) susp
            from public.companies c
           where c.archived_at is null
             and exists (select 1 from public.memberships m where m.company_id = c.id and m.user_id = auth.uid())
             and public.firm_can(c.id, 'req_edit')) q
   where jsonb_array_length(q.robots) > 0 and not private.ecp_known(q.id) and not private.ecp_closing(q.id)), '[]'::jsonb);
end $$;
revoke all on function public.my_ecp_missing() from public, anon;
grant execute on function public.my_ecp_missing() to authenticated;

-- одна фирма — для страницы робота, блока «ЭЦП» и окна пробного периода (любой участник фирмы; без секретов: да/нет, дата, роботы)
create or replace function public.firm_ecp_state(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_rb jsonb; v_known boolean; v_live boolean; v_close boolean;
begin
  if auth.uid() is null or not exists (select 1 from public.memberships where company_id = p_company and user_id = auth.uid()) then
    return null;
  end if;
  v_rb := private.ecp_robots(p_company); v_known := private.ecp_known(p_company);
  v_live := private.ecp_vault_live(); v_close := private.ecp_closing(p_company);
  return jsonb_build_object('robots', v_rb, 'known', v_known,
    'vault_at', (select ecp_vault_at from public.companies where id = p_company),
    'closing', v_close, 'can_edit', public.firm_can(p_company, 'req_edit'),
    'need', jsonb_array_length(v_rb) > 0 and not v_known and v_live and not v_close
            and exists (select 1 from public.companies where id = p_company and archived_at is null));
end $$;
revoke all on function public.firm_ecp_state(uuid) from public, anon;
grant execute on function public.firm_ecp_state(uuid) to authenticated;

-- «Управление → Ошибки»: нет ключа ЭЦП у N фирм (только администратор ESEP; защита «нет отчёта» здесь не действует — показываем дату отчёта)
create or replace function public.admin_ecp_missing()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'vault_last', (select max(ecp_vault_at) from public.companies),
    'firms', coalesce((select jsonb_agg(jsonb_build_object('company_id', q.id, 'name', q.name, 'robots', q.robots) order by q.name)
      from (select c.id, c.name, private.ecp_robots(c.id) robots from public.companies c where c.archived_at is null) q
     where jsonb_array_length(q.robots) > 0 and not private.ecp_known(q.id) and not private.ecp_closing(q.id)), '[]'::jsonb));
end $$;
revoke all on function public.admin_ecp_missing() from public, anon;
grant execute on function public.admin_ecp_missing() to authenticated;

-- компьютер ESEP (robot-api vault_report, только service role): у этих БИН ключ есть в хранилище → ecp_vault_at = now()
create or replace function public.vault_report(p_bins text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  update public.companies set ecp_vault_at = now()
   where archived_at is null and bin = any(coalesce(p_bins, '{}'::text[]));
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'marked', n);
end $$;
revoke all on function public.vault_report(text[]) from public, anon, authenticated;
grant execute on function public.vault_report(text[]) to service_role;
