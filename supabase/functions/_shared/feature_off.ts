// Выключатели функций кабинета («Управление → Роботы и функции», таблица public.app_features; решение Жанны 04.12.2026).
// Выключенная функция скрыта в кабинете; если её вызвать напрямую — функция сервера отвечает «Функция временно недоступна».
// Вызовы со служебным ключом сервера (x-server-key) не закрываются — это внутренние проверки ESEP.
export const FEATURE_OFF_TEXT = 'Функция временно недоступна';

// true — функция выключена. Нет таблицы или ошибка чтения — считаем включённой (как было до выключателей).
export async function featureOff(sbSrv: any, code: string, req?: Request): Promise<boolean> {
  if (req && req.headers.get('x-server-key')) return false;
  try {
    const { data, error } = await sbSrv.from('app_features').select('off').eq('code', code).maybeSingle();
    return !error && !!(data && data.off);
  } catch { return false; }
}
