// Самопроверка конверта для компьютера ESEP: deno test --allow-env --allow-read supabase/functions/_shared/inbox_seal_test.ts
// 1) зашифровать → расшифровать WebCrypto тем же AAD (как Open-Envelope в vault-inbox.ps1); чужой AAD — не расшифровывается;
// 2) ключи в _shared/inbox_key.ts совпадают с cabinet/inbox-key.json и cabinet/inbox-key-test.json (при смене ключа менять оба места).
import { inboxImport, inboxSeal } from './inbox_seal.ts';
import { INBOX_KEY_PROD, INBOX_KEY_TEST } from './inbox_key.ts';

const eq = (a: unknown, b: unknown) => { if (a !== b) throw new Error('ожидалось ' + JSON.stringify(b) + ', получено ' + JSON.stringify(a)); };
const unb64 = (s: string) => { const t = atob(s), u = new Uint8Array(t.length); for (let i = 0; i < t.length; i++) u[i] = t.charCodeAt(i); return u; };
const b64 = (u: Uint8Array) => { let s = ''; u.forEach((x) => (s += String.fromCharCode(x))); return btoa(s); };

Deno.test('конверт: зашифровать → расшифровать, AAD обязателен', async () => {
  const kp = await crypto.subtle.generateKey({ name: 'RSA-OAEP', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['encrypt', 'decrypt']);
  const spki = new Uint8Array(await crypto.subtle.exportKey('spki', kp.publicKey));
  const fp = [...new Uint8Array(await crypto.subtle.digest('SHA-256', spki))].map((x) => x.toString(16).padStart(2, '0')).join('');
  const key = await inboxImport({ kid: 'k-test', spki: b64(spki), fp });
  const base = 'https://www.trever.freeddns.org:444/JNEsepx', aad = 'onec|' + base + '|k-test';
  const obj = { base, login: 'Робот', password: 'Abc23xyz', firms: 'ТОО «Демо»' };
  const e = await inboxSeal(key, aad, obj);
  eq(e.v, 1); eq(e.kid, 'k-test'); eq(unb64(e.iv).length, 12);
  const raw = await crypto.subtle.decrypt({ name: 'RSA-OAEP' }, kp.privateKey, unb64(e.ek));
  eq(raw.byteLength, 32);
  const aes = await crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['decrypt']);
  const pt = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64(e.iv), additionalData: new TextEncoder().encode(aad), tagLength: 128 }, aes, unb64(e.ct));
  const o = JSON.parse(new TextDecoder().decode(pt));
  eq(o.base, base); eq(o.login, 'Робот'); eq(o.password, 'Abc23xyz'); eq(o.firms, 'ТОО «Демо»');
  let bad = false;
  try { await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64(e.iv), additionalData: new TextEncoder().encode('onec|https://other.kz/b|k-test'), tagLength: 128 }, aes, unb64(e.ct)); }
  catch { bad = true; }
  eq(bad, true);
  // каждый раз новый ключ AES и IV
  const e2 = await inboxSeal(key, aad, obj);
  eq(e2.iv === e.iv || e2.ek === e.ek || e2.ct === e.ct, false);
});

Deno.test('отпечаток не совпал — отказ', async () => {
  let bad = false;
  try { await inboxImport({ ...INBOX_KEY_TEST, fp: '00' + INBOX_KEY_TEST.fp.slice(2) }); } catch { bad = true; }
  eq(bad, true);
});

Deno.test('ключи совпадают с cabinet/inbox-key*.json', async () => {
  const dir = new URL('../../../cabinet/', import.meta.url);
  for (const [f, k] of [['inbox-key.json', INBOX_KEY_PROD], ['inbox-key-test.json', INBOX_KEY_TEST]] as const) {
    const j = JSON.parse(await Deno.readTextFile(new URL(f, dir)));
    const c = j.keys[0];
    eq(k.kid, c.kid); eq(k.spki, c.spki); eq(k.fp, c.fp);
    await inboxImport(k);   // отпечаток сходится
  }
});
