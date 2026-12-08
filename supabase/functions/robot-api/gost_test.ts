// Самопроверка автопроверки ГОСТ-ключа: deno test supabase/functions/robot-api/gost_test.ts
import { gostAdminText, gostCert, gostCode, gostVerdict } from './gost.ts';

const eq = (a: unknown, b: unknown) => { const x = JSON.stringify(a), y = JSON.stringify(b); if (x !== y) throw new Error('ожидалось ' + y + ', получено ' + x); };

Deno.test('сертификат со страницы: только несекретное, даты и ИИН/БИН приводятся', () => {
  eq(gostCert({ iin: '880101300022', bin: '12345', owner: ' Утебаева  Жанна ', from: '01.02.2026', to: '2027-02-01T10:00:00Z', issuer: 'ҰЛТТЫҚ КУӘЛАНДЫРУШЫ ОРТАЛЫҚ (GOST) 2022',
    alg: 'ГОСТ 34.10-2015 (512)', serial: '1A:2B cc', password: 'секрет', cms: 'MIIG...' }),
    { owner_iin: '880101300022', owner_name: 'Утебаева Жанна', valid_from: '2026-02-01', valid_to: '2027-02-01', issuer: 'ҰЛТТЫҚ КУӘЛАНДЫРУШЫ ОРТАЛЫҚ (GOST) 2022', alg: 'ГОСТ 34.10-2015 (512)', serial: '1a2bcc' });
  eq(gostCert('{"owner_bin":"990140000011","valid_to":"2028-01-01"}'), { owner_bin: '990140000011', valid_to: '2028-01-01' });
  eq(gostCert(null), {}); eq(gostCert('не json'), {}); eq(gostCert([1]), {});
});

Deno.test('коды', () => { eq(gostCode('bad_password'), 'bad_password'); eq(gostCode(''), 'temp'); eq(gostCode('NCALayer!'), 'ncalayer'); eq(gostCode('OK'), 'ok'); });

Deno.test('итог: ИП — ИИН владельца, ТОО — БИН организации, срок', () => {
  const T = '2026-12-09';
  eq(gostVerdict('880101300022', 'ok', { owner_iin: '880101300022', valid_to: '2027-01-01' }, T), { ok: true, code: 'ok', text: '' });
  eq(gostVerdict('990140000011', 'ok', { owner_iin: '800101300011', owner_bin: '990140000011', valid_to: '2027-01-01' }, T), { ok: true, code: 'ok', text: '' });
  eq(gostVerdict('990140000011', 'ok', { owner_iin: '800101300011', valid_to: '2027-01-01' }, T).code, 'wrong_owner');
  // ИП, который руководит ТОО: ключ ТОО (БИН организации + ИИН ИП) — не ключ ИП
  eq(gostVerdict('800101300011', 'ok', { owner_iin: '800101300011', owner_bin: '990140000011', valid_to: '2027-01-01' }, T),
    { ok: false, code: 'wrong_owner', text: 'ключ выписан на БИН 990140000011, а фирма — 800101300011' });
  eq(gostVerdict('', 'ok', { owner_iin: '800101300011', valid_to: '2027-01-01' }, T).code, 'robot_error');
  eq(gostVerdict('880101300022', 'ok', { owner_iin: '880101300022', valid_from: '2026-12-10', valid_to: '2027-01-01' }, T).code, 'not_yet');
  eq(gostVerdict('990140000011', 'ok', { owner_bin: '990240000033', valid_to: '2027-01-01' }, T).text, 'ключ выписан на БИН 990240000033, а фирма — 990140000011');
  eq(gostVerdict('880101300022', 'ok', { owner_iin: '880101300022' }, T).code, 'robot_error');
  eq(gostVerdict('880101300022', 'ok', { owner_iin: '880101300022', valid_to: '2026-12-08' }, T), { ok: false, code: 'expired', text: 'срок ключа закончился 08.12.2026' });
  eq(gostVerdict('880101300022', 'ok', { owner_iin: '880101300022', valid_to: '2026-12-09' }, T).ok, true);
  eq(gostVerdict('880101300022', 'bad_password', {}, T), { ok: false, code: 'bad_password', text: '' });
});

Deno.test('сообщение администратору — без названия фирмы', () => {
  eq(gostAdminText({ result: 'ok', mode: 'pending', valid_to: '2027-02-01' }, 'Фирма №3'), 'Фирма №3: ГОСТ-ключ ЭЦП проверен компьютером ESEP и переключён (до 01.02.2027).');
  eq(gostAdminText({ result: 'ok', mode: 'active', valid_to: null }, 'Фирма №3'), 'Фирма №3: ГОСТ-ключ ЭЦП проверен компьютером ESEP.');
  eq(gostAdminText({ result: 'rejected', code: 'bad_password', mode: 'pending' }, 'Фирма №3'), 'Фирма №3: ГОСТ-ключ ЭЦП не принят — пароль не подходит к ключу; роботы работают с прежним ключом.');
  eq(gostAdminText({ result: 'temp', code: 'ncalayer', tries: 1, task: false }, 'Фирма №3'), '');
  eq(gostAdminText({ result: 'temp', code: 'ncalayer', tries: 3, task: true }, 'Фирма №3'), 'Фирма №3: ГОСТ-ключ ЭЦП не удалось проверить (NCALayer не ответил, попыток 3) — задача в кабинете.');
});
