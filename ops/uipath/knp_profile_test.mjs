// Проверка knp_profile.js в jsdom на макете knp_profile_mock.html и разбора на сервере (robot-api/knp.ts, собранного esbuild).
// Запуск: JSDOM_DIR=<папка с node_modules/jsdom> node ops/uipath/knp_profile_test.mjs <собранный knp.mjs>
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
const here = new URL('.', import.meta.url);
const require = createRequire(process.env.JSDOM_DIR ? process.env.JSDOM_DIR + '/' : import.meta.url);
const { JSDOM } = require('jsdom');
const src = readFileSync(new URL('knp_profile.js', here), 'utf8');
const html = readFileSync(new URL('knp_profile_mock.html', here), 'utf8');
const dom = new JSDOM(html, { runScripts: 'outside-only' });
const fn = dom.window.eval('(' + src + ')');
const out = fn(null, '');
const res = JSON.parse(out);
const txt = JSON.stringify(res);
const fail = (m) => { console.error('ОШИБКА: ' + m); process.exitCode = 1; };
// запрещённое не прочитано
for (const bad of ['01.01.1988', 'Дата рождения', 'Место рождения', '041234567', 'Удостоверение', 'ДОМАШНИЙ', 'ЛИЧНАЯ', '0201300', 'Факс', '8 7252', 'СТАРЫЙ ОКЭД', 'УГД СТАРОЕ', 'Приостановление', 'Переезд', 'Банковские счета', 'KZ12345678901234567A'])
  if (txt.includes(bad)) fail('прочитано лишнее: ' + bad);
const has = (label) => res.items.some((i) => i.label === label);
for (const l of ['ИИН', 'Фамилия', 'Имя', 'Отчество', 'Наименование', 'Дата регистрации', 'Место нахождения', 'Улица', 'Номер дома', 'Номер квартиры', 'Почтовый индекс', 'Электронная почта', 'Мобильный номер телефона'])
  if (!has(l)) fail('нет подписи ' + l);
for (const t of ['Сведения о ККМ', 'Дополнительные сведения', 'НДС', 'Свидетельство о государственной регистрации, ОКЭД', 'Сведения о налоговой регистрации'])
  if (!res.items.some((i) => i.table === t)) fail('нет таблицы ' + t);
