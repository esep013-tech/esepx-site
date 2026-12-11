# «Диагностика» 1.0.17 (11.12.2026): в «ЭАВР полученные.xaml» и «ЭСФ.xaml» одиночный Click 'элемент вкладки  Покупка'
# заменяется на RetryScope из СНТ.xaml (RetryScope_4): клик «Покупка», пока не появится пункт меню этого файла
# (селектор пункта берётся из его же шага «Click выбор СНТ»). Причина — ops/uipath/diagnostika/README.md, раздел «1.0.17».
# Запуск: python3 -I ops/uipath/patch_retry_pokupka.py <СНТ.xaml> <исходный файл> <куда записать> <метка: eavr|esf>
# idx='5' из селектора меню в «ЭАВР полученные» скрипт не убирает — это сделано вручную в Studio.
import re,sys,uuid
snt=open(sys.argv[1],encoding='utf-8-sig').read()
sys.argv=sys.argv[1:]
m=re.search(r"(?s)( *)<ui:RetryScope ContinueOnError=\"False\" DisplayName=\"Retry Scope\"[^>]*RetryScope_4.*?</ui:RetryScope>",snt)
block=m.group(0); ind0=m.group(1)
for src,dst,tag in [(sys.argv[1],sys.argv[2],sys.argv[3])]:
    raw=open(src,'rb').read()
    crlf=b'\r\n' in raw
    t=raw.decode('utf-8-sig' if raw[:3]==b'\xef\xbb\xbf' else 'utf-8').replace('\r\n','\n')
    bom=raw[:3]==b'\xef\xbb\xbf'
    cm=re.search(r"(?s)( *)<ui:Click [^>]*DisplayName=\"Click 'элемент вкладки  Покупка'\".*?</ui:Click>",t)
    assert cm and t.count("Click 'элемент вкладки  Покупка'")==1, 'click not unique'
    ind=cm.group(1)
    sel=re.search(r"DisplayName=\"Click выбор СНТ\".*?Selector=\"([^\"]*)\"",t,re.S).group(1)
    b=block
    # condition selector -> this file's menu item
    b=re.sub(r"(DisplayName=\"Element Exists 'элемент меню'\".*?Selector=\")[^\"]*\"", lambda x:x.group(1)+sel+'"', b, count=1, flags=re.S)
    # unique ids
    for old in re.findall(r'IdRef="([^"]+)"',b): b=b.replace('IdRef="%s"'%old,'IdRef="%s_%s"'%(old,tag))
    for g in re.findall(r' Id="([0-9a-f-]{36})"',b): b=b.replace(g,str(uuid.uuid4()))
    # reindent
    lines=b.split('\n'); lines=[ (ind+l[len(ind0):] if l.startswith(ind0) else l) for l in lines]
    b='\n'.join(lines).lstrip(' ')
    t=t[:cm.start()]+ind+b+t[cm.end():]
    assert "RetryScope_4_"+tag in t
    out=t.replace('\n','\r\n') if crlf else t
    open(dst,'wb').write((b'\xef\xbb\xbf' if bom else b'')+out.encode('utf-8'))
    print(dst,'ok, menu selector:',sel[:120])
