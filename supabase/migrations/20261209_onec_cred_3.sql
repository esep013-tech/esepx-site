-- Пароль «Робота» 1С, этап 1 — проверка кода, круг 2 (09.12.2026). Повторяет onecBase в supabase/functions/_shared/onec_auth.ts
-- (случаи — CASES в onec_auth_test.ts):
--   пробельные, управляющие и невидимые символы в любом месте адреса — отказ (без обрезки краёв);
--   хост: латиница (нижний регистр только ASCII), цифры, «.» и «-», с точкой, последняя часть с буквы, без xn--; порт 1–65535 без ведущих нулей, :443 убирается;
--   путь: без «\», «//», сегментов «.» и «..»; «%» только как %XX и не %00 %23 %25 %2e %2f %3f %5c. Не подходит — null.
-- onec_cred_put: «is distinct from» — адрес, который onec_base отвергает (null), больше не проходит проверку.
create or replace function private.onec_base(p_url text)
returns text language plpgsql immutable set search_path = '' as $$
declare u text; m text[]; hp text[]; v_name text; v_port text; v_path text;
begin
  if p_url is null or p_url ~ '[\x01-\x20\x7f\u0085\u00a0\u1680\u2000-\u200f\u2028\u2029\u202f\u205f\u3000\ufeff]' then return null; end if;
  u := regexp_replace(regexp_replace(p_url, '#.*$', ''), '/+$', '');
  m := regexp_match(u, '^[hH][tT][tT][pP][sS]://([^/?#]+)(/[^?#]*)?$');
  if m is null then return null; end if;
  hp := regexp_match(translate(m[1], 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz'), '^([a-z0-9.-]+)(:([0-9]{1,5}))?$');
  if hp is null then return null; end if;
  v_name := hp[1]; v_port := hp[3];
  if v_name !~ '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]([a-z0-9-]*[a-z0-9])?$' or v_name ~ '(^|\.)xn--' then return null; end if;
  if v_port is not null and (v_port !~ '^[1-9][0-9]*$' or v_port::int > 65535) then return null; end if;
  v_path := regexp_replace(coalesce(m[2], ''), '/+$', '');
  if v_path ~ '\\|//' or v_path ~ '(^|/)\.\.?(/|$)' or regexp_replace(v_path, '%[0-9A-Fa-f]{2}', '', 'g') ~ '%'
     or v_path ~* '%(00|23|25|2e|2f|3f|5c)' then return null; end if;
  return 'https://' || v_name || case when v_port is not null and v_port <> '443' then ':' || v_port else '' end || v_path;
end $$;

create or replace function public.onec_cred_put(p_base text, p_login text, p_ct text, p_iv text, p_kid text, p_by uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_rep boolean;
begin
  if p_base is null or p_base is distinct from private.onec_base(p_base) then return jsonb_build_object('ok', false, 'error', 'Адрес базы не https или не нормализован'); end if;
  if coalesce(p_login, '') = '' or coalesce(p_ct, '') = '' or coalesce(p_iv, '') = '' then return jsonb_build_object('ok', false, 'error', 'Нет логина или пароля'); end if;
  select exists (select 1 from private.onec_cred where base = p_base and status = 'ok') into v_rep;
  insert into private.onec_cred as c (base, login, ct, iv, kid, tmp_ct, tmp_iv, status, error_text, set_at, set_by, checked_at)
  values (p_base, p_login, decode(p_ct, 'base64'), decode(p_iv, 'base64'), p_kid, null, null, 'ok', null, now(), p_by, now())
  on conflict (base) do update set login = excluded.login, ct = excluded.ct, iv = excluded.iv, kid = excluded.kid,
    tmp_ct = null, tmp_iv = null, status = 'ok', error_text = null, set_at = now(), set_by = excluded.set_by, checked_at = now();
  insert into public.secret_log(company_id, kind, action, user_id, note)
  select co.id, 'onec', case when v_rep then 'replaced' else 'accepted' end, p_by, 'Пароль «Робота» 1С задан'
  from public.companies co where private.onec_base(co.onec_url) = p_base;
  return jsonb_build_object('ok', true, 'replaced', v_rep);
end $$;

