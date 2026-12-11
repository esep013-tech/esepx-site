// Самопроверка: deno test supabase/functions/_shared/onec_orgs_test.ts
import { orgBins, cleanBins } from './onec_orgs.ts';
const eq = (a: unknown, b: unknown) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error('ожидалось ' + JSON.stringify(b) + ', получено ' + JSON.stringify(a)); };

Deno.test('orgBins: 12 цифр из строковых полей, без удалённых', () => {
  eq(orgBins([{ Description: 'ТОО А', ИдентификационныйНомер: '123456789012' }, { DeletionMark: true, БИН: '999999999999' }, { x: ' 880101300022 ' }, { y: '12345678901234567' }]),
    ['123456789012', '880101300022']);
});
Deno.test('cleanBins', () => {
  eq(cleanBins(['123456789012', '1', '123456789012', 5]), ['123456789012']);
  eq(cleanBins('x'), null);
});
