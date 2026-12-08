/* ESEP: оформление сайта и кабинета — как на устройстве | светлая | тёмная (меню как у Google). Подключать в <head>. */
/* Тестовый сайт test.esepx.kz закрыт от поисковиков. */
if (/^test\./.test(location.hostname)) { try { var nr = document.createElement('meta'); nr.name = 'robots'; nr.content = 'noindex, nofollow'; document.head.appendChild(nr); } catch (e) {} }
(function () {
  var KEY = 'esep-theme', root = document.documentElement;
  var mq = window.matchMedia ? window.matchMedia('(prefers-color-scheme: light)') : null;
  var ICON = {
    auto: '<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8M12 16v4"/></svg>',
    light: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>',
    dark: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20 14.5A8 8 0 0 1 9.5 4 8 8 0 1 0 20 14.5z"/></svg>'
  };
  var NAME = { auto: 'Как на устройстве', light: 'Светлая', dark: 'Тёмная' };
  // ---------- праздничное оформление по сезонам ----------
  // Точка расширения: строка сезона + файлы season-<id>.css/.js в корне сайта. Даты ММ-ДД по часам устройства, переход через год учитывается.
  var SEASONS = [
    { id: 'newyear', name: 'Новогоднее', from: '12-03', to: '01-10', v: '20261204sf' }
  ];
  var SKEY = 'esep-season';
  ICON.season = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2l4 6h-2.5l4 5.5H15l4 5.5H5l4-5.5H6.5l4-5.5H8z"/><path d="M12 19v3"/></svg>';
  ICON.plain = '<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="4" y="4" width="16" height="16" rx="3"/></svg>';
  function seasonNow() {
    var pv = null;
    if (/^test\./.test(location.hostname)) { // предпросмотр только на тестовом: ?season=<id> | ?season=none
      try { var q = new URLSearchParams(location.search).get('season'); if (q) sessionStorage.setItem('esep-season-pv', q); pv = sessionStorage.getItem('esep-season-pv'); } catch (e) {}
    }
    if (pv === 'none') return null;
    var d = new Date(), md = ('0' + (d.getMonth() + 1)).slice(-2) + '-' + ('0' + d.getDate()).slice(-2);
    for (var i = 0; i < SEASONS.length; i++) {
      var s = SEASONS[i];
      if (pv && pv === s.id) return s;
      if (!pv && (s.from <= s.to ? md >= s.from && md <= s.to : md >= s.from || md <= s.to)) return s;
    }
    return null;
  }
  var SEASON = seasonNow();
  function seasonOn() { try { return localStorage.getItem(SKEY) !== 'off'; } catch (e) { return true; } }
  function applySeason(byUser) {
    if (!SEASON) return;
    var on = seasonOn(), id = 'season-css-' + SEASON.id, link = document.getElementById(id);
    if (on) {
      root.setAttribute('data-season', SEASON.id);
      if (!link) { link = document.createElement('link'); link.id = id; link.rel = 'stylesheet'; link.href = '/season-' + SEASON.id + '.css?v=' + SEASON.v; document.head.appendChild(link); }
      link.disabled = false;
      if (!document.getElementById('season-js-' + SEASON.id)) { var sc = document.createElement('script'); sc.id = 'season-js-' + SEASON.id; sc.src = '/season-' + SEASON.id + '.js?v=' + SEASON.v; sc.async = true; document.head.appendChild(sc); }
    } else {
      root.removeAttribute('data-season');
      if (link) link.disabled = true;
    }
    favicon();
    try { document.dispatchEvent(new CustomEvent('esep-season', { detail: { season: SEASON.id, on: on, user: !!byUser } })); } catch (e) {}
  }
  // иконка вкладки: в сезон — праздничная версия (/img/fav/esep-<id>…), «Стандартный вид» — обычная
  function favicon() {
    var ls = document.querySelectorAll('link[data-fav]'), id = SEASON && seasonOn() ? SEASON.id : '';
    for (var i = 0; i < ls.length; i++) {
      var l = ls[i], std = l.getAttribute('data-std') || l.getAttribute('href');
      l.setAttribute('data-std', std);
      var h = id ? std.replace('/img/fav/esep', '/img/fav/esep-' + ({ newyear: 'ny' }[id] || id)) : std;
      if (l.getAttribute('href') !== h) l.setAttribute('href', h);
    }
  }
  if (SEASON) document.addEventListener('DOMContentLoaded', favicon);
  function setSeason(v, byUser) {
    try { if (v === 'off') localStorage.setItem(SKEY, 'off'); else localStorage.removeItem(SKEY); } catch (e) {}
    applySeason(byUser); paint();
  }
  applySeason(false);
  function get() { try { var t = localStorage.getItem(KEY); return t === 'light' || t === 'dark' ? t : 'auto'; } catch (e) { return 'auto'; } }
  function eff(t) { return t === 'auto' ? (mq && mq.matches ? 'light' : 'dark') : t; }
  function paint() {
    var t = get(), e = eff(t);
    if (t === 'auto') root.removeAttribute('data-theme'); else root.setAttribute('data-theme', t);
    var m = document.querySelector('meta[name="theme-color"]'); if (m) m.setAttribute('content', e === 'light' ? '#ffffff' : '#271d3b');
    var imgs = document.querySelectorAll('img[data-logo]');
    for (var i = 0; i < imgs.length; i++) imgs[i].src = '/img/esep-logo-ring.png';
    var bs = document.querySelectorAll('[data-theme-toggle]');
    for (var j = 0; j < bs.length; j++) { bs[j].innerHTML = ICON[e === 'light' ? 'light' : 'dark']; bs[j].title = 'Оформление: ' + NAME[t].toLowerCase(); bs[j].setAttribute('aria-label', 'Оформление: ' + NAME[t].toLowerCase()); }
    var items = document.querySelectorAll('.theme-menu [data-t]');
    for (var k = 0; k < items.length; k++) items[k].setAttribute('aria-checked', String(items[k].getAttribute('data-t') === t));
    var ss = document.querySelectorAll('.theme-menu [data-s]'), son = seasonOn();
    for (var n = 0; n < ss.length; n++) ss[n].setAttribute('aria-checked', String((ss[n].getAttribute('data-s') === 'on') === son));
  }
  function set(t) { try { if (t === 'auto') localStorage.removeItem(KEY); else localStorage.setItem(KEY, t); } catch (e) {} paint(); }
  var menu = null, owner = null;
  function close() { if (menu) { menu.remove(); menu = null; if (owner) owner.setAttribute('aria-expanded', 'false'); owner = null; } }
  function open(btn) {
    close(); owner = btn; btn.setAttribute('aria-expanded', 'true');
    menu = document.createElement('div'); menu.className = 'theme-menu'; menu.setAttribute('role', 'menu');
    var h = '<div class="tm-title">Оформление</div>';
    ['auto', 'light', 'dark'].forEach(function (t) { h += '<button type="button" role="menuitemradio" data-t="' + t + '"><span class="tm-ic">' + ICON[t] + '</span><span>' + NAME[t] + '</span><span class="tm-ok" aria-hidden="true">✓</span></button>'; });
    if (SEASON) {
      h += '<div class="tm-sep" role="separator"></div><div class="tm-title">Праздничное оформление</div>';
      h += '<button type="button" role="menuitemradio" data-s="on"><span class="tm-ic">' + ICON.season + '</span><span>' + SEASON.name + '</span><span class="tm-ok" aria-hidden="true">✓</span></button>';
      h += '<button type="button" role="menuitemradio" data-s="off"><span class="tm-ic">' + ICON.plain + '</span><span>Стандартный вид</span><span class="tm-ok" aria-hidden="true">✓</span></button>';
    }
    menu.innerHTML = h; document.body.appendChild(menu);
    var r = btn.getBoundingClientRect(), w = menu.offsetWidth;
    menu.style.top = (r.bottom + 8) + 'px';
    menu.style.left = Math.max(8, Math.min(r.right - w, window.innerWidth - w - 8)) + 'px';
    paint();
    var first = menu.querySelector('[aria-checked="true"]') || menu.querySelector('button'); if (first) first.focus();
  }
  paint();
  document.addEventListener('DOMContentLoaded', paint);
  document.addEventListener('click', function (ev) {
    var b = ev.target.closest && ev.target.closest('[data-theme-toggle]');
    if (b) { ev.preventDefault(); if (menu && owner === b) close(); else open(b); return; }
    var it = ev.target.closest && ev.target.closest('.theme-menu [data-t]');
    if (it) { set(it.getAttribute('data-t')); close(); return; }
    var si = ev.target.closest && ev.target.closest('.theme-menu [data-s]');
    if (si) { setSeason(si.getAttribute('data-s'), true); close(); return; }
    if (menu && !(ev.target.closest && ev.target.closest('.theme-menu'))) close();
  });
  document.addEventListener('keydown', function (ev) { if (ev.key === 'Escape') close(); });
  window.addEventListener('resize', close); window.addEventListener('scroll', close, { passive: true });
  if (mq && mq.addEventListener) mq.addEventListener('change', paint);
  // кнопки «Наверх» и «Вниз» на всех страницах (решение Жанны 08.12.2026): «Наверх» — когда прокрутили больше экрана,
  // «Вниз» — когда до низа страницы далеко (внизу, например, бегунок широкой таблицы)
  function toTop() {
    if (document.querySelector('.to-top')) return;
    var mk = function (cls, title, d, go) {
      var b = document.createElement('button'); b.type = 'button'; b.className = cls; b.title = title; b.setAttribute('aria-label', title);
      b.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="' + d + '"/></svg>';
      b.onclick = go; document.body.appendChild(b); return b;
    };
    var up = mk('to-top', 'Наверх', 'M12 19V5M5 12l7-7 7 7', function () { window.scrollTo({ top: 0, behavior: 'smooth' }); });
    var dn = mk('to-top to-bot', 'Вниз', 'M12 5v14M5 12l7 7 7-7', function () { window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'smooth' }); });
    var upd = function () {
      raf = 0;
      var h = window.innerHeight, rest = document.documentElement.scrollHeight - window.scrollY - h;
      up.classList.toggle('show', window.scrollY > Math.max(400, h * 0.8));
      dn.classList.toggle('show', rest > Math.max(300, h * 0.5));
    };
    // не чаще раза за кадр: высота страницы меняется и без прокрутки (переход между разделами кабинета, раскрытие списков, анимации)
    var raf = 0, later = function () { if (!raf) raf = requestAnimationFrame(upd); };
    window.addEventListener('scroll', later, { passive: true }); window.addEventListener('resize', later);
    if (window.ResizeObserver) new ResizeObserver(later).observe(document.body);
    upd();
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', toTop); else toTop();
  window.esepTheme = {
    paint: paint, set: set,
    eff: function () { return eff(get()); },
    season: function () { return SEASON && seasonOn() ? SEASON.id : null; },
    setSeason: function (v) { if (v === 'on' || v === 'off') setSeason(v, false); }
  };
})();
