#!/usr/bin/env python3
# Пароль «Робота» 1С — из хранилища, а не зашитый в робот (поломка 11.12.2026; решение Жанны 11.12.2026 08:08).
# С 10.12.2026 у каждой базы 1С свой пароль пользователя «Робот» (копия — Vaultwarden, коллекция «1С Робот»). Роботы UiPath входили
# в 1С зашитой константой Pmypassword (старый общий пароль) — в окно 1cv8c.exe (/P) и в OData (Basic). Правка Main.xaml:
#   1) значение константы Pmypassword удаляется (переменная остаётся пустой — на неё ещё могут ссылаться отключённые куски);
#   2) в корень процесса — переменные Пароли1С (Dictionary(Of String, String)), ТаблицаПаролей1С (DataTable), ОшибкаХранилища1С;
#   3) перед каждым действием, которое входит в 1С, — шаг «Пароль «Робота» 1С»:
#        - пароли ещё не прочитаны (Пароли1С Is Nothing) — Invoke Workflow File «Пароль 1С.xaml» (vault-1c.ps1) → словарь
#          «база → пароль» (один раз за запуск); хранилище недоступно — пустой словарь и предупреждение (Warn) в журнал;
#        - нет пароля этой базы — Throw «нет пароля «Робота» для базы <база> в хранилище» (если хранилище не прочиталось —
#          «не удалось прочитать хранилище паролей «Робота»: <ошибка>»): вход в 1С не делается, ошибку ловит
#          обработка ошибок робота. Запасного общего пароля нет (решение Жанны 11.12.2026): у непереведённых баз — свои записи;
#   4) каждое использование Pmypassword в выражениях (аргументы 1cv8c.exe, Password у HTTP Request, аргументы Invoke Code) →
#      «пароль этой базы из словаря».
# Не меняются: имя переменной, x:Key аргументов, текст Invoke Code (там Pmypassword — свой аргумент Invoke Code),
# Get Credential (Orchestrator записывает в переменную — это не выражение). Любое другое место — остановка без записи.
# Пароли в журнал не пишутся: в Throw и в журнал — только адрес базы.
# Запуск: python3 -I patch_parol_1c.py <исходный Main.xaml> <папка для результата>
# В папку результата: Main.xaml (правленый) и копия «Пароль 1С.xaml» (рядом со скриптом). Исходник не меняется.
# Правка текстовая (BOM, переводы строк и экранирование файла сохраняются). Значение старого пароля скрипт не печатает.
import os, re, shutil, sys, xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
WF = 'Пароль 1С.xaml'
VAR = 'Pmypassword'
DICT = 'Пароли1С'
TABLE = 'ТаблицаПаролей1С'
ERR = 'ОшибкаХранилища1С'


def stop(msg):
    sys.exit('Остановлено, файл не записан: ' + msg)


def tags(text):
    """Все теги файла по порядку: (вид, имя, начало, конец). Вид: open / close / empty. Кавычки в атрибутах учитываются."""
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


