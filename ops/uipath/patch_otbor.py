#!/usr/bin/env python3
# «Диагностика поступлений и реализаций»: не заходить в 1С фирм, где чего-то не хватает (Жанна 11.12.2026 14:31,
# карточка docs/tasks/2026-12-11-diagnostika-otbor.md). Главный отбор — в кабинете (SQL onec_robot_firms → private.diag_not_ready:
# ключ ЭЦП, адрес 1С, своя база, права «Робота»), это — второй рубеж в Main.xaml, шаг «Сортировка и фирмы из кабинета»:
#   1) «Кабинет: какие фирмы отмечены» (InvokeCode_950): кабинет ответил пустым списком — работы нет (раньше — «идём по всем фирмам»
#      из файла паролей, мимо отбора кабинета); кабинет не ответил или ошибка — тоже фирмы не проверяем (какие готовы, знает только кабинет);
#   2) новый шаг «Второй рубеж: адрес 1С и файл ключа ЭЦП» (InvokeCode_970): строка без адреса 1С (URL), без «Путь к эцп»
#      или без файла по этому пути (File.Exists) удаляется из таблицы; по каждой — Log Message (Warn) «Пропущено: <фирма> — <причина>».
# Опоры сверяются: не нашлась или нашлась не один раз — остановка без записи. Повторный запуск на правленом файле — отказ.
# BOM и переводы строк сохраняются.
# Запуск: python3 -I patch_otbor.py <Main.xaml> <куда записать>
import html, os, re, sys, xml.etree.ElementTree as ET
sys.dont_write_bytecode = True  # без __pycache__ в репозитории

MARK = 'InvokeCode_970'


def stop(msg):
    sys.exit('Остановлено, файл не записан: ' + msg)


def esc(code):
    # как в файле: & < > " экранируются, перевод строки — &#xA;, апостроф — &#x27;
    return (code.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;').replace('"', '&quot;')
                .replace("'", '&#x27;').replace('\r\n', '\n').replace('\n', '&#xA;'))


def once(s, old, new, what):
    n = s.count(old)
    if n != 1:
        stop('%s: опора найдена %d раз' % (what, n))
    return s.replace(old, new)


# --- 1) InvokeCode_950: пустой список или нет ответа — не «все фирмы», а никаких
FIX_950 = [
    ("' Списка нет (обычный запуск) или кабинет недоступен — идём по всем фирмам, как раньше.\n",
     "' 12.12.2026: кабинет отдаёт только готовые фирмы (ключ ЭЦП, адрес 1С, своя база, права «Робота»). Пустой список, нет ответа или ошибка —\n"
     "' фирмы не проверяем: идти по всем фирмам из файла паролей нельзя, это мимо отбора кабинета.\n", 'заголовок'),
    ('    If Not j.Value(Of Boolean?)("ok").GetValueOrDefault(False) Then\n'
     '        Console.WriteLine("Кабинет ESEP: список фирм не получен — идём по всем фирмам. Ответ: " & txt)\n'
     '    ElseIf arr Is Nothing OrElse arr.Count = 0 OrElse t Is Nothing Then\n'
     '        Console.WriteLine("Кабинет ESEP: отмеченных фирм нет — идём по всем фирмам")\n'
     '    Else\n',
     '    If Not j.Value(Of Boolean?)("ok").GetValueOrDefault(False) Then\n'
     '        Console.WriteLine("Кабинет ESEP: список фирм не получен — фирмы не проверяем. Ответ: " & txt)\n'
     '        If t IsNot Nothing Then t.Rows.Clear()\n'
     '    ElseIf t Is Nothing Then\n'
     '        Console.WriteLine("Кабинет ESEP: нет таблицы фирм")\n'
     '    ElseIf arr Is Nothing OrElse arr.Count = 0 Then\n'
     '        Console.WriteLine("Кабинет ESEP: готовых к проверке фирм нет (что не так — в кабинете у робота фирмы: «Не проверено») — работы нет")\n'
     '        t.Rows.Clear()\n'
     '    Else\n', 'ответ кабинета'),
    ('Catch ex As Exception\n'
     '    Console.WriteLine("Кабинет ESEP: список фирм не получен — идём по всем фирмам. " & ex.Message)\n'
     'End Try\n',
     'Catch ex As Exception\n'
     '    Console.WriteLine("Кабинет ESEP: список фирм не получен — фирмы не проверяем. " & ex.Message)\n'
     '    If t IsNot Nothing Then t.Rows.Clear()\n'
     'End Try\n', 'ошибка запроса'),
]

# --- 2) второй рубеж
CODE_970 = """' 12.12.2026, второй рубеж (главный отбор — в кабинете): без адреса 1С, без «Путь к эцп» или без файла ключа по этому пути
' фирму не открываем — строка уходит из таблицы, причина — в журнал (Log Message «Пропущено: …»).
Dim skip As New System.Collections.Generic.List(Of String)
If t IsNot Nothing Then
    For i As Integer = t.Rows.Count - 1 To 0 Step -1
        Dim row As System.Data.DataRow = t.Rows(i)
        If row.RowState = System.Data.DataRowState.Deleted Then Continue For
        Dim nm As String = If(t.Columns.Contains("Наименование компании"), row("Наименование компании").ToString().Trim(), "")
        If nm = "" Then nm = "строка " & (i + 1).ToString()
        Dim url As String = If(t.Columns.Contains("URL"), row("URL").ToString().Trim().Trim("#"c), "")
        Dim path As String = If(t.Columns.Contains("Путь к эцп"), row("Путь к эцп").ToString().Trim(), "")
        Dim why As String = ""
        If url = "" Then
            why = "нет адреса 1С"
        ElseIf path = "" Then
            why = "нет пути к ключу ЭЦП («Путь к эцп»)"
        ElseIf Not System.IO.File.Exists(path) Then
            why = "нет файла ключа ЭЦП по пути «Путь к эцп»"
        End If
        If why <> "" Then
            skip.Add(nm & " — " & why)
            t.Rows.RemoveAt(i)
        End If
    Next
    t.AcceptChanges()
End If
outSkip = skip
"""

