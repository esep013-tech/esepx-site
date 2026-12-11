-- Пароль «Робота» 1С — только фирме, подтверждённой в этой базе (Жанна 11.12.2026 12:21, карточка docs/tasks/2026-12-11-parol-robota-po-firme.md).
-- Риск: пароль базы выдавался по адресу 1С. Фирма X, указавшая адрес чужой базы (уже подключённой её владельцем), получала бы через роботов
-- и OData доступ к чужой базе. Теперь у базы со своим паролем фирма получает доступ, только если она подтверждена в этой базе:
--   1) БИН/ИИН фирмы есть среди организаций базы (private.onec_cred.org_bins), или
--   2) фирма сама подключала эту базу (private.onec_enroll step = 'ok' по этой фирме и этому адресу), или
--   3) администратор ESEP подтвердил фирму в этой базе (private.onec_firm_ok, src = 'admin'; при выпуске — src = 'start', см. ниже).
-- Одно место проверки — private.onec_firm_state; её зовут сервер (_shared/onec_auth.ts onecFirm, robot-api firms), статус фирмы и «Управление».
-- В одной 1С несколько фирм — нормально: каждая подтверждается сама. Идемпотентно.

create table if not exists private.onec_firm_ok (
  company_id uuid not null references public.companies(id) on delete cascade,
  base text not null,                            -- адрес базы (private.onec_base) на момент подтверждения; сменили адрес — не действует
  src text not null check (src in ('admin', 'start')),
  by uuid,
  at timestamptz not null default now(),
  primary key (company_id, base)
);
alter table private.onec_firm_ok enable row level security;
revoke all on private.onec_firm_ok from public, anon, authenticated;

-- состояние фирмы для доступа к 1С:
--   no_firm — нет такой фирмы; no_url — адрес 1С не указан или не https;
--   wrong_base — БИН фирмы нет среди организаций базы (или проверка связи нашла то же);
--   common — у базы нет своего пароля «Робота» (общий логин переходного периода) — как раньше;
--   ok — подтверждена; unconfirmed — у базы свой пароль, а фирма в этой базе не подтверждена (доступа нет)
create or replace function private.onec_firm_state(p_company uuid)
returns text language sql stable security definer set search_path = '' as $$
  select case
    when co.id is null then 'no_firm'
    when x.base is null then 'no_url'
    when private.onec_wrong_base(co.id, c.org_bins, co.onec_check) then 'wrong_base'
    when c.status is distinct from 'ok' then 'common'
    when x.bin ~ '^\d{12}$' and x.bin = any(coalesce(c.org_bins, '{}')) then 'ok'
    when exists (select 1 from private.onec_enroll e where e.company_id = co.id and e.base = x.base and e.step = 'ok') then 'ok'
    when exists (select 1 from private.onec_firm_ok k where k.company_id = co.id and k.base = x.base) then 'ok'
    else 'unconfirmed' end
  from (select p_company id) i
  left join public.companies co on co.id = i.id
  left join lateral (select private.onec_base(co.onec_url) base, regexp_replace(coalesce(co.bin, ''), '\D', '', 'g') bin) x on true
  left join private.onec_cred c on c.base = x.base;
$$;
revoke all on function private.onec_firm_state(uuid) from public, anon, authenticated;

-- для сервера: состояние и адрес базы по списку фирм (onecFirm в _shared/onec_auth.ts, robot-api firms)
create or replace function public.onec_firm_states(p_ids uuid[])
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'state', private.onec_firm_state(i.id),
           'base', (select private.onec_base(co.onec_url) from public.companies co where co.id = i.id))), '[]'::jsonb)
    from (select distinct unnest(p_ids) id) i;
$$;
revoke all on function public.onec_firm_states(uuid[]) from public, anon, authenticated;
grant execute on function public.onec_firm_states(uuid[]) to service_role;

