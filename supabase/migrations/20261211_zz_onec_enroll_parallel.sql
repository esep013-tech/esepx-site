-- Подключение 1С в один шаг (docs/tasks/2026-12-11-podkl-odin-shag.md), баг trever 11.12 11:09: каждый новый код подключения отменял
-- предыдущий, а скачанный помощник или ссылка несли уже отменённый код («Код подключения не подходит или устарел»).
-- Сервер хранит только хэш кода, вернуть «тот же код» он не может — поэтому:
--   start больше не отменяет выданные и ещё не использованные коды (new / opened / not_admin): несколько живых кодов базы могут быть
--   одновременно, каждый — на 30 минут; отменяются только незавершённые попытки с уже выданным паролем (claimed / error);
--   claim (обработка забирает пароль) отменяет все остальные живые коды этой базы — пароль ставит только одна попытка.
-- Кабинет сам держит код окна (и в sessionStorage по фирме) и не берёт новый, пока у кода больше 10 минут.
-- Идемпотентно: create or replace.

create or replace function public.onec_enroll_start(p_company uuid, p_user uuid, p_hash text, p_base text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_n int; v_exp timestamptz := now() + interval '30 minutes';
begin
  if p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false, 'error', 'Неверный код'); end if;
  if p_base is null or p_base is distinct from private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес 1С записан неверно'); end if;
  select count(*) into v_n from private.onec_enroll where company_id = p_company and created_at > now() - interval '1 hour';
  if v_n >= 5 then return jsonb_build_object('ok', false, 'error', 'Слишком много попыток подключения за час — попробуйте позже'); end if;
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

create or replace function public.onec_enroll_claim(p_hash text, p_base text, p_login text, p_ct text, p_iv text, p_kid text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e private.onec_enroll;
begin
  update private.onec_enroll set claimed_at = now(), step = 'claimed', opened_at = coalesce(opened_at, now()), error_text = null
   where code_hash = p_hash and claimed_at is null and step in ('new','opened','not_admin','error') and expires_at > now() and base = p_base
  returning * into e;
  if e.id is null then return jsonb_build_object('ok', false); end if;
  -- пароль ставит одна попытка: остальные живые коды этой базы больше не нужны
  update private.onec_enroll set step = 'cancelled'
   where base = p_base and id <> e.id and step in ('new','opened','not_admin','claimed','error');
  insert into private.onec_cred as c (base, login, tmp_ct, tmp_iv, tmp_kid, tmp_at, tmp_login, status)
  values (p_base, p_login, decode(p_ct, 'base64'), decode(p_iv, 'base64'), p_kid, now(), p_login, 'tmp')
  on conflict (base) do update set tmp_ct = excluded.tmp_ct, tmp_iv = excluded.tmp_iv, tmp_kid = excluded.tmp_kid, tmp_at = now(), tmp_login = excluded.tmp_login,
    status = case when c.status = 'ok' then 'ok' else 'tmp' end;
  return jsonb_build_object('ok', true, 'company_id', e.company_id);
end $$;
