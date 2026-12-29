-- =====================================================================
-- UNSAID  ·  06_make_admin.sql   (run ONCE, by you, in the SQL editor)
-- Platform administrators cannot be created from the app on purpose.
-- 1) Register normally in the app with the e-mail you want as admin.
-- 2) Put that e-mail below and run this file.
-- 3) Sign in, then open  /admin.html  (it is not linked anywhere).
-- =====================================================================
insert into public.admin_roles (account_id, role)
select id, 'super_admin' from auth.users where lower(email) = lower('YOUR-ADMIN-EMAIL@example.com')
on conflict (account_id) do update set role = 'super_admin';

-- Check:
select u.email, r.role from public.admin_roles r join auth.users u on u.id = r.account_id;

-- To remove an admin:
-- delete from public.admin_roles where account_id = (select id from auth.users where lower(email) = lower('someone@example.com'));
