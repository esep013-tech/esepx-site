// Общий модуль: робот на компьютере ESEP (UiPath Orchestrator) — одно действие, одна функция для всех (решение Жанны 01.12.2026).
// Подключают: orchestrator (кнопки «Управления», «Диагностика», очередь «↻ Обновить сейчас», «Проверка ключа ЭЦП» — gost_check).
// Секреты: UIPATH_CLIENT_ID, UIPATH_CLIENT_SECRET; необязательно UIPATH_ORG (esep), UIPATH_TENANT (DefaultTenant), UIPATH_FOLDER_ID (6103440).
// UIPATH_FAKE=1 — заглушка для esep-test: в cloud.uipath.com не ходим вообще (занятость и результат изображает очередь в базе).
// Пользователям названия инструментов не показываем: «робот на компьютере ESEP».

const ORG = Deno.env.get('UIPATH_ORG') || 'esep';
const TEN = Deno.env.get('UIPATH_TENANT') || 'DefaultTenant';
const FOLDER = Deno.env.get('UIPATH_FOLDER_ID') || '6103440';
const CID = Deno.env.get('UIPATH_CLIENT_ID');
const CSEC = Deno.env.get('UIPATH_CLIENT_SECRET');
const BASE = `https://cloud.uipath.com/${ORG}/${TEN}/orchestrator_`;

export const ACTIVE = ['Pending', 'Running', 'Resumed', 'Suspended', 'Stopping', 'Terminating'];
export const uipathFake = () => Deno.env.get('UIPATH_FAKE') === '1';
export const uipathReady = () => !!(CID && CSEC);

// права приложения бывают выданы по-разному (OR.Jobs целиком или только .Read/.Write) — пробуем варианты по очереди;
// сначала — с OR.Robots.Read (видно, подключён ли робот), без него тоже работаем
const BASE_SCOPES = ['OR.Jobs OR.Execution.Read', 'OR.Jobs OR.Execution', 'OR.Jobs.Write OR.Jobs.Read OR.Execution.Read', 'OR.Jobs.Write OR.Jobs.Read OR.Execution'];
const SCOPES = [...BASE_SCOPES.map((s) => s + ' OR.Robots.Read'), ...BASE_SCOPES];
let cached: { tk: string; until: number; robots: boolean } | null = null;
export async function uipathToken(): Promise<string> {
  if (uipathFake()) throw new Error('UiPath: заглушка теста — обращение к роботу не выполняется');
  if (cached && cached.until > Date.now()) return cached.tk;
  let last = '';
  for (const scope of SCOPES) {
    const r = await fetch('https://cloud.uipath.com/identity_/connect/token', {
      method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ grant_type: 'client_credentials', client_id: CID!, client_secret: CSEC!, scope }),
    });
    const t = await r.json().catch(() => ({}));
    if (r.ok && t.access_token) {
      cached = { tk: t.access_token, until: Date.now() + Math.max(60, (Number(t.expires_in) || 3600) - 120) * 1000, robots: /OR\.Robots/.test(scope) };
      return t.access_token;
    }
    last = t.error_description || t.error || String(r.status);
    if (t.error !== 'invalid_scope') break;
  }
  if (/invalid_scope/.test(last)) throw new Error('UiPath: у приложения «ESEP кабинет» не хватает прав. В Admin → External Applications → ESEP кабинет → Orchestrator API Access → вкладка Application scope(s) отметьте OR.Jobs и OR.Execution (или OR.Execution.Read) и сохраните.');
  throw new Error('UiPath не выдал доступ: ' + last + '. Проверьте App ID и App Secret.');
}

export function friendly(m: string) {
  if (/robot|machine|runtime|license/i.test(m)) return 'Нет свободного робота на компьютере ESEP — проверьте, что компьютер включён.';
  if (/folder|permission|not authorized|forbidden/i.test(m)) return 'Кабинету не хватает прав на запуск робота: ' + m;
  return m;
}

export async function orch(path: string, tk: string, init: RequestInit = {}) {
  const r = await fetch(BASE + path, { ...init, headers: { Authorization: 'Bearer ' + tk, 'X-UIPATH-OrganizationUnitId': FOLDER, 'Content-Type': 'application/json', Accept: 'application/json', ...(init.headers || {}) } });
  const txt = await r.text(); let b: any = {}; try { b = JSON.parse(txt); } catch { b = { message: txt }; }
  if (!r.ok) throw new Error(friendly(b.message || b.errorMessage || String(r.status)));
  return b;
}

// как процесс называется в кабинете; null — робот переехал на сервер кабинета, в списке запуска его не показываем
const PROC: [RegExp, string | null][] = [
  [/Проверка[\s._]*ключа/i, 'Проверка ключа ЭЦП (ГОСТ)'],   // 09.12.2026: «Управление» → «Доступ к 1С» → «Проверить»; в Orchestrator — «Проверка ключа ЭЦП» или «Проверка.ключа.ЭЦП»
  [/ДтКт|Дт\.?\s?Кт|контрагент/i, null],
  [/Неоплач|счета на оплату|Доверен/i, null],
  [/Диагност/i, 'Синхронизация с ИС ЭСФ (для диагностики)'],
  // 25.11.2026: робот разделён на два; «Запрос ЛС» вручную не запускаем — лицевые счета запрашиваются один раз в день по расписанию
  [/Статист/i, 'Статистика — проверка отчётов по всем фирмам'],
  [/Запрос\s*\.?\s*ЛС/i, null],
  [/Проверка[\s.]*нового[\s.]*КН/i, null],   // старый робот, его работу делает «Мониторинг.КН» — в списке запуска не показываем (25.11.2026)
  [/Мониторинг/i, 'Мониторинг кабинета налогоплательщика (проверка КН)'],
  [/оригинал|Журнал/i, 'Журнал отсутствующих оригиналов'],
  [/налог|ЛС/i, 'Долги по налогам'],
];
export function titleOf(name: string): { title: string; hidden: boolean } {
  for (const [re, t] of PROC) if (re.test(name)) return { title: t || name, hidden: t === null };
  return { title: name, hidden: false };
}

