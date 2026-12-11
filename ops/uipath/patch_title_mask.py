#!/usr/bin/env python3
# «Диагностика поступлений и реализаций»: окно 1С — по маске заголовка (Жанна 11.12.2026 10:13).
# Если в базе задан «Администрирование → Общие настройки → Заголовок программы» (например «ИП БС ЕСЕП»), заголовок окна 1С —
# «ИП БС ЕСЕП / Бухгалтерия для Казахстана, редакция 3.0 (1С:Предприятие)», и селектор с точным title='Бухгалтерия для Казахстана, редакция 3.0'
# окно не находит: робот работал только в базе, где снимали селекторы.
# Замена во всех файлах робота: title='Бухгалтерия для Казахстана, редакция 3.0' → title='*Бухгалтерия для Казахстана*' (подстановка * UiPath).
# Другие title (диалоги «Установка параметров ЭСФ», «Открытие», «Сохранение», «1С:Предприятие» у окон-сообщений), DisplayName — не трогаются.
# Число замен по файлу сверяется с ожидаемым; не совпало или разметка не разбирается — остановка без записи. Повторный запуск — отказ (замен 0).
# BOM и переводы строк файлов сохраняются.
# Запуск: python3 -I patch_title_mask.py <папка с .xaml робота> <папка для результата>
import os, sys, xml.etree.ElementTree as ET
sys.dont_write_bytecode = True  # без __pycache__ в репозитории

OLD = "title='Бухгалтерия для Казахстана, редакция 3.0'"
NEW = "title='*Бухгалтерия для Казахстана*'"
WANT = {'Main.xaml': 3, 'Проверка через обработку.xaml': 3, 'Реализация.xaml': 1, 'РеестрЭсфВыд.xaml': 2, 'СНТ.xaml': 3,
        'ЭАВР выданные.xaml': 1, 'ЭАВР полученные.xaml': 1, 'ЭСФ.xaml': 1}
# тот же заголовок, записанный иначе (экранированные кавычки) — значит, разметка не та, что ждём
ODD = ("title=&apos;Бухгалтерия для Казахстана, редакция 3.0&apos;", "title=&amp;apos;Бухгалтерия для Казахстана, редакция 3.0&amp;apos;",
       'title="Бухгалтерия для Казахстана, редакция 3.0"', "title=&quot;Бухгалтерия для Казахстана, редакция 3.0&quot;")


def stop(msg):
    sys.exit('Остановлено, файлы не записаны: ' + msg)


def main(src, dst):
    out, rep = [], []
    for name, want in WANT.items():
        p = os.path.join(src, name)
        if not os.path.exists(p):
            stop('нет файла ' + name)
        raw = open(p, 'rb').read()
        bom = raw.startswith(b'\xef\xbb\xbf')
        s = raw.decode('utf-8-sig')
        for o in ODD:
            if o in s:
                stop('%s: заголовок в другом виде (%s)' % (name, o[:20]))
        n = s.count(OLD)
        if n != want:
            stop('%s: замен %d, ожидалось %d%s' % (name, n, want, ' (уже правлен?)' if NEW in s else ''))
        s = s.replace(OLD, NEW)
        ET.fromstring(s.encode('utf-8'))  # разметка цела
        out.append((name, s, bom))
        rep.append('%s: %d' % (name, n))
    os.makedirs(dst, exist_ok=True)
    for name, s, bom in out:
        open(os.path.join(dst, name), 'wb').write((b'\xef\xbb\xbf' if bom else b'') + s.encode('utf-8'))
    print('Замены title → «%s»: %s' % (NEW, ', '.join(rep)))


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_title_mask.py <папка с .xaml робота> <папка для результата>')
    main(sys.argv[1], sys.argv[2])
