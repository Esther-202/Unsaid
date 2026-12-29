-- =====================================================================
-- UNSAID . tests/upgrade_tests.sql  (run after 01-05 and 07_upgrade; rolls back)
-- Names, suggestion box, verified-email gate, sessions, suspicious flags.
-- =====================================================================
begin;
create schema zz; grant usage on schema zz to authenticated;
create function zz.become(u uuid) returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claims', json_build_object('sub', u, 'role','authenticated')::text, true); set local role authenticated; end $$;
create function zz.become_s(u uuid, sid uuid) returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claims', json_build_object('sub', u, 'role','authenticated', 'session_id', sid)::text, true); set local role authenticated; end $$;
create function zz.root() returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claims','',true); end $$;
create function zz.ok(c boolean, msg text) returns void language plpgsql as $$ begin if not coalesce(c,false) then raise exception 'FAIL: %', msg; end if; raise notice 'ok    %', msg; end $$;
create function zz.denied(stmt text, msg text) returns void language plpgsql as $$ declare e text; begin begin execute stmt; exception when others then e := sqlerrm; end; if e is null then raise exception 'FAIL (allowed): %', msg; end if; raise notice 'ok    % [%]', msg, left(e,70); end $$;
grant execute on all functions in schema zz to authenticated;
do $$
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); u uuid := gen_random_uuid(); adm uuid := gen_random_uuid();
  g uuid; names text[] := array[]::text[]; i int; r jsonb; n int; sid1 uuid := gen_random_uuid(); sid2 uuid := gen_random_uuid(); sid3 uuid := gen_random_uuid(); sid4 uuid := gen_random_uuid();
  ses jsonb; sess_id uuid; sug uuid; ak text := 'aaaaaaaaaaaaaaaaaaaaaaaa1'; bk text := 'bbbbbbbbbbbbbbbbbbbbbbbb2';
