#!/usr/bin/env python3
# «Диагностика поступлений и реализаций»: даты запрета изменения — через OData, а не кликами в 1С (задача Жанны 11.12.2026,
# карточка docs/tasks/2026-12-11-daty-zapreta-odata.md).
# Было: «ЭАВР полученные.xaml» в начале снимал галочку «Даты запрета изменения» (Администрирование → Настройки пользователей и прав),
# «ЭАВР выданные.xaml» в конце ставил «Даты запрета изменения» и «Применять дату запрета для полных прав». При ошибке робота
# галочка оставалась снятой; без ошибки робот включал то, что у клиента было выключено.
# Стало:
#   Main.xaml — два шага Invoke Code с одним текстом (daty_zapreta.vb рядом со скриптом):
#     «Даты запрета: запомнить и выключить (OData)» — в Try работы с фирмой, сразу перед «Запуск 1С» (после шага «Пароль «Робота» 1С»):
#        исходные значения констант — в файл C:\ESEP\daty-zapreta\<база>.txt, «Даты запрета изменения» — выключить (если были включены);
#        констант нет в OData / 401 / 403 — ошибка фирмы, 1С не открывается, ЭАВР не трогается;
#     «Даты запрета: вернуть как было (OData)» — первым шагом в Finally того же Try/Catch (Finally идёт после закрытия 1С в Try и после
#        «Закрыть 1С после ошибки» в Catch): возвращает ИСХОДНЫЕ значения из файла, ошибку не выбрасывает (журнал + администратору в кабинет).
#   ЭАВР полученные / ЭАВР выданные — удалены клики «Администрирование», «Настройки пользователей и прав», «Даты запрета изменения» и
#   Check/Uncheck флажков «Даты запрета изменения», «Применять дату запрета для полных прав». Остальное (в т. ч. Esc в конце «ЭАВР выданные») — как было.
# 11.12.2026 10:01 (решение Жанны, карточка docs/tasks/2026-12-11-daty-zapreta-sait.md): переключает САЙТ — текст шагов (daty_zapreta.vb) просит
#   robot-api daty_off / daty_restore; аргументы шагов — только inMode, inUrl, inName (пароль 1С и файл C:\ESEP\daty-zapreta больше не нужны).
#   Уже правленый Main.xaml (шаги с прежним текстом) — обновить шаги: ops/uipath/patch_daty_sait.py.
# Запуск: python3 -I patch_daty_zapreta.py <папка робота> <папка для результата>
# В папке робота: Main.xaml (уже с «Пароль 1С.xaml» — patch_parol_1c.py), «ЭАВР полученные.xaml», «ЭАВР выданные.xaml». Исходники не меняются.
# Правка текстовая (BOM, переводы строк и экранирование файлов сохраняются). Неожиданная разметка — остановка без записи.
import os, re, sys, xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
VB = os.path.join(HERE, 'daty_zapreta.vb')
MARK = 'Даты запрета: запомнить и выключить (OData)'
MARK2 = 'Даты запрета: вернуть как было (OData)'
EAVR = ('ЭАВР полученные.xaml', 'ЭАВР выданные.xaml')
# что удалить в ЭАВР-файлах: (тег, кусок селектора)
DROP = (('ui:Click', "name='Администрирование' role='элемент вкладки'"),
        ('ui:Click', "name='Настройки пользователей и прав' role='элемент меню'"),
        ('ui:Click', "name='Даты запрета изменения' role='текстовый'"),
        ('ui:Check', "name='Даты запрета изменения' role='флажок'"),
        ('ui:Check', "name='Применять дату запрета для полных прав' role='флажок'"))


def stop(msg):
    sys.exit('Остановлено, файлы не записаны: ' + msg)


