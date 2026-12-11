// Самопроверка: deno test supabase/functions/_shared/onec_orgs_test.ts
import { orgBins, cleanBins } from './onec_orgs.ts';
const eq = (a: unknown, b: unknown) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error('ожидалось ' + JSON.stringify(b) + ', получено ' + JSON.stringify(a)); };

Deno.test('orgBins: 12 цифр из строковых полей, без удалённых', () => {
  eq(orgBins([{ Description: 'ТОО А', ИдентификационныйНомер: '111111111111' }, { DeletionMark: true, БИН: '999999999999' }, { x: ' 222222222222 ' }, { y: '11111111111134567' }]),
    ['111111111111', '222222222222']);
});
Deno.test('cleanBins', () => {
  eq(cleanBins(['111111111111', '1', '111111111111', 5]), ['111111111111']);
  eq(cleanBins('x'), null);
});
