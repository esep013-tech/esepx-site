// Общий модуль: «Даты запрета изменения» в 1С клиента — переключает САЙТ, а не робот (решение Жанны 11.12.2026 10:01,
// карточка docs/tasks/2026-12-11-daty-zapreta-sait.md; одно действие в 1С — одна функция для всех, решение Жанны 01.12.2026).
// Подключают robot-api (daty_off / daty_restore от робота «Диагностика поступлений и реализаций») и onec-enroll
// (daty_check — кнопка администратора ESEP «Проверить даты запрета», daty_watch — сторож-страховка) и orchestrator (остановка «Диагностики»).
//
// Константы 1С (БП для Казахстана 3.0): ИспользоватьДатыЗапретаИзменения (галочка «Даты запрета изменения») и
// ПрименятьДатуЗапретаДляПолныхПрав («Применять дату запрета для полных прав»). Ходим через onecFetch — пароль «Робота» этой базы.
// Чтение: GET Constant_<Имя>, ответ {"Value": …} или {"value": [{"Value": …}]}. Запись: PATCH Constant_<Имя> {"Value": …};
// 400 / 405 / 501 — PUT с тем же телом. После записи значение всегда перечитывается: «200», но значение другое — ошибка.
// Исходные значения — в private.daty_zapreta (по базе): выключила — запомнила; уже выключено сайтом (off / error) — исходные не перезаписываются.
// Пароль и заголовок Authorization сюда не попадают (только в onecFetch); в ответах и журналах — только имена констант и true/false.
import { onecBase, onecFetch } from './onec_auth.ts';
import { uipathActive, uipathFake, uipathReady, uipathToken } from './uipath.ts';

export const DATY_USE = 'ИспользоватьДатыЗапретаИзменения';
export const DATY_FULL = 'ПрименятьДатуЗапретаДляПолныхПрав';
const LABEL: Record<string, string> = { [DATY_USE]: '«Даты запрета изменения»', [DATY_FULL]: '«Применять дату запрета для полных прав»' };
export const DATY_NO_ODATA = 'В составе OData нет констант дат запрета — подключите 1С заново («Карточка фирмы» → «1С» → «Подключить заново»)';
const WHERE = 'Администрирование → Настройки пользователей и прав → Даты запрета изменения';

export class DatyError extends Error {
  code: string;
  constructor(code: string, message: string) { super(message); this.code = code; this.name = 'DatyError'; }
}
const yn = (v: boolean) => (v ? 'да' : 'нет');
const short = (t: string) => { const s = String(t || '').replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim(); return s.length > 200 ? s.slice(0, 200) : s; };

// запрос в 1С: сеть / тайм-аут — понятным текстом (а не «AbortError»)
async function call(base: string, path: string, o: { method?: string; body?: unknown } = {}) {
  try { return await onecFetch(base, path, { ...o, ms: 40000 }); }
  catch (e) {
    const m = String((e as Error)?.message || e);
    if ((e as Error)?.name === 'OnecError') throw new DatyError('onec', m);
    throw new DatyError('net', '1С не ответила: ' + (/abort/i.test(m) ? 'нет ответа 40 секунд' : m.slice(0, 200)));
  }
}
function checkCode(status: number, text: string, name: string) {
  if (status === 401) throw new DatyError('no_odata', '1С не пустила «Робота» в OData (HTTP 401) — ' + DATY_NO_ODATA);
  if (status === 403) throw new DatyError('no_odata', 'у «Робота» нет прав OData на константу ' + name + ' (HTTP 403) — ' + DATY_NO_ODATA);
  if (status === 404 || status === 400) throw new DatyError('no_odata', DATY_NO_ODATA + ' (константа ' + name + ', HTTP ' + status + ')');
  if (status < 200 || status >= 300) throw new DatyError('onec', '1С ответила ошибкой ' + status + ' на константу ' + name + (short(text) ? ': ' + short(text) : ''));
}