def tags(text):
    """Все теги по порядку: (вид, имя, начало, конец). Вид: open / close / empty. Кавычки в атрибутах учитываются."""
    out, i, n = [], 0, len(text)
    while True:
        i = text.find('<', i)
        if i < 0:
            return out
        if text.startswith('<!--', i):
            i = text.index('-->', i) + 3
            continue
        if text.startswith('<?', i):
            i = text.index('?>', i) + 2
            continue
        j, q = i + 1, None
        while j < n:
            c = text[j]
            if q:
                if c == q:
                    q = None
            elif c in '"\'':
                q = c
            elif c == '>':
                break
            j += 1
        body = text[i + 1:j]
        if body.startswith('/'):
            out.append(('close', body[1:].strip(), i, j + 1))
        else:
            name = re.match(r'[^\s/>]+', body).group(0)
            out.append(('empty' if body.endswith('/') else 'open', name, i, j + 1))
        i = j + 1


def elements(text):
    """Элементы: [имя, начало, конец, индекс родителя, конец открывающего тега]."""
    res, stack = [], []
    for kind, name, a, b in tags(text):
        if kind == 'open':
            res.append([name, a, None, stack[-1] if stack else None, b])
            stack.append(len(res) - 1)
        elif kind == 'empty':
            res.append([name, a, b, stack[-1] if stack else None, b])
        else:
            k = stack.pop()
            if res[k][0] != name:
                stop('разметка не сходится: <%s> закрыт </%s>' % (res[k][0], name))
            res[k][2] = b
    if stack:
        stop('разметка не закрыта')
    return res


def xesc(v):
    return v.replace('&', '&amp;').replace('"', '&quot;').replace('<', '&lt;').replace('>', '&gt;')


def read(path):
    raw = open(path, 'rb').read()
    bom = raw.startswith(b'\xef\xbb\xbf')
    s = raw.decode('utf-8-sig')
    crlf = '\r\n' in s
    return (s.replace('\r\n', '\n') if crlf else s), bom, crlf


OUT = []  # (файл, текст, BOM, CRLF) — пишутся все вместе в конце, если ни одна правка не остановилась


def write(path, s, bom, crlf):
    out = s.replace('\n', '\r\n') if crlf else s
    open(path, 'wb').write((b'\xef\xbb\xbf' if bom else b'') + out.encode('utf-8'))


def attr(text, e, name):
    m = re.search(r'\s%s="([^"]*)"' % re.escape(name), text[e[1]:e[4]])
    return m.group(1) if m else None


def invoke(code, mode, title, idref, cont, ind, pwd):
    a = [
        '<ui:InvokeCode Code="%s" ContinueOnError="%s" DisplayName="%s" sap2010:WorkflowViewState.IdRef="%s">' % (
            xesc(code).replace('\n', '&#xA;'), cont, title, idref),
        '  <ui:InvokeCode.Arguments>',
        '    <InArgument x:TypeArguments="x:String" x:Key="inMode">[&quot;%s&quot;]</InArgument>' % mode,
        '    <InArgument x:TypeArguments="x:String" x:Key="inUrl">[АдресБазы]</InArgument>',
        '    <InArgument x:TypeArguments="x:String" x:Key="inName">[НаименованиеКомпании]</InArgument>',
        '  </ui:InvokeCode.Arguments>',
        '</ui:InvokeCode>',
    ]
    return ('\n' + ind).join(a)


