// Оплата роботов (карточка docs/tasks/2026-12-04-oplata.md, этап 2). Цена — из «Калькулятора» (billing_settings.calc) тем же расчётом,
// что в kalkulyator.html: общий модуль /calc-core.js (решение Жанны 04.12.2026 21:57). Счёт пишет SQL public.pay_invoice_write.
// Пользователь кабинета (право «Оплата» в каждой фирме строк):
//   { quote: true, lines: [{company_id, robot_id} | {company_id, fn: 'vyp'|'inv'|'akt'}], months }   → расчёт без записи
//   (fn — «Разноска выписок», «Счета от поставщиков», «Акты сверки»: подписка фирмы со ступенью объёма, ответ Жанны 21)
//   { create: true, lines, months, payer_company_id } | { …, payer: {bin, name, address, registry?} } → счёт
// Сервер (x-server-key, cron pay-renew через private.pay_renew_kick): { renew: true, today? } — автосчёта на продление.
// Ни выписки, ни счета, ни платёжки в ИИ не уходят: функция не вызывает моделей и Telegram.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import '../../../calc-core.js';
import { addrWithSuffix } from '../_shared/addr.ts';

const C = (globalThis as any).EsepCalc;
const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-server-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const adm = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const almaty = () => new Date().toLocaleDateString('sv-SE', { timeZone: 'Asia/Almaty' });
const isUuid = (v: unknown) => /^[0-9a-f-]{36}$/i.test(String(v || ''));
const binOf = (v: unknown) => String(v || '').replace(/\D/g, '');

type Sel = { company_id: string; robot_id?: string; fn?: string; start?: string };
const FN: Record<string, string> = { vyp: 'Разноска выписок', inv: 'Счета от поставщиков', akt: 'Акты сверки' };

