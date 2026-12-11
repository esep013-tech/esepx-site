-- База 1С «группой» — подключает любой с правом менять реквизиты (решение Жанны 11.12.2026 14:23):
-- у партнёров-бухгалтеров в одной базе VCI несколько фирм, в том числе чужих владельцев. Правило «эту 1С используют и другие фирмы —
-- подключить её может администратор ESEP» снято: подключить базу может пользователь с req_edit у фирмы p_company
-- (право на саму фирму проверяет onec-enroll action=start — firm_can(p_company,'req_edit') или администратор ESEP),
-- права на остальные фирмы базы не нужны. Доказательство, что человек управляет базой, — вход в 1С администратором и запуск обработки
-- внутри базы; сверка БИН (wrong_base) и подтверждение фирм в базе (onec_firm_state / onec_firm_ok) — без изменений.
-- Имя файла идёт после 20261211_zz_onec_enroll_peek.sql и 20261211_zzzzzz_onec_reconnect.sql (LC_ALL=C). Идемпотентно: create or replace.

-- 1) onec_enroll_start — как в 20261211_zz_onec_enroll_peek.sql, без проверки прав на другие фирмы базы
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
  -- выданные, но не использованные коды остаются живыми (их мог унести скачанный помощник или открытая ссылка)
  update private.onec_enroll set step = 'cancelled'
   where base = p_base and step in ('claimed','error');
  insert into private.onec_enroll (code_hash, company_id, base, created_by, expires_at) values (p_hash, p_company, p_base, p_user, v_exp);
  return jsonb_build_object('ok', true, 'expires_at', v_exp);
end $$;

-- 2) my_onec_reconnect — как в 20261211_zzzzzz_onec_reconnect.sql; can = true у любой показанной базы
--    (в списке только базы, где у человека есть фирма с req_edit); others — по-прежнему число чужих фирм базы (только для подписи)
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
             'can', true, 'enroll', t.enroll,
             'daty', case when t.daty_at is not null then jsonb_build_object('ok', t.daty_ok, 'at', t.daty_at) end)
           order by t.base)
      from t where cardinality(t.why) > 0 or t.firm_why), '[]'::jsonb);
end $$;
revoke all on function public.my_onec_reconnect() from public, anon;
grant execute on function public.my_onec_reconnect() to authenticated;

-- 3) Замечание контролёра 1: ИИН и ФИО владельцев ключей ЭЦП — только по фирмам, где у выдавшего код (created_by) есть req_edit
--    или он администратор ESEP. Остальные фирмы базы — без iin/owner, issue 'not_mine' («профиль ИС ЭСФ создаст владелец этой фирмы
--    при своём подключении»); обработка при любом issue профиль не создаёт. Одно место — здесь (esf_firm не трогаем: им пользуется esf_pass_list).
create or replace function public.onec_enroll_esf(p_hash text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(case when t.mine then t.f else (t.f - 'iin' - 'owner') || jsonb_build_object('issue', 'not_mine') end order by t.name), '[]'::jsonb)
  from (
    select co.name, private.esf_firm(co.id) f,
           e.created_by is not null and (exists (select 1 from public.platform_admins a where a.user_id = e.created_by)
             or exists (select 1 from public.memberships m where m.company_id = co.id and m.user_id = e.created_by and public.role_can(m.role::text, 'req_edit'))) mine
      from private.onec_enroll e
      join public.companies co on co.archived_at is null and co.onec_url is not null and private.onec_base(co.onec_url) = e.base
     where e.code_hash = p_hash and e.step <> 'cancelled') t;
$$;
revoke all on function public.onec_enroll_esf(text) from public, anon, authenticated;
grant execute on function public.onec_enroll_esf(text) to service_role;

-- итог обработки по профилю ИС ЭСФ: фирма с st 'not_mine' (подключал не её пользователь) сохраняет прежний итог из onec_cred.esf,
-- прежнего нет — строки нет («не проверен — Подключить заново» у её владельца). Остальное — как в 20261211_profil_is_esf.sql.
create or replace function public.onec_cred_esf(p_base text, p_esf jsonb)
returns void language sql security definer set search_path = '' as $$
  update private.onec_cred c set esf = case when p_esf is null then null else jsonb_build_object('at', now(), 'firms', (
      select coalesce(jsonb_agg(x.v), '[]'::jsonb) from (
        select n.v from jsonb_array_elements(p_esf) n(v) where coalesce(n.v->>'st', '') <> 'not_mine'
        union all
        select o.v from jsonb_array_elements(coalesce(c.esf->'firms', '[]'::jsonb)) o(v)
         where o.v->>'bin' in (select n.v->>'bin' from jsonb_array_elements(p_esf) n(v) where n.v->>'st' = 'not_mine')) x)) end
   where c.base = p_base and c.status = 'ok';
$$;
revoke all on function public.onec_cred_esf(text, jsonb) from public, anon, authenticated;
grant execute on function public.onec_cred_esf(text, jsonb) to service_role;
