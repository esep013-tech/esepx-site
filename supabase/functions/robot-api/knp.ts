// Профиль кабинета налогоплательщика (knp.kgd.gov.kz/profile, робот «Мониторинг КН») → снимок companies.kgd_card.
// Робот шлёт то, что собрал скрипт ops/uipath/knp_profile.js:
//   items: [{section, group?, label, value}, …, {table, head:[…], rows:[[…]]}, …]
// Разбор — по названиям разделов и столбцов, а не по порядку. Решения Жанны 05–06.12.2026 (карточка docs/tasks/2026-12-05-rekvizity-iz-knp.md):
//   берём: ИИН и ФИО (только у ИП — руководитель), наименование, дату регистрации, адрес регистрации (полный — в «Реквизиты», короткий — для показа, _shared/addr.ts), e-mail и телефон
//   (в снимок, помощнику не передаются), ККМ, текущие «Дополнительные сведения» (статус), НДС, текущие ОКЭД и коды УГД; банковские счета — только
//   у ТОО и только открытые (банк + ИИК);
//   НЕ берём вообще (выбрасываем, даже из raw): документ, удостоверяющий личность, дату и место рождения, адреса физлица, РКА, ИИН руководителя
//   и учредителей, факс, строки истории (дата прекращения/закрытия/снятия не позже сегодня; будущая — строка текущая, 08.12.2026). Любые 12 цифр, кроме БИН/ИИН фирмы, маскируются.
import { shortForms } from './short.ts';
import { normSpaces, normText } from '../_shared/text_norm.ts';
import { addrJoinFull, addrShort } from '../_shared/addr.ts';
import { bikByIik } from '../_shared/bank_kz.ts';

export type KnpItem = { section?: string; group?: string; label?: string; value?: string; table?: string; head?: string[]; rows?: unknown[] };

const low = (s: unknown) => String(s ?? '').toLowerCase().replace(/ё/g, 'е').replace(/\s+/g, ' ').trim();
// запрещённые подписи и столбцы (личные данные, служебное)
// почтовый индекс фирмы берём — он остаётся в полном адресе (решение Жанны 06.12.2026 12:15); у физлица его и так не читаем (только ИИН и ФИО)
const FORBID = /рожд|документ|удостовер|паспорт|кем выдан|серия|(^|[^а-я])рка([^а-я]|$)|факс/;
const PHYS = /физическ/;                         // «Сведения о физическом лице»
const PHYS_OK = /^(иин|фамилия|имя|отчество)$/;  // из раздела физлица — только это
const HIST = /дата\s*(прекращ|закрыт|снят)/;     // столбец даты прекращения / закрытия / снятия
const dt = (v: string) => { const d = v.match(/(\d{2})\.(\d{2})\.(\d{4})/); if (d) return `${d[3]}-${d[2]}-${d[1]}`; const i = v.match(/(\d{4})-(\d{2})-(\d{2})/); return i ? i[0] : ''; };
/** строка истории — только если в столбце прекращения / закрытия / снятия дата не позже сегодня (Алматы) или не дата («да» и т. п.);
 *  пусто / «-» / дата в будущем — строка текущая (ТОО ТехСпецИндустрия: «Приостановление деятельности» 12.03.2026 – 11.03.2029, 08.12.2026) */
export const histPast = (v: string, today = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10)) => {
  const x = (v ?? '').trim(); if (!x || /^[-–—]+$/.test(x)) return false;
  const d = dt(x); return !d || d <= today;
};
const cap1 = (s: string) => s.charAt(0).toLocaleUpperCase('ru') + s.slice(1);
/** марка ККМ без версии программы: «Kaspi Касса v2.3.1» → «Kaspi Касса», «WebKassa (версия 3.0)» → «WebKassa» (решение Жанны 06.12.2026 15:02);
 *  та же функция — kkmModel в cabinet/index.html */
