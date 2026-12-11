-- Даты запрета изменения: галочки клиента сайт больше не переключает (решение Жанны 11.12.2026 10:27, карточка docs/tasks/2026-12-11-daty-zapreta-sait.md).
-- 1С не принимает запись констант дат запрета через OData (405), поэтому «Роботу» — своя дата запрета 01.01.2000 (её задаёт обработка «Подключение ESEP»).
-- Сторож daty-watch больше не нужен: снять задание, если оно есть. Таблицу private.daty_zapreta и функции daty_* не удаляем — просто не используются.
do $$
declare v_id bigint;
begin
  if to_regclass('cron.job') is null then return; end if;
  select jobid into v_id from cron.job where jobname = 'daty-watch';
  if v_id is not null then perform cron.unschedule(v_id); end if;
end $$;
