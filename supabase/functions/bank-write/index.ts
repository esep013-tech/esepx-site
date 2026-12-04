// Робот «Выписки банка»: запись ОДНОГО банковского документа в 1С по строке выписки (POST через OData).
// verify_jwt выключен: доступ проверяется внутри — вошедший пользователь с правом записи (bank_can_write) либо служебный ключ сервера.
// Вызов: { company_id, account, post, row: { n, date, dir, sum, bin, name, knp, purpose }, plan: { doc, op, name }, fill?: { cp_key, contract_key, cf_key, acc_key, doc_key, doc_type, own_key, rate, cur2, korr_shop } }
// card — продажи Kaspi (эквайринг): ещё «Оплата от покупателя платёжной картой» на те же сумму, дату и время (по образцу последней такой)
// korr_shop — продавец из «<продавец>. Оплата с Kaspi QR»: после оплаты Kaspi Bank — «Корректировка долга» (перенос задолженности на продавца)
// own_key — второй свой счёт фирмы (перевод на другой счёт); rate — курс банка, cur2 — проданная валюта (покупка/продажа валюты через 1022, по ИТС).
// doc_key/doc_type — к какому документу оплата: счёт на оплату (→ «Счёт на оплату» в расшифровке) или реализация/поступление (→ «Документ расчётов»)
// fill — что пользователь выбрал в таблице: cp_key (или 'new' — создать контрагента), contract_key (или 'new' — создать договор вида «Прочее»), cf_key, acc_key (счёт учёта у «прочих» операций).
// Образца нет (такого документа в базе ещё не было) — документ собирается сам: шапка из любого банковского документа этого счёта,
// счета расчётов — по плану счетов (покупатели 1210/3510, поставщики 3310/1710), у «прочих» — счёт из строки; субконто — по видам субконто счёта.
// Новый контрагент: название и БИН из выписки, полное наименование из КГД (секрет KGD_TOKEN), в корень справочника, комментарий «Создано роботом…».
// Порядок (правило: сначала GET, потом один POST): счёт фирмы → нет ли уже такого документа → контрагент по БИН → образец
// (последний проведённый документ того же вида с этим контрагентом и видом операции) → POST → GET-проверка → по настройке Post.
// Чего нет в 1С (контрагента, образца) — не выдумываем: возвращаем причину, строку решает пользователь.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { featureOff, FEATURE_OFF_TEXT } from '../_shared/feature_off.ts';
import { withVolume, vypKey } from '../_shared/pay_volume.ts';

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-server-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const USER = Deno.env.get('ONEC_USER') || '', PASS = Deno.env.get('ONEC_PASSWORD') || '', KGD_TOKEN = Deno.env.get('KGD_TOKEN') || '';
const MADE = 'Создано роботом ESEP из выписки банка';
const SETS: Record<string, { set: string; dir: string; name: string }> = {
  ppi: { set: 'Document_ПлатежноеПоручениеВходящее', dir: 'in', name: 'Платёжное поручение входящее' }, ppo: { set: 'Document_ПлатежноеПоручениеИсходящее', dir: 'out', name: 'Платёжное поручение исходящее' },
  poi: { set: 'Document_ПлатежныйОрдерПоступлениеДенежныхСредств', dir: 'in', name: 'Платёжный ордер (поступление)' }, poo: { set: 'Document_ПлатежныйОрдерСписаниеДенежныхСредств', dir: 'out', name: 'Платёжный ордер (списание)' },
};
// поля, которые есть только у исходящих (проверено по базе ИП БС ЕСЕП 21.11.2026): у входящих их нет — 1С не примет документ с ними
const HAS: Record<string, string[]> = { ppi: [], poi: [], ppo: ['РННПлательщика', 'РННПолучателя', 'ТекстПлательщика', 'ТекстПолучателя', 'КодНазначенияПлатежа', 'ДатаВалютирования'], poo: ['РННПлательщика', 'РННПолучателя', 'ТекстПлательщика', 'ТекстПолучателя'] };
// наличные: взнос на счёт (приход по выписке) — РКО «взнос наличными в банк»; снятие со счёта (расход) — ПКО «получение наличных в банке»
const CASH: Record<string, { set: string; dir: string; name: string; op: string }> = {
  rko: { set: 'Document_РасходныйКассовыйОрдер', dir: 'in', name: 'Расходный кассовый ордер', op: 'ВзносНаличнымиВБанк' },
  pko: { set: 'Document_ПриходныйКассовыйОрдер', dir: 'out', name: 'Приходный кассовый ордер', op: 'ПолучениеНаличныхДенежныхСредствВБанке' },
};
const SIB: Record<string, string> = { ppi: 'poi', poi: 'ppi', ppo: 'poo', poo: 'ppo' };
// счета расчётов по виду операции (основной, авансы) — если в базе ещё не было такого документа
const CODES: Record<string, [string, string]> = { ОплатаПокупателя: ['1210', '3510'], ВозвратДенежныхСредствПокупателю: ['1210', '3510'], ОплатаПоставщику: ['3310', '1710'], ВозвратДенежныхСредствПоставщиком: ['3310', '1710'],
  ПриобретениеИностраннойВалюты: ['1022', ''], ПоступленияОтПродажиИностраннойВалюты: ['1022', ''] };
