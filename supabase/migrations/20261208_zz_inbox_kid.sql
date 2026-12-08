-- Почтовый ящик ЭЦП: разрешить боевой ключ компьютера ESEP (keygen 08.12.2026, отпечаток 1696 254e … a5fe c729; сверила Жанна).
update private.settings set v = '2026-12-08' where k = 'inbox_kids';
insert into private.settings (k, v) select 'inbox_kids', '2026-12-08' where not exists (select 1 from private.settings where k = 'inbox_kids');
