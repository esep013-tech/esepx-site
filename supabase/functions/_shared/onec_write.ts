// Общий модуль: запись в 1С по OData — одно действие, одна функция для всех (решение Жанны 01.12.2026).
// Подключает robot-1c (действия кабинета «Оригинал есть» и «Привязать» у подсказок роботов). Логин 1С — секреты ONEC_USER, ONEC_PASSWORD
// (пароль может быть пустым — тестовая 1С). Ничего в 1С не удаляем; проведённые документы не перепроводим.
//
// Журнал отсутствующих оригиналов читает (robot-1c → missingDocs) и пишет здесь ровно те же объекты:
//   принцип 'esep' — регистр сведений «Дополнительные сведения» (InformationRegister_ДополнительныеСведения: Объект, Свойство, Значение),
//      свойства берутся из набора доп. сведений документа (Catalog_НаборыДополнительныхРеквизитовИСведений, PredefinedDataName
//      «Документ_РеализацияТоваровУслуг» / «Документ_ПоступлениеТоваровУслуг»): «дов» в названии — доверенность, «оригинал|наличие» — сам документ;
//   принцип '1c' — регистр «Состояния оригиналов первичных документов» (общее состояние, ОбщееСостояние = true), состояние «Оригинал получен».

const USER = Deno.env.get('ONEC_USER') || '';
const PASS = Deno.env.get('ONEC_PASSWORD') || '';
export const onecReady = () => !!USER && !!PASS;   // пустой пароль = не задан (решение Жанны 09.12.2026)

function basic() { const b = new TextEncoder().encode(USER + ':' + PASS); let s = ''; b.forEach((x) => (s += String.fromCharCode(x))); return 'Basic ' + btoa(s); }
const enc = encodeURIComponent;
export type OneCRes = { status: number; js: any; err: string };
export async function onecCall(base: string, path: string, method = 'GET', body?: unknown): Promise<OneCRes> {
  const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), 50000);
  try {
    const r = await fetch(base.replace(/\/+$/, '') + '/odata/standard.odata/' + path, { method, headers: { Accept: 'application/json', Authorization: basic(), ...(body ? { 'Content-Type': 'application/json' } : {}) }, body: body ? JSON.stringify(body) : undefined, signal: ctl.signal });
    const txt = await r.text(); let js: any = null; try { js = JSON.parse(txt); } catch { /* не JSON */ }
    const err = js && js['odata.error'] ? String(js['odata.error'].message?.value || '') : '';
    return { status: r.status, js, err: err || (r.ok ? '' : txt.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 300)) };
  } catch (e) {
    return { status: 0, js: null, err: (e as Error).name === 'AbortError' ? '1С не ответила за 50 секунд' : '1С недоступна: ' + (e as Error).message };
  } finally { clearTimeout(t); }
}
// понятный текст ошибки записи
export function onecErr(r: OneCRes, what: string) {
  if (r.status === 401) return '1С: нет такого пользователя или неверный пароль';
  if (r.status === 403) return '1С не дала записать ' + what + ': у пользователя кабинета в 1С нет прав на запись';
  if (r.status === 404 || (r.status === 400 && /не найден|not found|Неизвестн/i.test(r.err))) return '1С: ' + what + ' — объект не открыт для кабинета в OData (Администрирование → Обслуживание → «Настройка автоматического REST-сервиса» → «Состав»)';
  if (!r.status) return r.err;
  return '1С не записала ' + what + (r.err ? ': ' + r.err : ' (ошибка ' + r.status + ')');
}
const isEmptyKey = (k: any) => !k || /^0{8}-0{4}-0{4}-0{4}-0{12}$/.test(String(k));
const isUndef = (t: any) => !t || /Undefined$/.test(String(t));
const guidOk = (k: any) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(k || ''));

