// Данные фирм — не в ИИ (карточка 2026-12-04-pomoshnik-bez-dannyh, П2).
// Перед отправкой в модель: (1) замена по словарю — фирмы пользователя → «Фирма N», люди → «Человек N», сам пользователь → «Я»;
// (2) маски — ИИК, номера карт, БИН/ИИН, телефоны, почта, БИК, контрагенты с формой (ТОО «…», ИП …) → [Контрагент N], суммы → [СУММА];
// (3) предохранитель — если после масок осталось настоящее название, БИН, ФИО или 10+ цифр подряд, в модель не отправляем.
// Обратно (в ответ пользователю) метки заменяются настоящими названиями — у нас на сервере.
// Исходные значения в журнал не пишутся: наружу отдаются только счётчики (counts) и метка → id (pseudoMap).

export type Firm = { id: string; name?: string | null; full_name?: string | null; bin?: string | null };
export type Person = { id: string; name?: string | null };
type Entry = { label: string; id: string; show: string; re: RegExp[] };
export type Dict = { firms: Entry[]; people: Entry[]; bins: string[]; me: RegExp[] };
export type MaskState = { counts: Record<string, number>; cps: Map<string, string> };   // контрагент: текст → метка

const L = '\\p{L}\\p{N}';
const FORMS = 'ТОО|АО|ИП|ПК|КХ|ФХ|ЧК|ОО|ОФ|ГУ|РГП|ГКП|КГП|КГУ|ПТ|ПОО|ЖСК|КСК|ОЮЛ|LLP|LLC|JSC';
// ТОО, ИП, АО — в любом регистре («тоо», «Ип»); остальные формы — как пишутся (чтобы «пк», «гу» в тексте не считать формой)
const FORMS_RX = '[Тт][Оо][Оо]|[Ии][Пп]|[Аа][Оо]|ПК|КХ|ФХ|ЧК|ОО|ОФ|ГУ|РГП|ГКП|КГП|КГУ|ПТ|ПОО|ЖСК|КСК|ОЮЛ|LLP|LLC|JSC';
const W = '[А-ЯЁӘҒҚҢӨҰҮҺІа-яёәғқңөұүһіA-Za-z][А-ЯЁӘҒҚҢӨҰҮҺІа-яёәғқңөұүһіA-Za-z0-9-]*';
const WU = '[А-ЯЁӘҒҚҢӨҰҮҺІA-Z][А-ЯЁӘҒҚҢӨҰҮҺІа-яёәғқңөұүһіA-Za-z0-9-]*';   // слово с заглавной
const STOP = '(?:и|или|а|на|по|в|во|с|со|у|к|от|до|без|для|из|о|об|при|про|за|не|нам|нас|мне|ещё|еще|есть|нет|все|всех|какие|какой|сколько|плательщик\\p{L}*|работник\\p{L}*|фирм\\p{L}*|должн\\p{L}*|оплатил\\p{L}*|вернул\\p{L}*|прислал\\p{L}*|сда\\p{L}*)(?![\\p{L}])';
const NOT_LABEL = '(?!Фирм\\p{L}*\\s*№?\\s*\\d|Человек\\p{L}*\\s*\\d|\\[)';
// ИП Фамилия И.О. (фамилия — с заглавной, или вся строка строчными: «ип сидоров»)
const CP_IP = new RegExp('(?<![\\p{L}\\p{N}])(?:ИП|Ип|ип)\\s+' + NOT_LABEL + '(?!' + STOP + ')' + W + '(?:\\s*(?:[А-ЯЁӘҒҚҢӨҰҮҺІA-Z]\\.\\s?){1,2})?', 'gu');
// без кавычек: форма и одно-два следующих слова: «ТОО Ромашка Плюс» (слово с заглавной) или «тоо ромашка» (форма строчными)
const CP_BARE = new RegExp('(?<![\\p{L}\\p{N}\\[])(?:(?:' + FORMS_RX + ')\\s+' + NOT_LABEL + '(?!' + STOP + ')' + WU + '(?:\\s+(?!' + STOP + ')' + WU + ')?'
  + '|(?:[Тт][Оо][Оо]|[Аа][Оо]|[Ии][Пп])\\s+' + NOT_LABEL + '(?!' + STOP + ')' + W + '(?:\\s+(?!' + STOP + ')' + W + ')?)', 'gu');
