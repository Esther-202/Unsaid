-- =====================================================================
-- UNSAID . tests/alerts_tests.sql
-- Checks grouped Alerts: one card per chat/group with a running count, cleared when the chat is opened.
-- Run after 01-05, 07a-07c and 09_alerts.sql. Rolls back.
-- =====================================================================
begin;
create schema zz; grant usage on schema zz to authenticated;
create function zz.become(u uuid) returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claims', json_build_object('sub', u, 'role','authenticated')::text, true); set local role authenticated; end $$;
create function zz.root() returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claims','',true); end $$;
create function zz.denied(stmt text, must_contain text, msg text) returns void language plpgsql as $$
declare e text; begin
  begin execute stmt; exception when others then e := sqlerrm; end;
  if e is null then raise exception 'FAIL (no error): %', msg; end if;
  if position(must_contain in e) = 0 then raise exception 'FAIL (wrong error "%"): %', e, msg; end if;
  raise notice 'ok    % [%]', msg, e; end $$;
create function zz.ok(c boolean, msg text) returns void language plpgsql as $$ begin if c is not true then raise exception 'FAIL: %', msg; end if; raise notice 'ok    %', msg; end $$;
grant execute on all functions in schema zz to authenticated;
do $$
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid(); g uuid; m1 uuid; m2 uuid; conv uuid; req uuid; ia uuid; r jsonb; n int; cnt int; bd text; i int;
        e2e boolean := to_regprocedure('public.set_dm_key(uuid,text,boolean)') is not null;
  ct text := case when to_regprocedure('public.set_dm_key(uuid,text,boolean)') is not null then 'e2e1.' || repeat('x', 30) else 'hello' end;
