-- Задачи и сообщения по заявкам на копию ключа/пароля ведут сразу на блок «Потеряли ключ ЭЦП или пароль?» (#f-<id>/team/sout), а не в начало страницы фирмы
-- (карточка docs/tasks/2026-12-10-uteryannye-klyuchi-melochi.md). Функции переопределяют и другие файлы этого дня (20261210_secret_out.sql, 20261210_telefon.sql),
-- поэтому тела целиком не повторяем: в текущем определении меняем только адрес ссылки. Повторный запуск ничего не меняет.
do $$ declare r record; d text;
begin
  for r in
    select p.oid from pg_proc p join pg_namespace s on s.oid = p.pronamespace
    where (s.nspname, p.proname) in (('public', 'secret_out_request'), ('public', 'admin_secret_out_decide'), ('public', 'secret_out_error'), ('private', 'secret_out_tick'))
  loop
    d := pg_get_functiondef(r.oid);
    if position('/team).' in d) > 0 then
      begin execute replace(d, '/team).', '/team/sout).');
      exception when others then raise notice 'secret_out_links: % не обновлена: %', r.oid::regprocedure, sqlerrm;
      end;
    end if;
  end loop;
end $$;
