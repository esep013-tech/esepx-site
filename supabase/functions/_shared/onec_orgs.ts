// Организации базы 1С и фирмы кабинета (решение Жанны 11.12.2026 11:10, карточка docs/tasks/2026-12-11-podkl-odin-shag.md):
// у каждой фирмы кабинета с адресом базы её БИН/ИИН должен быть среди организаций этой базы. В одной 1С несколько фирм — нормально.
// Поле с БИН/ИИН у организации в разных базах называется по-разному — 12 цифр из любых строковых полей (как bank-1c).

export const binOf = (s: unknown) => String(s ?? '').replace(/\D/g, '');

// БИН/ИИН организаций из ответа OData Catalog_Организации (без помеченных на удаление)
export function orgBins(rows: any[]): string[] {
  const out = new Set<string>();
  for (const o of rows || []) {
    if (!o || o.DeletionMark) continue;
    for (const v of Object.values(o)) if (typeof v === 'string' && v.trim().length <= 14 && /^\d{12}$/.test(binOf(v))) out.add(binOf(v));
  }
  return [...out].sort();
}
// список БИН от обработки (claim): только 12 цифр, не больше 500
export function cleanBins(x: unknown): string[] | null {
  if (!Array.isArray(x)) return null;
  return [...new Set(x.slice(0, 500).map(binOf).filter((b) => /^\d{12}$/.test(b)))].sort();
}
export const wrongBaseText = (bin: string) => 'В базе 1С по этому адресу нет организации с БИН/ИИН ' + bin + ' — проверьте адрес 1С в «Карточке фирмы».';
