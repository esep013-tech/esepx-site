-- ТОЛЬКО ТЕСТ (ветка test, сервер db.esepx.kz в режиме теста): вход для проверки Claude.
-- Демо-пользователь «Тест Claude» есть только в тестовой базе; в основной такого нет, запрос ничего не меняет.
-- В файле только хеш bcrypt, самого пароля здесь нет.
update auth.users set encrypted_password = '$2b$10$AQBOlD2I.WK/sfgZZEjGdu9goz9DwK.NR0.K6CKI.sea5dvKr1zQy', email_confirmed_at = coalesce(email_confirmed_at, now())
 where email = 'esep013+claudetest@gmail.com';