begin
  insert into auth.users(id, email) values (a, 'a@t.io'), (b, 'b@t.io'), (c, 'c@t.io');
  perform zz.become(a); g := public.create_group('Alerts room','d',null,'general','public','open',null);
  perform zz.become(b); perform public.join_group(g);
  perform zz.become(c); perform public.join_group(g);
  perform zz.become(a); m1 := public.send_group_message(g, 'a says hi', null, null, 'message');

  -- ===== group messages roll into ONE card =====
  perform zz.become(b); for i in 1..5 loop perform public.send_group_message(g, 'b message ' || i, null, null, 'message'); end loop;
  perform zz.root();
  select count(*), max((data->>'count')::int), max(body) into n, cnt, bd from public.notifications where account_id = a and type = 'group_message' and coalesce(data->>'cleared','') <> 'true';
  perform zz.ok(n = 1 and cnt = 5 and bd = '5 new messages', 'five messages from one person = ONE card saying "5 new messages"');
  perform zz.become(c); perform public.send_group_message(g, 'c message', null, null, 'message');
  perform zz.root();
  select count(*), max((data->>'count')::int) into n, cnt from public.notifications where account_id = a and type = 'group_message' and coalesce(data->>'cleared','') <> 'true';
  perform zz.ok(n = 1 and cnt = 6, 'a second sender joins the SAME card (6 new messages), no duplicate card');

  -- ===== replies and reactions roll up per group =====
  perform zz.become(b); perform public.send_group_message(g, 'reply 1', null, m1, 'message'); perform public.send_group_message(g, 'reply 2', null, m1, 'message');
  perform zz.become(c); perform public.send_group_message(g, 'reply 3', null, m1, 'message');
  perform zz.root();
  select count(*), max((data->>'count')::int), max(body) into n, cnt, bd from public.notifications where account_id = a and type = 'reply' and coalesce(data->>'cleared','') <> 'true';
  perform zz.ok(n = 1 and cnt = 3 and bd = '3 new replies', 'three replies = ONE card "3 new replies"');
  perform zz.become(b); perform public.react_group_message(m1, '👍'); perform zz.become(c); perform public.react_group_message(m1, '❤️');
  perform zz.root();
  select count(*), max((data->>'count')::int), max(body) into n, cnt, bd from public.notifications where account_id = a and type = 'reaction' and coalesce(data->>'cleared','') <> 'true';
  perform zz.ok(n = 1 and cnt = 2 and bd = '2 new reactions', 'two reactions = ONE card "2 new reactions"');
  perform zz.ok((select link from public.notifications where account_id = a and type = 'reply' and coalesce(data->>'cleared','') <> 'true') like '#/g/' || g || '?m=%', 'reply card links to the newest reply');

  -- ===== private chat =====
  perform zz.become(a); ia := (public.get_group_info(g)->'my_identity'->>'id')::uuid;
  perform zz.become(b); perform public.send_dm_request(g, ia);
  perform zz.become(a);
  select (x->>'id')::uuid into req from jsonb_array_elements(public.list_dm_requests()->'incoming') x limit 1;
  conv := public.respond_dm_request(req, true);
  if e2e then perform public.set_dm_key(conv, repeat('A', 87)); perform zz.become(b); perform public.set_dm_key(conv, repeat('B', 87)); end if;
  perform zz.become(b); for i in 1..3 loop perform public.send_dm(conv, ct || i); end loop;
  perform zz.root();
  select count(*), max((data->>'count')::int), max(body) into n, cnt, bd from public.notifications where account_id = a and type = 'dm_message' and coalesce(data->>'cleared','') <> 'true';
  perform zz.ok(n = 1 and cnt = 3 and bd = '3 new messages', 'three private messages = ONE card "3 new messages"');
  perform zz.ok((select title from public.notifications where account_id = a and type = 'dm_message') like 'Private message from %', 'private card shows the sender''s chat name');
  perform zz.ok((select (data->>'count')::int from public.notifications where account_id = a and type = 'dm_message') = 3, 'count stored for the badge');

  -- ===== other people cannot clear my cards =====
  perform zz.become(c); perform public.mark_group_read(g);
  perform zz.root();
  select count(*) into n from public.notifications where account_id = a and coalesce(data->>'cleared','') <> 'true' and type in ('group_message','reply','reaction','dm_message');
  perform zz.ok(n = 4, 'someone else opening the group does not clear MY cards');

  -- ===== opening the chat clears the card =====
  perform zz.become(a); perform public.mark_group_read(g);
  perform zz.root();
  select count(*) into n from public.notifications where account_id = a and coalesce(data->>'cleared','') <> 'true' and type in ('group_message','reply','reaction');
  perform zz.ok(n = 0, 'opening the group clears its message, reply and reaction cards');
  select count(*) into n from public.notifications where account_id = a and coalesce(data->>'cleared','') <> 'true' and type = 'dm_message';
  perform zz.ok(n = 1, 'the private chat card is untouched by opening the group');
  perform zz.become(a); perform public.mark_dm_read(conv);
  perform zz.root();
  select count(*) into n from public.notifications where account_id = a and coalesce(data->>'cleared','') <> 'true' and type = 'dm_message';
  perform zz.ok(n = 0, 'opening the private chat clears its card');
  perform zz.become(a);
  perform zz.ok((public.unread_counts()->>'notifications')::int = 0 or (select count(*) from public.notifications where account_id = a and not read) = (public.unread_counts()->>'notifications')::int, 'bell count matches unread cards');

  -- ===== after clearing, new messages start a fresh card at 1 =====
  perform zz.become(b); perform public.send_group_message(g, 'fresh', null, null, 'message');
  perform zz.root();
  select count(*), max((data->>'count')::int) into n, cnt from public.notifications where account_id = a and type = 'group_message' and not read and coalesce(data->>'cleared','') <> 'true';
  perform zz.ok(n = 1 and cnt = 1, 'a new message after reading starts a fresh card (1 new message)');
  raise notice '=========  ALERTS TESTS PASSED  =========';
end $$;
rollback;
