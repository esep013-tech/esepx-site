// Значения с госсайтов (кабинет статистики и др.) → по нашим правилам (решение Жанны 05.12.2026):
// лишние пробелы и переносы убираются; текст КАПСОМ — в обычный регистр: имена людей — каждое слово с заглавной
// («Утебаева Жанна Ивановна», «оглы/кызы» — строчными), адреса и КАТО — названия с заглавной, «г., ул., район…» строчными,
// остальное — как предложение (ОКЭД, форма собственности…). Аббревиатуры (ТОО, ИП, РК, ОКЭД…) остаются заглавными.
// Текст, уже набранный в обычном регистре, не меняется (только пробелы).
// Режимы: 'person' | 'place' | 'sentence' | 'email' | 'keep' (только пробелы).
export type NormMode = 'person' | 'place' | 'sentence' | 'email' | 'keep';

export const ABBR = new Set(['ТОО', 'ТДО', 'ИП', 'АО', 'НАО', 'ПАО', 'ООО', 'ЗАО', 'ОАО', 'РК', 'РФ', 'КХ', 'ФХ', 'КФХ', 'ПК', 'ГУ', 'КГУ', 'РГУ', 'РГП', 'ГКП',
  'ГККП', 'КГП', 'КГКП', 'ОО', 'ОФ', 'ОЮЛ', 'ЖШС', 'ЖК', 'ЖСН', 'БСН', 'ИИН', 'БИН', 'БИИН', 'КАТО', 'ОКЭД', 'КРП', 'КФС', 'КСЭ', 'КОПФ', 'НДС',
  'СНР', 'ЭЦП', 'ЭСФ', 'ИС', 'ЦОН', 'МСБ', 'ЕАЭС', 'СНГ', 'США', 'КНР', 'ТЦ', 'ТРЦ', 'БЦ', 'АЗС', 'СТО', 'ВКО', 'ЗКО', 'СКО', 'ЮКО', 'LLP', 'LLC', 'IT',
  'ИТ', 'ЖКХ', 'ТЭЦ', 'ГРЭС', 'СЭЗ', 'КСК', 'ПКСК', 'ОСИ', 'ИЖС', 'ЖБИ', 'ГСМ', 'ТМЦ', 'СМР', 'ПСД']);
// служебные слова адреса — строчными
const PLACE_LOW = new Set(['г', 'гор', 'город', 'обл', 'область', 'области', 'р-н', 'рн', 'район', 'района', 'ул', 'улица', 'пр', 'пр-т', 'пр-кт', 'проспект',
  'мкр', 'мкрн', 'микрорайон', 'д', 'дом', 'кв', 'квартира', 'оф', 'офис', 'с', 'село', 'п', 'пос', 'поселок', 'посёлок', 'а', 'аул', 'б-р', 'бульвар',
  'пер', 'переулок', 'ш', 'шоссе', 'туп', 'тупик', 'зд', 'здание', 'корп', 'корпус', 'к', 'стр', 'строение', 'блок', 'уч', 'участок', 'пом', 'помещение',
  'нп', 'ст', 'станция', 'тер', 'территория', 'кс', 'и', 'на', 'в', 'км', 'им', 'имени', 'пл', 'площадь', 'наб', 'набережная',
  'көшесі', 'көш', 'ауданы', 'аудан', 'облысы', 'қаласы', 'қ', 'ауылы', 'ауыл', 'үй', 'пәтер', 'даңғылы', 'шағын', 'ауданы', 'кеңсе']);
// частицы в ФИО — строчными (кроме первого слова)
const PERSON_LOW = new Set(['оглы', 'оглу', 'кызы', 'гызы', 'улы', 'ұлы', 'қызы', 'уулу', 'ибн', 'бин', 'фон', 'де', 'ван', 'дер']);
// собственные имена, которые в «предложении» остаются с заглавной
const PROPER = new Set(['казахстан', 'казахстана', 'казахстане', 'казахстанской', 'казахстанский', 'қазақстан', 'қазақстан', 'республики', 'алматы',
  'астана', 'астаны', 'шымкент', 'шымкента', 'караганда', 'караганды', 'актобе', 'атырау', 'павлодар', 'костанай', 'тараз', 'кызылорда', 'туркестан',
  'семей', 'уральск', 'актау', 'кокшетау', 'петропавловск', 'талдыкорган', 'жезказган', 'экибастуз', 'темиртау', 'конаев', 'россии', 'россия']);

const LETTER = /\p{L}/u;
const capWord = (w: string) => w.charAt(0).toLocaleUpperCase('ru') + w.slice(1).toLocaleLowerCase('ru');
const isUpper = (w: string) => w === w.toLocaleUpperCase('ru') && w !== w.toLocaleLowerCase('ru');
const isRoman = (w: string) => /^[IVXLC]+$/.test(w);
// неизвестная аббревиатура: 2–5 букв без гласных (ЖКХ, ВЛКСМ) — остаётся заглавной
const isConsAbbr = (w: string) => w.length >= 2 && w.length <= 5 && !/[аеёиоуыэюяәіөұүaeiouy]/i.test(w);
// перед инициалом в адресе: «ул. А.Байтурсынова», «им. Б.Момышулы»
const BEFORE_INITIAL = new Set(['ул', 'улица', 'пр', 'пр-т', 'пр-кт', 'проспект', 'им', 'имени', 'пер', 'переулок', 'б-р', 'бульвар', 'мкр', 'мкрн',
  'микрорайон', 'ш', 'шоссе', 'туп', 'тупик', 'пл', 'площадь', 'наб', 'набережная']);

