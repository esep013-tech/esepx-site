// Самопроверка списка фирм для хранилища ЭЦП: deno test supabase/functions/robot-api/vault_test.ts
import { vaultBins, vaultFirms, vaultLeft, VAULT_REPORT_MAX } from './vault.ts';

const eq = (a: unknown, b: unknown) => { const x = JSON.stringify(a), y = JSON.stringify(b); if (x !== y) throw new Error('ожидалось ' + y + ', получено ' + x); };

Deno.test('только действующие фирмы с БИН из 12 цифр, без повторов', () => {
  eq(vaultFirms([
    { name: 'Товарищество с ограниченной ответственностью  «Демо Строй»', bin: '123 456 789 012', archived_at: null },
    { name: 'ИП Демо Маркет', bin: '987654321098', archived_at: null },
    { name: 'ТОО Архив', bin: '111111111111', archived_at: '2026-11-01T00:00:00Z' },
    { name: 'ТОО Без БИН', bin: '12345', archived_at: null },
    { name: 'ТОО Пусто', bin: null, archived_at: null },
    { name: 'ТОО Дубль', bin: '123456789012', archived_at: null },
    { name: '', bin: '555555555555', archived_at: null },
  ]), [
    { bin: '555555555555', name: '555555555555' },
    { bin: '987654321098', name: 'ИП Демо Маркет' },
    { bin: '123456789012', name: 'ТОО «Демо Строй»' },
  ]);
});

Deno.test('в ответе только bin и name', () => {
  const r = vaultFirms([{ name: 'ТОО А', bin: '123456789012', archived_at: null, onec_url: 'http://1c', chat_id: '1' } as any]);
  eq(Object.keys(r[0]).sort(), ['bin', 'name']);
});

Deno.test('пустой список', () => { eq(vaultFirms([]), []); });

Deno.test('vault_report: только 12 цифр, без повторов', () => {
  eq(vaultBins(['123456789012', '123 456 789 012', '12345', 'abc', 987654321098, null, { bin: '111111111111' }, '1234567890123']), ['123456789012', '987654321098']);
});

Deno.test('vault_report: не массив — null, пустой — пусто', () => {
  eq(vaultBins(undefined), null); eq(vaultBins('123456789012'), null); eq(vaultBins({}), null); eq(vaultBins([]), []);
});

Deno.test('vault_report: не больше 5000', () => {
  const a = Array.from({ length: 6000 }, (_, i) => String(100000000000 + i));
  eq(vaultBins(a)!.length, VAULT_REPORT_MAX);
});

Deno.test('vault_report: yandex — только целое 0…100000', () => {
  eq(vaultLeft(3), 3); eq(vaultLeft(0), 0); eq(vaultLeft('25'), 25);
  eq(vaultLeft(-1), null); eq(vaultLeft(1.5), null); eq(vaultLeft('abc'), null); eq(vaultLeft(undefined), null); eq(vaultLeft(null), null);
  eq(vaultLeft(100001), null); eq(vaultLeft({ n: 3 }), null); eq(vaultLeft('C:\\Users\\User\\YandexDisk'), null);
});
