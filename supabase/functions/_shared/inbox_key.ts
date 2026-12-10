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
  kid: "test-2026-12-08",
  spki: "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAyDzq2W1ABSZUaxu3W4U2SNCL81Gq6I3F0v5IaybZfRUMbG1b3kTSOr0wGsTfMftsheaQniyLExxXDM8UTe1k1bRPa/JrSeGDJgP5a6FyZuqLeDs6qTg6UGZSBgpOrafvmxvP9ZCkGxot0iHtIwAgc6M+p5vJX6ev7x01S4Uma+uuewEBUaGWvSwsQpIvI7ynfSkZ+t7qOt6JsSIQUMkyHHVkV8Oxk6AEq8T4Ab5LZODuAtREb2NwtBOxhMu0+zQkcBqil20KkVtiHLB980s9jlMlcmUg8az5oHLAtHSg6zK+0dJFAGBNXRbapT9MFhOMyDpjsPtku+PpdCix2fnmoeFbvaTAV1t0HdWfCB6osCZe7YpP5AHXS+TzZGwSp+Eu1Q1E7Hf5CFjrF57ypUiZ0kWlrXS62nl/AQB/DH2LYdi5m9Tbjsiqx1fWCfEjGuMwFV+pqSVQ/MxohaneWwtww+FZmP0gMRsQeJFp2l3Sxi+co4dSaNQdT3RzmPeIjA2Wg0eRjyySfYmT1CD4eqLB0fAgcvyYy7kPHKva9WTZ64EIUU8tTdPxF3VQRJJ1nvksKi3a7aVrnBywlGWHePD2hNN9KxKr703OE8NvVfWaNa+gL/L7umrYs6pZ1hYXzjHjMVNEMk0aG4GhQgy6OkmRQXcTHaWEDKo0xLTqVTJNerkCAwEAAQ==",
  fp: "e50a5b203d578ae42b22de1b2770767b2904b009e88d36b84c1846b66a61fd72",
};
