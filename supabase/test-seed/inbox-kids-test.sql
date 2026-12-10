-- ТОЛЬКО esep-test (ovupvwfxkueisrdputys): разрешить тестовый ключ ящика компьютера ESEP test-2026-12-10 (шаг 01 набора ESEP-тест, 10.12.2026).
-- Не миграция: файлы supabase/migrations/ применяет боевой сервер. Прежний test-2026-12-08 оставлен (его конверты — проверка «не забрал»).
update private.settings set v = 'test-2026-12-10,test-2026-12-08' where k = 'inbox_kids';
insert into private.settings (k, v) select 'inbox_kids', 'test-2026-12-10,test-2026-12-08' where not exists (select 1 from private.settings where k = 'inbox_kids');
