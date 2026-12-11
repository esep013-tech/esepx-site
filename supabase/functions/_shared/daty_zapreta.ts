// Общий модуль: «Даты запрета изменения» в 1С клиента — только ЧТЕНИЕ (решение Жанны 11.12.2026 10:27, карточка docs/tasks/2026-12-11-daty-zapreta-sait.md).
// 1С не принимает запись констант дат запрета через OData (trever, 11.12.2026 10:26: PATCH / PUT / POST / Constant_X() — 405 «Использованный HTTP метод
// запрещен в данном контексте»), поэтому галочки клиента сайт и роботы НЕ трогают никогда. Вместо этого обработка «Подключение ESEP»
// задаёт «Роботу» свою дату запрета 01.01.2000 (регистр сведений ДатыЗапретаИзменения) — загрузка ЭСФ в закрытый период работает только у «Робота».
// Подключает onec-enroll (daty_check — кнопка администратора ESEP «Проверить даты запрета»).
//
// Константы 1С (БП для Казахстана 3.0): ИспользоватьДатыЗапретаИзменения (галочка «Даты запрета изменения») и
// ПрименятьДатуЗапретаДляПолныхПрав («Применять дату запрета для полных прав»). Регистр сведений ДатыЗапретаИзменения (БСП):
// измерения Раздел, Объект, Пользователь (составной: пользователь / группа / «Для всех пользователей» …), ресурс ДатаЗапрета.
// Ходим через onecFetch — пароль «Робота» этой базы. Пароль и заголовок Authorization сюда не попадают; в ответах — имена, да/нет и даты.
import { onecBase, onecFetch } from './onec_auth.ts';

export const DATY_USE = 'ИспользоватьДатыЗапретаИзменения';
export const DATY_FULL = 'ПрименятьДатуЗапретаДляПолныхПрав';
export const DATY_REG = 'InformationRegister_ДатыЗапретаИзменения';
const LABEL: Record<string, string> = { [DATY_USE]: '«Даты запрета изменения»', [DATY_FULL]: '«Применять дату запрета для полных прав»' };
const AGAIN = 'подключите 1С заново («Карточка фирмы» → «1С» → «Подключить заново») — обработка откроет это в OData';
const ROBOT = 'Робот';

export class DatyError extends Error {
  code: string;
  constructor(code: string, message: string) { super(message); this.code = code; this.name = 'DatyError'; }
}
const yn = (v: boolean) => (v ? 'да' : 'нет');
const short = (t: string) => { const s = String(t || '').replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim(); return s.length > 200 ? s.slice(0, 200) : s; };
const errText = (e: unknown) => String((e as Error)?.message || e);

// what — в родительном падеже («константы …», «регистра …»)
// запрос в 1С: сеть / тайм-аут — понятным текстом (а не «AbortError»)
async function call(base: string, path: string) {
  // по базе, не по фирме: «Проверить даты запрета» — только администратор ESEP (onec-enroll daty_check проверяет право)
  try { return await onecFetch(base, path, { ms: 40000, base: true }); }
  catch (e) {
    const m = errText(e);
    if ((e as Error)?.name === 'OnecError') throw new DatyError('onec', m);
    throw new DatyError('net', '1С не ответила: ' + (/abort/i.test(m) ? 'нет ответа 40 секунд' : m.slice(0, 200)));
  }
}
function checkCode(status: number, text: string, what: string) {
  if (status === 401) throw new DatyError('no_odata', '1С не пустила «Робота» в OData (HTTP 401)');
  if (status === 403) throw new DatyError('no_odata', 'у «Робота» нет прав OData (HTTP 403): ' + what);
  if (status === 404 || status === 400) throw new DatyError('no_odata', what + ' нет в составе OData (HTTP ' + status + ') — ' + AGAIN);
  if (status < 200 || status >= 300) throw new DatyError('onec', '1С ответила ошибкой ' + status + ' (' + what + ')' + (short(text) ? ': ' + short(text) : ''));
}
function parse(text: string, what: string): any {
  try { return JSON.parse(text); } catch { throw new DatyError('onec', 'непонятный ответ 1С (' + what + ')'); }
}

// значение константы
export async function datyRead(url: string, name: string): Promise<boolean> {
  const what = 'константы ' + name;
  const r = await call(url, 'Constant_' + name + '?$format=json');
  checkCode(r.status, r.text, what);
  const j = parse(r.text, what);
  let v = j && typeof j === 'object' ? j.Value : undefined;
  if (v === undefined && j && Array.isArray(j.value) && j.value.length) v = j.value[0]?.Value;
  if (typeof v !== 'boolean') throw new DatyError('onec', '1С вернула непонятное значение константы ' + name);
  return v;
}

