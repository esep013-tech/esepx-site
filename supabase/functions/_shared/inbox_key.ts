// Открытые ключи компьютера ESEP для почтового ящика — копия cabinet/inbox-key.json (бой) и cabinet/inbox-key-test.json (тест)
// для сервера (копия пароля «Робота» 1С в хранилище, _shared/inbox_seal.ts). Сервер ключ с сайта не скачивает: подмена файла на хостинге
// = пароли под чужой ключ. Закрытые ключи — только на компьютере ESEP. При смене ключа (inbox-keygen.ps1) менять ОБА места:
// cabinet/inbox-key*.json и этот файл (ops/esep-pc/README.md, шаг 7.2); kid должен быть в private.settings inbox_kids.
// Проверка совпадения с файлами кабинета — inbox_seal_test.ts.
export const INBOX_KEY_PROD = {
  kid: "2026-12-08",
  spki: "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAu98Tyf1BFlzNwtOPoEB+ptetDKfBibeqW+WT17nsChqKcDvansfXfT73IpNzOi0d2YecKNgFR5cU278BQ9FpqvKZe3q3l/fFV7Krcc2FdQssFZ7ufP2uBH9+VxmoRErC3fMkYXuAGWoiFiYWRNkNpU8uz7VJcmh1x/CKwZY8lp5JVpw/QCWYKc3kaaaShr3pUHsOLQiyREaXbIOOwEWNsuKnlMoqrS+60LrdZGxZUV8DnOx6SE5rAJDgZZzTvcGOSErCtSjqEXkfL/vCKaD7MhROV0zt9M2yVJpFLNZD7uQlTJy9SXvvlg+3kNWSPxyHiePFGL46Sno6hs5T41pEAC6FK5TLyJI93JSVLO9aWThfM+GDKiyc+47O6HicFiidcQDR7/fAl+k92vC5EzXGnSddCsMuC0Xa/k4Idi5QOfaEUPGGHQmIRvZ98bHHNmPFx7sVWG8MVYBioHNMII20mvPetFjXOMF0Uuk4p64oQh4XrZsg/gg6m6axyQUd7ATPVqgsthNr7MlNP04aL4y537nYdM08mhxhKRND7KOZsfSsC8roHv/EUxIOEWjxQFGa2yZbOnvtgzygtiZb7F2b/DgYzQ6+zYkTfXVSYUTcBCgKXjEWoptsfe7j0L7GGjh4eCcdZKcESdaZeEz3PBki0TwIhaaMmQmE0lQMCKmjLfECAwEAAQ==",
  fp: "1696254e8ef5aa2464885b40ab01d2e0d90649a22117b3c7fdda17e9a5fec729",
};
export const INBOX_KEY_TEST = {
  kid: "test-2026-12-10",
  spki: "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAwhRJpOKyCn0irJWEN5kfc4UCEWTgg45yQcaY0j2r2DzWmivNUlzWBrIlgYZCHaC6DNDDwffzoWfomwqUHM8DrdmmHvmPGGrIw18SFlfSoUXfLWrhrN7Oi7XzPx7qqJzG0YTGiJoEcEJsgfHhlwQqoUMdgzRYZUvkohr6N4i9/FiytMdDY0gOT9YN2vqjj1zJ9dlWeP1l6bgyiwgj5Qy8YyP8fiZHLe9pWU1HKkZxPr0MrOcawTRcjH14MkHbydA/O6d9GgeOjO16cKZfhjSyWOrLhKEELVnRJh0bSiwV1DxGQ0JPMZrdxv84Gfn+oc2cT4MJSon4PSxFfnqXwRPswbe6IzIWk4A6HJz7i7x2nHdIiTqO54Vn5lR6npn2h4CIgSD2E0gcnzEYtclQtOjG9FBTSQUufqF8yvBU77VVx47vHrdTPiF554wBfOFTZiGp9tCayvcwKMBnV72yg2sEWHFpsQkrlVzLxjh2ftn+MiTRpFWmWxB5MO+uxIw8vaE2eHaEEO/Agk4p5yLF6uKGgZk3ZqGYwTo80IK255vFO1Ri14EzVJLu8CUlcgxqiJ3tsqpD+UjN0jVdAcCVY36QDkxsAbl+uE+Fyp1nrf5v8ufoqgs1c8jvK4PFcmT3CihLZdhmNx1cpsYDMShMnWDzrtSU0f1zpBei3Fr79Sa8SIUCAwEAAQ==",
  fp: "ace426529c215f50fc476ed2aef2761b7876eb65c00008b2cba720989e1b7f27",
};
