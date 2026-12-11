-- Профиль ИС ЭСФ «Робот» создаёт обработка «Подключение ESEP» (docs/tasks/2026-12-11-profil-is-esf.md; решения Жанны 11.12.2026).
-- Сервер отдаёт обработке по коду (onec-enroll claim) список фирм базы с ИИН владельца ключа ЭЦП (только принятый ключ, владелец сверен);
-- обработка создаёт пользователя и профиль ИС ЭСФ «Робот» без пароля и сообщает итог по БИН (onec_cred.esf).
-- Пароль ИС ЭСФ пишет в 1С компьютер ESEP (ops/esep-pc/esf-pass-sync.ps1) — сервер узнаёт только итог (robot-api esf_pass_report).
-- ИИН — персональные данные: отдаётся только обработке (claim) и компьютеру ESEP (esf_pass_list), в кабинет и журналы не попадает.
-- Идемпотентно, без DROP.

-- что сделала обработка с профилем ИС ЭСФ при последнем подключении: {at, firms:[{bin, st}]}; null — не проверено (старая обработка, «вручную»)
alter table private.onec_cred add column if not exists esf jsonb;
-- пароль ИС ЭСФ в 1С (компьютер ESEP): когда записан и проверен, итог последней попытки (ok / no_pass / no_user / no_robot_pass / error) и причина
alter table public.companies add column if not exists esf_pass_at timestamptz;
alter table public.companies add column if not exists esf_pass_st text;
alter table public.companies add column if not exists esf_pass_err text;

