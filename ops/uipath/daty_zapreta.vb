' Даты запрета изменения — через OData, без кликов в 1С (задача Жанны 11.12.2026, docs/tasks/2026-12-11-daty-zapreta-odata.md).
' Один текст на два шага Main.xaml «Диагностики поступлений и реализаций» (вставляет ops/uipath/patch_daty_zapreta.py):
'   inMode = "off"     — до входа в 1С: читает константы ИспользоватьДатыЗапретаИзменения и ПрименятьДатуЗапретаДляПолныхПрав,
'                        запоминает исходные значения в файл C:\ESEP\daty-zapreta\<база>.txt и выключает «Даты запрета изменения»
'                        (только если были включены). Нет констант в OData / 401 / 403 — ошибка фирмы, работа с ЭАВР не начинается.
'   inMode = "restore" — в Finally работы с фирмой: файл есть — возвращает ИСХОДНЫЕ значения (не «включить»), проверяет чтением
'                        и удаляет файл. Ошибку не выбрасывает (Finally): пишет в журнал и администратору ESEP в кабинет; файл
'                        остаётся — следующий запуск по этой базе вернёт значения первым делом.
' Файл остался от прерванного запуска (робота остановили, компьютер выключился) — исходные значения берутся из файла, а не из базы
' (в базе в этот момент «выключено» самим роботом).
' Пароль «Робота» — только в заголовке Authorization; в журнал, файл и сообщения не пишется.
Dim имена As String() = {"ИспользоватьДатыЗапретаИзменения", "ПрименятьДатуЗапретаДляПолныхПрав"}
Dim адрес As String = If(inUrl, "").Trim().Trim("#"c).TrimEnd("/"c)
If Not адрес.ToLowerInvariant().StartsWith("https://") AndAlso Not адрес.ToLowerInvariant().StartsWith("http://") Then адрес = "https://" & адрес
Dim база As String = адрес.ToLowerInvariant().Replace("https://", "").Replace("http://", "")
' короткий отпечаток адреса в имени файла (кириллица в адресе заменяется на «_» — без отпечатка разные базы совпали бы); без криптографии:
' Invoke Code берёт только сборки проекта
Dim h1 As Long = 7, h2 As Long = 11
For Each b As Byte In System.Text.Encoding.UTF8.GetBytes(база)
    h1 = (h1 * 131 + b) Mod 1000000007L
    h2 = (h2 * 257 + b) Mod 998244353L
Next
Dim хеш As String = h1.ToString("x") & h2.ToString("x")
Dim папка As String = "C:\ESEP\daty-zapreta"
Dim файл As String = System.IO.Path.Combine(папка, System.Text.RegularExpressions.Regex.Replace(база, "[^a-z0-9.-]", "_") & "-" & хеш & ".txt")
Dim НЕТ_В_ODATA As String = "В составе OData нет констант дат запрета — подключите 1С заново («Карточка фирмы» → «1С» → «Подключить заново»)"
Dim имяФирмы As String = If(inName, "")

' Чтение и запись константы. Ответ 1С на чтение — {"Value": …} или {"value": [{"Value": …}]}: понимаем оба.
' Запись — PATCH Constant_<Имя> с телом {"Value": …} (как запись объектов в _shared/onec_write.ts); не принят (400/405/501) — PUT с тем же телом.
' После записи значение всегда перечитывается: «1С ответила 200», но значение другое — ошибка.
Dim ответ1С As Func(Of System.Net.Http.HttpResponseMessage, String) = Function(r As System.Net.Http.HttpResponseMessage)
                                                                         Dim t As String = ""
                                                                         Try
                                                                             t = r.Content.ReadAsStringAsync().Result
                                                                         Catch
                                                                         End Try
                                                                         t = System.Text.RegularExpressions.Regex.Replace(System.Text.RegularExpressions.Regex.Replace(If(t, ""), "<[^>]+>", " "), "\s+", " ").Trim()
                                                                         Return If(t.Length > 200, t.Substring(0, 200), t)
                                                                     End Function
