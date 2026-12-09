// Самопроверка адреса базы 1С и генератора пароля: deno test supabase/functions/_shared/onec_auth_test.ts
// onecBase должен совпадать с private.onec_base в SQL (20261209_onec_cred.sql).
import { onecBase, onecGenPassword, onecLoginOk } from './onec_auth.ts';

const eq = (a: unknown, b: unknown) => { if (a !== b) throw new Error('ожидалось ' + JSON.stringify(b) + ', получено ' + JSON.stringify(a)); };

// [адрес, ожидаемая база или null — отказ]. Те же случаи сверяются с private.onec_base на esep-test.
export const CASES: [string, string | null][] = [
  ['https://www.trever.freeddns.org:444/JNEsepx/', 'https://www.trever.freeddns.org:444/JNEsepx'],
  ['HTTPS://VC04.vci.kz:443/База_1#/x', 'https://vc04.vci.kz/База_1'],
  [' https://h.kz/b// ', 'https://h.kz/b'],
  ['https://vc04.vci.kz', 'https://vc04.vci.kz'],
  ['https://vc04.vci.kz/Base Name', null],
  ['https://vc04.vci.kz/ТОО%20Мечта', 'https://vc04.vci.kz/ТОО%20Мечта'],
  ['http://vc04.vci.kz/a', null],
  ['https://user@evil.kz/a', null],
  ['https://h.kz/a?x=1', null],
  ['', null],
  ['https://evil.com\\vc04.vci.kz/base', null],
  ['https://vc04%2evci.kz/b', null],
  ['https://vc04.vci.kz/b\\..\\c', null],
  ['https://vc04.vci.kz/b/../c', null],
  ['https://vc04.vci.kz/b/./c', null],
  ['https://vc04.vci.kz/b/%2e%2e/c', null],
  ['https://vc04.vci.kz/b%2Fc', null],
  ['https://вц04.kz/b', null],
  ['https://vc04.vci.kz:0443/b', null],
  ['https://vc04.vci.kz:99999/b', null],
  ['https://vc04.vci.kz./b', null],
  ['https://.vc04.vci.kz/b', null],
  ['https://vc04..vci.kz/b', null],
  ['https://127.0.0.1/b', null],
  ['https://[::1]/b', null],
  ['https://kong:8000/b', null],
  ['https://localhost/b', null],
  ['https://-a.kz/b', null],
];
Deno.test('адрес базы 1С', () => {
  for (const [u, want] of CASES) {
    let got: string | null = null;
    try { got = onecBase(u); } catch (e) { if ((e as Error).name !== 'OnecError') throw e; }
    if (got !== want) throw new Error(JSON.stringify(u) + ': ожидалось ' + JSON.stringify(want) + ', получено ' + JSON.stringify(got));
  }
});

Deno.test('логин «Робота»', () => {
  eq(onecLoginOk('Робот'), true);
  eq(onecLoginOk(''), false);
  eq(onecLoginOk('Ро:бот'), false);
});

Deno.test('пароль «Робота»', () => {
  const p = onecGenPassword();
  eq(p.length, 24);
  eq(/^[A-HJ-NP-Za-km-z2-9]+$/.test(p), true);
  eq(onecGenPassword() === p, false);
});

Deno.test('шифрование пароля привязано к адресу и логину', async () => {
  const raw = crypto.getRandomValues(new Uint8Array(32)); let s = ''; raw.forEach((x) => (s += String.fromCharCode(x)));
  Deno.env.set('ONEC_KEY', btoa(s));
  const m = await import('./onec_auth.ts?key=' + Date.now());
  const A = 'https://vc04.vci.kz/a', B = 'https://vc04.vci.kz/b';
  const e = await m.onecSeal(A, 'Робот', 'Пароль-123');
  eq(e.ct.includes('Пароль'), false);
  eq(await m.onecOpen(A, 'Робот', e), 'Пароль-123');
  let failed = 0;
  for (const [b, l] of [[B, 'Робот'], [A, 'Бухгалтер']]) { try { await m.onecOpen(b, l, e); } catch (x) { if ((x as Error).name === 'OnecError') failed++; } }
  eq(failed, 2);
  try { await m.onecOpen(A, 'Робот', { ...e, kid: 'deadbeef' }); throw new Error('чужой ключ должен отклоняться'); } catch (x) { eq((x as Error).name, 'OnecError'); }
});
