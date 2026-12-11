-- Защита от «чужого адреса базы у своей фирмы» (решение Жанны 11.12.2026 11:10, карточка 2026-12-11-podkl-odin-shag):
-- у каждой фирмы кабинета с адресом базы её БИН/ИИН должен быть среди организаций этой базы 1С. В одной 1С несколько фирм — нормально.
-- private.onec_cred.org_bins — БИН/ИИН организаций базы (обработка в claim, сервер по OData при проверке входа, «Проверить связь с 1С»).
-- Нет БИН фирмы в базе → статус фирмы «wrong_base» (подключение этой фирмы не засчитывается), строка администратору ESEP.
-- Идемпотентно.

alter table private.onec_cred add column if not exists org_bins text[];
alter table private.onec_cred add column if not exists org_bins_at timestamptz;

-- записать организации базы (только сервер). Строки нет — ничего (пароля у базы ещё нет; проверка — по claim и onec_check)
create or replace function public.onec_cred_bins(p_base text, p_bins text[])
returns void language sql security definer set search_path = '' as $$
  update private.onec_cred set org_bins = (select coalesce(array_agg(distinct b order by b), '{}') from unnest(p_bins) b where b ~ '^\d{12}$'),
         org_bins_at = now()
   where base = p_base;
$$;
revoke all on function public.onec_cred_bins(text, text[]) from public, anon, authenticated;
grant execute on function public.onec_cred_bins(text, text[]) to service_role;

-- фирма не в этой базе: БИН фирмы (12 цифр) не среди организаций базы, или проверка связи нашла то же (onec_check.code = 'wrong_base')
create or replace function private.onec_wrong_base(p_company uuid, p_bins text[], p_chk jsonb)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(p_chk->>'code', '') = 'wrong_base'
      or (p_bins is not null and cardinality(p_bins) > 0 and b ~ '^\d{12}$' and not (b = any(p_bins)))
    from (select regexp_replace(coalesce(co.bin, ''), '\D', '', 'g') b from public.companies co where co.id = p_company) x;
$$;
revoke all on function private.onec_wrong_base(uuid, text[], jsonb) from public, anon, authenticated;

create or replace function public.onec_cred_status(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_url text; v_chk jsonb; v_base text; c private.onec_cred; v_name text; e private.onec_enroll; v_enr jsonb; v_st text;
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
  v_st := case when private.onec_wrong_base(p_company, c.org_bins, v_chk) then 'wrong_base'
               when c.base is not null and c.status = 'ok' then 'ok'
               when coalesce((v_chk->>'ok')::boolean, false) then 'common'
               when c.base is not null then c.status else 'none' end;
  if c.set_by is not null then select full_name into v_name from public.profiles where id = c.set_by; end if;
  return jsonb_build_object('status', v_st, 'set_at', c.set_at, 'set_by_name', v_name, 'checked_at', c.checked_at, 'error_text', c.error_text,
    'can_connect', private.is_admin() or public.firm_can(p_company, 'req_edit'), 'enroll', v_enr,
    'base_path', substr(v_base, 9),
    'full_rights', case when c.status = 'ok' then c.full_rights end,
    'full_src', case when c.status = 'ok' then c.full_src end,
    'esf', case when c.status = 'ok' then private.esf_profile_st(p_company) end,
    'esf_pass', case when c.status = 'ok' then private.esf_pass_info(p_company) end);
end $$;

create or replace function public.onec_cred_admin()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((
    select jsonb_agg(x order by x->>'base') from (
      select jsonb_build_object('base', b.base, 'status', coalesce(c.status, case when b.common then 'common' else 'none' end),
        'set_at', c.set_at,
        -- wrong — БИН фирмы нет среди организаций базы (чужой адрес базы у фирмы)
        'firms', (select jsonb_agg(f - 'chk' || jsonb_build_object('wrong', private.onec_wrong_base((f->>'id')::uuid, c.org_bins, f->'chk')) order by f->>'name')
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
