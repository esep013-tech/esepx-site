/* ESEP: новогоднее оформление — гирлянда, ёлка у логотипа сайта, шапка и шарф помощника, снегопад (снежинки-кристаллы под карточками).
   Подключает theme.js только в сезон; включено, пока на <html> стоит data-season="newyear". Стили — season-newyear.css. */
(function () {
  var root = document.documentElement, CAB = /^\/cabinet/.test(location.pathname), NS = 'http://www.w3.org/2000/svg';
  function on() { return root.getAttribute('data-season') === 'newyear'; }
  function ready(f) { if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', f); else f(); }
  function svgNode(s) { var d = new DOMParser().parseFromString('<svg xmlns="' + NS + '">' + s + '</svg>', 'image/svg+xml'); return document.importNode(d.documentElement.firstElementChild, true); }

  // ---------- гирлянда под фирменной полосой ----------
  function garland() {
    if (document.querySelector('.ny-garland')) return;
    var g = document.createElement('div'); g.className = 'ny-garland' + (CAB ? '' : ' site'); g.setAttribute('aria-hidden', 'true');
    document.body.appendChild(g);
  }
  // ---------- ёлка рядом с логотипом в шапке сайта (в кабинете — у заголовка «Главная», это CSS) ----------
  function tree() {
    if (CAB) return;
    var img = document.querySelector('header img.brand-logo');
    if (!img || (img.nextElementSibling && img.nextElementSibling.classList.contains('ny-tree'))) return;
    var t = document.createElement('span'); t.className = 'ny-tree'; t.setAttribute('aria-hidden', 'true');
    img.insertAdjacentElement('afterend', t);
  }
  // ---------- помощник: меховая шапка (в голове — двигается вместе с ней) и шарф (на шее) ----------
  var FUR = '<filter id="rb-fur" x="-25%" y="-40%" width="150%" height="180%"><feTurbulence type="fractalNoise" baseFrequency=".75" numOctaves="2" seed="4" result="n"/><feDisplacementMap in="SourceGraphic" in2="n" scale="4.5" xChannelSelector="R" yChannelSelector="G"/></filter>';
  var FUR2 = '<filter id="rb-knit" x="-10%" y="-10%" width="120%" height="120%"><feTurbulence type="fractalNoise" baseFrequency="1.1" numOctaves="1" seed="9" result="n"/><feDisplacementMap in="SourceGraphic" in2="n" scale="1.8" xChannelSelector="R" yChannelSelector="G"/></filter>';
  var RED = '<linearGradient id="rb-red" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#ff5a66"/><stop offset=".55" stop-color="#d81f2e"/><stop offset="1" stop-color="#9c1220"/></linearGradient>';
  var HAT = '<g class="rb-ny">' +
    '<path d="M28 39C29 14 50 0 74 1c23 1 39 13 47 35 2 6 3 12 2 18-5-8-9-13-13-16z" fill="url(#rb-red)"/>' +
    '<path d="M44 22c8-10 22-15 36-14" fill="none" stroke="#fff" stroke-width="2.4" stroke-linecap="round" opacity=".28"/>' +
    '<path d="M24 41Q70 25 116 41" fill="none" stroke="#fbfcff" stroke-width="12" stroke-linecap="round" filter="url(#rb-fur)"/>' +
    '<path d="M28 44Q70 31 112 44" fill="none" stroke="#d9def0" stroke-width="3" stroke-linecap="round" opacity=".7" filter="url(#rb-fur)"/>' +
    '<circle cx="123" cy="56" r="9" fill="#fbfcff" filter="url(#rb-fur)"/><circle cx="125" cy="59" r="4" fill="#d9def0" opacity=".6"/>' +
    '</g>';
  var SCARF = '<g class="rb-ny" filter="url(#rb-knit)">' +
    '<path d="M82 116l5 25c3 1 7 0 10-2l-5-24z" fill="url(#rb-red)"/>' +
    '<path d="M84.5 127l9-2M86 133l9-2" stroke="#fff" stroke-width="2.2" opacity=".9"/>' +
    '<path d="M87.5 141v4M90.5 141v4.5M93.5 140v4.5M96 139v4" stroke="#ff8a92" stroke-width="1.6" stroke-linecap="round"/>' +
    '<path d="M43 108c17-8 37-8 54 0l1 10c-17 7-39 7-56 0z" fill="url(#rb-red)"/>' +
    '<path d="M50 105.5l1 15M62 103.5l.5 16.5M74 103.5l-.5 16.5M86 105l-1 15.5" stroke="#fff" stroke-width="2.4" opacity=".85"/>' +
    '</g>';
  function robot() {
    var svg = document.querySelector('#ai-fab-btn svg');
    if (!svg || svg.querySelector('.rb-ny')) return;
    var defs = svg.querySelector('defs'), head = svg.querySelector('.rb-head'), body = svg.querySelector('.rb-body');
    if (!defs || !head || !body) return;
    if (!svg.querySelector('#rb-fur')) { defs.appendChild(svgNode(FUR)); defs.appendChild(svgNode(FUR2)); defs.appendChild(svgNode(RED)); }
    head.appendChild(svgNode(HAT)); body.appendChild(svgNode(SCARF));
  }
  function unrobot() { document.querySelectorAll('#ai-fab-btn .rb-ny').forEach(function (g) { g.remove(); }); }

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
  var RM = window.matchMedia ? window.matchMedia('(prefers-reduced-motion: reduce)') : null;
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
  function check() { if (allowed()) start(); else stop(); }

  function apply() {
    if (on()) { garland(); tree(); robot(); }
    else { unrobot(); document.querySelectorAll('.ny-garland,.ny-tree').forEach(function (x) { x.remove(); }); }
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
