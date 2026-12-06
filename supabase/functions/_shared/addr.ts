// Адрес с госсайтов (кабинет налогоплательщика, реестр юрлиц, кабинет статистики) → коротко, по нашим правилам
// (решение Жанны 05.12.2026, карточка docs/tasks/2026-12-05-rekvizity-iz-knp.md):
//   «Республика Казахстан, город республиканского значения Шымкент, район Тұран, улица Г. ИЛЯЕВА, дом 2, квартира 48»
//   → «РК, г. Шымкент, р-н Тұран, ул. Г. Иляева, д. 2, кв. 48».
// Страна — «РК» первым (нет страны — дописываем); почтовый индекс в коротком виде убираем (в полном — оставляем, решение Жанны 06.12 12:15); район оставляем; тип части («город», «улица», «дом»…)
// сокращаем только целым словом в начале части (между запятыми); названия КАПСОМ или строчными — каждое слово с заглавной,
// набранное как надо — не трогаем; повторы («г. г.», «ул.ул.») убираем; порядок частей не меняем.
// Один файл на всех: robot-api (КНП, статистика) и registry (реестр юрлиц). Кабинет копию не держит.
import { ABBR, isCaps } from './text_norm.ts';

// [что в начале части, на что заменить]; порядок важен: длинное раньше короткого («сельский округ» раньше «село»)
const W = (words: string) => `(?:${words})(?:\\s+|(?=\\d)|$)`;   // целое слово: дальше пробел, цифра или конец части
const A = (abbr: string) => `(?:${abbr})\\s*`;                     // сокращение с точкой: «ул.», «д.2»
const PRE: [RegExp, string][] = ([
  // «г.р.з.» / «г.о.з.» (город республиканского / областного значения) — раньше «г.», иначе остаётся «г. Р.З. Шымкент»
  [W('город республиканского значения|город областного значения|город районного значения|город|гор\\.?') + '|' + A('г\\.\\s?[ро]\\.\\s?з\\.') + '|' + A('г\\.'), 'г.'],
  [W('сельский округ') + '|' + A('с\\.\\s?о\\.'), 'с.о.'],
  [W('поселок|посёлок|пос\\.?') + '|' + A('п\\.'), 'пос.'],
  [W('село') + '|' + A('с\\.'), 'с.'],
  [W('аул') + '|' + A('а\\.'), 'а.'],
  [W('микрорайон|мкрн\\.?|мкр\\.?') + '|' + A('мкр\\.|мкрн\\.'), 'мкр.'],
  [W('жилой массив') + '|' + A('ж\\.\\s?м\\.'), 'ж.м.'],
  [W('улица') + '|' + A('ул\\.'), 'ул.'],
  [W('проспект|пр-т\\.?|пр-кт\\.?') + '|' + A('пр\\.|пр-т\\.|пр-кт\\.'), 'пр.'],
  [W('переулок') + '|' + A('пер\\.'), 'пер.'],
  [W('бульвар|б-р\\.?'), 'б-р'],
  [W('шоссе') + '|' + A('ш\\.'), 'ш.'],
  [W('площадь') + '|' + A('пл\\.'), 'пл.'],
  [W('квартал|кв-л\\.?'), 'кв-л'],
  [W('номер дома|дом') + '|' + A('д\\.'), 'д.'],
  [W('здание|строение') + '|' + A('зд\\.|стр\\.'), 'стр.'],
  [W('корпус') + '|' + A('корп\\.'), 'корп.'],
  [W('номер квартиры|квартира') + '|' + A('кв\\.'), 'кв.'],
  [W('офис') + '|' + A('оф\\.'), 'оф.'],
  [W('нежилое помещение|помещение') + '|' + A('н\\.\\s?п\\.|пом\\.'), 'пом.'],
  [W('район|р-н\\.?'), 'р-н'],
  [W('область|обл\\.?'), 'обл.'],
] as [string, string][]).map(([re, to]) => [new RegExp('^(?:' + re + ')', 'iu'), to]);
// прочерк вместо значения («улица -», «ул. —», «дом -») — в госбазе пусто (замечание Жанны 06.12.2026)
const DASH = /^[\s\-–—.]*$/u;
const COUNTRY = /^(?:республика\s+казахстан|казахстан|қазақстан(?:\s+республикасы)?|рк|kazakhstan)$/iu;
const isRoman = (w: string) => /^[IVXLC]+$/.test(w);
const capWord = (w: string) => w.charAt(0).toLocaleUpperCase('ru') + w.slice(1).toLocaleLowerCase('ru');