def main(src, dst):
    raw = open(src, 'rb').read()
    bom = raw.startswith(b'\xef\xbb\xbf')
    s = raw.decode('utf-8-sig')
    crlf = '\r\n' in s
    if crlf:
        s = s.replace('\r\n', '\n')
    if WF in s or ('Name="%s"' % DICT) in s:
        sys.exit('Main.xaml уже читает «%s» — правка не нужна' % WF)
    if not re.search(r'\b%s\b' % VAR, s):
        sys.exit('В Main.xaml нет %s — правка не нужна' % VAR)
    report = []

    # 1) значение константы — убрать (запоминаем только для проверки, что его не осталось; не печатаем)
    secrets = []
    pat1 = re.compile(r'(<Variable x:TypeArguments="[^"]+") Default="([^"]*)"( Name="%s" />)' % VAR)
    pat2 = re.compile(r'(<Variable x:TypeArguments="[^"]+" Name="%s")>\s*<Variable\.Default>\s*<Literal x:TypeArguments="x:String">([^<]*)</Literal>\s*</Variable\.Default>\s*</Variable>' % VAR)
    for p in (pat1, pat2):
        for m in p.finditer(s):
            secrets.append(m.group(2))
    s, n1 = pat1.subn(r'\1\3', s)
    s, n2 = pat2.subn(r'\1 />', s)
    decl = re.findall(r'<Variable [^>]*Name="%s"[^>]*>' % VAR, s)
    if len(decl) != 1:
        stop('переменная %s объявлена %d раз' % (VAR, len(decl)))
    if 'Default=' in decl[0]:
        stop('у %s осталось значение по умолчанию' % VAR)
    var_type = re.search(r'x:TypeArguments="([^"]+)"', decl[0]).group(1)
    report.append('значение константы %s удалено: %d (тип переменной %s)' % (VAR, n1 + n2, var_type))

    # адрес базы: переменная после /WS в аргументах 1cv8c.exe
    addrs = set(re.findall(r'ENTERPRISE /WS &quot;&quot;&quot; &amp; ([^\s&]+) &amp;', s))
    if len(addrs) != 1:
        stop('переменная адреса базы после /WS: %s' % (sorted(addrs) or 'не найдена'))
    addr = addrs.pop()
    if not re.search(r'<Variable x:TypeArguments="x:String"[^>]* Name="%s"' % re.escape(addr), s):
        stop('переменная адреса %s не объявлена' % addr)
    report.append('адрес базы: %s' % addr)

    key = ('If(%s, "").Trim().Trim("#"c).ToLowerInvariant().Replace("https://", "").Replace("http://", "").TrimEnd("/"c)' % addr)
    has = '%s IsNot Nothing AndAlso %s.ContainsKey(%s)' % (DICT, DICT, key)
    pwd = 'If(%s, %s(%s), "")' % (has, DICT, key)

    el = elements(s)
    root = [k for k, e in enumerate(el) if e[3] == 0 and e[0] in ('Flowchart', 'Sequence')]
    if el[0][0] != 'Activity' or len(root) != 1:
        stop('корень процесса не Flowchart/Sequence')
    r = el[root[0]]
    edits = []  # (начало, конец, текст)

    # 2) переменные в корень
    newvars = ('<Variable x:TypeArguments="scg:Dictionary(x:String, x:String)" Name="%s" />\n{i}'
               '<Variable x:TypeArguments="sd:DataTable" Name="%s" />\n{i}'
               '<Variable x:TypeArguments="x:String" Name="%s" />' % (DICT, TABLE, ERR))
    head = s[:s.index('>', s.index('<Activity')) + 1]
    for pfx, ns in (('scg', 'clr-namespace:System.Collections.Generic;'), ('sd', 'clr-namespace:System.Data;'),
                    ('s', 'clr-namespace:System;'), ('ui', 'http://schemas.uipath.com/workflow/activities')):
        if not re.search(r'xmlns:%s="%s' % (pfx, re.escape(ns)), head):
            stop('нет пространства имён %s (%s)' % (pfx, ns))
    rv = [k for k, e in enumerate(el) if e[3] == root[0] and e[0] == r[0] + '.Variables']
    if rv:
        v = el[rv[0]]
        kids = [e for e in el if e[3] == rv[0]]
        if not kids:
            stop('пустой список переменных корня')
        a = kids[0][1]
        ind = s[s.rfind('\n', 0, a) + 1:a]
        edits.append((a, a, newvars.replace('{i}', ind) + '\n' + ind))
    else:
        a = r[4]
        ind = s[s.rfind('\n', 0, r[1]) + 1:r[1]] + '  '
        edits.append((a, a, '\n%s<%s.Variables>\n%s  %s\n%s</%s.Variables>' % (
            ind, r[0], ind, newvars.replace('{i}', ind + '  '), ind, r[0])))

    # 3–4) использования Pmypassword
    def owner(pos):
        """Самый глубокий элемент, в чей открывающий тег (True) или содержимое (False) попадает позиция."""
        best = None
        for k, e in enumerate(el):
            if e[1] <= pos < e[2]:
                if best is None or e[1] >= el[best][1]:
                    best = k
        return best, pos < el[best][4]

    counts = {}
    anchors = {}
    for m in re.finditer(r'(?<![\w])%s(?![\w])' % VAR, s):
        k, intag = owner(m.start())
        e = el[k]
        if intag:
            tagtext = s[e[1]:e[4]]
            attr = None
            for am in re.finditer(r'([\w:.]+)="([^"]*)"', tagtext):
                if am.start(2) <= m.start() - e[1] < am.end(2):
                    attr = am.group(1)
            where = '%s %s' % (e[0], attr)
            if (e[0], attr) == ('Variable', 'Name') or attr == 'x:Key' or (e[0], attr) in (
                    ('ui:InvokeCode', 'Code'), ('ui:GetRobotCredential', 'Password')):
                counts['оставлено: ' + where] = counts.get('оставлено: ' + where, 0) + 1
                continue
            if (e[0], attr) not in (('ui:StartProcess', 'Arguments'), ('ui:HttpClient', 'Password'), ('VisualBasicValue', 'ExpressionText')):
                stop('неизвестное место: ' + where)
        else:
            where = e[0] + ' (значение)'
            if e[0] not in ('InArgument',):
                stop('неизвестное место: ' + where)
        # действие, перед которым ставим шаг: ближайший предок, лежащий прямо в Sequence
        a = k
        while a is not None and el[el[a][3]][0] != 'Sequence':
            if el[a][0] in ('Flowchart', 'FlowStep', 'FlowDecision', 'Activity'):
                stop('%s вне последовательности (Sequence) — некуда поставить проверку пароля' % where)
            a = el[a][3]
        anchors[a] = el[a][0] + ' «' + (re.search(r'DisplayName="([^"]*)"', s[el[a][1]:el[a][4]]) or [None, '?'])[1] + '»'
        edits.append((m.start(), m.end(), xesc(pwd)))
        counts['заменено: ' + where] = counts.get('заменено: ' + where, 0) + 1

    n = 0
    for a in sorted(anchors):
        n += 1
        st = el[a][1]
        ind = s[s.rfind('\n', 0, st) + 1:st]
        edits.append((st, st, guard(n, ind, key) + '\n' + ind))
        report.append('проверка пароля перед: ' + anchors[a])
    for c in sorted(counts):
        report.append('%s — %d' % (c, counts[c]))

    edits.sort(key=lambda x: (x[0], x[1]), reverse=True)
    for a, b, t in edits:
        s = s[:a] + t + s[b:]

    for sec in secrets:
        if sec and sec in s:
            stop('значение старого пароля осталось в файле')
    ET.fromstring(s.encode("utf-8"))  # разметка цела (пространства имён проверяются)
    left = len(re.findall(r'(?<![\w])%s(?![\w])' % VAR, s))
    report.append('%s в файле осталось (имя, x:Key, текст Invoke Code, Get Credential): %d' % (VAR, left))

    os.makedirs(dst, exist_ok=True)
    out = s.replace('\n', '\r\n') if crlf else s
    open(os.path.join(dst, 'Main.xaml'), 'wb').write((b'\xef\xbb\xbf' if bom else b'') + out.encode('utf-8'))
    shutil.copyfile(os.path.join(HERE, WF), os.path.join(dst, WF))
    print('\n'.join(report))