def patch_main(src, dst, code):
    s, bom, crlf = read(src)
    if MARK in s:
        stop('Main.xaml уже с шагом «%s»' % MARK)
    for v in ('Пароли1С', 'АдресБазы', 'UserName1c', 'НаименованиеКомпании'):
        if not re.search(r'<Variable x:TypeArguments="[^"]+"[^>]* Name="%s"' % v, s):
            stop('в Main.xaml нет переменной %s (сначала patch_parol_1c.py)' % v)
    key = 'If(АдресБазы, "").Trim().Trim("#"c).ToLowerInvariant().Replace("https://", "").Replace("http://", "").TrimEnd("/"c)'
    pwd = 'If(Пароли1С IsNot Nothing AndAlso Пароли1С.ContainsKey(%s), Пароли1С(%s), "")' % (key, key)
    if xesc(pwd) not in s:
        stop('выражение пароля базы не совпало с «Запуск 1С» (patch_parol_1c.py)')
    el = elements(s)
    start = [e for e in el if e[0] == 'ui:StartProcess' and attr(s, e, 'DisplayName') == 'Запуск 1С']
    if len(start) != 1:
        stop('шаг «Запуск 1С»: %d' % len(start))
    st = start[0]
    seq = el[st[3]]
    if seq[0] != 'Sequence' or attr(s, seq, 'DisplayName') != 'Try':
        stop('«Запуск 1С» не в последовательности Try работы с фирмой')
    tc = el[el[seq[3]][3]]
    if el[seq[3]][0] != 'TryCatch.Try' or tc[0] != 'TryCatch':
        stop('«Запуск 1С» не внутри Try/Catch')
    tci = el.index(tc)
    fin = [k for k, e in enumerate(el) if e[3] == tci and e[0] == 'TryCatch.Finally']
    if len(fin) != 1:
        stop('у Try/Catch фирмы нет Finally')
    fseq = [k for k, e in enumerate(el) if e[3] == fin[0]]
    if len(fseq) != 1 or el[fseq[0]][0] != 'Sequence':
        stop('Finally — не одна последовательность')
    kids = [e for e in el if e[3] == fseq[0] and not e[0].startswith('sap:')]
    if not kids:
        stop('пустой Finally')
    edits = []
    ind = s[s.rfind('\n', 0, st[1]) + 1:st[1]]
    edits.append((st[1], invoke(code, 'off', MARK, 'InvokeCode_DZ_1', 'False', ind, pwd) + '\n' + ind))
    first = kids[0]
    first_name = attr(s, first, 'DisplayName') or first[0]
    ind2 = s[s.rfind('\n', 0, first[1]) + 1:first[1]]
    edits.append((first[1], invoke(code, 'restore', MARK2, 'InvokeCode_DZ_2', 'True', ind2, pwd) + '\n' + ind2))
    for a, t in sorted(edits, reverse=True):
        s = s[:a] + t + s[a:]
    OUT.append(('Main.xaml', s, bom, crlf))
    return ['Main.xaml: «%s» перед «Запуск 1С»; «%s» первым шагом Finally (перед «%s»)' % (MARK, MARK2, first_name)]


def patch_eavr(src, dst, name):
    s, bom, crlf = read(src)
    el = elements(s)
    cut = []
    for k, e in enumerate(el):
        for tag, sel in DROP:
            if e[0] == tag and sel in s[e[1]:e[2]].replace('&lt;', '<').replace('&gt;', '>'):
                if el[e[3]][0] != 'Sequence':
                    stop('%s: «%s» не в последовательности' % (name, attr(s, e, 'DisplayName')))
                cut.append(e)
    if len(cut) != 4:
        stop('%s: шагов дат запрета %d, ожидалось 4: %s' % (name, len(cut), [attr(s, e, 'DisplayName') for e in cut]))
    rep = []
    for e in sorted(cut, key=lambda x: x[1], reverse=True):
        a = s.rfind('\n', 0, e[1])
        if s[a + 1:e[1]].strip():
            stop('%s: перед шагом не только отступ' % name)
        rep.append('%s (%s)' % (attr(s, e, 'DisplayName'), attr(s, e, 'Action') or 'Click'))
        s = s[:a] + s[e[2]:]
    for w in ('Даты запрета', 'Применять дату запрета', "name='Администрирование'"):
        if w in s:
            stop('%s: после правки осталось «%s»' % (name, w))
    OUT.append((name, s, bom, crlf))
    return ['%s: удалено — %s' % (name, ', '.join(reversed(rep)))]


def main(src, dst):
    code = open(VB, encoding='utf-8').read().rstrip('\n')
    if '\r' in code:
        stop('daty_zapreta.vb с переводами строк CRLF')
    rep = patch_main(os.path.join(src, 'Main.xaml'), dst, code)
    for n in EAVR:
        rep += patch_eavr(os.path.join(src, n), dst, n)
    for n, s, bom, crlf in OUT:
        ET.fromstring(s.encode('utf-8'))  # разметка цела
    os.makedirs(dst, exist_ok=True)
    for n, s, bom, crlf in OUT:
        write(os.path.join(dst, n), s, bom, crlf)
    print('\n'.join(rep))


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_daty_zapreta.py <папка робота> <папка для результата>')
    main(sys.argv[1], sys.argv[2])