// название: КАПСОМ или всё строчными → каждое слово с заглавной; инициалы («Г.»), римские цифры, аббревиатуры (ТРЦ, ЖК) и номера — как есть
function nameCase(s: string): string {
  const L = [...s].filter((c) => /\p{L}/u.test(c));
  const low = L.length > 0 && L.every((c) => c === c.toLocaleLowerCase('ru'));
  if (!(isCaps(s) || low)) return s;
  // текст в кавычках («MEGA PLANET») — как есть
  return s.split(/(«[^»]*»|"[^"]*")/).map((x, i) => i % 2 ? x : wordsCase(x)).join('');
}
function wordsCase(s: string): string {
  return s.replace(/[\p{L}\d]+(?:-[\p{L}\d]+)*/gu, (w) => {
    const up = w.toLocaleUpperCase('ru');
    if (/^\d/.test(w)) return up;                          // 2а → 2А, 12-б → 12-Б
    if (w === up && (ABBR.has(up) || isRoman(w))) return w;
    return w.split('-').map((p) => /^\d/.test(p) ? p : capWord(p)).join('-');
  });
}

// одна часть адреса (между запятыми) → [короткий тип, название]
// заглавная буква с точкой перед словом — инициал («А. Байтурсынова», «Ш. Уалиханова», «С. Сейфуллина»), а не тип (аул, шоссе, село);
// тип — строчная буква («с. Аксу», «а. Тассай»), номер после неё («д. 5») или «Г.» в адресе КАПСОМ («Г.ШЫМКЕНТ»)
function isInitial(p: string, caps: boolean): boolean {
  const m = p.match(/^(\p{L})\.\s*(\p{L})/u);
  if (!m || m[1] === m[1].toLocaleLowerCase('ru')) return false;
  return !(caps && /^г$/i.test(m[1]));
}

function part(p0: string, caps = false): string {
  let p = p0.replace(/\s+/g, ' ').trim(), pre = '';
  for (let guard = 0; guard < 4; guard++) {           // повторы «г. г. Шымкент», «ул.ул. Абая»
    if (isInitial(p, caps)) break;
    const hit = PRE.find(([re]) => re.test(p));
    if (!hit || (pre && hit[1] !== pre)) break;
    pre = hit[1]; p = p.replace(hit[0], '').trim();
  }
  // «Абайский район», «Туркестанская область», «Тұран ауданы» — тип в конце: «Абайский р-н», «Туркестанская обл.»
  let post = '';
  if (!pre) {
    const m = p.match(/^(.+?)\s+(район|р-н\.?|область|обл\.?)$/iu);
    if (m) { p = m[1]; post = /^р/i.test(m[2]) ? 'р-н' : 'обл.'; }
  }
  if (DASH.test(p)) return '';                        // «улица -», «дом —» — части нет
  p = nameCase(p);
  // инициалы — с пробелом: «А.Байтурсынова» → «А. Байтурсынова», «А.Б.Иванова» → «А. Б. Иванова»
  for (let i = 0; i < 2; i++) p = p.replace(/^((?:\p{Lu}\. )*)(\p{Lu})\.(?=\p{Lu}\p{Ll})/u, '$1$2. ');
  return [pre, p, post].filter(Boolean).join(' ');
}

// одна часть адреса в полном виде: тип — как в источнике, но строчными («город», «улица», «г.»), название — нашим регистром
function fullPart(p0: string, caps: boolean): string {
  let p = p0.replace(/\s+/g, ' ').trim();
  const pre: string[] = [];
  for (let guard = 0; guard < 4; guard++) {
    if (isInitial(p, caps)) break;
    const hit = PRE.find(([re]) => re.test(p));
    if (!hit || (pre.length && hit[1] !== PRE.find(([re]) => re.test(pre[0]))?.[1])) break;
    const w = (p.match(hit[0]) ?? [''])[0].trim().toLocaleLowerCase('ru');
    if (!pre.length) pre.push(w);                      // повтор «г. г.» — один раз
    p = p.replace(hit[0], '').trim();
  }
  let post = '';
  if (!pre.length) {
    const m = p.match(/^(.+?)\s+(район|р-н\.?|область|обл\.?)$/iu);
    if (m) { p = m[1]; post = m[2].toLocaleLowerCase('ru'); }
  }
  if (DASH.test(p)) return '';
  p = nameCase(p);
  for (let i = 0; i < 2; i++) p = p.replace(/^((?:\p{Lu}\. )*)(\p{Lu})\.(?=\p{Lu}\p{Ll})/u, '$1$2. ');
  return [pre[0] ?? '', p, post].filter(Boolean).join(' ');
}

/** адрес полностью, по нашим правилам: слова не сокращаются, почтовый индекс остаётся (решение Жанны 06.12.2026 12:15), регистр — как в кабинете
 *  («КАЗАХСТАН, Г.ШЫМКЕНТ, УЛИЦА АБАЯ, ДОМ 5» → «Казахстан, г. Шымкент, улица Абая, дом 5»). Идёт в «Реквизиты» и документы. */
export function addrFull(s: unknown): string {
  const src = String(s ?? '').replace(/[\r\n\t ]+/g, ' ').trim();
  if (!src) return '';
  const caps = isCaps(src), out: string[] = [];
  for (const x of src.split(/\s*[,;]\s*/).map((y) => y.trim()).filter(Boolean)) {
    const y = COUNTRY.test(x) ? (/^рк$/i.test(x) ? 'РК' : x.split(' ').map((w) => (isCaps(w) || w === w.toLocaleLowerCase('ru') ? capWord(w) : w)).join(' ')) : fullPart(x, caps);
    if (y && out[out.length - 1] !== y && !dupNum(out[out.length - 1], y)) out.push(y);
  }
  return out.join(', ');
}

/** адрес коротко: «РК, г. Шымкент, р-н Тұран, ул. Г. Иляева, д. 2, кв. 48»; пусто → '' */
export function addrShort(s: unknown): string {
  const src = String(s ?? '').replace(/[\r\n\t ]+/g, ' ').trim();
  if (!src) return '';
  const parts = src.split(/\s*[,;]\s*/).map((x) => x.trim()).filter(Boolean)
    .filter((x) => !/^(?:(?:почтовый\s+)?индекс\s*:?\s*)?\d{6}$/iu.test(x));   // почтовый индекс
  let country = false;
  const out: string[] = [], caps = isCaps(src);
  for (const x of parts) {
    if (COUNTRY.test(x)) { country = true; continue; }
    const y = part(x, caps);
    if (y && out[out.length - 1] !== y && !dupNum(out[out.length - 1], y)) out.push(y);
  }
  if (!out.length && !country) return '';
  return ['РК', ...out].join(', ');
}

// квартира, офис, помещение — одна группа: номер из поля «Номер квартиры» КНП не дописываем, если в адресе уже есть любой из них с этим номером
const FLAT_WORDS = 'номер квартиры|квартира|кв\\.|кв|офис|оф\\.|оф|нежилое помещение|помещение|пом\\.|н\\.\\s?п\\.';
const FLAT_TYPE = new RegExp('^(?:' + FLAT_WORDS + ')\\s*', 'iu');
// подряд идущий дубль номера: «офис 48, 48» → «офис 48» (часть — только номер, и тем же номером кончается предыдущая часть)
const NUM_ONLY = /^\d+[\p{L}]?(?:[-/]\d+[\p{L}]?)?$/u;
// дубль номера убираем только после квартиры/офиса/помещения: «офис 48, 48» → «офис 48»; «мкр. 5, 5» — дом, оставляем (контролёр 06.12.2026)
const dupNum = (prev: string | undefined, x: string) => !!prev && FLAT_TYPE.test(prev) && NUM_ONLY.test(x) && prev.toLocaleLowerCase('ru').endsWith(' ' + x.toLocaleLowerCase('ru'));

const STREET_TYPE = new RegExp('^(?:' + [W('улица|микрорайон|мкрн\\.?|мкр\\.?|проспект|пр-т\\.?|пр-кт\\.?|переулок|бульвар|б-р\\.?|шоссе|площадь|квартал|кв-л\\.?|жилой массив'),
  A('ул\\.|мкр\\.|мкрн\\.|пр\\.|пер\\.|ш\\.|пл\\.|ж\\.\\s?м\\.')].join('|') + ')', 'iu');

/** полный адрес из частей формы КНП (Место нахождения, Улица, Номер дома, Корпус, Номер квартиры): чего нет в «Месте нахождения» — дописываем
 *  полными словами («улица», «дом», «квартира»), почтовый индекс — первым, если его нет, остальное — как в источнике. Он идёт в «Реквизиты» и документы
 *  (единое правило для всех источников, решение Жанны 06.12.2026); короткий вид — addrShort, только для показа. */
export function addrJoinFull(base: string, street?: string, house?: string, corp?: string, flat?: string, index?: string): string {
  const norm = (t: string) => t.toLowerCase().replace(/ё/g, 'е').replace(/[^\p{L}\d]+/gu, ' ').trim();
  const b = String(base ?? '').replace(/[\r\n\t ]+/g, ' ').trim(), nb = ' ' + norm(b) + ' ';
  const add: string[] = [];
  const st0 = String(street ?? '').replace(/\s+/g, ' ').trim();
  const st = DASH.test(st0) || DASH.test(st0.replace(STREET_TYPE, '')) ? '' : st0;
  // в поле «Улица» тип — только уличный (ул., пр., мкр…); «Г. ИЛЯЕВА» — инициал, а не город
  const stType = st.match(STREET_TYPE)?.[0] ?? '';
  if (st && !nb.includes(' ' + norm(st.slice(stType.length)) + ' ')) add.push(stType ? st : 'улица ' + st);
  for (const [v, t] of [[house, 'дом'], [corp, 'корпус'], [flat, 'квартира']] as [string | undefined, string][]) {
    const x = String(v ?? '').trim();
    if (!x || DASH.test(x)) continue;
    // уже есть в «Месте нахождения» («дом 2», «д. 2») — не дублируем. Квартира, офис и помещение — одна группа (задача Жанны 06.12.2026 18:31):
    // в «Месте нахождения» «офис 48», в поле «Номер квартиры» «48» или «квартира 48» — номер второй раз не дописываем
    const num = t === 'квартира' ? x.replace(FLAT_TYPE, '').trim() || x : x;
    const re = new RegExp('(^|,)\\s*(' + (t === 'дом' ? 'дом|д\\.|номер дома' : t === 'квартира' ? FLAT_WORDS : 'корпус|корп\\.') + ')\\s*' + num.replace(/[.*+?^${}()|[\]\\/]/g, '\\$&') + '\\s*(,|$)', 'iu');
    if (re.test(b)) continue;
    add.push(PRE.some(([r]) => r.test(x)) ? x : t + ' ' + x);
  }
  // почтовый индекс (отдельное поле КНП) — в начало, если в «Месте нахождения» его нет
  const ix = String(index ?? '').replace(/\D/g, '');
  const pre = /^\d{6}$/.test(ix) && !new RegExp('(^|\\D)' + ix + '(\\D|$)').test(b) ? [ix] : [];
  return addrFull([...pre, b, ...add].filter(Boolean).join(', '));
}

/** то же коротко: «РК, г. Шымкент, р-н Тұран, ул. Г. Иляева, д. 2, кв. 48» — только для показа */
export function addrJoin(base: string, street?: string, house?: string, corp?: string, flat?: string): string {
  return addrShort(addrJoinFull(base, street, house, corp, flat));
}

/** юр. адрес + своя «квартира / офис» из «Реквизитов» (requisites.f.addr_suffix, задача Жанны 06.12.2026 15:35):
 *  «…, дом 2» + «квартира 48» → «…, дом 2, квартира 48». В адресе уже есть квартира/офис/помещение или та же часть — адрес как есть.
 *  То же в кабинете (addrLegalFull) и в SQL (private.addr_full). */
const ROOM = /^(?:квартира|кв\.|кв\s*\d|офис|оф\.|оф\s*\d|нежилое помещение|помещение|пом\.|н\.\s?п\.|комната|ком\.)/iu;
const norm = (v: string) => v.toLowerCase().replace(/ё/g, 'е').replace(/[«»"'“”.,]/g, ' ').replace(/\s+/g, ' ').trim();
export function addrWithSuffix(addr: unknown, sfx: unknown): string {
  const a = String(addr ?? '').trim(), s = String(sfx ?? '').replace(/\s+/g, ' ').trim().replace(/^,\s*/, '');
  if (!a || !s) return a;
  const parts = a.split(',');
  if (parts.some((p) => ROOM.test(p.trim()) || norm(p) === norm(s))) return a;
  return a + ', ' + s;
}
