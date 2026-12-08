// deno test --allow-env supabase/functions/_shared/uipath_test.ts
import { GOST_RE, titleOf } from './uipath.ts';

const assert = (v: unknown, m = '') => { if (!v) throw new Error('не выполнено: ' + m); };
const assertEquals = (a: unknown, b: unknown) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error('ожидалось ' + JSON.stringify(b) + ', получено ' + JSON.stringify(a)); };

Deno.test('«Проверка ключа ЭЦП»: имя процесса с пробелами и с точками', () => {
  for (const n of ['Проверка ключа ЭЦП', 'Проверка.ключа.ЭЦП', 'Проверка_ключа_ЭЦП']) {
    assert(GOST_RE.test(n), n);
    assertEquals(titleOf(n), { title: 'Проверка ключа ЭЦП (ГОСТ)', hidden: false });
  }
});

Deno.test('остальные процессы называются как раньше', () => {
  assertEquals(titleOf('Проверка.нового.КН').hidden, true);
  assertEquals(titleOf('Мониторинг.КН').title, 'Мониторинг кабинета налогоплательщика (проверка КН)');
  assertEquals(titleOf('Статистика').title, 'Статистика — проверка отчётов по всем фирмам');
  assert(!GOST_RE.test('Хранилище ЭЦП'));
  assert(!GOST_RE.test('Проверка.нового.КН'));
});
