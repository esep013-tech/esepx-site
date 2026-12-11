-- «Подключить 1С заново» — одно место (карточка 2026-12-11-proverit-dostupy-odno-mesto, решения Жанны 11.12.2026):
-- по строке на базу 1С — фирмы базы, что не так простыми словами, может ли человек подключить базу сам.
-- Администратор ESEP — все базы действующих фирм; пользователь — базы своих фирм, где он меняет реквизиты (req_edit).
-- Без паролей, логинов и ИИН; пользователю — только его фирмы (остальные фирмы базы — числом).

-- итог «Проверить даты запрета» (onec-enroll daty_check) — у базы; нет проверки — причины «даты запрета» нет
alter table private.onec_cred add column if not exists daty_ok boolean;
alter table private.onec_cred add column if not exists daty_at timestamptz;

create or replace function public.onec_cred_daty(p_base text, p_ok boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  update private.onec_cred set daty_ok = p_ok, daty_at = now() where base = p_base;
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'updated', n);
end $$;
revoke all on function public.onec_cred_daty(text, boolean) from public, anon, authenticated;
grant execute on function public.onec_cred_daty(text, boolean) to service_role;

-- причины у базы: none — не подключена; common — общий пароль; tmp — подключение не завершено; cred_error — 1С не пускает «Робота»;
--   not_full / full_unknown — у «Робота» нет прав администратора / не проверены; daty — «Роботу» мешают даты запрета (по последней проверке).
-- причины у фирмы: wrong_base — БИН фирмы нет среди организаций базы; unconfirmed — фирма не подтверждена в базе;
--   esf_unknown / esf_error — профиль ИС ЭСФ «Робот» не проверен / ошибка обработки; no_user — в 1С нет пользователя ИС ЭСФ «Робот»
--   (ИС ЭСФ — только у фирм с «Диагностикой поступлений и реализаций»). Что подключением не лечится (нет ключа ЭЦП, нет пароля ИС ЭСФ) — не здесь.
create or replace function public.my_onec_reconnect()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := auth.uid(); v_adm boolean;
begin
  if v_uid is null then return '[]'::jsonb; end if;
  v_adm := private.is_admin();
  return coalesce((
    with fx as (
      select co.id, co.name, private.onec_base(co.onec_url) base, coalesce((co.onec_check->>'ok')::boolean, false) chk_ok,
             v_adm or exists (select 1 from public.memberships m where m.company_id = co.id and m.user_id = v_uid and public.role_can(m.role::text, 'req_edit')) mine,
             exists (select 1 from public.company_robots cr join public.robots r on r.id = cr.robot_id and r.code = 'esf_diagnostics'
                      where cr.company_id = co.id and cr.enabled) esf_on
        from public.companies co
       where co.archived_at is null and private.onec_base(co.onec_url) is not null),
    bx as (
      select fx.base, bool_or(fx.chk_ok) common, count(*) filter (where not fx.mine) others
        from fx group by fx.base having bool_or(fx.mine)),
    ff as (
      select fx.base, fx.id, fx.name, fx.mine, st.state,
             array_remove(array[
               case when st.state = 'wrong_base' then 'wrong_base' when st.state = 'unconfirmed' then 'unconfirmed' end,
               case when c.status = 'ok' and fx.esf_on then
                 case when coalesce(p->>'st', 'unknown') = 'unknown' then 'esf_unknown' when p->>'st' = 'error' then 'esf_error' end end,
               case when c.status = 'ok' and fx.esf_on and coalesce(p->>'st', '') in ('created', 'updated', 'ok') and i->>'st' = 'no_user' then 'no_user' end
             ], null) why
        from fx
        left join private.onec_cred c on c.base = fx.base
        left join lateral (select private.onec_firm_state(fx.id) state) st on true
        left join lateral (select case when c.status = 'ok' and fx.esf_on then private.esf_profile_st(fx.id) end p,
                                  case when c.status = 'ok' and fx.esf_on then private.esf_pass_info(fx.id) end i) z on true
       where fx.mine),
    t as (
      select bx.base, bx.others, c.daty_ok, c.daty_at,
             coalesce(c.status, case when bx.common then 'common' else 'none' end) status,
             array_remove(array[
               case coalesce(c.status, case when bx.common then 'common' else 'none' end)
                 when 'none' then 'none' when 'common' then 'common' when 'tmp' then 'tmp' when 'error' then 'cred_error' end,
               case when c.status = 'ok' and c.full_rights is false then 'not_full' when c.status = 'ok' and c.full_rights is null then 'full_unknown' end,
               case when c.status = 'ok' and c.daty_ok is false then 'daty' end
             ], null) why,
             (select jsonb_agg(jsonb_build_object('id', ff.id, 'name', ff.name, 'state', ff.state, 'why', to_jsonb(ff.why)) order by ff.name)
                from ff where ff.base = bx.base) firms,
             exists (select 1 from ff where ff.base = bx.base and cardinality(ff.why) > 0) firm_why,
             (select jsonb_build_object('step', e.step, 'at', e.created_at, 'error_text', e.error_text)
                from private.onec_enroll e where e.base = bx.base order by e.created_at desc limit 1) enroll
        from bx left join private.onec_cred c on c.base = bx.base)
    select jsonb_agg(jsonb_build_object('base', t.base, 'name', regexp_replace(t.base, '^https?://', '', 'i'), 'status', t.status,
             'why', to_jsonb(t.why), 'firms', t.firms, 'others', case when v_adm then 0 else t.others end,
             'can', v_adm or t.others = 0, 'enroll', t.enroll,
             'daty', case when t.daty_at is not null then jsonb_build_object('ok', t.daty_ok, 'at', t.daty_at) end)
           order by t.base)
      from t where cardinality(t.why) > 0 or t.firm_why), '[]'::jsonb);
