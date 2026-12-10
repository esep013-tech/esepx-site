// Самопроверка: deno test supabase/functions/robot-api/backup_test.ts
const assertEquals = (a: unknown, b: unknown) => { const x = JSON.stringify(a), y = JSON.stringify(b); if (x !== y) throw new Error('ожидалось ' + y + ', получено ' + x); };
import { backupName, backupReport, keyNeed, keyRefuse, signPath } from './backup.ts';

Deno.test('keyNeed: каждому действию — свой вид ключа', () => {
  assertEquals(keyNeed('backup_latest'), 'backup');
  assertEquals(keyNeed('backup_report'), 'backup');
  assertEquals(keyNeed('inbox_take'), 'inbox');
  assertEquals(keyNeed('out_done'), 'inbox');
  assertEquals(keyNeed('onec_vault_take'), 'inbox');
  assertEquals(keyNeed('onec_vault_done'), 'inbox');
  assertEquals(keyNeed('onec_vault_error'), 'inbox');
  assertEquals(keyNeed('vault_firms'), 'robot');
  assertEquals(keyNeed('firms'), 'robot');
  assertEquals(keyNeed(undefined), 'robot');
  assertEquals(keyNeed('backup_latest '), 'robot');
});

Deno.test('keyRefuse: понятный текст', () => {
  assertEquals(keyRefuse('robot', 'backup').startsWith('Ключ копий хранилища'), true);
  assertEquals(keyRefuse('backup', 'robot').startsWith('Копия хранилища'), true);
  assertEquals(keyRefuse('robot', 'inbox').includes('inbox_take'), true);
});

Deno.test('backupName: только vault-ГГГГ-ММ-ДД.esepsrv', () => {
  assertEquals(backupName('vault-2026-12-10.esepsrv'), 'vault-2026-12-10.esepsrv');
  assertEquals(backupName('../vault-2026-12-10.esepsrv'), null);
  assertEquals(backupName('vault-2026-12-10.tar.gz'), null);
  assertEquals(backupName(null), null);
});

Deno.test('signPath: путь от корня базы, без внутреннего адреса', () => {
  assertEquals(signPath('http://kong:8000/storage/v1/object/sign/esep-backup/vault/vault-2026-12-10.esepsrv?token=abc'),
    '/storage/v1/object/sign/esep-backup/vault/vault-2026-12-10.esepsrv?token=abc');
  assertEquals(signPath('https://x.supabase.co/storage/v1/object/sign/other/vault/a?token=abc'), null);
  assertEquals(signPath('https://x.supabase.co/storage/v1/object/sign/esep-backup/vault/a'), null);
});

Deno.test('backupReport: только нужные поля, ошибка — текст', () => {
  const r = backupReport({ name: 'vault-2026-12-10.esepsrv', sha256: 'A'.repeat(64), size: 1234, ok: true, kept: 30, password: 'x' });
  assertEquals(r, { name: 'vault-2026-12-10.esepsrv', sha256: 'a'.repeat(64), size: 1234, ok: true, skip: false, kept: 30, error: null });
  const e = backupReport({ ok: false, error: '  копия   повреждена (HMAC) ' });
  assertEquals(e.ok, false); assertEquals(e.error, 'копия повреждена (HMAC)'); assertEquals(e.name, null);
  assertEquals(backupReport({ ok: true, skip: true }).skip, true);
  assertEquals(backupReport({ ok: false, skip: true }).skip, false);
  assertEquals(backupReport({ ok: false }).error, 'ошибка без текста');
  assertEquals(backupReport({ ok: true, kept: -1, size: 'x' }).kept, null);
});
