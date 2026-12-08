function (e, input) {
  // Робот «Мониторинг КН» → Inject Js Script на странице https://knp.kgd.gov.kz/profile (вкладка «Профиль», раздел «Регистрационные данные»).
  // Собирает разделы профиля для кабинета ESEP: ScriptOutput — JSON-строка {v, kind, items:[…]}; её целиком (или items) робот шлёт в robot-api
  // {action:'requisites', robot:'kn_monitoring', bin, items}. Формат и что берём — карточка docs/tasks/2026-12-05-rekvizity-iz-knp.md.
  //   {section, group, label, value}   — подпись и значение из разделов «Сведения о физическом лице» (ТОЛЬКО ИИН, Фамилия, Имя, Отчество)
  //                                      и «Сведения об индивидуальном предпринимателе» / «… о юридическом лице»;
  //   {table, head:[…], rows:[[…]]}    — таблицы «Сведения о ККМ», «Дополнительные сведения», «Банковские счета» (только у ТОО, только открытые),
  //                                      «НДС», «Свидетельство о государственной регистрации, ОКЭД», «Сведения о налоговой регистрации».
  // НЕ читает (решение Жанны 06.12.2026): документ, удостоверяющий личность; дату и место рождения; адреса физлица; РКА; ИИН руководителя
  // и учредителей; факс; строки истории (почтовый индекс фирмы берётся — он нужен в полном адресе) (дата прекращения / закрытия / снятия не позже сегодня; будущая — строка текущая). Кнопку «Обновить» не нажимает.
  // Без зависимостей; input не нужен (можно передать пустую строку).
  var N = function (s) { return String(s == null ? '' : s).replace(/[\s   ]+/g, ' ').trim(); };
  var L = function (s) { return N(s).toLowerCase().replace(/ё/g, 'е').replace(/[:*]+$/, '').trim(); };
  var FORBID = /рожд|документ|удостовер|паспорт|кем выдан|серия|(^|[^а-я])рка([^а-я]|$)|факс|(^|[^а-я])(иин|бин)([^а-я]|$)/;
  var HIST = /дата\s*(прекращ|закрыт|снят)/;
  // строка истории — только если дата прекращения / закрытия / снятия не позже сегодня (Алматы) или там не дата; будущая дата — строка текущая (08.12.2026)
  var TODAY = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);
  var histPast = function (v) { if (!v || /^[-–—]+$/.test(v)) return false; var d = v.match(/(\d{2})\.(\d{2})\.(\d{4})/); return !d || (d[3] + '-' + d[2] + '-' + d[1]) <= TODAY; };
  // разделы страницы: ключ → заголовок
  var SECTIONS = [
    ['doc', /документ,?\s*удостоверяющ/],
    ['phys', /^сведения о физическом лице$/],
    ['firm', /^сведения об?\s+(индивидуальном предпринимателе|юридическом лице|налогоплательщике)/],
    ['kkm', /^сведения о ккм/],
    ['extra', /^дополнительные сведения/],
    ['banks', /^банковские сч/],
    ['vat', /^ндс$/],
    ['oked', /^свидетельство о государственной регистрации/],
    ['taxreg', /^сведения о налоговой регистрации/],
    ['top', /^регистрационные данные$/]
  ];
  var TABLES = { kkm: 1, extra: 1, banks: 1, vat: 1, oked: 1, taxreg: 1 };
  // подписи, которые берём (остальное в разделах физлица и фирмы не читаем)
  var PHYS_OK = /^(иин|фамилия|имя|отчество)$/;
  var FIRM_OK = /^(полное наименование|наименование|бин|биин|иин|бин\s*\/\s*иин|иин\s*\/\s*бин|дата (государственной )?регистрации|место нахождения|почтовый индекс|населенный пункт|улица|номер дома|дом|корпус|номер квартиры|квартира|электронная почта|e-?mail|мобильный номер телефона|номер телефона|телефон|руководитель|первый руководитель)$/;
  var GROUP = /^адрес( регистрации| места нахождения)?$/;

  var own = function (el) { return L(el.textContent); };
  // элемент — самый глубокий с этим текстом (у детей другого текста)
  var deepest = function (el, t) { for (var i = 0; i < el.children.length; i++) if (own(el.children[i]) === t) return false; return true; };
  var secOf = function (t) { if (t.length > 120) return null; for (var i = 0; i < SECTIONS.length; i++) if (SECTIONS[i][1].test(t)) return SECTIONS[i][0]; return null; };
  var fieldVal = function (x) {
    if (!x) return '';
    var tag = x.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA') return x.type === 'password' || x.type === 'hidden' ? '' : N(x.value);
    if (tag === 'SELECT') return x.selectedIndex >= 0 ? N(x.options[x.selectedIndex].textContent) : '';
    var i = x.querySelector('input:not([type=hidden]):not([type=password]),textarea,select');
    if (i) return fieldVal(i);
    return N(x.textContent);
  };
  var isLabelText = function (t) { return PHYS_OK.test(t) || FIRM_OK.test(t); };
  // значение рядом с подписью: <label for>, dt→dd, th/td→следующая ячейка, следующий элемент, поле ввода у родителя
  var valueFor = function (el, t) {
    var v = '';
    if (el.tagName === 'LABEL' && el.htmlFor) { var f = document.getElementById(el.htmlFor); if (f) v = fieldVal(f); }
    if (!v && el.tagName === 'DT') { var d = el.nextElementSibling; while (d && d.tagName !== 'DD') d = d.nextElementSibling; if (d) v = fieldVal(d); }
    if (!v && el.nextElementSibling) v = fieldVal(el.nextElementSibling);
    var p = el.parentElement;
    for (var k = 0; !v && p && k < 3; k++, p = p.parentElement) {
      if ((el.tagName === 'TD' || el.tagName === 'TH') && k === 0) { var c = el.nextElementSibling; if (c) v = fieldVal(c); continue; }
      var i = p.querySelector('input:not([type=hidden]):not([type=password]),textarea,select');
      if (i) { v = fieldVal(i); break; }
      var rest = N(p.textContent), lab = N(el.textContent);
      if (rest.indexOf(lab) === 0 && rest.length > lab.length && rest.length < lab.length + 400) v = N(rest.slice(lab.length).replace(/^[:\s]+/, ''));
      if (v) break;
    }
    return isLabelText(L(v)) ? '' : v;
  };
  var cells = function (row, sel) { var out = []; var cs = row.querySelectorAll(sel); for (var i = 0; i < cs.length; i++) out.push(fieldVal(cs[i])); return out; };
  // таблица: <table> с <th> или сетка role=table/grid (mat-table)
  var readTable = function (t, key) {
    var head = [], rows = [], trs, i;
    if (t.tagName === 'TABLE') {
      var hr = t.querySelector('thead tr') || t.querySelector('tr');
      if (!hr || !hr.querySelector('th')) return null;
      head = cells(hr, 'th');
      trs = t.querySelectorAll('tbody tr, tr');
      var seen = [];
      for (i = 0; i < trs.length; i++) { if (trs[i] === hr || trs[i].querySelector('th') || seen.indexOf(trs[i]) >= 0) continue; seen.push(trs[i]); rows.push(cells(trs[i], 'td')); }
    } else {
      var h = t.querySelector('[role=row]'); if (!h) return null;
      head = cells(h, '[role=columnheader]'); if (!head.length) return null;
      trs = t.querySelectorAll('[role=row]');
      for (i = 0; i < trs.length; i++) { if (trs[i] === h || trs[i].querySelector('[role=columnheader]')) continue; rows.push(cells(trs[i], '[role=cell],[role=gridcell]')); }
    }
    var hl = head.map(L);
    var keep = hl.map(function (x) { return !FORBID.test(x) && !(HIST.test(x) && key !== 'extra'); });   // «Дополнительные сведения»: дату прекращения — серверу
    var hist = hl.map(function (x) { return HIST.test(x); });
    var closed = hl.map(function (x) { return key === 'banks' && /закрыт|статус|состоян/.test(x); });
    var out = [];
    for (i = 0; i < rows.length; i++) {
      var r = rows[i];
      if (!r.length || (r.length < Math.max(2, head.length / 2) && /нет данных|не найден|отсутству/i.test(r.join(' ')))) continue;   // «Нет данных»
      var skip = false;
      for (var j = 0; j < r.length; j++) {
        var cv = N(r[j]);
        if (hist[j] && histPast(cv)) skip = true;                                           // строка истории
        if (closed[j] && cv && cv !== '-' && (/закрыт/i.test(cv) || /закрыт/.test(hl[j]))) skip = true;   // закрытый счёт
      }
      if (skip) continue;
      out.push(r.filter(function (_, j) { return keep[j]; }));
    }
    return { head: head.filter(function (_, j) { return keep[j]; }), rows: out };
  };

  var items = [], kind = '', sec = null, secTitle = '', group = '', took = {};
  var all = document.body ? document.body.querySelectorAll('*') : [];
  for (var n = 0; n < all.length; n++) {
    var el = all[n];
    if (/^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|SVG)$/i.test(el.tagName)) continue;
    var tag = el.tagName;
    if (tag === 'TABLE' || el.getAttribute('role') === 'table' || el.getAttribute('role') === 'grid') {
      if (sec && TABLES[sec] && !(sec === 'banks' && kind !== 'UL')) {   // у ИП банковские счета не читаем совсем
        var tb = readTable(el, sec);
        if (tb) items.push({ table: secTitle, head: tb.head, rows: tb.rows });
      }
      continue;
    }
    var t = own(el);
    if (!t || t.length > 160) continue;
    var s = secOf(t);
    if (s && deepest(el, t)) {
      sec = s; secTitle = N(el.textContent); group = '';
      if (s === 'firm') kind = /юридическ/.test(t) ? 'UL' : 'IP';
      continue;
    }
    if (sec !== 'phys' && sec !== 'firm') continue;
    if (GROUP.test(t) && deepest(el, t)) { group = N(el.textContent); continue; }
    var lab = t, val = null;
    var ok = sec === 'phys' ? PHYS_OK.test(lab) : FIRM_OK.test(lab);
    if (!ok) {
      // «ИИН: 880101300123» в одном элементе
      var m = t.match(/^([^:]{2,60}):\s*(.+)$/);
      if (!m || el.children.length) continue;
      lab = L(m[1]); ok = sec === 'phys' ? PHYS_OK.test(lab) : FIRM_OK.test(lab);
      if (!ok) continue;
      val = N(N(el.textContent).replace(/^[^:]*:\s*/, ''));
    } else if (!deepest(el, t)) continue;
    // в разделе физлица адреса не берём — подписи «Улица», «Место нахождения» и т. п. там не в списке
    var key = sec + '|' + group + '|' + lab;
    if (took[key]) continue;
    if (val == null) val = valueFor(el, t);
    if (!val) continue;
    took[key] = 1;
    items.push({ section: secTitle, group: group, label: N(el.textContent).replace(/[:*]+$/, '').replace(/:.*$/, ''), value: val });
  }
  return JSON.stringify({ v: 1, kind: kind, items: items });
}
