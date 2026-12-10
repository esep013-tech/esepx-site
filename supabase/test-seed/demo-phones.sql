-- Только esep-test: фиктивные телефоны для связи демо-учёткам (карточка 2026-12-10-telefon-obyazatelno.md),
-- чтобы тестировщик и переключатель ролей не упирались в экран «Укажите телефон». В бой не применять.
insert into private.user_phone(user_id, phone, set_at)
select u.id, '+7700000000' || n, now() - interval '30 days'
from (values ('esep013@gmail.com', 1), ('esep013+rukovoditel@gmail.com', 2), ('esep013+glavbuh@gmail.com', 3),
             ('esep013+operator@gmail.com', 4), ('esep013+soprovozhdenie@gmail.com', 5), ('esep013+vladelec@gmail.com', 6),
             ('esep013+claudetest@gmail.com', 7)) v(email, n)
join auth.users u on lower(u.email) = v.email
on conflict (user_id) do nothing;