// ---------- Журнал отсутствующих оригиналов ----------
// [название в кабинете, объект OData, предопределённый набор доп. сведений]
export const ORIG_DOCS: [string, string, string][] = [['Реализация', 'Document_РеализацияТоваровУслуг', 'Документ_РеализацияТоваровУслуг'], ['Поступление', 'Document_ПоступлениеТоваровУслуг', 'Документ_ПоступлениеТоваровУслуг']];
export type OrigProps = Record<string, { doc: string[]; poa: string[] }>;
// свойства «Оригинал…» и «…дов…» из набора доп. сведений документа. Одна функция и для чтения (робот), и для записи (кабинет).
// get — чтение OData (у робота — своя функция с его текстами ошибок). Свойства со словом «оригинал» — первыми (в них и пишем).
export async function origProps(get: (path: string) => Promise<any[]>): Promise<OrigProps> {
  const sets = await get('Catalog_НаборыДополнительныхРеквизитовИСведений?$format=json&$select=Ref_Key,PredefinedDataName,ДополнительныеСведения');
  const ch = await get('ChartOfCharacteristicTypes_ДополнительныеРеквизитыИСведения?$format=json&$select=Ref_Key,Description,ЭтоДополнительноеСведение&$filter=' + enc('DeletionMark eq false'));
  const nm = new Map<string, string>(ch.filter((p: any) => p['ЭтоДополнительноеСведение']).map((p: any) => [p.Ref_Key, String(p.Description || '')]));
  const out: OrigProps = {};
  for (const [ru, , pre] of ORIG_DOCS) {
    const s = sets.find((x: any) => x.PredefinedDataName === pre); const p = { doc: [] as string[], poa: [] as string[] };
    for (const r of (s && s['ДополнительныеСведения']) || []) {
      const k = String(r['Свойство_Key'] || ''), n = nm.get(k); if (!n) continue;
      if (/дов/i.test(n)) p.poa.push(k); else if (/оригинал|наличие/i.test(n)) p.doc.push(k);
    }
    const first = (a: string[]) => a.sort((x, y) => Number(!/оригинал/i.test(nm.get(x) || '')) - Number(!/оригинал/i.test(nm.get(y) || '')));
    first(p.doc); first(p.poa);
    out[ru] = p;
  }
  return out;
}

// доп. сведение документа = Да (булево). Запись регистра: POST (1С записывает менеджером записи — существующая запись заменяется);
// не вышло — PATCH по ключу записи (Объект + Свойство). Ничего не удаляется.
export async function origSetEsep(base: string, obj: string, key: string, prop: string): Promise<{ ok: boolean; error?: string }> {
  if (!guidOk(key) || !guidOk(prop)) return { ok: false, error: 'неверная ссылка на документ' };
  const rec = { 'Объект': key, 'Объект_Type': 'StandardODATA.' + obj, 'Свойство_Key': prop, 'Значение': true, 'Значение_Type': 'Edm.Boolean' };
  const w = await onecCall(base, 'InformationRegister_ДополнительныеСведения?$format=json', 'POST', rec);
  if (w.status === 200 || w.status === 201) return { ok: true };
  const p = await onecCall(base, "InformationRegister_ДополнительныеСведения(Объект=cast(guid'" + key + "', '" + obj + "'),Свойство_Key=guid'" + prop + "')?$format=json", 'PATCH', { 'Значение': true, 'Значение_Type': 'Edm.Boolean' });
  if (p.status === 200 || p.status === 204) return { ok: true };
  return { ok: false, error: onecErr(w.status === 404 || w.status === 403 ? w : p, 'доп. сведение «Оригинал»') };
}

// учёт оригиналов 1С: общее состояние документа = «Оригинал получен». Есть запись общего состояния — берём её как есть и меняем
// только состояние и дату изменения; нет — новая запись (Владелец, ОбщееСостояние = true).
const gotCache = new Map<string, string>();
export async function origSet1c(base: string, obj: string, key: string): Promise<{ ok: boolean; error?: string }> {
  if (!guidOk(key)) return { ok: false, error: 'неверная ссылка на документ' };
  let got = gotCache.get(base) || '';
  if (!got) {
    const c = await onecCall(base, 'Catalog_СостоянияОригиналовПервичныхДокументов?$format=json&$select=Ref_Key,PredefinedDataName');
    if (c.status !== 200) return { ok: false, error: onecErr(c, 'состояние оригинала') };
    got = String(((c.js.value || []).find((x: any) => x.PredefinedDataName === 'ОригиналПолучен') || {}).Ref_Key || '');
    if (!got) return { ok: false, error: 'в 1С нет состояния «Оригинал получен»' };
    gotCache.set(base, got);
  }
  const REG = 'InformationRegister_СостоянияОригиналовПервичныхДокументов';
  const cur = await onecCall(base, REG + '?$format=json&$filter=' + enc("Владелец eq cast(guid'" + key + "', '" + obj + "') and ОбщееСостояние eq true"));
  if (cur.status !== 200) return { ok: false, error: onecErr(cur, 'состояние оригинала') };
  const old = (cur.js.value || [])[0];
  const now = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 19);   // время Казахстана, как пишет 1С
  let rec: any;
  if (old) {
    rec = {};
    for (const [k, v] of Object.entries(old)) if (!k.includes('@') && !k.startsWith('odata.') && (v === null || typeof v !== 'object')) rec[k] = v;
    rec['Состояние_Key'] = got; rec['ДатаПоследнегоИзменения'] = now;
  } else rec = { 'Владелец': key, 'Владелец_Type': 'StandardODATA.' + obj, 'ОбщееСостояние': true, 'Состояние_Key': got, 'ДатаПоследнегоИзменения': now };
  const w = await onecCall(base, REG + '?$format=json', 'POST', rec);
  if (w.status === 200 || w.status === 201) return { ok: true };
  return { ok: false, error: onecErr(w, 'состояние «Оригинал получен»') };
}

