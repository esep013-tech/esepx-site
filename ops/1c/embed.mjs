// Вшить собранную обработку «Подключение ESEP» в помощник: node ops/1c/embed.mjs [cabinet/esep-connect.epf]
// Пишет base64 файла в строку `var EPF = '…';` и sha256 в `var EPF_SHA256 = '…';` файла cabinet/esep-open-1c.js.
// То же делает ops/1c/build.ps1 на компьютере с 1С; этот вариант — если .epf прислали программисту.
import fs from 'node:fs';
import crypto from 'node:crypto';
import path from 'node:path';
const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..', '..');
const epf = path.resolve(process.argv[2] || path.join(root, 'cabinet', 'esep-connect.epf'));
const js = path.join(root, 'cabinet', 'esep-open-1c.js');
const bin = fs.readFileSync(epf);
if (bin.length < 1000 || bin.length > 2_000_000) { console.error('Странный размер .epf: ' + bin.length); process.exit(1); }
const sha = crypto.createHash('sha256').update(bin).digest('hex');
let s = fs.readFileSync(js, 'utf8');
const n0 = s.length;
s = s.replace(/^var EPF_SHA256 = '[0-9a-f]*';$/m, `var EPF_SHA256 = '${sha}';`).replace(/^var EPF = '[A-Za-z0-9+/=]*';$/m, `var EPF = '${bin.toString('base64')}';`);
if (!s.includes(sha) || s.length === n0) { console.error('В помощнике не найдены строки var EPF_SHA256 / var EPF'); process.exit(1); }
fs.writeFileSync(js, s);
if (path.resolve(epf) !== path.join(root, 'cabinet', 'esep-connect.epf')) fs.copyFileSync(epf, path.join(root, 'cabinet', 'esep-connect.epf'));
console.log('sha256 ' + sha + '  ' + bin.length + ' байт — вшито в cabinet/esep-open-1c.js, файл — cabinet/esep-connect.epf');