// Собрать счёт: данные из базы → /calc-core.js → строки для pay_invoice_write и для экрана
async function build(sel: Sel[], months: number, today: string) {
  const ids = [...new Set(sel.map((s) => s.company_id))];
  const [cfg, rb, cr, co, gr, kp, ps, vs] = await Promise.all([
    adm.from('billing_settings').select('calc').eq('id', 1).maybeSingle(),
    adm.from('robots').select('id,name,code,calc_key,needs_cloud_1c,gift_1c,sort_order'),
    adm.from('company_robots').select('company_id,robot_id,status,enabled,is_trial,gift,paid_until,calc_tier,autorenew,setup_paid').in('company_id', ids),
    adm.from('companies').select('id,name,tax_regime').in('id', ids),
    adm.from('promotion_grants').select('id,company_id,pct,robot_ids,use_until').in('company_id', ids).is('cancelled_at', null).is('used_at', null).is('reserved_invoice_id', null),   // закреплённая за другим счётом — не даём второй раз
    // подключение Kaspi уже оплачено или выставлено: строка «подключение» в оплаченном или открытом счёте
    adm.from('invoice_lines').select('company_id,invoices!inner(status)').in('company_id', ids).eq('kind', 'setup').in('invoices.status', ['paid', 'issued', 'partly']),
    adm.from('pay_settings').select('short_days').eq('id', 1).maybeSingle(),
    adm.from('pay_volume_subs').select('company_id,fn,tier,paid_until').in('company_id', ids),
  ]);
  for (const r of [cfg, rb, cr, co, gr, kp, ps, vs]) if (r.error) throw new Error(r.error.message);
  const VS = new Map((vs.data || []).map((x: any) => [x.company_id + ':' + x.fn, x]));
  const R = new Map((rb.data || []).map((x: any) => [x.id, x]));
  const CR = new Map((cr.data || []).map((x: any) => [x.company_id + ':' + x.robot_id, x]));
  const name = new Map((co.data || []).map((x: any) => [x.id, x.name]));
  // подключение не берём: уже в счёте, или робот работал до этапа 2 / подключение оплачено (company_robots.setup_paid)
  const kasPaid = new Set((kp.data || []).map((x: any) => x.company_id));
  (cr.data || []).forEach((x: any) => { if (x.setup_paid && R.get(x.robot_id)?.code === 'kaspi_1c') kasPaid.add(x.company_id); });
  const P = (cfg.data && cfg.data.calc) || {};
  const errors: string[] = [];
  const firms = ids.map((cid) => {
    const mine = sel.filter((s) => s.company_id === cid);
    // подарок НДС/СНР (решение Жанны 24, как private.gift_sync): у фирмы работает робот 1С (needs_cloud_1c или услуга 1С «Калькулятора» — C1K:
    // роботы 1С, «Продажи Kaspi Магазина в 1С») или оплачена подписка на объём («Разноска выписок», «Счета от поставщиков», «Акты сверки»).
    // Строки 1С в этом же счёте calc-core засчитывает сам (invoice → c1k).
    const has1c = (cr.data || []).some((x: any) => { const r = R.get(x.robot_id); return x.company_id === cid && r && !r.gift_1c
        && (r.needs_cloud_1c || C.C1K.includes(String(r.calc_key || '').replace(/\d+$/, ''))) && (x.enabled || mine.some((s) => s.robot_id === x.robot_id)); })
      || (vs.data || []).some((x: any) => x.company_id === cid && x.paid_until && x.paid_until >= today);
    const lines = mine.map((s) => {
      // объём фирмы (выписки, счета, акты): ступень — выбранная на «Оплате» (pay_volume_subs.tier), продолжение — со дня после «Оплачено до»
      if (s.fn) {
        const v = VS.get(cid + ':' + s.fn);
        return { key: s.fn, tier: v?.tier || 0, gift: false, start: s.start || C.dates.lineStart(v?.paid_until || null, today), promo: null,
          ref: { company_id: cid, fn: s.fn, robot: FN[s.fn], sort: 1000 } };
      }
      const c = CR.get(cid + ':' + s.robot_id), r = R.get(s.robot_id!);
      if (!c || !r) { errors.push('Робот не подключён к фирме «' + (name.get(cid) || '') + '»'); return null; }
      if (!r.calc_key) { errors.push('«' + r.name + '»: нет цены в «Калькуляторе» — сообщите ESEP'); return null; }
      // скидка по акции: живой грант фирмы на этого робота (не Kaspi), самая большая
      const g = (gr.data || []).filter((x: any) => x.company_id === cid && (!x.use_until || x.use_until >= today) && r.code !== 'kaspi_1c'
        && (!x.robot_ids || !x.robot_ids.length || x.robot_ids.includes(s.robot_id))).sort((a: any, b: any) => b.pct - a.pct)[0];
      return { key: r.calc_key, tier: c.calc_tier || 0, gift: !!c.gift, start: s.start || C.dates.lineStart(c.paid_until, today),
        promo: g ? { pct: g.pct, id: g.id } : null, ref: { company_id: cid, robot_id: s.robot_id, robot: r.name, sort: r.sort_order || 0 } };
    }).filter(Boolean);
    // какой контролёр порога дарить, если в счёте оба: по режиму фирмы (СНР — упрощённая декларация), как gift_sync
    const giftPref = (co.data || []).find((x: any) => x.id === cid)?.tax_regime === 'simplified' ? 'snr' : 'vat';
    return { id: cid, has1c, giftPref, kasNew: !kasPaid.has(cid), lines };
  });
  // мало дней до конца месяца (≤ short_days, по умолчанию 10) — в счёт сразу и следующий месяц (решение Жанны 04.12.2026 22:17)
  const q = C.invoice(P, firms, { months, shortDays: ps.data?.short_days ?? 10 });
  q.bad.forEach((b: any) => errors.push('«' + (b.ref?.robot || '') + '»: ' + b.why));
  const lines = q.lines.map((l: any) => {
    // строка объёма: ступени с ценами «Калькулятора» замораживаются в счёте — по ним потом доплата до ступени выше и возврат разницы
    const fn = l.ref?.fn || null, tiers = fn ? C.tiersOf(P, fn) : null;
    return {
    company_id: l.firm, firm: name.get(l.firm) || '', robot_id: l.ref && !fn ? l.ref.robot_id : null, fn, robot: l.ref ? l.ref.robot : '', kind: fn ? 'vol' : l.kind,
    vol_tier: fn ? l.tier : null, vol_limit: fn && tiers ? tiers[l.tier].lim : null, vol_tiers: tiers,
    title: l.title, calc_key: l.key, period_from: l.period_from, period_to: l.period_to, days: l.days, days_in_month: l.days_in_month,
    price: l.price, calc_pct: l.calc_pct, promo_pct: l.promo_pct, promo_sum: l.promo_sum, grant_id: l.grant_id, gift: l.gift, full: l.full, sum: l.sum,
  }; });
  return { months: q.months, lines, subtotal: q.subtotal, discount: q.discount, total: q.total, calc: q.calc, errors };
}