def guard(n, i, key):
    """Шаг «Пароль «Робота» 1С» перед входом в 1С (отступ i — как у действия)."""
    q = lambda v: xesc(v)
    dict_type = 'scg:Dictionary(x:String, x:String)'
    todict = ('%s.Rows.Cast(Of System.Data.DataRow)().ToDictionary(Function(стр1С) стр1С("База").ToString, '
              'Function(стр1С) стр1С("Пароль").ToString, StringComparer.OrdinalIgnoreCase)' % TABLE)
    empty = 'New System.Collections.Generic.Dictionary(Of String, String)(StringComparer.OrdinalIgnoreCase)'
    cnt = '"Пароль 1С: баз в хранилище " + %s.Count.ToString' % DICT
    warn = '"Пароль 1С: хранилище не прочитано — " + ошибкаПароля1С.Message'
    nopwd = 'Not %s.ContainsKey(%s)' % (DICT, key)
    thr = ('New Exception(If(String.IsNullOrEmpty(%s), "нет пароля «Робота» для базы " & %s & " в хранилище (коллекция «1С Робот»)", '
           '"не удалось прочитать хранилище паролей «Робота»: " & %s))' % (ERR, key, ERR))
    sfx = 'Parol1C_%d' % n
    L = [
        '<Sequence DisplayName="Пароль «Робота» 1С" sap2010:WorkflowViewState.IdRef="Sequence_%s">' % sfx,
        '  <If Condition="[%s Is Nothing]" DisplayName="Пароли 1С ещё не прочитаны?" sap2010:WorkflowViewState.IdRef="If_%sa">' % (DICT, sfx),
        '    <If.Then>',
        '      <TryCatch DisplayName="Пароли 1С из хранилища (один раз за запуск)" sap2010:WorkflowViewState.IdRef="TryCatch_%s">' % sfx,
        '        <TryCatch.Try>',
        '          <Sequence DisplayName="Прочитать пароли 1С" sap2010:WorkflowViewState.IdRef="Sequence_%sb">' % sfx,
        '            <ui:InvokeWorkflowFile ArgumentsVariable="{x:Null}" DisplayName="Пароль 1С - Invoke Workflow File (Пароль 1С.xaml)" '
        'sap2010:WorkflowViewState.IdRef="InvokeWorkflowFile_%s" UnSafe="False" WorkflowFileName="%s">' % (sfx, WF),
        '              <ui:InvokeWorkflowFile.Arguments>',
        '                <OutArgument x:TypeArguments="sd:DataTable" x:Key="out_ТаблицаПаролей1С">[%s]</OutArgument>' % TABLE,
        '              </ui:InvokeWorkflowFile.Arguments>',
        '            </ui:InvokeWorkflowFile>',
        '            <Assign DisplayName="%s" sap2010:WorkflowViewState.IdRef="Assign_%s">' % (DICT, sfx),
        '              <Assign.To>',
        '                <OutArgument x:TypeArguments="%s">[%s]</OutArgument>' % (dict_type, DICT),
        '              </Assign.To>',
        '              <Assign.Value>',
        '                <InArgument x:TypeArguments="%s">[%s]</InArgument>' % (dict_type, q(todict)),
        '              </Assign.Value>',
        '            </Assign>',
        '            <ui:LogMessage DisplayName="Сколько баз" Level="Info" Message="[%s]" sap2010:WorkflowViewState.IdRef="LogMessage_%s" />' % (q(cnt), sfx),
        '          </Sequence>',
        '        </TryCatch.Try>',
        '        <TryCatch.Catches>',
        '          <Catch x:TypeArguments="s:Exception" sap2010:WorkflowViewState.IdRef="Catch`1_%s">' % sfx,
        '            <ActivityAction x:TypeArguments="s:Exception">',
        '              <ActivityAction.Argument>',
        '                <DelegateInArgument x:TypeArguments="s:Exception" Name="ошибкаПароля1С" />',
        '              </ActivityAction.Argument>',
        '              <Sequence DisplayName="Хранилище недоступно" sap2010:WorkflowViewState.IdRef="Sequence_%sc">' % sfx,
        '                <Assign DisplayName="%s пустой" sap2010:WorkflowViewState.IdRef="Assign_%sb">' % (DICT, sfx),
        '                  <Assign.To>',
        '                    <OutArgument x:TypeArguments="%s">[%s]</OutArgument>' % (dict_type, DICT),
        '                  </Assign.To>',
        '                  <Assign.Value>',
        '                    <InArgument x:TypeArguments="%s">[%s]</InArgument>' % (dict_type, q(empty)),
        '                  </Assign.Value>',
        '                </Assign>',
        '                <Assign DisplayName="%s" sap2010:WorkflowViewState.IdRef="Assign_%sc">' % (ERR, sfx),
        '                  <Assign.To>',
        '                    <OutArgument x:TypeArguments="x:String">[%s]</OutArgument>' % ERR,
        '                  </Assign.To>',
        '                  <Assign.Value>',
        '                    <InArgument x:TypeArguments="x:String">[%s]</InArgument>' % q('If(ошибкаПароля1С.Message, "ошибка без текста")'),
        '                  </Assign.Value>',
        '                </Assign>',
        '                <ui:LogMessage DisplayName="Хранилище недоступно" Level="Warn" Message="[%s]" sap2010:WorkflowViewState.IdRef="LogMessage_%sb" />' % (q(warn), sfx),
        '              </Sequence>',
        '            </ActivityAction>',
        '          </Catch>',
        '        </TryCatch.Catches>',
        '      </TryCatch>',
        '    </If.Then>',
        '  </If>',
        '  <If Condition="[%s]" DisplayName="Нет пароля «Робота» для этой базы?" sap2010:WorkflowViewState.IdRef="If_%sb">' % (q(nopwd), sfx),
        '    <If.Then>',
        '      <Throw DisplayName="Нет пароля «Робота»" Exception="[%s]" sap2010:WorkflowViewState.IdRef="Throw_%s" />' % (q(thr), sfx),
        '    </If.Then>',
        '  </If>',
        '</Sequence>',
    ]
    return ('\n' + i).join(L)


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_parol_1c.py <исходный Main.xaml> <папка для результата>')
    main(sys.argv[1], sys.argv[2])