-- подтвердить фирму в её текущей базе (p_on) или снять подтверждение: администратор ESEP («Управление» → «Доступ к 1С»)
-- или сервер (пароль «Робота» задал администратор через фирму — onec-check cred_set). Пишется в журнал secret_log без паролей.
create or replace function public.onec_firm_confirm(p_company uuid, p_on boolean, p_by uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_base text; v_by uuid;
begin
  if not (private.is_admin() or (select auth.role()) = 'service_role') then raise exception 'Только для администратора ESEP'; end if;
  v_by := coalesce(auth.uid(), p_by);
  select private.onec_base(onec_url) into v_base from public.companies where id = p_company;
  if v_base is null then return jsonb_build_object('ok', false, 'error', 'У фирмы не указан адрес 1С (https)'); end if;
  if p_on then
    insert into private.onec_firm_ok (company_id, base, src, by, at) values (p_company, v_base, 'admin', v_by, now())
    on conflict (company_id, base) do update set src = 'admin', by = excluded.by, at = now();
  else
    delete from private.onec_firm_ok where company_id = p_company;
  end if;
  insert into public.secret_log(company_id, kind, action, user_id, note)
  values (p_company, 'onec', case when p_on then 'accepted' else 'replaced' end, v_by,
          case when p_on then 'Администратор ESEP подтвердил фирму в базе 1С' else 'Подтверждение фирмы в базе 1С снято' end);
  return jsonb_build_object('ok', true, 'state', private.onec_firm_state(p_company));
end $$;
revoke all on function public.onec_firm_confirm(uuid, boolean, uuid) from public, anon;
grant execute on function public.onec_firm_confirm(uuid, boolean, uuid) to authenticated, service_role;

-- При выпуске: действующие фирмы баз со своим паролем, которые сейчас работают и не попали под «БИН нет в базе», — подтверждены (src = 'start').
-- Иначе вторые и третьи фирмы общей 1С, подключённой до 11.12.2026 (организации базы ещё не записаны), потеряли бы роботов.
-- Подтверждение привязано к адресу: фирма сменит адрес 1С — для нового адреса оно не действует.
insert into private.onec_firm_ok (company_id, base, src, by, at)
select co.id, x.base, 'start', null, now()
  from public.companies co
  cross join lateral (select private.onec_base(co.onec_url) base) x
  join private.onec_cred c on c.base = x.base and c.status = 'ok'
 where co.archived_at is null and x.base is not null
   and not private.onec_wrong_base(co.id, c.org_bins, co.onec_check)
on conflict (company_id, base) do nothing;

-- статус пароля «Робота» на странице фирмы: фирма не подтверждена в базе со своим паролем — wrong_base с признаком unconfirmed
create or replace function public.onec_cred_status(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_url text; v_chk jsonb; v_base text; c private.onec_cred; v_name text; e private.onec_enroll; v_enr jsonb; v_st text; v_fs text;
begin
  if auth.uid() is null or not (private.is_admin() or private.is_member(p_company)) then return null; end if;
  select onec_url, onec_check into v_url, v_chk from public.companies where id = p_company;
  select * into e from private.onec_enroll where company_id = p_company order by created_at desc limit 1;
  if e.id is not null then
    v_enr := jsonb_build_object('step', e.step, 'created_at', e.created_at, 'expires_at', e.expires_at, 'opened_at', e.opened_at,
      'claimed_at', e.claimed_at, 'done_at', e.done_at, 'error_text', e.error_text,
      -- info.done (подробности обработки: что сделано, технические замечания) — только администратору ESEP; клиенту — без него (notes — действия человека)
      'info', case when private.is_admin() then e.info else e.info - 'done' end,
      'stale', (e.step in ('new','opened','not_admin') and e.expires_at < now()) or (e.step in ('claimed','error') and e.claimed_at < now() - interval '24 hours'),
      'can_recheck', e.step in ('claimed','error') and e.claimed_at > now() - interval '24 hours');
  end if;
  if v_url is null then return jsonb_build_object('status', 'none', 'can_connect', false, 'enroll', v_enr); end if;
  v_base := private.onec_base(v_url);
  if v_base is null then return jsonb_build_object('status', 'not_https', 'can_connect', false, 'enroll', v_enr); end if;
  select * into c from private.onec_cred where base = v_base;
  v_fs := private.onec_firm_state(p_company);
  v_st := case when v_fs in ('wrong_base', 'unconfirmed') then 'wrong_base'
               when c.base is not null and c.status = 'ok' then 'ok'
               when coalesce((v_chk->>'ok')::boolean, false) then 'common'
               when c.base is not null then c.status else 'none' end;
  if c.set_by is not null then select full_name into v_name from public.profiles where id = c.set_by; end if;
  return jsonb_build_object('status', v_st, 'unconfirmed', v_fs = 'unconfirmed', 'set_at', c.set_at, 'set_by_name', v_name, 'checked_at', c.checked_at, 'error_text', c.error_text,
    'can_connect', private.is_admin() or public.firm_can(p_company, 'req_edit'), 'enroll', v_enr,
    'base_path', substr(v_base, 9),
    'full_rights', case when c.status = 'ok' then c.full_rights end,
    'full_src', case when c.status = 'ok' then c.full_src end,
    'esf', case when c.status = 'ok' then private.esf_profile_st(p_company) end,
    'esf_pass', case when c.status = 'ok' then private.esf_pass_info(p_company) end);
end $$;

-- «Управление» → «Доступ к 1С»: у фирмы — wrong (БИН нет среди организаций базы) и unconf (не подтверждена в базе со своим паролем)
create or replace function public.onec_cred_admin()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((
    select jsonb_agg(x order by x->>'base') from (
      select jsonb_build_object('base', b.base, 'status', coalesce(c.status, case when b.common then 'common' else 'none' end),
        'set_at', c.set_at,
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
