// Почтовый ящик ЭЦП и паролей порталов (карточка docs/tasks/2026-12-08-ecp-cherez-kabinet.md): компьютер ESEP забирает конверты,
// расшифровывает у себя (ops/esep-pc/vault-inbox.ps1) и отвечает «принято» / «не принято». Сервер секретов не видит —
// здесь только проверка ответа компьютера и текст служебного сообщения администратору.

// что из ответа компьютера ESEP можно записать у фирмы: только несекретное (имя файла, срок, владелец ключа)
const FILE_KEYS = ['name', 'valid_from', 'valid_to', 'owner_iin', 'owner_bin', 'owner_name', 'org', 'alg', 'checked', 'pending', 'need_check'];
export function inboxFile(f: unknown): Record<string, string | boolean> {
  const out: Record<string, string | boolean> = {};
  if (!f || typeof f !== 'object' || Array.isArray(f)) return out;
  const o = f as Record<string, unknown>;
  for (const k of FILE_KEYS) {
    const v = o[k];
    if (typeof v === 'boolean') out[k] = v;
    else if (typeof v === 'string' || typeof v === 'number') {
      let s = String(v).replace(/\s+/g, ' ').trim().slice(0, 200);
      if (k === 'valid_from' || k === 'valid_to') { const m = s.match(/^(\d{4}-\d{2}-\d{2})/) || s.match(/^(\d{2})\.(\d{2})\.(\d{4})/); s = !m ? '' : m.length === 2 ? m[1] : `${m[3]}-${m[2]}-${m[1]}`; }
      if (k === 'owner_iin' || k === 'owner_bin') s = s.replace(/\D/g, '').length === 12 ? s.replace(/\D/g, '') : '';
      if (s) out[k] = s;
    }
  }
  return out;
}

// коды отказа компьютера ESEP: окончательные (клиент загружает заново) и временные (конверт снова ждёт)
export const INBOX_FINAL = ['bad_password', 'wrong_owner', 'expired', 'bad_file', 'not_found_vault', 'bad_env'];
export function inboxCode(c: unknown): string {
  const s = String(c ?? '').trim().toLowerCase().replace(/[^a-z_]/g, '').slice(0, 40);
  return s || 'temp';
}

const dmy = (d: string) => /^\d{4}-\d{2}-\d{2}$/.test(d) ? d.split('-').reverse().join('.') : '';
// служебное сообщение администратору (без названия фирмы — «Фирма №N», tgAdminSend подставит метку)
// 08.12.2026 22:57 (решение Жанны): ключ принимается, только если браузер прочитал его целиком — pending / need_check у новых загрузок
// не бывает; тексты для них — на случай ответа старого vault-inbox.ps1 (ключ ждёт ручной проверки администратором)
export function inboxAdminText(r: { kind?: string; replaced?: boolean; valid_to?: string | null; pending?: boolean; need_check?: boolean }, firm: string): string {
  if (r.kind !== 'ecp') return '';
  if (r.pending) return firm + ': загружен ключ ЭЦП, который компьютер ESEP не проверил — ждёт ручной проверки, роботы пока работают с прежним ключом.';
  const to = dmy(String(r.valid_to ?? ''));
  return firm + ': ' + (r.replaced ? 'заменён ключ ЭЦП' : 'принят новый ключ ЭЦП') + (to ? ' (до ' + to + ')' : '') + ' — в хранилище ESEP'
    + (r.need_check ? '; срок и пароль не проверены — нужна ручная проверка.' : '.');
}
// ключ прежней схемы (прочитан браузером) переключён компьютером ESEP — служебное сообщение администратору
export function inboxGostText(r: { mode?: string; valid_to?: string | null }, firm: string): string {
  const to = dmy(String(r.valid_to ?? ''));
  return firm + ': ключ ЭЦП, загруженный раньше и прочитанный браузером, ' + (r.mode === 'pending' ? 'переключён' : 'подтверждён') + ' компьютером ESEP' + (to ? ' (до ' + to + ')' : '') + '.';
}
// ключ прежней схемы сам не переключить — причина для «Управление» → «Ошибки» и задачи администратору (без секретов, до 300 знаков)
const SKIP_RU: Record<string, string> = {
  wrong_owner: 'владелец ключа не совпадает', expired: 'срок ключа закончился', not_yet: 'ключ ещё не начал действовать',
  robot_error: 'в сертификате нет владельца или срока', vault_nothing: 'в хранилище нет непроверенного ключа этой фирмы',
};
export function inboxGostSkipText(code: string, text: string): string {
  const t = String(text ?? '').replace(/\s+/g, ' ').trim();
  const head = SKIP_RU[code] ?? (code || 'причина не указана');
  return (t && t !== head ? head + ': ' + t : head).slice(0, 300);
}
