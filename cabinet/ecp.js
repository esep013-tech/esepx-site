// ESEP — ключ ЭЦП и пароли порталов через кабинет («почтовый ящик», карточка docs/tasks/2026-12-08-ecp-cherez-kabinet.md).
// Всё секретное остаётся в браузере: пароль и файл ключа шифруются открытым ключом компьютера ESEP (RSA-OAEP 4096 / SHA-256 +
// AES-256-GCM), на сервер уходит только шифротекст, маска пароля и несекретное из сертификата (срок, ИИН/БИН, ФИО).
// Ключ НУЦ РК (.p12, RSA и ГОСТ) читается библиотекой node-forge (своя копия cabinet/lib/, без CDN): пароль (MAC PKCS#12), владелец, срок.
// Принимается только ключ, который браузер прочитал целиком; не прочитал — не отправляется (решение Жанны 08.12.2026 22:57).
(function (root) {
  'use strict';

  // ---------- маска пароля (решение Жанны 08.12.2026): столько знаков, сколько в пароле, открыты первый и последний.
  // Пароль из 1–2 знаков — только звёздочки, иначе маска показала бы пароль целиком.
  function mask(pwd) {
    const c = Array.from(String(pwd || '')), n = c.length;
    if (!n) return '';
    if (n <= 2) return '*'.repeat(n);
    return c[0] + '*'.repeat(n - 2) + c[n - 1];
  }

  // ---------- base64 ↔ байты
  function b64(buf) {
    const u = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
    let s = ''; for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode.apply(null, u.subarray(i, i + 0x8000));
    return btoa(s);
  }
  function unb64(s) { const t = atob(String(s || '')); const u = new Uint8Array(t.length); for (let i = 0; i < t.length; i++) u[i] = t.charCodeAt(i); return u; }
  const utf8 = (s) => new TextEncoder().encode(s);

  // ---------- открытый ключ компьютера ESEP: из файла сайта (не из базы — взлом базы не подменит ключ)
  // {keys:[{kid, spki, fp, created}]} — новые конверты шифруются первым ключом
  async function loadKey(url, subtle) {
    const S = subtle || crypto.subtle;
    const r = await fetch(url, { cache: 'no-store' });
    if (!r.ok) throw new Error('Не удалось загрузить ключ шифрования ESEP — проверьте интернет и попробуйте ещё раз.');
    const j = await r.json(), k = j && Array.isArray(j.keys) ? j.keys[0] : null;
    if (!k || !k.kid || !k.spki) throw new Error('Приём ключей ЭЦП и паролей ещё не включён — ESEP настраивает компьютер приёма. Попробуйте позже.');
    return importKey(k, S);
  }
  async function importKey(k, subtle) {
    const S = subtle || crypto.subtle, der = unb64(k.spki);
    // отпечаток сверяем с файлом: опечатка или обрезанный ключ — не шифруем
    const fp = Array.from(new Uint8Array(await S.digest('SHA-256', der))).map((x) => x.toString(16).padStart(2, '0')).join('');
    if (k.fp && String(k.fp).replace(/[^0-9a-f]/gi, '').toLowerCase() !== fp) throw new Error('Ключ шифрования ESEP повреждён — обновите страницу (Ctrl+F5).');
    const pub = await S.importKey('spki', der, { name: 'RSA-OAEP', hash: 'SHA-256' }, false, ['encrypt']);
    return { kid: String(k.kid), fp, pub };
  }

  // ---------- конверт: AES-256-GCM (случайный ключ, IV 12 байт, AAD = company_id|kind|kid) + RSA-OAEP(ключ AES)
  async function envelope(key, companyId, kind, payload, subtle) {
    const S = subtle || crypto.subtle;
    const aes = await S.generateKey({ name: 'AES-GCM', length: 256 }, true, ['encrypt']);
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const aad = utf8(companyId + '|' + kind + '|' + key.kid);
    const ct = await S.encrypt({ name: 'AES-GCM', iv, additionalData: aad, tagLength: 128 }, aes, utf8(JSON.stringify(payload)));
    const raw = await S.exportKey('raw', aes);
    const ek = await S.encrypt({ name: 'RSA-OAEP' }, key.pub, raw);
    return { v: 1, kid: key.kid, ek: b64(ek), iv: b64(iv), ct: b64(ct) };
  }

  // ---------- сертификат из ключа НУЦ РК: срок, ИИН (SERIALNUMBER=IIN…), БИН (OU=BIN…), ФИО, организация
  const OID = { cn: '2.5.4.3', sn: '2.5.4.4', serial: '2.5.4.5', o: '2.5.4.10', ou: '2.5.4.11', gn: '2.5.4.42' };
  // ФИО и названия — нормальным регистром (правило кабинета для данных с госсайтов); ТОО/ИП/АО/РК — как есть
  const ABBR = /^(ТОО|ИП|АО|ПК|КХ|ФХ|РК|ГУ|КГУ|ГККП|РГП|ОО|ОФ|ЧУ|LLP|LLC|JSC)$/i;
  function niceCase(s) {
    s = String(s || '').replace(/\s+/g, ' ').trim();
    if (!s || s !== s.toUpperCase()) return s;
    return s.split(' ').map((w) => ABBR.test(w.replace(/[«»"]/g, '')) ? w : w.toLowerCase().replace(/(^|[-«"(])(\p{L})/gu, (m, a, b) => a + b.toUpperCase())).join(' ');
  }
  function asnText(forge, v) {
    if (typeof v.value !== 'string') return '';
    if (v.type === 12) { try { return forge.util.decodeUtf8(v.value); } catch (_) { return v.value; } }   // UTF8String
    // BMPString forge уже раскодировал при чтении DER
    return v.value;
  }
  function asnTime(forge, v) {
    try { return v.type === 23 ? forge.asn1.utcTimeToDate(v.value) : forge.asn1.generalizedTimeToDate(v.value); } catch (_) { return null; }
  }
  // читаем TBSCertificate сами — так работает и для сертификатов, которые forge не разбирает (ГОСТ)
  function certInfo(forge, certAsn1) {
    const tbs = certAsn1.value[0], f = tbs.value.slice(tbs.value[0].tagClass === forge.asn1.Class.CONTEXT_SPECIFIC ? 1 : 0);
    const validity = f[3], subject = f[4], spkiAlg = f[5] && f[5].value[0] && f[5].value[0].value[0];
    const a = {};
    (subject.value || []).forEach((set) => (set.value || []).forEach((atv) => {
      const oid = forge.asn1.derToOid(atv.value[0].value), t = asnText(forge, atv.value[1]);
      if (!a[oid]) a[oid] = t;
    }));
    const from = asnTime(forge, validity.value[0]), to = asnTime(forge, validity.value[1]);
    const iin = (String(a[OID.serial] || '').match(/IIN\s*(\d{12})/i) || [])[1] || '';
    const bin = (String(a[OID.ou] || '').match(/BIN\s*(\d{12})/i) || [])[1] || '';
    const algOid = spkiAlg ? forge.asn1.derToOid(spkiAlg.value) : '';
    const sur = a[OID.sn] || '', cn = a[OID.cn] || '', gn = a[OID.gn] || '';
    const fio = niceCase([cn || sur, gn].filter(Boolean).join(' '));
    return { valid_from: from ? ymd(from) : '', valid_to: to ? ymd(to) : '', to, owner_iin: iin, owner_bin: bin, owner_name: fio, org: niceCase(a[OID.o] || ''), alg: algOid === '1.2.840.113549.1.1.1' ? 'RSA' : 'ГОСТ' };
  }
  // дата по Казахстану (UTC+5) — как в кабинете
  const ymd = (d) => new Date(d.getTime() + 5 * 3600e3).toISOString().slice(0, 10);

  // .p12 + пароль → { ok, cert } | { ok:false, code: 'bad_file' | 'bad_password' | 'unreadable' }
  // unreadable — браузер не смог прочитать контейнер: такой ключ не принимается (решение Жанны 08.12.2026 22:57)
  function readP12(forge, bytes, pwd) {
    let asn;
    try {
      let s = ''; const u = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
      for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode.apply(null, u.subarray(i, i + 0x8000));
      asn = forge.asn1.fromDer(s, false);
    } catch (_) { return { ok: false, code: 'bad_file' }; }
    // без macData (PFX: version, authSafe, macData) пароль файла не проверяется — неверный пароль не отловить: такой файл не принимаем
    // (замечание контролёра 08.12.2026; ключи НУЦ РК с MAC)
    if (!asn || !Array.isArray(asn.value) || asn.value.length < 3) return { ok: false, code: 'unreadable' };
    let p12;
    try { p12 = forge.pkcs12.pkcs12FromAsn1(asn, false, String(pwd || '')); }
    catch (e) {
      const m = String((e && e.message) || e);
      if (/password/i.test(m)) return { ok: false, code: 'bad_password' };
      if (/PFX|Cannot read SafeBag|SafeContents|ContentInfo|AuthenticatedSafe/i.test(m) && !/unsupported|OID/i.test(m)) return { ok: false, code: 'bad_file' };
      return { ok: false, code: 'unreadable' };
    }
    const bags = (p12.getBags({ bagType: forge.pki.oids.certBag })[forge.pki.oids.certBag] || []);
    const certs = bags.map((b) => { try { return certInfo(forge, b.cert ? forge.pki.certificateToAsn1(b.cert) : b.asn1); } catch (_) { return null; } }).filter(Boolean);
    if (!certs.length) return { ok: false, code: 'unreadable' };
    // сертификат владельца — тот, где есть ИИН; цепочка НУЦ (без ИИН) — пропускаем
    const c = certs.find((x) => x.owner_iin) || certs[0];
    return { ok: true, cert: c };
  }

  // проверка владельца (решение Жанны 08.12.2026): ТОО — БИН организации в ключе (руководитель или сотрудник), ИП — ИИН владельца = ИИН ИП.
  // Возвращает текст отказа или ''.
  function ownerError(c, firmBin, isIP, now) {
    const bin = String(firmBin || '').replace(/\D/g, '');
    if (c.to && c.to.getTime() < (now || Date.now())) return 'Срок ключа закончился ' + dmy(c.valid_to) + '. Загрузите действующий ключ.';
    if (bin.length !== 12) return 'У фирмы не указан БИН / ИИН — заполните его в «Карточке фирмы», потом загрузите ключ.';
    if (c.owner_bin === bin || (isIP && c.owner_iin === bin)) return '';
    const who = c.owner_bin ? 'БИН ' + c.owner_bin : c.owner_iin ? 'ИИН ' + c.owner_iin + (isIP ? '' : ' (ключ физического лица, без БИН организации)') : 'неизвестного владельца';
    return 'Ключ выписан на ' + who + ', а фирма — ' + (isIP ? 'ИИН ' : 'БИН ') + bin + '. Загрузите ключ этой фирмы.';
  }
  const dmy = (d) => /^\d{4}-\d{2}-\d{2}$/.test(d || '') ? d.split('-').reverse().join('.') : (d || '');

  root.EsepEcp = { mask, b64, unb64, loadKey, importKey, envelope, readP12, certInfo, ownerError, niceCase };
})(typeof window !== 'undefined' ? window : globalThis);
