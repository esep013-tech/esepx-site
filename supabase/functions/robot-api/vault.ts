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
