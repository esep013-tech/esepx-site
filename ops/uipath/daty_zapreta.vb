' Даты запрета изменения — переключает САЙТ ESEP, робот только просит (решение Жанны 11.12.2026 10:01, docs/tasks/2026-12-11-daty-zapreta-sait.md).
' Один текст на два шага Main.xaml «Диагностики поступлений и реализаций» (вставляет ops/uipath/patch_daty_zapreta.py):
'   inMode = "off"     — до входа в 1С: robot-api daty_off — если включены обе константы ИспользоватьДатыЗапретаИзменения и
'                        ПрименятьДатуЗапретаДляПолныхПрав, сайт запоминает исходные (у себя, по базе) и выключает только «Применять дату запрета
'                        для полных прав» («Робот» — полные права); иначе ничего не трогает.
'                        Ответ с ошибкой (констант нет в OData, 1С не ответила) или сайт недоступен — исключение: фирма с ошибкой, 1С не открывается.
'   inMode = "restore" — в Finally работы с фирмой: robot-api daty_restore — сайт возвращает ИСХОДНЫЕ значения и проверяет чтением.
'                        Ошибку не выбрасывает (Finally): пишет в журнал. Ошибку возврата сайт сам показывает администратору ESEP
'                        («Управление» → «Ошибки») и повторяет. Ошибку фирмы (robot-api error) и остановку робота сайт ловит сам и возвращает сразу.
' Пароль 1С роботу для этого не нужен: в 1С ходит сайт паролем «Робота» базы. Файла на компьютере ESEP больше нет (C:\ESEP\daty-zapreta не используется).
' Ключ кабинета — тот, что запомнил шаг «Кабинет: какие фирмы отмечены» (ESEP_Key); отметка запуска (ESEP_DatyRun) — одна на запуск робота:
' по ней сайт понимает, что база принадлежит идущему запуску, и не возвращает её раньше времени.
Dim key As String = TryCast(AppDomain.CurrentDomain.GetData("ESEP_Key"), String)
Dim run As String = TryCast(AppDomain.CurrentDomain.GetData("ESEP_DatyRun"), String)
If String.IsNullOrEmpty(run) Then
    run = Guid.NewGuid().ToString("N")
    AppDomain.CurrentDomain.SetData("ESEP_DatyRun", run)
End If
Dim имяФирмы As String = If(inName, "")
Dim payload As New Newtonsoft.Json.Linq.JObject()
payload("action") = If(inMode = "off", "daty_off", "daty_restore")
payload("onec_url") = If(inUrl, "").Trim()
payload("run") = run
payload("firm") = имяФирмы
System.Net.ServicePointManager.SecurityProtocol = System.Net.SecurityProtocolType.Tls12
Dim txt As String = ""
Dim j As Newtonsoft.Json.Linq.JObject = Nothing
Try
    If String.IsNullOrEmpty(key) Then Throw New Exception("нет ключа кабинета ESEP (ESEP_RobotKey)")
    Using клиент As New System.Net.Http.HttpClient()
        клиент.Timeout = TimeSpan.FromSeconds(180)
        клиент.DefaultRequestHeaders.Add("x-robot-key", key)
        Dim r As System.Net.Http.HttpResponseMessage = клиент.PostAsync("https://db.esepx.kz/functions/v1/robot-api", New System.Net.Http.StringContent(payload.ToString(), System.Text.Encoding.UTF8, "application/json")).Result
        txt = r.Content.ReadAsStringAsync().Result
    End Using
    j = Newtonsoft.Json.Linq.JObject.Parse(txt)
Catch ex As Exception
    Dim m As String = ex.GetBaseException().Message
    If inMode = "off" Then Throw New Exception("Даты запрета изменения не выключены — кабинет ESEP не ответил (" & m & "); 1С не открываю")
    Console.WriteLine("ОШИБКА " & имяФирмы & ": даты запрета — кабинет ESEP не ответил (" & m & "). Сайт вернёт их сам, как только узнает, что работа с фирмой закончилась.")
    Return
End Try
Dim ok As Boolean = j.Value(Of Boolean?)("ok").GetValueOrDefault(False)
Dim текст As String = If(j.Value(Of String)("text"), "")
Dim ошибка As String = If(j.Value(Of String)("error"), "")
If inMode = "off" Then
    If Not ok Then Throw New Exception(If(ошибка <> "", ошибка, "Даты запрета изменения не выключены — ответ кабинета: " & If(txt.Length > 300, txt.Substring(0, 300), txt)))
    Console.WriteLine(имяФирмы & ": " & текст)
    Return
End If
If ok Then
    Console.WriteLine(имяФирмы & ": " & текст)
Else
    ' администратору ESEP сайт уже показал ошибку сам («Управление» → «Ошибки») и повторит возврат
    Console.WriteLine("ОШИБКА " & имяФирмы & ": " & If(ошибка <> "", ошибка, txt))
End If
