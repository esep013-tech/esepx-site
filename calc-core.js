// Расчёт цены роботов — одно место для «Калькулятора» (kalkulyator.html), страницы «Оплата» в кабинете и счёта (функция pay).
// Подключение: в браузере — <script src="/calc-core.js">, в функции Supabase — import '../../../calc-core.js' (загрузчик по sha).
// Файл не пользуется DOM и сетью: только цены и арифметика. Всё — в globalThis.EsepCalc.
// Цены, скидки и время хранятся в billing_settings.calc (правит администратор в «Калькуляторе»); здесь — значения по умолчанию и правила.
(function (G) {
  'use strict';
  // lim — верхняя граница ступени (штук в месяц; null — без ограничения): по ней кабинет и сервер считают остаток оплаченного объёма (ответ Жанны 21).
  // Услуги кабинета. flat — цена за фирму; ranges — цена по диапазону объёма (третье число — середина диапазона, штук в месяц).
  // Время вручную: m — минут на одну проверку, fq — проверок в месяц; u — минут на единицу (строку, счёт, акт, заказ). Правила — в блоке «Как считаем время».
  // Группа sep — отдельная услуга вне пакета: своя сумма справа, скидки на неё не действуют.
  const GROUPS = [
    { t: 'Пакет «Все контролёры»', items: [
      { k: 'pack', n: 'Пакет «Все контролёры»', d: 'Контролёр следит и предупреждает: сроки, состояние, долги, документы — ничего не составляет и не вводит в 1С. Новые контролёры добавляются в пакет сами; в оплаченный срок — без доплаты. Цена пакета может расти с пополнением, не чаще раза в год, с продления, с предупреждением за 30 дней. Роботы, которые выполняют работу (ввод в 1С, разноска, сверка, создание документов, составление отчётов) — отдельные услуги. Фирмы с пакетом не отмечайте ещё раз в контролёрах ниже — выписки, счета, акты и Kaspi для них отмечаются отдельно.', p: 9000 }] },
    { t: 'Контролёры — входят в пакет «Все контролёры»', items: [
      { k: 'kn', n: 'Мониторинг кабинета налогоплательщика', d: 'Проверяет кабинет налогоплательщика: раз в неделю (по понедельникам и в день уплаты налогов) — отрицательное сальдо на лицевых счетах, новые сообщения и уведомления налоговой, необработанные уведомления за последние 2 месяца; в период сдачи отчётности — сдана ли налоговая отчётность, пока отчёт не будет принят.', p: 2400, m: 12, fq: 4.3 },
      { k: 'stat', n: 'Статистика', d: 'Раз в неделю проверяет кабинет респондента статистики: какие отчёты нужно сдать и в какие сроки, и срок действия ключа ЭЦП.', p: 1200, m: 5, fq: 4.3 },
      { k: 'vat', n: 'Контроль порога НДС', d: 'Каждый день считает оборот с 1 января по счёту 6010 (минус возвраты 6020) и сколько осталось до порога постановки на учёт по НДС. Для фирм на общеустановленном режиме, не плательщиков НДС.', p: 500, gift: 1, m: 3, fq: 21 },
      { k: 'snr', n: 'Контроль порога СНР', d: 'Для фирм на СНР на основе упрощённой декларации: считает доход с 1 января по данным 1С и сколько осталось до предела 600 000 МРП в год.', p: 500, gift: 1, m: 3, fq: 21 },
      { k: 'diag', n: 'Диагностика поступлений и реализаций', d: 'Синхронизирует 1С с порталом ЭСФ: выданные и полученные ЭСФ, СНТ и ЭАВР. Показывает, что нужно сделать: сколько документов не подтверждено или без документа-основания, неподтверждённые выданные ЭАВР по каждому контрагенту, непроведённые реализации со способом выписки и сроки выписки ЭСФ.', p: 3000, m: 10, fq: 21 },
      { k: 'debts', n: 'Расчёты с контрагентами (дебет / кредит)', d: 'Отчёт о взаиморасчётах с контрагентами по срокам долга: кто должен вам и кому должны вы, банки отдельно. Отчёт из 1С на выбранную дату.', p: 1000, m: 20, fq: 1 },
      { k: 'poa', n: 'Доверенности под контролем', d: 'Контролирует незакрытые доверенности — просроченные и действующие. Показывает, по каким доверенностям нужно запросить закрывающие документы.', p: 500, m: 8, fq: 4.3 },
      { k: 'unpaid', n: 'Контроль выданных счетов на оплату', d: 'Контролирует неотгруженные и неоплаченные счета на оплату: кому выписать закрывающие документы и у кого запросить оплату.', p: 500, m: 15, fq: 1 },
      { k: 'orig', n: 'Журнал отсутствующих оригиналов', d: 'Показывает, каких оригиналов не хватает: по реализациям — документы и доверенности к ним, по поступлениям — оригиналы входящих документов. Требует индивидуальной настройки.', p: 1000, m: 30, fq: 4.3 }] },
    { t: 'Работа в 1С по объёму — не входит в пакет', items: [
      { k: 'vyp', u: 2.5, un: 'строку', n: 'Разноска выписок', d: 'Разносит выписку банка в 1С построчно: вид операции, контрагент по БИН, договор и документ расчётов. Сколько фирм в каждом диапазоне строк в месяц.', r: [['до 30 строк', 1500, 20], ['31–100 строк', 3000, 65], ['101–400 строк', 6000, 250], ['больше 400 строк', 12000, 500]], lim: [30, 100, 400, null] },
      { k: 'inv', u: 12, un: 'счёт', n: 'Счета от поставщиков', d: 'Из счёта поставщика создаёт в 1С счёт на оплату, платёжное поручение и доверенность. Счетов в месяц.', r: [['до 20 счетов', 3000, 12], ['21–50 счетов', 6000, 35], ['больше 50 счетов', 12000, 70]], lim: [20, 50, null] },
      { k: 'akt', u: 18, un: 'акт', n: 'Акты сверки', d: 'Сверяет акт контрагента (PDF, скан, фото, Excel) с 1С, обводит расхождения, а если всё сошлось — создаёт акт сверки в 1С. Актов в месяц; пик — январь–февраль, когда сверяются за год.', r: [['до 5 актов', 1000, 3], ['6–20 актов', 2500, 13], ['21–50 актов', 6000, 35], ['51–100 актов', 10000, 75], ['больше 100 актов', 15000, 150]], lim: [5, 20, 50, 100, null] }] },
    { t: 'Kaspi → 1С — отдельная услуга, не входит в пакет «Все контролёры»', sep: 1, items: [
      { k: 'kas', u: 8, un: 'заказ', n: 'Kaspi → 1С', d: 'Продажи, оплаты картами и возвраты Kaspi Магазина попадают в 1С без ручного ввода. Заказов в месяц; подключение разово.', r: [['до 100 заказов', 7000, 50], ['101–300 заказов', 12000, 200], ['301–500 заказов', 16000, 400], ['501–1 000 заказов', 22000, 750], ['больше 1 000 заказов', 30000, 1500]], lim: [100, 300, 500, 1000, null] }] },
  ];
  const ALL = GROUPS.flatMap((g) => g.items);
  const KAS = GROUPS.filter((g) => g.sep).flatMap((g) => g.items);
  const CTL = ALL.filter((x) => x.m != null);   // контролёры — входят в пакет
  const DEF = { kc: 60000, d6: 10, d12: 15, dv: 15, dvN: 10, cap: 25, kasCap: 10, sal: 300000, days: 20, hrs: 8, kRest: 12, kDist: 13, kErr: 15, pSw: 2, pNote: 10, pctGoal: 50 };
  ALL.forEach((x) => { if (x.r) { DEF['u_' + x.k] = x.u; x.r.forEach((r, i) => { DEF[x.k + i] = r[1]; DEF['q_' + x.k + i] = r[2]; }); } else { DEF[x.k] = x.p; if (x.m != null) { DEF['m_' + x.k] = x.m; DEF['f_' + x.k] = x.fq; } } });
  const keysOf = (x) => x.r ? x.r.map((r, i) => [x.k + i, x.n + ', ' + r[0]]) : [[x.k, x.n]];
  // подарки (Контроль порога НДС и СНР): фирмам с пакетом или любым роботом, работающим с 1С, — в подарок
  const GIFT_T = 'в подарок к роботам 1С', C1K = ['pack', 'diag', 'debts', 'poa', 'unpaid', 'orig', 'vyp', 'inv', 'akt', 'kas'];
  // Kaspi → 1С до переделки 3 (03.12.2026): 3 ступени с другими границами — старые kas1/kas2 и штуки не переносим, берём новые по умолчанию
  const KAS_OLD = ['kas1', 'kas2', 'q_kas0', 'q_kas1', 'q_kas2'];
  const norm = (o) => { if (o && o.kas3 == null) { o = { ...o }; KAS_OLD.forEach((k) => delete o[k]); } const r = {}; Object.keys(DEF).forEach((k) => { const v = o && o[k] != null && o[k] !== '' ? Number(o[k]) : NaN; r[k] = isFinite(v) ? v : DEF[k]; }); if (!(r.pctGoal > 0)) r.pctGoal = DEF.pctGoal; return r; };
  const item = (k) => ALL.find((x) => x.k === String(k || '').replace(/\d+$/, ''));
  // ступени услуги по объёму с ценами «Калькулятора»: [{ n: 'до 30 строк', lim: 30, p: 1500 }, …] — замораживаются в строке счёта (invoice_lines.vol_tiers)
  const tiersOf = (Pin, k) => { const P = norm(Pin), x = item(k); return x && x.r ? x.r.map((r, i) => ({ n: r[0], lim: x.lim ? x.lim[i] : null, p: P[x.k + i] })) : null; };

  // Деньги «Калькулятора»: Q — сколько фирм по каждому ключу цены (kn, vyp0…), pre — предоплата 0/6/12 мес.
  // opt.giftLeft — сколько подарочных мест (по умолчанию как в «Калькуляторе»: фирм с роботами 1С); счёт передаёт 0 — подарки он уже отделил по фирмам.
  // opt.kasNew — скольким фирмам подключение Kaspi (по умолчанию всем фирмам Kaspi → 1С).
  function money(P, Q, pre, opt) {
    opt = opt || {};
    const rows = [];
    let sub = 0, kas = 0, firms = 0, kasN = 0;
    const n1c = Math.max(0, ...ALL.filter((x) => C1K.includes(x.k)).map((x) => keysOf(x).reduce((t, [k]) => t + (Q[k] || 0), 0)));
    // фирма либо на ОУР, либо на СНР: подарки НДС и СНР вместе — не больше фирм с роботами 1С (сначала НДС, остаток — СНР)
    let giftLeft = opt.giftLeft != null ? opt.giftLeft : n1c;
    ALL.forEach((x) => {
      const isK = KAS.includes(x); let nx = 0, sx = 0, gx = 0;
      keysOf(x).forEach(([k, t]) => {
        const n = Q[k] || 0, g = x.gift ? Math.min(n, giftLeft) : 0, pay = n - g; giftLeft -= g; nx += n; gx += g; sx += pay * P[k];
        rows.push({ x, k, t, n, g, pay, sum: pay * P[k], kas: isK });
        if (pay) { if (isK) kas += pay * P[k]; else sub += pay * P[k]; }
      });
      // подарочные фирмы в объём для скидки не идут
      if (isK) kasN += nx; else firms = Math.max(firms, nx - gx);
      rows.push({ x, sumOf: true, nx, sx, gx });
    });
    // скидки на роботов — предоплата + объём с потолком; Kaspi → 1С отдельной суммой, только скидка за предоплату и не больше своего потолка; подключение без скидки
    const dPre = pre === 6 ? P.d6 : pre === 12 ? P.d12 : 0, dVol = firms >= P.dvN ? P.dv : 0, dTot = Math.min(P.cap, dPre + dVol);
    const month = sub * (1 - dTot / 100), dKas = Math.min(dPre, P.kasCap), kasM = kas * (1 - dKas / 100);
    const once = (opt.kasNew != null ? opt.kasNew : kasN) * P.kc;
    return { rows, sub, kas, firms, kasN, dPre, dVol, dTot, dKas, month, kasM, once, all: month + kasM };
  }

  // ---- даты (строки ГГГГ-ММ-ДД, без часовых поясов) ----
  const pd = (s) => { const [y, m, d] = String(s).slice(0, 10).split('-').map(Number); return { y, m, d }; };
  const dim = (y, m) => new Date(Date.UTC(y, m, 0)).getUTCDate();
  const iso = (y, m, d) => y + '-' + String(m).padStart(2, '0') + '-' + String(d).padStart(2, '0');
  const addDays = (s, n) => { const x = new Date(String(s).slice(0, 10) + 'T00:00:00Z'); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };
  // последний день месяца, через (months − 1) месяцев после месяца даты s
  const monthEnd = (s, months) => { const a = pd(s); let m = a.m + (months || 1) - 1, y = a.y + Math.floor((m - 1) / 12); m = ((m - 1) % 12) + 1; return iso(y, m, dim(y, m)); };
  const MN = ['январь', 'февраль', 'март', 'апрель', 'май', 'июнь', 'июль', 'август', 'сентябрь', 'октябрь', 'ноябрь', 'декабрь'];
  const monthName = (s) => { const a = pd(s); return MN[a.m - 1] + ' ' + a.y; };
  const ddmm = (s) => { const a = pd(s); return String(a.d).padStart(2, '0') + '.' + String(a.m).padStart(2, '0'); };
  // «за январь 2027» / «за январь – июнь 2027» / «за декабрь 2026 – ноябрь 2027»
  const monthsLabel = (s, n) => { if (n <= 1) return 'за ' + monthName(s); const e = monthEnd(s, n), a = pd(s), b = pd(e); return 'за ' + (a.y === b.y ? MN[a.m - 1] : monthName(s)) + ' – ' + monthName(e); };
  // с какого дня считать строку: подписка ещё идёт — со дня после «Оплачено до» (без разрыва);
  // подписки нет или она уже кончилась — с сегодня, то есть с даты оплаты (ответ Жанны 17, 04.12.2026)
  function lineStart(paidUntil, today) {
    if (!paidUntil) return today;
    const next = addDays(paidUntil, 1);
    return next > today ? next : today;
  }

  // Счёт: та же арифметика, что в «Калькуляторе» (money), только Q собирается из выбранных строк «фирма × робот».
  // firms: [{ id, has1c, giftPref?: 'vat' | 'snr', kasNew, lines: [{ key: 'kn' | 'vyp' …, tier: 0…, gift: bool, start: 'ГГГГ-ММ-ДД', promo: { pct, id } | null, ref: любое }] }]
  // opt: { months: 1 | 6 | 12, shortDays: N — если в неполном первом месяце дней ≤ N, в счёт сразу добавляется следующий месяц (решение Жанны 04.12.2026 22:17) }
  // Правила, которых в «Калькуляторе» нет, потому что он считает количество фирм, а не фирмы поимённо:
  //  • подарок (НДС, СНР) — фирме, у которой есть услуга 1С (C1K: роботы 1С, Kaspi → 1С, «Разноска выписок», «Счета от поставщиков», «Акты сверки»,
  //    пакет) в этом счёте или уже оплачена/работает (f.has1c), или строка уже подарочная (решение Жанны 24); как в «Калькуляторе» —
  //    не больше одного подарка на фирму (сначала НДС, потом СНР), уже подарочная строка остаётся подарком;
  //  • пакет «Все контролёры» — фирме, у которой контролёры по отдельности дороже пакета; цена пакета делится между её контролёрами;
  //  • первый месяц — с дня начала до конца месяца, пропорционально дням, отдельной строкой; при коротком остатке месяца — и следующий месяц;
  //    скидка по акции — на первый оплачиваемый месяц;
  //  • подключение Kaspi — разово, фирме, у которой Kaspi → 1С ещё не оплачивался (kasNew).
  function invoice(Pin, firms, opt) {
    const P = norm(Pin), months = [1, 6, 12].includes(Number(opt && opt.months)) ? Number(opt.months) : 1, pre = months >= 6 ? months : 0;
    const shortDays = Math.max(0, Number(opt && opt.shortDays) || 0);
    const Q = {}; ALL.forEach((x) => keysOf(x).forEach(([k]) => { Q[k] = 0; }));
    const out = [], bad = [];
    let kasNew = 0;
    firms.forEach((f) => {
      const ls = [];
      // услуга 1С в этом счёте — тоже повод для подарка (как n1c в money)
      const c1k = !!f.has1c || (f.lines || []).some((l) => { const x = item(l.key); return !!x && C1K.includes(x.k); });
      const giftable = (f.lines || []).filter((l) => { const x = item(l.key); return !!x && !!x.gift; });
      const giftN = giftable.filter((l) => !!l.gift).length;
      // новый подарок — одна строка на фирму: по режиму фирмы (f.giftPref: 'vat' — ОУР, 'snr' — СНР, как gift_sync), иначе НДС, потом СНР
      const pref = f.giftPref || 'vat', byPref = (a, b) => (b === pref) - (a === pref) || (b === 'vat') - (a === 'vat');
      const giftNew = c1k && !giftN ? (giftable.slice().sort((a, b) => byPref(item(a.key).k, item(b.key).k))[0] || null) : null;
      (f.lines || []).forEach((l) => {
        const x = item(l.key);
        if (!x) { bad.push({ ref: l.ref, why: 'нет цены в «Калькуляторе»' }); return; }
        const pk = x.r ? x.k + Math.max(0, Math.min(x.r.length - 1, Number(l.tier) || 0)) : x.k;
        const t = x.r ? x.n + ', ' + x.r[Math.max(0, Math.min(x.r.length - 1, Number(l.tier) || 0))][0] : x.n;
        const gift = !!x.gift && (!!l.gift || l === giftNew);
        ls.push({ l, x, pk, t, gift, kas: KAS.includes(x), ctl: x.m != null && !gift, tier: x.r ? Math.max(0, Math.min(x.r.length - 1, Number(l.tier) || 0)) : null });
      });
      // пакет: контролёры фирмы по отдельности дороже пакета → пакет
      let ctl = ls.filter((a) => a.ctl), ctlSum = ctl.reduce((t, a) => t + P[a.pk], 0), pack = ctl.length > 1 && P.pack > 0 && ctlSum > P.pack;
      // пакет в «Калькуляторе» — тоже услуга 1С: фирме без 1С с пакетом один контролёр порога (НДС, потом СНР) — в подарок, если пакет и без него выгоднее
      if (pack && !c1k && !giftN) {
        const g = ctl.filter((a) => a.x.gift).sort((a, b) => byPref(a.x.k, b.x.k))[0];
        const rest = ctl.filter((a) => a !== g), restSum = rest.reduce((t, a) => t + P[a.pk], 0);
        if (g && rest.length > 1 && restSum > P.pack) { g.gift = true; g.ctl = false; ctl = rest; ctlSum = restSum; }
      }
      if (pack) Q.pack += 1;
      ls.forEach((a) => {
        a.firm = f.id;
        if (a.gift) { a.price = 0; return; }
        if (pack && a.ctl) { a.pack = true; a.price = P.pack * P[a.pk] / ctlSum; return; }
        Q[a.pk] += 1; a.price = P[a.pk];
      });
      if (f.kasNew && ls.some((a) => a.kas && !a.gift)) kasNew += 1;
      out.push({ f, ls, kasSetup: !!(f.kasNew && ls.some((a) => a.kas && !a.gift)) });
    });
    const M = money(P, Q, pre, { giftLeft: 0, kasNew });
    const lines = []; let subtotal = 0, total = 0;
    out.forEach(({ f, ls, kasSetup }) => {
      ls.forEach((a) => {
        // отрезки: неполный первый месяц — своей строкой «с ДД.ММ, пропорционально»; если в нём дней ≤ shortDays — сразу и следующий месяц
        const s = a.l.start, d = pd(s), dm = dim(d.y, d.m), days = dm - d.d + 1, part = days < dm;
        const segs = [];
        if (part) {
          segs.push({ from: s, to: monthEnd(s, 1), units: days / dm, days, dm, label: 'за ' + monthName(s) + ' (с ' + ddmm(s) + ', пропорционально)' });
          const rest = months - 1 + (days <= shortDays ? 1 : 0);
          if (rest > 0) { const nx = addDays(monthEnd(s, 1), 1); segs.push({ from: nx, to: monthEnd(nx, rest), units: rest, days: null, dm: null, label: monthsLabel(nx, rest) }); }
        } else segs.push({ from: s, to: monthEnd(s, months), units: months, days: null, dm: null, label: monthsLabel(s, months) });
        // скидка за предоплату 6/12 мес — на весь оплачиваемый срок, включая неполный первый месяц (ответ Жанны 18, 04.12.2026)
        const disc = a.kas ? M.dKas : M.dTot;
        segs.forEach((g, gi) => {
          const full = Math.round(a.price * g.units);
          let sum = Math.round(a.price * g.units * (1 - disc / 100));
          let promo = 0, promoId = null;
          // скидка по акции — на первый оплачиваемый месяц робота (первый отрезок, не больше месяца)
          if (gi === 0 && !a.gift && a.l.promo && a.l.promo.pct > 0 && !a.kas) {
            promo = Math.round(a.price * (1 - disc / 100) * Math.min(1, g.units) * a.l.promo.pct / 100); promoId = a.l.promo.id || null; sum -= promo;
          }
          if (!a.gift) { subtotal += full; total += sum; }
          lines.push({ ref: a.l.ref, firm: f.id, kind: a.gift ? 'gift' : 'sub', key: a.pk, title: a.t + (a.pack ? ' (в пакете «Все контролёры»)' : '') + ' — оплата ' + g.label, pack: !!a.pack,
            period_from: g.from, period_to: g.to, days: g.days, days_in_month: g.dm, months: g.units >= 1 ? g.units : 0, price: Math.round(a.price), calc_pct: a.gift ? 0 : disc,
            promo_pct: promoId || promo ? a.l.promo.pct : 0, promo_sum: promo, grant_id: promoId, gift: a.gift, full: a.gift ? 0 : full, sum: a.gift ? 0 : sum, tier: a.tier });
        });
      });
      if (kasSetup) {
        subtotal += P.kc; total += P.kc;
        lines.push({ ref: null, firm: f.id, kind: 'setup', key: 'kc', title: 'Подключение Kaspi → 1С (разово)', period_from: null, period_to: null, days: null, days_in_month: null, months: null,
          price: P.kc, calc_pct: 0, promo_pct: 0, promo_sum: 0, grant_id: null, gift: false, full: P.kc, sum: P.kc });
      }
    });
    return { months, pre, lines, bad, subtotal, discount: subtotal - total, total,
      calc: { dPre: M.dPre, dVol: M.dVol, dTot: M.dTot, dKas: M.dKas, cap: P.cap, dvN: P.dvN, firms: M.firms, packFirms: Q.pack, month: Math.round(M.month + M.kasM), once: M.once } };
  }

  G.EsepCalc = { GROUPS, ALL, KAS, CTL, DEF, C1K, GIFT_T, KAS_OLD, keysOf, norm, item, tiersOf, money, invoice, dates: { addDays, monthEnd, lineStart, dim, iso, pd, monthName, monthsLabel } };
})(typeof globalThis !== 'undefined' ? globalThis : window);