// «Робот» в справочнике «Пользователи» (Ref_Key) — пустая строка, если нет
async function robotRef(url: string): Promise<string> {
  const what = 'справочника «Пользователи»';
  const r = await call(url, "Catalog_Пользователи?$format=json&$select=Ref_Key,Description,DeletionMark&$filter=" + encodeURIComponent("Description eq '" + ROBOT + "'"));
  checkCode(r.status, r.text, what);
  const rows = (parse(r.text, what)?.value ?? []) as any[];
  const x = rows.find((u) => !u.DeletionMark) || rows[0];
  return x ? String(x.Ref_Key || '') : '';
}

// Записи регистра дат запрета: «для всех пользователей» и личные «Робота». Составное измерение «Пользователь» в OData — значение
// (GUID пользователя или имя значения перечисления «ДляВсехПользователей») и Пользователь_Type.
type Rec = { date: string; razdel: string; obj: string };
async function regRead(url: string, robot: string): Promise<{ all: Rec[]; robot: Rec[] }> {
  const what = 'регистра «Даты запрета изменения»';
  const r = await call(url, DATY_REG + '?$format=json&$top=1000');
  checkCode(r.status, r.text, what);
  const rows = (parse(r.text, what)?.value ?? []) as any[];
  const rec = (x: any): Rec => ({ date: String(x.ДатаЗапрета || '').slice(0, 10), razdel: String(x.Раздел || ''), obj: String(x.Объект || '') });
  const all = rows.filter((x) => String(x.Пользователь || '') === 'ДляВсехПользователей').map(rec);
  const mine = robot ? rows.filter((x) => String(x.Пользователь || '').toLowerCase() === robot.toLowerCase()).map(rec) : [];
  return { all, robot: mine };
}
const ruDate = (d: string) => (/^\d{4}-\d{2}-\d{2}$/.test(d) ? d.slice(8, 10) + '.' + d.slice(5, 7) + '.' + d.slice(0, 4) : d || '—');
const dates = (a: Rec[]) => [...new Set(a.map((x) => ruDate(x.date)))].join(', ');

// Кнопка администратора ESEP «Проверить даты запрета»: только читает. Обе галочки, записи регистра «для всех пользователей» и личные «Робота».
// ok — даты запрета «Роботу» не мешают: не применяются к полным правам или у «Робота» своя дата на каждую запись «для всех пользователей».
export async function datyCheck(url: string) {
  const base = onecBase(url);
  const steps: { ok: boolean; text: string }[] = [];
  let use: boolean, full: boolean;
  try {
    use = await datyRead(base, DATY_USE); full = await datyRead(base, DATY_FULL);
    steps.push({ ok: true, text: '1. ' + LABEL[DATY_USE] + ' — ' + yn(use) + ', ' + LABEL[DATY_FULL] + ' — ' + yn(full)
      + (use && full ? ': даты запрета применяются и к полным правам — «Роботу» нужна своя дата' : ': «Роботу» (полные права) даты запрета не мешают') });
  } catch (e) { steps.push({ ok: false, text: '1. Константы прочитать не удалось: ' + errText(e) }); return { ok: false, steps }; }
  let reg: { all: Rec[]; robot: Rec[] }, ref = '';
  try {
    ref = await robotRef(base);
    reg = await regRead(base, ref);
  } catch (e) {
    steps.push({ ok: false, text: '2. ' + errText(e) });
    return { ok: !(use && full), steps };
  }
  steps.push({ ok: true, text: '2. Для всех пользователей: ' + (reg.all.length ? 'записей — ' + reg.all.length + ', дата ' + dates(reg.all) : 'дат запрета нет') });
  if (!ref) {
    steps.push({ ok: !(use && full), text: '3. Пользователя «' + ROBOT + '» в 1С нет — подключите 1С' });
    return { ok: !(use && full), steps };
  }
  // своя дата «Робота» — на каждую пару Раздел/Объект записей «для всех пользователей»
  const key = (x: Rec) => x.razdel + '|' + x.obj;
  const have = new Set(reg.robot.map(key));
  const miss = reg.all.filter((x) => !have.has(key(x))).length;
  const robotOk = reg.robot.length > 0 && miss === 0;
  const text = reg.robot.length
    ? 'У «Робота» своя дата: ' + dates(reg.robot) + (miss ? '; не на все записи «для всех пользователей» (без своей даты: ' + miss + ') — подключите 1С заново' : '')
    : 'У «Робота» своей даты нет' + (!reg.all.length ? ' (и не нужна: дат запрета в базе нет)'
      : !(use && full) ? ' (сейчас не мешает: даты запрета не применяются к полным правам)'
      : ' — подключите 1С заново или задайте вручную: Администрирование → Настройки пользователей и прав → Даты запрета изменения → «Для отдельных пользователей» → «Робот» — 01.01.2000');
  steps.push({ ok: robotOk || !reg.all.length || !(use && full), text: '3. ' + text });
  return { ok: !(use && full) || robotOk || !reg.all.length, steps };
}