const jobRow = (x: any) => ({ id: x.Id, state: x.State, created: x.CreationTime, start: x.StartTime, end: x.EndTime, machine: x.HostMachineName, release: x.ReleaseName,
  info: x.State === 'Faulted' || x.State === 'Stopped' ? String(x.Info || '').slice(0, 400) : undefined });

// последние задания одного процесса
export async function jobsOf(name: string, tk: string, top = 5) {
  const flt = encodeURIComponent("ReleaseName eq '" + name.replace(/'/g, "''") + "'");
  const b = await orch('/odata/Jobs?$select=Id,State,CreationTime,StartTime,EndTime,Info,HostMachineName,ReleaseName&$orderby=CreationTime desc&$top=' + top + '&$filter=' + flt, tk);
  return (b.value || []).map(jobRow);
}

// активные задания по ВСЕМ процессам папки: на одном компьютере с 1С и ЭЦП два робота мешают друг другу
export async function uipathActive(tk: string) {
  const flt = encodeURIComponent(ACTIVE.map((s) => "State eq '" + s + "'").join(' or '));
  const b = await orch('/odata/Jobs?$select=Id,State,CreationTime,StartTime,EndTime,Info,HostMachineName,ReleaseName&$orderby=CreationTime desc&$top=10&$filter=' + flt, tk);
  return (b.value || []).map(jobRow);
}

// подключён ли робот (сессия не Disconnected). null — не знаем (у приложения нет OR.Robots.Read) — тогда не мешаем запуску
export async function uipathOnline(tk: string): Promise<boolean | null> {
  if (!cached || !cached.robots) return null;
  try {
    const b = await orch('/odata/Sessions?$select=State&$top=20', tk);
    const s = (b.value || []) as any[];
    if (!s.length) return null;
    return s.some((x) => x.State && x.State !== 'Disconnected');
  } catch { return null; }
}

// одно задание: состояние и выходные аргументы
export async function uipathJob(id: number, tk: string) {
  const x = await orch('/odata/Jobs(' + id + ')?$select=Id,State,Info,StartTime,EndTime,HostMachineName,OutputArguments', tk);
  let out: any = {}; try { out = x.OutputArguments ? JSON.parse(x.OutputArguments) : {}; } catch { out = {}; }
  return { id: x.Id, state: x.State as string, start: x.StartTime, end: x.EndTime, over: !ACTIVE.includes(x.State), info: String(x.Info || ''), out };
}

// процесс по роботу кабинета
// gost_check: имя процесса пишут и с пробелами, и с точками («Проверка ключа ЭЦП» / «Проверка.ключа.ЭЦП») — ищем по «ключа», выбираем по GOST_RE
const FIND: Record<string, string> = { esf_diagnostics: 'Диагностик', kn_monitoring: 'Мониторинг', statistics: 'Статист', gost_check: 'ключа' };
export const GOST_RE = /Проверка[\s._]*ключа/i;
export async function uipathRelease(code: string, tk: string): Promise<{ Key: string; Name: string } | null> {
  const part = FIND[code]; if (!part) return null;
  let b = await orch("/odata/Releases?$select=Key,Name&$filter=" + encodeURIComponent("contains(Name,'" + part + "')"), tk);
  let rel = code === 'gost_check' ? (b.value || []).find((x: any) => GOST_RE.test(String(x.Name || ''))) : (b.value || [])[0];
  if (!rel && code === 'kn_monitoring') { b = await orch("/odata/Releases?$select=Key,Name&$filter=" + encodeURIComponent("contains(Name,'КН')"), tk); rel = (b.value || []).find((x: any) => !/КНП/.test(x.Name)); }
  return rel || null;
}

export async function uipathStartKey(key: string, args: Record<string, unknown>, tk: string) {
  const s = await orch('/odata/Jobs/UiPath.Server.Configuration.OData.StartJobs', tk, { method: 'POST', body: JSON.stringify({ startInfo: { ReleaseKey: key, Strategy: 'ModernJobsCount', JobsCount: 1, InputArguments: JSON.stringify(args || {}) } }) });
  const job = (s.value || [])[0] || {};
  return { id: job.Id as number | undefined, state: job.State as string | undefined };
}

// запустить робота кабинета (код) с аргументами; нет процесса — ошибка
export async function uipathStart(code: string, args: Record<string, unknown>, tk: string) {
  const rel = await uipathRelease(code, tk);
  if (!rel) throw new Error('Робот не найден на компьютере ESEP');
  return { ...(await uipathStartKey(rel.Key, args, tk)), name: rel.Name };
}

// «работу отложили»: на компьютере ESEP в предупреждении за 30 секунд нажали «Отмена» — процесс вернул busy_user
export function busyUser(j: { state: string; info: string; out: any }) {
  const o = j.out || {};
  const v = o.busy_user ?? o.BusyUser ?? o.busyUser ?? o['ЗанятЧеловеком'];
  return v === true || v === 'true' || v === 1 || /busy_user/i.test(j.info || '');
}
