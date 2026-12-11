-- Подключение 1С в один шаг (docs/tasks/2026-12-11-podkl-odin-shag.md), баг trever 11.12 11:42:
-- «Слишком много попыток подключения за час» — лимит считал все коды фирмы за час, включая отменённые и успешные.
-- Теперь в лимит идут только коды, которые дошли до 1С (opened_at или claimed_at), лимит — 10 в час на фирму;
-- администратора ESEP (platform_admins) лимит не касается. Остальная логика — как в 20261211_zz_onec_enroll_parallel.sql.
-- Имя файла идёт после 20261211_zz_onec_enroll_parallel.sql (LC_ALL=C). Идемпотентно: create or replace.

create or replace function public.onec_enroll_start(p_company uuid, p_user uuid, p_hash text, p_base text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_n int; v_exp timestamptz := now() + interval '30 minutes';
begin
  if p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false, 'error', 'Неверный код'); end if;
  if p_base is null or p_base is distinct from private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес 1С записан неверно'); end if;
  if p_user is null or not exists (select 1 from public.platform_admins where user_id = p_user) then
    select count(*) into v_n from private.onec_enroll
     where company_id = p_company and created_at > now() - interval '1 hour'
       and (opened_at is not null or claimed_at is not null);
    if v_n >= 10 then return jsonb_build_object('ok', false, 'error', 'Слишком много попыток подключения за час — попробуйте позже'); end if;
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
