// Автопроверка ГОСТ-ключа ЭЦП (карточка docs/tasks/2026-12-08-gost-avtoproverka.md): компьютер ESEP подписывает служебную строку
// ключом через NCALayer (страница ops/esep-pc/gost-check.html), из подписи берёт сертификат — ИИН/БИН, срок, издатель, алгоритм —
// и сообщает итог (ops/esep-pc/vault-gost.ps1 → robot-api gost_checked). Пароль и ключ сервер не видит; здесь — проверка ответа.

// окончательные коды (клиенту «Не принят — загрузите заново»); остальное — временная неудача, проверка повторится
export const GOST_FINAL = ['bad_password', 'wrong_owner', 'expired', 'revoked', 'bad_file'];
export function gostCode(c: unknown): string {
  const s = String(c ?? '').trim().toLowerCase().replace(/[^a-z_]/g, '').slice(0, 40);
  return s || 'temp';
}

const d12 = (v: unknown) => { const s = String(v ?? '').replace(/\D/g, ''); return s.length === 12 ? s : ''; };
const ymd = (v: unknown) => {
  const s = String(v ?? '').trim();
  const m = s.match(/^(\d{4}-\d{2}-\d{2})/) || s.match(/^(\d{2})\.(\d{2})\.(\d{4})/);
  return !m ? '' : m.length === 2 ? m[1] : `${m[3]}-${m[2]}-${m[1]}`;
};
const txt = (v: unknown) => String(v ?? '').replace(/\s+/g, ' ').trim().slice(0, 200);

// сертификат со страницы (имена полей страницы или уже наши) → только несекретное, в нашем виде
export function gostCert(c: unknown): Record<string, string> {
  const out: Record<string, string> = {};
  let o: any = c;
  if (typeof o === 'string') { try { o = JSON.parse(o); } catch { o = null; } }
  if (!o || typeof o !== 'object' || Array.isArray(o)) return out;
  const put = (k: string, v: string) => { if (v) out[k] = v; };
  put('owner_iin', d12(o.owner_iin ?? o.iin));
  put('owner_bin', d12(o.owner_bin ?? o.bin));
  put('owner_name', txt(o.owner_name ?? o.owner));
  put('org', txt(o.org));
  put('valid_from', ymd(o.valid_from ?? o.from));
  put('valid_to', ymd(o.valid_to ?? o.to));
  put('issuer', txt(o.issuer));
  put('alg', txt(o.alg));
  put('serial', String(o.serial ?? '').replace(/[^0-9a-fA-F]/g, '').slice(0, 80).toLowerCase());
  return out;
}

// итог проверки: result — 'ok' или код; ok перепроверяется: владелец = фирма — в ключе есть БИН организации (OU=BIN) → только он
// (ключ ТОО на ИП-руководителя — не ключ ИП), БИН нет → ИИН владельца (ИП); срок не истёк; ещё не начал действовать — not_yet (временная)
export function gostVerdict(firmBin: string, result: unknown, file: Record<string, string>, today: string): { ok: boolean; code: string; text: string } {
  const code = gostCode(result);
  if (code !== 'ok') return { ok: false, code, text: '' };
  const bin = String(firmBin ?? '').replace(/\D/g, '');
  if (bin.length !== 12) return { ok: false, code: 'robot_error', text: 'у фирмы нет БИН/ИИН' };
  if (file.owner_bin ? file.owner_bin !== bin : file.owner_iin !== bin) {
    const who = file.owner_bin ? 'БИН ' + file.owner_bin : file.owner_iin ? 'ИИН ' + file.owner_iin + ' (ключ физического лица, без БИН организации)' : 'неизвестного владельца';
    return { ok: false, code: 'wrong_owner', text: 'ключ выписан на ' + who + ', а фирма — ' + bin };
  }
  if (!file.valid_to) return { ok: false, code: 'robot_error', text: 'нет срока ключа' };
  if (file.valid_to < today) return { ok: false, code: 'expired', text: 'срок ключа закончился ' + file.valid_to.split('-').reverse().join('.') };
  if (file.valid_from && file.valid_from > today) return { ok: false, code: 'not_yet', text: 'ключ начнёт действовать ' + file.valid_from.split('-').reverse().join('.') };
  return { ok: true, code: 'ok', text: '' };
}

const dmy = (d: unknown) => /^\d{4}-\d{2}-\d{2}$/.test(String(d ?? '')) ? String(d).split('-').reverse().join('.') : '';
// код итога — по-русски, как видит клиент / администратор
const CODE_RU: Record<string, string> = {
  bad_password: 'пароль не подходит к ключу', wrong_owner: 'ключ выписан не на эту фирму', expired: 'срок ключа закончился', revoked: 'ключ отозван',
  bad_file: 'файл не читается как ключ ЭЦП', not_yet: 'ключ ещё не начал действовать', ncalayer: 'NCALayer не ответил', canceled: 'окно NCALayer закрыто без подписи',
  bad_answer: 'непонятный ответ NCALayer', robot_error: 'ошибка робота', vault_error: 'ошибка хранилища ESEP', vault_nothing: 'в хранилище нет непроверенного ключа',
};
export const gostCodeRu = (c: unknown) => CODE_RU[String(c ?? '')] ?? String(c ?? '');
// служебное сообщение администратору (без названия фирмы — «Фирма №N»); временная неудача — только когда появилась задача
export function gostAdminText(r: { result?: string; code?: string; valid_to?: string | null; mode?: string; tries?: number; task?: boolean }, firm: string): string {
  if (r.result === 'ok') return firm + ': ГОСТ-ключ ЭЦП проверен компьютером ESEP' + (r.mode === 'pending' ? ' и переключён' : '') + (dmy(r.valid_to) ? ' (до ' + dmy(r.valid_to) + ')' : '') + '.';
  if (r.result === 'rejected') return firm + ': ГОСТ-ключ ЭЦП не принят — ' + gostCodeRu(r.code) + (r.mode === 'pending' ? '; роботы работают с прежним ключом.' : '; поля ключа в хранилище очищены.');
  if (r.result === 'temp' && r.task) return firm + ': ГОСТ-ключ ЭЦП не удалось проверить (' + gostCodeRu(r.code) + ', попыток ' + (r.tries ?? 0) + ') — задача в кабинете.';
  return '';
}
