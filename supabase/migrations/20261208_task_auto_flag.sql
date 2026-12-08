-- my_tasks: признак ak — задача создана кабинетом или роботом (есть auto_key). По нему кабинет делит текст задачи на суть и «Как сделать»;
-- ручные задачи показываются как раньше, без деления (замечание тестировщика 08.12.2026: «Позвонить клиенту\nПроверьте договор»).
-- Тело my_tasks есть только в базе — правка заменой строки, как в 20261207_gov_req_task.sql; повторно не добавляет.
do $$
declare d text;
begin
  d := pg_get_functiondef('public.my_tasks()'::regprocedure);
  if position('''ak'',' in d) = 0 then
    if position('''opts'', t.opts,' in d) = 0 then raise notice 'my_tasks: не найдено место для признака ak — пропущено';
    else
      d := replace(d, '''opts'', t.opts,', '''opts'', t.opts, ''ak'', t.auto_key is not null,');
      execute d;
    end if;
  end if;
end $$;
