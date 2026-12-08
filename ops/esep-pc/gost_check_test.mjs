// Самопроверка разбора подписи на служебной странице: node ops/esep-pc/gost_check_test.mjs
// Берёт скрипт <script id="esep-cert"> из gost-check.html; подписи для проверки делает openssl во временной папке
// (тестовый удостоверяющий центр, ключ RSA — разбор сертификата у ГОСТ тот же, другой только номер алгоритма).
import { readFileSync, mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const here = dirname(fileURLToPath(import.meta.url));
const html = readFileSync(join(here, 'gost-check.html'), 'utf8');
const code = html.match(/<script id="esep-cert">([\s\S]*?)<\/script>/)[1];
const ctx = { TextDecoder, Buffer, globalThis: null };
ctx.globalThis = ctx;
vm.runInNewContext(code, ctx);
const C = ctx.EsepCert;

// страница не обращается в сеть, кроме NCALayer на этом компьютере
const csp = html.match(/Content-Security-Policy" content="([^"]+)"/)[1];
assert.match(csp, /default-src 'none'/);
assert.match(csp, /connect-src wss:\/\/127\.0\.0\.1:13579 wss:\/\/localhost:13579;/);
assert.ok(!/<script[^>]+src=/i.test(html), 'внешних скриптов нет');
assert.ok(!/fetch\(|XMLHttpRequest|sendBeacon/.test(html), 'страница ничего не отправляет');

let ok = 0;
const t = (name, f) => { f(); ok++; console.log('ok —', name); };

t('регистр ФИО и названий', () => {
  assert.equal(C.nice('УТЕБАЕВА ЖАННА  ИВАНОВНА'), 'Утебаева Жанна Ивановна');
  assert.equal(C.nice('ТОО "ДЕМО СТРОЙ"'), 'ТОО "Демо Строй"');
  assert.equal(C.nice('ИП Утебаева'), 'ИП Утебаева');
});
t('алгоритмы', () => {
  assert.equal(C.algName('1.2.398.3.10.1.1.2.3.2'), 'ГОСТ 34.10-2015');
  assert.equal(C.algName('1.2.398.3.10.1.1.1.1'), 'ГОСТ 34.310-2004');
  assert.equal(C.algName('1.2.840.113549.1.1.1'), 'RSA');
  assert.equal(C.algName('1.2.3'), '');
});
t('итог: владелец и срок', () => {
  const i = { iin: '800101300011', bin: '990140000011', to: '2027-01-01' };
  assert.equal(C.verdict(i, '990140000011', '2026-12-09').code, 'ok');
  assert.equal(C.verdict({ ...i, bin: '' }, '800101300011', '2026-12-09').code, 'ok');            // ИП: ИИН = ИИН фирмы
  assert.equal(C.verdict({ ...i, bin: '' }, '990140000011', '2026-12-09').code, 'wrong_owner');   // ТОО без БИН в ключе
  assert.equal(C.verdict(i, '800101300011', '2026-12-09').code, 'wrong_owner');                  // ключ ТОО на ИП-руководителя — не ключ ИП
  assert.equal(C.verdict({ ...i, from: '2026-12-10' }, '990140000011', '2026-12-09').code, 'not_yet');
  assert.equal(C.verdict(i, '990240000033', '2026-12-09').text, 'ключ выписан на БИН 990140000011, а фирма — 990240000033');
  assert.equal(C.verdict(i, '990140000011', '2027-01-02').code, 'expired');
  assert.equal(C.verdict(i, '', '2026-12-09').code, 'no_bin');
});
t('не подпись', () => {
  assert.throws(() => C.parseCms(C.b64bytes('MAMCAQE=')), /не подпись CMS/);
  assert.throws(() => C.parseCms(new Uint8Array([0x30, 0x10, 1])), /обрезана/);
});

let dir = '';
try { execFileSync('openssl', ['version'], { stdio: 'ignore' }); dir = mkdtempSync(join(tmpdir(), 'gost-check-')); } catch { console.log('openssl нет — проверка на настоящих подписях пропущена'); }
if (dir) {
  try {
    const o = (...a) => execFileSync('openssl', a, { cwd: dir, stdio: ['ignore', 'pipe', 'ignore'] });
    o('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'ca.key', '-out', 'ca.pem', '-days', '3650', '-subj', '/CN=ESEP TEST CA', '-addext', 'basicConstraints=critical,CA:true');
    o('req', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'u.key', '-out', 'u.csr', '-utf8', '-subj',
      '/CN=ИВАНОВ ИВАН/SN=ИВАНОВ/serialNumber=IIN800101300011/C=KZ/O=ТОО "ДЕМО СТРОЙ"/OU=BIN990140000011/GN=ИВАНОВИЧ');
    writeFileSync(join(dir, 'ext.cnf'), 'basicConstraints=CA:false\nkeyUsage=digitalSignature\n');
    o('x509', '-req', '-in', 'u.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key', '-CAcreateserial', '-out', 'u.pem', '-days', '400', '-extfile', 'ext.cnf');
    writeFileSync(join(dir, 'd.txt'), 'ESEP');
    const serial = o('x509', '-in', 'u.pem', '-noout', '-serial').toString().trim().split('=')[1].toLowerCase().replace(/^0+/, '');
    const end = new Date(o('x509', '-in', 'u.pem', '-noout', '-enddate').toString().trim().split('=')[1]);
    const endKz = new Date(end.getTime() + 5 * 3600e3).toISOString().slice(0, 10);
    for (const [name, extra] of [['DER, с содержимым', ['-nodetach']], ['BER с неопределённой длиной (как Java)', ['-stream']], ['отделённая', []]]) {
      o('cms', '-sign', '-binary', '-in', 'd.txt', '-signer', 'u.pem', '-inkey', 'u.key', '-certfile', 'ca.pem', '-outform', 'DER', '-out', 's.p7', ...extra);
      const b64 = readFileSync(join(dir, 's.p7')).toString('base64');
      t('подпись: ' + name, () => {
        const i = C.parseCms(C.b64bytes(b64));
        assert.equal(i.iin, '800101300011');
        assert.equal(i.bin, '990140000011');
        assert.equal(i.owner, 'Иванов Иван Иванович');
        assert.equal(i.org, 'ТОО "Демо Строй"');
        assert.equal(i.serial, serial);
        assert.equal(i.ca, false);
        assert.equal(i.to, endKz);
        assert.match(i.from, /^\d{4}-\d{2}-\d{2}$/);
        assert.equal(i.issuer, 'ESEP TEST CA');
        assert.equal(i.alg, 'RSA 2048 (1.2.840.113549.1.1.1)');
        assert.equal(C.verdict(i, '990140000011', '2026-12-09').code, 'ok');
      });
    }
  } finally { rmSync(dir, { recursive: true, force: true }); }
}
console.log('всё верно:', ok);
