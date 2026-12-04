/* ESEP: новогоднее оформление «Мягкая зима» (выбор Жанны 03.12.2026) — сияние со звёздочками в шапке, мягкие сугробы под шапкой,
   округлые ёлочки из-за сугроба, линейная ёлочка у логотипа сайта (в кабинете — у заголовка «Главная», это CSS),
   стеклянные шары на нитях в шапке кабинета (качаются от «ветра», от мыши — сильнее), новый помощник в шапке и шарфе,
   снегопад (снежинки-кристаллы под карточками; в кабинете — только на главной, на сайте — на всех страницах поверх фонов разделов).
   Подключает theme.js только в сезон; включено, пока на <html> стоит data-season="newyear". Стили — season-newyear.css. */
(function () {
  var root = document.documentElement, CAB = /^\/cabinet/.test(location.pathname), NS = 'http://www.w3.org/2000/svg';
  var RM = window.matchMedia ? window.matchMedia('(prefers-reduced-motion: reduce)') : null;
  // сайт (04.12.2026): снег по всей странице, поверх фонов разделов, но под содержимым — правила html.ny-site в season-newyear.css
  if (!CAB) root.classList.add('ny-site');
  function on() { return root.getAttribute('data-season') === 'newyear'; }
  function ready(f) { if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', f); else f(); }
  function html(s) { var t = document.createElement('template'); t.innerHTML = s; return t.content.firstElementChild; }
  function top() { return document.querySelector('header.top'); }
  // после смены высоты шапки кабинет пересчитывает --top-h (меню слева, панель задач)
  function relayout() { try { window.dispatchEvent(new Event('resize')); } catch (e) {} }

  // ---------- общие градиенты (в видимом SVG нулевого размера: в скрытом Chrome не рисует градиенты) ----------
  var DEFS = '<svg id="ny-defs" width="0" height="0" style="position:absolute;width:0;height:0" aria-hidden="true"><defs>' +
    '<linearGradient id="ny-tg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#8360c3"/><stop offset="1" stop-color="#2ebf91"/></linearGradient>' +
    '<radialGradient id="ny-sg" cx="40%" cy="35%" r="70%"><stop offset="0" stop-color="#fff3c4"/><stop offset=".5" stop-color="#f5c451"/><stop offset="1" stop-color="#d99a1e"/></radialGradient>' +
    '<linearGradient id="ny-fir1" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#3fd3a3"/><stop offset="1" stop-color="#1a8566"/></linearGradient>' +
    '<linearGradient id="ny-fir2" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#2fae88"/><stop offset="1" stop-color="#146b52"/></linearGradient>' +
    '<linearGradient id="ny-fir3" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#a088dc"/><stop offset="1" stop-color="#6a48b3"/></linearGradient>' +
    '<filter id="ny-soft-glow" x="-100%" y="-100%" width="300%" height="300%"><feGaussianBlur stdDeviation="1.8" result="b"/><feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter>' +
    '</defs></svg>';

  // ---------- шапка: сияние в цветах ESEP со звёздочками ----------
  function sky() {
    var pos = [[34, 14], [41, 40], [47, 22], [52, 50], [58, 12], [63, 34], [69, 54], [72, 20], [36, 58], [55, 30], [66, 8], [44, 8], [12, 26], [22, 48], [84, 44], [90, 16]], s = '';
    pos.forEach(function (p, i) { s += '<i class="ny-star' + (i % 4 === 0 ? ' lg' : '') + (i % 2 ? ' d' : '') + '" style="left:' + p[0] + '%;top:' + p[1] + 'px;--dl:-' + (i * 0.7).toFixed(1) + 's"></i>'; });
    return '<div class="ny-sky" aria-hidden="true"><div class="ny-aurora"></div>' + s + '</div>';
  }
  // ---------- под шапкой: мягкая волнистая линия сугробов и округлые ёлочки, выглядывающие из-за сугроба ----------
  function cap(x, y, w) { return '<path d="M' + (x - w) + ' ' + (y + 5) + 'c' + (w * .3) + ' -5 ' + (w * .7) + ' -7 ' + w + ' -7s' + (w * .7) + ' 2 ' + w + ' 7c-' + (w * .35) + ' -1.6 -' + (w * .6) + ' 1.4 -' + w + ' 0s-' + (w * .65) + ' -1.6 -' + w + ' 0z" fill="#fff" opacity=".92"/>'; }
  var FIRS = '<svg class="ny-firs" viewBox="0 0 150 60" aria-hidden="true">' +
    '<path d="M38 4C47 16 60 31 60 44c0 11-9.6 18-22 18S16 55 16 44C16 31 29 16 38 4z" fill="url(#ny-fir1)"/>' + cap(38, 8, 7) +
    '<path d="M30 20c-4 6-7 13-7 20" fill="none" stroke="#fff" stroke-opacity=".3" stroke-width="2.4" stroke-linecap="round"/>' +
    '<circle cx="90" cy="46" r="20" fill="url(#ny-fir2)"/><circle cx="90" cy="26" r="14" fill="url(#ny-fir2)"/><circle cx="90" cy="12" r="8.5" fill="url(#ny-fir2)"/>' + cap(90, 5, 6) +
    '<path d="M80 22c2-4 5-6 9-7" fill="none" stroke="#fff" stroke-opacity=".3" stroke-width="2.2" stroke-linecap="round"/>' +
    '<path d="M128 22c6 8 13 16 13 24 0 7-6 12-13 12s-13-5-13-12c0-8 7-16 13-24z" fill="url(#ny-fir3)"/>' + cap(128, 24, 4.5) +
    '</svg>';
  var DRIFT = '<div class="ny-drift" aria-hidden="true">' +
    '<svg class="back" viewBox="0 0 1200 30" preserveAspectRatio="none"><path d="M0 30V20C100 4 200 4 300 16S500 28 600 14 800 2 900 14 1100 26 1200 12V30Z"/></svg>' +
    FIRS +
    '<svg class="front" viewBox="0 0 1200 30" preserveAspectRatio="none"><path d="M0 30V18C120 6 220 8 330 18S540 30 660 20 860 8 980 18 1150 24 1200 16V30Z"/></svg></div>';
  // ---------- главная сайта: сияние со звёздочками на первом экране, сугробы внизу первого экрана и над подвалом (без ёлочек) ----------
  function heroSky() {
    var pos = [[62, 18], [70, 44], [76, 12], [82, 36], [88, 20], [93, 52], [66, 70], [86, 76]], s = '';
    pos.forEach(function (p, i) { s += '<i class="ny-star' + (i % 3 === 0 ? ' lg' : '') + '" style="left:' + p[0] + '%;top:' + p[1] + '%;--dl:-' + (i * 0.9).toFixed(1) + 's"></i>'; });
    return '<div class="ny-sky ny-hsky" aria-hidden="true"><div class="ny-aurora"></div>' + s + '</div>';
  }
  var SDRIFT = '<div class="ny-drift ny-sdrift" aria-hidden="true">' +
    '<svg class="back" viewBox="0 0 1200 30" preserveAspectRatio="none"><path d="M0 30V20C100 4 200 4 300 16S500 28 600 14 800 2 900 14 1100 26 1200 12V30Z"/></svg>' +
    '<svg class="front" viewBox="0 0 1200 30" preserveAspectRatio="none"><path d="M0 30V18C120 6 220 8 330 18S540 30 660 20 860 8 980 18 1150 24 1200 16V30Z"/></svg></div>';
  function greet() { // в декабре — «С наступающим», в январе — «С Новым … годом»
    var d = new Date(), y = d.getFullYear(), dec = d.getMonth() === 11;
    return '<div class="ny-greet">' + TREE + '<span>' + (dec ? 'С наступающим ' + (y + 1) + ' годом' : 'С Новым ' + y + ' годом') + '</span></div>';
  }
  function site() {
    var h = document.querySelector('main .hero'), f = document.querySelector('body > footer');
    if (h && !h.querySelector('.ny-hsky')) {
      h.insertBefore(html(heroSky()), h.firstChild);
      h.appendChild(html(SDRIFT));
      var col = h.querySelector('.in > div'); if (col) col.insertBefore(html(greet()), col.firstChild);
    }
    if (f && !f.querySelector('.ny-sdrift')) f.appendChild(html(SDRIFT));
  }
  // ---------- линейная ёлочка (сайт — рядом с логотипом) ----------
  var TREE = '<svg class="ny-tree" viewBox="0 0 40 50" aria-hidden="true">' +
    '<path d="M20 12L12.5 22.5H16L9 32.5H13L5.5 43H34.5L27 32.5H31L24 22.5H27.5Z" fill="none" stroke="url(#ny-tg)" stroke-width="1.6" stroke-linejoin="round"/>' +
    '<path d="M20 43v4.5" stroke="url(#ny-tg)" stroke-width="1.6" stroke-linecap="round"/>' +
    '<path d="M14.5 27.5Q20 30.5 26 26.5M11 38Q20 41.5 29.5 36.5" fill="none" stroke="#f5c451" stroke-width="1.3" stroke-linecap="round" stroke-dasharray=".1 3.2" opacity=".95"/>' +
    '<path class="ny-star5" d="M20 2.2l1.5 3.1 3.4.5-2.5 2.4.6 3.4-3-1.6-3 1.6.6-3.4-2.5-2.4 3.4-.5z" fill="url(#ny-sg)" filter="url(#ny-soft-glow)"/></svg>';
  // ---------- стеклянные шары на нитях (шапка кабинета, справа) ----------
  function ball(x, len, r, c1, c2, id) {
    var cy = len + r;
    return '<g class="ny-gb" style="transform-origin:' + x + 'px 0px">' +
      '<line x1="' + x + '" y1="0" x2="' + x + '" y2="' + (len - 2) + '" stroke="currentColor" stroke-opacity=".45" stroke-width=".8"/>' +
      '<rect x="' + (x - 2.6) + '" y="' + (len - 3) + '" width="5.2" height="4" rx="1" fill="#d9c58a"/>' +
      '<defs><radialGradient id="' + id + '" cx="35%" cy="30%" r="75%"><stop offset="0" stop-color="#fff" stop-opacity=".9"/><stop offset=".25" stop-color="' + c1 + '" stop-opacity=".85"/><stop offset="1" stop-color="' + c2 + '" stop-opacity=".95"/></radialGradient></defs>' +
      '<circle cx="' + x + '" cy="' + cy + '" r="' + r + '" fill="url(#' + id + ')"/>' +
      '<circle cx="' + x + '" cy="' + cy + '" r="' + (r - .6) + '" fill="none" stroke="#fff" stroke-opacity=".35" stroke-width=".8"/>' +
      '<ellipse cx="' + (x - r * .35) + '" cy="' + (cy - r * .4) + '" rx="' + (r * .32) + '" ry="' + (r * .18) + '" fill="#fff" opacity=".8" transform="rotate(-30 ' + (x - r * .35) + ' ' + (cy - r * .4) + ')"/>' +
      '</g>';
  }
  var BALLS = '<svg class="ny-balls" viewBox="0 0 150 124" aria-hidden="true">' + ball(30, 46, 13, '#9a78e0', '#4b2f8a', 'ny-gb1') + ball(78, 72, 16, '#5fe0b6', '#167a5c', 'ny-gb2') + ball(122, 34, 11, '#8fd3ef', '#2c6f9a', 'ny-gb3') + '</svg>';

  // шары: маятник с затуханием — «ветер» иногда подталкивает, наведение мыши качает сильнее
  var braf = 0, bst = [], blast = 0, bT = 0;
  function bstep(now) {
    braf = requestAnimationFrame(bstep);
    var dt = Math.min(.05, (now - blast) / 1000); blast = now; bT += dt;
    bst.forEach(function (s) {
      if (bT > s.next) { s.w += (Math.random() < .5 ? -1 : 1) * (8 + Math.random() * 10); s.next = bT + 3.5 + Math.random() * 3; }
      s.w += (-s.k * s.a - 0.75 * s.w) * dt; s.a += s.w * dt;
      s.el.style.transform = 'rotate(' + s.a.toFixed(2) + 'deg)';
    });
  }
  function ballsGo() {
    var run = bst.length && on() && !document.hidden && !(RM && RM.matches);
    if (run && !braf) { blast = performance.now(); braf = requestAnimationFrame(bstep); }
    if (!run && braf) { cancelAnimationFrame(braf); braf = 0; }
  }
  function ballsInit(svg) {
    var L = [46, 72, 34];
    bst = Array.prototype.map.call(svg.querySelectorAll('.ny-gb'), function (el, i) { return { el: el, c: el.querySelector('circle'), a: (i - 1) * 3, w: 0, k: 300 / L[i], next: 1 + i * 1.3, in: false }; });
    ballsGo();
  }
  // мышь у шара — толчок (сами шары клики не ловят: под ними могут быть кнопки)
  var mmq = false;
  document.addEventListener('mousemove', function (ev) {
    if (!bst.length || mmq) return; mmq = true;
    requestAnimationFrame(function () {
      mmq = false;
      bst.forEach(function (s) {
        var r = s.c.getBoundingClientRect(), hit = r.width && ev.clientX >= r.left && ev.clientX <= r.right && ev.clientY >= r.top && ev.clientY <= r.bottom;
        if (hit && !s.in) s.w += (s.a >= 0 ? 1 : -1) * 38;
        s.in = hit;
      });
    });
  }, { passive: true });

  function deco() {
    var t = top(); if (!t || t.querySelector('.ny-sky')) return;
    if (!document.getElementById('ny-defs')) document.body.appendChild(html(DEFS));
    t.insertBefore(html(sky()), t.firstChild);
    t.appendChild(html(DRIFT));
    if (CAB) { var b = html(BALLS); t.appendChild(b); ballsInit(b); }
    else {
      var img = t.querySelector('img.brand-logo');
      if (img && !t.querySelector('.ny-tree')) img.insertAdjacentElement('afterend', html(TREE));
      site();
    }
    relayout();
  }
  function undeco() {
    var had = !!document.querySelector('.ny-sky');
    document.querySelectorAll('.ny-sky,.ny-drift,.ny-balls,.ny-greet,.ny-tree,#ny-defs').forEach(function (x) { x.remove(); });
    bst = []; ballsGo();
    if (had) relayout();
  }

  // ---------- помощник: новый (мягкие формы, экран-лицо) в шапке с помпоном и шарфе; наряд смещён влево — его видно, когда помощник выглядывает ----------
  var ROBOT = '<defs>' +
    '<filter id="rb-glow" x="-60%" y="-60%" width="220%" height="220%"><feGaussianBlur stdDeviation="2.2" result="b"/><feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter>' +
    '<filter id="rb-soft" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="3"/></filter>' +
    '<radialGradient id="rn-shell" cx="32%" cy="20%" r="90%"><stop offset="0" stop-color="#ffffff"/><stop offset=".5" stop-color="#f3f1fa"/><stop offset="1" stop-color="#c9c3e0"/></radialGradient>' +
    '<linearGradient id="rn-rim" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#ffffff"/><stop offset="1" stop-color="#aea6cf"/></linearGradient>' +
    '<linearGradient id="rn-grad" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#8360c3"/><stop offset="1" stop-color="#2ebf91"/></linearGradient>' +
    '<linearGradient id="rn-screen" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#2d2254"/><stop offset=".55" stop-color="#181033"/><stop offset="1" stop-color="#0f0a22"/></linearGradient>' +
    '<linearGradient id="rn-eye" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#c9b8ff"/><stop offset="1" stop-color="#6ff2c9"/></linearGradient>' +
    '<linearGradient id="ny-red" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#f0424f"/><stop offset=".6" stop-color="#c81e30"/><stop offset="1" stop-color="#931527"/></linearGradient>' +
    '<linearGradient id="ny-fur" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#ffffff"/><stop offset="1" stop-color="#dfe3f1"/></linearGradient>' +
    '<radialGradient id="ny-pom" cx="38%" cy="32%" r="70%"><stop offset="0" stop-color="#fff"/><stop offset=".7" stop-color="#eef0f8"/><stop offset="1" stop-color="#cfd4e6"/></radialGradient>' +
    '<linearGradient id="ny-scarf" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#8360c3"/><stop offset="1" stop-color="#2ebf91"/></linearGradient>' +
    '<linearGradient id="ny-scarf2" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#6f68c0"/><stop offset="1" stop-color="#2ebf91"/></linearGradient>' +
    '</defs>' +
    '<ellipse class="rb-ground" cx="70" cy="157" rx="28" ry="4.5" fill="#140b2a" opacity=".3" filter="url(#rb-soft)"/>' +
    '<g class="rn-float">' +
    '<g class="rb-body">' +
      '<rect x="34" y="113" width="12" height="25" rx="6" fill="url(#rn-shell)" stroke="#cdc8e0" stroke-width=".6" transform="rotate(20 40 115)"/>' +
      '<rect x="94" y="113" width="12" height="25" rx="6" fill="url(#rn-shell)" stroke="#cdc8e0" stroke-width=".6" transform="rotate(-20 100 115)"/>' +
      '<path d="M70 105c16 0 26 9.5 26 23 0 14-11 22-26 22s-26-8-26-22c0-13.5 10-23 26-23z" fill="url(#rn-shell)" stroke="#cdc8e0" stroke-width=".6"/>' +
      '<path d="M55 114c4-3 9-4.4 14-4.6" fill="none" stroke="#fff" stroke-width="2.6" stroke-linecap="round" opacity=".9"/>' +
      '<rect x="59" y="125" width="22" height="5.5" rx="2.75" fill="url(#rn-grad)" filter="url(#rb-glow)"/>' +
      '<path class="rb-tail" d="M49 106c-5 6-11 13-19 18-2.2 1.4-1.2 4.4 1.4 4.2 7-.8 13-7 18.6-14 1.8-2.4 1.6-6.4-1-8.2z" fill="url(#ny-scarf2)"/>' +
      '<path class="rb-tail" style="animation-delay:-1.2s" d="M52 108c-1.6 7-4.4 14-9 20-1.4 2 .6 4 2.8 2.8 5-3 8.6-10 10.4-17 .6-2.6-2.4-5.6-4.2-5.8z" fill="url(#ny-scarf)"/>' +
      '<path d="M32 125.4l-2.6 2.6M35 126.6l-2 3M44.4 129l-1 3.4M47.4 129.6l-.4 3.4" stroke="#2ebf91" stroke-width="1.4" stroke-linecap="round"/>' +
      '<path d="M45 101c16 5.4 34 5.4 50 0 2.2-.8 4.2.8 4 3l-.6 5.6c-.2 2-2 3.4-4 2.8-15-3.6-30-3.6-45 0-2 .6-3.8-.8-4-2.8l-.6-5.6c-.2-2.2 1.8-3.8 4-3z" fill="url(#ny-scarf)"/>' +
      '<path d="M57 103.4l-.8 9M70 104.4v9M83 103.4l.8 9" stroke="#fff" stroke-opacity=".32" stroke-width="2.4"/>' +
    '</g>' +
    '<g class="rb-head">' +
      '<rect x="13" y="51" width="13" height="26" rx="6.5" fill="url(#rn-grad)"/><rect x="16" y="55" width="3" height="10" rx="1.5" fill="#fff" opacity=".45"/>' +
      '<rect x="114" y="51" width="13" height="26" rx="6.5" fill="url(#rn-grad)"/>' +
      '<rect x="21" y="22" width="98" height="81" rx="37" fill="url(#rn-shell)" stroke="url(#rn-rim)" stroke-width="1.2"/>' +
      '<rect x="31" y="39" width="78" height="51" rx="25.5" fill="url(#rn-screen)"/>' +
      '<rect x="31" y="39" width="78" height="51" rx="25.5" fill="none" stroke="url(#rn-grad)" stroke-width="1.6" opacity=".95"/>' +
      '<path d="M40 50c5-5 13-7.6 23-7.6" fill="none" stroke="#fff" stroke-width="2" stroke-linecap="round" opacity=".2"/>' +
      '<path d="M96 44l-14 42" stroke="#fff" stroke-width="7" opacity=".04"/>' +
      '<g class="rb-look"><g filter="url(#rb-glow)">' +
        '<rect class="rn-eye" x="49" y="53" width="11" height="17" rx="5.5" fill="url(#rn-eye)"/>' +
        '<rect class="rn-eye" x="80" y="53" width="11" height="17" rx="5.5" fill="url(#rn-eye)"/>' +
        '<path d="M63 78c4.4 2.6 9.6 2.6 14 0" fill="none" stroke="#7df3cd" stroke-width="2" stroke-linecap="round"/>' +
      '</g></g>' +
      '<path d="M113 33C112 13 95 2 72 2 55 2 41 8 31 18 25 24 20 31 16 39c-1.4 3 1.6 5 3.8 3 3.6-3.4 7.2-5 10.8-5.4z" fill="url(#ny-red)"/>' +
      '<path d="M31 18c6 4 10 10 12 16" fill="none" stroke="#6d0c1c" stroke-opacity=".35" stroke-width="2" stroke-linecap="round"/>' +
      '<path d="M56 9c8-3 17-4 26-2" fill="none" stroke="#fff" stroke-opacity=".35" stroke-width="3" stroke-linecap="round"/>' +
      '<rect x="23" y="26" width="94" height="15" rx="7.5" fill="url(#ny-fur)" stroke="#d6dbeb" stroke-width=".6" transform="rotate(-5 70 34)"/>' +
      '<g class="rb-pom"><circle cx="15" cy="44" r="8" fill="url(#ny-pom)" stroke="#d6dbeb" stroke-width=".6"/><path d="M11.4 41c1.2-1.6 3-2.2 4.6-2" fill="none" stroke="#fff" stroke-width="1.4" stroke-linecap="round"/></g>' +
    '</g>' +
    '</g>';
  var robotStd = null;
  function robot() {
    var svg = document.querySelector('#ai-fab-btn svg');
    if (!svg || svg.classList.contains('rb-ny')) return;
    robotStd = svg.innerHTML; svg.innerHTML = ROBOT; svg.classList.add('rb-ny');
  }
  function unrobot() {
    var svg = document.querySelector('#ai-fab-btn svg.rb-ny');
    if (svg && robotStd !== null) { svg.innerHTML = robotStd; svg.classList.remove('rb-ny'); }
  }

  // ---------- снегопад: один canvas ПОД карточками (z-index:-1), до 26 шестилучевых снежинок (на телефоне до 14); в кабинете только на главной ----------
  // Снежинки — SVG-кристаллы с веточками (4 формы), растрируются один раз в маленькие спрайты; непрозрачность 0.25–0.45, медленно вращаются.
  var ARMS = [
    'M0 0V-44M0-17L-10-27M0-17L10-27M0-30L-7-37M0-30L7-37',
    'M0-12L10.4-6M0-12V-44M0-27L-8-34M0-27L8-34M-4-40L0-44L4-40',
    'M0 0V-46M0-12L-6-17M0-12L6-17M0-22L-10-30M0-22L10-30M0-33L-7-39M0-33L7-39',
    'M0 0V-46M0-31L-9-42M0-31L9-42M0-15L-8-21M0-15L8-21'
  ];
  var SPR = { dark: [], light: [] }, SPX = 64;
  function flakeSvg(arm, col) {
    var g = '';
    for (var k = 0; k < 6; k++) g += '<path transform="rotate(' + k * 60 + ')" d="' + arm + '"/>';
    return '<svg xmlns="' + NS + '" viewBox="-50 -50 100 100" width="' + SPX + '" height="' + SPX + '"><g fill="none" stroke="' + col + '" stroke-width="6.5" stroke-linecap="round" stroke-linejoin="round">' + g + '</g></svg>';
  }
  function sprites() {
    if (SPR.dark.length) return;
    [['dark', '#eaf3ff'], ['light', '#7f9bd0']].forEach(function (t) {
      ARMS.forEach(function (arm, i) {
        var img = new Image();
        img.onload = function () {
          var c = document.createElement('canvas'); c.width = c.height = SPX;
          var x = c.getContext('2d'); if (!x) return; x.drawImage(img, 0, 0, SPX, SPX); SPR[t[0]][i] = c;
        };
        img.src = 'data:image/svg+xml,' + encodeURIComponent(flakeSvg(arm, t[1]));
        SPR[t[0]][i] = null;
      });
    });
  }
  var cv = null, ctx = null, fl = [], raf = 0, W = 0, H = 0, DPR = 1, last = 0, light = false, tick = 0;
  function weak() {
    return (RM && RM.matches) || (navigator.hardwareConcurrency && navigator.hardwareConcurrency <= 2) || (navigator.deviceMemory && navigator.deviceMemory <= 2);
  }
  function allowed() {
    if (!on() || document.hidden || weak()) return false;
    if (!CAB) return true;
    var v = document.getElementById('v-firms'), s = document.getElementById('fm-sub');
    return !!(v && !v.hidden && s && !s.hidden);
  }
  function size() {
    if (!cv) return;
    DPR = Math.min(window.devicePixelRatio || 1, 2); W = window.innerWidth; H = window.innerHeight;
    cv.width = Math.round(W * DPR); cv.height = Math.round(H * DPR); ctx.setTransform(DPR, 0, 0, DPR, 0, 0);
    var n = W <= 600 ? 14 : 26;
    while (fl.length < n) fl.push(flake(true)); fl.length = n;
  }
  function flake(any) {
    var s = 8 + Math.random() * 10;
    return {
      x: Math.random() * W, y: any ? Math.random() * H : -s, s: s, k: Math.floor(Math.random() * ARMS.length),
      vy: .22 + s * .018 + Math.random() * .18, ph: Math.random() * 6.28, sw: .25 + Math.random() * .45,
      rot: Math.random() * 6.28, vr: (Math.random() < .5 ? -1 : 1) * (.003 + Math.random() * .007), a: .25 + Math.random() * .2
    };
  }
  function themeNow() { light = !!(window.esepTheme && window.esepTheme.eff && window.esepTheme.eff() === 'light'); }
  function frame(t) {
    raf = requestAnimationFrame(frame);
    var dt = last ? Math.min((t - last) / 16.7, 3) : 1; last = t;
    if (++tick % 60 === 0) themeNow();
    var spr = SPR[light ? 'light' : 'dark'];
    ctx.clearRect(0, 0, W, H);
    for (var i = 0; i < fl.length; i++) {
      var f = fl[i];
      f.ph += .01 * dt; f.y += f.vy * dt; f.x += Math.sin(f.ph) * f.sw * .5 * dt; f.rot += f.vr * dt;
      if (f.y > H + f.s || f.x < -20 || f.x > W + 20) { fl[i] = flake(false); continue; }
      var img = spr[f.k]; if (!img) continue;
      ctx.save(); ctx.globalAlpha = f.a; ctx.translate(f.x, f.y); ctx.rotate(f.rot);
      ctx.drawImage(img, -f.s / 2, -f.s / 2, f.s, f.s); ctx.restore();
    }
  }
  function start() {
    if (raf) return;
    if (!cv) {
      cv = document.createElement('canvas'); cv.id = 'ny-snow'; if (!CAB) cv.className = 'site'; cv.setAttribute('aria-hidden', 'true');
      ctx = cv.getContext('2d'); if (!ctx) { cv = null; return; }
      document.body.appendChild(cv); window.addEventListener('resize', size, { passive: true });
    }
    sprites(); themeNow(); cv.hidden = false; size(); last = 0; raf = requestAnimationFrame(frame);
  }
  function stop() {
    if (raf) { cancelAnimationFrame(raf); raf = 0; }
    if (cv) { ctx.clearRect(0, 0, W, H); cv.hidden = true; }
  }
  function check() { if (allowed()) start(); else stop(); ballsGo(); }

  function apply() {
    if (on()) { deco(); robot(); }
    else { undeco(); unrobot(); }
    check();
  }
  ready(function () {
    apply();
    document.addEventListener('esep-season', apply);
    document.addEventListener('visibilitychange', check);
    if (RM && RM.addEventListener) RM.addEventListener('change', check);
    window.addEventListener('hashchange', function () { setTimeout(check, 50); });
    if (CAB) setInterval(check, 1000); // кабинет переключает страницы и без смены адреса (вход, выход)
  });
})();