// «Оригинал есть» по строкам журнала. it — строки из отчёта робота (что именно нет: miss — документ и/или доверенность).
// По каждой строке свой ответ: одна не записалась — остальные пишутся дальше.
export async function origMark(base: string, mode: string, items: any[]): Promise<{ key: string; ok: boolean; error?: string }[]> {
  const out: { key: string; ok: boolean; error?: string }[] = [];
  let props: OrigProps | null = null;
  if (mode !== '1c') {
    try {
      props = await origProps(async (p) => { const r = await onecCall(base, p); if (r.status !== 200) throw new Error(onecErr(r, 'доп. сведения')); return r.js.value || []; });
    } catch (e) { return items.map((x) => ({ key: String(x.key), ok: false, error: (e as Error).message })); }
  }
  for (let i = 0; i < items.length; i += 4) {
    await Promise.all(items.slice(i, i + 4).map(async (x) => {
      const d = ORIG_DOCS.find(([ru]) => ru === x.doc);
      if (!d) { out.push({ key: String(x.key), ok: false, error: 'неизвестный вид документа' }); return; }
      if (mode === '1c') { out.push({ key: String(x.key), ...(await origSet1c(base, d[1], String(x.key))) }); return; }
      const p = props![d[0]];
      const needPoa = d[0] === 'Реализация' && /доверенност/i.test(String(x.miss || ''));
      const needDoc = String(x.miss || '') !== 'Доверенность';
      if (needDoc && !p.doc.length) { out.push({ key: String(x.key), ok: false, error: 'в 1С нет доп. сведения «Оригинал…» у этого вида документа' }); return; }
      if (needPoa && !p.poa.length) { out.push({ key: String(x.key), ok: false, error: 'в 1С нет доп. сведения про доверенность' }); return; }
      let r: { ok: boolean; error?: string } = { ok: true };
      if (needDoc) r = await origSetEsep(base, d[1], String(x.key), p.doc[0]);
      if (r.ok && needPoa) r = await origSetEsep(base, d[1], String(x.key), p.poa[0]);
      out.push({ key: String(x.key), ...r });
    }));
  }
  return out;
}
// ---------- Привязка по подсказкам роботов ----------
// Пишем только реквизит «Документ-основание» и только если он пустой (чужое основание не затираем).
// PATCH — запись документа без проведения: проведённый документ остаётся проведённым, движения не перезаписываются.
// После записи читаем документ снова: основание стоит и признак проведения не изменился.
async function setBasis(base: string, obj: string, key: string, basis: string, basisObj: string, what: string): Promise<{ ok: boolean; error?: string; already?: boolean }> {
  if (!guidOk(key) || !guidOk(basis)) return { ok: false, error: 'неверная ссылка на документ' };
  const path = obj + "(guid'" + key + "')?$format=json";
  const sel = '&$select=Ref_Key,Posted,DeletionMark,ДокументОснование,ДокументОснование_Type';
  const a = await onecCall(base, path + sel);
  if (a.status !== 200 || !a.js) return { ok: false, error: onecErr(a, what) };
  if (a.js.DeletionMark) return { ok: false, error: 'документ в 1С помечен на удаление' };
  const curB = String(a.js['ДокументОснование'] || ''), curT = String(a.js['ДокументОснование_Type'] || '');
  if (!isUndef(curT) && !isEmptyKey(curB)) {
    if (curB === basis) return { ok: true, already: true };
    return { ok: false, error: 'у документа в 1С уже указан другой документ-основание — привяжите вручную' };
  }
  const w = await onecCall(base, path, 'PATCH', { 'ДокументОснование': basis, 'ДокументОснование_Type': 'StandardODATA.' + basisObj });
  if (w.status !== 200 && w.status !== 204) return { ok: false, error: onecErr(w, what) };
  const b = await onecCall(base, path + sel);
  if (b.status === 200 && b.js) {
    if (String(b.js['ДокументОснование'] || '') !== basis) return { ok: false, error: '1С приняла запись, но основание не сохранилось — привяжите вручную' };
    if (!!b.js.Posted !== !!a.js.Posted) return { ok: false, error: 'после записи у документа изменилось проведение — проверьте документ в 1С' };
  }
  return { ok: true };
}
const dd = (iso: string) => iso ? iso.slice(8, 10) + '.' + iso.slice(5, 7) + '.' + iso.slice(0, 4) : '';
const addD = (iso: string, n: number) => new Date(Date.parse(iso.slice(0, 10) + 'T00:00:00Z') + n * 864e5).toISOString().slice(0, 10);
const days = (a: string, b: string) => Math.abs(Date.parse(a.slice(0, 10)) - Date.parse(b.slice(0, 10))) / 864e5;
const EAVR_OFF = /Отозван|Аннулир|Расторгнут/i;
async function one(base: string, obj: string, key: string, sel: string, what: string) {
  const r = await onecCall(base, obj + "(guid'" + key + "')?$format=json&$select=" + sel);
  if (r.status !== 200 || !r.js) throw new Error(onecErr(r, what));
  return r.js;
}
async function list(base: string, path: string, what: string) {
  const r = await onecCall(base, path); if (r.status !== 200) throw new Error(onecErr(r, what)); return (r.js && r.js.value) || [];
}

