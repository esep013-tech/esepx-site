// Самопроверка выдачи ключей владельцу: deno test supabase/functions/robot-api/outbox_test.ts
import { outCode, outEnv, outMeta, OUT_FINAL } from './outbox.ts';

const eq = (a: unknown, b: unknown) => { const x = JSON.stringify(a), y = JSON.stringify(b); if (x !== y) throw new Error('ожидалось ' + y + ', получено ' + x); };
const ek = 'A'.repeat(682) + '==', iv = 'AAAAAAAAAAAAAAAA', ct = 'QUJD'.repeat(10);

Deno.test('конверт: только v, ek, iv, ct — лишнее (пароль) не проходит дальше', () => {
  eq(outEnv({ v: 1, ek, iv, ct, password: 'секрет' }), { v: '1', ek, iv, ct });
  eq(outEnv({ v: '1', ek, iv, ct }), { v: '1', ek, iv, ct });
});

Deno.test('конверт неверного вида', () => {
  eq(outEnv(null), null); eq(outEnv([ek]), null); eq(outEnv({ v: 2, ek, iv, ct }), null);
  eq(outEnv({ v: 1, ek: 'AAAA', iv, ct }), null);                 // ключ конверта не RSA 4096
  eq(outEnv({ v: 1, ek, iv: 'AAAA', ct }), null);                 // iv не 12 байт
  eq(outEnv({ v: 1, ek, iv, ct: 'пароль открытым текстом' }), null);
  eq(outEnv({ v: 1, ek, iv, ct: 'A'.repeat(700000) }), null);      // слишком большой
});

Deno.test('несекретные сведения', () => {
  eq(outMeta({ files: 2.7, names: ['AUTH_RSA256_a.p12', 'C:\\ESEP\\ЭЦП\\1\\b.pfx', 'пароль.txt'], legacy: true, password: 'x' }),
    { files: 2, names: ['AUTH_RSA256_a.p12', 'b.pfx'], legacy: true });
  eq(outMeta(null), {}); eq(outMeta({ files: -1, names: 'a.p12' }), {});
});

Deno.test('коды отказа', () => {
  eq(outCode('not_found_vault'), 'not_found_vault'); eq(outCode(''), 'temp'); eq(outCode('Vault-Down'), 'vaultdown');
  eq(OUT_FINAL.includes('refused'), true); eq(OUT_FINAL.includes('vault_down'), false);
});