// значение константы
export async function datyRead(url: string, name: string): Promise<boolean> {
  const r = await call(url, 'Constant_' + name + '?$format=json');
  checkCode(r.status, r.text, name);
  let j: any = null; try { j = JSON.parse(r.text); } catch { /* ниже — понятная ошибка */ }
  let v = j && typeof j === 'object' ? j.Value : undefined;
  if (v === undefined && j && Array.isArray(j.value) && j.value.length) v = j.value[0]?.Value;
  if (typeof v !== 'boolean') throw new DatyError('onec', '1С вернула непонятное значение константы ' + name);
  return v;
}

// записать и перечитать; method / status — чем записалось (для кнопки проверки)
export async function datyWrite(url: string, name: string, value: boolean): Promise<{ method: string; status: number; patch?: number }> {
  const path = 'Constant_' + name + '?$format=json', body = { Value: value };
  let method = 'PATCH', r = await call(url, path, { method, body }), patch: number | undefined;
  if (r.status === 400 || r.status === 405 || r.status === 501) {
    patch = r.status;
    console.log('daty: PATCH', name, 'не принят (HTTP ' + r.status + ') — PUT');
    method = 'PUT'; r = await call(url, path, { method, body });
  }
  checkCode(r.status, r.text, name);
  if (await datyRead(url, name) !== value) throw new DatyError('not_changed', '1С приняла запись константы ' + name + ' (' + method + ', HTTP ' + r.status + '), но значение не изменилось');
  return { method, status: r.status, patch };
}

type Db = { rpc: (fn: string, args?: Record<string, unknown>) => PromiseLike<{ data: any; error: { message: string } | null }> };
async function rpc(db: Db, fn: string, args: Record<string, unknown>) {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new DatyError('db', 'база кабинета: ' + error.message);
  return data;
}
const errText = (e: unknown) => String((e as Error)?.message || e).slice(0, 400);

// Выключить на время загрузки. Уже выключено сайтом (запись off / error) — исходные из записи, база снова «выключено».
// В базе и так выключено, записи нет — ничего не меняем (changed:false). Запись в 1С не удалась — сразу пробуем вернуть.
export async function datyOff(db: Db, url: string, run: string) {
  const base = onecBase(url);
  const row = await rpc(db, 'daty_get', { p_base: base });
  const now = { use: await datyRead(base, DATY_USE), full: await datyRead(base, DATY_FULL) };
  const prev = !!row && row.status !== 'restored';
  if (!prev && !now.use) return { ok: true, changed: false, was: now, text: '«Даты запрета изменения» в базе выключены — ничего не меняю' };
  const r = await rpc(db, 'daty_begin', { p_base: base, p_use: now.use, p_full: now.full, p_run: run });
  const was = { use: !!r?.use_was, full: !!r?.full_was };
  if (now.use) {
    try { await datyWrite(base, DATY_USE, false); }
    catch (e) { const back = await datyRestore(db, base); throw new DatyError((e as DatyError).code || 'onec', errText(e) + (back.ok ? '' : '; ' + back.error)); }
  }
  return { ok: true, changed: true, prev, was,
    text: '«Даты запрета изменения» выключены на время загрузки (было: ' + DATY_USE + '=' + was.use + ', ' + DATY_FULL + '=' + was.full + ')'
      + (prev ? '; прошлый раз их не вернули — исходные значения из прошлого раза' : '') };
}