-- ---------- общие правила ----------
-- ключ ЭЦП выписан на эту фирму: в ключе есть БИН организации — сверяется только он (ключ ТОО), БИН нет — ИИН владельца (ИП).
-- То же правило — в gost_checked (сверка при проверке ключа компьютером ESEP).
create or replace function private.ecp_owner_ok(p_bin text, p_file jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select length(coalesce(p_bin, '')) = 12 and p_file is not null and (
    (coalesce(p_file->>'owner_bin', '') <> '' and p_file->>'owner_bin' = p_bin)
    or (coalesce(p_file->>'owner_bin', '') = '' and coalesce(p_file->>'owner_iin', '') = p_bin));
$$;
revoke all on function private.ecp_owner_ok(text, jsonb) from public, anon, authenticated;

-- один ли человек: фамилия и имя совпадают (сравнение как в кабинете — private.stat_norm), отчество — если есть у обоих.
-- В сертификате ФИО бывает без отчества и капсом.
create or replace function private.esf_same_person(a text, b text)
returns boolean language sql immutable set search_path = '' as $$
  with x as (select regexp_split_to_array(private.stat_norm(a), ' ') p, regexp_split_to_array(private.stat_norm(b), ' ') q)
  select coalesce(array_length(p, 1), 0) >= 2 and coalesce(array_length(q, 1), 0) >= 2 and p[1] <> '' and p[1] = q[1] and p[2] = q[2]
         and (array_length(p, 1) < 3 or array_length(q, 1) < 3 or p[3] = q[3])
  from x;
$$;
revoke all on function private.esf_same_person(text, text) from public, anon, authenticated;

-- что нужно обработке по фирме: {company_id, bin, name, kind ip|too, iin?, owner?, issue?, no_pass}
-- issue: no_key — нет принятого ключа ЭЦП; no_iin — в ключе нет ИИН владельца; wrong_owner — ключ не на эту фирму;
--        no_director — у ТОО не указан руководитель (не с чем сверить); not_director — ключ ТОО выписан не на руководителя.
-- С issue ИИН не отдаётся. no_pass — пароля ИС ЭСФ нет в «Доступах к порталам» (не ok и не wait).
create or replace function private.esf_firm(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies; s public.firm_secrets; v_bin text; v_ip boolean; v_issue text; v_dirs text[]; v_pass boolean;
begin
  select * into co from public.companies where id = p_company;
  if co.id is null then return null; end if;
  v_bin := regexp_replace(coalesce(co.bin, ''), '\D', '', 'g');
  v_ip := private.gov_is_ip(co.kgd_card, co.registry, v_bin);
  select * into s from public.firm_secrets where company_id = p_company and kind = 'ecp';
  v_pass := exists (select 1 from public.firm_secrets x where x.company_id = p_company and x.kind = 'esf' and x.status in ('ok', 'wait'));
  if s.company_id is null or s.status <> 'ok' then v_issue := 'no_key';
  elsif coalesce(s.file->>'owner_iin', '') !~ '^\d{12}$' then v_issue := 'no_iin';
  elsif not private.ecp_owner_ok(v_bin, s.file) then v_issue := 'wrong_owner';
  elsif not v_ip then
    -- ТОО — «Руководитель» (решение Жанны 11.12.2026): ключ должен быть на руководителя из «Реквизитов», госреестра или кабинета налогоплательщика
    v_dirs := array_remove(array[nullif(btrim(co.requisites->'f'->>'dir_name'), ''), nullif(btrim(co.registry->>'director'), ''),
                                 nullif(btrim(co.kgd_card->>'director'), '')], null);
    if coalesce(array_length(v_dirs, 1), 0) = 0 then v_issue := 'no_director';
    elsif not exists (select 1 from unnest(v_dirs) d where private.esf_same_person(d, s.file->>'owner_name')) then v_issue := 'not_director';
    end if;
  end if;
  return jsonb_strip_nulls(jsonb_build_object('company_id', co.id, 'bin', v_bin, 'name', co.name, 'kind', case when v_ip then 'ip' else 'too' end,
    'iin', case when v_issue is null then s.file->>'owner_iin' end,
    'owner', case when v_issue is null then nullif(btrim(s.file->>'owner_name'), '') end,
    'issue', v_issue, 'no_pass', not v_pass));
end $$;
revoke all on function private.esf_firm(uuid) from public, anon, authenticated;

-- ---------- сервер (только service role) ----------
-- фирмы базы кода (действующие, с этой же базой 1С) — для плана обработки и claim; ИИН вычищает onec-enroll там, где он не нужен
create or replace function public.onec_enroll_esf(p_hash text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(private.esf_firm(co.id) order by co.name), '[]'::jsonb)
  from private.onec_enroll e
    join public.companies co on co.archived_at is null and co.onec_url is not null and private.onec_base(co.onec_url) = e.base
  where e.code_hash = p_hash and e.step <> 'cancelled';
$$;
revoke all on function public.onec_enroll_esf(text) from public, anon, authenticated;
grant execute on function public.onec_enroll_esf(text) to service_role;

-- итог обработки по профилю ИС ЭСФ после удачной проверки пароля «Робота» (onec-enroll, verify); null — не проверено
create or replace function public.onec_cred_esf(p_base text, p_esf jsonb)
returns void language sql security definer set search_path = '' as $$
  update private.onec_cred set esf = case when p_esf is null then null else jsonb_build_object('at', now(), 'firms', p_esf) end
   where base = p_base and status = 'ok';
$$;
revoke all on function public.onec_cred_esf(text, jsonb) from public, anon, authenticated;
grant execute on function public.onec_cred_esf(text, jsonb) to service_role;

-- профиль ИС ЭСФ фирмы по итогу обработки: created / updated / ok / … или null (база не подключена или не проверена)
create or replace function private.esf_profile_st(p_company uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select case when c.esf is null then jsonb_build_object('st', 'unknown')
              else coalesce((select jsonb_build_object('st', x->>'st', 'at', c.esf->'at') from jsonb_array_elements(coalesce(c.esf->'firms', '[]'::jsonb)) x
                              where x->>'bin' = regexp_replace(coalesce(co.bin, ''), '\D', '', 'g') limit 1),
                            jsonb_build_object('st', 'unknown', 'at', c.esf->'at')) end
  from public.companies co join private.onec_cred c on c.base = private.onec_base(co.onec_url) and c.status = 'ok'
  where co.id = p_company;
$$;
revoke all on function private.esf_profile_st(uuid) from public, anon, authenticated;

-- компьютер ESEP (esf-pass-sync.ps1, ключ робота): фирмы, у которых обработка создала пользователя ИС ЭСФ «Робот», — БИН, база, ИИН (для поиска
-- пользователя ИС ЭСФ в 1С). Без паролей: пароль ИС ЭСФ и пароль «Робота» компьютер ESEP берёт из своего хранилища.
create or replace function public.esf_pass_list()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('bin', t.f->>'bin', 'name', t.f->>'name', 'base', t.base, 'iin', t.f->>'iin') order by t.base, t.f->>'name'), '[]'::jsonb)
  from (select private.onec_base(co.onec_url) base, private.esf_firm(co.id) f, private.esf_profile_st(co.id) p
          from public.companies co join private.onec_cred c on c.base = private.onec_base(co.onec_url) and c.status = 'ok'
         where co.archived_at is null and co.onec_url is not null) t
  where t.p->>'st' in ('created', 'updated', 'ok') and coalesce(t.f->>'iin', '') ~ '^\d{12}$';
$$;
revoke all on function public.esf_pass_list() from public, anon, authenticated;
grant execute on function public.esf_pass_list() to service_role;

-- компьютер ESEP: итог записи пароля ИС ЭСФ в 1С по БИН (без пароля). ok — записан и проверен (или уже стоял, отпечаток совпал)
create or replace function public.esf_pass_report(p_bin text, p_st text, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  if coalesce(p_bin, '') !~ '^\d{12}$' then raise exception 'bin — 12 цифр'; end if;
  if p_st not in ('ok', 'no_pass', 'no_user', 'no_robot_pass', 'error') then raise exception 'неизвестный итог'; end if;
  update public.companies set esf_pass_st = p_st,
         esf_pass_at = case when p_st = 'ok' then now() else esf_pass_at end,
         esf_pass_err = case when p_st = 'ok' then null else nullif(left(btrim(coalesce(p_text, '')), 200), '') end
   where regexp_replace(coalesce(bin, ''), '\D', '', 'g') = p_bin and archived_at is null;
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'updated', n);
end $$;
revoke all on function public.esf_pass_report(text, text, text) from public, anon, authenticated;
grant execute on function public.esf_pass_report(text, text, text) to service_role;

-- пароль ИС ЭСФ по фирме: что видит кабинет (без пароля): {secret: ok|wait|error|none, accepted_at, st, at, err}
create or replace function private.esf_pass_info(p_company uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('secret', coalesce(s.status, 'none'), 'accepted_at', s.accepted_at,
    'st', co.esf_pass_st, 'at', co.esf_pass_at, 'err', co.esf_pass_err)
  from public.companies co left join public.firm_secrets s on s.company_id = co.id and s.kind = 'esf'
  where co.id = p_company;
$$;
revoke all on function private.esf_pass_info(uuid) from public, anon, authenticated;

-- ---------- статус для кабинета: плюс esf (профиль ИС ЭСФ этой фирмы) и esf_pass (пароль ИС ЭСФ в 1С) ----------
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
    'full_rights', case when c.status = 'ok' then c.full_rights end,
    'full_src', case when c.status = 'ok' then c.full_src end,
    'esf', case when c.status = 'ok' then private.esf_profile_st(p_company) end,
    'esf_pass', case when c.status = 'ok' then private.esf_pass_info(p_company) end);
end $$;
revoke all on function public.onec_cred_status(uuid) from public, anon;
grant execute on function public.onec_cred_status(uuid) to authenticated;

-- ---------- «Главная» → «Требует решения»: профиль и пароль ИС ЭСФ — только фирмы с «Диагностикой поступлений и реализаций»
-- (решение Жанны 11.12.2026), только у тех, кто меняет реквизиты; базы со своим паролем «Робота». Одна строка на фирму — первая причина:
-- profile — профиль ИС ЭСФ не создан или не проверен (st — итог обработки); no_pass — нет пароля ИС ЭСФ в «Доступах к порталам»;
-- no_user — в 1С нет пользователя ИС ЭСФ «Робот» (компьютер ESEP: no_user) — нужно «Подключить заново»;
-- not_written — пароль ИС ЭСФ не записан в 1С (ошибка компьютера ESEP или пароль принят больше суток назад, а записи нет)
create or replace function public.my_esf_need()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', t.id, 'name', t.name, 'why', t.why, 'st', t.st) order by t.name), '[]'::jsonb)
  from (
    select co.id, co.name, p->>'st' st,
      case when coalesce(p->>'st', 'unknown') not in ('created', 'updated', 'ok') then 'profile'
           when coalesce(i->>'secret', 'none') not in ('ok', 'wait') then 'no_pass'
           when i->>'st' = 'no_user' then 'no_user'
           when (i->>'st') is not null and i->>'st' <> 'ok' then 'not_written'
           when i->>'secret' = 'ok' and (i->>'at') is null and (i->>'accepted_at')::timestamptz < now() - interval '1 day' then 'not_written'
      end why
    from public.companies co
      join public.memberships m on m.company_id = co.id and m.user_id = auth.uid() and public.role_can(m.role::text, 'req_edit')
      join private.onec_cred c on c.base = private.onec_base(co.onec_url) and c.status = 'ok'
      join public.company_robots cr on cr.company_id = co.id and cr.enabled
      join public.robots r on r.id = cr.robot_id and r.code = 'esf_diagnostics',
      lateral (select private.esf_profile_st(co.id) p, private.esf_pass_info(co.id) i) z
    where auth.uid() is not null and co.archived_at is null) t
  where t.why is not null;
$$;
revoke all on function public.my_esf_need() from public, anon;
grant execute on function public.my_esf_need() to authenticated;

-- ---------- «Управление» → «Доступ к 1С»: плюс профиль ИС ЭСФ по базе (esf: {at, firms:[{bin, st, name}]}, без ИИН) ----------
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
        'esf', case when c.status = 'ok' and c.esf is not null then jsonb_build_object('at', c.esf->'at', 'firms',
                 (select coalesce(jsonb_agg(jsonb_build_object('bin', x->>'bin', 'st', x->>'st',
                    'name', (select co.name from public.companies co where regexp_replace(coalesce(co.bin, ''), '\D', '', 'g') = x->>'bin'
                               and co.archived_at is null and private.onec_base(co.onec_url) = b.base limit 1))), '[]'::jsonb)
                    from jsonb_array_elements(coalesce(c.esf->'firms', '[]'::jsonb)) x)) end) x
      from (select private.onec_base(co.onec_url) base, bool_or(coalesce((co.onec_check->>'ok')::boolean, false)) common,
                   jsonb_agg(jsonb_build_object('id', co.id, 'name', co.name) order by co.name) firms
              from public.companies co where co.archived_at is null and private.onec_base(co.onec_url) is not null group by 1) b
      left join private.onec_cred c on c.base = b.base) t), '[]'::jsonb);
end $$;
revoke all on function public.onec_cred_admin() from public, anon;
grant execute on function public.onec_cred_admin() to authenticated;