export const kkmModel = (s: string) => String(s ?? '').replace(/[\s,(]+(?:v|ver|version|версия|верс|вер)\.?\s*\d[\w.-]*\)?/giu, '')
  .replace(/\s+\d+(?:\.\d+)+$/u, '').replace(/[\s,(]+$/u, '').trim();
/** значение в ячейке есть: не пусто и не «-» / «—» / «нет данных» */
const filled = (v: string) => !!v && !/^[-–—]+$/.test(v) && !/^нет\s+данных$/i.test(v);

/** название органа госдоходов КАПСОМ → «УГД по району Тұран», «ДГД по г. Шымкент», «УГД по Абайскому району» */
export function ugdName(v: string): string {
  const s = normSpaces(v);
  if (!s || s !== s.toLocaleUpperCase('ru')) return s;
  const AB = new Set(['угд', 'дгд', 'кгд', 'мф', 'рк', 'сэз', 'мцриэ']);
  const TYPE = /^(району|района|области|области,|городу|г\.?|р-ну|аудану|ауданы|облысы)$/;
  const w = s.toLocaleLowerCase('ru').split(' ');
  return w.map((x, i) => {
    if (AB.has(x.replace(/[^\p{L}]/gu, ''))) return x.toLocaleUpperCase('ru');
    if (i > 0 && TYPE.test(w[i - 1])) return x.split('-').map(cap1).join('-');                                   // «району Тұран», «г. Шымкент»
    if (w[i + 1] && /^(району|района|области|аудану)$/.test(w[i + 1]) && /(ому|ой|ский|ской|скому|ская)$/.test(x)) return cap1(x);   // «Абайскому району»
    return x;
  }).join(' ').replace(/^\p{Ll}/u, (c) => c.toLocaleUpperCase('ru'));
}

type Tbl = { title: string; head: string[]; rows: string[][] };

/** снимок из присланного; firmBin — БИН/ИИН фирмы (его 12 цифр не маскируются) */
export function kgdCard(items0: unknown, firmBin: string) {
  let items: any = items0;
  if (typeof items === 'string') { try { items = JSON.parse(items); } catch { items = []; } }
  if (items && !Array.isArray(items) && Array.isArray(items.items)) items = items.items;
  if (!Array.isArray(items)) items = [];
  // ИИК (KZ + 18 знаков) не трогаем: в нём часто 12 цифр подряд после буквы («KZ12722S000012345678») — иначе счёт терялся
  const mask = (v: string) => v.replace(/(KZ\d{2}[0-9A-Z]{16})(?![0-9A-Z])|(?<!\d)\d{12}(?!\d)/gi, (m, iik) => (iik || m === firmBin ? m : '[ИИН]'));
  const pairs: { sec: string; group: string; label: string; value: string }[] = [];
  const tables: Tbl[] = [];
  for (const it of items.slice(0, 400)) {
    if (!it || typeof it !== 'object') continue;
    if (it.table != null) {
      const title = normSpaces(String(it.table)).slice(0, 200), lt = low(title);
      if (FORBID.test(lt) || PHYS.test(lt)) continue;                    // «Документ, удостоверяющий личность» и т. п.
      const head0 = (Array.isArray(it.head) ? it.head : []).map((h: unknown) => normSpaces(String(h ?? '')).slice(0, 120));
      // строки: массивы или объекты {столбец: значение}
      const rows0: string[][] = (Array.isArray(it.rows) ? it.rows : []).slice(0, 200).map((r: any) => Array.isArray(r)
        ? r.map((x: unknown) => normSpaces(String(x ?? '')).slice(0, 500))
        : head0.map((h: string) => normSpaces(String((r ?? {})[h] ?? '')).slice(0, 500)));
      const keep = head0.map((h: string) => !FORBID.test(low(h)) && !/(^|[^а-я])(иин|бин)([^а-я]|$)/.test(low(h)));
      const hist = head0.map((h: string) => HIST.test(low(h)));
      // 12 цифр маскируем везде, кроме номеров ККМ (рег. номер ККМ в КГД — тоже 12 цифр)
      const plain = head0.map((h: string) => /ккм|кассов/.test(lt) && /номер/.test(low(h)));
      // «Дополнительные сведения»: столбец прекращения оставляем — из него c.status[].to (у текущих строк дата только в будущем)
      const drop = hist.map((h: boolean) => h && !/дополнительн/.test(lt));
      const rows = rows0.filter((r) => !r.some((x, i) => hist[i] && histPast(x)))   // история (прекращено не позже сегодня) — не берём
        .map((r) => r.map((x, i) => (plain[i] ? x : mask(x))).filter((_, i) => keep[i] && !drop[i]));
      tables.push({ title, head: head0.filter((_: string, i: number) => keep[i] && !drop[i]), rows });
      continue;
    }
    const sec = normSpaces(String(it.section ?? '')).slice(0, 200), label = normSpaces(String(it.label ?? '')).replace(/[:*]+$/, '').trim().slice(0, 200);
    const value = normSpaces(String(it.value ?? '')).slice(0, 1000), group = normSpaces(String(it.group ?? '')).slice(0, 200);
    const ls = low(sec), ll = low(label), lg = low(group);
    if (!label || !value || FORBID.test(ll) || FORBID.test(ls) || FORBID.test(lg)) continue;
    if (PHYS.test(ls) && !PHYS_OK.test(ll)) continue;                      // из раздела физлица — только ИИН и ФИО
    pairs.push({ sec, group, label, value: mask(value) });
  }

  const c: Record<string, any> = {};
  const secOf = (re: RegExp) => pairs.filter((p) => re.test(low(p.sec)));
  const firm = pairs.filter((p) => /индивидуальн|юридическ|налогоплательщик|предпринимател/.test(low(p.sec)) && !PHYS.test(low(p.sec)));
  const phys = secOf(PHYS);
  const pick = (L: typeof pairs, re: RegExp, not?: RegExp) => L.find((p) => re.test(low(p.label)) && !(not && not.test(low(p.label))))?.value ?? '';
  const secTitle = low(firm[0]?.sec ?? '');
  c.kind = /юридическ/.test(secTitle) ? 'UL' : /индивидуальн|предпринимател/.test(secTitle) || phys.length ? 'IP' : (firmBin && Number(firmBin[4]) >= 4 ? 'UL' : 'IP');
  // БИН/ИИН: у ТОО — из раздела юрлица; у ИП — ИИН физлица (это ИИН ИП) или из раздела ИП
  const binRaw = pick(firm, /^(бин|биин|иин|бин\/иин|иин\/бин)$/) || (c.kind === 'IP' ? pick(phys, /^иин$/) : '');
  const bin = binRaw.replace(/\D/g, '');
  if (bin.length === 12) c.bin = bin;
  // наименование: ИП без кавычек — каждое слово с заглавной; с кавычками и у ТОО — как предложение
  const nm = pick(firm, /^(полное\s+)?наименование/, /банк|орган|окэд|каз/);
  if (nm) c.name = shortForms(normText(nm, c.kind === 'IP' && !/[«"“]/.test(nm) ? 'person' : 'sentence'));
  const rd = dt(pick(firm, /дата\s*(гос[а-я]*\s*)?регистрац/, /перерегистр/)); if (rd) c.reg_date = rd;
  // адрес регистрации фирмы — только из раздела ИП/юрлица (адреса физлица не берём)
  const ad = firm.filter((p) => /адрес/.test(low(p.group)) || /адрес|место\s*нахожд/.test(low(p.label)));
  const base = pick(ad, /место\s*нахожд|^адрес/) , street = pick(ad, /^улица/), house = pick(ad, /номер\s*дома|^дом$/), corp = pick(ad, /корпус/), flat = pick(ad, /квартир/);
  const loc = pick(ad, /населенн/);
  // полный адрес — в «Реквизиты» и документы; короткий — только для показа (единое правило для всех источников, решение Жанны 06.12.2026)
  const addr = addrJoinFull(base || loc, street, house, corp, flat, pick(ad, /индекс/));
  if (addr) { c.addr_legal = addr; c.addr_short = addrShort(addr); }
  const em = pick(firm, /почт|e-?mail/, /индекс/); if (em) c.email = em.replace(/\s+/g, '').toLowerCase().slice(0, 200);
  const ph = pick(firm, /телефон/); if (ph) c.phone = ph.slice(0, 60);
  // руководитель: у ИП — ФИО физлица; у ТОО — подпись «Руководитель» в разделе юрлица (без ИИН)
  if (c.kind === 'IP') {
    const fio = [pick(phys, /^фамилия$/), pick(phys, /^имя$/), pick(phys, /^отчество$/)].filter(Boolean).join(' ');
    if (fio) c.director = normText(fio, 'person');
  } else {
    const d = pick(firm, /руковод|директор/, /иин|бин/); if (d) c.director = normText(d, 'person');
  }

  const T = (re: RegExp, not?: RegExp) => tables.find((t) => re.test(low(t.title)) && !(not && not.test(low(t.title))));
  const col = (t: Tbl, re: RegExp, not?: RegExp) => t.head.findIndex((h) => re.test(low(h)) && !(not && not.test(low(h))));
  const at = (r: string[], i: number) => (i >= 0 ? (r[i] ?? '').trim() : '');
  const dash = (v: string) => (v === '-' ? '' : v);

  // ККМ: рег. номер | марка | заводской | год | дата постановки | адрес | ОФД
  const tk = T(/ккм|кассов/);
  if (tk) {
    const i = { reg: col(tk, /регистрац/), model: col(tk, /марка|модель/), serial: col(tk, /заводск/), year: col(tk, /год/), date: col(tk, /дата/), addr: col(tk, /адрес/), ofd: col(tk, /офд|оператор/) };
    c.kkm = tk.rows.map((r) => ({
      // рег. номер — только в снимке (по нему сравниваются списки ККМ), в кабинете не показывается; адрес ККМ — коротко (решение Жанны 06.12.2026 15:01),
      // полный адрес с индексом — только у юридического адреса фирмы
      reg_no: at(r, i.reg), model: kkmModel(dash(at(r, i.model))), serial: dash(at(r, i.serial)), year: at(r, i.year).replace(/\D/g, '').slice(0, 4),
      reg_date: dt(at(r, i.date)), addr: addrShort(at(r, i.addr)), addr_short: addrShort(at(r, i.addr)), ofd: shortForms(normText(dash(at(r, i.ofd)), 'sentence')),
    })).filter((k) => k.reg_no || k.serial || k.model).slice(0, 50);
  }
  // «Дополнительные сведения»: текущие строки (статус налогоплательщика и т. п.)
  const tx = T(/дополнительн/);
  if (tx) {
    // to — дата прекращения (только будущая; старый робот 1.0.21 столбец не присылает — to нет)
    const i = { name: col(tx, /наимен/), value: col(tx, /значен/), from: col(tx, /дата\s*начал|^дата/, HIST), to: col(tx, HIST) };
    c.status = tx.rows.map((r) => { const to = dt(at(r, i.to));
      return { name: normText(at(r, i.name), 'sentence'), value: normText(at(r, i.value), 'sentence'), from: dt(at(r, i.from)) || null, ...(to ? { to } : {}) }; })
      .filter((s) => s.name || s.value).slice(0, 30);
  }
  // НДС: плательщик — только если в строке есть дата постановки или тип постановки (не «-» и не пусто); раздел есть, но «-» / пусто — не плательщик;
  // раздела нет — НДС не задаём (у ИП БС ЕСЕП «Тип постановки: -» читалось как «плательщик», 06.12.2026)
  const tv = T(/(^|[^а-я])ндс([^а-я]|$)/);
  if (tv) {
    const i = { type: col(tv, /тип|вид/), date: col(tv, /дата/) };
    const r = tv.rows.find((x) => !!dt(at(x, i.date)) || filled(at(x, i.type)));
    c.vat = r ? { payer: true, date: dt(at(r, i.date)) || null, type: filled(at(r, i.type)) ? normText(at(r, i.type), 'sentence') : null } : { payer: false };
  }
  // ОКЭД: текущие; «Первичный» — первым; процент — в снимок
  const to = T(/окэд|свидетельств/);
  if (to) {
    const i = { type: col(to, /^тип|вид|признак/), code: col(to, /код/), name: col(to, /наимен/), pct: col(to, /процент|%/) };
    const L = to.rows.map((r) => {
      const m = (at(r, i.code) || r.join(' ')).match(/(?<![\d.])(\d{2})\.?(\d)\.?(\d)\.?(\d)(?!\d)/);
      const n = normText(at(r, i.name), 'sentence');
      return { code: m ? m[1] + m[2] + m[3] + m[4] : '', name: n ? cap1(n) : '', pct: dash(at(r, i.pct)) || null, main: /перв|основн/.test(low(at(r, i.type))) };
    }).filter((o) => o.code);
    L.sort((a, b) => Number(b.main) - Number(a.main));
    const seen = new Set<string>();
    c.oked = L.filter((o) => !seen.has(o.code) && seen.add(o.code)).slice(0, 60).map((o) => [o.code, o.name, o.pct]);
  }
  // налоговая регистрация: текущие; «по месту нахождения» → ugd, «по месту жительства» (ИП) → ugd2
  const tr = T(/налогов[а-я]*\s*регистрац|регистрац[а-я]*\s*учет|органе? гос/);
  if (tr) {
    const i = { code: col(tr, /код/), org: col(tr, /орган|наимен/), type: col(tr, /тип|вид/), from: col(tr, /дата\s*начал|дата\s*постанов/) };
    const L = tr.rows.map((r) => ({ code: ((at(r, i.code) || '').match(/\d{4}/) || [''])[0], name: ugdName(at(r, i.org)), type: normText(at(r, i.type), 'sentence'), from: dt(at(r, i.from)) || null }))
      .filter((u) => u.code);
    c.ugd_list = L.slice(0, 10);
    const loc0 = L.find((u) => /нахожд/.test(low(u.type))) ?? L.find((u) => !/жительств/.test(low(u.type)));
    const home = L.find((u) => /жительств/.test(low(u.type)));
    if (loc0) c.ugd = { code: loc0.code, name: loc0.name };
    if (home && c.kind === 'IP') c.ugd2 = { code: home.code, name: home.name };
  }
  // банковские счета: только у ТОО, только открытые (у ИП счета смешиваются с личными — не берём совсем)
  const tb = T(/банк/);
  if (tb && c.kind === 'UL') {
    const i = { iik: col(tb, /иик|iban|счет|сч[её]т/, /дата|тип|вид|статус/), bank: col(tb, /банк/, /бик|код/), bik: col(tb, /бик|bic/), cur: col(tb, /валют/),
      closed: col(tb, /закрыт|прекращ/), st: col(tb, /статус|состоян/) };
    c.banks = tb.rows.map((r) => {
      const iik = (at(r, i.iik) || r.find((x) => /^KZ[0-9A-Z]{18}$/i.test(x.replace(/\s/g, ''))) || '').replace(/\s/g, '').toUpperCase();
      // в КНП БИК нет — по коду банка в ИИК (5–7-й знаки), справочник _shared/bank_kz.ts
      return { iik, bank: shortForms(normText(at(r, i.bank), 'sentence')), bik: at(r, i.bik).replace(/\s/g, '').toUpperCase() || bikByIik(iik),
        cur: at(r, i.cur).toUpperCase().slice(0, 10),
        closed: !!dash(at(r, i.closed)) || /закрыт/.test(low(at(r, i.st))) };
    }).filter((b) => /^KZ[0-9A-Z]{18}$/.test(b.iik) && !b.closed).map(({ closed: _c, ...b }) => b).slice(0, 30);
    // тип счёта: есть в таблице КНП столбец «Тип / Вид счёта» и в нём «депозитный» / «сберегательный» — type: 'депозитный' (плашка в кабинете,
    // решение Жанны 06.12.2026 14:21); столбца нет — типа нет
    const ti = col(tb, /тип|вид/, /валют|банк|постанов|закрыт|открыт/);
    if (ti >= 0) for (const b of c.banks as { iik: string; type?: string }[]) {
      const r = tb.rows.find((x) => x.some((y) => y.replace(/\s/g, '').toUpperCase() === b.iik));
      if (r && /депозит|сберегат/i.test(at(r, ti))) b.type = 'депозитный';
    }
  }
  // raw — разобранное без запрещённого (для сверки нового вида страницы); у ИП без банков
  const raw = {
    // контакты (e-mail, телефон) — не в raw: снимок видят все участники фирмы; они идут отдельно (private.firm_gov_contacts, только req_edit)
    pairs: pairs.filter((p) => !/почт|e-?mail|телефон/.test(low(p.label))).map((p) => [p.sec, p.group, p.label, p.value]),
    // банковские счета — только отобранные открытые в c.banks (у ТОО), таблицу целиком в raw не кладём
    tables: tables.filter((t) => !/банк/.test(low(t.title))).map((t) => ({ title: t.title, head: t.head, rows: t.rows.slice(0, 60) })),
  };
  return { card: c, raw, pairs: pairs.length, tables: tables.length };
}