// Вернуть исходные значения базы и проверить чтением. Записи нет / уже возвращено — нечего делать.
// Не бросает: ошибка → запись error, первая ошибка случая — в «Управление → Ошибки» (повторы сторожа не плодят записи).
export async function datyRestore(db: Db, url: string): Promise<{ ok: boolean; nothing?: boolean; text?: string; error?: string; back?: { use: boolean; full: boolean }; writes?: string[] }> {
  let base = '';
  try { base = onecBase(url); } catch (e) { return { ok: false, error: errText(e) }; }
  let row: any;
  try { row = await rpc(db, 'daty_get', { p_base: base }); } catch (e) { return { ok: false, error: errText(e) }; }
  if (!row || row.status === 'restored') return { ok: true, nothing: true, text: 'даты запрета этой базы сайт не выключал — возвращать нечего' };
  const want: Record<string, boolean> = { [DATY_FULL]: !!row.full_was, [DATY_USE]: !!row.use_was };
  const writes: string[] = [];
  try {
    for (const name of [DATY_FULL, DATY_USE]) {
      if (await datyRead(base, name) !== want[name]) { const w = await datyWrite(base, name, want[name]); writes.push(name + '=' + want[name] + ' (' + w.method + ', HTTP ' + w.status + ')'); }
    }
    await rpc(db, 'daty_done', { p_base: base, p_ok: true, p_error: null });
    return { ok: true, back: { use: want[DATY_USE], full: want[DATY_FULL] }, writes,
      text: 'даты запрета изменения возвращены как были (' + DATY_USE + '=' + want[DATY_USE] + ', ' + DATY_FULL + '=' + want[DATY_FULL] + ')' };
  } catch (e) {
    const text = '«Даты запрета изменения» в 1С не вернулись как были: ' + errText(e)
      + '. Сайт повторит сам; срочно — проверьте в 1С: ' + WHERE + '.';
    try {
      const d = await rpc(db, 'daty_done', { p_base: base, p_ok: false, p_error: errText(e) });
      if (d?.first) await rpc(db, 'daty_error_log', { p_base: base, p_text: text });
    } catch (e2) { console.log('daty: ошибку возврата не записать —', errText(e2)); }
    return { ok: false, error: text, writes };
  }
}

// Вернуть сразу (решение Жанны 11.12.2026 10:09): сервер узнал об ошибке по фирме (robot-api error от «Диагностики») — базы последнего запуска
// робота (who = 'run': робот работает с одной фирмой за раз, выключенная база этого запуска — та, где ошибка); узнал об остановке
// («Остановить» с прерыванием, задание UiPath ушло в Stopped / Faulted) — все выключенные базы (who = 'all'). Выключено не было — ничего.
export async function datyRestoreOpen(db: Db, who: 'run' | 'all', why: string) {
  const o = await rpc(db, 'daty_open', {});
  const lastRun = String(o?.last?.run || '');
  const items = ((Array.isArray(o?.items) ? o.items : []) as any[]).filter((it) => who === 'all' || (!!lastRun && it.run === lastRun));
  let restored = 0; const errors: string[] = [];
  for (const it of items) {
    const r = await datyRestore(db, String(it.base));
    let host = '?'; try { host = new URL(String(it.base)).host; } catch { /* без хоста */ }
    if (r.ok) restored++; else errors.push(host + ': ' + (r.error || 'ошибка'));
    console.log('daty restore (' + why + ')', host, r.ok ? (r.nothing ? 'nothing' : 'restored') : 'error');
  }
  return { ok: !errors.length, restored, errors };
}

// Сторож-страховка (расписание daty-watch, раз в 2 минуты; запрос уходит, только когда есть выключенные базы): сервер не узнал о конце —
// база выключена, а идущего запуска «Диагностики» по ней нет — вернуть. Возврат не удался — повтор не чаще раза в 10 минут.
// «Идёт» = запись принадлежит последнему запуску робота (daty_seen) и задание «Диагностики» в UiPath активно; UiPath не спросить
// (тест, нет доступа) — последний запрос робота был меньше 30 минут назад.
export async function datyWatch(db: Db) {
  const due = await rpc(db, 'daty_due', {});
  const items: any[] = Array.isArray(due?.items) ? due.items : [];
  if (!items.length) return { ok: true, due: 0, restored: 0, busy: 0, errors: [] as string[] };
  let diag: boolean | null = null;
  if (!uipathFake() && uipathReady()) {
    try { diag = (await uipathActive(await uipathToken())).some((j: any) => /Диагност/i.test(String(j.release || ''))); }
    catch (e) { console.log('daty watch: UiPath не ответил —', errText(e)); diag = null; }
  }
  const last = due?.last || null, lastRun = String(last?.run || ''), lastAt = Date.parse(String(last?.at || '')) || 0;
  const alive = diag === null ? Date.now() - lastAt < 30 * 60e3 : diag;
  let restored = 0, busy = 0; const errors: string[] = [];
  for (const it of items) {
    if (it.run && lastRun && it.run === lastRun && alive) { busy++; continue; }
    const r = await datyRestore(db, String(it.base));
    let host = '?'; try { host = new URL(String(it.base)).host; } catch { /* без хоста */ }
    if (r.ok) restored++; else errors.push(host + ': ' + (r.error || 'ошибка'));
    console.log('daty watch', host, r.ok ? 'restored' : 'error');
  }
  return { ok: true, due: items.length, restored, busy, errors, uipath: diag };
}

