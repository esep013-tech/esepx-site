-- 06.12.2026 Вид счёта и валюта — из банковской выписки (решение Жанны 06.12.2026 14:27; карточка docs/tasks/2026-12-06-kartochka-firmy.md).
-- Кабинет разбирает выписку на компьютере пользователя (cabinet/bank.js) и знает ИИК счёта, вид («По Депозиту за период…» у Kaspi → депозит)
-- и валюту («KZ… (USD)» у Halyk, ₸ у депозита Kaspi). Эта функция у счёта фирмы с этим ИИК в requisites.banks отмечает только:
--   [5] валюта — если выписка её знает; [6] 'dep' — если выписка депозитная; [7] 'выписка' — если счёт только что добавлен кнопкой из выписки.
-- Остальное в строке не трогает, новых счетов не создаёт (добавление — прежняя firm_bank_account_add, по кнопке «Добавить в реквизиты»).
-- Строка короче 6 элементов (старый вид) дополняется: [3] '' (не основной), [4] '1' (как раньше: нет отметки — «в реквизитах»), [5] ''.
-- Права — как у firm_bank_account_add: участник фирмы, который загружает выписку. Возвращает {changed, requisites}.
-- Повторяемая: create or replace.
create or replace function public.firm_bank_from_statement(p_company uuid, p_iik text, p_dep boolean default false, p_cur text default '', p_from_stmt boolean default false)
returns jsonb language plpgsql security definer set search_path to '' as $function$
declare req jsonb; bk jsonb; r jsonb; nr jsonb; i int; ch boolean := false;
  v_iik text := upper(regexp_replace(coalesce(p_iik, ''), '\s', '', 'g'));
  v_cur text := upper(regexp_replace(coalesce(p_cur, ''), '[^A-Za-z]', '', 'g'));
  pad jsonb := '["", "", "", "", "1", "", "", ""]'::jsonb;
begin
  if not private.is_member(p_company) then raise exception 'Нет доступа к фирме'; end if;
  if v_iik !~ '^KZ[0-9A-Z]{18}$' then return jsonb_build_object('changed', false); end if;
  select coalesce(c.requisites, '{}'::jsonb) into req from public.companies c where c.id = p_company for update;
  if not found then raise exception 'Фирма не найдена'; end if;
  bk := case when jsonb_typeof(req -> 'banks') = 'array' then req -> 'banks' else '[]'::jsonb end;
  for i in 0 .. jsonb_array_length(bk) - 1 loop
    r := bk -> i;
    continue when jsonb_typeof(r) <> 'array'
      or not exists (select 1 from jsonb_array_elements_text(r) t(s) where upper(regexp_replace(t.s, '\s', '', 'g')) = v_iik);
    nr := r;
    while jsonb_array_length(nr) < 6 loop nr := nr || jsonb_build_array(pad -> jsonb_array_length(nr)); end loop;
    if v_cur ~ '^[A-Z]{3}$' and coalesce(nr ->> 5, '') <> v_cur then nr := jsonb_set(nr, '{5}', to_jsonb(v_cur)); end if;
    if p_dep or p_from_stmt then while jsonb_array_length(nr) < 7 loop nr := nr || '[""]'::jsonb; end loop; end if;
    if p_dep and coalesce(nr ->> 6, '') <> 'dep' then nr := jsonb_set(nr, '{6}', '"dep"'::jsonb); end if;
    if p_from_stmt then
      while jsonb_array_length(nr) < 8 loop nr := nr || '[""]'::jsonb; end loop;
      if coalesce(nr ->> 7, '') <> 'выписка' then nr := jsonb_set(nr, '{7}', '"выписка"'::jsonb); end if;
    end if;
    if nr is distinct from r then bk := jsonb_set(bk, array[i::text], nr); ch := true; end if;
  end loop;
  if ch then
    req := req || jsonb_build_object('banks', bk);
    update public.companies c set requisites = req where c.id = p_company;
  end if;
  return jsonb_build_object('changed', ch, 'requisites', case when ch then req end);
end $function$;
revoke all on function public.firm_bank_from_statement(uuid, text, boolean, text, boolean) from public, anon;
grant execute on function public.firm_bank_from_statement(uuid, text, boolean, text, boolean) to authenticated, service_role;
