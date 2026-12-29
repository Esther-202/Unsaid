-- =====================================================================
-- UNSAID  ·  tests/rls_tests.sql
-- Behavioural tests for anonymity, RLS, moderation and rate limits.
-- Run AFTER 01-05. Everything happens inside a transaction that is rolled
-- back, so no data is left behind. Any failed check raises an exception;
-- success ends with  "ALL TESTS PASSED".
-- Works in the Supabase SQL editor (it fabricates users in auth.users).
-- =====================================================================
begin;

create schema zz;
grant usage on schema zz to authenticated;
create table zz.ids (id uuid);
create table zz.generals (username text);

create function zz.become(u uuid) returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  set local role authenticated;
end $$;
create function zz.root() returns void language plpgsql as $$
begin reset role; perform set_config('request.jwt.claims', '', true); end $$;
create function zz.ok(c boolean, msg text) returns void language plpgsql as $$
begin
  if c is not true then raise exception 'FAIL: %', msg; end if;
  raise notice 'ok    %', msg;
end $$;
-- statement must raise an error (any error: RLS, permission, business rule)
create function zz.denied(stmt text, msg text) returns void language plpgsql as $$
begin
  begin execute stmt;
  exception when others then raise notice 'ok    % [%]', msg, sqlerrm; return; end;
  raise exception 'FAIL (no error raised): %', msg;
end $$;
-- true when the JSON mentions an account uuid or any general username
create function zz.leaks(j jsonb) returns boolean language sql security definer as $$
  select exists (select 1 from zz.ids where j::text like '%' || id::text || '%')
      or exists (select 1 from zz.generals where j::text like '%' || username || '%')
$$;
grant execute on all functions in schema zz to authenticated;

do $$
declare
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  d uuid := gen_random_uuid(); e uuid := gen_random_uuid(); f uuid := gen_random_uuid(); m uuid := gen_random_uuid();
  g1 uuid; g2 uuid; gp uuid; ga uuid; gx uuid;
  ia1 uuid; ib1 uuid; ic1 uuid; ib2 uuid; ie_p uuid;
  r jsonb; r2 jsonb; n int; vx text; vy text; code text; msg1 uuid; msg2 uuid; msg3 uuid; poll_msg uuid; poll uuid; opt1 uuid; opt2 uuid;
  req uuid; id_d uuid; conv uuid; conv2 uuid; ok_count int := 0; i int; rid uuid; names text[] := '{}'; bname text; bgen text;