Dim проверитьКод As Action(Of System.Net.Http.HttpResponseMessage, String) = Sub(r As System.Net.Http.HttpResponseMessage, имя As String)
                                                                                 Dim код As Integer = CInt(r.StatusCode)
                                                                                 If код = 401 Then Throw New Exception("1С не пустила «Робота» в OData (HTTP 401) — " & НЕТ_В_ODATA)
                                                                                 If код = 403 Then Throw New Exception("у «Робота» нет прав OData на константу " & имя & " (HTTP 403) — " & НЕТ_В_ODATA)
                                                                                 If код = 404 OrElse код = 400 Then Throw New Exception(НЕТ_В_ODATA & " (константа " & имя & ", HTTP " & код & ")")
                                                                                 If код >= 300 AndAlso код < 400 Then Throw New Exception("1С ответила переадресацией (HTTP " & код & ") — проверьте адрес 1С фирмы")
                                                                                 If код < 200 OrElse код >= 300 Then Throw New Exception("1С ответила ошибкой " & код & " на константу " & имя & ": " & ответ1С(r))
                                                                             End Sub

System.Net.ServicePointManager.SecurityProtocol = System.Net.SecurityProtocolType.Tls12
Dim обработчик As New System.Net.Http.HttpClientHandler()
обработчик.AllowAutoRedirect = False
Using клиент As New System.Net.Http.HttpClient(обработчик)
    клиент.Timeout = TimeSpan.FromSeconds(60)
    клиент.DefaultRequestHeaders.TryAddWithoutValidation("Accept", "application/json")
    клиент.DefaultRequestHeaders.TryAddWithoutValidation("Authorization", "Basic " & Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(If(inUser, "") & ":" & If(inPwd, ""))))
    Dim прочитать As Func(Of String, Boolean) = Function(имя As String)
                                                    Dim r As System.Net.Http.HttpResponseMessage = клиент.GetAsync(адрес & "/odata/standard.odata/Constant_" & имя & "?$format=json").Result
                                                    проверитьКод(r, имя)
                                                    Dim j As Newtonsoft.Json.Linq.JObject = Newtonsoft.Json.Linq.JObject.Parse(r.Content.ReadAsStringAsync().Result)
                                                    Dim v As Newtonsoft.Json.Linq.JToken = j("Value")
                                                    Dim arr As Newtonsoft.Json.Linq.JArray = TryCast(j("value"), Newtonsoft.Json.Linq.JArray)
                                                    If v Is Nothing AndAlso arr IsNot Nothing AndAlso arr.Count > 0 Then v = arr(0)("Value")
                                                    If v Is Nothing OrElse v.Type <> Newtonsoft.Json.Linq.JTokenType.Boolean Then Throw New Exception("1С вернула непонятное значение константы " & имя)
                                                    Return v.Value(Of Boolean)()
                                                End Function
    Dim записать As Action(Of String, Boolean) = Sub(имя As String, значение As Boolean)
                                                     Dim тело As String = "{""Value"":" & If(значение, "true", "false") & "}"
                                                     Dim путь As String = адрес & "/odata/standard.odata/Constant_" & имя & "?$format=json"
                                                     Dim req As New System.Net.Http.HttpRequestMessage(New System.Net.Http.HttpMethod("PATCH"), путь)
                                                     req.Content = New System.Net.Http.StringContent(тело, System.Text.Encoding.UTF8, "application/json")
                                                     Dim r As System.Net.Http.HttpResponseMessage = клиент.SendAsync(req).Result
                                                     Dim код As Integer = CInt(r.StatusCode)
                                                     If код = 400 OrElse код = 405 OrElse код = 501 Then
                                                         Console.WriteLine(имяФирмы & ": даты запрета — PATCH константы " & имя & " не принят (HTTP " & код & ": " & ответ1С(r) & "), пробую PUT")
                                                         req = New System.Net.Http.HttpRequestMessage(System.Net.Http.HttpMethod.Put, путь)
                                                         req.Content = New System.Net.Http.StringContent(тело, System.Text.Encoding.UTF8, "application/json")
                                                         r = клиент.SendAsync(req).Result
                                                     End If
                                                     проверитьКод(r, имя)
                                                     If прочитать(имя) <> значение Then Throw New Exception("1С приняла запись константы " & имя & ", но значение не изменилось")
                                                 End Sub

    If inMode = "off" Then
        Dim сейчас(1) As Boolean
        For i As Integer = 0 To 1
            сейчас(i) = прочитать(имена(i))
        Next
        If System.IO.File.Exists(файл) Then
            ' прошлый запуск по этой базе не вернул значения — исходные остаются в файле, вернёт шаг «restore» этого запуска
            Console.WriteLine(имяФирмы & ": даты запрета — прошлый запуск не вернул их; исходные значения из " & файл)
        ElseIf Not сейчас(0) Then
            Console.WriteLine(имяФирмы & ": «Даты запрета изменения» в базе выключены — ничего не меняю")
            Return
        Else
            System.IO.Directory.CreateDirectory(папка)
            ' сначала файл, потом изменение: без записи исходных значений базу не трогаем
            System.IO.File.WriteAllText(файл, "база=" & база & vbLf & имена(0) & "=" & сейчас(0).ToString().ToLowerInvariant() & vbLf _
                & имена(1) & "=" & сейчас(1).ToString().ToLowerInvariant() & vbLf & "когда=" & DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") & vbLf, System.Text.Encoding.UTF8)
        End If
        If сейчас(0) Then записать(имена(0), False)
        Console.WriteLine(имяФирмы & ": «Даты запрета изменения» выключены на время загрузки (было: " & имена(0) & "=" & сейчас(0).ToString().ToLowerInvariant() _
            & ", " & имена(1) & "=" & сейчас(1).ToString().ToLowerInvariant() & ")")
        Return
    End If

    ' inMode = "restore": ошибка не выбрасывается — это Finally
    If Not System.IO.File.Exists(файл) Then Return
    Try
        Dim исходные As New System.Collections.Generic.Dictionary(Of String, Boolean)
        For Each строка As String In System.IO.File.ReadAllLines(файл, System.Text.Encoding.UTF8)
            Dim p As Integer = строка.IndexOf("="c)
            If p > 0 Then
                Dim k As String = строка.Substring(0, p).Trim(), v As String = строка.Substring(p + 1).Trim().ToLowerInvariant()
                If Array.IndexOf(имена, k) >= 0 AndAlso (v = "true" OrElse v = "false") Then исходные(k) = (v = "true")
            End If
        Next
        If исходные.Count <> имена.Length Then Throw New Exception("файл " & файл & " повреждён — верните галочки в 1С вручную (Администрирование → Настройки пользователей и прав → Даты запрета изменения) и удалите файл")
        If String.IsNullOrEmpty(inPwd) Then Throw New Exception("нет пароля «Робота» для этой базы в хранилище")
        Dim итог As New System.Collections.Generic.List(Of String)
        For Each имя As String In имена
            If прочитать(имя) <> исходные(имя) Then записать(имя, исходные(имя))
            итог.Add(имя & "=" & исходные(имя).ToString().ToLowerInvariant())
        Next
        System.IO.File.Delete(файл)
        Console.WriteLine(имяФирмы & ": даты запрета изменения возвращены как были (" & String.Join(", ", итог) & ")")
    Catch ex As Exception
        Dim текст As String = "«Даты запрета изменения» в 1С фирмы не вернулись как были: " & ex.Message _
            & ". Робот вернёт их при следующем запуске по этой базе; срочно — проверьте в 1С: Администрирование → Настройки пользователей и прав → Даты запрета изменения."
        Console.WriteLine("ОШИБКА " & имяФирмы & ": " & текст)
        ' администратору ESEP в кабинет — как «Кабинет: ошибка по фирме — администратору» (ключ запомнил шаг «Кабинет: какие фирмы отмечены»)
        Try
            Dim key As String = TryCast(AppDomain.CurrentDomain.GetData("ESEP_Key"), String)
            If Not String.IsNullOrEmpty(key) Then
                Dim payload As New Newtonsoft.Json.Linq.JObject()
                payload("action") = "error"
                payload("robot") = "esf_diagnostics"
                payload("firm") = имяФирмы
                payload("text") = текст
                Using к As New System.Net.Http.HttpClient()
                    к.Timeout = TimeSpan.FromSeconds(20)
                    к.DefaultRequestHeaders.Add("x-robot-key", key)
                    Dim r As System.Net.Http.HttpResponseMessage = к.PostAsync("https://db.esepx.kz/functions/v1/robot-api", New System.Net.Http.StringContent(payload.ToString(), System.Text.Encoding.UTF8, "application/json")).Result
                    Console.WriteLine("Кабинет ESEP (" & имяФирмы & "): ошибка дат запрета отправлена — " & r.Content.ReadAsStringAsync().Result)
                End Using
            End If
        Catch ex2 As Exception
            Console.WriteLine("Кабинет ESEP (" & имяФирмы & "): ошибку дат запрета отправить не удалось — " & ex2.Message)
        End Try
    End Try
End Using
