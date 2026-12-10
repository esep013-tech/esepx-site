-- Вкладка фирмы «Настройки фирмы» теперь называется «Карточка фирмы» (решение Жанны 10.12.2026 21:35; карточка docs/tasks/2026-12-10-nastroyki-firmy-nazvanie.md).
-- Новые задачи, сообщения и ошибки из SQL-функций — с новым названием. Тела функций не переписываем целиком (их правят и другие ветки):
-- берём текущее определение каждой функции, где встречается старое название, и меняем только слова. Повторный запуск ничего не меняет.
-- Старые задачи и сообщения в базе не трогаем — ссылки в них (#f-<id>/team) работают.
do $$ declare r record; d text; n text;
begin
  for r in
    select p.oid from pg_proc p join pg_namespace s on s.oid = p.pronamespace
    where s.nspname in ('public', 'private') and p.prokind = 'f'
      and (p.prosrc like '%Настройки фирмы%' or p.prosrc like '%Настройках фирмы%' or p.prosrc like '%Настроек фирмы%')
  loop
    d := pg_get_functiondef(r.oid);
    n := replace(replace(replace(d, '«Настройки фирмы»', '«Карточка фирмы»'), '«Настройках фирмы»', '«Карточке фирмы»'), '«Настроек фирмы»', '«Карточки фирмы»');
    if n <> d then
      begin execute n;
      exception when others then raise notice 'firma_nazvanie: % не обновлена: %', r.oid::regprocedure, sqlerrm;
      end;
    end if;
  end loop;
end $$;