begin
  insert into auth.users(id, email) values (a,'a@t.io'),(b,'b@t.io'),(c,'c@t.io'),(d,'d@t.io'),(e,'e@t.io'),(f,'f@t.io'),(m,'admin@t.io');
  insert into public.admin_roles(account_id, role) values (m, 'super_admin');
  insert into zz.ids select id from auth.users;
  insert into zz.generals select username from public.general_identities;

  -- ================= IDENTITY =================
  perform zz.ok((select count(*) from public.general_identities where username ~ '^[A-Z][a-z]+[A-Z][a-z]+[0-9]{2,4}$') = 7, 'every account got a creative general username like SilentMoon27');
  perform zz.ok((select count(distinct username) from public.general_identities) = 7, 'general usernames are unique');
  perform zz.ok((select count(*) from public.account_settings) = 7, 'settings rows created');

  perform zz.become(a);
  g1 := public.create_group('Night Owls', 'Late night talk', null, 'general', 'public', 'open', 'Be kind');
  g2 := public.create_group('Tech Corner', null, null, 'technology', 'public', 'open', null);
  gp := public.create_group('Secret Circle', null, null, 'personal', 'private', 'approval', null);
  -- (test setup only: clear the creator marker so this one user can set up four fixture groups despite the 3-group cap)
  perform zz.root(); update public.groups set created_by = null where created_by = a; delete from public.rate_events where action = 'create_group' and account_id = a; perform zz.become(a);
  ga := public.create_group('Approval Club', null, null, 'lifestyle', 'public', 'approval', null);
  r := public.get_group_info(g1);
  ia1 := (r->'my_identity'->>'id')::uuid;
  perform zz.ok(r->>'my_role' = 'admin', 'creator becomes group admin');
  perform zz.ok((r->'my_identity'->>'username') ~ '^[A-Z][a-z]+[A-Z][a-z]+[0-9]{2,4}$', 'creator gets a group identity in the creative format');

  perform zz.become(b);
  perform zz.ok(public.join_group(g1) = 'active', 'B joins public open group');
  perform zz.ok(public.join_group(g2) = 'active', 'B joins second group');
  r := public.get_group_info(g1);  ib1 := (r->'my_identity'->>'id')::uuid; vx := r->'my_identity'->>'username';
  r2 := public.get_group_info(g2); ib2 := (r2->'my_identity'->>'id')::uuid; vy := r2->'my_identity'->>'username';
  perform zz.ok(vx <> vy, 'B has DIFFERENT usernames in different groups');
  perform zz.ok(ib1 <> ib2, 'B has different identity rows in different groups');
  perform zz.ok(vx <> (public.my_account()->>'username') and vy <> (public.my_account()->>'username'), 'group usernames differ from B''s general username');
  bname := vx; bgen := public.my_account()->>'username';
  perform public.leave_group(g1);
  perform zz.ok(public.join_group(g1) = 'active', 'B rejoins');
  perform zz.ok((public.get_group_info(g1)->'my_identity'->>'username') = vx, 'identity is preserved after leave + rejoin');

  perform zz.become(c); perform public.join_group(g1);
  r := public.get_group_info(g1); ic1 := (r->'my_identity'->>'id')::uuid;

  -- many groups for one user: every identity distinct (creates 3, which is the per-person cap, and joins 2 more)
  perform zz.become(f);
  for i in 1..3 loop
    gx := public.create_group('Bulk group ' || i, null, null, 'other', 'public', 'open', null);
    names := names || (public.get_group_info(gx)->'my_identity'->>'username');
  end loop;
  perform public.join_group(g1); perform public.join_group(g2);
  names := names || (public.get_group_info(g1)->'my_identity'->>'username') || (public.get_group_info(g2)->'my_identity'->>'username');
  perform zz.ok((select count(distinct nm) from unnest(names) nm) = 5, 'same user has 5 distinct identities across 5 groups');
  perform zz.ok(not ((public.my_account()->>'username') = any(names)), 'none equals the general username');

  -- ================= DIRECT TABLE ACCESS IS BLOCKED =================
  perform zz.become(c);
  perform zz.denied('select * from public.group_members', 'API cannot read group_members (identity map)');
  perform zz.denied('select * from public.accounts', 'API cannot read accounts');
  perform zz.denied('select * from public.general_identities', 'API cannot read general_identities');
  perform zz.denied('select * from public.identity_ledger', 'API cannot read identity_ledger');
  perform zz.denied('select * from public.dm_participants', 'API cannot read dm_participants (alias map)');
  perform zz.denied('select * from public.blocks', 'API cannot read blocks');
  perform zz.denied('select * from public.reports', 'API cannot read reports');
  perform zz.denied('select * from public.admin_roles', 'API cannot read admin_roles');
  perform zz.denied('select * from public.group_identities', 'API cannot read group_identities directly');
  perform zz.denied('insert into public.group_messages(group_id,identity_id,body) values (gen_random_uuid(),gen_random_uuid(),''x'')', 'API cannot insert messages directly');
  perform zz.denied('update public.group_members set role=''admin''', 'API cannot self-promote');
  perform zz.denied('insert into public.admin_roles(account_id) values (auth.uid())', 'API cannot grant itself admin');
  perform zz.denied('select * from public._gen_username(auth.uid(), ''general'', null)', 'internal functions are not callable');

  -- ================= GROUP MESSAGING + RLS =================
  perform zz.become(a);
  msg1 := public.send_group_message(g1, 'Hello everyone', null, null, 'message');
  perform zz.become(b);
  msg2 := public.send_group_message(g1, 'Hi from B', null, msg1, 'message');
  perform zz.ok(true, 'members can send messages and replies');
  r := public.get_group_messages(g1);
  perform zz.ok(jsonb_array_length(r) = 2, 'member sees both messages');
  perform zz.ok((select x->>'username' from jsonb_array_elements(r) x where x->>'id' = msg2::text) = bname, 'message shows B''s group-specific username');
  perform zz.ok((select (x->'reply'->>'id')::uuid from jsonb_array_elements(r) x where x->>'id' = msg2::text) = msg1, 'reply preview is attached');
  perform zz.ok(not zz.leaks(r), 'message payload contains no account ids or general usernames');
  select count(*) into n from public.group_messages; perform zz.ok(n = 2, 'RLS: member can SELECT group messages');

  perform zz.become(e);
  select count(*) into n from public.group_messages; perform zz.ok(n = 0, 'RLS: non-member sees ZERO group messages');
  perform zz.denied(format('select public.get_group_messages(%L)', g1), 'non-member cannot fetch group messages via RPC');
  perform zz.denied(format('select public.send_group_message(%L, ''spam'')', g1), 'non-member cannot post');
  select count(*) into n from public.group_reactions; perform zz.ok(n = 0, 'RLS: non-member sees zero reactions');

  -- private group protection
  perform zz.denied(format('select public.join_group(%L)', gp), 'cannot join a private group directly');
  perform zz.denied(format('select public.get_group_info(%L)', gp), 'private group is invisible to outsiders');
  perform zz.ok((select count(*) from jsonb_array_elements(public.explore_groups(null, null, 'new')) x where x->>'id' = gp::text) = 0, 'private groups are not in Explore');
  perform zz.ok((select count(*) from jsonb_array_elements(public.explore_groups(null, null, 'new')) x where x->>'id' = g1::text) = 1, 'public groups are in Explore');
  perform zz.become(a);
  code := public.create_invite(gp, 24, 5, false);
  perform zz.become(e);
  perform zz.ok((public.preview_invite(code)->>'name') = 'Secret Circle', 'invite preview works');
  perform zz.ok((public.join_via_invite(code)->>'status') = 'active', 'invite link grants access to private group');
  perform zz.ok((public.get_group_info(gp)->>'name') = 'Secret Circle', 'now E can see the private group');
  perform zz.become(a);
  perform public.revoke_invite((select (x->>'id')::uuid from jsonb_array_elements(public.list_invites(gp)) x where x->>'code' = code));
  perform zz.become(c);
  perform zz.denied(format('select public.join_via_invite(%L)', code), 'revoked invite no longer works');
  perform zz.denied('select public.join_via_invite(''doesnotexist'')', 'invalid invite rejected');
  perform zz.become(a);
  code := public.create_invite(gp, -1, null, false);   -- already expired
  perform zz.become(c);
  perform zz.denied(format('select public.join_via_invite(%L)', code), 'expired invite rejected');

  -- approval flow
  perform zz.ok(public.join_group(ga) = 'pending', 'approval group puts requester in pending');
  perform zz.denied(format('select public.get_group_messages(%L)', ga), 'pending member cannot read messages');
  perform zz.become(a);
  r := public.list_join_requests(ga);
  perform zz.ok(jsonb_array_length(r) = 1 and not zz.leaks(r), 'admin sees pending request (no account ids)');
  perform public.resolve_join_request(ga, (r->0->>'identity_id')::uuid, true);
  perform zz.become(c);
  perform zz.ok((public.get_group_info(ga)->>'my_status') = 'active', 'approval grants access');
  perform zz.become(d);
  perform public.join_group(ga);
  perform zz.become(a);
  r := public.list_join_requests(ga);
  perform public.resolve_join_request(ga, (r->0->>'identity_id')::uuid, false);
  perform zz.become(d);
  perform zz.ok((public.get_group_info(ga)->>'my_status') is null, 'rejected request leaves no membership');

  -- permissions inside a group
  perform zz.become(b);
  perform zz.denied(format('select public.send_group_message(%L, ''announce'', null, null, ''announcement'')', g1), 'member cannot post announcements');
  perform zz.denied(format('select public.delete_group_message(%L)', msg1), 'member cannot delete others'' messages');
  perform zz.denied(format('select public.pin_group_message(%L, true)', msg1), 'member cannot pin');
  perform zz.denied(format('select public.update_group(%L,''Hacked'',null,null,''other'',''public'',''open'',null,''everyone'')', g1), 'member cannot edit group');
  perform zz.denied(format('select public.ban_member(%L, %L)', g1, ia1), 'member cannot ban');
  perform zz.denied(format('select public.edit_group_message(%L, ''edit'')', msg1), 'cannot edit someone else''s message');
  perform public.edit_group_message(msg2, 'Hi from B (edited)');
  perform zz.ok((select (x->>'edited_at') is not null from jsonb_array_elements(public.get_group_messages(g1, null, 50, array[msg2])) x), 'own message can be edited');
  perform public.react_group_message(msg1, '👍');
  perform zz.become(a);
  perform zz.ok((select (x->'reactions'->0->>'count')::int = 1 from jsonb_array_elements(public.get_group_messages(g1, null, 50, array[msg1])) x), 'reactions work');
  perform public.pin_group_message(msg1, true);
  perform zz.ok(jsonb_array_length(public.get_pinned_messages(g1)) = 1, 'admin can pin');
  perform public.send_group_message(g1, 'Welcome!', null, null, 'announcement');
  perform zz.ok(exists (select 1 from jsonb_array_elements(public.get_group_messages(g1)) x where x->>'kind' = 'announcement'), 'admin can post announcements');
  perform public.delete_group_message(msg2);
  perform zz.ok((select (x->>'deleted_at') is not null and x->>'body' is null from jsonb_array_elements(public.get_group_messages(g1, null, 50, array[msg2])) x), 'admin can delete a member''s message (body wiped)');
  perform zz.denied(format('select public.send_group_message(%L, ''Hello everyone'')', g1), 'duplicate message is rejected');

  -- polls
  poll_msg := public.create_poll(g1, 'Pizza or pasta?', array['Pizza','Pasta'], false, null);
  perform zz.ok(poll_msg is not null, 'poll created');
  r := public.get_group_messages(g1, null, 50, array[poll_msg]);
  poll := (r->0->'poll'->>'id')::uuid; opt1 := (r->0->'poll'->'options'->0->>'id')::uuid; opt2 := (r->0->'poll'->'options'->1->>'id')::uuid;
  perform zz.become(b);
  perform public.vote_poll(poll, opt1);
  r := public.vote_poll(poll, opt2);
  perform zz.ok((r->'options'->0->>'votes')::int = 0 and (r->'options'->1->>'votes')::int = 1, 'single-choice vote moves between options');
  perform zz.become(e);
  perform zz.denied(format('select public.vote_poll(%L, %L)', poll, opt1), 'non-member cannot vote');

  -- notifications
  perform zz.become(b);
  select count(*) into n from public.notifications; perform zz.ok(n > 0, 'B has notifications (new messages / announcement)');
  perform zz.denied('update public.notifications set title = ''x''', 'cannot edit notification content');
  update public.notifications set read = true; perform zz.ok(true, 'can mark own notifications read');
  perform zz.become(c);
  select count(*) into n from public.notifications where account_id <> auth.uid(); perform zz.ok(n = 0, 'RLS: users only see their own notifications');
  perform zz.ok(not zz.leaks((select jsonb_agg(to_jsonb(x) - 'account_id') from public.notifications x)), 'notification content leaks no account ids or general usernames');

  -- ================= ANONYMOUS DMs =================
  perform zz.become(b);
  r := public.send_dm_request(g1, ia1);
  perform zz.ok(r->>'state' = 'pending', 'B sends a DM request to A through shared group');
  perform zz.denied(format('select public.send_dm_request(%L, %L)', g2, ia1), 'cannot request someone through a group you don''t share');
  perform zz.become(e);
  perform zz.denied(format('select public.send_dm_request(%L, %L)', g1, ia1), 'stranger outside the group cannot DM request');
  perform zz.become(a);
  r := public.list_dm_requests();
  perform zz.ok(jsonb_array_length(r->'incoming') = 1, 'A sees the pending request');
  perform zz.ok((r->'incoming'->0->>'username') = bname, 'request shows B''s identity in the shared group only');
  perform zz.ok(not zz.leaks(r), 'request payload leaks nothing');
  req := (r->'incoming'->0->>'id')::uuid;
  conv := public.respond_dm_request(req, true);
  perform zz.ok(conv is not null, 'accepting creates a conversation');
  r := public.get_conversation(conv);
  perform zz.ok((r->>'my_alias') <> (public.get_group_info(g1)->'my_identity'->>'username'), 'A''s DM alias differs from A''s group identity');
  perform zz.ok((r->>'other_alias') <> bname and (r->>'other_alias') <> bgen, 'B''s DM alias differs from B''s group + general identity');
  -- private chats are end-to-end encrypted: nobody can send until BOTH have published a key
  perform public.set_dm_key(conv, repeat('A', 87));
  perform zz.denied(format('select public.send_dm(%L, %L)', conv, 'e2e1.' || repeat('p', 30)), 'cannot send until the other person has a key too');
  perform zz.become(b);
  perform public.set_dm_key(conv, repeat('B', 87));
  perform zz.become(a);
  perform public.send_dm(conv, 'e2e1.' || repeat('p', 30));
  perform zz.become(b);
  r := public.get_dm_messages(conv);
  perform zz.ok(jsonb_array_length(r) = 1 and (r->0->>'body') = 'e2e1.' || repeat('p', 30), 'B receives the (encrypted) DM');
  perform zz.ok(not zz.leaks(r), 'DM payload leaks nothing');
  perform public.send_dm(conv, 'e2e1.' || repeat('h', 30), null, (r->0->>'id')::uuid);
  perform public.react_dm_message((r->0->>'id')::uuid, '❤️');
  perform zz.become(c);
  select count(*) into n from public.dm_messages; perform zz.ok(n = 0, 'RLS: third party sees ZERO private messages');
  perform zz.denied(format('select public.get_dm_messages(%L)', conv), 'third party cannot fetch private messages');
  perform zz.denied(format('select public.send_dm(%L, ''intrude'')', conv), 'third party cannot send into a private chat');
  -- ================= END-TO-END ENCRYPTION =================
  perform zz.become(a);
  r := public.get_conversation(conv);
  perform zz.ok(r->>'my_key' is not null and r->>'other_key' is not null, 'both public keys are visible to the two participants');
  perform zz.ok(not zz.leaks(r), 'conversation payload with keys leaks no identity');
  perform zz.denied(format('select public.send_dm(%L, ''plain text'')', conv), 'plain text is refused in a private chat');
  perform zz.denied(format('select public.send_dm(%L, %L)', conv, 'e2e1.short'), 'malformed ciphertext is refused');
  perform zz.denied(format('select public.send_dm(%L, %L, %L)', conv, 'e2e1.' || repeat('p', 30), 'd/' || conv || '/x.jpg'), 'photos are refused in encrypted chats');
  perform zz.denied(format('select public.set_dm_key(%L, %L)', conv, repeat('Z', 87)), 'a key cannot be silently replaced');
  perform zz.denied(format('select public.set_dm_key(%L, %L)', conv, 'bad key!'), 'malformed public key refused');
  r := public.my_conversations();
  perform zz.ok(r->0->'last_message'->>'body' = '🔒 Encrypted message', 'conversation list never shows ciphertext');
  r := public.get_dm_messages(conv);
  perform zz.ok(exists (select 1 from jsonb_array_elements(r) x where x->'reply'->>'body' like 'e2e1.%'), 'reply quotes keep the whole ciphertext so the app can open them');
  perform zz.become(c);
  perform zz.denied(format('select public.set_dm_key(%L, %L)', conv, repeat('Y', 87)), 'third party cannot set a key');
  perform zz.become(b);
  rid := public.submit_report('dm_message', null, (select (x->>'id')::uuid from jsonb_array_elements(public.get_dm_messages(conv)) x where x->>'body' = 'e2e1.' || repeat('p', 30) limit 1),
                              conv, null, 'harassment', 'e2e', repeat('K', 43));
  perform zz.root();
  perform zz.ok((select snapshot->>'e2e_key' from public.reports where id = rid) = repeat('K', 43), 'report keeps the key the reporter attached');
  perform zz.ok((select snapshot->'context'->0->>'body' from public.reports where id = rid) like 'e2e1.%', 'report evidence is the stored ciphertext, not reporter-supplied text');
  perform zz.become(b);
  perform zz.denied(format('select public.submit_report(%L, null, null, %L, null, %L, null, %L)', 'conversation', conv, 'spam', 'not a key!'), 'malformed evidence key refused');
  perform public.set_dm_key(conv, repeat('N', 87), true);
  perform zz.become(a);
  perform zz.ok((public.get_conversation(conv)->>'other_key') = repeat('N', 87), 'partner sees the new key (security code changes)');
  perform zz.ok(exists (select 1 from public.notifications where type = 'dm_key_change'), 'partner is notified that the key changed');
  perform zz.become(c);
  -- decline path
  perform public.send_dm_request(g1, (select (x->>'identity_id')::uuid from jsonb_array_elements(public.list_group_members(g1)) x where (x->>'is_me')::boolean = false and x->>'username' = bname));
  perform zz.become(b);
  req := (select (x->>'id')::uuid from jsonb_array_elements(public.list_dm_requests()->'incoming') x limit 1);
  perform public.respond_dm_request(req, false);
  select count(*) into n from jsonb_array_elements(public.my_conversations()); perform zz.ok(n = 1, 'declined request created NO new conversation for B');
  perform zz.become(c);
  perform zz.ok(jsonb_array_length(public.my_conversations()) = 0, 'declined request created NO conversation for C');
  -- policy
  perform zz.become(d);
  perform public.join_group(g1);
  id_d := (public.get_group_info(g1)->'my_identity'->>'id')::uuid;
  perform public.update_settings('{"dm_policy":"nobody"}');
  perform zz.become(c);
  r := public.send_dm_request(g1, id_d);
  perform zz.ok(r->>'state' = 'unavailable', 'DM permission "nobody" is respected');
  perform zz.ok((public.get_identity_profile(g1, id_d)->>'dm_state') = 'unavailable', 'profile hides the chat button when DMs are off');

  -- ================= BLOCKING =================
  perform zz.become(a);
  perform public.block_identity('group', g1, ib1);
  perform zz.ok(jsonb_array_length(public.list_blocks()) = 1, 'A blocked B''s group identity');
  perform zz.ok(not exists (select 1 from jsonb_array_elements(public.get_group_messages(g1)) x where x->>'identity_id' = ib1::text), 'blocked identity''s messages hidden from blocker');
  select count(*) into n from public.group_messages where identity_id = ib1; perform zz.ok(n = 0, 'RLS hides blocked identity''s messages for blocker');
  perform zz.ok(jsonb_array_length(public.my_conversations()) = 0, 'blocking closes the private chat for the blocker');
  perform zz.become(b);
  perform zz.denied(format('select public.send_dm(%L, ''still there?'')', conv), 'blocked user cannot message into closed chat');
  r := public.send_dm_request(g1, ia1);
  perform zz.ok(r->>'state' = 'pending', 'blocked user gets a neutral response');
  perform zz.become(a);
  perform zz.ok(jsonb_array_length(public.list_dm_requests()->'incoming') = 0, 'but A never sees a request from the blocked user');
  perform public.unblock((select (x->>'id')::uuid from jsonb_array_elements(public.list_blocks()) x limit 1));
  perform zz.ok(jsonb_array_length(public.list_blocks()) = 0, 'unblock works');

  -- ================= REPORTS + PLATFORM ADMIN =================
  perform zz.become(c);
  rid := public.submit_report('group_message', g1, msg2, null, null, 'harassment', 'rude');
  perform zz.ok(rid is not null, 'user can report a group message');
  perform zz.ok((public.my_reports()->0->>'status') = 'pending', 'reporter can see report status');
  perform zz.become(a);
  perform zz.denied('select public.admin_stats()', 'GROUP admin cannot use platform admin API');
  perform zz.denied('select public.admin_search_accounts(''a@'')', 'group admin cannot search accounts');
  perform zz.become(b);
  perform zz.denied(format('select public.admin_get_report(%L)', rid), 'ordinary user cannot read reports');
  perform zz.become(m);
  r := public.admin_stats();
  perform zz.ok((r->>'pending_reports')::int = 2 and (r->>'total_users')::int = 7, 'platform admin sees dashboard stats');
  r := public.admin_get_report(rid);
  perform zz.ok((r->'reported'->>'email') = 'b@t.io', 'platform admin can identify the account behind the reported username');
  perform zz.root();
  perform zz.ok(exists (select 1 from public.audit_logs where action = 'reveal_reported_account'), 'identity reveal is audited');
  perform zz.become(m);
  perform zz.ok(not (r::text like '%' || c::text || '%'), 'reporter identity is not exposed to admins');
  perform public.admin_take_action(b, 'warn', 'Please be kind', null, rid);
  perform public.admin_take_action(b, 'suspend', 'Repeated harassment', 24, rid);
  perform zz.denied(format('select public.admin_take_action(%L, ''ban'', ''x'')', m), 'admin cannot moderate self');
  perform zz.denied(format('select public.admin_take_action(%L, ''ban'', '''')', b), 'reason is mandatory');

  -- suspension enforced on backend
  perform zz.become(b);
  perform zz.ok((public.my_account()->>'status') = 'suspended', 'suspended user can still read their status');
  perform zz.denied(format('select public.send_group_message(%L, ''let me in'')', g1), 'suspended user cannot post');
  perform zz.denied(format('select public.get_group_messages(%L)', g1), 'suspended user cannot read via RPC');
  perform zz.denied('select public.my_groups()', 'suspended user cannot list groups');
  select count(*) into n from public.group_messages; perform zz.ok(n = 0, 'RLS: suspended user sees zero messages');
  select count(*) into n from public.notifications; perform zz.ok(n = 0, 'RLS: suspended user sees zero notifications');
  perform zz.denied(format('select public.join_group(%L)', g2), 'suspended user cannot join groups');
  perform zz.denied('select public.delete_my_account()', 'suspended user cannot escape by deleting the account');
  perform zz.root();
  update public.accounts set status_until = now() - interval '1 minute' where id = b;
  perform zz.become(b);
  perform zz.ok((public.my_account()->>'status') = 'active', 'suspension expires automatically');
  perform zz.root();
  perform zz.become(m);
  perform public.admin_take_action(b, 'restrict', 'cool down', 2, rid);
  perform zz.become(b);
  perform zz.ok(jsonb_array_length(public.get_group_messages(g1)) > 0, 'restricted user can still read');
  perform zz.denied(format('select public.send_group_message(%L, ''restricted post'')', g1), 'restricted user cannot post');
  perform zz.become(m);
  perform public.admin_remove_content(rid, 'violates rules');
  perform public.admin_resolve_report(rid, 'resolved', 'Warned and restricted', 'action_taken');
  perform public.admin_take_action(b, 'reinstate', 'Appeal accepted', null, null);
  perform zz.root();
  perform zz.ok((select count(*) from public.moderation_actions) >= 6, 'moderation log recorded actions');
  perform zz.ok((select count(*) from public.moderation_actions where admin_label = 'admin@t.io' and reason is not null) >= 6, 'log has administrator + reason');
  perform zz.become(c);
  perform zz.ok((public.my_reports()->0->>'outcome') = 'action_taken', 'reporter can see report outcome');
  perform zz.become(b);
  perform zz.ok((public.my_account()->>'status') = 'active', 'reinstated user is active again');
  perform public.send_group_message(g1, 'I am back');

  -- permanent ban survives deletion + re-registration
  perform zz.become(m);
  perform public.admin_take_action(d, 'ban', 'Spam network', null, null);
  perform zz.root();
  delete from auth.users where id = d;
  insert into auth.users(id, email) values (d, 'D@T.io');
  perform zz.ok((select status from public.accounts where id = d) = 'banned', 'banned e-mail cannot re-register as a fresh account');
  perform zz.root();

  -- ================= RATE LIMIT + DELETION =================
  perform zz.become(f);
  perform public.join_group(g1);
  ok_count := 0;
  for i in 1..40 loop
    begin perform public.send_group_message(g1, 'flood ' || i); ok_count := ok_count + 1;
    exception when others then null; end;
  end loop;
  perform zz.ok(ok_count = 30, 'rate limit stops message floods (' || ok_count || ' of 40 allowed)');

  perform zz.become(e);
  perform public.join_group(g1);
  msg3 := public.send_group_message(g1, 'my last words');
  perform public.delete_my_account();
  perform zz.root();
  perform zz.ok(not exists (select 1 from auth.users where id = e), 'account deletion removes the auth user');
  perform zz.ok(not exists (select 1 from public.group_members where account_id = e), 'account deletion removes identity mappings');
  perform zz.ok(exists (select 1 from public.group_messages where id = msg3), 'messages remain, now unattributable');
  perform zz.ok(not exists (select 1 from public.identity_ledger where account_id = e), 'ledger entries removed');

  raise notice '';
  raise notice '=========  ALL TESTS PASSED  =========';
end $$;

rollback;