console.log(JSON.stringify(res, null, 1));
// приостановление с датой прекращения в будущем (ТОО ТехСпецИндустрия, 08.12.2026) — строка текущая, столбец даты прекращения уходит серверу
{
  const h2 = html.replace(/<td>23\.02\.2013<\/td><td>01\.03\.2014<\/td>/, '<td>23.02.2013</td><td>01.03.2014</td></tr><tr><td>Глобальные статусы налогоплательщика</td><td>Приостановление деятельности</td><td>12.03.2026</td><td>11.03.2099</td>');
  const d2 = new JSDOM(h2, { runScripts: 'outside-only' });
  const x = JSON.parse(d2.window.eval('(' + src + ')')(null, '')).items.find((i) => i.table === 'Дополнительные сведения');
  if (JSON.stringify(x.head) !== JSON.stringify(['Наименование', 'Значение', 'Дата начала', 'Дата прекращения'])) fail('доп. сведения: столбцы ' + JSON.stringify(x.head));
  if (JSON.stringify(x.rows) !== JSON.stringify([['Глобальные статусы налогоплательщика', 'Приостановление деятельности', '12.03.2026', '11.03.2099'], ['Глобальные статусы налогоплательщика', 'Действующий', '01.03.2014', '']]))
    fail('доп. сведения: строки ' + JSON.stringify(x.rows));
}
if (process.argv[2]) {
  const { kgdCard } = await import(pathToFileURL(process.argv[2]).href);
  const r = kgdCard(res.items, '880101300123');
  console.log(JSON.stringify(r.card, null, 1));
  const c = r.card;
  const eq = (a, b, m) => { if (JSON.stringify(a) !== JSON.stringify(b)) fail(m + ': ' + JSON.stringify(a) + ' ≠ ' + JSON.stringify(b)); };
  eq(c.kind, 'IP', 'вид'); eq(c.bin, '880101300123', 'ИИН'); eq(c.name, 'ИП Демова', 'наименование'); eq(c.reg_date, '2018-03-01', 'дата регистрации');
  eq(c.addr_short, 'РК, г. Шымкент, р-н Тұран, ул. Г. Иляева, д. 2, кв. 48', 'адрес коротко');
  eq(c.addr_legal, '160000, Республика Казахстан, город республиканского значения Шымкент, район Тұран, улица Г. Иляева, дом 2, квартира 48', 'адрес полный'); eq(c.director, 'Демова Жанна Ивановна', 'ФИО');
  eq(c.email, 'demo@example.kz', 'почта');
  eq(c.oked.map((o) => o[0]), ['69202', '62010'], 'ОКЭД: первичный первым, без истории');
  eq(c.vat, { payer: false }, 'НДС: тип «-», дата пусто — не плательщик');
  eq(JSON.stringify(res.items.find((i) => i.table === 'НДС').rows), '[["-",""]]', 'НДС: строка «-» прочитана как есть'); eq(c.ugd, { code: '5908', name: 'УГД по району Тұран ДГД по г.шымкент' }, 'УГД');
  eq(c.ugd2 && c.ugd2.code, '5906', 'УГД по месту жительства');
  eq(c.kkm.length, 2, 'ККМ'); eq(c.kkm[0].reg_no, '010101010101', 'рег. номер ККМ'); eq(c.kkm[0].addr_short, 'РК, г. Шымкент, ул. Абая, д. 5', 'адрес ККМ'); eq(c.kkm[0].addr, 'РК, г. Шымкент, ул. Абая, д. 5', 'адрес ККМ — коротко');
  eq(c.kkm[1].model, 'Kaspi Касса', 'марка ККМ без версии'); eq(c.kkm[1].addr, 'РК, г. Шымкент, мкр. Нурсат, д. 1', 'адрес ККМ 2'); eq(c.kkm[0].reg_date, '2021-04-15', 'дата постановки');
  eq(c.status, [{ name: 'Глобальные статусы налогоплательщика', value: 'Действующий', from: '2014-03-01' }], 'статус');
  eq(c.banks, undefined, 'у ИП банков нет');
  // НДС: дата или тип постановки — плательщик; «-» / пусто — нет; раздела нет — не задаём
  const vat = (rows) => kgdCard([{ section: 'Сведения о юридическом лице', label: 'БИН', value: '123456789012' }, ...(rows ? [{ table: 'НДС', head: ['Тип постановки', 'Дата постановки'], rows }] : [])], '123456789012').card.vat;
  eq(vat([['-', '']]), { payer: false }, 'НДС «-»'); eq(vat([['', '']]), { payer: false }, 'НДС пусто'); eq(vat([]), { payer: false }, 'НДС без строк');
  eq(vat(null), undefined, 'раздела НДС нет');
  eq(vat([['-', '14.08.2020']]), { payer: true, date: '2020-08-14', type: null }, 'НДС: есть дата');
  eq(vat([['Добровольная', '-']]), { payer: true, date: null, type: 'Добровольная' }, 'НДС: есть тип');
  const raw = JSON.stringify(r.raw);
  for (const bad of ['1988', '041234567', 'ДОМАШНИЙ', 'Факс', 'KZ1234']) if (raw.includes(bad)) fail('в raw лишнее: ' + bad);
  // сервер сам выбрасывает запрещённое, даже если робот прислал
  const r2 = kgdCard([...res.items, { section: 'Сведения о физическом лице', label: 'Дата рождения', value: '01.01.1988' },
    { section: 'Сведения о физическом лице', label: 'Место нахождения', value: 'ДОМ' }, { table: 'Документ, удостоверяющий личность', head: ['Номер документа'], rows: [['041234567']] },
    { section: 'Сведения об индивидуальном предпринимателе', label: 'Почтовый индекс', value: '160000' },
    { table: 'Учредители', head: ['ИИН учредителя', 'ФИО'], rows: [['990101300555', 'Иванов']] },
    { section: 'Сведения об индивидуальном предпринимателе', label: 'Примечание', value: 'ИИН 990101300555' }], '880101300123');
  const raw2 = JSON.stringify(r2.raw) + JSON.stringify(r2.card);
  for (const bad of ['1988', '041234567', 'ДОМ"', '990101300555']) if (raw2.includes(bad)) fail('сервер пропустил: ' + bad);
  // ТОО: банки — только открытые
  const r3 = kgdCard([{ section: 'Сведения о юридическом лице', label: 'БИН', value: '123456789012' }, { section: 'Сведения о юридическом лице', label: 'Наименование', value: 'ТОВАРИЩЕСТВО С ОГРАНИЧЕННОЙ ОТВЕТСТВЕННОСТЬЮ "ДЕМО СТРОЙ"' },
    { table: 'Банковские счета', head: ['ИИК', 'БИК', 'Валюта', 'Дата открытия', 'Дата закрытия', 'Наименование банка'], rows: [['KZ12345678901234567A', 'HSBKKZKX', 'KZT', '01.01.2019', '', 'АО "НАРОДНЫЙ БАНК КАЗАХСТАНА"'], ['KZ99999999999999999B', 'HSBKKZKX', 'USD', '01.01.2019', '01.01.2020', 'Халык']] }], '123456789012');
  eq(r3.card.kind, 'UL', 'ТОО'); if (JSON.stringify(r3.raw).includes('KZ99999999999999999B')) fail('закрытый счёт в raw'); eq(r3.card.name, 'ТОО "Демо Строй"', 'наименование ТОО');
  eq(r3.card.banks, [{ iik: 'KZ12345678901234567A', bank: 'АО "Народный Банк Казахстана"', bik: 'HSBKKZKX', cur: 'KZT' }], 'банки ТОО');
  // в КНП нет столбца БИК — БИК по коду банка в ИИК (5–7-й знаки, _shared/bank_kz.ts); неизвестный банк — пусто
  const r4 = kgdCard([{ section: 'Сведения о юридическом лице', label: 'БИН', value: '123456789012' },
    { table: 'Банковские счета', head: ['ИИК', 'Валюта', 'Дата открытия', 'Наименование банка', 'Область'], rows: [['KZ86722S000012345678', 'KZT', '01.01.2019', 'АО "KASPI BANK"', 'Г.ШЫМКЕНТ'], ['KZ11999S000012345678', 'KZT', '01.01.2019', 'Банк Х', '']] }], '123456789012');
  eq(r4.card.banks.map((b) => b.bik), ['CASPKZKA', ''], 'БИК по ИИК');
  if (!process.exitCode) console.log('ВСЁ ОК');
}
