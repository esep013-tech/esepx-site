// Объём по предоплате (ответ Жанны 21, карточка docs/tasks/2026-12-04-oplata.md, этап 2в) — одно место для bank-write, inv-1c и akt-1c.
// «Разноска выписок» — строки выписки, «Счета от поставщиков» — счета, «Акты сверки» — акты: ступень оплачивается на месяц по фирме.
// До записи в 1С сервер под блокировкой проверяет остаток оплаченной ступени месяца и резервирует (SQL public.pay_volume_take);
// не получилось — резерв возвращается; получилось — остаётся в счётчике. При выключенном pay_volume_on («Управление → Оплаты»)
// загрузка не останавливается, счётчик всё равно считает.
// Подключение: Deno.serve(withVolume('vyp', pick, can, done, async (req) => { … }))
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

export type VolFn = 'vyp' | 'inv' | 'akt';
// что считать в запросе: фирма, сколько единиц, ключ «уже посчитано» (бессрочно по фирме — решение Жанны 23); null — не считать
export type VolPick = { company: string; qty: number; key?: string | null } | null;

// ключ строки выписки (решение Жанны 23): счёт + дата + время + направление + сумма + БИН/ИИН + номер документа → SHA-256.
// Тот же расчёт в кабинете (bankRowKey в cabinet/index.html) — сверка (bank-1c count) и запись (bank-write) дают один ключ; строка в базу не уходит.
export async function vypKey(account: unknown, row: any): Promise<string> {
  const s = ['v1', String(account || '').replace(/\s/g, '').toUpperCase(), String(row?.date || '').slice(0, 10), String(row?.time || '').trim(),
    String(row?.dir || ''), (Math.round(Number(row?.sum || 0) * 100) / 100).toFixed(2), String(row?.bin || '').replace(/\D/g, ''),
    String(row?.n || '').trim().toLowerCase()].join('|');
  const h = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s)));
  return 'vyp:' + Array.from(h, (b) => b.toString(16).padStart(2, '0')).join('');
}

const CORS = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-server-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };

// резерв (qty > 0) или возврат резерва (qty < 0). Ошибка базы (SQL ещё не применён) — загрузку не останавливаем, пишем в лог.
// force — роботы ESEP со служебным ключом: объём считается, но не ограничивается (проверка кода, круг 4).
export async function volTake(sb: any, company: string, fn: VolFn, qty: number, key?: string | null, force = false): Promise<any> {
  // резерв — с квитанцией (hold): подтверждается или возвращается volDone; без ответа функции дольше 15 минут его вернёт pay-volume-sweep
  // тот же ключ ещё «в работе» (busy) — ждём, пока первый вызов ответит, и спрашиваем снова (до ~60 с); не дождались — отказ «уже обрабатывается»
  for (let i = 0; ; i++) {
    const { data, error } = await sb.rpc('pay_volume_take', { p_company: company, p_fn: fn, p_qty: qty, p_key: key ?? null, ...(force ? { p_force: true } : {}), ...(qty > 0 ? { p_hold: true } : {}) });
    if (error) { console.log('pay_volume_take', fn, error.message); return { ok: true, skip: true }; }
    if (!data?.busy || i >= 40) return data || { ok: true, skip: true };
    await new Promise((r) => setTimeout(r, 1500));
  }
}

// ответ функции получен: ok — резерв остаётся в счётчике, иначе возвращается
export async function volDone(sb: any, v: any, company: string, fn: VolFn, qty: number, key: string | null | undefined, ok: boolean) {
  if (!v || v.dup || v.skip) return;
  if (v.hold) { const { error } = await sb.rpc('pay_volume_done', { p_hold: v.hold, p_ok: ok }); if (error) console.log('pay_volume_done', fn, error.message); return; }
  if (!ok) await volTake(sb, company, fn, -qty, key);
}

// отказ: оплаченный объём месяца закончился — в 1С ничего не пишем
export function volRefusal(v: any): Response {
  return new Response(JSON.stringify({ ok: false, code: v.code === 'busy' ? 'busy' : 'volume', error: v.text, vol: v }), { status: 200, headers: { ...CORS, 'Content-Type': 'application/json; charset=utf-8' } });
}

export function withVolume(fn: VolFn, pick: (p: any) => VolPick | Promise<VolPick>, can: (sbUser: any, company: string) => Promise<boolean>,
  done: (r: any) => boolean, handler: (req: Request) => Promise<Response>) {
  return async (req: Request): Promise<Response> => {
    if (req.method !== 'POST') return handler(req);
    let p: any = null;
    try { p = await req.clone().json(); } catch { return handler(req); }
    let w: VolPick = null;
    try { w = await pick(p || {}); } catch { w = null; }
    if (!w || !/^[0-9a-f-]{36}$/i.test(String(w.company || '')) || !(w.qty > 0)) return handler(req);
    const url = Deno.env.get('SUPABASE_URL')!;
    const srv = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    // резерв — только у того, кому функция и так разрешит запись (служебный ключ или право по фирме); остальным ответит сама функция
    const skey = req.headers.get('x-server-key') || '';
    let ok = false;
    try {
      if (skey) { const { data } = await srv.rpc('server_robot_key_ok', { p_key: skey }); ok = !!data; }
      else {
        const u = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
        ok = await can(u, w.company);
      }
    } catch { ok = false; }
    if (!ok) return handler(req);
    const v = await volTake(srv, w.company, fn, w.qty, w.key, !!skey);
    if (!v.ok) return volRefusal(v);
    if (v.dup || v.skip) return handler(req);
    let res: Response | null = null;
    try { res = await handler(req); }
    finally {
      let good = false;
      if (res) { try { good = done(await res.clone().json()); } catch { good = false; } }
      await volDone(srv, v, w.company, fn, w.qty, w.key, good).catch(() => null);
    }
    return res!;
  };
}
