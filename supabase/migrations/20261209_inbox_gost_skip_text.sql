-- Текст задачи администратору «Проверить ГОСТ-ключ … и переключить» из inbox_gost_skip без повтора (карточка docs/tasks/2026-12-09-melochi.md).
-- Было: «Компьютер ESEP не смог его проверить: компьютер ESEP не переключил ключ сам — <причина>.»
-- Стало: «Компьютер ESEP не смог его проверить: <причина>.» — начало фразы уже даёт private.ecp_gost_task.
-- Прежние файлы 20261209_* не меняются (уже применены); здесь — только новая версия функции, остальное как было.
create or replace function public.inbox_gost_skip(p_company uuid, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_txt text := left(coalesce(nullif(btrim(p_text), ''), 'причина не указана'), 300); n int;
begin
  update public.firm_secrets set check_error = 'manual: ' || v_txt, check_at = now()
  where company_id = p_company and kind = 'ecp' and coalesce(check_error, '') not like 'manual:%'
    and (status = 'check' or (status = 'ok' and coalesce(file->>'need_check', '') = 'true'));
  if not found then return jsonb_build_object('ok', true, 'already', true); end if;
  insert into public.secret_log(company_id, kind, action, note) values (p_company, 'ecp', 'check_try', left('не переключён компьютером ESEP: ' || v_txt, 200));
  n := private.ecp_gost_task(p_company, v_txt);
  return jsonb_build_object('ok', true, 'task', n > 0);
end $$;
revoke all on function public.inbox_gost_skip(uuid, text) from public, anon, authenticated;
grant execute on function public.inbox_gost_skip(uuid, text) to service_role;
