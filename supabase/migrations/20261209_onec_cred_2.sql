-- Пароль «Робота» 1С, этап 1 — доработка после проверки кода (09.12.2026): адрес базы только в однозначном виде.
-- Повторяет onecBase в supabase/functions/_shared/onec_auth.ts (случаи — onec_auth_test.ts, CASES):
--   хост — только латиница (нижний регистр только ASCII), цифры, «.» и «-», с точкой, последняя часть начинается с буквы
--   (никаких IP, [::1], имён без точки, «\», «%», юникода, точки на конце); порт 1–65535 без ведущих нулей, :443 убирается;
--   в пути нет «\», пробелов, %2e, %2f, %5c, «/./», «/../». Не подходит — null.
create or replace function private.onec_base(p_url text)
returns text language plpgsql immutable set search_path = '' as $$
declare u text; m text[]; hp text[]; v_name text; v_port text; v_path text;
begin
  u := regexp_replace(regexp_replace(btrim(coalesce(p_url, '')), '#.*$', ''), '/+$', '');
  m := regexp_match(u, '^[hH][tT][tT][pP][sS]://([^/?#]+)(/[^?#]*)?$');
  if m is null then return null; end if;
  hp := regexp_match(translate(m[1], 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz'), '^([a-z0-9.-]+)(:([0-9]{1,5}))?$');
  if hp is null then return null; end if;
  v_name := hp[1]; v_port := hp[3];
  if v_name !~ '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]([a-z0-9-]*[a-z0-9])?$' then return null; end if;
  if v_port is not null and (v_port !~ '^[1-9][0-9]*$' or v_port::int > 65535) then return null; end if;
  v_path := regexp_replace(coalesce(m[2], ''), '/+$', '');
  if v_path ~ '[\\[:space:]]' or v_path ~* '%2e|%2f|%5c' or v_path ~ '(^|/)\.\.?(/|$)' then return null; end if;
  return 'https://' || v_name || case when v_port is not null and v_port <> '443' then ':' || v_port else '' end || v_path;
end $$;
