// Служебные сообщения администраторам ESEP в Telegram — одно место для всех функций (решение Жанны 04.12.2026):
// без названий фирм и людей — вместо названия «Фирма №12 «метка»» (companies.short_no, notify_label) и ссылка на место в кабинете,
// где после входа видно название. Выключатель private.settings tg_admin (по умолчанию включено).
import { serverSetting } from './llm.ts';

const TOKEN = () => Deno.env.get('TELEGRAM_BOT_TOKEN') || '';
// ссылка по окружению: esep-test (ovupvwfxkueisrdputys) → тестовый сайт
export const SITE = /ovupvwfxkueisrdputys/.test(Deno.env.get('SUPABASE_URL') || '') ? 'https://test.esepx.kz/cabinet/' : 'https://esepx.kz/cabinet/';
const esc = (t: string) => String(t ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const reEsc = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

// «Фирма №12 «Стройка»» по id
export async function firmRef(db: any, companyId: string): Promise<string> {
  const { data } = await db.from('companies').select('short_no,notify_label').eq('id', companyId).maybeSingle();
  return 'Фирма №' + (data?.short_no ?? '?') + (data?.notify_label ? ' «' + data.notify_label + '»' : '');
}

// подчистить готовый текст: названия фирм → «Фирма №N», ФИО людей кабинета → «пользователь», 10+ цифр → [номер]
export async function adminSafeText(db: any, text: string): Promise<string> {
  let t = String(text || '');
  const [{ data: cs }, { data: ps }] = await Promise.all([
    db.from('companies').select('name,full_name,short_no,notify_label').limit(5000),
    db.from('profiles').select('full_name').not('full_name', 'is', null).limit(5000),
  ]);
  const pairs: [string, string][] = [];
  (cs || []).forEach((c: any) => {
    const ref = 'Фирма №' + (c.short_no ?? '?') + (c.notify_label ? ' «' + c.notify_label + '»' : '');
    [c.full_name, c.name].forEach((n: any) => { const s = String(n || '').trim(); if (s.length >= 3) pairs.push([s, ref]); });
  });
  (ps || []).forEach((p: any) => { const s = String(p.full_name || '').trim(); if (s.length >= 4) pairs.push([s, 'пользователь']); });
  pairs.sort((a, b) => b[0].length - a[0].length);
  for (const [from, to] of pairs) {
    // «ТОО «Ромашка»» и «Ромашка» — в кавычках или без
    t = t.replace(new RegExp('(?<![\\p{L}\\p{N}])[«"]?' + reEsc(from) + '[»"]?(?![\\p{L}\\p{N}])', 'giu'), to);
  }
  return t.replace(/\d(?:[\s-]?\d){9,}/g, '[номер]');
}

// отправить администраторам ESEP (у кого в профиле Chat ID); link — адрес после # (например 'admin/onec' или 'f-<id>')
export async function tgAdminSend(db: any, text: string, link = 'admin'): Promise<{ sent: number; errors: string[]; off?: boolean }> {
  if (!TOKEN()) return { sent: 0, errors: ['нет TELEGRAM_BOT_TOKEN'] };
  if ((await serverSetting(db, 'tg_admin', 'true')).toLowerCase() === 'false') return { sent: 0, errors: [], off: true };
  const { data: ads } = await db.from('platform_admins').select('user_id');
  const ids = (ads || []).map((a: any) => a.user_id); if (!ids.length) return { sent: 0, errors: [] };
  const { data: ps } = await db.from('profiles').select('telegram_chat_id').in('id', ids).not('telegram_chat_id', 'is', null);
  const chats = new Set<string>(); (ps || []).forEach((p: any) => { const c = String(p.telegram_chat_id || '').trim(); if (c) chats.add(c); });
  let body = esc(await adminSafeText(db, text)); if (body.length > 3800) body = body.slice(0, 3790) + '…';
  body += '\n\n<a href="' + SITE + '#' + link.replace(/^#/, '') + '">Открыть в кабинете ESEP</a>';
  let sent = 0; const errors: string[] = [];
  for (const c of chats) {
    try {
      const r = await fetch('https://api.telegram.org/bot' + TOKEN() + '/sendMessage', { method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ chat_id: c, text: body, parse_mode: 'HTML', disable_web_page_preview: true }) });
      const d = await r.json().catch(() => ({})); if (d.ok) sent++; else errors.push(String(d.description || r.status));
    } catch (e) { errors.push(String((e as Error).message || e)); }
  }
  return { sent, errors };
}
