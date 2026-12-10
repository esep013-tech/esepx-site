// Ночная копия хранилища Vaultwarden на компьютер ESEP (карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md, часть Б).
// Ключ вида 'backup' умеет только backup_latest / backup_report; ключ почтового ящика — только inbox_* / out_*; остальное — ключ робота.

export type KeyScope = 'robot' | 'inbox' | 'backup';
export const INBOX_ACTIONS = ['inbox_take', 'inbox_done', 'inbox_error', 'inbox_gost_list', 'inbox_gost_done', 'inbox_gost_skip', 'out_take', 'out_done', 'out_error',
  'onec_vault_take', 'onec_vault_done', 'onec_vault_error'];   // копия пароля «Робота» 1С в хранилище (часть А, 10.12.2026)
export const BACKUP_ACTIONS = ['backup_latest', 'backup_report'];

// какой вид ключа нужен действию
export function keyNeed(action: unknown): KeyScope {
  const a = String(action ?? '');
  if (INBOX_ACTIONS.includes(a)) return 'inbox';
  if (BACKUP_ACTIONS.includes(a)) return 'backup';
  return 'robot';
}

// текст отказа (403): ключ не того вида
export function keyRefuse(need: KeyScope, scope: string): string {
  if (need === 'inbox') return 'Почтовый ящик ЭЦП — только ключом компьютера ESEP («Управление» → «Ключи для роботов»)';
  if (need === 'backup') return 'Копия хранилища — только ключом компьютера ESEP для копий («Управление» → «Ключи для роботов»)';
  if (scope === 'backup') return 'Ключ копий хранилища подходит только для backup_latest / backup_report';
  return 'Ключ почтового ящика ЭЦП подходит только для ' + INBOX_ACTIONS.join(' / ');
}

export const BACKUP_BUCKET = 'esep-backup';
export const BACKUP_LINK_SEC = 600;   // ссылка на чтение живёт 10 минут
// имя копии выбирает сервер (backup_latest) — проверяем вид ещё раз, чтобы в путь бакета не попало ничего чужого
export function backupName(x: unknown): string | null {
  const s = String(x ?? '');
  return /^vault-\d{4}-\d{2}-\d{2}\.esepsrv$/.test(s) ? s : null;
}

// подписанная ссылка → путь от корня сайта базы (/storage/v1/object/sign/…?token=…). На своём сервере функции видят базу
// по внутреннему адресу (kong:8000) — компьютер ESEP подставляет внешний адрес сам (тот же, что у robot-api).
export function signPath(url: unknown): string | null {
  const s = String(url ?? '');
  const i = s.indexOf('/object/sign/' + BACKUP_BUCKET + '/');
  if (i < 0 || !/[?&]token=/.test(s)) return null;
  return '/storage/v1' + s.slice(i);
}

// отчёт компьютера ESEP: только имя, sha256, размер, сколько копий хранит, ошибка — без ключей и паролей
export type BackupReport = { name: string | null; sha256: string | null; size: number | null; ok: boolean; skip: boolean; kept: number | null; error: string | null };
export function backupReport(p: Record<string, unknown>): BackupReport {
  const sha = String(p.sha256 ?? '').toLowerCase();
  const size = Number(p.size), kept = Number(p.kept);
  const ok = p.ok === true || p.ok === 'true';
  return {
    name: backupName(p.name),
    sha256: /^[0-9a-f]{64}$/.test(sha) ? sha : null,
    size: Number.isSafeInteger(size) && size >= 0 ? size : null,
    ok,
    skip: ok && (p.skip === true || p.skip === 'true'),
    kept: Number.isInteger(kept) && kept >= 0 && kept <= 10000 ? kept : null,
    error: ok ? null : (String(p.error ?? '').replace(/\s+/g, ' ').trim().slice(0, 500) || 'ошибка без текста'),
  };
}
