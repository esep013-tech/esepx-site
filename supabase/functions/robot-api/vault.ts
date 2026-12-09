// Список фирм для хранилища паролей ЭЦП (Vaultwarden, задание ops/esep-pc/vault-sync.ps1 на компьютере ESEP).
// Только БИН/ИИН и короткое название действующих фирм — ни адреса 1С, ни Chat ID, ни логинов (решение Жанны 06.12.2026).
import { shortForms } from './short.ts';

export type VaultFirm = { bin: string; name: string };

export function vaultFirms(rows: { name?: unknown; bin?: unknown; archived_at?: unknown }[]): VaultFirm[] {
  const seen = new Set<string>();
  const out: VaultFirm[] = [];
  for (const r of rows ?? []) {
    if (r.archived_at) continue;
    const bin = String(r.bin ?? '').replace(/\D/g, '');
    if (bin.length !== 12 || seen.has(bin)) continue;
    seen.add(bin);
    const name = shortForms(String(r.name ?? '').replace(/\s+/g, ' ').trim()) || bin;
    out.push({ bin, name });
  }
  return out.sort((a, b) => a.name.localeCompare(b.name, 'ru'));
}

// 08.12.2026: отчёт компьютера ESEP «у этих фирм ключ ЭЦП есть в хранилище» (vault-sync.ps1 → vault_report) — только БИН.
// Берём только 12 цифр (пробелы и прочие знаки убираем), без повторов, не больше 5000. Не массив — null (ошибка запроса).
export const VAULT_REPORT_MAX = 5000;
export function vaultBins(x: unknown): string[] | null {
  if (!Array.isArray(x)) return null;
  const seen = new Set<string>();
  for (const v of x) {
    if (typeof v !== 'string' && typeof v !== 'number') continue;
    const bin = String(v).replace(/\D/g, '');
    if (bin.length === 12) seen.add(bin);
    if (seen.size >= VAULT_REPORT_MAX) break;
  }
  return [...seen];
}

// 09.12.2026: в том же отчёте — сколько записей хранилища ещё ссылаются на ключ вне папки ключей компьютера ESEP (Яндекс.Диск и пр.):
// только число. Целое 0…100000 (строка из цифр тоже); иначе null — поле не сохраняется, отчёт о БИН проходит как обычно.
export function vaultLeft(x: unknown): number | null {
  if (typeof x === 'string' && /^\s*\d{1,6}\s*$/.test(x)) x = Number(x);
  if (typeof x !== 'number' || !Number.isInteger(x) || x < 0 || x > 100000) return null;
  return x;
}
