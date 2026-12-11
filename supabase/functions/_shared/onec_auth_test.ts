// Самопроверка адреса базы 1С и генератора пароля: deno test --allow-env --allow-read supabase/functions/_shared/onec_auth_test.ts
// onecBase должен совпадать с private.onec_base в SQL (последняя версия — 20261209_onec_cred_3.sql); CASES прогоняются и там.
import { onecBase, onecGenPassword, onecLoginOk } from './onec_auth.ts';

const eq = (a: unknown, b: unknown) => { if (a !== b) throw new Error('ожидалось ' + JSON.stringify(b) + ', получено ' + JSON.stringify(a)); };

// [адрес, ожидаемая база или null — отказ]. Те же случаи сверяются с private.onec_base на esep-test.
export const CASES: [string, string | null][] = [
  ['https://www.trever.freeddns.org:444/JNEsepx/', 'https://www.trever.freeddns.org:444/JNEsepx'],
  ['HTTPS://VC04.vci.kz:443/База_1#/x', 'https://vc04.vci.kz/База_1'],
  ['https://h.kz/b//', 'https://h.kz/b'],
  [' https://h.kz/b', null],
  ['https://h.kz/b ', null],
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
  ['https://h.kz/b\t', null],
  ['https://h.kz/b\n', null],
  ['https://h.kz/b\r\n', null],
  [' https://h.kz/b', null],
  ['﻿https://h.kz/b', null],
  ['https://h.kz/b ', null],
  ['https://h.kz/b​c', null],
  ['https://h.kz/b\u0001c', null],
  ['https://h.kz/b\u007fc', null],
  ['https://h.kz/b%00c', null],
  ['https://h.kz/b%3fc', null],
  ['https://h.kz/b%23c', null],
  ['https://h.kz/b%252e', null],
  ['https://h.kz/b%zz', null],
  ['https://h.kz/b%', null],
  ['https://h.kz/b%4', null],
  ['https://h.kz//b', null],
  ['https://h.kz/b//c', null],
  ['https://xn--a.kz/b', null],
  ['https://a.xn--p1ai/b', null],
  ['https://h.kz/b#x\ny', null],
  ['https://h.kz/b%D0%91', 'https://h.kz/b%D0%91'],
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

Deno.test('адрес 1С во внутреннюю сеть — отказ (DNS)', async () => {
  const { _onecTest } = await import('./onec_auth.ts');
  for (const ip of ['127.0.0.1', '10.1.2.3', '172.16.0.1', '172.31.255.1', '192.168.1.1', '169.254.1.1', '100.64.0.1', '0.0.0.0', '224.0.0.1', '::1', '::', 'fc00::1', 'fd12::1', 'fe80::1', '::ffff:10.0.0.1', 'мусор'])
    eq(_onecTest.ipPrivate(ip), true);
  for (const ip of ['8.8.8.8', '185.22.64.10', '172.32.0.1', '100.128.0.1', '2a00:1450:4001::1'])
    eq(_onecTest.ipPrivate(ip), false);
});

Deno.test('NAT64 и IPv4-mapped — решаем по встроенному IPv4', async () => {
  const { _onecTest } = await import('./onec_auth.ts');
  for (const ip of ['64:ff9b::a00:1', '64:ff9b::10.0.0.1', '0064:ff9b:0000:0000:0000:0000:0a00:0001', '::ffff:10.0.0.1', '::ffff:a00:1', '::ffff:127.0.0.1',
    '0:0:0:0:0:ffff:c0a8:0101', '64:ff9b:1::6ded:6e22', '::7f00:1', '::ffff:0:0', 'fe80::1%eth0', '1::2::3', '64:ff9b::1:2:3:4:5:6:7', 'gggg::1',
    '::ffff:0:a00:1', '::ffff:0:10.0.0.1', '::ffff:0:7f00:1', '::ffff:ffff:7f00:1', 'fec0::1', '100::1', '2002:a00:1::1', '2002:7f00:1::1'])
    eq(_onecTest.ipPrivate(ip), true);
  for (const ip of ['64:ff9b::6ded:6e22', '64:ff9b::109.233.110.34', '0064:FF9B:0000:0000:0000:0000:6DED:6E22', '::ffff:185.146.0.131', '::ffff:b992:83',
    '0:0:0:0:0:ffff:8.8.8.8', '[2a00:1450:4001::1]', '2001:4860:4860::8888', '::ffff:109.233.110.34', '2002:6ded:6e22::1', '100:0:0:1::1'])
    eq(_onecTest.ipPrivate(ip), false);
  eq(JSON.stringify(_onecTest.ip6Parse('64:ff9b::6ded:6e22')), JSON.stringify([0x64, 0xff9b, 0, 0, 0, 0, 0x6ded, 0x6e22]));
});

Deno.test('link-local fe80 без зоны в AAAA — пропускаем, если есть публичный адрес', async () => {
  const { _onecTest } = await import('./onec_auth.ts');
  const code = (ips: string[]) => { try { _onecTest.onecIpsCheck('vc07.vci.kz', ips); return 'ok'; } catch (e) { return (e as { code?: string }).code ?? (e as Error).name; } };
  eq(code(['185.146.0.131', 'fe80::225:90ff:fef5:3b32']), 'ok');
  eq(code(['185.146.0.131', '2a00:1450:4001::1', 'FE80::1']), 'ok');
  eq(code(['fe80::225:90ff:fef5:3b32']), 'private_host');
  eq(code(['fe80::1', 'febf::2']), 'private_host');
  eq(code(['185.146.0.131', 'fc00::1']), 'private_host');
  eq(code(['185.146.0.131', '::1']), 'private_host');
  eq(code(['185.146.0.131', 'fe80::1', '10.0.0.1']), 'private_host');
  eq(code(['185.146.0.131', 'fe80::1%eth0']), 'private_host');
  eq(code(['185.146.0.131', 'fec0::1']), 'private_host');
  eq(code([]), 'dns');
  try { _onecTest.onecIpsCheck('vc07.vci.kz', ['185.146.0.131', 'fe80::1', 'fd00::5']); } catch (e) { eq((e as Error).message.includes('fd00::5') && !(e as Error).message.includes('fe80'), true); }
});

Deno.test('метка фирмы в адресе 1С: без метки — null, вписанная руками или чужая — отказ', async () => {
  const { _onecTest } = await import('./onec_auth.ts');
  const { firmOf } = _onecTest, b = 'https://1c.example.kz/base';
  eq(firmOf(b, b), null);
  eq(firmOf(b + '#раздел', b), null);
  for (const u of [b + '#firm=' + 'A'.repeat(32), b + '#firm=00000000-0000-0000-0000-000000000000', b + '#FIRM=x']) {
    let code = '';
    try { firmOf(u, b); } catch (e) { code = (e as any).code; }
    eq(code + ' ' + u, 'no_firm ' + u);
  }
});