// покупка и продажа валюты (ИТС «Банк и касса»): курс банка вручную, счёт расчётов 1022, договор вида «Прочее»
const FX = ['ПриобретениеИностраннойВалюты', 'ПоступленияОтПродажиИностраннойВалюты'];
const LOANS = ['РасчетыПоКредитамИЗаймамСКонтрагентами', 'РасчетыПоКредитамИЗаймам'];
// виды субконто (предопределённые, одинаковые во всех базах Бухгалтерии для Казахстана 3.0): контрагенты, договоры
const SUB_CP = '25d9067b-0d96-4f0d-a5fd-12d29fba60b8', SUB_CT = '9cb2d824-2779-426d-9e06-76c73f8cff50';
// кредит: что гасим — основной долг или проценты (по назначению платежа); пишется первым словом комментария, по нему же подбирается образец
const loanKind = (t: string) => /основн\S*\s+долг/i.test(t) ? 'ОД' : /(процент|вознагражд|%)/i.test(t) ? '%' : '';
const LATER = ['ПеречислениеЗаработнойПлаты', 'ПеречислениеПенсионныхВзносов', 'ПеречислениеСоциальныхОтчислений', 'ПеречислениеНалога', 'ПеречислениеПоИсполнительнымЛистам', 'ВозвратЗаработнойПлаты', 'ВозвратПенсионныхВзносов', 'ВозвратСоциальныхОтчислений'];
function basic() { const b = new TextEncoder().encode(USER + ':' + PASS); let s = ''; b.forEach((x) => (s += String.fromCharCode(x))); return 'Basic ' + btoa(s); }
async function call(base: string, path: string, method = 'GET', body?: unknown) {
  const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), 50000);
  try {
    const r = await fetch(base.replace(/\/+$/, '') + '/odata/standard.odata/' + path, { method, headers: { Accept: 'application/json', Authorization: basic(), ...(body ? { 'Content-Type': 'application/json' } : {}) }, body: body ? JSON.stringify(body) : undefined, signal: ctl.signal });
    const txt = await r.text(); let js: any = null; try { js = JSON.parse(txt); } catch { /* не JSON */ }
    const err = js && js['odata.error'] ? String(js['odata.error'].message?.value || '') : '';
    return { status: r.status, js, err: err || (r.ok ? '' : txt.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').slice(0, 300)) };
  } finally { clearTimeout(t); }
}
const q = (s: string) => encodeURIComponent(s);
// ---------- новый контрагент (решение Жанны 30.11.2026): краткое наименование «Название ФОРМА» («Мечта Маркет ТОО», «Усманов Абдуали ИП»),
// полное — из КГД, КБе — из выписки или по виду лица (ТОО/АО 17, ИП и физлица 19, банки 14, гос. предприятия 16, общественные 18),
// страна — Казахстан, дата свидетельства НДС — из КГД (search-payer-data). Общий кусок для bank-write и inv-1c — держать одинаковым.
const CP_FORMS: [RegExp, string][] = [
  [/товарищество\s+с\s+ограниченной\s+ответственностью|(?:^|[^а-яёa-z])(?:тоо|too|llp)(?![а-яёa-z])/i, 'ТОО'],
  [/акционерное\s+общество|(?:^|[^а-яёa-z])(?:ао|jsc)(?![а-яёa-z])/i, 'АО'],
  [/индивидуальный\s+предприниматель|(?:^|[^а-яёa-z])ип(?![а-яёa-z])/i, 'ИП'],
  [/производственный\s+кооператив|(?:^|[^а-яёa-z])пк(?![а-яёa-z])/i, 'ПК'],
  [/крестьянское\s+(?:\(фермерское\)\s+)?хозяйство|фермерское\s+хозяйство|(?:^|[^а-яёa-z])(?:кх|фх)(?![а-яёa-z])/i, 'КХ'],
  [/республиканское\s+государственное\s+предприятие|(?:^|[^а-яёa-z])ргп(?![а-яёa-z])/i, 'РГП'],
  [/коммунальное\s+государственное\s+(?:казенное\s+)?предприятие|(?:^|[^а-яёa-z])(?:кгп|гкп|кгкп)(?![а-яёa-z])/i, 'КГП'],
  [/государственное\s+учреждение|(?:^|[^а-яёa-z])(?:ргу|кгу|гу)(?![а-яёa-z])/i, 'ГУ'],
  [/общественное\s+объединение|(?:^|[^а-яёa-z])оо(?![а-яёa-z])/i, 'ОО'],
  [/общественный\s+фонд|(?:^|[^а-яёa-z])оф(?![а-яёa-z])/i, 'ОФ'],
  [/частное\s+учреждение|(?:^|[^а-яёa-z])чу(?![а-яёa-z])/i, 'ЧУ'],
];
const cpForm = (...t: string[]) => { for (const s of t) for (const [re, f] of CP_FORMS) if (s && re.test(s)) return f; return ''; };
const cpBase = (raw: string, full: string) => {
  const qt = (s: string) => ((String(s || '').match(/[«"“„']\s*([^«»"“”„']{2,})\s*[»"”“']/) || [])[1] || '').trim();
  let b = qt(full) || qt(raw);
  if (!b) { b = String(raw || full || ''); for (const [re] of CP_FORMS) b = b.replace(new RegExp(re.source, 'gi'), ' '); b = b.replace(/[«»"“”„']/g, ' '); }
  return b.replace(/\s+/g, ' ').trim();
};
const cpKbe = (bin: string, form: string, name: string, kbe: string) => /^\d{2}$/.test(String(kbe || '')) ? String(kbe)
  : (Number(bin[4]) < 4 || form === 'ИП' || form === 'КХ') ? '19' : /(^|\s)(банк|bank)/i.test(name) ? '14' : ['РГП', 'КГП'].includes(form) ? '16' : ['ОО', 'ОФ', 'ЧУ'].includes(form) ? '18' : form === 'ГУ' ? '' : '17';
async function cpNew(base: string, bin: string, rawName: string, kbe: string, comment: string, ex: { addr?: string; phone?: string } = {}) {
  const KT = Deno.env.get('KGD_TOKEN') || '', ul = Number(bin[4]) >= 4;
  let full = '', nds = '';
  const kgd = async (path: string) => { if (!KT) return null; try { const ctl = new AbortController(), tt = setTimeout(() => ctl.abort(), 15000);
    const r = await fetch('https://kgd.gov.kz/services/isnaportalsync/public/' + path, { headers: { 'X-Portal-Token': KT, Accept: 'application/json' }, signal: ctl.signal }); clearTimeout(tt);
    const t = await r.text(); return t ? JSON.parse(t) : null; } catch { return null; } };
  const tp = (await kgd('taxpayer-data?taxpayerCode=' + bin + '&taxpayerType=' + (ul ? 'UL' : 'IP')))?.taxpayerPortalSearchResponses?.[0];
  if (tp && tp.messageResult === 'SUCCESS') full = String(tp.name || (tp.fullName && typeof tp.fullName === 'object' ? [tp.fullName.lastName, tp.fullName.firstName, tp.fullName.middleName].filter(Boolean).join(' ') : tp.fullName) || '').trim();
  const np = await kgd('search-payer-data?taxpayerCode=' + bin), nr = np && (np.ndsRegistrationDate || np[0]?.ndsRegistrationDate), nd = np && (np.ndsDeregistrationDate || np[0]?.ndsDeregistrationDate);
  if (nr && !nd) nds = String(nr).slice(0, 10);
  // налоговый режим (КГД snr-search, сведения с 01.01.2026) — в карточке контрагента 1С для него поля нет, пишем в комментарий
  const sr = await kgd('snr-search/search?uin=' + bin), cur = sr && sr.status === 'SUCCESS' && Array.isArray(sr.stmList) ? sr.stmList.filter((x: any) => !x.endDate).sort((a: any, b: any) => String(b.beginDate).localeCompare(String(a.beginDate)))[0] : null;
  const regime = cur ? String(cur.typeNameRu || '').trim() + (cur.beginDate ? ' с ' + String(cur.beginDate).slice(0, 10).split('-').reverse().join('.') : '') : '';
  const form = cpForm(rawName, full) || (!ul && full ? 'ИП' : ''), b = cpBase(rawName, full) || String(rawName || '').trim() || bin;
  const short = (b + (form ? ' ' + form : '')).slice(0, 100);
  const fullName = (full ? (ul || /^ип\b|индивидуальн/i.test(full) ? full : 'ИП ' + full) : String(rawName || '').trim() || short).slice(0, 300);
  const ip = !ul && (form === 'ИП' || /(^|\s)(ип|индивидуальн)/i.test(String(rawName) + ' ' + full));
  // ИП — физическое лицо с галочкой «Является ИП» (решение Жанны 30.11.2026)
  const info = [nds ? 'плательщик НДС с ' + nds.split('-').reverse().join('.') : (np ? 'не плательщик НДС' : ''), regime ? 'режим: ' + regime : ''].filter(Boolean).join('; ');
  const nc: any = { Description: short, 'НаименованиеПолное': fullName, 'ИдентификационныйКодЛичности': bin, 'ЮрФизЛицо': ul ? 'ЮрЛицо' : 'ФизЛицо', 'Комментарий': (comment + (info ? '. По данным КГД: ' + info : '')).slice(0, 1000) };
  const k = cpKbe(bin, form, rawName + ' ' + full, kbe); if (k) nc['КБЕ'] = k;
  if (ip) nc['ИндивидуальныйПредпринимательАдвокатЧастныйНотариус'] = true;
  if (nds) nc['ДатаСвидетельстваПоНДС'] = nds + 'T00:00:00';
  const cn = await call(base, 'Catalog_КлассификаторСтранМира?$format=json&$select=Ref_Key&$filter=' + q("Code eq '398'"));
  const ck = cn.status === 200 ? String(((cn.js.value || [])[0] || {}).Ref_Key || '') : ''; if (ck) nc['СтранаРезидентства_Key'] = ck;
  const w = await call(base, 'Catalog_Контрагенты?$format=json', 'POST', nc);
  if ((w.status !== 201 && w.status !== 200) || !w.js?.Ref_Key) return { ok: false, error: w.err || 'ошибка ' + w.status };
  await call(base, "Catalog_Контрагенты(guid'" + w.js.Ref_Key + "')?$format=json", 'PATCH', { 'ГоловнойКонтрагент_Key': w.js.Ref_Key });
  // юридический адрес и телефон из документа — в регистр «Контактная информация» (как у контрагентов, заведённых вручную)
  const ci: string[] = [];
  const addr = String(ex.addr || '').replace(/\s+/g, ' ').trim(), phone = String(ex.phone || '').replace(/\s+/g, ' ').trim();
  if (addr || phone) {
    const vk = await call(base, 'Catalog_ВидыКонтактнойИнформации?$format=json&$select=Ref_Key,PredefinedDataName');
    const V = (n: string) => String(((vk.status === 200 ? vk.js.value || [] : []).find((x: any) => x.PredefinedDataName === n) || {}).Ref_Key || '');
    const put = async (tp: string, vid: string, val: string) => { if (!vid || !val) return; const e: any = { 'Объект': w.js.Ref_Key, 'Объект_Type': 'StandardODATA.Catalog_Контрагенты', 'Тип': tp, 'Вид': vid, 'Вид_Type': 'StandardODATA.Catalog_ВидыКонтактнойИнформации', 'Представление': val.slice(0, 500), 'ЗначениеПоУмолчанию': true };
      const r = await call(base, 'InformationRegister_КонтактнаяИнформация?$format=json', 'POST', e); if (r.status === 201 || r.status === 200) ci.push(tp === 'Адрес' ? 'адрес' : 'телефон'); };
    await put('Адрес', V('ЮрАдресКонтрагента'), addr); await put('Телефон', V('ТелефонКонтрагента'), phone);
  }
  return { ok: true, key: String(w.js.Ref_Key), name: short, kgd: !!full, ci };
}

// объём по предоплате (ответ Жанны 21): строка выписки = 1; остаток оплаченной ступени месяца проверяется до записи в 1С (_shared/pay_volume.ts)
// решение Жанны 23: строка считается при сверке выписки (bank-1c count); здесь — тот же ключ строки, так что посчитанная при сверке
// (или в любой прошлый месяц) строка записывается бесплатно; не посчитанная при сверке — считается здесь один раз
Deno.serve(withVolume('vyp', async (p) => p.action === 'fix_money' ? null : { company: String(p.company_id || ''), qty: 1, key: await vypKey(p.account, p.row || {}) },
  async (u, c) => !!(await u.rpc('bank_can_write', { p_company: c })).data, (r) => !!r?.ok, async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const url = Deno.env.get('SUPABASE_URL')!, sbSrv = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    const sbUser = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const p = await req.json().catch(() => ({} as any)), id = String(p.company_id || ''), row = p.row || {}, plan = p.plan || {}, fill = p.fill || {};
    const guid = (x: unknown) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(x || '')) ? String(x) : '';
    if (!/^[0-9a-f-]{36}$/i.test(id)) return j({ ok: false, error: 'Не указана фирма' }, 400);
    // действия: без action — запись строки выписки (считается в объёме), fix_money — исправление суммы; другое — отказ (объём не обойти)
    if (p.action != null && p.action !== 'fix_money') return j({ ok: false, error: 'Неизвестное действие' }, 400);
    const skey = req.headers.get('x-server-key') || ''; let who = 'сервер';
    if (skey) { const { data: ok } = await sbSrv.rpc('server_robot_key_ok', { p_key: skey }); if (!ok) return j({ ok: false, error: 'Нет доступа' }, 401); }
    else {
      if (await featureOff(sbSrv, 'bank_upload')) return j({ ok: false, code: 'feature_off', error: FEATURE_OFF_TEXT });   // без служебного ключа — «Управление → Роботы и функции»
      const { data: u } = await sbUser.auth.getUser(); if (!u || !u.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
      const { data: can } = await sbUser.rpc('bank_can_write', { p_company: id }); if (!can) return j({ ok: false, error: 'Записывать в 1С могут владелец, главный бухгалтер и оператор 1С' }, 403);
      who = u.user.email || 'пользователь';
    }
    const { data: f } = await sbSrv.from('companies').select('id,name,full_name,bin,onec_url').eq('id', id).maybeSingle();
    if (!f || !f.onec_url) return j({ ok: false, error: 'У фирмы не указан адрес 1С' });
    if (!USER)   // пароль может быть пустым (тестовая 1С)
    return j({ ok: false, error: 'Логин и пароль 1С не заданы в секретах кабинета' });
    // счёт денег в документе — по правилу, а не из прошлого документа (решение Жанны 30.11.2026):
    // «депозит» в назначении платежа — 1050, валютный счёт фирмы — 1040, иначе 1030
    const chC: Record<string, string> = {};
    const chK = async (b0: string, code: string) => { if (code in chC) return chC[code]; const c = await call(b0, 'ChartOfAccounts_Типовой?$format=json&$select=Ref_Key&$filter=' + q("Code eq '" + code + "'")); return (chC[code] = c.status === 200 ? String(((c.js.value || [])[0] || {}).Ref_Key || '') : ''); };
    const moneyAcc = async (b0: string, bankAcc: any, purpose: string) => {
      if (/депозит/i.test(String(purpose || ''))) { const d = await chK(b0, '1050'); if (d) return d; }
      const cur = guid(bankAcc && bankAcc['ВалютаДенежныхСредств_Key']);
      if (cur) { const c = await call(b0, "Catalog_Валюты(guid'" + cur + "')?$format=json&$select=Code"); const code = c.status === 200 ? String(c.js.Code || '').trim() : '';
        if (code && code !== '398') { const v = await chK(b0, '1040'); if (v) return v; } }
      return await chK(b0, '1030');
    };
    // исправить счёт денег в уже записанных документах (по просьбе пользователя): ставим по правилу и перепроводим проведённые
    if (p.action === 'fix_money') {
      const b0 = f.onec_url as string, out: any[] = [];
      for (const d0 of (Array.isArray(p.docs) ? p.docs : []).slice(0, 20)) {
        const set = (SETS[String(d0 && d0.doc)] || {}).set, k = guid(d0 && d0.key);
        if (!set || !k) { out.push({ key: d0 && d0.key, ok: false, error: 'не указан документ' }); continue; }
        const g = await call(b0, set + "(guid'" + k + "')?$format=json&$select=Number,Posted,DeletionMark,СчетБанк_Key,СчетОрганизации_Key,НазначениеПлатежа");
        if (g.status !== 200 || !g.js) { out.push({ key: k, ok: false, error: g.err || 'ошибка ' + g.status }); continue; }
        const nmb = String(g.js.Number || '').replace(/^0+/, '');
        const ba = await call(b0, "Catalog_БанковскиеСчета(guid'" + g.js['СчетОрганизации_Key'] + "')?$format=json&$select=Ref_Key,ВалютаДенежныхСредств_Key");
        const want = await moneyAcc(b0, ba.status === 200 ? ba.js : {}, g.js['НазначениеПлатежа']);
        if (!want || want === g.js['СчетБанк_Key']) { out.push({ number: nmb, ok: true, changed: false }); continue; }
        const w = await call(b0, set + "(guid'" + k + "')?$format=json", 'PATCH', { 'СчетБанк_Key': want });
        if (w.status !== 200 && w.status !== 204) { out.push({ number: nmb, ok: false, error: w.err || 'ошибка ' + w.status }); continue; }
        let pe = '';
        if (g.js.Posted && !g.js.DeletionMark) { const ps = await call(b0, set + "(guid'" + k + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) pe = ps.err || 'ошибка ' + ps.status; }
        out.push({ number: nmb, ok: !pe, changed: true, error: pe });
      }
      return j({ ok: true, docs: out, by: who });
    }
    const base = f.onec_url as string, S = SETS[String(plan.doc || '')], sum = Math.round(Number(row.sum) * 100) / 100, date = String(row.date || ''), account = String(p.account || '').toUpperCase();
    const C = CASH[String(plan.doc || '')];
    const XFER = String(plan.op || '') === 'ПереводНаДругойСчет';
    if (XFER ? plan.doc !== 'ppo' : C ? C.dir !== row.dir : (!S || S.dir !== row.dir)) return j({ ok: false, code: 'bad', error: 'Правило не подходит к строке: документ и направление платежа не совпадают' });
    if (!/^\d{4}-\d{2}-\d{2}$/.test(date) || !(sum > 0) || !/^[A-Z0-9]{10,34}$/.test(account)) return j({ ok: false, code: 'bad', error: 'В строке нет даты, суммы или счёта' });
    const op = String(plan.op || '').replace(/[^A-Za-zА-Яа-яЁё]/g, ''), bin = String(row.bin || '').replace(/\D/g, ''), n = String(row.n || '').trim().slice(0, 30);
    if (LATER.includes(op)) return j({ ok: false, code: 'later', error: 'Этот вид операции (зарплата, отчисления, налоги, исполнительные листы, их возвраты) робот пока не записывает — оформите в 1С' });
    const rate = Number(fill.rate) || 0;
    // время операции из выписки (чч:мм[:сс]) — у документа оплаты и у оплаты картой; нет времени — 12:00:00, как раньше
    const tmOp = (() => { const m = String(row.time || '').match(/^(\d{1,2}):(\d{2})(?::(\d{2}))?$/); return m && Number(m[1]) < 24 ? m[1].padStart(2, '0') + ':' + m[2] + ':' + (m[3] || '00') : '12:00:00'; })();
    if (FX.includes(op) && !(rate > 0)) return j({ ok: false, code: 'bad', error: 'Укажите курс банка' });

    // 1) счёт фирмы
    const a = await call(base, "Catalog_БанковскиеСчета?$format=json&$select=Ref_Key,Owner,Owner_Type,DeletionMark,ВалютаДенежныхСредств_Key&$filter=" + q("НомерСчета eq '" + account + "'"));
    if (a.status !== 200) return j({ ok: false, error: '1С: ' + (a.err || 'ошибка ' + a.status) });
    const acc = (a.js.value || []).find((x: any) => /Организации/.test(x.Owner_Type || '') && !x.DeletionMark);
    if (!acc) return j({ ok: false, code: 'no_acc', error: 'В 1С нет банковского счёта ' + account });
    // ---- вознаграждение по депозиту за месяц (правило Жанны 02.12.2026, образец — ROOF Market, январь–апрель 2026) ----
    // 1) ПП входящее по счёту депозита «Прочее поступление» на сумму, что пришла на депозит (Кт 1151, Kaspi Bank, договор депозита);
    // 2) Корректировка долга «Списание задолженности», Кт 6110: строка 1151 — поступило, строка 3110 — удержанный КПН.
    // Оба — последним днём месяца 23:59:59. Правило одно для всех фирм: есть прошлые такие документы — берём из них настройки фирмы; нет — собираем по правилу
    // (контрагент Kaspi Bank по БИН, договор депозита по номеру из выписки — нет, заводим; счета 1151/3110/6110, доход «…вознагражд…»).
    if (fill.dep_int) {
      const tax = Math.round(Number(fill.tax || 0) * 100) / 100, PS = SETS.ppi.set, KS = 'Document_КорректировкаДолга', ZR = '00000000-0000-0000-0000-000000000000';
      const dt = date + 'T23:59:59', day = "Date ge datetime'" + date + "T00:00:00' and Date le datetime'" + date + "T23:59:59'";
      const robot = async () => { const u = await call(base, 'Catalog_Пользователи?$format=json&$select=Ref_Key,Description,DeletionMark&$filter=' + q("substringof('Робот', Description) eq true and DeletionMark eq false"));
        return u.status === 200 ? ((u.js.value || []).find((x: any) => /^робот/i.test(String(x.Description || '').trim())) || (u.js.value || [])[0] || null) : null; };
      // образец ПП: последний проведённый «вознаграждение по депозиту» по этому счёту, иначе по любому счёту фирмы
      const tq = (extra: string) => PS + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and ВидОперации eq 'ПрочееПоступлениеБезналичныхДенежныхСредств' and substringof('вознагражд', Комментарий) eq true" + extra);
      let t0 = await call(base, tq(" and СчетОрганизации_Key eq guid'" + acc.Ref_Key + "'"));
      if (t0.status === 200 && !(t0.js.value || []).length) t0 = await call(base, tq(''));
      if (t0.status !== 200) return j({ ok: false, error: '1С: ' + (t0.err || 'ошибка ' + t0.status) });
      // образец — только чтобы взять настройки фирмы (статья ДДС и т. п.); правило одно для всех фирм: образца нет — документы собираются сами
      let tp = (t0.js.value || [])[0];
      const nuOf = async (k: string) => { const c = await call(base, "ChartOfAccounts_Типовой(guid'" + k + "')?$format=json&$select=СчетНУ_Key"); return c.status === 200 ? guid(c.js['СчетНУ_Key']) || ZR : ZR; };
      // Kaspi Bank — контрагент по БИН 971240001315 (нет — заводим), договор депозита — по номеру из выписки или со словом «депозит» (нет — заводим «Прочее»)
      const KASPI = '971240001315';
      let kaspi = '';
      { const c = await call(base, 'Catalog_Контрагенты?$format=json&$select=Ref_Key,DeletionMark&$filter=' + q("ИдентификационныйКодЛичности eq '" + KASPI + "' and DeletionMark eq false")); kaspi = c.status === 200 ? String(((c.js.value || [])[0] || {}).Ref_Key || '') : ''; }
      const depMade: string[] = [];
      if (!kaspi && !tp) { const nc = await cpNew(base, KASPI, 'АО «Kaspi Bank»', '14', MADE + ': банк по депозиту'); if (!nc.ok) return j({ ok: false, code: 'cp_write', error: '1С не создала контрагента Kaspi Bank: ' + nc.error }); kaspi = nc.key; depMade.push('контрагент АО «Kaspi Bank» заведён'); }
      if (!tp) {
        const ctn = String(fill.contract || '').trim(), cto = String(fill.opened || '').trim();
        const cl = await call(base, 'Catalog_ДоговорыКонтрагентов?$format=json&$select=Ref_Key,Description,НомерДоговора,DeletionMark&$filter=' + q("Owner_Key eq guid'" + kaspi + "' and DeletionMark eq false"));
        const list = cl.status === 200 ? cl.js.value || [] : [];
        let ct = list.find((x: any) => ctn && (String(x.Description || '').includes(ctn) || String(x['НомерДоговора'] || '').trim() === ctn)) || list.find((x: any) => /депозит/i.test(String(x.Description || '')));
        let ctKey = ct ? ct.Ref_Key : '';
        if (!ctKey) {
          const nd: any = { Owner_Key: kaspi, Description: ('Депозит ' + (ctn || '') + (cto ? ' от ' + cto.split('-').reverse().join('.') : '')).trim(), 'ВидДоговора': 'Прочее', 'Комментарий': MADE + ': договор депозита из выписки', 'Организация_Key': acc.Owner, 'ВалютаВзаиморасчетов_Key': acc['ВалютаДенежныхСредств_Key'] };
          if (ctn) nd['НомерДоговора'] = ctn.slice(0, 50); if (cto) nd['ДатаДоговора'] = cto + 'T00:00:00';
          const w1 = await call(base, 'Catalog_ДоговорыКонтрагентов?$format=json', 'POST', nd);
          if ((w1.status !== 201 && w1.status !== 200) || !w1.js?.Ref_Key) return j({ ok: false, code: 'contract_write', error: '1С не создала договор депозита: ' + (w1.err || 'ошибка ' + w1.status) });
          ctKey = w1.js.Ref_Key; depMade.push('договор «' + nd.Description + '» заведён');
        }
        const a1151 = await chK(base, '1151'); if (!a1151) return j({ ok: false, code: 'no_acc', error: 'В плане счетов 1С нет счёта 1151' });
        const n1151 = await nuOf(a1151);
        // шапка — из любого входящего поручения этого счёта (вид учёта НУ, КПН), статья ДДС — из любого «прочего поступления»
        const h0 = await call(base, PS + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and Организация_Key eq guid'" + acc.Owner + "'"));
        const h = h0.status === 200 ? (h0.js.value || [])[0] || {} : {};
        const cf0 = await call(base, PS + '?$format=json&$top=1&$select=СтатьяДвиженияДенежныхСредств_Key&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and ВидОперации eq 'ПрочееПоступлениеБезналичныхДенежныхСредств'"));
        const cf = cf0.status === 200 ? guid((((cf0.js.value || [])[0]) || {})['СтатьяДвиженияДенежныхСредств_Key']) || ZR : ZR;
        tp = { 'ВидОперации': 'ПрочееПоступлениеБезналичныхДенежныхСредств', 'Организация_Key': acc.Owner, 'ВалютаДокумента_Key': acc['ВалютаДенежныхСредств_Key'], 'ВидУчетаНУ_Key': h['ВидУчетаНУ_Key'] || ZR, 'УчитыватьКПН': h['УчитыватьКПН'] !== false,
          'Контрагент_Key': kaspi, 'СубконтоКтБУ1': kaspi, 'СубконтоКтБУ1_Type': 'StandardODATA.Catalog_Контрагенты', 'СубконтоКтБУ2': ctKey, 'СубконтоКтБУ2_Type': 'StandardODATA.Catalog_ДоговорыКонтрагентов', 'СубконтоКтБУ3': '', 'СубконтоКтБУ3_Type': 'StandardODATA.Undefined',
          'СубконтоКтНУ1': kaspi, 'СубконтоКтНУ1_Type': 'StandardODATA.Catalog_Контрагенты', 'СубконтоКтНУ2': ctKey, 'СубконтоКтНУ2_Type': 'StandardODATA.Catalog_ДоговорыКонтрагентов', 'СубконтоКтНУ3': '', 'СубконтоКтНУ3_Type': 'StandardODATA.Undefined',
          'СчетУчетаРасчетовСКонтрагентомБУ_Key': a1151, 'СчетУчетаРасчетовСКонтрагентомНУ_Key': n1151, 'СтатьяДвиженияДенежныхСредств_Key': cf, 'СчетБанк_Key': await moneyAcc(base, acc, 'депозит') || ZR, 'НазначениеПлатежа': '',
          'РасшифровкаПлатежа': [{ 'ДоговорКонтрагента_Key': ZR, 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined', 'КурсВзаиморасчетов': 1, 'КратностьВзаиморасчетов': '1', 'СуммаВзаиморасчетов': 0, 'СуммаНДС': 0, 'СтатьяДвиженияДенежныхСредств_Key': ZR,
            'СчетУчетаРасчетовСКонтрагентомБУ_Key': ZR, 'СчетУчетаРасчетовПоАвансам_Key': ZR, 'СчетУчетаРасчетовСКонтрагентомНУ_Key': ZR, 'СчетНаОплату_Key': ZR }], _built: true };
      }
      const made: string[] = []; let ppKey = '', ppNo = '', postErr = '';
      // уже есть такое поступление (тот же счёт, день, сумма) — второй раз не создаём
      // любое поступление по депозиту этим днём: та же сумма — уже есть; другая — в 1С за месяц уже что-то записано, расходится с выпиской — не дублируем, говорим
      const money0 = (v: number) => Number(v || 0).toLocaleString('ru-RU', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
      const dd = await call(base, PS + '?$format=json&$select=Ref_Key,Number,СуммаДокумента&$filter=' + q(day + " and DeletionMark eq false and СчетОрганизации_Key eq guid'" + acc.Ref_Key + "'"));
      if (dd.status !== 200) return j({ ok: false, error: '1С: ' + (dd.err || 'ошибка ' + dd.status) });
      const same = (dd.js.value || []).find((x: any) => Math.abs(Number(x['СуммаДокумента'] || 0) - sum) < 0.005), other = (dd.js.value || [])[0];
      if (same) { ppKey = same.Ref_Key; ppNo = String(same.Number).replace(/^0+/, ''); made.push('ПП входящее №' + ppNo + ' уже было — не дублирую'); }
      else if (other) return j({ ok: false, code: 'bad', error: 'В 1С за ' + date.split('-').reverse().join('.') + ' по депозиту уже есть ПП входящее №' + String(other.Number).replace(/^0+/, '') + ' на ' + money0(other['СуммаДокумента']) + ', а по выписке вознаграждение ' + money0(sum) + '. Второй документ не создаю — исправьте сумму в 1С (и корректировку долга: 1151 — ' + money0(sum) + ', 3110 — ' + money0(tax) + ')' });
      const rb = await robot();
      if (!ppKey) {
        const cd: any = {};
        for (const [k, v] of Object.entries(tp)) { if (k.includes('@') || ['Ref_Key', 'DataVersion', 'Number', 'Posted', 'DeletionMark', '_built'].includes(k)) continue; cd[k] = v; }
        Object.assign(cd, { Date: dt, 'СуммаДокумента': sum, 'СчетОрганизации_Key': acc.Ref_Key, 'ДатаВыписки': dt, 'ДатаВходящегоДокумента': date + 'T00:00:00', 'НомерВходящегоДокумента': '', 'Оплачено': true, 'РучнаяКорректировка': false,
          'Комментарий': 'вознаграждение по депозиту · ' + MADE });
        const l0: any = { ...(((tp['РасшифровкаПлатежа'] || [])[0]) || {}) }; delete l0.Ref_Key; Object.keys(l0).forEach((k) => { if (k.includes('@')) delete l0[k]; });
        Object.assign(l0, { LineNumber: '1', 'СуммаПлатежа': sum, 'СуммаВзаиморасчетов': 'СуммаВзаиморасчетов' in l0 ? l0['СуммаВзаиморасчетов'] && sum : sum });
        cd['РасшифровкаПлатежа'] = [l0];
        for (const k of ['ВозвратПенсионныхВзносов', 'ВозвратСоциальныхОтчислений', 'ВозвратЗаработнойПлаты', 'ВозвратЕдиногоПлатежа', 'ВозвратПрочихВыплат']) if (k in tp) cd[k] = [];
        if (rb) { cd['Автор_Key'] = rb.Ref_Key; cd['Ответственный_Key'] = rb.Ref_Key; }
        const w = await call(base, PS + '?$format=json', 'POST', cd);
        if (w.status !== 201 && w.status !== 200) return j({ ok: false, code: 'write', error: '1С не приняла ПП входящее: ' + (w.err || 'ошибка ' + w.status) });
        ppKey = w.js && w.js.Ref_Key; if (!ppKey) return j({ ok: false, code: 'write', error: '1С не вернула ссылку на ПП входящее' });
        if (p.post) { const ps = await call(base, PS + "(guid'" + ppKey + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) postErr = 'ПП: ' + (ps.err || 'ошибка ' + ps.status); }
        const g = await call(base, PS + "(guid'" + ppKey + "')?$format=json&$select=Number"); ppNo = String((g.js || {}).Number || '').replace(/^0+/, '');
        made.push(...depMade, 'ПП входящее №' + ppNo + ' — ' + sum.toLocaleString('ru-RU', { minimumFractionDigits: 2 }) + (tp._built ? ' (собрано по правилу — первый такой документ в базе, проверьте)' : ''));
      }
      // корректировка долга: образец — последняя проведённая «Списание задолженности» по этому контрагенту (банку) с двумя строками
      const cpK = guid(tp['Контрагент_Key']) || ZR, accPay = guid(tp['СчетУчетаРасчетовСКонтрагентомБУ_Key']) || '';
      const kq = await call(base, KS + '?$format=json&$top=10&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and ВидОперации eq 'СписаниеЗадолженности' and КонтрагентДебитор_Key eq guid'" + cpK + "'"));
      if (kq.status !== 200) return j({ ok: true, key: ppKey, ot: 'ПлатежноеПоручениеВходящее', type: 'ПП входящее (вознаграждение по депозиту)', number: ppNo, posted: !postErr, sum, made, korr_error: '1С: ' + (kq.err || 'ошибка ' + kq.status), post_error: postErr || undefined });
      const kt = (kq.js.value || []).find((x: any) => (x['СуммыДолга'] || []).length >= 2 && (x['СуммыДолга'] || []).some((l: any) => l['СчетУчетаРасчетов_Key'] === accPay));
      let korr = '';
      // образца корректировки нет — собираем по правилу: дебитор банк, Кт 6110 «Доходы по вознаграждениям» (доход «…вознагражд…»), строки «Кредиторская» 1151 и 3110 по договору депозита
      let ktB: any = kt;
      if (!ktB) {
        const ctKey = guid(tp['СубконтоКтБУ2']) || ZR, a6110 = await chK(base, '6110'), a3110 = await chK(base, '3110');
        if (!a6110 || !a3110) return j({ ok: true, key: ppKey, ot: 'ПлатежноеПоручениеВходящее', type: 'ПП входящее (вознаграждение по депозиту)', number: ppNo, posted: !postErr, sum, made, korr_error: 'в плане счетов 1С нет счёта 6110 или 3110', post_error: postErr || undefined });
        const n6110 = await nuOf(a6110);
        const dl = await call(base, 'Catalog_Доходы?$format=json&$select=Ref_Key,Description,DeletionMark&$filter=' + q("substringof('вознагражд', Description) eq true and DeletionMark eq false"));
        const inc = dl.status === 200 ? String(((dl.js.value || [])[0] || {}).Ref_Key || '') : '';
        const h1 = await call(base, KS + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and Организация_Key eq guid'" + acc.Owner + "'"));
        const hh = h1.status === 200 ? (h1.js.value || [])[0] || {} : {};
        const ln = (acct: string) => ({ 'ДоговорКонтрагента_Key': ctKey, 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined', 'Сумма': 0, 'СуммаВзаиморасчетов': 0, 'КурсВзаиморасчетов': 1, 'КратностьВзаиморасчетов': '1', 'СчетУчетаРасчетов_Key': acct, 'ВидЗадолженности': 'Кредиторская', 'СуммаНУ': 0 });
        const sub = inc ? { v: inc, t: 'StandardODATA.Catalog_Доходы' } : { v: '', t: 'StandardODATA.Undefined' };
        ktB = { 'ВидОперации': 'СписаниеЗадолженности', 'Организация_Key': acc.Owner, 'ВалютаДокумента_Key': acc['ВалютаДенежныхСредств_Key'], 'КурсДокумента': 1, 'КратностьДокумента': '1', 'ВидУчетаНУ_Key': hh['ВидУчетаНУ_Key'] || tp['ВидУчетаНУ_Key'] || ZR,
          'ПодразделениеОрганизации_Key': hh['ПодразделениеОрганизации_Key'] || ZR, 'КонтрагентДебитор_Key': cpK, 'КонтрагентКредитор_Key': ZR, 'ДоговорКонтрагента_Key': ZR, 'УчитыватьКПН': true, 'ИспользоватьВспомогательныйСчет': false,
          'СчетДт_Key': a6110, 'СчетКт_Key': a6110, 'СчетДтНУ_Key': n6110, 'СчетКтНУ_Key': n6110, 'СубконтоДт1': sub.v, 'СубконтоДт1_Type': sub.t, 'СубконтоКт1': sub.v, 'СубконтоКт1_Type': sub.t,
          'СуммыДолга': [ln(accPay || (await chK(base, '1151'))), ln(a3110)] };
        made.push(inc ? '' : 'в справочнике «Доходы» нет дохода по вознаграждению — субконто 6110 не заполнено, укажите вручную');
      }
      const kt2 = ktB;
      const kd0 = await call(base, KS + '?$format=json&$select=Ref_Key,Number&$filter=' + q(day + " and DeletionMark eq false and ВидОперации eq 'СписаниеЗадолженности' and КонтрагентДебитор_Key eq guid'" + cpK + "'"));
      if (kd0.status === 200 && (kd0.js.value || []).length) { korr = String(kd0.js.value[0].Number).replace(/^0+/, ''); made.push('корректировка долга №' + korr + ' уже была — не дублирую, проверьте суммы: 1151 — ' + money0(sum) + ', 3110 — ' + money0(tax)); }
      else {
        const kd: any = {};
        for (const [k, v] of Object.entries(kt2)) { if (k.includes('@') || ['Ref_Key', 'DataVersion', 'Number', 'Posted', 'DeletionMark'].includes(k)) continue; kd[k] = v; }
        const lines = (kt2['СуммыДолга'] || []).map((l: any) => { const x: any = { ...l }; delete x.Ref_Key; Object.keys(x).forEach((k) => { if (k.includes('@')) delete x[k]; }); return x; });
        const lp = lines.find((l: any) => l['СчетУчетаРасчетов_Key'] === accPay) || lines[0], lt = lines.find((l: any) => l !== lp);
        const setS = (l: any, v: number) => { l['Сумма'] = v; l['СуммаВзаиморасчетов'] = v; if ('СуммаНУ' in l) l['СуммаНУ'] = v; };
        setS(lp, sum); setS(lt, tax); lp.LineNumber = '1'; lt.LineNumber = '2';
        Object.assign(kd, { Date: dt, 'СуммыДолга': tax > 0 ? [lp, lt] : [lp], 'РучнаяКорректировка': false, 'Комментарий': 'вознаграждение по депозиту · ' + MADE });
        if (rb) { kd['Автор_Key'] = rb.Ref_Key; kd['Ответственный_Key'] = rb.Ref_Key; }
        const w = await call(base, KS + '?$format=json', 'POST', kd);
        if (w.status !== 201 && w.status !== 200) return j({ ok: true, key: ppKey, ot: 'ПлатежноеПоручениеВходящее', type: 'ПП входящее (вознаграждение по депозиту)', number: ppNo, posted: !postErr, sum, made, korr_error: '1С не приняла корректировку долга: ' + (w.err || 'ошибка ' + w.status), post_error: postErr || undefined });
        const kk = w.js && w.js.Ref_Key;
        if (kk && p.post) { const ps = await call(base, KS + "(guid'" + kk + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) postErr = (postErr ? postErr + '; ' : '') + 'корректировка: ' + (ps.err || 'ошибка ' + ps.status); }
        const g = kk ? await call(base, KS + "(guid'" + kk + "')?$format=json&$select=Number") : null; korr = String(((g && g.js) || {}).Number || '').replace(/^0+/, '');
        const money = (v: number) => v.toLocaleString('ru-RU', { minimumFractionDigits: 2 });
        made.push('корректировка долга №' + korr + ': 1151 — ' + money(sum) + (tax > 0 ? ', КПН 3110 — ' + money(tax) : '') + ', доход 6110 — ' + money(Math.round((sum + tax) * 100) / 100));
      }
      return j({ ok: true, key: ppKey, ot: 'ПлатежноеПоручениеВходящее', type: 'ПП входящее + корректировка долга (вознаграждение по депозиту)', number: ppNo, posted: !postErr, sum, made: made.filter(Boolean), korr: korr || undefined, post_error: postErr || undefined, cp: '', cp_key: '', template: tp._built ? '' : String(tp.Number || '').replace(/^0+/, '') });
    }
    // готовая неоплаченная исходящая платёжка (создана роботом «Счета от поставщиков» без «Оплачено»): новую не создаём —
    // отмечаем «Оплачено», дата и время оплаты, номер и дата по банку — из выписки (решение Жанны 30.11.2026)
    if (guid(fill.pay_key)) {
      const PS = SETS.ppo.set, pk = guid(fill.pay_key);
      const g0 = await call(base, PS + "(guid'" + pk + "')?$format=json&$select=Ref_Key,Number,Posted,DeletionMark,Оплачено,СуммаДокумента,СчетОрганизации_Key,Контрагент_Key,ДатаВыписки,ДатаВалютирования,Date");
      if (g0.status !== 200 || !g0.js) return j({ ok: false, error: '1С: платёжка не найдена — ' + (g0.err || 'ошибка ' + g0.status) });
      const pd = g0.js, pn = String(pd.Number || '').replace(/^0+/, '');
      if (pd.DeletionMark) return j({ ok: false, code: 'bad', error: 'Платёжка №' + pn + ' помечена на удаление' });
      // уже оплачена и дата та же — делать нечего; оплачена раньше другой датой — переносим на дату оплаты по выписке (решение Жанны 01.12.2026)
      if (pd['Оплачено'] && String(pd.Date || '').slice(0, 10) === date) return j({ ok: false, code: 'dup', key: pk, error: 'Платёжка №' + pn + ' уже отмечена оплаченной этой датой' });
      if (pd['СчетОрганизации_Key'] !== acc.Ref_Key || Math.abs(Number(pd['СуммаДокумента'] || 0) - sum) > 0.005) return j({ ok: false, code: 'bad', error: 'Платёжка №' + pn + ' не совпадает с выпиской по счёту или сумме' });
      if (bin.length === 12 && guid(pd['Контрагент_Key'])) {
        const c = await call(base, "Catalog_Контрагенты(guid'" + pd['Контрагент_Key'] + "')?$format=json&$select=ИдентификационныйКодЛичности");
        const cb = c.status === 200 ? String(c.js['ИдентификационныйКодЛичности'] || '').replace(/\D/g, '') : '';
        if (cb && cb !== bin) return j({ ok: false, code: 'bad', error: 'Получатель в платёжке №' + pn + ' другой (БИН ' + cb + '), чем в выписке' });
      }
      const moved = String(pd.Date || '').slice(0, 10) !== date;
      const patch: any = { 'Date': date + 'T' + tmOp, 'Оплачено': true, 'ДатаВыписки': date + 'T' + tmOp, 'ДатаВходящегоДокумента': date + 'T00:00:00' };
      if ('ДатаВалютирования' in pd) patch['ДатаВалютирования'] = date + 'T00:00:00';
      if (n) patch['НомерВходящегоДокумента'] = n;
      const w = await call(base, PS + "(guid'" + pk + "')?$format=json", 'PATCH', patch);
      if (w.status !== 200 && w.status !== 204) return j({ ok: false, code: 'write', error: '1С не приняла отметку «Оплачено»: ' + (w.err || 'ошибка ' + w.status) });
      let postErr = '';
      if (p.post || pd.Posted) { const ps = await call(base, PS + "(guid'" + pk + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) postErr = ps.err || 'ошибка ' + ps.status; }
      const g = await call(base, PS + "(guid'" + pk + "')?$format=json&$select=Ref_Key,Number,Posted,СуммаДокумента"), r = g.js || {};
      return j({ ok: true, key: pk, ot: 'ПлатежноеПоручениеИсходящее', type: moved ? 'Платёжное поручение исходящее (перенесено на дату оплаты)' : 'Платёжное поручение исходящее (отмечено «Оплачено»)', number: pn, posted: !!r.Posted, sum: r['СуммаДокумента'], template: '', own_template: false, built: false, paid_for: '', paid: true,
        made: ['платёжка №' + pn + (moved ? ' перенесена с ' + String(pd.Date || '').slice(0, 10).split('-').reverse().join('.') + ' на дату оплаты' : '') + ': «Оплачено» ' + date.split('-').reverse().join('.') + ' ' + tmOp.slice(0, 5) + (n ? ', номер по банку ' + n : '')], cp: '', cp_key: pd['Контрагент_Key'] || '', contract_key: '', post_error: postErr, by: who });
    }
    // перевод между своими счетами фирмы: исходящее поручение «Перевод на другой счёт» со счёта-отправителя на счёт-получатель, без контрагента (как в базах фирм и по ИТС)
    if (XFER) {
      const ok0 = guid(fill.own_key); if (!ok0 || ok0 === acc.Ref_Key) return j({ ok: false, code: 'bad', error: 'Не выбран второй счёт фирмы' });
      const o = await call(base, "Catalog_БанковскиеСчета(guid'" + ok0 + "')?$format=json&$select=Ref_Key,Owner,Owner_Type,DeletionMark,ВалютаДенежныхСредств_Key,НомерСчета");
      if (o.status !== 200 || !/Организации/.test(String(o.js.Owner_Type || '')) || o.js.DeletionMark) return j({ ok: false, code: 'bad', error: 'Второй счёт не найден среди счетов фирмы в 1С' });
      if (o.js['ВалютаДенежныхСредств_Key'] !== acc['ВалютаДенежныхСредств_Key']) return j({ ok: false, code: 'bad', error: 'Счета в разных валютах — это конвертация, а не перевод' });
      const from = row.dir === 'out' ? acc : o.js, to = row.dir === 'out' ? o.js : acc, PS = SETS.ppo.set;
      const dd = await call(base, PS + '?$format=json&$select=Ref_Key,Number&$filter=' + q("Date ge datetime'" + date + "T00:00:00' and Date le datetime'" + date + "T23:59:59' and DeletionMark eq false and СчетОрганизации_Key eq guid'" + from.Ref_Key + "' and СуммаДокумента eq " + sum));
      if (dd.status !== 200) return j({ ok: false, error: '1С: ' + (dd.err || 'ошибка ' + dd.status) });
      if ((dd.js.value || []).length) return j({ ok: false, code: 'dup', key: dd.js.value[0].Ref_Key, error: 'Такой перевод в 1С уже есть: №' + String(dd.js.value[0].Number).replace(/^0+/, '') });
      const tq0 = (extra: string) => PS + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and ВидОперации eq 'ПереводНаДругойСчет'" + extra);
      let t0 = await call(base, tq0(" and СчетОрганизации_Key eq guid'" + from.Ref_Key + "'")), own0 = true;
      if (t0.status === 200 && !(t0.js.value || []).length) { t0 = await call(base, tq0('')); own0 = false; }
      if (t0.status !== 200) return j({ ok: false, error: '1С: ' + (t0.err || 'ошибка ' + t0.status) });
      const tp = (t0.js.value || [])[0], ZR = '00000000-0000-0000-0000-000000000000', cd: any = {};
      let built0 = false;
      if (tp) { for (const [k, v] of Object.entries(tp)) { if (k.includes('@') || ['Ref_Key', 'DataVersion', 'Number', 'Posted', 'DeletionMark', 'Автор_Key', 'Ответственный_Key'].includes(k)) continue; cd[k] = v; } }
      else {
        // такого перевода в базе ещё не было: шапка — из любого исходящего поручения этого счёта, счёт расчётов 1030 (Дт 1030 получатель, Кт 1030 отправитель)
        const h0 = await call(base, PS + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and СчетОрганизации_Key eq guid'" + from.Ref_Key + "'"));
        const h = h0.status === 200 ? (h0.js.value || [])[0] || {} : {}, a1030 = await (async () => { const c = await call(base, 'ChartOfAccounts_Типовой?$format=json&$select=Ref_Key&$filter=' + q("Code eq '1030'")); return c.status === 200 ? String(((c.js.value || [])[0] || {}).Ref_Key || '') : ''; })();
        if (!a1030) return j({ ok: false, code: 'no_acc', error: 'В плане счетов 1С не найден счёт 1030' });
        Object.assign(cd, { 'Организация_Key': from.Owner, 'ВалютаДокумента_Key': from['ВалютаДенежныхСредств_Key'], 'УчитыватьКПН': h['УчитыватьКПН'] !== false, 'СчетБанк_Key': await moneyAcc(base, from, row.purpose) || a1030, 'СчетУчетаРасчетовСКонтрагентомБУ_Key': a1030, 'РННПлательщика': String(f.bin || ''), 'ТекстПлательщика': String(f.full_name || f.name || '').slice(0, 200) });
        if (h['ВидУчетаНУ_Key']) cd['ВидУчетаНУ_Key'] = h['ВидУчетаНУ_Key'];
        cd['РасшифровкаПлатежа'] = [{ 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined', 'КурсВзаиморасчетов': 1, 'КратностьВзаиморасчетов': '1', 'СчетУчетаРасчетовСКонтрагентомБУ_Key': a1030, 'СтатьяДвиженияДенежныхСредств_Key': ZR }];
        built0 = true;
      }
      const l0: any = { ...(((cd['РасшифровкаПлатежа'] || [])[0]) || {}) }; delete l0.Ref_Key; Object.keys(l0).forEach((k) => { if (k.includes('@')) delete l0[k]; });
      Object.assign(l0, { LineNumber: '1', 'СуммаПлатежа': sum, 'СуммаВзаиморасчетов': sum, 'СуммаНДС': 0, 'ДоговорКонтрагента_Key': ZR });
      if (guid(fill.cf_key)) { cd['СтатьяДвиженияДенежныхСредств_Key'] = fill.cf_key; l0['СтатьяДвиженияДенежныхСредств_Key'] = fill.cf_key; }
      Object.assign(cd, { 'ВидОперации': 'ПереводНаДругойСчет', Date: date + 'T' + tmOp, Posted: false, DeletionMark: false, 'СуммаДокумента': sum, 'СчетОрганизации_Key': from.Ref_Key, 'СчетКонтрагента_Key': to.Ref_Key, 'Контрагент_Key': ZR,
        'НомерВходящегоДокумента': n, 'ДатаВходящегоДокумента': date + 'T00:00:00', 'ДатаВыписки': date + 'T00:00:00', 'НазначениеПлатежа': String(row.purpose || '').slice(0, 1000), 'Оплачено': true, 'РННПолучателя': String(f.bin || ''),
        'Комментарий': [MADE, 'перевод на другой счёт фирмы' + (row.dir === 'in' ? ' (по выписке счёта-получателя)' : ''), built0 ? 'такого перевода в 1С не было — документ собран роботом, проверьте' : own0 ? '' : 'по образцу перевода с другого счёта'].filter(Boolean).join('; ') });
      if ('ДатаВалютирования' in cd || built0) cd['ДатаВалютирования'] = date + 'T00:00:00';
      if (row.knp) cd['КодНазначенияПлатежа'] = String(row.knp).slice(0, 3);
      cd['РасшифровкаПлатежа'] = [l0];
      { const u = await call(base, 'Catalog_Пользователи?$format=json&$select=Ref_Key,Description,DeletionMark&$filter=' + q("substringof('Робот', Description) eq true and DeletionMark eq false"));
        const rb = u.status === 200 ? (u.js.value || []).find((x: any) => /^робот/i.test(String(x.Description || '').trim())) || (u.js.value || [])[0] : null;
        if (rb) { cd['Автор_Key'] = rb.Ref_Key; cd['Ответственный_Key'] = rb.Ref_Key; } }
      { const mk = await moneyAcc(base, from, row.purpose); if (mk) cd['СчетБанк_Key'] = mk; }
      const w = await call(base, PS + '?$format=json', 'POST', cd);
      if (w.status !== 201 && w.status !== 200) return j({ ok: false, code: 'write', error: '1С не приняла перевод: ' + (w.err || 'ошибка ' + w.status) });
      const key = w.js && w.js.Ref_Key; if (!key) return j({ ok: false, code: 'write', error: '1С не вернула ссылку на документ' });
      let postErr = '';
      if (p.post) { const ps = await call(base, PS + "(guid'" + key + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) postErr = ps.err || 'ошибка ' + ps.status; }
      const g = await call(base, PS + "(guid'" + key + "')?$format=json&$select=Ref_Key,Number,Posted,СуммаДокумента"), r = g.js || {};
      return j({ ok: true, key, ot: 'ПлатежноеПоручениеИсходящее', type: 'Платёжное поручение исходящее (перевод на другой счёт)', number: String(r.Number || '').replace(/^0+/, ''), posted: !!r.Posted, sum: r['СуммаДокумента'], template: tp ? String(tp.Number || '').replace(/^0+/, '') : '', own_template: own0, built: built0, paid_for: '', made: [], cp: '', cp_key: '', contract_key: '', post_error: postErr, by: who });
    }
    // кассовый ордер: только по образцу — последний проведённый ордер с тем же видом операции (сначала по этому счёту, потом по любому)
    if (C) {
      const dayF = "Date ge datetime'" + date + "T00:00:00' and Date le datetime'" + date + "T23:59:59'";
      const dd = await call(base, C.set + '?$format=json&$select=Ref_Key,Number&$filter=' + q(dayF + " and DeletionMark eq false and ВидОперации eq '" + C.op + "' and СчетОрганизации_Key eq guid'" + acc.Ref_Key + "' and СуммаДокумента eq " + sum));
      if (dd.status !== 200) return j({ ok: false, error: '1С: ' + (dd.err || 'ошибка ' + dd.status) });
      if ((dd.js.value || []).length) return j({ ok: false, code: 'dup', key: dd.js.value[0].Ref_Key, error: 'Такой кассовый ордер в 1С уже есть: №' + String(dd.js.value[0].Number).replace(/^0+/, '') });
      const tq0 = (extra: string) => C.set + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and ВидОперации eq '" + C.op + "'" + extra);
      let t0 = await call(base, tq0(" and СчетОрганизации_Key eq guid'" + acc.Ref_Key + "'")), own0 = true;
      if (t0.status === 200 && !(t0.js.value || []).length) { t0 = await call(base, tq0('')); own0 = false; }
      if (t0.status !== 200) return j({ ok: false, error: '1С: ' + (t0.err || 'ошибка ' + t0.status) });
      const tp = (t0.js.value || [])[0];
      if (!tp) return j({ ok: false, code: 'no_tpl', error: 'В 1С ещё нет проведённого документа «' + C.name + '» с операцией «' + (C.op === 'ВзносНаличнымиВБанк' ? 'взнос наличными в банк' : 'получение наличных в банке') + '». Создайте первый вручную — следующие робот сделает по его образцу.' });
      const cd: any = {};
      for (const [k, v] of Object.entries(tp)) { if (k.includes('@') || ['Ref_Key', 'DataVersion', 'Number', 'Posted', 'DeletionMark', 'РасшифровкаПлатежа', 'ВыплатаЗаработнойПлаты'].includes(k)) continue; cd[k] = v; }
      cd.Date = date + 'T' + tmOp; cd['СуммаДокумента'] = sum; cd['СчетОрганизации_Key'] = acc.Ref_Key; cd['РучнаяКорректировка'] = false;
      cd['Комментарий'] = (MADE + ': ' + String(row.purpose || '').replace(/\s+/g, ' ').trim()).slice(0, 250);
      const l0: any = { ...(((tp['РасшифровкаПлатежа'] || [])[0]) || {}) }; delete l0.Ref_Key; Object.keys(l0).forEach((k) => { if (k.includes('@')) delete l0[k]; });
      l0.LineNumber = '1'; l0['СуммаПлатежа'] = sum; l0['СуммаВзаиморасчетов'] = sum; if ('СуммаНДС' in l0) l0['СуммаНДС'] = 0;
      cd['РасшифровкаПлатежа'] = [l0]; if ('ВыплатаЗаработнойПлаты' in tp) cd['ВыплатаЗаработнойПлаты'] = [];
      { const u = await call(base, 'Catalog_Пользователи?$format=json&$select=Ref_Key,Description,DeletionMark&$filter=' + q("substringof('Робот', Description) eq true and DeletionMark eq false"));
        const rb = u.status === 200 ? (u.js.value || []).find((x: any) => /^робот/i.test(String(x.Description || '').trim())) || (u.js.value || [])[0] : null;
        if (rb) { cd['Автор_Key'] = rb.Ref_Key; cd['Ответственный_Key'] = rb.Ref_Key; } }
      const w = await call(base, C.set + '?$format=json', 'POST', cd);
      if (w.status !== 201 && w.status !== 200) return j({ ok: false, code: 'write', error: '1С не приняла кассовый ордер: ' + (w.err || 'ошибка ' + w.status) });
      const key = w.js && w.js.Ref_Key; if (!key) return j({ ok: false, code: 'write', error: '1С не вернула ссылку на документ' });
      let postErr = '';
      if (p.post) { const ps = await call(base, C.set + "(guid'" + key + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) postErr = ps.err || 'ошибка ' + ps.status; }
      const g = await call(base, C.set + "(guid'" + key + "')?$format=json&$select=Ref_Key,Number,Date,Posted,СуммаДокумента"), r = g.js || {};
      return j({ ok: true, key, ot: C.set.replace('Document_', ''), type: C.name, number: String(r.Number || '').replace(/^0+/, ''), posted: !!r.Posted, sum: r['СуммаДокумента'], template: String(tp.Number || '').replace(/^0+/, ''), own_template: own0, built: false, paid_for: '', made: [], cp: '', cp_key: '', contract_key: '', post_error: postErr, by: who });
    }
    // 2) нет ли уже такого документа (тот же счёт, день, сумма)
    const d = await call(base, S.set + '?$format=json&$select=Ref_Key,Number,НомерВходящегоДокумента&$filter=' + q("Date ge datetime'" + date + "T00:00:00' and Date le datetime'" + date + "T23:59:59' and DeletionMark eq false and СчетОрганизации_Key eq guid'" + acc.Ref_Key + "' and СуммаДокумента eq " + sum));
    if (d.status !== 200) return j({ ok: false, error: '1С: ' + (d.err || 'ошибка ' + d.status) });
    const dup = (d.js.value || []).find((x: any) => !n || String(x['НомерВходящегоДокумента'] || '').trim() === n);
    if (dup) return j({ ok: false, code: 'dup', key: dup.Ref_Key, error: 'Такой документ в 1С уже есть: №' + String(dup.Number).replace(/^0+/, '') });
    // 3) контрагент — строго по БИН из выписки (решение Жанны 21.11.2026: другого выбрать нельзя); выбранный ключ — только когда БИН в выписке нет
    let cp: any = null;
    if (bin.length !== 12 && guid(fill.cp_key)) { const c = await call(base, "Catalog_Контрагенты(guid'" + fill.cp_key + "')?$format=json&$select=Ref_Key,Description,ОсновнойДоговорКонтрагента_Key"); cp = c.status === 200 ? c.js : null; }
    // свой перевод ИП (ИИН в строке = ИИН самого ИП, «свой Kaspi Gold»): контрагент — только сам ИП как физлицо; юрлицо с этим ИИН —
    // ошибка в карточке 1С (у CREATIVE HOME так стоял «АО Банк Центр Кредит»), его не берём (решение Жанны 01.12.2026)
    const ownBin = bin.length === 12 && bin === String(f.bin || '').replace(/\D/g, ''); let ownMade = '';
    if (bin.length === 12) { const c = await call(base, 'Catalog_Контрагенты?$format=json&$select=Ref_Key,Description,ЮрФизЛицо,ОсновнойДоговорКонтрагента_Key&$filter=' + q("ИдентификационныйКодЛичности eq '" + bin + "' and DeletionMark eq false")); const L0 = c.status === 200 ? (c.js.value || []) : []; cp = ownBin ? (L0.find((x: any) => x['ЮрФизЛицо'] === 'ФизЛицо') || null) : L0[0] || null; }
    // по ИИН контрагента нет — физическое лицо с этим ИИН и контрагент-физлицо с тем же ФИО (как в bank-1c): нового не создаём
    if (!cp && bin.length === 12 && Number(bin[4]) < 4) {
      const f = await call(base, 'Catalog_ФизическиеЛица?$format=json&$select=Description&$filter=' + q("ИдентификационныйКодЛичности eq '" + bin + "' and DeletionMark eq false"));
      const nm = f.status === 200 ? String(((f.js.value || [])[0] || {}).Description || '') : '';
      if (nm.trim()) {
        const vars = [...new Set([nm, nm.trim()])].map((v) => "Description eq '" + v.replace(/'/g, "''") + "'").join(' or ');
        const c = await call(base, 'Catalog_Контрагенты?$format=json&$select=Ref_Key,Description,ЮрФизЛицо,ОсновнойДоговорКонтрагента_Key&$filter=' + q('DeletionMark eq false and (' + vars + ')'));
        const rows = c.status === 200 ? c.js.value || [] : [];
        cp = rows.find((x: any) => x['ЮрФизЛицо'] === 'ФизЛицо') || rows[0] || null;
        // свой перевод ИП: контрагента-физлица с этим ФИО нет — заводим его по физическому лицу из справочника (ФИО и ИИН оттуда), «ИП …» не создаём
        // (поле «Контрагент» в платёжке 1С принимает только справочник «Контрагенты»; решение Жанны 01.12.2026)
        if (!cp && ownBin) {
          const nc: any = { Description: nm.trim().slice(0, 100), 'НаименованиеПолное': nm.trim().slice(0, 300), 'ИдентификационныйКодЛичности': bin, 'ЮрФизЛицо': 'ФизЛицо', 'Комментарий': MADE + ': свой перевод ИП — по физическому лицу с тем же ИИН' };
          const cn = await call(base, 'Catalog_КлассификаторСтранМира?$format=json&$select=Ref_Key&$filter=' + q("Code eq '398'")); const ck = cn.status === 200 ? String(((cn.js.value || [])[0] || {}).Ref_Key || '') : ''; if (ck) nc['СтранаРезидентства_Key'] = ck;
          const w = await call(base, 'Catalog_Контрагенты?$format=json', 'POST', nc);
          if ((w.status !== 201 && w.status !== 200) || !w.js?.Ref_Key) return j({ ok: false, code: 'cp_write', error: '1С не создала контрагента-физлицо «' + nm.trim() + '»: ' + (w.err || 'ошибка ' + w.status) });
          cp = { Ref_Key: w.js.Ref_Key, Description: nc.Description, 'ОсновнойДоговорКонтрагента_Key': '' }; ownMade = nc.Description;
        }
      }
    }
    // свой перевод ИП, а физического лица с этим ИИН в 1С нет — контрагента «ИП …» не создаём
    if (!cp && ownBin) return j({ ok: false, code: 'no_cp', error: 'Свой перевод ИП: в 1С нет физического лица с ИИН ' + bin + ' — заведите его в справочнике «Физические лица», и робот поставит его контрагентом' });
    const made: string[] = []; if (ownMade) made.push('контрагент-физлицо «' + ownMade + '» заведён по физическому лицу с тем же ИИН');
    let cpMade = false;
    if (!cp && fill.cp_key === 'new') {
      if (bin.length !== 12) return j({ ok: false, code: 'no_cp', error: 'Создать контрагента нельзя: в выписке нет БИН/ИИН' });
      const nw = await cpNew(base, bin, String(row.name || ''), String(row.kbe || ''), MADE + ' — отнесите в нужную папку');
      if (!nw.ok) return j({ ok: false, code: 'cp_write', error: '1С не создала контрагента: ' + nw.error });
      cp = { Ref_Key: nw.key, Description: nw.name, 'ОсновнойДоговорКонтрагента_Key': '' }; cpMade = true; made.push('контрагент «' + nw.name + '» создан' + (nw.kgd ? ' (полное наименование, НДС и режим — из КГД)' : ''));
    }
    if (!cp) return j({ ok: false, code: 'no_cp', error: bin.length === 12 ? 'Контрагента с БИН/ИИН ' + bin + ' нет в 1С' : 'Не выбран контрагент' });
    // 4) образец для счетов учёта: прошлый проведённый документ с этим контрагентом и видом операции; если нет — такой же документ с любым контрагентом
    const tq = (cpf: string) => S.set + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false" + cpf + (op ? " and ВидОперации eq '" + op + "'" : ''));
    const LOAN = LOANS.includes(op), lk = LOAN ? (row.dir === 'in' ? 'ОД' : loanKind(String(row.purpose || ''))) : '';
    let t = await call(base, tq(" and Контрагент_Key eq guid'" + cp.Ref_Key + "'").replace('$top=1', '$top=' + (LOAN ? 15 : 1))), tpl = t.status === 200 ? (t.js.value || [])[0] : null, own = !!tpl;
    // кредит: образец того же вида — ОД к ОД, % к % (по началу комментария или назначению прошлой платёжки): у них разные счета и статьи
    if (LOAN && lk && t.status === 200) { const same = (t.js.value || []).find((x: any) => loanKind(String(x['Комментарий'] || '').replace(/^\s*(осн\S*|од)\b/i, 'основной долг')) === lk || loanKind(String(x['НазначениеПлатежа'] || '')) === lk); if (same) tpl = same; }
    let src: any = null, hdr: any = null, hdrSame = false, hdrAcc = false;
    const chartCache: Record<string, string> = {};
    const chart = async (code: string) => { if (code in chartCache) return chartCache[code]; const c = await call(base, 'ChartOfAccounts_Типовой?$format=json&$select=Ref_Key,Code&$filter=' + q("Code eq '" + code + "'")); return (chartCache[code] = c.status === 200 ? String(((c.js.value || [])[0] || {}).Ref_Key || '') : ''); };
    if (!tpl) { t = await call(base, tq('').replace('$top=1', '$top=' + (LOAN ? 15 : 1))); tpl = t.status === 200 ? (t.js.value || [])[0] : null;
      if (LOAN && lk && t.status === 200) { const same = (t.js.value || []).find((x: any) => loanKind(String(x['Комментарий'] || '').replace(/^\s*(осн\S*|од)\b/i, 'основной долг')) === lk || loanKind(String(x['НазначениеПлатежа'] || '')) === lk); if (same) tpl = same; } }
    // образца с таким видом операции нет — собираем документ сам (built): шапка из любого банковского документа этого счёта
    let built = false;
    if (!tpl) {
      const sib = SIB[String(plan.doc)], any = (set: string, f = '') => set + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q('Posted eq true and DeletionMark eq false' + f);
      // счета учёта — из документа-соседа (поручение ↔ ордер) с тем же видом операции, если такой есть
      const ts = await call(base, any(SETS[sib].set, op ? " and ВидОперации eq '" + op + "'" : '')); src = ts.status === 200 ? (ts.js.value || [])[0] || null : null;
      for (const [set, f] of [[S.set, " and СчетОрганизации_Key eq guid'" + acc.Ref_Key + "'"], [SETS[sib].set, " and СчетОрганизации_Key eq guid'" + acc.Ref_Key + "'"], [S.set, ''], [SETS[sib].set, '']] as [string, string][]) {
        const h = await call(base, any(set, f)); hdr = h.status === 200 ? (h.js.value || [])[0] || null : null; if (hdr) { hdrSame = set === S.set; hdrAcc = !!f; break; }
      }
      built = true;
      if (/^Прочее/.test(op) && !guid(fill.acc_key) && !(src && guid(src['СчетУчетаРасчетовСКонтрагентомБУ_Key']) && src['СчетУчетаРасчетовСКонтрагентомБУ_Key'] !== '00000000-0000-0000-0000-000000000000'))
        return j({ ok: false, code: 'need_acc', error: 'Прошлого такого документа в 1С нет — выберите в строке «Счёт учёта»' + (made.length ? ' (контрагент уже создан)' : '') });
    }
    const ZERO = '00000000-0000-0000-0000-000000000000', PROCH = /^Прочее/.test(op), main = cp['ОсновнойДоговорКонтрагента_Key'] && cp['ОсновнойДоговорКонтрагента_Key'] !== ZERO ? cp['ОсновнойДоговорКонтрагента_Key'] : '';
    const t0 = ((tpl || {})['РасшифровкаПлатежа'] || [])[0] || {};
    let contract = fill.contract_key === 'new' ? '' : guid(fill.contract_key) || (own ? guid(t0['ДоговорКонтрагента_Key']) && t0['ДоговорКонтрагента_Key'] !== ZERO ? t0['ДоговорКонтрагента_Key'] : '' : '') || main;
    // договор должен принадлежать контрагенту из выписки — чужой не берём
    if (contract) { const oc = await call(base, "Catalog_ДоговорыКонтрагентов(guid'" + contract + "')?$format=json&$select=Owner_Key"); if (oc.status !== 200 || oc.js.Owner_Key !== cp.Ref_Key) { if (guid(fill.contract_key) === contract) return j({ ok: false, code: 'bad_contract', error: 'Выбранный договор принадлежит другому контрагенту — выберите договор «' + cp.Description + '» или «Создать»' }); contract = main && main !== contract ? main : ''; } }
    const needContract = ['ОплатаПоставщику', 'ОплатаПокупателя', 'ВозвратДенежныхСредствПоставщиком', 'ВозвратДенежныхСредствПокупателю', ...LOANS, ...FX].includes(op);
    // валюта договора при покупке валюты — тенге, при продаже — проданная валюта (ИТС)
    const curKey = async (iso: string) => { const c = await call(base, 'Catalog_Валюты?$format=json&$select=Ref_Key,Code,Description'); const L = c.status === 200 ? c.js.value || [] : [], N: Record<string, string> = { KZT: '398', USD: '840', EUR: '978', RUB: '643', CNY: '156', KGS: '417' };
      const x = L.find((v: any) => String(v.Description || '').trim().toUpperCase() === iso) || L.find((v: any) => String(v.Code || '').trim() === N[iso]); return x ? String(x.Ref_Key) : ''; };
    const cur2 = String(fill.cur2 || '').toUpperCase().replace(/[^A-Z]/g, '').slice(0, 3);
    if (op === 'ПоступленияОтПродажиИностраннойВалюты' && !cur2) return j({ ok: false, code: 'bad', error: 'Укажите, какая валюта продана' });
    if (fill.contract_key === 'new') {
      // номер и дата — из назначения платежа («по договору OBZ100107100482N1», «договор № 12/25 от 01.02.2025»); даты нет — не заполняем
      const pm = String(row.purpose || '').match(/договор\S*\s*(?:№|N|No\.?)?\s*([A-Za-zА-Яа-яЁё0-9][A-Za-zА-Яа-яЁё0-9\-\/.]{3,})(?:\s*(?:от|from)\s*(\d{1,2})[.\/](\d{1,2})[.\/](\d{2,4}))?/i);
      const cno = pm && /\d/.test(pm[1]) ? pm[1].replace(/[.\-\/]+$/, '') : '', cy = pm && pm[4] ? (pm[4].length === 2 ? '20' + pm[4] : pm[4]) : '';
      const cdt = cno && cy ? cy + '-' + pm![3].padStart(2, '0') + '-' + pm![2].padStart(2, '0') : '';
      const nd: any = { Owner_Key: cp.Ref_Key, Description: cno ? 'Договор №' + cno + (cdt ? ' от ' + cdt.split('-').reverse().join('.') : '') : 'Договор (прочее)', 'ВидДоговора': 'Прочее', 'Комментарий': MADE + (cno ? '; номер — из назначения платежа' : '') };
      if (cno) nd['НомерДоговора'] = cno.slice(0, 50);
      if (cdt) nd['ДатаДоговора'] = cdt + 'T00:00:00';
      if (acc.Owner) nd['Организация_Key'] = acc.Owner;
      const cur = op === 'ПриобретениеИностраннойВалюты' ? await curKey('KZT') : op === 'ПоступленияОтПродажиИностраннойВалюты' ? await curKey(cur2) : (tpl || hdr || {})['ВалютаДокумента_Key'] || acc['ВалютаДенежныхСредств_Key']; if (cur) nd['ВалютаВзаиморасчетов_Key'] = cur;
      const w1 = await call(base, 'Catalog_ДоговорыКонтрагентов?$format=json', 'POST', nd);
      if ((w1.status !== 201 && w1.status !== 200) || !w1.js?.Ref_Key) return j({ ok: false, code: 'contract_write', error: '1С не создала договор: ' + (w1.err || 'ошибка ' + w1.status) + (made.length ? ' (контрагент уже создан)' : '') });
      contract = w1.js.Ref_Key; made.push('договор создан');
    }
    if (needContract && !contract) return j({ ok: false, code: 'no_contract', error: 'У контрагента «' + cp.Description + '» не выбран договор' });
    // кредит: в начале комментария «ОД <номер договора>» или «% <номер договора>» — номер без даты
    let lkNote = lk;
    if (LOAN && contract) { const cd = await call(base, "Catalog_ДоговорыКонтрагентов(guid'" + contract + "')?$format=json&$select=Description");
      const no = String((cd.js || {}).Description || '').replace(/^\s*договор\S*\s*/i, '').replace(/^(№|N|No\.?)\s*/i, '').replace(/\s+от\s+.*$/i, '').trim();
      if (no && !/^без договора$/i.test(no)) lkNote = lk ? lk + ' (' + no + ')' : '(' + no + ')'; }

    // 5) новый документ = образец + данные строки выписки (или собранный сам, если образца нет)
    const doc: any = {};
    const has = (k: string) => (tpl ? k in tpl : (HAS[String(plan.doc)] || []).includes(k));
    const nm = String(row.name || cp.Description || '').slice(0, 200);
    if (tpl) { for (const [k, v] of Object.entries(tpl)) { if (k.includes('@') || ['Ref_Key', 'DataVersion', 'Number', 'Автор_Key', 'Ответственный_Key'].includes(k)) continue; doc[k] = Array.isArray(v) ? [] : v; } }
    else {
      // шапка: организация, валюта, вид учёта НУ, счёт денег (1030) — из найденного документа; остальное заполняем сами
      const h = hdr || {};
      Object.assign(doc, { 'Организация_Key': acc.Owner, 'ВалютаДокумента_Key': h['ВалютаДокумента_Key'] || acc['ВалютаДенежныхСредств_Key'], 'УчитыватьКПН': h['УчитыватьКПН'] !== false });
      if (h['ВидУчетаНУ_Key']) doc['ВидУчетаНУ_Key'] = h['ВидУчетаНУ_Key'];
      doc['СчетБанк_Key'] = hdrAcc && h['СчетБанк_Key'] ? h['СчетБанк_Key'] : await chart('1030');
      if (!doc['СчетБанк_Key']) return j({ ok: false, code: 'no_acc', error: 'В плане счетов 1С не найден счёт 1030' });
      if (S.dir === 'out') { doc['РННПлательщика'] = String(f.bin || ''); doc['ТекстПлательщика'] = hdrSame && h['ТекстПлательщика'] ? h['ТекстПлательщика'] : String(f.full_name || f.name || '').slice(0, 200); }
      if (has('ДатаВалютирования')) doc['ДатаВалютирования'] = date + 'T00:00:00';
    }
    // счёт денег — по правилу (moneyAcc), не из образца: образец со сберегательного счёта давал 1050 (решение Жанны 30.11.2026)
    { const mk = await moneyAcc(base, acc, String(row.purpose || '')); if (!mk) return j({ ok: false, code: 'no_acc', error: 'В плане счетов 1С не найден счёт 1030' }); doc['СчетБанк_Key'] = mk; }
    const noteOf = () => [lkNote, MADE, ...made, plan.name ? 'правило: ' + String(plan.name).slice(0, 80) : '', built ? 'прошлого такого документа в 1С не было — документ собран роботом, проверьте счета учёта' : own ? '' : 'счета учёта взяты из другого такого же документа — проверьте', p.note ? String(p.note).slice(0, 150) : ''].filter(Boolean).join('; ');
    doc['Контрагент_Key'] = cp.Ref_Key; doc['СчетКонтрагента_Key'] = own && tpl && tpl['СчетКонтрагента_Key'] ? tpl['СчетКонтрагента_Key'] : ZERO;
    // счёт контрагента — по ИИК из выписки: есть у контрагента в 1С — ставим; нет — заводим, если банк с таким БИК есть в справочнике
    // БИК: из выписки, а если его там нет (Kaspi PDF) — по коду банка в ИИК (5–7-й знаки)
    const BIKS: Record<string, string> = { '722': 'CASPKZKA', '601': 'HSBKKZKX', '856': 'KCJBKZKX', '965': 'IRTYKZKA', '998': 'TSESKZKA', '948': 'EURIKZKA', '551': 'KSNVKZKA', '821': 'KINCKZKA', '849': 'NURSKZKX', '914': 'BRKEKZKA', '949': 'ATYNKZKA', '886': 'INLMKZKA', '913': 'BKCHKZKA' };
    const iik = String(row.iik || '').toUpperCase().replace(/\s/g, ''), bik = String(row.bik || '').toUpperCase().replace(/\s/g, '') || BIKS[iik.slice(4, 7)] || '';
    if (/^KZ[0-9A-Z]{18}$/.test(iik)) {
      const ca = await call(base, 'Catalog_БанковскиеСчета?$format=json&$select=Ref_Key,Owner,DeletionMark&$filter=' + q("НомерСчета eq '" + iik + "'"));
      const has = ca.status === 200 ? (ca.js.value || []).find((x: any) => x.Owner === cp.Ref_Key && !x.DeletionMark) : null;
      if (has) doc['СчетКонтрагента_Key'] = has.Ref_Key;
      else if (/^[A-Z0-9]{8,11}$/.test(bik)) {
        const bk = await call(base, 'Catalog_Банки?$format=json&$select=Ref_Key,Code,Description,БИК&$filter=' + q("БИК eq '" + bik + "' and DeletionMark eq false"));
        const b0 = bk.status === 200 ? (bk.js.value || [])[0] : null;
        if (b0) { const w2 = await call(base, 'Catalog_БанковскиеСчета?$format=json', 'POST', { Owner: cp.Ref_Key, Owner_Type: 'StandardODATA.Catalog_Контрагенты', Description: (iik + ' в ' + String(b0.Description || '')).slice(0, 100), 'НомерСчета': iik, 'Банк_Key': b0.Ref_Key, 'ВидСчета': 'Расчетный', 'ВалютаДенежныхСредств_Key': doc['ВалютаДокумента_Key'] || acc['ВалютаДенежныхСредств_Key'] });
          if ((w2.status === 201 || w2.status === 200) && w2.js?.Ref_Key) { doc['СчетКонтрагента_Key'] = w2.js.Ref_Key; made.push('счёт контрагента ' + iik + ' заведён');
            if (cpMade) await call(base, "Catalog_Контрагенты(guid'" + cp.Ref_Key + "')?$format=json", 'PATCH', { 'ОсновнойБанковскийСчет_Key': w2.js.Ref_Key }); } else made.push('счёт контрагента ' + iik + ' не удалось завести — заполните вручную'); }
        else made.push('счёт контрагента не заполнен: банка с БИК ' + bik + ' нет в справочнике «Банки»');
      } else made.push('счёт контрагента не заполнен: в выписке нет БИК');
    } else if (doc['СчетКонтрагента_Key'] === ZERO) made.push('счёт контрагента не заполнен: в выписке нет его ИИК');
    if (S.dir === 'out') { if (has('РННПолучателя')) doc['РННПолучателя'] = bin; if (has('ТекстПолучателя')) doc['ТекстПолучателя'] = nm; }
    else { if (has('РННПлательщика')) doc['РННПлательщика'] = bin; if (has('ТекстПлательщика')) doc['ТекстПлательщика'] = nm; }
    if (op) doc['ВидОперации'] = op;
    if (acc['ВалютаДенежныхСредств_Key']) doc['ВалютаДокумента_Key'] = acc['ВалютаДенежныхСредств_Key'];
    if (FX.includes(op)) doc['КурсНаДатуПриобретенияРеализацииВалюты'] = rate;
    Object.assign(doc, { Date: date + 'T' + tmOp, Posted: false, DeletionMark: false, 'СуммаДокумента': sum, 'НомерВходящегоДокумента': n, 'ДатаВходящегоДокумента': date + 'T00:00:00', 'НазначениеПлатежа': String(row.purpose || '').slice(0, 1000), 'Комментарий': noteOf(), 'Оплачено': true, 'СчетОрганизации_Key': acc.Ref_Key });
    doc['ДатаВыписки'] = date + 'T00:00:00'; for (const k of ['ДатаВалютирования', 'ДатаОплаты']) if (k in doc) doc[k] = date + 'T00:00:00';
    if (row.knp && has('КодНазначенияПлатежа')) doc['КодНазначенияПлатежа'] = String(row.knp).slice(0, 3);
    // строка расшифровки
    const l0 = tpl ? (tpl['РасшифровкаПлатежа'] || [])[0] : null, s0 = src ? (src['РасшифровкаПлатежа'] || [])[0] || {} : {}, h0 = hdr ? (hdr['РасшифровкаПлатежа'] || [])[0] || {} : {};
    const l: any = l0 ? { ...l0 } : { 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined', 'КурсВзаиморасчетов': 1, 'КратностьВзаиморасчетов': '1', 'СтавкаНДС_Key': s0['СтавкаНДС_Key'] || h0['СтавкаНДС_Key'] || ZERO,
      'СчетУчетаРасчетовСКонтрагентомБУ_Key': ZERO, 'СчетУчетаРасчетовПоАвансам_Key': ZERO, 'СчетУчетаРасчетовСКонтрагентомНУ_Key': ZERO, 'СтатьяДвиженияДенежныхСредств_Key': ZERO };
    delete l.Ref_Key; const os = Number(l0 && l0['СуммаПлатежа']) || 0, ov = Number(l0 && l0['СуммаНДС']) || 0;
    Object.assign(l, { LineNumber: '1', 'СуммаПлатежа': sum, 'СуммаВзаиморасчетов': sum, 'СуммаНДС': own && os && ov ? Math.round(sum * ov / os * 100) / 100 : 0, 'СчетНаОплату_Key': ZERO, 'ДоговорКонтрагента_Key': contract || ZERO });
    // НДС — по ставке строки (16% → сумма × 16 / 116), как 1С считает сама; ставки нет — пропорция из образца
    if (!PROCH && !FX.includes(op) && guid(l['СтавкаНДС_Key']) && l['СтавкаНДС_Key'] !== ZERO) {
      const sv = await call(base, "Catalog_СтавкиНДС(guid'" + l['СтавкаНДС_Key'] + "')?$format=json&$select=Ставка");
      const rt = sv.status === 200 ? Number(String((sv.js || {})['Ставка'] || '').replace(',', '.')) : NaN;
      if (rt >= 0) l['СуммаНДС'] = Math.round(sum * rt / (100 + rt) * 100) / 100;
    }
    if (FX.includes(op)) {
      // покупка: сумма платежа — валюта, взаиморасчёты — тенге по курсу банка; продажа: платёж — тенге, взаиморасчёты — проданная валюта
      l['КурсВзаиморасчетов'] = rate; l['КратностьВзаиморасчетов'] = '1'; l['СуммаНДС'] = 0;
      l['СуммаВзаиморасчетов'] = op === 'ПриобретениеИностраннойВалюты' ? Math.round(sum * rate * 100) / 100 : Math.round(sum / rate * 100) / 100;
      const k1022 = await chart('1022'); if (!k1022) return j({ ok: false, code: 'no_acc', error: 'В плане счетов 1С не найден счёт 1022 «Конвертация валюты»' });
      l['СчетУчетаРасчетовСКонтрагентомБУ_Key'] = k1022; l['СчетУчетаРасчетовПоАвансам_Key'] = ZERO;
      if (!own || !guid(l['СчетУчетаРасчетовСКонтрагентомНУ_Key']) || l['СчетУчетаРасчетовСКонтрагентомНУ_Key'] === ZERO) { const cn = await call(base, "ChartOfAccounts_Типовой(guid'" + k1022 + "')?$format=json&$select=СчетНУ_Key"); l['СчетУчетаРасчетовСКонтрагентомНУ_Key'] = guid((cn.js || {})['СчетНУ_Key']) || ZERO; }
    }
    if (!tpl && !PROCH && !FX.includes(op)) {
      // счета расчётов: из документа-соседа с тем же видом операции, иначе по плану счетов
      const [cb, ca] = CODES[op] || [];
      l['СчетУчетаРасчетовСКонтрагентомБУ_Key'] = guid(s0['СчетУчетаРасчетовСКонтрагентомБУ_Key']) && s0['СчетУчетаРасчетовСКонтрагентомБУ_Key'] !== ZERO ? s0['СчетУчетаРасчетовСКонтрагентомБУ_Key'] : cb ? await chart(cb) || ZERO : ZERO;
      l['СчетУчетаРасчетовПоАвансам_Key'] = guid(s0['СчетУчетаРасчетовПоАвансам_Key']) && s0['СчетУчетаРасчетовПоАвансам_Key'] !== ZERO ? s0['СчетУчетаРасчетовПоАвансам_Key'] : ca ? await chart(ca) || ZERO : ZERO;
      if (cb && l['СчетУчетаРасчетовСКонтрагентомБУ_Key'] === ZERO) return j({ ok: false, code: 'no_acc', error: 'В плане счетов 1С не найден счёт ' + cb });
    }
    // кредит: счёт расчётов по виду платежа — основной долг 3010, проценты 3050 (решение Жанны 21.11.2026), НУ — из плана счетов
    if (LOAN && lk) {
      const code = lk === 'ОД' ? '3010' : '3050', ck = await chart(code);
      if (!ck) return j({ ok: false, code: 'no_acc', error: 'В плане счетов 1С не найден счёт ' + code });
      const cn = await call(base, "ChartOfAccounts_Типовой(guid'" + ck + "')?$format=json&$select=СчетНУ_Key");
      l['СчетУчетаРасчетовСКонтрагентомБУ_Key'] = ck; l['СчетУчетаРасчетовСКонтрагентомНУ_Key'] = guid((cn.js || {})['СчетНУ_Key']) || ZERO; l['СчетУчетаРасчетовПоАвансам_Key'] = ZERO;
    }
    // «прочие» операции: счёт учёта и статья — в шапке документа; счёт — выбранный в строке, иначе из образца или соседа
    if (PROCH) {
      const ak = guid(fill.acc_key) || (tpl && guid(tpl['СчетУчетаРасчетовСКонтрагентомБУ_Key']) && tpl['СчетУчетаРасчетовСКонтрагентомБУ_Key'] !== ZERO ? tpl['СчетУчетаРасчетовСКонтрагентомБУ_Key'] : '')
        || (src && guid(src['СчетУчетаРасчетовСКонтрагентомБУ_Key']) && src['СчетУчетаРасчетовСКонтрагентомБУ_Key'] !== ZERO ? src['СчетУчетаРасчетовСКонтрагентомБУ_Key'] : '');
      if (!ak) return j({ ok: false, code: 'need_acc', error: 'Прошлого такого документа в 1С нет — выберите в строке «Счёт учёта»' });
      if (ak === doc['СчетБанк_Key'] || ak === (tpl || {})['СчетБанк_Key']) return j({ ok: false, code: 'need_acc', error: 'Счёт учёта совпадает со счётом денег (1030) — выберите в строке счёт расчётов (для своих переводов — 3387)' });
      if (!tpl || ak !== tpl['СчетУчетаРасчетовСКонтрагентомБУ_Key']) {
        const ca = await call(base, "ChartOfAccounts_Типовой(guid'" + ak + "')?$format=json&$select=Ref_Key,Code,СчетНУ_Key,ExtDimensionTypes");
        if (ca.status !== 200) return j({ ok: false, code: 'no_acc', error: 'Счёт учёта не найден в плане счетов 1С' });
        if (/^10/.test(String(ca.js.Code || '').trim())) return j({ ok: false, code: 'need_acc', error: 'Счёт учёта ' + String(ca.js.Code).trim() + ' — это счёт денег; выберите в строке счёт расчётов (для своих переводов — 3387)' });
        doc['СчетУчетаРасчетовСКонтрагентомБУ_Key'] = ak; doc['СчетУчетаРасчетовСКонтрагентомНУ_Key'] = guid(ca.js['СчетНУ_Key']) || ZERO;
        const side = S.dir === 'out' ? 'Дт' : 'Кт', ed = ca.js.ExtDimensionTypes || [];
        // ключи видов субконто в каждой базе свои — берём по имени предопределённого (Контрагенты, Договоры)
        const vt = await call(base, 'ChartOfCharacteristicTypes_ВидыСубконтоТиповые?$format=json&$select=Ref_Key,PredefinedDataName');
        const vk = (nm: string) => String(((vt.status === 200 ? vt.js.value || [] : []).find((x: any) => x.PredefinedDataName === nm) || {}).Ref_Key || '');
        const kCP = vk('Контрагенты') || SUB_CP, kCT = vk('Договоры') || SUB_CT;
        for (const pfx of ['БУ', 'НУ']) for (let i = 1; i <= 3; i++) {
          const tk = (ed[i - 1] || {}).ExtDimensionType_Key, nmF = 'Субконто' + side + pfx + i;
          const val = tk === kCP ? [cp.Ref_Key, 'StandardODATA.Catalog_Контрагенты'] : tk === kCT && contract ? [contract, 'StandardODATA.Catalog_ДоговорыКонтрагентов'] : ['', 'StandardODATA.Undefined'];
          doc[nmF] = val[0]; doc[nmF + '_Type'] = val[1];
        }
      } else {
        // образец с тем же счётом: контрагент и договор в субконто — свои
        const side = S.dir === 'out' ? 'Дт' : 'Кт';
        for (const pfx of ['БУ', 'НУ']) for (let i = 1; i <= 3; i++) { const nmF = 'Субконто' + side + pfx + i, ty = String(doc[nmF + '_Type'] || '');
          if (/Контрагенты$/.test(ty)) doc[nmF] = cp.Ref_Key; else if (/ДоговорыКонтрагентов$/.test(ty)) { if (contract) doc[nmF] = contract; else { doc[nmF] = ''; doc[nmF + '_Type'] = 'StandardODATA.Undefined'; } } }
      }
      // статья — и в шапке, и в строке: в форме 1С поле «Статья ДДС» у прочих операций берётся из строки (решение Жанны 30.11.2026)
      if (guid(fill.cf_key)) { doc['СтатьяДвиженияДенежныхСредств_Key'] = fill.cf_key; l['СтатьяДвиженияДенежныхСредств_Key'] = fill.cf_key; }
      else l['СтатьяДвиженияДенежныхСредств_Key'] = doc['СтатьяДвиженияДенежныхСредств_Key'] || ZERO;
    } else if (guid(fill.cf_key)) l['СтатьяДвиженияДенежныхСредств_Key'] = fill.cf_key;
    // к какому документу оплата: счёт на оплату или (если счёта нет) реализация / поступление
    const DT = ['СчетНаОплатуПокупателю', 'СчетНаОплатуПоставщика', 'РеализацияТоваровУслуг', 'ПоступлениеТоваровУслуг'], dtp = String(fill.doc_type || '');
    let paidFor = '';
    if (guid(fill.doc_key) && DT.includes(dtp) && !PROCH) {
      const g0 = await call(base, 'Document_' + dtp + "(guid'" + fill.doc_key + "')?$format=json&$select=Ref_Key,Number,Date,Контрагент_Key");
      if (g0.status !== 200 || !g0.js) return j({ ok: false, code: 'no_doc', error: 'Документ, к которому относится оплата, не найден в 1С' });
      if (g0.js['Контрагент_Key'] !== cp.Ref_Key) return j({ ok: false, code: 'no_doc', error: 'Выбранный документ расчётов — другого контрагента' });
      if (/^СчетНаОплату/.test(dtp)) l['СчетНаОплату_Key'] = fill.doc_key; else { l['Сделка'] = fill.doc_key; l['Сделка_Type'] = 'StandardODATA.Document_' + dtp; }
      // и в шапке «Документ-основание» (под назначением платежа) — тот же документ
      if ('ДокументОснование' in (tpl || hdr || {})) { doc['ДокументОснование'] = fill.doc_key; doc['ДокументОснование_Type'] = 'StandardODATA.Document_' + dtp; }
      paidFor = (/^СчетНаОплату/.test(dtp) ? 'счёт на оплату' : /^Реализация/.test(dtp) ? 'реализация' : 'поступление') + ' №' + String(g0.js.Number || '').replace(/^0+(?=\d)/, '') + ' от ' + String(g0.js.Date || '').slice(0, 10).split('-').reverse().join('.');
      doc['Комментарий'] = String(doc['Комментарий'] || '') + '; оплата по: ' + paidFor;
    }
    // одной оплатой — несколько счетов (решение Жанны 01.12.2026): по строке на каждый документ с его суммой, остаток — строкой без документа (аванс)
    const lines: any[] = [l];
    if (!PROCH && Array.isArray(fill.docs) && fill.docs.length > 1) {
      const list = fill.docs.slice(0, 20).map((x: any) => ({ key: guid(x && x.key), type: String(x && x.type || ''), sum: Math.round(Number(x && x.sum) * 100) / 100 }))
        .filter((x: any) => x.key && DT.includes(x.type) && x.sum > 0);
      const tot = Math.round(list.reduce((a: number, x: any) => a + x.sum, 0) * 100) / 100;
      if (list.length > 1 && tot <= sum + 0.005) {
        const names: string[] = [];
        for (const x of list) {
          const g1 = await call(base, 'Document_' + x.type + "(guid'" + x.key + "')?$format=json&$select=Number,Date,Контрагент_Key");
          if (g1.status !== 200 || !g1.js) return j({ ok: false, code: 'no_doc', error: 'Документ расчётов не найден в 1С' });
          if (g1.js['Контрагент_Key'] !== cp.Ref_Key) return j({ ok: false, code: 'no_doc', error: 'Один из документов расчётов — другого контрагента' });
          names.push('№' + String(g1.js.Number || '').replace(/^0+(?=\d)/, '') + ' от ' + String(g1.js.Date || '').slice(0, 10).split('-').reverse().join('.'));
        }
        const vat = Number(l['СуммаНДС']) || 0, part = (v: number) => Math.round(vat * v / sum * 100) / 100;
        lines.length = 0;
        list.forEach((x: any) => { const k: any = { ...l, 'СуммаПлатежа': x.sum, 'СуммаВзаиморасчетов': x.sum, 'СуммаНДС': part(x.sum), 'СчетНаОплату_Key': ZERO, 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined' };
          if (/^СчетНаОплату/.test(x.type)) k['СчетНаОплату_Key'] = x.key; else { k['Сделка'] = x.key; k['Сделка_Type'] = 'StandardODATA.Document_' + x.type; }
          lines.push(k); });
        const restSum = Math.round((sum - tot) * 100) / 100;
        if (restSum > 0.005) lines.push({ ...l, 'СуммаПлатежа': restSum, 'СуммаВзаиморасчетов': restSum, 'СуммаНДС': part(restSum), 'СчетНаОплату_Key': ZERO, 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined' });
        // копейки НДС — на последнюю строку, чтобы сумма НДС совпала с общей
        const vs = Math.round(lines.reduce((a, k) => a + Number(k['СуммаНДС'] || 0), 0) * 100) / 100; if (vat && Math.abs(vs - vat) > 0.001) lines[lines.length - 1]['СуммаНДС'] = Math.round((Number(lines[lines.length - 1]['СуммаНДС']) + vat - vs) * 100) / 100;
        lines.forEach((k, i) => { k.LineNumber = String(i + 1); });
        paidFor = (/^СчетНаОплату/.test(list[0].type) ? 'счета на оплату ' : 'документы ') + names.join(', ') + (restSum > 0.005 ? ' и аванс ' + restSum : '');
        doc['Комментарий'] = String(doc['Комментарий'] || '').replace(/; оплата по: [^;]*$/, '') + '; оплата по: ' + paidFor;
      }
    }
    doc['РасшифровкаПлатежа'] = lines;
    // автор и ответственный — пользователь «Робот» этой базы (из образца не копируем — там тот, кто делал образец)
    { const u = await call(base, 'Catalog_Пользователи?$format=json&$select=Ref_Key,Description,DeletionMark&$filter=' + q("substringof('Робот', Description) eq true and DeletionMark eq false"));
      const rb = u.status === 200 ? (u.js.value || []).find((x: any) => /^робот/i.test(String(x.Description || '').trim())) || (u.js.value || [])[0] : null;
      if (rb) { doc['Автор_Key'] = rb.Ref_Key; doc['Ответственный_Key'] = rb.Ref_Key; } }
    // 6) один POST, затем проверка GET
    const w = await call(base, S.set + '?$format=json', 'POST', doc);
    if (w.status !== 201 && w.status !== 200) return j({ ok: false, code: 'write', error: '1С не приняла документ: ' + (w.err || 'ошибка ' + w.status) });
    const key = w.js && w.js.Ref_Key; if (!key) return j({ ok: false, code: 'write', error: '1С не вернула ссылку на документ' });
    let postErr = '';
    if (p.post) { const ps = await call(base, S.set + "(guid'" + key + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) postErr = ps.err || 'ошибка ' + ps.status; }
    const g = await call(base, S.set + "(guid'" + key + "')?$format=json&$select=Ref_Key,Number,Date,Posted,СуммаДокумента");
    const r = g.js || {};
    // 7) оплата Kaspi QR: «Корректировка долга» — перенос задолженности (выданный аванс) с Kaspi Bank на продавца (решение Жанны 30.11.2026).
    //    Продавец — по названию из назначения платежа; нет в 1С — контрагент-заглушка «Контрагент Х — изменить» (заводится один раз). Договор продавца — основной, иначе любой, иначе «Без договора».
    //    Шапка: КонтрагентДебитор — с кого переносим, КонтрагентКредитор и ДоговорКонтрагента — на кого (так в базах ИП Садуова и ТОО URDABAYEV).
    let korr: any = null, korrErr = '';
    const shop = String(fill.korr_shop || '').replace(/\s+/g, ' ').trim().slice(0, 100);
    if (shop && op === 'ОплатаПоставщику' && S.dir === 'out') {
      try {
        const nz = (x: string) => String(x || '').toLowerCase().replace(/ё/g, 'е').replace(/(^|\s)(тоо|ип|ао|llp|ltd)(?=\s|$)/g, ' ').replace(/[^a-zа-я0-9]+/g, '');
        const tc = shop.toLowerCase().replace(/(^|\s)\S/g, (m) => m.toUpperCase()), vars = [...new Set([shop, tc, shop.toUpperCase(), shop.toLowerCase()])];
        const cs = await call(base, 'Catalog_Контрагенты?$format=json&$select=Ref_Key,Description,ОсновнойДоговорКонтрагента_Key,IsFolder&$filter=' + q('DeletionMark eq false and IsFolder eq false and (' + vars.map((v) => "substringof('" + v.replace(/'/g, "''") + "', Description) eq true").join(' or ') + ')'));
        const L = (cs.status === 200 ? cs.js.value || [] : []).filter((x: any) => x.Ref_Key !== cp.Ref_Key), key0 = nz(shop);
        let sc: any = L.find((x: any) => nz(x.Description) === key0) || L.find((x: any) => nz(x.Description).includes(key0)) || null;
        const km: string[] = [];
        // продавца нет в 1С — по названию его не заводим (кроме названия ничего нет): контрагент-заглушка «Контрагент Х — изменить», его видно в отчётах (решение Жанны 30.11.2026)
        if (!sc) {
          const xs = await call(base, 'Catalog_Контрагенты?$format=json&$select=Ref_Key,Description,ОсновнойДоговорКонтрагента_Key,IsFolder&$filter=' + q("DeletionMark eq false and IsFolder eq false and (Description eq 'Контрагент Х — изменить' or substringof('Контрагент Х', Description) eq true)"));
          const XL = xs.status === 200 ? xs.js.value || [] : [];
          sc = XL.find((x: any) => String(x.Description).trim() === 'Контрагент Х — изменить') || XL[0] || null;
          if (!sc) {
            const w0 = await call(base, 'Catalog_Контрагенты?$format=json', 'POST', { Description: 'Контрагент Х — изменить', 'НаименованиеПолное': 'Контрагент Х — изменить', 'ЮрФизЛицо': 'ЮрЛицо', 'Комментарий': 'Заглушка ESEP: продавцы из оплат Kaspi QR, которых нет в 1С; название продавца — в комментарии корректировки долга' });
            if ((w0.status !== 201 && w0.status !== 200) || !w0.js?.Ref_Key) throw new Error('1С не завела контрагента-заглушку «Контрагент Х — изменить»: ' + (w0.err || 'ошибка ' + w0.status));
            sc = { Ref_Key: w0.js.Ref_Key, Description: 'Контрагент Х — изменить', 'ОсновнойДоговорКонтрагента_Key': '' }; km.push('контрагент-заглушка «Контрагент Х — изменить» заведён');
            await call(base, "Catalog_Контрагенты(guid'" + sc.Ref_Key + "')?$format=json", 'PATCH', { 'ГоловнойКонтрагент_Key': sc.Ref_Key });
          }
          km.push('продавца «' + shop + '» в 1С нет — долг перенесён на «' + sc.Description + '»');
        }
        let sct = guid(sc['ОсновнойДоговорКонтрагента_Key']) && sc['ОсновнойДоговорКонтрагента_Key'] !== ZERO ? sc['ОсновнойДоговорКонтрагента_Key'] : '';
        if (!sct) { const cl = await call(base, 'Catalog_ДоговорыКонтрагентов?$format=json&$select=Ref_Key,Description&$filter=' + q("Owner_Key eq guid'" + sc.Ref_Key + "' and DeletionMark eq false")); sct = String(((cl.status === 200 ? cl.js.value || [] : [])[0] || {}).Ref_Key || ''); }
        if (!sct) {
          const nd: any = { Owner_Key: sc.Ref_Key, Description: 'Без договора', 'ВидДоговора': 'Прочее', 'Комментарий': MADE };
          if (acc.Owner) nd['Организация_Key'] = acc.Owner; if (doc['ВалютаДокумента_Key']) nd['ВалютаВзаиморасчетов_Key'] = doc['ВалютаДокумента_Key'];
          const w1 = await call(base, 'Catalog_ДоговорыКонтрагентов?$format=json', 'POST', nd);
          if ((w1.status !== 201 && w1.status !== 200) || !w1.js?.Ref_Key) throw new Error('1С не создала договор продавцу: ' + (w1.err || 'ошибка ' + w1.status));
          sct = w1.js.Ref_Key; km.push('договор «Без договора» создан');
        }
        // счёт задолженности — счёт авансов из оплаты (выданный аванс, 1710), иначе 1710 по плану счетов
        const ak = guid(l['СчетУчетаРасчетовПоАвансам_Key']) && l['СчетУчетаРасчетовПоАвансам_Key'] !== ZERO ? l['СчетУчетаРасчетовПоАвансам_Key'] : await chart('1710');
        if (!ak) throw new Error('в плане счетов 1С не найден счёт 1710');
        const an = await call(base, "ChartOfAccounts_Типовой(guid'" + ak + "')?$format=json&$select=СчетНУ_Key"), nu = guid((an.js || {})['СчетНУ_Key']) || ZERO;
        // уже есть такая корректировка в этот день (тот же Kaspi → тот же продавец, та же сумма) — второй раз не создаём
        const dk = await call(base, 'Document_КорректировкаДолга?$format=json&$select=Ref_Key,Number,СуммыДолга&$filter=' + q("Date ge datetime'" + date + "T00:00:00' and Date le datetime'" + date + "T23:59:59' and DeletionMark eq false and ВидОперации eq 'ПереносЗадолженности' and КонтрагентДебитор_Key eq guid'" + cp.Ref_Key + "' and КонтрагентКредитор_Key eq guid'" + sc.Ref_Key + "'"));
        const dup2 = (dk.status === 200 ? dk.js.value || [] : []).find((x: any) => (x['СуммыДолга'] || []).some((y: any) => Math.abs(Number(y['Сумма']) - sum) < 0.005));
        if (dup2) korr = { key: dup2.Ref_Key, number: String(dup2.Number || '').replace(/^0+/, ''), posted: true, shop: sc.Description, made: ['уже была в 1С'] };
        else {
          const t1 = await call(base, 'Document_КорректировкаДолга?$format=json&$top=1&$orderby=' + q('Date desc') + '&$select=ПодразделениеОрганизации_Key,ВидУчетаНУ_Key&$filter=' + q('Posted eq true and DeletionMark eq false'));
          const tk = t1.status === 200 ? (t1.js.value || [])[0] || {} : {};
          const kd: any = { Date: date + 'T' + tmOp, Posted: false, DeletionMark: false, 'ВидОперации': 'ПереносЗадолженности', 'Организация_Key': acc.Owner, 'ВалютаДокумента_Key': doc['ВалютаДокумента_Key'] || acc['ВалютаДенежныхСредств_Key'],
            'КурсДокумента': 1, 'КратностьДокумента': '1', 'КонтрагентДебитор_Key': cp.Ref_Key, 'КонтрагентКредитор_Key': sc.Ref_Key, 'ДоговорКонтрагента_Key': sct, 'ИспользоватьВспомогательныйСчет': false, 'РучнаяКорректировка': false,
            'УчитыватьКПН': doc['УчитыватьКПН'] !== false, 'СчетДт_Key': ak, 'СчетКт_Key': ak, 'СчетДтНУ_Key': nu, 'СчетКтНУ_Key': nu,
            'Комментарий': (MADE + ': оплата Kaspi QR в «' + shop + '» (платёжное поручение №' + String(r.Number || '').replace(/^0+/, '') + ') — перенос аванса с «' + cp.Description + '» на продавца' + (sc.Description !== shop && nz(sc.Description) !== key0 ? ' «' + shop + '» (в 1С его нет — заглушка «' + sc.Description + '»)' : '')).slice(0, 300) };
          const vu = doc['ВидУчетаНУ_Key'] || tk['ВидУчетаНУ_Key']; if (guid(vu)) kd['ВидУчетаНУ_Key'] = vu;
          if (guid(tk['ПодразделениеОрганизации_Key'])) kd['ПодразделениеОрганизации_Key'] = tk['ПодразделениеОрганизации_Key'];
          for (const sd of ['Дт', 'Кт']) {
            kd['Субконто' + sd + '1'] = ZERO; kd['Субконто' + sd + '1_Type'] = 'StandardODATA.Catalog_Контрагенты';
            kd['Субконто' + sd + '2'] = ZERO; kd['Субконто' + sd + '2_Type'] = 'StandardODATA.Catalog_ДоговорыКонтрагентов';
            kd['Субконто' + sd + '3'] = ''; kd['Субконто' + sd + '3_Type'] = 'StandardODATA.Undefined';
            for (let i = 1; i <= 3; i++) { kd['Субконто' + sd + 'НУ' + i] = ''; kd['Субконто' + sd + 'НУ' + i + '_Type'] = 'StandardODATA.Undefined'; }
          }
          kd['СуммыДолга'] = [{ LineNumber: '1', 'ДоговорКонтрагента_Key': contract || ZERO, 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined', 'Сумма': sum, 'СуммаВзаиморасчетов': sum, 'КурсВзаиморасчетов': 1, 'КратностьВзаиморасчетов': '1', 'СчетУчетаРасчетов_Key': ak, 'ВидЗадолженности': 'Дебиторская', 'СуммаНУ': 0 }];
          if (doc['Автор_Key']) { kd['Автор_Key'] = doc['Автор_Key']; kd['Ответственный_Key'] = doc['Ответственный_Key']; }
          const wk = await call(base, 'Document_КорректировкаДолга?$format=json', 'POST', kd);
          if ((wk.status !== 201 && wk.status !== 200) || !wk.js?.Ref_Key) throw new Error('1С не приняла корректировку долга: ' + (wk.err || 'ошибка ' + wk.status) + (km.length ? ' (' + km.join(', ') + ')' : ''));
          const kk = wk.js.Ref_Key; let kpe = '';
          if (p.post) { const ps = await call(base, "Document_КорректировкаДолга(guid'" + kk + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) kpe = ps.err || 'ошибка ' + ps.status; }
          const gk = await call(base, "Document_КорректировкаДолга(guid'" + kk + "')?$format=json&$select=Number,Posted");
          korr = { key: kk, number: String((gk.js || {}).Number || '').replace(/^0+/, ''), posted: !!(gk.js || {}).Posted, shop: sc.Description, made: km, post_error: kpe };
          if (kpe) korrErr = 'корректировка №' + korr.number + ' создана, но не проведена: ' + kpe;
        }
      } catch (e) { korrErr = String((e as Error).message ?? e); }
    }
    // 8) продажи Kaspi (эквайринг): «Оплата от покупателя платёжной картой» на ту же сумму, дату и время операции (решение Жанны 30.11.2026).
    //    Только по образцу — последняя проведённая такая оплата с этим эквайрером: покупатель, договоры, вид оплаты, счета, статья — как в ней
    let card: any = null, cardErr = '';
    if (fill.card && op === 'ОплатаПокупателя' && S.dir === 'in') {
      try {
        const CS = 'Document_ОплатаОтПокупателяПлатежнойКартой', tm = tmOp;
        const dc = await call(base, CS + '?$format=json&$select=Ref_Key,Number&$filter=' + q("Date ge datetime'" + date + "T00:00:00' and Date le datetime'" + date + "T23:59:59' and DeletionMark eq false and СуммаДокумента eq " + sum));
        const dc0 = dc.status === 200 ? (dc.js.value || [])[0] : null;
        if (dc0) card = { key: dc0.Ref_Key, number: String(dc0.Number || '').replace(/^0+/, ''), posted: true, made: ['уже была в 1С'] };
        else {
          const tq2 = (f2: string) => CS + '?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and ВидОперации eq 'ОплатаПокупателя'" + f2);
          let t2 = await call(base, tq2(" and Эквайрер_Key eq guid'" + cp.Ref_Key + "'")); if (t2.status === 200 && !(t2.js.value || []).length) t2 = await call(base, tq2(''));
          const tp2 = t2.status === 200 ? (t2.js.value || [])[0] : null;
          if (!tp2) throw new Error('в 1С ещё нет ни одной проведённой «Оплаты от покупателя платёжной картой» — создайте первую вручную, следующие робот сделает по её образцу');
          const cd2: any = {};
          for (const [k2, v2] of Object.entries(tp2)) { if (k2.includes('@') || ['Ref_Key', 'DataVersion', 'Number', 'Posted', 'DeletionMark', 'Автор_Key', 'Ответственный_Key'].includes(k2)) continue; cd2[k2] = v2; }
          const ln: any = { ...(((tp2['РасшифровкаПлатежа'] || [])[0]) || {}) }; delete ln.Ref_Key; Object.keys(ln).forEach((k2) => { if (k2.includes('@')) delete ln[k2]; });
          const os2 = Number(ln['СуммаПлатежа']) || 0, ov2 = Number(ln['СуммаНДС']) || 0;
          Object.assign(ln, { LineNumber: '1', 'СуммаПлатежа': sum, 'СуммаВзаиморасчетов': sum, 'СуммаНДС': os2 && ov2 ? Math.round(sum * ov2 / os2 * 100) / 100 : 0, 'Сделка': '', 'Сделка_Type': 'StandardODATA.Undefined', 'СчетНаОплату_Key': ZERO });
          Object.assign(cd2, { Date: date + 'T' + tm, Posted: false, DeletionMark: false, 'СуммаДокумента': sum, 'ДокументОснование': '', 'ДокументОснование_Type': 'StandardODATA.Undefined', 'РасшифровкаПлатежа': [ln],
            'Комментарий': (MADE + ': ' + String(row.purpose || '').replace(/\s+/g, ' ').trim() + ' (поступление на счёт — платёжный документ №' + String(r.Number || '').replace(/^0+/, '') + ')').slice(0, 300) });
          if (doc['Автор_Key']) { cd2['Автор_Key'] = doc['Автор_Key']; cd2['Ответственный_Key'] = doc['Ответственный_Key']; }
          const w3 = await call(base, CS + '?$format=json', 'POST', cd2);
          if ((w3.status !== 201 && w3.status !== 200) || !w3.js?.Ref_Key) throw new Error('1С не приняла оплату платёжной картой: ' + (w3.err || 'ошибка ' + w3.status));
          const ck = w3.js.Ref_Key; let cpe = '';
          if (p.post) { const ps = await call(base, CS + "(guid'" + ck + "')/Post?PostingModeOperational=false", 'POST'); if (ps.status !== 200) cpe = ps.err || 'ошибка ' + ps.status; }
          const gc = await call(base, CS + "(guid'" + ck + "')?$format=json&$select=Number,Posted");
          card = { key: ck, number: String((gc.js || {}).Number || '').replace(/^0+/, ''), posted: !!(gc.js || {}).Posted, template: String(tp2.Number || '').replace(/^0+/, ''), post_error: cpe };
          if (cpe) cardErr = 'оплата картой №' + card.number + ' создана, но не проведена: ' + cpe;
        }
      } catch (e) { cardErr = String((e as Error).message ?? e); }
    }
    return j({ ok: true, key, ot: S.set.replace('Document_', ''), type: S.name, number: String(r.Number || '').replace(/^0+/, ''), posted: !!r.Posted, sum: r['СуммаДокумента'], template: tpl ? String(tpl.Number || '').replace(/^0+/, '') : '', own_template: own, built, paid_for: paidFor, made, cp: cp.Description, cp_key: cp.Ref_Key, contract_key: contract, post_error: postErr, by: who, korr, korr_error: korrErr, card, card_error: cardErr });
  } catch (e) {
    return j({ ok: false, error: String((e as Error).message ?? e) }, 200);
  }
}));