// Кнопка администратора ESEP «Проверить даты запрета»: прочитать обе галочки, выключить «Даты запрета изменения» (если включена) и сразу
// вернуть как было. Галочка уже снята — записать то же «нет» (проверка, что 1С принимает запись константы). Шаги — для показа.
export async function datyCheck(db: Db, url: string, who: string) {
  const steps: { ok: boolean; text: string }[] = [];
  const base = onecBase(url);
  const row = await rpc(db, 'daty_get', { p_base: base });
  if (row && row.status !== 'restored') {
    const at = row.off_at ? new Date(row.off_at).toLocaleString('ru-RU', { timeZone: 'Asia/Almaty', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) : '';
    steps.push({ ok: false, text: 'Даты запрета этой базы сейчас выключены сайтом' + (at ? ' (с ' + at + ')' : '') + (row.status === 'error' ? ', прошлый возврат не удался: ' + (row.error || '') : ', идёт загрузка роботом')
      + '. Проверку не начинаю — сайт вернёт их сам.' });
    return { ok: false, steps };
  }
  let now: { use: boolean; full: boolean };
  try {
    now = { use: await datyRead(base, DATY_USE), full: await datyRead(base, DATY_FULL) };
    steps.push({ ok: true, text: '1. Было: ' + LABEL[DATY_USE] + ' — ' + yn(now.use) + ', ' + LABEL[DATY_FULL] + ' — ' + yn(now.full) });
  } catch (e) { steps.push({ ok: false, text: '1. Прочитать не удалось: ' + errText(e) }); return { ok: false, steps }; }
  if (!now.use) {
    try {
      const w = await datyWrite(base, DATY_USE, false);
      steps.push({ ok: true, text: '2. ' + LABEL[DATY_USE] + ' и так снята — записал то же «нет» для проверки: ' + w.method + (w.patch ? ' (PATCH не принят, HTTP ' + w.patch + ')' : '') + ', HTTP ' + w.status + ', перечитано — «нет»' });
      steps.push({ ok: true, text: '3. Возвращать нечего — в 1С всё как было' });
      return { ok: true, steps };
    } catch (e) { steps.push({ ok: false, text: '2. Запись не принята: ' + errText(e) }); return { ok: false, steps }; }
  }
  await rpc(db, 'daty_begin', { p_base: base, p_use: now.use, p_full: now.full, p_run: 'check:' + who });
  let ok = true;
  try {
    const w = await datyWrite(base, DATY_USE, false);
    steps.push({ ok: true, text: '2. Выключил ' + LABEL[DATY_USE] + ': ' + w.method + (w.patch ? ' (PATCH не принят, HTTP ' + w.patch + ')' : '') + ', HTTP ' + w.status + ', перечитано — «нет»' });
  } catch (e) { ok = false; steps.push({ ok: false, text: '2. Выключить не удалось: ' + errText(e) }); }
  const r = await datyRestore(db, base);
  if (r.ok) {
    let after = '';
    try { after = LABEL[DATY_USE] + ' — ' + yn(await datyRead(base, DATY_USE)) + ', ' + LABEL[DATY_FULL] + ' — ' + yn(await datyRead(base, DATY_FULL)); } catch (e) { after = 'перечитать не удалось: ' + errText(e); }
    steps.push({ ok: true, text: '3. Вернул как было' + (r.writes && r.writes.length ? ' (' + r.writes.join('; ') + ')' : ' (менять не пришлось)') + '. Сейчас: ' + after });
  } else { ok = false; steps.push({ ok: false, text: '3. ' + (r.error || 'Вернуть не удалось') }); }
  return { ok, steps };
}