const esc = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const clean = (s: string) => String(s || '').replace(/[«»"“”„']/g, ' ').replace(/\s+/g, ' ').trim();
// убрать организационно-правовую форму («ТОО», «Товарищество с ограниченной ответственностью», «ИП» …) в начале и в конце
const FORM_WORDS = new RegExp('^(?:(?:' + FORMS + ')\\s+|(?:товарищество с ограниченной ответственностью|акционерное общество|индивидуальный предприниматель|крестьянское хозяйство|фермерское хозяйство)\\s+)|\\s+(?:' + FORMS + ')$', 'giu');
const core = (s: string) => clean(clean(s).replace(FORM_WORDS, ' ').replace(FORM_WORDS, ' '));

// шаблон для названия: слова через любые пробелы/кавычки; у последнего длинного слова — любое окончание (падежи: «Демо Строя»)
function namePattern(name: string): string | null {
  const w = clean(name).split(' ').filter(Boolean);
  if (!w.length) return null;
  const total = w.join('').length;
  if (total < 3) return null;
  const parts = w.map((x, i) => {
    if (i === w.length - 1 && x.length >= 5 && /^\p{L}+$/u.test(x)) return esc(x.slice(0, -1)) + '\\p{L}{0,3}';
    return esc(x);
  });
  return parts.join('[\\s«»"“”„\'-]*');
}
function wrap(p: string, withForm: boolean) {
  const f = withForm ? '(?:(?:' + FORMS + ')\\s*)?[«"“„]?\\s*' : '';
  return new RegExp('(?<![' + L + '])' + f + p + '(?:\\s*[»"”])?(?![' + L + '])', 'giu');
}

export function buildDict(firms: Firm[], people: Person[], me?: string | null): Dict {
  const F = [...firms].sort((a, b) => core(a.name || a.full_name || '').localeCompare(core(b.name || b.full_name || ''), 'ru') || String(a.id).localeCompare(String(b.id)));
  const firmsE: Entry[] = F.map((f, i) => {
    const vars = new Set<string>();
    [f.name, f.full_name].forEach((n) => { if (n) { vars.add(clean(n)); const c = core(n); if (c) vars.add(c); } });
    const pats = [...vars].filter((v) => v.length >= 3).sort((a, b) => b.length - a.length).map(namePattern).filter(Boolean) as string[];
    const re = pats.map((p) => wrap(p, true));
    const bin = String(f.bin || '').replace(/\D/g, '');
    if (bin.length === 12) re.unshift(new RegExp('(?<!\\d)' + bin.split('').join('[\\s-]?') + '(?!\\d)', 'g'));
    return { label: 'Фирма ' + (i + 1), id: f.id, show: f.name || f.full_name || '', re };
  });
  const seen = new Set<string>();
  const peopleE: Entry[] = [];
  people.forEach((p) => {
    const n = clean(p.name || ''); if (!n || seen.has(p.id)) return; seen.add(p.id);
    const w = n.split(' ').filter(Boolean), vars = new Set<string>([n]);
    if (w.length >= 2) { vars.add(w[0] + ' ' + w[1]); vars.add(w[1] + ' ' + w[0]); }
    if (w.length >= 3) vars.add(w[1] + ' ' + w[2]);            // Имя Отчество
    if (w[0] && w[0].length >= 5) vars.add(w[0]);               // фамилия отдельно — только длинная
    const re = [...vars].sort((a, b) => b.length - a.length).map(namePattern).filter(Boolean).map((x) => wrap(x as string, false));
    peopleE.push({ label: 'Человек ' + (peopleE.length + 1), id: p.id, show: n, re });
  });
  const meRe = me ? [...new Set([clean(me), ...(clean(me).split(' ').length >= 2 ? [clean(me).split(' ').slice(0, 2).join(' '), clean(me).split(' ').slice(0, 2).reverse().join(' ')] : [])])]
    .map(namePattern).filter(Boolean).map((x) => wrap(x as string, false)) : [];
  return { firms: firmsE, people: peopleE, bins: F.map((f) => String(f.bin || '').replace(/\D/g, '')).filter((b) => b.length === 12), me: meRe };
}

export const newMaskState = (): MaskState => ({ counts: {}, cps: new Map() });
const bump = (st: MaskState, k: string, n = 1) => { if (n) st.counts[k] = (st.counts[k] || 0) + n; };
function rep(t: string, re: RegExp, to: string | ((m: string) => string), st: MaskState, k: string) {
  let n = 0; const out = t.replace(re, (m: string) => { n++; return typeof to === 'string' ? to : to(m); }); bump(st, k, n); return out;
}

// всё, что похоже на реквизиты, — метками; порядок важен (ИИК и карты — раньше БИН)
export function maskText(text: string, d: Dict, st: MaskState, opt: { sums: boolean }): string {
  let t = String(text || '');
  // свои фирмы, люди, сам пользователь — по словарю (сначала БИН своих фирм, потом названия)
  d.firms.forEach((e) => e.re.forEach((re) => { t = rep(t, re, e.label, st, 'firm'); }));
  d.me.forEach((re) => { t = rep(t, re, 'Я', st, 'person'); });
  d.people.forEach((e) => e.re.forEach((re) => { t = rep(t, re, e.label, st, 'person'); }));
  t = rep(t, /KZ\s?\d{2}(?:\s?[0-9A-Z]){16}/gi, '[ИИК]', st, 'iik');
  t = rep(t, /(?<![\dA-Z])[A-Z]{4}KZ[A-Z0-9]{2}(?:[A-Z0-9]{3})?(?![\dA-Z])/g, '[БИК]', st, 'bik');
  t = rep(t, /[\w.+-]+@[\w-]+\.[\w.]+/g, '[ПОЧТА]', st, 'email');
  t = rep(t, /(?<!\d)\d{4}[\s-]?\d{4}[\s-]?\d{4}[\s-]?\d{4}(?!\d)/g, '[КАРТА]', st, 'card');
  // мобильные и городские: +7 701 123 45 67, 8(701)1234567, 8 (7172) 12-34-56, +7 (72722) 1-23-45
  t = rep(t, /(?:\+7|(?<!\d)8)[\s-]*(?:\(\s*\d{3,5}\s*\)|\d{3})[\s-]*\d(?:[\s-]?\d){4,6}(?!\d)/g, '[ТЕЛ]', st, 'phone');
  t = rep(t, /(?<!\d)\d{12}(?!\d)/g, '[БИН]', st, 'bin');
  t = rep(t, /(?<!\d)\d{3}[\s-]\d{3}[\s-]\d{3}[\s-]\d{3}(?!\d)/g, '[БИН]', st, 'bin');   // БИН с пробелами
  // контрагенты: ТОО «…», «…» ТОО, ИП Фамилия И.О.
  const cp = (m: string) => { const k = clean(m); if (!st.cps.has(k)) st.cps.set(k, '[Контрагент ' + (st.cps.size + 1) + ']'); return st.cps.get(k)!; };
  // форма — в любом регистре («тоо», «Ип», «АО»)
  t = rep(t, new RegExp('(?<![' + L + '])(?:' + FORMS_RX + ')\\s*[«"“„][^»"”\\n]{1,80}[»"”]', 'gu'), cp, st, 'cp');
  t = rep(t, new RegExp('[«"“„][^»"”\\n]{1,80}[»"”]\\s*(?:' + FORMS_RX + ')(?![' + L + '])', 'gu'), cp, st, 'cp');
  t = rep(t, CP_IP, cp, st, 'cp');
  // без кавычек: форма и следующие одно-два слова («ТОО Ромашка», «ип Сидоров А.Б.»)
  t = rep(t, CP_BARE, cp, st, 'cp');
  if (opt.sums) {
    t = rep(t, /(?<![\d.,])\d[\d\s ]*(?:[.,]\d+)?\s*(?:(?:млн|млрд|тыс)\.?\s*)?(?:₸|тг\.?|тенге|теңге|KZT)(?![\p{L}])/giu, '[СУММА]', st, 'sum');
    t = rep(t, /(?<![\d.,])\d+(?:[.,]\d+)?\s*(?:млн|млрд|тыс)\.?(?![\p{L}])/giu, '[СУММА]', st, 'sum');
    // без валюты: группы разрядов «1 500 000» и числа от 4 знаков (метки «Фирма 1» и годы до 4 знаков с точкой даты не трогаем)
    t = rep(t, /(?<![\d.,\-\/])\d{1,3}(?:[\s\u00a0]\d{3})+(?:[.,]\d{1,2})?(?![\d.,\-\/])/g, '[СУММА]', st, 'sum');
    t = rep(t, /(?<![\d.,\-\/])\d{4,}(?:[.,]\d{1,2})?(?![\d.,\-\/])/g, (m) => /^(?:19|20)\d\d$/.test(m) ? m : '[СУММА]', st, 'sum');
  }
  return t;
}

// предохранитель: что-то настоящее осталось — причина; иначе null
export function guardFor(d: Dict) {
  return (text: string): string | null => {
    const t = String(text || '');
    for (const e of d.firms) for (const re of e.re) { re.lastIndex = 0; if (re.test(t)) { re.lastIndex = 0; return 'в тексте осталось название или БИН фирмы'; } }
    for (const e of d.people) for (const re of e.re) { re.lastIndex = 0; if (re.test(t)) { re.lastIndex = 0; return 'в тексте осталось имя человека'; } }
    const digits = t.replace(/[\s()\-\u00a0]/g, '');
    for (const b of d.bins) if (digits.includes(b)) return 'в тексте остался БИН/ИИН фирмы';
    if (/\d{10,}/.test(digits)) return 'в тексте 10 и больше цифр подряд';
    // контрагент с формой (в любом регистре) остался без маски
    if (new RegExp('(?<![' + L + '\\[])(?:' + FORMS_RX + ')\\s*[«"“„]', 'u').test(t)) return 'в тексте осталось название контрагента';
    CP_BARE.lastIndex = 0; if (CP_BARE.test(t)) { CP_BARE.lastIndex = 0; return 'в тексте осталось название контрагента'; } CP_BARE.lastIndex = 0;
    return null;
  };
}

// обратно: метки → настоящие названия (для показа пользователю)
export function unmaskText(text: string, d: Dict, st: MaskState): string {
  let t = String(text || '');
  const byNum = (arr: Entry[], word: string) => {
    t = t.replace(new RegExp('(?<![' + L + '])' + word + '\\s*№?\\s*(\\d+)(?!\\d)', 'gu'), (m, n) => { const e = arr[Number(n) - 1]; return e && e.show ? e.show : m; });
  };
  byNum(d.firms, 'Фирм[аеуыой]{0,2}');
  byNum(d.people, 'Человек[аеуом]{0,2}');
  st.cps.forEach((label, orig) => { t = t.split(label).join(orig); });
  return t;
}

// метка → id (в журнал — без названий)
export function pseudoMap(d: Dict): Record<string, string> {
  const m: Record<string, string> = {};
  d.firms.forEach((e) => { m[e.label] = e.id; });
  d.people.forEach((e) => { m[e.label] = e.id; });
  return m;
}

// метка «Фирма N» (или номер, или часть названия) → id фирмы; не нашли — null
export function firmByLabel(d: Dict, v: unknown): Entry | null {
  const s = String(v ?? '').trim(); if (!s) return null;
  const m = s.match(/(\d+)/);
  if (/^(?:фирм\p{L}*\s*)?№?\s*\d+$/iu.test(s) && m) return d.firms[Number(m[1]) - 1] || null;
  return d.firms.find((e) => e.re.some((re) => { re.lastIndex = 0; const ok = re.test(s); re.lastIndex = 0; return ok; })) || null;
}
