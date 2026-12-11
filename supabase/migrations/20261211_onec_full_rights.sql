-- Полные права «Робота» в 1С для «Диагностики поступлений и реализаций» (docs/tasks/2026-12-11-prava-robota-diagnostika.md, решение Жанны 11.12.2026).
-- Если у любой действующей фирмы с этой базой 1С включена «Диагностика поступлений и реализаций», обработка «Подключение ESEP» даёт «Роботу»
-- профиль «Администратор» (полные права); иначе — как раньше, «Бухгалтер» + «Робот ESEP». Правило — одно, здесь (onec_base_needs_full):
-- его спрашивают сервер (onec-enroll: plan / claim / проверка) и кабинет (статус, «Требует решения», «Управление»).
-- Уже подключённые базы: full_rights = null («неизвестно») — у баз с «Диагностикой» кабинет подсказывает «Подключить заново» (ответ Жанны 11.12.2026).
-- Идемпотентно, без DROP.

-- что получил «Робот» при последнем подключении: true — «Администратор» есть, false — нет, null — неизвестно (подключено до 11.12.2026 или администратором)
alter table private.onec_cred add column if not exists full_rights boolean;
-- откуда известно: epf — отчёт обработки (её список профилей), manual — способ «вручную» (со слов пользователя: OData права не показывает)
alter table private.onec_cred add column if not exists full_src text;

-- нужны ли «Роботу» этой базы полные права: у любой не архивной фирмы с этой базой включена активная «Диагностика поступлений и реализаций»
-- (включена — enabled, в том числе пока робот настраивается: подключение 1С обычно и делают при настройке)
create or replace function private.onec_base_needs_full(p_base text)
returns boolean language sql stable security definer set search_path = '' as $$
  select p_base is not null and exists (
    select 1 from public.companies co
      join public.company_robots cr on cr.company_id = co.id and cr.enabled
      join public.robots r on r.id = cr.robot_id and r.code = 'esf_diagnostics' and r.is_active
    where co.archived_at is null and private.onec_base(co.onec_url) = p_base);
$$;
revoke all on function private.onec_base_needs_full(text) from public, anon, authenticated;

-- ---------- сервер (только service role) ----------
-- по коду подключения: нужны ли полные права базе кода; live — код ещё можно забрать (claim), info — сохранённый отчёт обработки
create or replace function public.onec_enroll_need_full(p_hash text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('need', private.onec_base_needs_full(e.base), 'base', e.base,
    'live', e.claimed_at is null and e.step in ('new','opened','not_admin','error') and e.expires_at > now(), 'info', e.info)
  from private.onec_enroll e where e.code_hash = p_hash and e.step not in ('cancelled');
$$;
revoke all on function public.onec_enroll_need_full(text) from public, anon, authenticated;
grant execute on function public.onec_enroll_need_full(text) to service_role;

-- отметка о правах «Робота» после удачной проверки нового пароля (onec-enroll, verify)
create or replace function public.onec_cred_full(p_base text, p_full boolean, p_src text)
returns void language sql security definer set search_path = '' as $$
  update private.onec_cred set full_rights = p_full, full_src = case when p_full is null then null else left(p_src, 20) end
   where base = p_base and status = 'ok';
$$;
revoke all on function public.onec_cred_full(text, boolean, text) from public, anon, authenticated;
grant execute on function public.onec_cred_full(text, boolean, text) to service_role;

-- ---------- статус для кабинета: плюс need_full (нужны полные права) и full_rights / full_src (что получил «Робот») ----------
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
    'base_path', substr(v_base, 9),
    'need_full', private.onec_base_needs_full(v_base), 'full_rights', case when c.status = 'ok' then c.full_rights end,
    'full_src', case when c.status = 'ok' then c.full_src end);
end $$;
revoke all on function public.onec_cred_status(uuid) from public, anon;
grant execute on function public.onec_cred_status(uuid) to authenticated;

-- ---------- «Главная» → «Требует решения»: мои фирмы (право менять реквизиты), где «Роботу» нужны полные права, а их нет или неизвестно ----------
-- только базы со своим паролем «Робота» (status ok): не подключённые и на общем пароле подключают и так, «Подключить роботов ESEP»
create or replace function public.my_onec_full_need()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', co.id, 'name', co.name) order by co.name), '[]'::jsonb)
  from public.companies co
    join public.memberships m on m.company_id = co.id and m.user_id = auth.uid() and public.role_can(m.role::text, 'req_edit')
    join private.onec_cred c on c.base = private.onec_base(co.onec_url) and c.status = 'ok'
  where auth.uid() is not null and co.archived_at is null and c.full_rights is not true and private.onec_base_needs_full(c.base);
$$;
revoke all on function public.my_onec_full_need() from public, anon;
grant execute on function public.my_onec_full_need() to authenticated;

-- ---------- «Управление» → «Доступ к 1С» → «Пароли «Робота»»: плюс права «Робота» (full: true/false/null, full_src, need_full) ----------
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
                   'wait_error', (select i.error_text from private.onec_vault_inbox i where i.base = b.base and i.status in ('wait','taken') and i.error_code is not null)) end,
        'full', case when c.status = 'ok' then c.full_rights end, 'full_src', case when c.status = 'ok' then c.full_src end,
        'need_full', private.onec_base_needs_full(b.base)) x
      from (select private.onec_base(co.onec_url) base, bool_or(coalesce((co.onec_check->>'ok')::boolean, false)) common,
                   jsonb_agg(jsonb_build_object('id', co.id, 'name', co.name) order by co.name) firms
              from public.companies co where co.archived_at is null and private.onec_base(co.onec_url) is not null group by 1) b
      left join private.onec_cred c on c.base = b.base) t), '[]'::jsonb);
end $$;
revoke all on function public.onec_cred_admin() from public, anon;
grant execute on function public.onec_cred_admin() to authenticated;