// «Доверенности под контролем»: доверенность — документ-основание поступления ТМЗ (так робот и считает доверенность закрытой).
// Перед записью заново проверяем по 1С то же, что дало подсказке 95 %: поставщик тот же, поступление не раньше доверенности,
// сумма поступления = сумме счёта поставщика из доверенности (±1 ₸), все товары доверенности есть в поступлении;
// счёт поступления не основание другой доверенности. Не сходится — не пишем.
export async function bindPoaToReceipt(base: string, poaKey: string, recKey: string): Promise<{ ok: boolean; error?: string; already?: boolean }> {
  if (!guidOk(poaKey) || !guidOk(recKey)) return { ok: false, error: 'неверная ссылка на документ' };
  try {
    const poa = await one(base, 'Document_Доверенность', poaKey, 'Ref_Key,Date,DeletionMark,Контрагент_Key,ДокументОснование_Key,Товары', 'доверенность');
    const rec = await one(base, 'Document_ПоступлениеТоваровУслуг', recKey, 'Ref_Key,Date,DeletionMark,Контрагент_Key,СуммаДокумента,СчетНаОплатуПоставщика_Key,Товары', 'поступление');
    if (poa.DeletionMark || rec.DeletionMark) return { ok: false, error: 'документ в 1С помечен на удаление' };
    if (String(poa['Контрагент_Key'] || '') !== String(rec['Контрагент_Key'] || '')) return { ok: false, error: 'в 1С у поступления другой поставщик — привяжите вручную' };
    if (String(rec.Date).slice(0, 10) < String(poa.Date).slice(0, 10)) return { ok: false, error: 'поступление раньше доверенности — привяжите вручную' };
    const inv = String(poa['ДокументОснование_Key'] || '');
    if (isEmptyKey(inv)) return { ok: false, error: 'у доверенности нет счёта поставщика — сумму не сверить, привяжите вручную' };
    const iv = await one(base, 'Document_СчетНаОплатуПоставщика', inv, 'Ref_Key,СуммаДокумента', 'счёт поставщика');
    if (Math.abs(Number(iv['СуммаДокумента'] || 0) - Number(rec['СуммаДокумента'] || 0)) >= 1) return { ok: false, error: 'сумма поступления не совпадает с суммой счёта поставщика — привяжите вручную' };
    const want = new Set<string>((poa['Товары'] || []).map((g: any) => String(g['НаименованиеТовара'] || '')).filter((k: string) => !isEmptyKey(k)));
    const have = new Set<string>((rec['Товары'] || []).map((g: any) => String(g['Номенклатура_Key'] || '')));
    if (!want.size || [...want].some((g) => !have.has(g))) return { ok: false, error: 'товары поступления не совпадают с доверенностью — привяжите вручную' };
    const ri = String(rec['СчетНаОплатуПоставщика_Key'] || '');
    if (!isEmptyKey(ri) && ri !== inv) {
      const other = await list(base, 'Document_Доверенность?$format=json&$select=Ref_Key&$filter=' + enc("ДокументОснование_Key eq guid'" + ri + "' and DeletionMark eq false"), 'доверенности');
      if (other.some((o: any) => o.Ref_Key !== poaKey)) return { ok: false, error: 'поступление оформлено по счёту другой доверенности — привяжите вручную' };
    }
  } catch (e) { return { ok: false, error: (e as Error).message }; }
  return setBasis(base, 'Document_ПоступлениеТоваровУслуг', recKey, poaKey, 'Document_Доверенность', 'документ-основание поступления');
}