end $$;
revoke all on function public.my_onec_reconnect() from public, anon;
grant execute on function public.my_onec_reconnect() to authenticated;

-- «Управление» → «Доступ к 1С» (список по базам): плюс daty — итог последней проверки дат запрета у базы
create or replace function public.onec_cred_admin()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((
    select jsonb_agg(x order by x->>'base') from (
      select jsonb_build_object('base', b.base, 'status', coalesce(c.status, case when b.common then 'common' else 'none' end),
        'set_at', c.set_at, 'daty', case when c.daty_at is not null then jsonb_build_object('ok', c.daty_ok, 'at', c.daty_at) end,
        -- wrong — БИН фирмы нет среди организаций базы (чужой адрес базы у фирмы); unconf — фирма не подтверждена, пароль ей не выдаётся
        'firms', (select jsonb_agg(f - 'chk' || jsonb_build_object('wrong', private.onec_wrong_base((f->>'id')::uuid, c.org_bins, f->'chk'),
                                                               'unconf', private.onec_firm_state((f->>'id')::uuid) = 'unconfirmed') order by f->>'name')
                    from jsonb_array_elements(b.firms) f),
        'org_bins_at', c.org_bins_at,
        'enroll', (select jsonb_build_object('step', e.step, 'at', e.created_at, 'error_text', e.error_text,
                       'done', e.info->'done', 'notes', e.info->'notes', 'platform', e.info->>'platform')
                     from private.onec_enroll e where e.base = b.base order by e.created_at desc limit 1),
        'vault', case when c.status = 'ok' then jsonb_build_object('at', c.vault_at, 'error', c.vault_err, 'need', private.onec_vault_needs(c), 'old', c.vault_at < c.set_at,
                   'wait', (select i.created_at from private.onec_vault_inbox i where i.base = b.base and i.status in ('wait','taken')),
                   'wait_error', (select i.error_text from private.onec_vault_inbox i where i.base = b.base and i.status in ('wait','taken') and i.error_code is not null)) end,
        'full', case when c.status = 'ok' then c.full_rights end, 'full_src', case when c.status = 'ok' then c.full_src end,
        'esf', case when c.status = 'ok' and c.esf is not null then jsonb_build_object('at', c.esf->'at', 'firms',
                 (select coalesce(jsonb_agg(jsonb_build_object('bin', x->>'bin', 'st', x->>'st',
                    'name', (select co.name from public.companies co where regexp_replace(coalesce(co.bin, ''), '\D', '', 'g') = x->>'bin'
                               and co.archived_at is null and private.onec_base(co.onec_url) = b.base limit 1))), '[]'::jsonb)
                    from jsonb_array_elements(coalesce(c.esf->'firms', '[]'::jsonb)) x)) end) x
      from (select private.onec_base(co.onec_url) base, bool_or(coalesce((co.onec_check->>'ok')::boolean, false)) common,
                   jsonb_agg(jsonb_build_object('id', co.id, 'name', co.name, 'chk', co.onec_check) order by co.name) firms
              from public.companies co where co.archived_at is null and private.onec_base(co.onec_url) is not null group by 1) b
      left join private.onec_cred c on c.base = b.base) t), '[]'::jsonb);
end $$;
