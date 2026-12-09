// Самопроверка адреса базы 1С и генератора пароля: deno test supabase/functions/_shared/onec_auth_test.ts
// onecBase должен совпадать с private.onec_base в SQL (20261209_onec_cred.sql).
import { onecBase, onecGenPassword } from './onec_auth.ts';

const eq = (a: unknown, b: unknown) => { if (a !== b) throw new Error('ожидалось ' + JSON.stringify(b) + ', получено ' + JSON.stringify(a)); };
const bad = (u: string) => { try { onecBase(u); } catch { return; } throw new Error('адрес должен отклоняться: ' + u); };

Deno.test('адрес базы 1С', () => {
  eq(onecBase('https://www.trever.freeddns.org:444/JNEsepx/'), 'https://www.trever.freeddns.org:444/JNEsepx');
  eq(onecBase('HTTPS://VC04.vci.kz:443/База_1#/x'), 'https://vc04.vci.kz/База_1');
  eq(onecBase(' https://h.kz/b// '), 'https://h.kz/b');
  bad('http://vc04.vci.kz/a');
  bad('https://user@evil.kz/a');
  bad('https://h/a?x=1');
  bad('');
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