// «Диагностика поступлений и реализаций»: реализация — документ-основание ЭАВР выданного.
// Перед записью заново проверяем по 1С: ЭАВР исходящий, не отозван/аннулирован/расторгнут; реализация того же контрагента, сумма ±1 ₸,
// дата не дальше 7 дней; к ней не прикреплён другой ЭАВР; и такая реализация у контрагента ровно одна. Не сходится — не пишем.
export async function bindEavrToSale(base: string, eavrKey: string, saleKey: string): Promise<{ ok: boolean; error?: string; already?: boolean }> {
  if (!guidOk(eavrKey) || !guidOk(saleKey)) return { ok: false, error: 'неверная ссылка на документ' };
  try {
    const ea = await one(base, 'Document_ЭлектронныйАктВыполненныхРабот', eavrKey, 'Ref_Key,Date,DeletionMark,Направление,Статус,Контрагент,ИтогоСтоимостьСУчетомКосвенныхНалогов', 'ЭАВР');
    if (ea.DeletionMark || EAVR_OFF.test(String(ea['Статус'] || ''))) return { ok: false, error: 'ЭАВР в 1С отозван, аннулирован или помечен на удаление' };
    if (String(ea['Направление'] || '') !== 'Исходящий') return { ok: false, error: 'это не ЭАВР выданный' };
    const sum = Number(ea['ИтогоСтоимостьСУчетомКосвенныхНалогов'] || 0), day = String(ea.Date || '').slice(0, 10), ck = String(ea['Контрагент'] || '');
    if (!(sum > 0) || !day || isEmptyKey(ck)) return { ok: false, error: 'у ЭАВР не прочитаны сумма, дата или контрагент — привяжите вручную' };
    const sale = await one(base, 'Document_РеализацияТоваровУслуг', saleKey, 'Ref_Key,Date,DeletionMark,Контрагент_Key,СуммаДокумента', 'реализация');
    const fit = (r: any) => !r.DeletionMark && String(r['Контрагент_Key'] || '') === ck && Math.abs(Number(r['СуммаДокумента'] || 0) - sum) < 1 && days(String(r.Date), day) <= 7;
    if (!fit(sale)) return { ok: false, error: 'реализация в 1С не совпадает с ЭАВР по контрагенту, сумме или дате (не дальше 7 дней) — привяжите вручную' };
    const busy = new Set<string>();
    for (const x of await list(base, 'Document_ЭлектронныйАктВыполненныхРабот?$format=json&$select=Ref_Key,ДокументОснование,ДокументОснование_Type,Статус&$filter='
      + enc("DeletionMark eq false and Date ge datetime'" + addD(day, -62) + "T00:00:00' and Date le datetime'" + addD(day, 62) + "T23:59:59'"), 'ЭАВР'))
      if (x.Ref_Key !== eavrKey && !isUndef(x['ДокументОснование_Type']) && !isEmptyKey(x['ДокументОснование']) && !EAVR_OFF.test(String(x['Статус'] || ''))) busy.add(String(x['ДокументОснование']));
    if (busy.has(saleKey)) return { ok: false, error: 'к этой реализации уже прикреплён другой ЭАВР — привяжите вручную' };
    const cand = (await list(base, 'Document_РеализацияТоваровУслуг?$format=json&$select=Ref_Key,Date,DeletionMark,Контрагент_Key,СуммаДокумента&$filter='
      + enc("DeletionMark eq false and Контрагент_Key eq guid'" + ck + "' and Date ge datetime'" + addD(day, -7) + "T00:00:00' and Date le datetime'" + addD(day, 7) + "T23:59:59'"), 'реализации'))
      .filter((r: any) => fit(r) && !busy.has(String(r.Ref_Key)));
    if (cand.length !== 1 || cand[0].Ref_Key !== saleKey) return { ok: false, error: 'у контрагента ' + (cand.length > 1 ? 'несколько реализаций' : 'нет реализации') + ' на эту сумму рядом с ' + dd(day) + ' — выберите и привяжите в 1С' };
  } catch (e) { return { ok: false, error: (e as Error).message }; }
  return setBasis(base, 'Document_ЭлектронныйАктВыполненныхРабот', eavrKey, saleKey, 'Document_РеализацияТоваровУслуг', 'документ-основание ЭАВР');
}