async function payerOf(p: any, allowed: (cid: string) => Promise<boolean>) {
  if (p.payer_company_id) {
    const cid = String(p.payer_company_id);
    if (!isUuid(cid) || !(await allowed(cid))) throw new Error('Фирма-плательщик недоступна');
    const { data: f } = await adm.from('companies').select('id,name,full_name,bin,requisites').eq('id', cid).maybeSingle();
    const bin = binOf(f?.bin);
    if (!f || !/^\d{12}$/.test(bin)) throw new Error('У фирмы нет БИН/ИИН из 12 цифр — выберите «Другой плательщик»');
    const F = (f.requisites && f.requisites.f) || {};
    return { bin, name: f.full_name || f.name, address: addrWithSuffix(F.addr_legal, F.addr_suffix) || F.addr_fact || null, company_id: f.id };
  }
  const x = p.payer || {}, bin = binOf(x.bin);
  if (!/^\d{12}$/.test(bin)) throw new Error('БИН/ИИН плательщика — 12 цифр');
  const nm = String(x.name || '').trim().slice(0, 300), ad = String(x.address || '').trim().slice(0, 500);
  if (!nm) throw new Error('Впишите название плательщика');
  // «Другой плательщик» к фирме не привязывается: привязка — только при выборе «плательщик — сама фирма» (payer_company_id),
  // иначе фирма, заведённая с чужим БИН, получила бы чужой лицевой счёт (проверка кода, этап 2, круг 3)
  return { bin, name: nm, address: ad || null, company_id: null };
}

