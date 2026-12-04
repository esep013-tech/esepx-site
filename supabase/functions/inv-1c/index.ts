// Робот «Счета поставщиков»: счёт на оплату от поставщика → «Счёт на оплату поставщика» в 1С, по нему платёжное поручение исходящее и доверенность.
// verify_jwt выключен: доступ проверяется внутри — по роли в фирме (решение Жанны 03.12.2026): сверка и печать — firm_can(…, 'inv_view'), запись — bank_can_write.
// Действия:
//   Обычный счёт из 1С кабинет разбирает сам, в браузере (cabinet/inv.js); ИИ — только если счёт нестандартный и разобрать не вышло.
//   read  { text }  — разбор текста счёта ИИ. Текст приходит из браузера уже без реквизитов: БИН, ИИК, БИК, телефоны и почта заменены
//                     метками [БИН1], [ИИК1]… (правило: номера счетов, телефоны и почту в ИИ не передавать). Здесь — вторая проверка.
//                     Сканы и фото кабинет не принимает (ИИ увидел бы реквизиты).
//                     Выключатель private.settings ai_inv_read (по умолчанию 'false' — решение Жанны 04.12.2026, пока нет модели в РК): выключен — read отказывает (ai_off).
//                     Вызов модели — _shared/llm.ts (журнал ai_log).
//   match { company_id, bin, name, iik, contract_no, number, date, items:[{name, unit, service}] } — только GET: поставщик по БИН, договоры,
//                     нет ли уже такого счёта, 5 ближайших позиций номенклатуры, заглушки «ТМЦ на сумму» и «Услуга на сумму», кому доверенность, счета фирмы.
//   write { company_id, inv, bin, name, iik, bik, cp_key, contract_key, contract_no, contract_date, items:[{key|'stub'|'stub_s', name, unit, qty, price, sum, service}],
//           make:{ pp, poa }, acc_key, person_key, days, inv_key? } — запись: (поставщик, договор, заглушка — что надо создать) → счёт → платёжка → доверенность.
//   nom   { company_id, fields:{ name, full, parent, kind, ngroup, unit, rate, service } } — новая карточка номенклатуры по анкете (один POST).
//           Каждый POST один раз; не получилось — остановка с причиной и списком того, что уже создано. Документы не проводятся.
// Ничего из счёта в базе кабинета не хранится — после работы кабинет очищает экран.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { llmChat, serverSetting } from '../_shared/llm.ts';
import { featureOff, FEATURE_OFF_TEXT } from '../_shared/feature_off.ts';
import { withVolume } from '../_shared/pay_volume.ts';

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-server-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const USER = Deno.env.get('ONEC_USER') || '', PASS = Deno.env.get('ONEC_PASSWORD') || '';
const MADE = 'Создано роботом ESEP из счёта поставщика';
// заглушки (решение Жанны 21.11.2026): товары — «ТМЦ на сумму», работы и услуги — «Услуга на сумму»
const STUB = 'ТМЦ на сумму', STUB_S = 'Услуга на сумму';
const ZERO = '00000000-0000-0000-0000-000000000000';
const SUB_CP = '25d9067b-0d96-4f0d-a5fd-12d29fba60b8', SUB_CT = '9cb2d824-2779-426d-9e06-76c73f8cff50';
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
const guid = (x: unknown) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(x || '')) ? String(x) : '';
const okW = (w: any) => (w.status === 201 || w.status === 200) && w.js?.Ref_Key;
const r2 = (x: number) => Math.round((Number(x) || 0) * 100) / 100;
const norm = (s: string) => String(s || '').toLowerCase().replace(/ё/g, 'е').replace(/["'«»“”„()\[\],.;:!?*№#+]/g, ' ').replace(/\s+/g, ' ').trim();
const tri = (s: string) => { const t = '  ' + s + ' ', m = new Set<string>(); for (let i = 0; i < t.length - 2; i++) m.add(t.slice(i, i + 3)); return m; };
function sim(a: string, b: string) {
  const A = norm(a), B = norm(b); if (!A || !B) return 0; if (A === B) return 1;
  const ta = new Set(A.split(' ')), tb = new Set(B.split(' ')); let c = 0; ta.forEach((x) => { if (tb.has(x)) c++; });
  const ga = tri(A), gb = tri(B); let g = 0; ga.forEach((x) => { if (gb.has(x)) g++; });
  return 0.55 * (2 * c / (ta.size + tb.size)) + 0.45 * (2 * g / (ga.size + gb.size));
}
const MONTHS = ['января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря'];
const dLong = (d: string) => { const [y, m, dd] = d.split('-'); return dd + ' ' + MONTHS[Number(m) - 1] + ' ' + y + ' г.'; };
const dShort = (d: string) => d ? d.split('-').reverse().join('.') : '';
const tg = (x: number) => { const [a, b] = r2(x).toFixed(2).split('.'); return a.replace(/\B(?=(\d{3})+(?!\d))/g, ' ') + '-' + b; };   // 23 374-00
const today = () => new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);   // Казахстан, UTC+5
const addDays = (d: string, n: number) => new Date(Date.parse(d + 'T00:00:00Z') + n * 86400e3).toISOString().slice(0, 10);
// вторая проверка перед ИИ: всё, что похоже на ИИК, БИК, БИН/ИИН, телефон или почту, — заменяем меткой
const mask = (t: string) => String(t || '')
  .replace(/KZ\s?\d{2}(?:\s?[0-9A-Z]){16}/gi, '[ИИК]').replace(/\b[A-Z]{4}KZ[A-Z0-9]{2}(?:[A-Z0-9]{3})?\b/g, '[БИК]')
  .replace(/[\w.+-]+@[\w-]+\.[\w.]+/g, '[ПОЧТА]').replace(/(?:\+7|8)[\s(-]*\d{3}[\s)-]*\d{3}[\s-]*\d{2}[\s-]*\d{2}/g, '[ТЕЛ]')
  .replace(/(?<!\d)\d{12}(?!\d)/g, '[БИН]');

const PROMPT = `Ты читаешь текст счёта на оплату от поставщика (Казахстан). Реквизиты в тексте заменены метками ([БИН1], [ИИК1], [БИК1] и т.п.) — так и должно быть.
Верни ТОЛЬКО JSON такого вида:
{"number":"номер счёта","date":"ГГГГ-ММ-ДД","supplier":"название поставщика как в счёте","supplier_bin":"метка БИН поставщика, например [БИН1], или пусто","supplier_iik":"метка ИИК поставщика (бенефициара) или пусто","supplier_bik":"метка БИК банка поставщика или пусто","buyer_bin":"метка БИН покупателя или пусто","contract_no":"номер договора, если указан, иначе пусто","contract_date":"ГГГГ-ММ-ДД или пусто","knp":"КНП, если указан, иначе пусто","vat_rate":число (16, 12, 0) или null если без НДС,"vat_included":true/false,"vat_sum":число или null,"total":число — итог к оплате,"items":[{"name":"наименование как в счёте","unit":"ед. изм. как в счёте","qty":число,"price":число,"sum":число,"service":true если это работа или услуга}]}
Числа — без пробелов, точка как разделитель. Ничего не выдумывай: чего нет в тексте — пусто или null. Позиции — все строки таблицы товаров, без строк «Итого», «НДС», «Всего».`;

// вызов ИИ — через общую точку _shared/llm.ts (журнал «Журнал ИИ», выбор модели)
async function ai(adm: any, uid: string | null, text: string) {
  const r = await llmChat({ adm, fn: 'inv-1c', user_id: uid, system: PROMPT, messages: [{ role: 'user', content: text.slice(0, 30000) }], json: true, temperature: 0 });
  if (!r.ok) throw new Error('ИИ не прочитал счёт: ' + (r.error || 'нет ответа'));
  try { return JSON.parse(r.text || '{}'); } catch { throw new Error('ИИ не прочитал счёт: ИИ вернул не JSON'); }
}

// объём по предоплате (ответ Жанны 21): записанный счёт поставщика = 1; остаток оплаченной ступени месяца проверяется до записи в 1С (_shared/pay_volume.ts)
// повторный write по тому же счёту поставщика (дописать платёжку или доверенность, загрузить заново) не считается в любой месяц: ключ — БИН поставщика, номер и дата счёта.
// Считается при записи (решение Жанны 23 — момент выбран здесь): счёт разбирается в браузере, сервер видит только запись в 1С — польза клиента.
Deno.serve(withVolume('inv', (p) => p.action === 'write' ? { company: String(p.company_id || ''), qty: 1,
    key: String(p.inv?.number || '').trim() ? 'inv:' + String(p.bin || '').replace(/\D/g, '') + ':' + String(p.inv.number).trim().toLowerCase().slice(0, 60) + ':' + String(p.inv?.date || '').slice(0, 10) : null } : null,
  async (u, c) => !!(await u.rpc('bank_can_write', { p_company: c })).data, (r) => !!r?.ok, async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const url = Deno.env.get('SUPABASE_URL')!, sbSrv = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    const sbUser = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const p = await req.json().catch(() => ({} as any)), act = String(p.action || '');
    // служебный ключ сервера — только для проверки подбора (match, только чтение); всё остальное — от вошедшего администратора
    const skey = req.headers.get('x-server-key') || ''; let srv = false;
    if (skey && (act === 'match' || act === 'meta')) { const { data: ok } = await sbSrv.rpc('server_robot_key_ok', { p_key: skey }); if (!ok) return j({ ok: false, error: 'Нет доступа' }, 401); srv = true; }
    if (!srv && await featureOff(sbSrv, 'inv_upload')) return j({ ok: false, code: 'feature_off', error: FEATURE_OFF_TEXT });   // srv — только после проверки ключа; «Управление → Роботы и функции»
    const { data: u } = srv ? { data: { user: { email: 'сервер' } } } as any : await sbUser.auth.getUser(); if (!u || !u.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
    // доступ: администратор ESEP или роль хотя бы в одной фирме, которой положены «Счета от поставщиков»; по фирме — ниже
    if (!srv) { const { data: ok } = await sbUser.rpc('my_can_any', { p_action: 'inv_view' }); if (!ok) return j({ ok: false, error: 'У вашей роли нет доступа к «Счетам от поставщиков»' }, 403); }

    if (act === 'read') {
      // решение Жанны 04.12.2026: пока нет модели в РК, нестандартные счета ИИ не читает (private.settings ai_inv_read, по умолчанию 'false')
      if ((await serverSetting(sbSrv, 'ai_inv_read', 'false')) !== 'true') return j({ ok: false, ai_off: true, error: 'Нестандартные счета пока не читаются автоматически: загрузите счёт PDF из 1С или другой учётной программы либо внесите счёт в 1С вручную.' });
      const t = mask(String(p.text || '')); if (t.replace(/\s/g, '').length < 40) return j({ ok: false, error: 'В файле почти нет текста — похоже на скан. Пришлите счёт PDF из программы, Excel или Word.' });
      const x = await ai(sbSrv, srv ? null : (u.user.id || null), t);
      const items = (Array.isArray(x.items) ? x.items : []).map((i: any) => ({ name: String(i.name || '').trim().slice(0, 300), unit: String(i.unit || '').trim().slice(0, 20), qty: Number(i.qty) || 0, price: r2(i.price), sum: r2(i.sum), service: !!i.service })).filter((i: any) => i.name);
      return j({ ok: true, inv: { number: String(x.number || '').trim().slice(0, 30), date: /^\d{4}-\d{2}-\d{2}$/.test(String(x.date)) ? x.date : '', supplier: String(x.supplier || '').trim().slice(0, 200), supplier_bin: String(x.supplier_bin || ''), supplier_iik: String(x.supplier_iik || ''), supplier_bik: String(x.supplier_bik || ''), buyer_bin: String(x.buyer_bin || ''), contract_no: String(x.contract_no || '').trim().slice(0, 50), contract_date: /^\d{4}-\d{2}-\d{2}$/.test(String(x.contract_date)) ? x.contract_date : '', knp: String(x.knp || '').replace(/\D/g, '').slice(0, 3), vat_rate: x.vat_rate == null ? null : Number(x.vat_rate), vat_included: x.vat_included !== false, vat_sum: x.vat_sum == null ? null : r2(x.vat_sum), total: r2(x.total), items } });
    }

    const id = String(p.company_id || '');
    if (!/^[0-9a-f-]{36}$/i.test(id)) return j({ ok: false, error: 'Не указана фирма' }, 400);
    // сверка с 1С и печать (только чтение) — по роли inv_view (сопровождение тоже); остальное пишет в 1С — bank_can_write
    const ro = act === 'match' || act === 'docprint';
    let can = srv;
    if (!can && ro) { const { data } = await sbUser.rpc('firm_can', { p_company: id, p_action: 'inv_view' }); can = !!data; }
    if (!can) { const { data } = await sbUser.rpc('bank_can_write', { p_company: id }); can = !!data; }
    if (!can) return j({ ok: false, error: ro ? 'У вашей роли в этой фирме нет доступа к «Счетам от поставщиков»' : 'Записывать в 1С могут владелец, главный бухгалтер и оператор 1С' }, 403);
    const { data: f } = await sbSrv.from('companies').select('id,name,full_name,bin,onec_url,vat_payer').eq('id', id).maybeSingle();
    if (!f || !f.onec_url) return j({ ok: false, error: 'У фирмы не указан адрес 1С' });
    if (!USER)   // пароль может быть пустым (тестовая 1С)
    return j({ ok: false, error: 'Логин и пароль 1С не заданы в секретах кабинета' });
    const base = f.onec_url as string, bin = String(p.bin || '').replace(/\D/g, '');
    const get = async (path: string) => { const r = await call(base, path); if (r.status !== 200) throw new Error('1С: ' + (r.err || 'ошибка ' + r.status)); return r.js; };
    const list = async (path: string) => ((await get(path)).value || []) as any[];
    const cpByBin = async () => bin.length === 12 ? (await list('Catalog_Контрагенты?$format=json&$select=Ref_Key,Description,НаименованиеПолное,ОсновнойДоговорКонтрагента_Key&$filter=' + q("ИдентификационныйКодЛичности eq '" + bin + "' and DeletionMark eq false")))[0] || null : null;
    const tplInv = async () => (await list('Document_СчетНаОплатуПоставщика?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q('DeletionMark eq false')))[0] || null;
    const firmAccs = async (org: string) => org ? await list('Catalog_БанковскиеСчета?$format=json&$select=Ref_Key,НомерСчета,Description,Банк_Key,ВалютаДенежныхСредств_Key&$filter=' + q("Owner eq cast(guid'" + org + "', 'Catalog_Организации') and DeletionMark eq false")) : [];
    const orgKey = async (tpl: any) => tpl?.['Организация_Key'] || ((await list('Catalog_Организации?$format=json&$top=1&$select=Ref_Key&$filter=' + q('DeletionMark eq false')))[0] || {}).Ref_Key || '';
    const contractsOf = async (ck: string) => (await list('Catalog_ДоговорыКонтрагентов?$format=json&$select=Ref_Key,Description,НомерДоговора,ДатаДоговора,ВидДоговора&$filter=' + q("Owner_Key eq guid'" + ck + "' and DeletionMark eq false and IsFolder eq false"))).map((c: any) => ({ key: c.Ref_Key, name: c.Description, no: String(c['НомерДоговора'] || '').trim(), kind: c['ВидДоговора'] }));
    const pickContract = (cs: any[], no: string, main: string) => {
      const n = norm(no); const hit = n ? cs.find((c) => norm(c.no) === n || norm(c.name).includes(n)) : null;
      if (hit) return hit.key; if (n) return '';   // номер в счёте есть, а такого договора в 1С нет — предложим создать
      return main && cs.some((c) => c.key === main) ? main : (cs.find((c) => c.kind === 'СПоставщиком') || cs[0] || {}).key || '';
    };

    // служебное: какие наборы есть в OData этой базы (поиск по части имени) — только чтение
    // фирма — плательщик НДС? По профилю в кабинете, иначе — по прошлому счёту поставщика в 1С
    const firmVatOf = (tpl: any) => f.vat_payer === true ? true : f.vat_payer === false ? false : tpl ? tpl['УчитыватьНДС'] !== false : true;
    const peopleOf = async (org: string) => {
      const out: any[] = [], seen = new Set<string>(), add = (k: string, name: string, iin: string, kind: string, note = '') => { if (!guid(k) || k === ZERO || seen.has(k)) return; seen.add(k); out.push({ key: k, name: String(name || '').trim(), iin: iin || '', kind, note }); };
      const fl = async (k: string) => (await call(base, "Catalog_ФизическиеЛица(guid'" + k + "')?$format=json&$select=Ref_Key,Description,ИдентификационныйКодЛичности")).js || {};
      const og = org ? (await call(base, "Catalog_Организации(guid'" + org + "')?$format=json&$select=ЮрФизЛицо,ИндивидуальныйПредприниматель_Key")).js || {} : {};
      if (guid(og['ИндивидуальныйПредприниматель_Key']) && og['ИндивидуальныйПредприниматель_Key'] !== ZERO) { const x = await fl(og['ИндивидуальныйПредприниматель_Key']); add(x.Ref_Key, x.Description, x['ИдентификационныйКодЛичности'], 'ip'); }
      const td = today();
      const emps = org ? await list('Catalog_СотрудникиОрганизаций?$format=json&$select=Физлицо_Key,Description,ДатаУвольнения,Актуальность&$filter=' + q("Организация_Key eq guid'" + org + "' and DeletionMark eq false and IsFolder eq false")).catch(() => []) : [];
      for (const e of emps) { const out0 = String(e['ДатаУвольнения'] || '').slice(0, 10); if (out0 > '0001-01-01' && out0 < td) continue; const x = await fl(e['Физлицо_Key']); add(x.Ref_Key, x.Description || e.Description, x['ИдентификационныйКодЛичности'], 'emp'); }
      const poas = await list('Document_Доверенность?$format=json&$top=30&$orderby=' + q('Date desc') + '&$select=ФизЛицо_Key&$filter=' + q('DeletionMark eq false'));
      for (const k of [...new Set(poas.map((x: any) => x['ФизЛицо_Key']))].slice(0, 10) as string[]) { if (seen.has(k)) continue; const x = await fl(k); add(x.Ref_Key, x.Description, x['ИдентификационныйКодЛичности'], 'recent'); }
      (await list('Catalog_ФизическиеЛица?$format=json&$top=300&$select=Ref_Key,Description,ИдентификационныйКодЛичности&$filter=' + q('IsFolder eq false and DeletionMark eq false'))).forEach((x: any) => add(x.Ref_Key, x.Description, x['ИдентификационныйКодЛичности'], 'other'));
      return out;
    };
    // удостоверения: регистр паспортных данных, если он опубликован в OData этой базы; иначе — пусто (вводят в кабинете)
    const idsOf = async (keys: string[]) => {
      // название регистра в разных редакциях разное — пробуем по очереди (нужен тот, что опубликован в OData базы)
      let r: any = null;
      for (const nm of ['InformationRegister_ПаспортныеДанныеФизЛиц', 'InformationRegister_ДокументыФизическихЛиц', 'InformationRegister_ПаспортныеДанныеФизическихЛиц', 'InformationRegister_УдостоверенияЛичностиФизЛиц']) {
        r = await call(base, nm + '?$format=json&$top=2000&$orderby=' + q('Period desc')); if (r.status === 200) break;
      }
      if (!r || r.status !== 200) return { reg: false, by: {} };
      // вид документа — ссылкой на справочник «Документы, удостоверяющие личность»
      const kinds: Record<string, string> = {}; { const kc = await call(base, 'Catalog_ДокументыУдостоверяющиеЛичность?$format=json&$select=Ref_Key,Description'); if (kc.status === 200) (kc.js.value || []).forEach((x: any) => (kinds[x.Ref_Key] = x.Description)); }
      const by: Record<string, any> = {}; (r.js.value || []).forEach((x: any) => { const k = x['ФизЛицо_Key'] || x['ФизическоеЛицо_Key'] || x['Физлицо_Key']; if (!k || by[k] || !keys.includes(k)) return;
        const pick = (re: RegExp) => { const f0 = Object.keys(x).find((n) => re.test(n) && !/_Type$/.test(n)); return f0 ? x[f0] : ''; };
        const vk = pick(/^(ДокументВид|ВидДокумента)_Key$/);
        by[k] = { kind: String(kinds[vk] || pick(/^ДокументВид$|^ВидДокумента$/) || ''), number: String(pick(/ДокументНомер|^Номер$/) || '').trim(), series: String(pick(/ДокументСерия|^Серия$/) || '').trim(), date: String(pick(/ДокументДатаВыдачи|^ДатаВыдачи$/) || '').slice(0, 10), by: String(pick(/ДокументКемВыдан|^КемВыдан$/) || '').trim(), until: String(pick(/СрокДействия|ДействителенДо/) || '').slice(0, 10) }; });
      return { reg: true, by };
    };
    // новое физлицо (анкета): по ИИН сначала ищем, нет — создаём
    if (act === 'person') {
      const x = p.fields || {}, iin = String(x.iin || '').replace(/\D/g, ''), name = String(x.name || '').replace(/\s+/g, ' ').trim();
      if (name.split(' ').length < 2) return j({ ok: false, error: 'Укажите фамилию и имя' });
      if (iin.length !== 12) return j({ ok: false, error: 'ИИН — 12 цифр' });
      const ex = (await list('Catalog_ФизическиеЛица?$format=json&$top=1&$select=Ref_Key,Description&$filter=' + q("ИдентификационныйКодЛичности eq '" + iin + "' and DeletionMark eq false")))[0];
      if (ex) return j({ ok: true, key: ex.Ref_Key, name: ex.Description, iin, existed: true });
      const nf: any = { Description: name.slice(0, 100), 'ИдентификационныйКодЛичности': iin, 'Комментарий': 'Создано роботом ESEP для доверенности — ' + (u.user.email || '') };
      if (/^\d{4}-\d{2}-\d{2}$/.test(String(x.birth))) nf['ДатаРождения'] = x.birth + 'T00:00:00'; if (x.sex === 'Мужской' || x.sex === 'Женский') nf['Пол'] = x.sex;
      const w = await call(base, 'Catalog_ФизическиеЛица?$format=json', 'POST', nf);
      if (!okW(w)) return j({ ok: false, error: '1С не создала физлицо: ' + (w.err || 'ошибка ' + w.status) });
      return j({ ok: true, key: w.js.Ref_Key, name: nf.Description, iin, created: true });
    }
    // уже есть платёжка / доверенность по этому счёту: по основанию (счёт в 1С) или по поставщику и номеру счёта в тексте
    // (доверенности и платёжки, сделанные в 1С вручную, часто без основания — «Счет на оплату от поставщика №65 от 19 ноября 2026 г.»)
    const numRe = (n: string) => new RegExp('№\\s*' + n.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '(?![0-9A-Za-zА-Яа-я])', 'i');
    const existing = async (cpKey: string, invKey: string, num: string, year: string, del = false) => {
      const DM = 'DeletionMark eq ' + (del ? 'true' : 'false');
      // linked — у документа уже есть основание (счёт); нет — после записи счёта робот пропишет его основанием
      const one = (x: any, b: string) => x ? { key: x.Ref_Key, number: String(x.Number).replace(/^0+/, ''), date: String(x.Date).slice(0, 10), linked: !!guid(x[b]) && x[b] !== ZERO, posted: !!x.Posted } : null;
      let pp: any = null, poa: any = null;
      if (invKey) {
        pp = (await list('Document_ПлатежноеПоручениеИсходящее?$format=json&$top=1&$select=Ref_Key,Number,Date,Posted,ДокументОснование&$filter=' + q(DM + " and ДокументОснование eq cast(guid'" + invKey + "', 'Document_СчетНаОплатуПоставщика')")))[0] || null;
        poa = (await list('Document_Доверенность?$format=json&$top=1&$select=Ref_Key,Number,Date,Posted,ДокументОснование_Key&$filter=' + q(DM + " and ДокументОснование_Key eq guid'" + invKey + "'")))[0] || null;
      }
      if (cpKey && num) {
        const nq = num.replace(/'/g, "''"), re = numRe(num);
        if (!pp) pp = (await list('Document_ПлатежноеПоручениеИсходящее?$format=json&$top=20&$select=Ref_Key,Number,Date,Posted,ДокументОснование,НазначениеПлатежа&$filter=' + q(DM + " and Контрагент_Key eq guid'" + cpKey + "' and substringof('" + nq + "', НазначениеПлатежа)")))
          .find((x: any) => re.test(x['НазначениеПлатежа'] || '') && (!year || String(x['НазначениеПлатежа']).includes(year) || String(x.Date).startsWith(year))) || null;
        if (!poa) poa = (await list('Document_Доверенность?$format=json&$top=20&$select=Ref_Key,Number,Date,Posted,ДокументОснование_Key,ПоДокументу&$filter=' + q(DM + " and Контрагент_Key eq guid'" + cpKey + "' and substringof('" + nq + "', ПоДокументу)")))
          .find((x: any) => re.test(x['ПоДокументу'] || '') && (!year || String(x['ПоДокументу']).includes(year) || String(x.Date).startsWith(year))) || null;
      }
      return { pp: one(pp, 'ДокументОснование'), poa: one(poa, 'ДокументОснование_Key') };
    };
    // снять пометку удаления с документов по счёту (по одному PATCH на документ; только наши три вида документов)
    if (act === 'undel') {
      const T: Record<string, string> = { inv: 'Document_СчетНаОплатуПоставщика', pp: 'Document_ПлатежноеПоручениеИсходящее', poa: 'Document_Доверенность' }, done: string[] = [], errs: string[] = [];
      for (const [k, key] of Object.entries(p.keys || {})) { if (!T[k] || !guid(key)) continue;
        const w = await call(base, T[k] + "(guid'" + key + "')?$format=json", 'PATCH', { DeletionMark: false });
        if (w.status === 200 || w.status === 204) done.push(k); else errs.push(k + ': ' + (w.err || 'ошибка ' + w.status)); }
      return j({ ok: !errs.length, done, error: errs.join('; ') });
    }
    // реквизиты для печатных форм и файла в банк (в браузер, не в ИИ): как их печатает сама 1С
    const printOf = async (org: string, accKey: string, cpKey: string, cpAccKey: string) => {
      const g = async (path: string) => (await call(base, path)).js || {};
      const acc = guid(accKey) ? await g("Catalog_БанковскиеСчета(guid'" + accKey + "')?$format=json&$select=НомерСчета,Банк_Key") : {};
      const ca = guid(cpAccKey) && cpAccKey !== ZERO ? await g("Catalog_БанковскиеСчета(guid'" + cpAccKey + "')?$format=json&$select=НомерСчета,Банк_Key") : {};
      const bankOf = async (k: string) => guid(k) && k !== ZERO ? await g("Catalog_Банки(guid'" + k + "')?$format=json&$select=Description,БИК,ИдентификационныйНомер") : {};
      const fb = await bankOf(acc['Банк_Key']), cb = await bankOf(ca['Банк_Key']);
      const og = await g("Catalog_Организации(guid'" + org + "')?$format=json&$select=Description,НаименованиеПолное,КБЕ,ЮрФизЛицо,ИндивидуальныйПредприниматель_Key");
      const cp0 = guid(cpKey) ? await g("Catalog_Контрагенты(guid'" + cpKey + "')?$format=json&$select=Description,НаименованиеПолное,ИдентификационныйКодЛичности") : {};
      let boss = '';
      try { const rl = (await list('InformationRegister_ОтветственныеЛицаОрганизаций?$format=json&$top=1&$orderby=' + q('Period desc') + '&$filter=' + q("СтруктурнаяЕдиница eq cast(guid'" + org + "', 'Catalog_Организации') and ОтветственноеЛицо eq 'Руководитель'")))[0];
        if (rl && guid(rl['ФизическоеЛицо_Key'])) boss = String((await g("Catalog_ФизическиеЛица(guid'" + rl['ФизическоеЛицо_Key'] + "')?$format=json&$select=Description")).Description || '').trim(); } catch { /* регистр не опубликован */ }
      const ipk = og['ИндивидуальныйПредприниматель_Key'];   // у ИП руководитель — сам предприниматель
      if (!boss && guid(ipk) && ipk !== ZERO) boss = String((await g("Catalog_ФизическиеЛица(guid'" + ipk + "')?$format=json&$select=Description")).Description || '').trim();
      const short = (n: string) => { const w = String(n || '').trim().split(/\s+/); return w.length >= 2 ? w[0].toUpperCase() + ' ' + w.slice(1).map((x) => x[0].toUpperCase() + '.').join(' ') : n; };
      const cbin = String(cp0['ИдентификационныйКодЛичности'] || '');
      // адрес фирмы (как в 1С после БИН в доверенности): регистр «Контактная информация» — юридический адрес организации, у ИП — адрес предпринимателя.
      // Регистр должен быть опубликован в OData; если нет — адрес просто не печатается (addr_missing).
      let addr = '', addrMiss = false;
      const addrOf = async (key: string, type: string, prefer: string[], only = false) => {
        const r = await call(base, 'InformationRegister_КонтактнаяИнформация?$format=json&$filter=' + q("Объект eq cast(guid'" + key + "', '" + type + "') and Тип eq 'Адрес'"));
        if (r.status !== 200) { addrMiss = true; return ''; }
        const xs = (r.js?.value || []).filter((x: any) => String(x['Тип']) === 'Адрес' && String(x['Представление'] || '').trim());
        if (!xs.length) return '';
        // вид адреса — по предопределённому имени: юридический (у ИП — по прописке), потом фактический
        const kinds: Record<string, string> = {};
        for (const x of xs) { const k = x['Вид']; if (guid(k) && !(k in kinds)) { const v = await call(base, "Catalog_ВидыКонтактнойИнформации(guid'" + k + "')?$format=json&$select=PredefinedDataName"); kinds[k] = String(v.js?.PredefinedDataName || ''); } }
        const pick = prefer.map((n) => xs.find((x: any) => kinds[x['Вид']] === n)).find(Boolean) || (only ? null : xs.find((x: any) => x['ЗначениеПоУмолчанию']) || xs[0]);
        if (!pick) return '';
        return String(pick['Представление']).replace(/\s+/g, ' ').trim();
      };
      try { addr = await addrOf(org, 'Catalog_Организации', ['ЮрАдресОрганизации', 'ФактАдресОрганизации']); if (!addr && !addrMiss && guid(ipk) && ipk !== ZERO) addr = await addrOf(ipk, 'Catalog_ФизическиеЛица', ['ФактАдресФизЛица'], true); } catch { addrMiss = true; }   // ИП — по местонахождению (решение Жанны 24.11)
      return { firm: { addr, addr_missing: addrMiss && !addr, name: og.Description || f.name, full: og['НаименованиеПолное'] || f.full_name || f.name, bin: f.bin || '', kbe: String(og['КБЕ'] || '').trim(), iik: acc['НомерСчета'] || '', bank: fb.Description || '', bik: fb['БИК'] || '', bank_bin: fb['ИдентификационныйНомер'] || '',
          boss, boss_short: short(boss), chief: og['ЮрФизЛицо'] === 'ФизЛицо' ? 'Не предусмотрен' : '' },
        cp: { name: cp0.Description || '', full: cp0['НаименованиеПолное'] || cp0.Description || '', bin: cbin, kbe: Number(cbin[4]) >= 4 ? '17' : '19', iik: ca['НомерСчета'] || '', bank: cb.Description || '', bik: cb['БИК'] || '', bank_bin: cb['ИдентификационныйНомер'] || '' } };
    };
    // печать уже существующей доверенности или платёжки (из 1С)
    if (act === 'docprint') {
      const key = guid(p.key); if (!key) return j({ ok: false, error: 'Нет документа' });
      if (p.kind === 'poa') {
        const d = (await call(base, "Document_Доверенность(guid'" + key + "')?$format=json")).js; if (!d || !d.Ref_Key) return j({ ok: false, error: 'Доверенность не найдена в 1С' });
        const units = await list('Catalog_КлассификаторЕдиницИзмерения?$format=json&$select=Ref_Key,Description'), uN = (k: string) => (units.find((x: any) => x.Ref_Key === k) || {}).Description || '';
        const items: any[] = [];
        for (const t of d['Товары'] || []) { let nm = String(t['НаименованиеТовара'] || ''); if (/Catalog_Номенклатура/.test(t['НаименованиеТовара_Type'] || '') && guid(nm)) nm = String((await call(base, "Catalog_Номенклатура(guid'" + nm + "')?$format=json&$select=Description")).js?.Description || '');
          items.push({ name: nm, unit: uN(t['ЕдиницаПоКлассификатору_Key']), qty: Number(t['Количество']) || 0 }); }
        const person = guid(d['ФизЛицо_Key']) ? String((await call(base, "Catalog_ФизическиеЛица(guid'" + d['ФизЛицо_Key'] + "')?$format=json&$select=Description")).js?.Description || '') : '';
        const ids = await idsOf([d['ФизЛицо_Key']]);
        return j({ ok: true, poa: { key, number: String(d.Number || '').replace(/^0+/, ''), date: String(d.Date).slice(0, 10), until: String(d['ДатаДействия']).slice(0, 10), person, from: d['НаПолучениеОт'] || '', by_doc: d['ПоДокументу'] || '', items, idd: (ids.by || {})[d['ФизЛицо_Key']] || null },
          print: await printOf(d['Организация_Key'], d['СтруктурнаяЕдиница_Key'], d['Контрагент_Key'], '') });
      }
      const d = (await call(base, "Document_ПлатежноеПоручениеИсходящее(guid'" + key + "')?$format=json")).js; if (!d || !d.Ref_Key) return j({ ok: false, error: 'Платёжка не найдена в 1С' });
      return j({ ok: true, pp: { key, number: String(d.Number || '').replace(/^0+/, ''), date: String(d.Date).slice(0, 10), vdate: String(d['ДатаВалютирования'] || d.Date).slice(0, 10), sum: Number(d['СуммаДокумента']) || 0, purpose: d['НазначениеПлатежа'] || '', knp: d['КодНазначенияПлатежа'] || '', kbk: String(d['КодБК'] || '').trim() },
        print: await printOf(d['Организация_Key'], d['СчетОрганизации_Key'], d['Контрагент_Key'], d['СчетКонтрагента_Key']) });
    }
    if (act === 'meta') {
      const r = await fetch(base.replace(/\/+$/, '') + '/odata/standard.odata/$metadata', { headers: { Authorization: basic() } }); const t = await r.text(), re = new RegExp(String(p.q || 'Физ'), 'i');
      const names = [...new Set([...t.matchAll(/EntitySet Name="([^"]+)"/g)].map((m) => m[1]).filter((n) => re.test(n)))];
      const props: Record<string, string[]> = {}; for (const n of names.slice(0, 6)) { const m = t.match(new RegExp('<EntityType Name="' + n + '">([\\s\\S]*?)</EntityType>')); if (m) props[n] = [...m[1].matchAll(/Property Name="([^"]+)"/g)].map((x) => x[1]); }
      return j({ ok: true, names, props });
    }
    if (act === 'match') {
      const tpl = await tplInv(), org = await orgKey(tpl), cp = await cpByBin();
      const contracts = cp ? await contractsOf(cp.Ref_Key) : [];
      const num = String(p.number || '').trim();
      const dup = cp && num ? (await list('Document_СчетНаОплатуПоставщика?$format=json&$top=1&$select=Ref_Key,Number,Date,Товары,Услуги&$filter=' + q("Контрагент_Key eq guid'" + cp.Ref_Key + "' and (НомерВходящегоДокумента eq '" + num.replace(/'/g, "''") + "' or НомерВходящегоДокумента eq '" + num.replace(/'/g, "''").padStart(11, '0') + "') and DeletionMark eq false")))[0] || null : null;
      // номенклатура (все позиции, без папок) — для точного совпадения и 5 ближайших
      const nom: any[] = []; for (let s = 0; s < 40000; s += 5000) { const part = await list('Catalog_Номенклатура?$format=json&$top=5000&$skip=' + s + '&$select=Ref_Key,Description,Услуга,БазоваяЕдиницаИзмерения_Key&$filter=' + q('IsFolder eq false and DeletionMark eq false')); nom.push(...part); if (part.length < 5000) break; }
      const units = await list('Catalog_КлассификаторЕдиницИзмерения?$format=json&$select=Ref_Key,Description');
      const uName = (k: string) => (units.find((x: any) => x.Ref_Key === k) || {}).Description || '';
      const stubG = nom.find((x) => norm(x.Description) === norm(STUB)) || null, stubS = nom.find((x) => norm(x.Description) === norm(STUB_S)) || null;
      const items = (Array.isArray(p.items) ? p.items : []).slice(0, 200).map((it: any) => {
        const n = norm(it.name), exact = nom.find((x) => norm(x.Description) === n) || null;
        const cand = exact ? [] : nom.map((x) => ({ x, s: sim(it.name, x.Description) })).filter((o) => o.s >= 0.2).sort((a, b) => b.s - a.s).slice(0, 5).map((o) => ({ key: o.x.Ref_Key, name: o.x.Description, unit: uName(o.x['БазоваяЕдиницаИзмерения_Key']), service: !!o.x['Услуга'], score: Math.round(o.s * 100) }));
        return { exact: exact ? { key: exact.Ref_Key, name: exact.Description, unit: uName(exact['БазоваяЕдиницаИзмерения_Key']), service: !!exact['Услуга'] } : null, cand };
      });
      // кому доверенность: ИП (сам предприниматель), работники организации, физлица из прошлых доверенностей, остальные физлица
      const persons = await peopleOf(org);
      // нет ли уже платёжки и доверенности по этому счёту
      const ex = cp ? await existing(cp.Ref_Key, dup ? dup.Ref_Key : '', num, String(p.date || '').slice(0, 4)) : { pp: null, poa: null };
      // помеченные на удаление (например, после пробной записи): предложим снять пометку и работать с ними
      const dupDel = cp && num && !dup ? (await list('Document_СчетНаОплатуПоставщика?$format=json&$top=1&$select=Ref_Key,Number,Date&$filter=' + q("Контрагент_Key eq guid'" + cp.Ref_Key + "' and НомерВходящегоДокумента eq '" + num.replace(/'/g, "''") + "' and DeletionMark eq true")))[0] || null : null;
      const exDel = cp ? await existing(cp.Ref_Key, dupDel ? dupDel.Ref_Key : '', num, String(p.date || '').slice(0, 4), true) : { pp: null, poa: null };
      const deleted = { inv: dupDel ? { key: dupDel.Ref_Key, number: String(dupDel.Number).replace(/^0+/, ''), date: String(dupDel.Date).slice(0, 10) } : null, pp: ex.pp ? null : exDel.pp, poa: ex.poa ? null : exDel.poa };
      const accs = (await firmAccs(org)).map((a: any) => ({ key: a.Ref_Key, no: a['НомерСчета'], name: a.Description }));
      const lastPp = (await list('Document_ПлатежноеПоручениеИсходящее?$format=json&$top=1&$orderby=' + q('Date desc') + '&$select=СчетОрганизации_Key&$filter=' + q("DeletionMark eq false and ВидОперации eq 'ОплатаПоставщику'")))[0];
      const accKey = (lastPp && accs.some((a) => a.key === lastPp['СчетОрганизации_Key']) ? lastPp['СчетОрганизации_Key'] : '') || (tpl && accs.some((a) => a.key === tpl['СтруктурнаяЕдиница']) ? tpl['СтруктурнаяЕдиница'] : '') || (accs[0] || {}).key || '';
      const cpAccs0 = cp ? await list('Catalog_БанковскиеСчета?$format=json&$select=НомерСчета,Банк_Key&$filter=' + q("Owner eq cast(guid'" + cp.Ref_Key + "', 'Catalog_Контрагенты') and DeletionMark eq false")) : [];
      const iiks = cpAccs0.map((x: any) => String(x['НомерСчета'] || '').toUpperCase());
      // счета поставщика из 1С — подставить, если в счёте ИИК не прочитался
      const cpAccs: any[] = [];
      for (const a of cpAccs0.slice(0, 5)) { const b = guid(a['Банк_Key']) && a['Банк_Key'] !== ZERO ? (await call(base, "Catalog_Банки(guid'" + a['Банк_Key'] + "')?$format=json&$select=Description,БИК")).js : null; cpAccs.push({ iik: String(a['НомерСчета'] || '').toUpperCase(), bik: b ? String(b['БИК'] || '') : '', bank: b ? String(b.Description || '') : '' }); }
      // справочники для анкеты «Создать номенклатуру»
      const groups = (await list('Catalog_Номенклатура?$format=json&$select=Ref_Key,Description,Parent_Key&$filter=' + q('IsFolder eq true and DeletionMark eq false'))).map((x: any) => ({ key: x.Ref_Key, name: x.Description, parent: x.Parent_Key }));
      const kinds = (await list('Catalog_ВидыНоменклатуры?$format=json&$select=Ref_Key,Description,Услуга&$filter=' + q('DeletionMark eq false')).catch(() => [])).map((x: any) => ({ key: x.Ref_Key, name: x.Description, service: !!x['Услуга'] }));
      const ngroups = (await list('Catalog_НоменклатурныеГруппы?$format=json&$select=Ref_Key,Description&$filter=' + q('DeletionMark eq false')).catch(() => [])).map((x: any) => ({ key: x.Ref_Key, name: x.Description }));
      const rates = (await list('Catalog_СтавкиНДС?$format=json&$select=Ref_Key,Description,Ставка&$filter=' + q('DeletionMark eq false'))).map((x: any) => ({ key: x.Ref_Key, name: x.Description, rate: Number(x['Ставка']) || 0 }));
      // что обычно ставят в этой базе: по последнему счёту поставщика
      const t0 = ((tpl || {})['Товары'] || [])[0] || ((tpl || {})['Услуги'] || [])[0];
      const ref = t0 && guid(t0['Номенклатура_Key']) ? (await call(base, "Catalog_Номенклатура(guid'" + t0['Номенклатура_Key'] + "')?$format=json&$select=Parent_Key,ВидНоменклатуры_Key,НоменклатурнаяГруппа_Key,СтавкаНДС_Key,БазоваяЕдиницаИзмерения_Key")).js : null;
      const dict = { groups, kinds, ngroups, rates, units: units.map((x: any) => ({ key: x.Ref_Key, name: x.Description })), def: ref ? { parent: ref.Parent_Key, kind: ref['ВидНоменклатуры_Key'], ngroup: ref['НоменклатурнаяГруппа_Key'], rate: ref['СтавкаНДС_Key'], unit: ref['БазоваяЕдиницаИзмерения_Key'] } : {} };
      return j({ ok: true, dict, cp: cp ? { key: cp.Ref_Key, name: cp.Description } : null, contracts, contract_key: cp ? pickContract(contracts, String(p.contract_no || ''), cp['ОсновнойДоговорКонтрагента_Key']) : '',
        // счёт уже есть: номенклатура его строк — по порядку (кабинет подставит её в строки, чтобы не выбирать заново)
        dup: dup ? { key: dup.Ref_Key, number: String(dup.Number).replace(/^0+/, ''), date: String(dup.Date).slice(0, 10), lines: [...(dup['Товары'] || []).map((l: any) => ({ ...l, svc: false })), ...(dup['Услуги'] || []).map((l: any) => ({ ...l, svc: true }))]
          .map((l: any) => { const n = nom.find((x: any) => x.Ref_Key === l['Номенклатура_Key']); return { key: guid(l['Номенклатура_Key']) || '', name: n ? n.Description : '', content: String(l['Содержание'] || ''), sum: Number(l['Сумма']) || 0, svc: l.svc }; }) } : null, items, stub: { goods: !!stubG, svc: !!stubS },
        persons, ids: await idsOf(persons.map((x: any) => x.key)), firm_vat: firmVatOf(tpl), accs, acc_key: accKey,
        pp_ex: ex.pp, poa_ex: ex.poa, deleted: deleted.inv || deleted.pp || deleted.poa ? deleted : null, vat: tpl ? { use: tpl['УчитыватьНДС'] !== false, incl: tpl['СуммаВключаетНДС'] !== false } : null, has_tpl: !!tpl, iik_known: iiks.includes(String(p.iik || '').toUpperCase()), cp_accs: cpAccs, print: await printOf(org, accKey, cp ? cp.Ref_Key : '', '').catch(() => null) });
    }

    if (act === 'nom') {
      const x = p.fields || {}, name = String(x.name || '').replace(/\s+/g, ' ').trim();
      if (name.length < 2) return j({ ok: false, error: 'Укажите наименование' });
      const ex = (await list('Catalog_Номенклатура?$format=json&$top=1&$select=Ref_Key,Description&$filter=' + q("Description eq '" + name.slice(0, 100).replace(/'/g, "''") + "' and DeletionMark eq false")))[0];
      if (ex) return j({ ok: true, key: ex.Ref_Key, name: ex.Description, existed: true });
      const nn: any = { Description: name.slice(0, 100), 'НаименованиеПолное': String(x.full || name).slice(0, 1000), 'Услуга': !!x.service, 'Комментарий': MADE + ' — анкета в кабинете, ' + (u.user.email || '') };
      if (guid(x.parent)) nn['Parent_Key'] = x.parent; if (guid(x.kind)) nn['ВидНоменклатуры_Key'] = x.kind; if (guid(x.ngroup)) nn['НоменклатурнаяГруппа_Key'] = x.ngroup;
      if (guid(x.unit)) nn['БазоваяЕдиницаИзмерения_Key'] = x.unit; if (guid(x.rate)) nn['СтавкаНДС_Key'] = x.rate;
      const w = await call(base, 'Catalog_Номенклатура?$format=json', 'POST', nn);
      if (!okW(w)) return j({ ok: false, error: '1С не создала номенклатуру: ' + (w.err || 'ошибка ' + w.status) });
      return j({ ok: true, key: w.js.Ref_Key, name: nn.Description, created: true });
    }
    if (act !== 'write') return j({ ok: false, error: 'Неизвестное действие' }, 400);
    // ---------- запись ----------
    const inv = p.inv || {}, make = p.make || {}, made: string[] = [], who = u.user.email || 'пользователь';
    const number = String(inv.number || '').trim().replace(/^0+(?=\d)/, '').slice(0, 30), idate = /^\d{4}-\d{2}-\d{2}$/.test(String(inv.date)) ? String(inv.date) : '';
    const rows = (Array.isArray(p.items) ? p.items : []).filter((i: any) => i && i.name && Number(i.qty) > 0).slice(0, 200);
    if (!number || !idate) return j({ ok: false, error: 'В счёте нет номера или даты' });
    if (!rows.length && !guid(p.inv_key)) return j({ ok: false, error: 'В счёте нет позиций' });
    const fail = (error: string, extra: any = {}) => j({ ok: false, error, made, ...extra });
    const tpl = await tplInv(), org = await orgKey(tpl);
    if (!org) return fail('В 1С не найдена организация');
    const accs = await firmAccs(org), acc = accs.find((a: any) => a.Ref_Key === guid(p.acc_key)) || accs[0];
    if (!acc) return fail('У организации в 1С нет банковского счёта');
    const cur = tpl?.['ВалютаДокумента_Key'] || acc['ВалютаДенежныхСредств_Key'];
    // автор и ответственный — пользователь «Робот»
    const robot = (await list('Catalog_Пользователи?$format=json&$select=Ref_Key,Description&$filter=' + q("substringof('Робот', Description) eq true and DeletionMark eq false")))[0];
    const stamp = (d: any) => { if (robot) { d['Автор_Key'] = robot.Ref_Key; d['Ответственный_Key'] = robot.Ref_Key; } return d; };

    // 1) поставщик
    let cp: any = await cpByBin();
    let cpMade = false;
    if (!cp && p.cp_key === 'new') {
      if (bin.length !== 12) return fail('Создать поставщика нельзя: в счёте нет БИН/ИИН');
      const nw = await cpNew(base, bin, String(p.name || ''), String(p.kbe || ''), MADE + ' — отнесите в нужную папку', { addr: String(p.addr || ''), phone: String(p.phone || '') });
      if (!nw.ok) return fail('1С не создала поставщика: ' + nw.error);
      cp = { Ref_Key: nw.key, Description: nw.name, 'ОсновнойДоговорКонтрагента_Key': '' }; cpMade = true; made.push('поставщик «' + nw.name + '» создан' + (nw.kgd ? ' (полное наименование, НДС и режим — из КГД' + (nw.ci.length ? ', ' + nw.ci.join(' и ') + ' — из счёта' : '') + ')' : nw.ci.length ? ' (' + nw.ci.join(' и ') + ' — из счёта)' : ''));
    }
    if (!cp) return fail(bin.length === 12 ? 'Поставщика с БИН/ИИН ' + bin + ' нет в 1С' : 'В счёте нет БИН/ИИН поставщика');
    // 2) договор — только этого поставщика
    const cs = await contractsOf(cp.Ref_Key), cno = String(p.contract_no || '').trim().slice(0, 50), cdt = /^\d{4}-\d{2}-\d{2}$/.test(String(p.contract_date)) ? String(p.contract_date) : '';
    let contract = guid(p.contract_key) && cs.some((c) => c.key === p.contract_key) ? String(p.contract_key) : p.contract_key === 'new' ? '' : pickContract(cs, cno, cp['ОсновнойДоговорКонтрагента_Key']);
    if (!contract) {
      const nd: any = { Owner_Key: cp.Ref_Key, Description: cno ? 'Договор №' + cno + (cdt ? ' от ' + dShort(cdt) : '') : 'Без договора', 'ВидДоговора': 'Прочее', 'Организация_Key': org, 'Комментарий': MADE };
      if (cno) nd['НомерДоговора'] = cno; if (cdt) nd['ДатаДоговора'] = cdt + 'T00:00:00'; if (cur) nd['ВалютаВзаиморасчетов_Key'] = cur;
      const w = await call(base, 'Catalog_ДоговорыКонтрагентов?$format=json', 'POST', nd);
      if (!okW(w)) return fail('1С не создала договор: ' + (w.err || 'ошибка ' + w.status));
      contract = w.js.Ref_Key; made.push('договор «' + nd.Description + '» создан');
    }
    const ctrName = (cs.find((c) => c.key === contract) || {}).name || (cno ? 'Договор №' + cno : '');

    // 3) ставки НДС, единицы, номенклатура
    const rates = await list('Catalog_СтавкиНДС?$format=json&$select=Ref_Key,Description,Ставка,ДляОсвобожденногоОборота,МестоРеализацииНеРК&$filter=' + q('DeletionMark eq false'));
    const vr = inv.vat_rate == null || Number(inv.vat_rate) === 0 && !inv.vat_sum ? null : Number(inv.vat_rate);
    const rate = vr == null ? rates.find((x: any) => x['ДляОсвобожденногоОборота']) : rates.find((x: any) => Number(x['Ставка']) === vr && !x['ДляОсвобожденногоОборота'] && !x['МестоРеализацииНеРК']);
    // фирма не плательщик НДС — НДС из счёта поставщика в базе нигде не задействуем: ставка «без НДС», сумма НДС 0
    const firmVat = firmVatOf(tpl), noVat = rates.find((x: any) => x['ДляОсвобожденногоОборота']);
    let incl = inv.vat_included !== false; const vatOf = (s: number) => firmVat && vr ? r2(incl ? s * vr / (100 + vr) : s * vr / 100) : 0;
    const lineRate = (n: any) => !firmVat ? noVat?.Ref_Key : rate ? rate.Ref_Key : n['СтавкаНДС_Key'];
    const units = await list('Catalog_КлассификаторЕдиницИзмерения?$format=json&$select=Ref_Key,Description,НаименованиеПолное');
    const unitKey = (u: string) => { const n = norm(u).replace(/\s/g, ''); if (!n) return ''; const m = units.find((x: any) => norm(x.Description).replace(/\s/g, '') === n || norm(x['НаименованиеПолное']).replace(/\s/g, '') === n) || units.find((x: any) => n.startsWith(norm(x.Description).replace(/\s/g, '')) && norm(x.Description).length >= 2); return m ? m.Ref_Key : ''; };
    const t0 = ((tpl || {})['Товары'] || [])[0] || ((tpl || {})['Услуги'] || [])[0];
    const refNom = t0 && guid(t0['Номенклатура_Key']) ? (await call(base, "Catalog_Номенклатура(guid'" + t0['Номенклатура_Key'] + "')?$format=json&$select=ВидНоменклатуры_Key,НоменклатурнаяГруппа_Key,БазоваяЕдиницаИзмерения_Key")).js : null;
    const nomCache: Record<string, any> = {};
    const nomInfo = async (k: string) => nomCache[k] || (nomCache[k] = (await call(base, "Catalog_Номенклатура(guid'" + k + "')?$format=json&$select=Ref_Key,Description,Услуга,БазоваяЕдиницаИзмерения_Key,СтавкаНДС_Key")).js || {});
    const newNom = async (name: string, unit: string, service: boolean, comment: string) => {
      const nn: any = { Description: name.slice(0, 100), 'НаименованиеПолное': name.slice(0, 1000), 'Услуга': service, 'Комментарий': comment };
      const uk = unitKey(unit) || refNom?.['БазоваяЕдиницаИзмерения_Key']; if (uk) nn['БазоваяЕдиницаИзмерения_Key'] = uk;
      if (refNom?.['ВидНоменклатуры_Key']) nn['ВидНоменклатуры_Key'] = refNom['ВидНоменклатуры_Key']; if (refNom?.['НоменклатурнаяГруппа_Key']) nn['НоменклатурнаяГруппа_Key'] = refNom['НоменклатурнаяГруппа_Key'];
      { const rk = !firmVat ? noVat?.Ref_Key : rate?.Ref_Key; if (rk) nn['СтавкаНДС_Key'] = rk; }
      const w = await call(base, 'Catalog_Номенклатура?$format=json', 'POST', nn); if (!okW(w)) throw new Error('1С не создала номенклатуру «' + name.slice(0, 60) + '»: ' + (w.err || 'ошибка ' + w.status));
      return { Ref_Key: w.js.Ref_Key, Description: nn.Description, 'Услуга': service, 'БазоваяЕдиницаИзмерения_Key': uk || '' };
    };
    const stubNom: Record<string, any> = {};
    const getStub = async (svc: boolean) => {
      const nm = svc ? STUB_S : STUB; if (stubNom[nm]) return stubNom[nm];
      const x = (await list('Catalog_Номенклатура?$format=json&$top=1&$select=Ref_Key,Description,Услуга,БазоваяЕдиницаИзмерения_Key&$filter=' + q("Description eq '" + nm + "' and DeletionMark eq false")))[0];
      if (x) return (stubNom[nm] = x);
      stubNom[nm] = await newNom(nm, svc ? 'усл' : 'шт', svc, 'Заглушка робота ESEP для счетов поставщиков: настоящие наименования — в комментарии счёта и в доверенности'); made.push('заглушка «' + nm + '» создана'); return stubNom[nm];
    };
    let invKey = guid(p.inv_key), invNo = '', lines: any[] = [];
    // счёт уже есть в 1С и доверенность не нужна — позиции не разбираем (только платёжка и привязка найденных документов)
    const needItems = !guid(p.inv_key) || !!make.poa;
    try {
      for (const it of (needItems ? rows : [])) {
        const name = String(it.name).trim(), qty = Number(it.qty), sum = r2(it.sum || qty * Number(it.price)), price = r2(it.price || (qty ? sum / qty : 0));
        let n: any;
        if (it.key === 'stub' || it.key === 'stub_s') n = await getStub(it.key === 'stub_s');
        else if (guid(it.key)) n = await nomInfo(it.key);
        if (!n || !n.Ref_Key) return fail('Позиция «' + name.slice(0, 60) + '»: выберите номенклатуру, создайте её по анкете или поставьте заглушку «' + STUB + '» / «' + STUB_S + '»');
        lines.push({ n, name, qty, price, sum, unit: String(it.unit || ''), stub: it.key === 'stub' || it.key === 'stub_s', service: !!n['Услуга'] || it.key === 'stub_s' });
      }
    } catch (e) { return fail(String((e as Error).message || e)); }
    // НДС в счёте сверху (строки без НДС, ниже «Сумма НДС» и «Всего»): фирма не плательщик НДС — НДС входит в стоимость, строки берём с НДС
    // (сумма × (100 + ставка) / 100, копейки — на последнюю строку, чтобы итог совпал со «Всего» счёта); плательщик НДС — строки без НДС, НДС сверху (решение Жанны 30.11.2026)
    if (!incl && vr && lines.length && !firmVat) {
      lines.forEach((l) => { l.sum = r2(l.sum * (100 + vr) / 100); l.price = l.qty ? r2(l.sum / l.qty) : l.sum; });
      const want = r2(inv.total), got = r2(lines.reduce((a, l) => a + l.sum, 0));
      if (want > 0 && Math.abs(want - got) > 0.001 && Math.abs(want - got) < 1) { const L = lines[lines.length - 1]; L.sum = r2(L.sum + want - got); L.price = L.qty ? r2(L.sum / L.qty) : L.sum; }
      incl = true; made.push('НДС из счёта (' + vr + '%) включён в стоимость: фирма не плательщик НДС');
    }
    let total = r2(lines.reduce((a, l) => a + l.sum, 0)) || r2(inv.total), vatSum = r2(lines.reduce((a, l) => a + vatOf(l.sum), 0));
    if (!incl && firmVat && lines.length) total = r2(total + vatSum);
    // счёт уже есть в 1С, позиции не разбирали — сумму и НДС берём из него
    if (!lines.length && invKey) { const ei = (await call(base, "Document_СчетНаОплатуПоставщика(guid'" + invKey + "')?$format=json&$select=СуммаДокумента,Товары,Услуги")).js || {};
      total = r2(ei['СуммаДокумента']) || total; vatSum = r2([...(ei['Товары'] || []), ...(ei['Услуги'] || [])].reduce((a: number, l: any) => a + (Number(l['СуммаНДС']) || 0), 0)); }
    const stubNames = lines.filter((l) => l.stub).map((l) => l.name);
    const brief = (lines.length ? lines : [{ name: String(inv.purpose || 'товары') }]).map((l: any) => l.name).slice(0, 3).join(', ').slice(0, 160) + (lines.length > 3 ? ' и др.' : '');

    // 4) счёт на оплату поставщика
    if (!invKey) {
      const doc: any = stamp({ Date: today() + 'T12:00:00', Posted: false, DeletionMark: false, 'Организация_Key': org, 'Контрагент_Key': cp.Ref_Key, 'ДоговорКонтрагента_Key': contract,
        'ВалютаДокумента_Key': cur, 'КурсВзаиморасчетов': 1, 'КратностьВзаиморасчетов': '1', 'СуммаВключаетНДС': incl, 'УчитыватьНДС': firmVat,
        'НомерВходящегоДокумента': number, 'ДатаВходящегоДокумента': idate + 'T00:00:00', 'СтруктурнаяЕдиница': acc.Ref_Key, 'СтруктурнаяЕдиница_Type': 'StandardODATA.Catalog_БанковскиеСчета',
        'КодНазначенияПлатежа': String(inv.knp || tpl?.['КодНазначенияПлатежа'] || '710'), 'СуммаДокумента': total,
        'Комментарий': (MADE + ' №' + number + ' от ' + dShort(idate) + (stubNames.length ? '; Внести исправление, в СНО другая информация: ' + stubNames.join('; ') : '')).slice(0, 1000), 'Товары': [], 'Услуги': [] });
      if (tpl?.['Склад_Key'] && tpl['Склад_Key'] !== ZERO) doc['Склад_Key'] = tpl['Склад_Key'];
      lines.forEach((l) => {
        const vk = lineRate(l.n);
        if (l.service) doc['Услуги'].push({ LineNumber: String(doc['Услуги'].length + 1), 'Номенклатура_Key': l.n.Ref_Key, 'Содержание': l.name.slice(0, 1000), 'Количество': l.qty, 'Цена': l.price, 'Сумма': l.sum, 'СтавкаНДС_Key': vk, 'СуммаНДС': vatOf(l.sum) });
        else doc['Товары'].push({ LineNumber: String(doc['Товары'].length + 1), 'Номенклатура_Key': l.n.Ref_Key, 'ЕдиницаИзмерения_Key': l.n['БазоваяЕдиницаИзмерения_Key'] || unitKey(l.unit), 'Коэффициент': 1, 'Количество': l.qty, 'Цена': l.price, 'Сумма': l.sum, 'СтавкаНДС_Key': vk, 'СуммаНДС': vatOf(l.sum) });
      });
      const w = await call(base, 'Document_СчетНаОплатуПоставщика?$format=json', 'POST', doc);
      if (!okW(w)) return fail('1С не записала счёт на оплату поставщика: ' + (w.err || 'ошибка ' + w.status));
      invKey = w.js.Ref_Key; invNo = String(w.js.Number || '').replace(/^0+/, ''); made.push('счёт на оплату поставщика №' + invNo + ' создан');
    } else { const r = await call(base, "Document_СчетНаОплатуПоставщика(guid'" + invKey + "')?$format=json&$select=Number"); invNo = String(r.js?.Number || '').replace(/^0+/, ''); }
    const basis = 'счёт на оплату поставщика № ' + number + ' от ' + dShort(idate) + (ctrName && !/^без договора$/i.test(ctrName) ? ', ' + ctrName : '');
    const res: any = { ok: true, made, inv: { key: invKey, number: invNo }, by: who };

    // 5) платёжное поручение исходящее
    let cpAcc: any = null; const iik = String(p.iik || '').toUpperCase().replace(/\s/g, ''), bik = String(p.bik || '').toUpperCase().replace(/\s/g, '');
    const ex = await existing(cp.Ref_Key, invKey, number, idate.slice(0, 4));
    // найденные платёжка и доверенность без основания (сделаны в 1С вручную) — прописываем им основанием этот счёт (по одному PATCH)
    if (ex.pp && !ex.pp.linked) {
      const cur0 = (await call(base, "Document_ПлатежноеПоручениеИсходящее(guid'" + ex.pp.key + "')?$format=json&$select=РасшифровкаПлатежа")).js || {};
      const patch: any = { 'ДокументОснование': invKey, 'ДокументОснование_Type': 'StandardODATA.Document_СчетНаОплатуПоставщика' };
      if (!ex.pp.posted && Array.isArray(cur0['РасшифровкаПлатежа'])) patch['РасшифровкаПлатежа'] = cur0['РасшифровкаПлатежа'].map((l: any) => { const c = { ...l }; Object.keys(c).forEach((k) => { if (k.includes('@')) delete c[k]; }); if (!guid(c['СчетНаОплату_Key']) || c['СчетНаОплату_Key'] === ZERO) c['СчетНаОплату_Key'] = invKey; return c; });
      const w = await call(base, "Document_ПлатежноеПоручениеИсходящее(guid'" + ex.pp.key + "')?$format=json", 'PATCH', patch);
      if (w.status === 200 || w.status === 204) { made.push('платёжка №' + ex.pp.number + ' привязана к счёту'); ex.pp.linked = true; } else res.pp_link_error = 'Платёжку №' + ex.pp.number + ' привязать не удалось: ' + (w.err || 'ошибка ' + w.status);
    }
    if (ex.poa && !ex.poa.linked) {
      const w = await call(base, "Document_Доверенность(guid'" + ex.poa.key + "')?$format=json", 'PATCH', { 'ДокументОснование_Key': invKey });
      if (w.status === 200 || w.status === 204) { made.push('доверенность №' + ex.poa.number + ' привязана к счёту'); ex.poa.linked = true; } else res.poa_link_error = 'Доверенность №' + ex.poa.number + ' привязать не удалось: ' + (w.err || 'ошибка ' + w.status);
    }
    res.pp_ex = ex.pp; res.poa_ex = ex.poa;
    if (make.pp && ex.pp) { res.pp_error = 'Платёжка по этому счёту уже есть: №' + ex.pp.number + ' от ' + dShort(ex.pp.date) + ' — новую не создаём'; make.pp = false; }
    if (make.pp) {
      if (/^KZ[0-9A-Z]{18}$/.test(iik)) {
        cpAcc = (await list('Catalog_БанковскиеСчета?$format=json&$select=Ref_Key,Owner,Банк_Key,DeletionMark&$filter=' + q("НомерСчета eq '" + iik + "'"))).find((x: any) => x.Owner === cp.Ref_Key && !x.DeletionMark) || null;
        if (!cpAcc && /^[A-Z0-9]{8,11}$/.test(bik)) {
          const b0 = (await list('Catalog_Банки?$format=json&$select=Ref_Key,Description,БИК&$filter=' + q("БИК eq '" + bik + "' and DeletionMark eq false")))[0];
          if (b0) { const w = await call(base, 'Catalog_БанковскиеСчета?$format=json', 'POST', { Owner: cp.Ref_Key, Owner_Type: 'StandardODATA.Catalog_Контрагенты', Description: (iik + ' в ' + String(b0.Description || '')).slice(0, 100), 'НомерСчета': iik, 'Банк_Key': b0.Ref_Key, 'ВидСчета': 'Расчетный', 'ВалютаДенежныхСредств_Key': cur });
            if (okW(w)) { cpAcc = { Ref_Key: w.js.Ref_Key, Банк_Key: b0.Ref_Key }; made.push('счёт поставщика ' + iik + ' заведён');
              if (cpMade) await call(base, "Catalog_Контрагенты(guid'" + cp.Ref_Key + "')?$format=json", 'PATCH', { 'ОсновнойБанковскийСчет_Key': w.js.Ref_Key }); } }
        }
      }
      // жёсткое правило: платёжка без счёта получателя не создаётся
      if (!cpAcc) { res.pp_error = 'Платёжку не создали: ' + (!/^KZ[0-9A-Z]{18}$/.test(iik) ? 'нет ИИК поставщика' : !/^[A-Z0-9]{8,11}$/.test(bik) ? 'нет БИК банка поставщика' : 'банка с БИК ' + bik + ' нет в справочнике «Банки» 1С — добавьте банк и запишите ещё раз'); make.pp = false; }
    }
    if (make.pp) {
      // образец: прошлая проведённая оплата поставщику (этому, иначе любому) — счета учёта и статья ДДС
      const tq = (cf: string) => 'Document_ПлатежноеПоручениеИсходящее?$format=json&$top=1&$orderby=' + q('Date desc') + '&$filter=' + q("Posted eq true and DeletionMark eq false and ВидОперации eq 'ОплатаПоставщику'" + cf);
      const pt = (await list(tq(" and Контрагент_Key eq guid'" + cp.Ref_Key + "'")))[0] || (await list(tq('')))[0] || null, pl = ((pt || {})['РасшифровкаПлатежа'] || [])[0] || {};
      const chart = async (code: string) => (await list('ChartOfAccounts_Типовой?$format=json&$top=1&$select=Ref_Key,СчетНУ_Key&$filter=' + q("Code eq '" + code + "'")))[0] || null;
      let a1 = pl['СчетУчетаРасчетовСКонтрагентомБУ_Key'], a2 = pl['СчетУчетаРасчетовПоАвансам_Key'], a3 = pl['СчетУчетаРасчетовСКонтрагентомНУ_Key'];
      if (!guid(a1) || a1 === ZERO) { const c1 = await chart('3310'), c2 = await chart('1710'); a1 = c1?.Ref_Key; a3 = c1?.['СчетНУ_Key']; a2 = c2?.Ref_Key; }
      const bank = pt && pt['СчетБанк_Key'] && pt['СчетБанк_Key'] !== ZERO ? pt['СчетБанк_Key'] : (await chart('1030'))?.Ref_Key;
      // как в 1С: «Оплата за светодиод согласно счету на оплату №UT-1826 от 20 ноября 2026 г. Сумма 23 374-00  теңге  без НДС»; НДС — по тому, плательщик ли НДС сама фирма
      const what = String(p.what || brief).replace(/\s+/g, ' ').trim().slice(0, 150), ctrPart = ctrName && !/^без договора$/i.test(ctrName) ? ', ' + ctrName : '';
      const ppVat = firmVat && (vr || vatSum) ? vatSum : 0, vrPP = vr || (ppVat && total > ppVat ? Math.round(ppVat * 100 / (total - ppVat)) : 0);
      const ratePP = vrPP ? rates.find((x: any) => Number(x['Ставка']) === vrPP && !x['ДляОсвобожденногоОборота'] && !x['МестоРеализацииНеРК']) : null;
      const purpose = ('Оплата за ' + what + ' согласно счету на оплату №' + number + ' от ' + dLong(idate) + (ctrPart ? ctrPart + '.' : '') + ' Сумма ' + tg(total) + '  теңге  ' + (ppVat ? 'в т.ч. НДС(' + vrPP + '%) ' + tg(ppVat) + '  теңге' : 'без НДС')).slice(0, 420);
      const pp: any = stamp({ Date: today() + 'T12:00:00', Posted: false, DeletionMark: false, 'ВидОперации': 'ОплатаПоставщику', 'Организация_Key': org, 'Контрагент_Key': cp.Ref_Key, 'ВалютаДокумента_Key': cur,
        'СчетОрганизации_Key': acc.Ref_Key, 'СчетКонтрагента_Key': cpAcc ? cpAcc.Ref_Key : ZERO, 'СуммаДокумента': total, 'НазначениеПлатежа': purpose, 'КодНазначенияПлатежа': String(inv.knp || pt?.['КодНазначенияПлатежа'] || '710'),
        'РННПлательщика': String(f.bin || ''), 'ТекстПлательщика': String(pt?.['ТекстПлательщика'] || f.name || '').slice(0, 200), 'РННПолучателя': bin, 'ТекстПолучателя': String(cp.Description || '').slice(0, 200),
        'ДатаВалютирования': today() + 'T00:00:00', 'Оплачено': false, 'УчитыватьКПН': pt ? pt['УчитыватьКПН'] !== false : true,
        'ДокументОснование': invKey, 'ДокументОснование_Type': 'StandardODATA.Document_СчетНаОплатуПоставщика',
        'Комментарий': ('За что: ' + what + '; на основании: ' + basis + '; ' + MADE).slice(0, 1000),
        'РасшифровкаПлатежа': [{ LineNumber: '1', 'ДоговорКонтрагента_Key': contract, 'СуммаПлатежа': total, 'СуммаВзаиморасчетов': total, 'КурсВзаиморасчетов': 1, 'КратностьВзаиморасчетов': '1',
          'СтавкаНДС_Key': (ppVat ? ratePP?.Ref_Key : noVat?.Ref_Key) || pl['СтавкаНДС_Key'] || ZERO, 'СуммаНДС': ppVat, 'СтатьяДвиженияДенежныхСредств_Key': pl['СтатьяДвиженияДенежныхСредств_Key'] || ZERO,
          'СчетУчетаРасчетовСКонтрагентомБУ_Key': a1 || ZERO, 'СчетУчетаРасчетовПоАвансам_Key': a2 || ZERO, 'СчетУчетаРасчетовСКонтрагентомНУ_Key': a3 || ZERO, 'СчетНаОплату_Key': invKey }] });
      if (pt?.['ВидУчетаНУ_Key']) pp['ВидУчетаНУ_Key'] = pt['ВидУчетаНУ_Key']; if (bank) pp['СчетБанк_Key'] = bank;
      const w = await call(base, 'Document_ПлатежноеПоручениеИсходящее?$format=json', 'POST', pp);
      if (!okW(w)) res.pp_error = '1С не записала платёжное поручение: ' + (w.err || 'ошибка ' + w.status);
      else { res.pp = { key: w.js.Ref_Key, number: String(w.js.Number || '').replace(/^0+/, ''), date: today(), purpose, knp: pp['КодНазначенияПлатежа'], sum: total, vat: ppVat, vat_rate: vrPP, vdate: today(), kbk: '', no_tpl: !pt }; made.push('платёжное поручение №' + res.pp.number + ' создано'); }
    }

    // 6) доверенность — только на товары; вместо заглушки пишем настоящее наименование из счёта
    if (make.poa) {
      const goods = lines.filter((l) => !l.service), person = guid(p.person_key), idoc = p.idoc || {}, days0 = Math.min(Math.max(Number(p.days) || 10, 1), 30);
      const poaEx = ex.poa;
      const idErr = (() => { const no = String(idoc.number || '').replace(/\s/g, ''), until = String(idoc.until || '');
        if (!no || !idoc.date || !idoc.by) return 'нет данных удостоверения (номер, дата выдачи, кем выдан)';
        if (/удостовер/i.test(idoc.kind || '') && !/^\d{9}$/.test(no)) return 'номер удостоверения личности — 9 цифр';
        if (/паспорт/i.test(idoc.kind || '') && !/^N\d{8}$/i.test(no)) return 'номер паспорта РК — N и 8 цифр';
        if (!/^\d{4}-\d{2}-\d{2}$/.test(until) || until < addDays(today(), days0)) return 'удостоверение действует до ' + dShort(until) + ' — раньше, чем доверенность';
        return ''; })();
      if (poaEx) res.poa_error = 'Доверенность по этому счёту уже есть: №' + poaEx.number + ' от ' + dShort(poaEx.date) + ' — новую не создаём';
      else if (!goods.length) res.poa_error = 'Доверенность не нужна: в счёте только работы и услуги';
      else if (!person) res.poa_error = 'Для доверенности не выбран человек';
      else if (idErr) res.poa_error = 'Доверенность не создана: ' + idErr;
      else {
        const until = addDays(today(), days0), idTxt = (idoc.kind || 'Удостоверение личности') + ' № ' + String(idoc.number).trim() + ' от ' + dShort(idoc.date) + ', выдано ' + idoc.by + ', действительно до ' + dShort(idoc.until);
        const pd: any = stamp({ Date: today() + 'T12:00:00', Posted: false, DeletionMark: false, 'Организация_Key': org, 'Контрагент_Key': cp.Ref_Key, 'ДоговорКонтрагента_Key': contract, 'ДатаДействия': until + 'T00:00:00',
          'НаПолучениеОт': String(cp['НаименованиеПолное'] || cp.Description || '').slice(0, 300), 'ПоДокументу': ('Счет на оплату от поставщика №' + number + ' от ' + dLong(idate)).slice(0, 200), 'ДокументОснование_Key': invKey,
          'ФизЛицо_Key': person, 'СтруктурнаяЕдиница_Key': acc.Ref_Key, 'Комментарий': MADE,   // решение Жанны 21.11.2026: в комментарии доверенности — только это
          'Товары': goods.map((l, i) => ({ LineNumber: String(i + 1), ...(l.stub ? { 'НаименованиеТовара': l.name.slice(0, 1000), 'НаименованиеТовара_Type': 'Edm.String' } : { 'НаименованиеТовара': l.n.Ref_Key, 'НаименованиеТовара_Type': 'StandardODATA.Catalog_Номенклатура' }), 'ЕдиницаПоКлассификатору_Key': l.n['БазоваяЕдиницаИзмерения_Key'] || unitKey(l.unit) || ZERO, 'Количество': l.qty })) });
        const w = await call(base, 'Document_Доверенность?$format=json', 'POST', pd);
        if (!okW(w)) res.poa_error = '1С не записала доверенность: ' + (w.err || 'ошибка ' + w.status);
        else {
          const pn = await call(base, "Catalog_ФизическиеЛица(guid'" + person + "')?$format=json&$select=Description");
          res.poa = { key: w.js.Ref_Key, number: String(w.js.Number || '').replace(/^0+/, ''), date: today(), until, person: pn.js?.Description || '', id: idTxt, by_doc: pd['ПоДокументу'], from: pd['НаПолучениеОт'], items: goods.map((l) => ({ name: l.name, unit: l.unit, qty: l.qty })) };
          made.push('доверенность №' + res.poa.number + ' создана');
        }
      }
    }
    // 7) реквизиты для печатных форм и файла в банк
    if (res.pp || res.poa) res.print = await printOf(org, acc.Ref_Key, cp.Ref_Key, cpAcc ? cpAcc.Ref_Key : '');
    return j(res);
  } catch (e) { return j({ ok: false, error: String((e as Error).message || e) }); }
}));
