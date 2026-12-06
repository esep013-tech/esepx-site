// Самопроверка списка фирм для хранилища ЭЦП: deno test supabase/functions/robot-api/vault_test.ts
import { vaultFirms } from './vault.ts';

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