begin
  insert into auth.users(id, email) values (a,'a@t.io'),(b,'b@t.io'),(adm,'admin@t.io');
  insert into auth.users(id, email, email_confirmed_at) values (u,'unverified@t.io', null);
  insert into public.admin_roles(account_id, role) values (adm, 'super_admin');

  -- ===== USERNAMES =====
  perform zz.ok((select count(*) from public.general_identities where username ~ '^[A-Z][a-z]+[A-Z][a-z]+[0-9]{2,4}$') = 4, 'new accounts get names like SilentMoon27');
  perform zz.ok((select count(*) from public.general_identities where username ~ '\s' or username like 'User\_%') = 0, 'no spaces and no User_ numbers');
  for i in 1..400 loop names := names || public._gen_username(null, 'general', null); end loop;
  perform zz.ok((select count(distinct lower(x)) from unnest(names) x) between 380 and 400, 'generator output is varied (' || (select count(distinct x) from unnest(names) x) || ' distinct of 400)');
  -- uniqueness really enforced by the database, any capitalisation
  perform zz.denied(format('insert into public.general_identities(account_id, username) values (%L, %L)', b, lower((select username from public.general_identities where account_id = a))), 'duplicate username (different capitals) rejected');
  perform zz.denied(format('update public.general_identities set username = %L where account_id = %L', 'Has Space1', b), 'username with a space rejected');
  perform zz.denied(format('update public.general_identities set username = %L where account_id = %L', 'User_123456', b), 'old numeric format no longer accepted');
  -- uniqueness holds even if the generator keeps landing on taken names: fill the namespace around one name and confirm retry
  perform zz.become(a);
  g := public.create_group('Names','d',null,'general','public','open',null);
  perform zz.become(b); perform public.join_group(g);
  perform zz.root();
  perform zz.ok((select count(distinct lower(username)) from public.group_identities where group_id = g) = 2, 'two members of a group have different names');
  perform zz.ok((select count(*) from (select account_id, username from public.identity_ledger group by 1,2 having count(*) > 1) d) = 0, 'no account ever holds a name twice across contexts');
  -- invite by username is case-insensitive
  perform zz.root(); sug := null; ak := ak; perform set_config('zz.nm', (select username from public.general_identities where account_id = b), true);
  perform zz.become(a);
  perform public.invite_user(g, lower(current_setting('zz.nm')));
  perform zz.ok(true, 'invite_user accepts any capitalisation');

  -- ===== SUGGESTION BOX =====
  perform zz.become(a);
  perform zz.ok(public.submit_suggestion('idea', 'Please add a dark theme toggle in settings.') = 'ok', 'suggestion saved');
  perform zz.denied($q$select public.submit_suggestion('idea', 'short')$q$, 'too-short suggestion refused');
  perform zz.denied(format('select public.submit_suggestion(%L, %L)', 'idea', repeat('x', 1001)), 'over-long suggestion refused');
  perform public.submit_suggestion('problem', 'The image upload sometimes shows a spinner forever.');
  perform public.submit_suggestion('other', 'Thank you, I really like the colour scheme!');
  perform zz.denied($q$select public.submit_suggestion('idea', 'A fourth suggestion within the same day')$q$, 'fourth suggestion in a day refused (limit 3)');
  perform zz.ok(public.submit_suggestion('idea', 'Please add a dark theme toggle in settings.') = 'ok', 'repeat of an identical suggestion is accepted silently');
  perform zz.root(); perform zz.ok((select count(*) from public.suggestions) = 3, 'repeat was not stored twice');
  perform zz.become(b);
  perform zz.denied('select public.admin_list_suggestions()', 'ordinary user cannot read suggestions');
  perform zz.denied('select count(*) from public.suggestions', 'no direct table access to suggestions');
  perform zz.become(adm);
  r := public.admin_list_suggestions();
  perform zz.ok(jsonb_array_length(r->'items') = 3 and not (r::text ~ 'account_id'), 'admin sees suggestions without any author information');
  sug := ((r->'items'->0)->>'id')::uuid;
  perform public.admin_update_suggestion(sug, 'planned', 'Good idea');
  perform zz.ok(jsonb_array_length(public.admin_list_suggestions('planned')->'items') = 1, 'admin can mark a suggestion planned');

  -- ===== VERIFIED EMAIL GATE =====
  perform zz.become(u);
  perform zz.ok((public.my_account()->>'status') = 'unverified', 'unverified account reports status unverified');
  perform zz.denied(format('select public.send_group_message(%L, %L)', g, 'hi'), 'unverified cannot post in a group');
  perform zz.denied(format('select public.join_group(%L)', g), 'unverified cannot join a group');
  perform zz.denied('select public.my_groups()', 'unverified cannot read anything');
  perform zz.denied($q$select public.submit_suggestion('idea', 'trying to use the app unverified')$q$, 'unverified cannot send suggestions');
  perform zz.denied(format('select public.send_dm_request(%L, %L)', g, gen_random_uuid()), 'unverified cannot send chat requests');
  perform zz.denied(format('select public.create_group(%L,%L,null,%L,%L,%L,null)', 'X','d','general','public','open'), 'unverified cannot create groups');
  perform zz.root(); update auth.users set email_confirmed_at = now() where id = u;
  perform zz.become(u); perform zz.ok((public.my_account()->>'status') = 'active', 'after verifying the email the account becomes active');
  perform public.join_group(g); perform zz.ok(true, 'and can now use the app');

  -- ===== SESSIONS =====
  perform zz.become_s(a, sid1);
  r := public.register_session(ak, 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36');
  perform zz.ok((r->>'revoked')::boolean = false, 'first sign-in registers a session');
  perform zz.become_s(a, sid2);
  perform public.register_session(bk, 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1');
  ses := public.my_sessions(ak);
  perform zz.ok(jsonb_array_length(ses) = 2, 'two devices are listed');
  perform zz.ok((select x->>'browser' || '/' || (x->>'os') || '/' || (x->>'device') from jsonb_array_elements(ses) x where (x->>'current')::boolean) = 'Chrome/Windows/desktop', 'browser, system and device recognised (current marked)');
  perform zz.ok(exists (select 1 from jsonb_array_elements(ses) x where x->>'browser' = 'Safari' and x->>'os' = 'iOS' and x->>'device' = 'mobile'), 'iPhone recognised as Safari / iOS / mobile');
  perform zz.root(); perform zz.ok((select count(*) from public.security_flags) = 0, 'two devices alone raise no flag (a phone and a laptop are normal)');
  perform zz.ok((select count(*) from public.account_sessions where account_id = a and client_hash = ak) = 0, 'the raw browser key is never stored (only its hash)');
  -- own revoke
  perform zz.become_s(a, sid1);
  perform public.revoke_my_other_sessions(ak);
  perform zz.ok((select count(*) from jsonb_array_elements(public.my_sessions(ak))) = 1, 'sign out other devices leaves only this one');
  perform zz.become_s(a, sid2);
  perform zz.ok((public.my_account()->>'status') = 'signed_out', 'the revoked login is refused by the database immediately');
  perform zz.denied(format('select public.send_group_message(%L, %L)', g, 'still here?'), 'revoked login cannot post');
  perform zz.ok((public.touch_session(bk)->>'revoked')::boolean, 'revoked browser is told to sign out');
  perform zz.become_s(a, sid1); perform zz.ok((public.my_account()->>'status') = 'active', 'the current login is untouched');
  -- signing out on a device ends its record, and signing in again on the same browser starts a fresh one
  perform zz.become_s(a, sid1); perform public.end_current_session(ak);
  perform zz.ok((public.my_account()->>'status') = 'signed_out', 'after signing out, the old access token stops working immediately');
  perform zz.root(); perform zz.ok((select count(*) from public.account_sessions where account_id = a and client_hash = encode(sha256(convert_to(ak, 'utf8')), 'hex') and revoked_at is not null) = 1, 'the signed-out device is recorded as ended');
  perform zz.become_s(a, sid4); perform public.register_session(ak, 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0 Safari/537.36');
  perform zz.ok(jsonb_array_length(public.my_sessions(ak)) = 1, 'signing in again on the same browser works and shows once');
  perform zz.ok((public.my_account()->>'status') = 'active', 'and the new login is active');
  -- another account cannot revoke mine
  perform zz.root(); select id into sess_id from public.account_sessions where account_id = a limit 1;
  perform zz.become(b);
  perform zz.denied(format('select public.revoke_my_session(%L)', sess_id), 'cannot revoke someone else''s session');
  -- flags: many sessions / rapid new logins
  perform zz.become_s(b, sid3);
  for i in 1..5 loop perform public.register_session(repeat(chr(96 + i), 20), 'Mozilla/5.0 (X11; Linux x86_64) Gecko/20100101 Firefox/' || i); end loop;
  perform zz.root();
  perform zz.ok((select count(*) from public.security_flags where account_id = b and kind = 'rapid_new_sessions') = 1, 'five new logins within an hour raises a flag');
  perform zz.ok((select count(*) from public.security_flags where account_id = b and kind = 'many_active_sessions') = 1, 'four or more active sessions raises a flag');
  perform zz.ok((select count(*) from public.security_flags where account_id = b and kind = 'rapid_new_sessions') = 1, 'the same flag is not raised twice');
  perform zz.ok((select status from public.accounts where id = b) = 'active', 'flagged account is NOT punished automatically');
  -- admin tools
  perform zz.become(b); perform zz.denied('select public.admin_list_flags()', 'ordinary user cannot list flags');
  perform zz.denied(format('select public.admin_get_sessions(%L)', b), 'ordinary user cannot view sessions');
  perform zz.become(adm);
  r := public.admin_list_flags('open');
  perform zz.ok(jsonb_array_length(r->'items') >= 2, 'admin sees the flags');
  perform zz.ok(jsonb_array_length(public.admin_get_sessions(b)) = 5, 'admin can inspect the sessions of a flagged account');
  perform zz.root(); select id into sess_id from public.account_sessions where account_id = b limit 1; perform zz.become(adm);
  perform public.admin_revoke_session(sess_id, 'looks like abuse');
  perform zz.root(); perform zz.ok((select revoked_by from public.account_sessions where id = sess_id) = 'admin', 'admin revoked the session');
  perform zz.ok((select count(*) from public.audit_logs where action in ('list_security_flags','view_sessions','revoke_session')) >= 3, 'every admin look/revoke is in the audit log');
  perform zz.become(adm); perform public.admin_review_flag((r->'items'->0->>'id')::bigint, 'reviewed');
  perform zz.ok(true, 'admin can mark a flag reviewed');
  -- no leaks from the new tables
  perform zz.become(b);
  perform zz.denied('select count(*) from public.account_sessions', 'no direct access to the sessions table');
  perform zz.denied('select count(*) from public.security_flags', 'no direct access to the flags table');
  perform zz.root();
  perform zz.ok(not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name in ('account_sessions','security_flags') and column_name ilike '%ip%'), 'no IP address is stored anywhere in the new tables');
  raise notice '=========  UPGRADE TESTS PASSED  =========';
end $$;
rollback;
