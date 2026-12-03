-- =====================================================================
-- !!!  НЕ ПРИМЕНЯТЬ В БОЮ  !!!   ТОЛЬКО esep-test (ovupvwfxkueisrdputys)
-- =====================================================================
-- Демо-пользователь «Владелец без прав администратора» для переключателя
-- «Войти как» на test.esepx.kz (docs/tasks/2026-12-03-test-perekluchatel-roley.md).
-- esep013+vladelec@gmail.com: без пароля (вход только через «Войти как»),
-- почта подтверждена, владелец тех же фирм, что и esep013@gmail.com.
-- В platform_admins НЕ добавляется. Повторный запуск ничего не ломает.

do $$
declare
  v_email text := 'esep013+vladelec@gmail.com';
  v_name  text := 'Демо Владелец';
  v_uid   uuid;
begin
  -- защита: в боевом проекте нет демо-администратора теста — но главное правило выше
  if not exists (select 1 from auth.users where email = 'esep013@gmail.com') then
    raise exception 'Нет esep013@gmail.com — это не esep-test?';
  end if;

  select id into v_uid from auth.users where email = v_email;
  if v_uid is null then
    v_uid := gen_random_uuid();
    insert into auth.users (
      instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
      confirmation_token, recovery_token, email_change_token_new, email_change,
      email_change_token_current, phone_change, phone_change_token, reauthentication_token
    ) values (
      '00000000-0000-0000-0000-000000000000', v_uid, 'authenticated', 'authenticated', v_email, '', now(),
      '{"provider":"email","providers":["email"]}'::jsonb,
      -- has_password: иначе кабинет при входе ведёт на «Придумайте пароль»
      jsonb_build_object('full_name', v_name, 'has_password', true),
      now(), now(),
      '', '', '', '', '', '', '', ''
    );
    insert into auth.identities (id, user_id, provider_id, provider, identity_data, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), v_uid, v_uid::text, 'email',
            jsonb_build_object('sub', v_uid::text, 'email', v_email, 'email_verified', true),
            now(), now(), now());
  end if;

  -- профиль (если триггер уже создал — дописываем имя и «приветствие пройдено»)
  insert into public.profiles (id, email, full_name, welcomed_at)
  values (v_uid, v_email, v_name, now())
  on conflict (id) do update
    set full_name = coalesce(public.profiles.full_name, excluded.full_name),
        welcomed_at = coalesce(public.profiles.welcomed_at, excluded.welcomed_at);

  -- в фирме один владелец (триггер memberships_owner_guard): владелец демо-фирм — vladelec,
  -- esep013@gmail.com (администратор ESEP) остаётся главным бухгалтером. Так применено в esep-test 03.12.2026.
  alter table public.memberships disable trigger memberships_owner_guard;
  alter table public.memberships disable trigger memberships_keep_owner;
  insert into public.memberships (company_id, user_id, role)
  select m.company_id, v_uid, 'owner'
  from public.memberships m join auth.users u on u.id = m.user_id
  where u.email = 'esep013@gmail.com' and m.role = 'owner'
  on conflict (company_id, user_id) do update set role = 'owner';
  update public.memberships set role = 'chief_accountant'
   where user_id = (select id from auth.users where email = 'esep013@gmail.com') and role = 'owner';
  update public.companies set owner_id = v_uid
   where owner_id = (select id from auth.users where email = 'esep013@gmail.com');
  alter table public.memberships enable trigger memberships_owner_guard;
  alter table public.memberships enable trigger memberships_keep_owner;
end $$;

-- проверка
select u.email, c.name, m.role,
       exists (select 1 from public.platform_admins a where to_jsonb(a)::text like '%' || u.id::text || '%') as is_admin_must_be_false
from auth.users u
join public.memberships m on m.user_id = u.id
join public.companies c on c.id = m.company_id
where u.email = 'esep013+vladelec@gmail.com';
