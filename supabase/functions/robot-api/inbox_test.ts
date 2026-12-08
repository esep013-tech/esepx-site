// Самопроверка почтового ящика ЭЦП: deno test supabase/functions/robot-api/inbox_test.ts
import { inboxAdminText, inboxCode, inboxFile, inboxGostSkipText, inboxGostText } from './inbox.ts';

const eq = (a: unknown, b: unknown) => { const x = JSON.stringify(a), y = JSON.stringify(b); if (x !== y) throw new Error('ожидалось ' + y + ', получено ' + x); };

Deno.test('ответ компьютера: только несекретные поля, даты и ИИН/БИН приводятся', () => {
  eq(inboxFile({ pending: 'true', name: ' AUTH_RSA256_x.p12 ', valid_from: '01.02.2026', valid_to: '2027-02-01T10:00:00', owner_iin: '880101300022', owner_bin: '12345',
    password: 'секрет', path: 'C:\\ESEP\\ЭЦП\\880101300022\\a.p12', b64: 'AAAA', checked: true }),
    { name: 'AUTH_RSA256_x.p12', valid_from: '2026-02-01', valid_to: '2027-02-01', owner_iin: '880101300022', checked: true, pending: 'true' });
  eq(inboxFile({ name: 'GOST512_x.p12', alg: 'ГОСТ', checked: 'false', need_check: 'true' }), { name: 'GOST512_x.p12', alg: 'ГОСТ', checked: 'false', need_check: 'true' });
});

Deno.test('пустой и неверный ответ', () => { eq(inboxFile(null), {}); eq(inboxFile([1, 2]), {}); eq(inboxFile('x'), {}); });

Deno.test('коды отказа', () => { eq(inboxCode('bad_password'), 'bad_password'); eq(inboxCode(''), 'temp'); eq(inboxCode('Vault-Down!'), 'vaultdown'); });

Deno.test('сообщение администратору — без названия фирмы, только про ЭЦП', () => {
  eq(inboxAdminText({ kind: 'ecp', replaced: false, valid_to: '2027-02-01' }, 'Фирма №3'), 'Фирма №3: принят новый ключ ЭЦП (до 01.02.2027) — в хранилище ESEP.');
  eq(inboxAdminText({ kind: 'ecp', replaced: true, valid_to: null }, 'Фирма №3'), 'Фирма №3: заменён ключ ЭЦП — в хранилище ESEP.');
  eq(inboxAdminText({ kind: 'esf' }, 'Фирма №3'), '');
  eq(inboxAdminText({ kind: 'ecp', pending: true }, 'Фирма №3'), 'Фирма №3: загружен ключ ЭЦП, который компьютер ESEP не проверил — ждёт ручной проверки, роботы пока работают с прежним ключом.');
  eq(inboxAdminText({ kind: 'ecp', replaced: false, need_check: true }, 'Фирма №3'), 'Фирма №3: принят новый ключ ЭЦП — в хранилище ESEP; срок и пароль не проверены — нужна ручная проверка.');
  // ключ ГОСТ, прочитанный браузером, — как RSA (решение Жанны 08.12.2026 22:57)
  eq(inboxAdminText({ kind: 'ecp', replaced: true, valid_to: '2027-03-11' }, 'Фирма №3'), 'Фирма №3: заменён ключ ЭЦП (до 11.03.2027) — в хранилище ESEP.');
});

Deno.test('ключ прежней схемы переключён компьютером ESEP', () => {
  eq(inboxGostText({ mode: 'pending', valid_to: '2027-03-11' }, 'Фирма №3'), 'Фирма №3: ключ ЭЦП, загруженный раньше и прочитанный браузером, переключён компьютером ESEP (до 11.03.2027).');
  eq(inboxGostText({ mode: 'active' }, 'Фирма №3'), 'Фирма №3: ключ ЭЦП, загруженный раньше и прочитанный браузером, подтверждён компьютером ESEP.');
});

Deno.test('ключ прежней схемы сам не переключить — причина администратору', () => {
  eq(inboxGostSkipText('wrong_owner', 'ключ выписан на БИН 111111111111, а фирма — 850726400357'), 'владелец ключа не совпадает: ключ выписан на БИН 111111111111, а фирма — 850726400357');
  eq(inboxGostSkipText('vault_nothing', 'в хранилище нет непроверенного ключа этой фирмы'), 'в хранилище нет непроверенного ключа этой фирмы');
  eq(inboxGostSkipText('expired', ''), 'срок ключа закончился');
});