async function renewAll(today: string) {
  const { data: due, error } = await adm.rpc('pay_renew_due', { p_today: today });
  if (error) return { ok: false, error: error.message };
  const done: string[] = [], errors: string[] = [];
  for (const g of (due || []) as any[]) {
    try {
      const b = await build((g.lines || []).map((l: any) => ({ company_id: l.company_id, robot_id: l.robot_id, start: l.start })), g.months || 1, today);
      const lines = b.lines.filter((l: any) => l.kind !== 'setup');   // подключение Kaspi — только в первом счёте
      // робот без цены выпадает из автосчёта — записываем в журнал оплат, чтобы администратор видел
      if (b.errors.length) await adm.from('pay_log').insert({ action: 'renew_error', company_id: g.lines?.[0]?.company_id || null, after: { renew_of: g.renew_of, errors: b.errors } });
      const total = lines.reduce((t: number, l: any) => t + l.sum, 0);
      if (!lines.length || total <= 0) { errors.push(String(g.renew_of) + ': нет строк с ценой'); await adm.from('pay_log').insert({ action: 'renew_error', company_id: g.lines?.[0]?.company_id || null, after: { renew_of: g.renew_of, errors: ['нет строк с ценой'] } }); continue; }
      const { data: w, error: e } = await adm.rpc('pay_invoice_write', { p: { user_id: null, kind: 'renew', renew_of: g.renew_of, months: b.months,
        payer: g.payer, lines, subtotal: lines.reduce((t: number, l: any) => t + l.full, 0), discount: lines.reduce((t: number, l: any) => t + l.full - l.sum, 0), total, calc: b.calc } });
      if (e) { errors.push(String(g.renew_of) + ': ' + e.message); await adm.from('pay_log').insert({ action: 'renew_error', company_id: g.lines?.[0]?.company_id || null, after: { renew_of: g.renew_of, errors: [e.message] } }); }
      else done.push(w.number);
    } catch (e) {
      const m = String((e as Error).message || e); errors.push(String(g.renew_of) + ': ' + m);
      await adm.from('pay_log').insert({ action: 'renew_error', company_id: g.lines?.[0]?.company_id || null, after: { renew_of: g.renew_of, errors: [m] } });
    }
  }
  return { ok: true, created: done, errors };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const p = await req.json().catch(() => ({} as any));
    const key = req.headers.get('x-server-key') || '';
    if (key) {
      const { data: ok } = await adm.rpc('server_robot_key_ok', { p_key: key });
      if (!ok) return j({ ok: false, error: 'Нет доступа' }, 403);
      if (p.renew) { const r = await renewAll(/^\d{4}-\d{2}-\d{2}$/.test(String(p.today || '')) ? String(p.today) : almaty()); console.log('pay renew', JSON.stringify(r)); return j(r); }
      return j({ ok: false, error: 'Неизвестное действие' }, 400);
    }
    const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const { data: me } = await sb.auth.getUser();
    if (!me?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
    const can = new Map<string, boolean>();
    const allowed = async (cid: string) => {
      if (!can.has(cid)) { const { data } = await sb.rpc('firm_can', { p_company: cid, p_action: 'pay' }); can.set(cid, !!data); }
      return can.get(cid)!;
    };
    const sel: Sel[] = (Array.isArray(p.lines) ? p.lines : []).filter((l: any) => isUuid(l?.company_id) && (isUuid(l?.robot_id) || FN[String(l?.fn || '')]))
      .map((l: any) => FN[String(l.fn || '')] && !isUuid(l.robot_id) ? { company_id: String(l.company_id), fn: String(l.fn) } : { company_id: String(l.company_id), robot_id: String(l.robot_id) });
    const uniq = new Map(sel.map((s) => [s.company_id + ':' + (s.robot_id || 'fn:' + s.fn), s]));
    if (!uniq.size) return j({ ok: false, error: 'Отметьте роботов для оплаты' });
    if (uniq.size > 300) return j({ ok: false, error: 'Слишком много строк в одном счёте' });
    for (const s of uniq.values()) if (!(await allowed(s.company_id))) return j({ ok: false, error: 'Нет права оплачивать роботов этой фирмы' }, 403);
    const months = [1, 6, 12].includes(Number(p.months)) ? Number(p.months) : 1;
    const b = await build([...uniq.values()], months, almaty());
    if (p.quote) return j({ ok: true, ...b });
    if (!p.create) return j({ ok: false, error: 'Неизвестное действие' }, 400);
    if (b.errors.length) return j({ ok: false, error: b.errors.join('; ') });
    if (!(b.total > 0)) return j({ ok: false, error: 'Сумма счёта — 0 ₸: оплачивать нечего' });
    const payer = await payerOf(p, allowed);
    const { data: w, error } = await adm.rpc('pay_invoice_write', { p: { user_id: me.user.id, kind: 'manual', months: b.months, payer,
      lines: b.lines, subtotal: b.subtotal, discount: b.discount, total: b.total, calc: b.calc } });
    if (error) return j({ ok: false, error: error.message });
    return j({ ok: true, invoice: w });
  } catch (err) {
    return j({ ok: false, error: String((err as Error).message ?? err) });
  }
});