STEP_970 = (
    '\n                <ui:InvokeCode Code="' + esc(CODE_970) + '" DisplayName="Второй рубеж: адрес 1С и файл ключа ЭЦП" sap2010:WorkflowViewState.IdRef="InvokeCode_970">\n'
    '                  <ui:InvokeCode.Arguments>\n'
    '                    <InArgument x:TypeArguments="sd:DataTable" x:Key="t">[ТаблицаИзАксесФильтр]</InArgument>\n'
    '                    <OutArgument x:TypeArguments="scg:List(x:String)" x:Key="outSkip">[ПропущеноФирм]</OutArgument>\n'
    '                  </ui:InvokeCode.Arguments>\n'
    '                </ui:InvokeCode>\n'
    '                <ForEach x:TypeArguments="x:String" DisplayName="Пропущенные фирмы — в журнал" Values="[ПропущеноФирм]" sap2010:WorkflowViewState.IdRef="ForEach`1_970">\n'
    '                  <ActivityAction x:TypeArguments="x:String">\n'
    '                    <ActivityAction.Argument>\n'
    '                      <DelegateInArgument x:TypeArguments="x:String" Name="пропуск" />\n'
    '                    </ActivityAction.Argument>\n'
    '                    <ui:LogMessage DisplayName="Log Message" sap2010:WorkflowViewState.IdRef="LogMessage_970" Level="Warn" Message="[&quot;Пропущено: &quot; &amp; пропуск]" />\n'
    '                  </ActivityAction>\n'
    '                </ForEach>')

VAR_OLD = '<Sequence DisplayName="Сортировка и фирмы из кабинета" sap2010:WorkflowViewState.IdRef="Sequence_950">\n                <Sequence.Variables>\n                  <Variable x:TypeArguments="ss:SecureString" Name="КлючКабинета" />\n'
VAR_NEW = VAR_OLD + '                  <Variable x:TypeArguments="scg:List(x:String)" Name="ПропущеноФирм" />\n'


def main(src, dst):
    raw = open(src, 'rb').read()
    bom = raw.startswith(b'\xef\xbb\xbf')
    s = raw.decode('utf-8-sig')
    crlf = '\r\n' in s
    s = s.replace('\r\n', '\n')
    if MARK in s or 'ПропущеноФирм' in s:
        stop('файл уже правлен (есть %s)' % MARK)
    # InvokeCode_950: код из атрибута — правка — обратно
    i = s.find('IdRef="InvokeCode_950"')
    if i < 0 or s.count('IdRef="InvokeCode_950"') != 1:
        stop('нет шага InvokeCode_950 («Кабинет: какие фирмы отмечены»)')
    j = s.rfind('<ui:InvokeCode ', 0, i)
    m = re.compile(r'Code="([^"]*)"').search(s, j, i)
    if not m:
        stop('у InvokeCode_950 нет Code')
    code = html.unescape(m.group(1))
    for old, new, what in FIX_950:
        code = once(code, old, new, 'InvokeCode_950, ' + what)
    s = s[:m.start(1)] + esc(code) + s[m.end(1):]
    # новый шаг — сразу после InvokeCode_950, внутри «Сортировка и фирмы из кабинета»
    i = s.index('IdRef="InvokeCode_950"')
    k = s.index('</ui:InvokeCode>', i) + len('</ui:InvokeCode>')
    if not s[k:].lstrip().startswith('</Sequence>'):
        stop('после InvokeCode_950 ждали конец шага «Сортировка и фирмы из кабинета»')
    s = s[:k] + STEP_970 + s[k:]
    s = once(s, VAR_OLD, VAR_NEW, 'переменные шага «Сортировка и фирмы из кабинета»')
    ET.fromstring(s.encode('utf-8'))  # разметка цела
    # проверка: код шага 950 читается обратно и содержит правку
    chk = html.unescape(re.search(r'Code="([^"]*)"[^>]*IdRef="InvokeCode_950"', s).group(1))
    if 'фирмы не проверяем' not in chk or 'идём по всем фирмам' in chk:
        stop('правка InvokeCode_950 не читается обратно')
    if crlf:
        s = s.replace('\n', '\r\n')
    os.makedirs(os.path.dirname(os.path.abspath(dst)), exist_ok=True)
    open(dst, 'wb').write((b'\xef\xbb\xbf' if bom else b'') + s.encode('utf-8'))
    print('Готово: %s — пустой ответ кабинета = работы нет; второй рубеж InvokeCode_970 + журнал «Пропущено: …»' % dst)


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_otbor.py <Main.xaml> <куда записать>')
    main(sys.argv[1], sys.argv[2])