/** строка набрана КАПСОМ (≥ 80 % букв заглавные, букв хотя бы 3) */
export function isCaps(s: string): boolean {
  const L = [...s].filter((c) => LETTER.test(c));
  if (L.length < 3) return false;
  return L.filter((c) => c !== c.toLocaleLowerCase('ru')).length / L.length >= 0.8;
}
/** все буквы строчные */
const isLowerAll = (s: string) => { const L = [...s].filter((c) => LETTER.test(c)); return L.length > 0 && L.every((c) => c === c.toLocaleLowerCase('ru')); };

/** только пробелы и переносы: двойные пробелы, пробел перед запятой/точкой, запятая без пробела после */
export function normSpaces(s: string): string {
  return String(s ?? '').replace(/\r/g, '').replace(/[ \t   ]+/g, ' ').replace(/ *\n[ \n]*/g, '\n')
    .replace(/ +([,.;:)»])/g, '$1').replace(/([(«]) +/g, '$1').replace(/,(?=\p{L})/gu, ', ').trim();
}

// слово (с дефисами: «Иванова-Петрова», «р-н», «Самал-2») — регистр по режиму
// initial — однобуквенное слово с точкой перед словом (инициал), inQ — внутри кавычек (наименование)
function word(w: string, mode: NormMode, first: boolean, initial = false, inQ = false): string {
  const up = w.toLocaleUpperCase('ru'), low = w.toLocaleLowerCase('ru');
  if (isUpper(w) && (ABBR.has(up) || isRoman(w))) return w;
  if (mode === 'person') return !first && PERSON_LOW.has(low) ? low : w.split('-').map(capWord).join('-');
  if (mode === 'place') {
    if (initial) return up;
    if (PLACE_LOW.has(low)) return low;
    if (isUpper(w) && isConsAbbr(w)) return w;
    return w.split('-').map((p) => /^\d/.test(p) ? p : capWord(p)).join('-');
  }
  if (isUpper(w) && isConsAbbr(w)) return w;
  if (inQ) return w.split('-').map((p) => /^\d/.test(p) ? p : capWord(p)).join('-');   // наименование в кавычках: «Руф Маркет»
  return PROPER.has(low) ? capWord(low) : low;   // sentence
}

/** привести значение к нашим правилам; mode — как в шапке файла */
export function normText(v: unknown, mode: NormMode = 'sentence'): string {
  let s = normSpaces(String(v ?? ''));
  if (!s || mode === 'keep') return s;
  if (mode === 'email') return s.replace(/\s+/g, '').toLowerCase();
  // регистр меняем только у КАПСа (и у ФИО целиком строчными) — набранное человеком не трогаем
  if (!(isCaps(s) || (mode === 'person' && isLowerAll(s)))) return s;
  let n = 0, prev = '', prevInit = false;
  s = s.replace(/[\p{L}]+(?:-[\p{L}\d]+)*/gu, (w: string, at: number, all: string) => {
    // инициал в адресе: буква + точка + слово, после «ул., им., пр.…» или после другого инициала
    const initial = mode === 'place' && w.length === 1 && /^\.\s?\p{L}/u.test(all.slice(at + 1)) && (BEFORE_INITIAL.has(prev) || prevInit);
    const before = all.slice(0, at);
    const inQ = before.split('«').length > before.split('»').length || (before.match(/["“”„]/g) || []).length % 2 === 1;
    const out = word(w, mode, n++ === 0, initial, inQ);
    prev = w.toLocaleLowerCase('ru'); prevInit = initial;
    return out;
  });
  // инициалы в адресе — с пробелом: «ул. А. Байтурсынова», «А. Б. Иванова»
  if (mode === 'place') for (let i = 0; i < 2; i++) s = s.replace(/(^|[\s.,(])(\p{Lu})\.(?=\p{Lu})/gu, '$1$2. ');
  if (mode === 'sentence') {
    // с заглавной: первая буква строки, после открывающей кавычки и после конца предложения
    s = s.replace(/^([^\p{L}]*)(\p{L})/u, (_m, a, b) => a + b.toLocaleUpperCase('ru'))
      .replace(/([«"“„]\s*)(\p{Ll})/gu, (_m, a, b) => a + b.toLocaleUpperCase('ru'))
      .replace(/([.!?]\s+)(\p{Ll})(?=\p{Ll}{2})/gu, (_m, a, b) => a + b.toLocaleUpperCase('ru'));
  }
  return s;
}

/** режим по подписи поля (кабинет статистики и похожие формы) */
export function normModeOf(label: string): NormMode {
  const l = String(label ?? '').toLowerCase().replace(/ё/g, 'е');
  if (/(e-?mail|email|электрон|эл\.\s*почт)/.test(l)) return 'email';
  if (/(^|[^а-яәіңғүұқөһ])(биин|бин|иин|бсн|жсн)([^а-яәіңғүұқөһ]|$)|телефон|численн|^тел\b/.test(l)) return 'keep';
  if (/(фио|аты-жөні|руковод|басшы|директор|контактн.*лиц)/.test(l)) return 'person';
  if (/(адрес|мекен|като|әаоқ)/.test(l)) return 'place';
  return 'sentence';
}
