-- UNSAID . tests/post_dm_tests.sql  (after 14_post_dm.sql; rolls back)
begin;
create schema zz; grant usage on schema zz to authenticated, anon;
create function zz.become(u uuid) returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claims', json_build_object('sub', u, 'role','authenticated')::text, true); set local role authenticated; end $$;
create function zz.root() returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claims','',true); end $$;
create function zz.denied(stmt text, must_contain text, msg text) returns void language plpgsql as $$
declare e text; begin begin execute stmt; exception when others then e := sqlerrm; end;
  if e is null then raise exception 'FAIL (no error): %', msg; end if;
  if position(must_contain in e) = 0 then raise exception 'FAIL (wrong error "%"): %', e, msg; end if;
  raise notice 'ok    % [%]', msg, e; end $$;
create function zz.ok(c boolean, msg text) returns void language plpgsql as $$ begin if c is not true then raise exception 'FAIL: %', msg; end if; raise notice 'ok    %', msg; end $$;
grant execute on all functions in schema zz to authenticated, anon;
do $$
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid(); d uuid := gen_random_uuid();
  u1 uuid := gen_random_uuid(); u2 uuid := gen_random_uuid(); u3 uuid := gen_random_uuid(); u4 uuid := gen_random_uuid(); u5 uuid := gen_random_uuid(); u6 uuid := gen_random_uuid(); rq uuid := gen_random_uuid();
  g uuid; ia uuid; p1 uuid; p2 uuid; pc uuid; cm uuid; r jsonb; rid uuid; conv uuid; i int; pu uuid[]; ids uuid[];
begin
  insert into auth.users(id, email) values (a,'a@t.io'),(b,'b@t.io'),(c,'c@t.io'),(d,'d@t.io'),(u1,'u1@t.io'),(u2,'u2@t.io'),(u3,'u3@t.io'),(u4,'u4@t.io'),(u5,'u5@t.io'),(u6,'u6@t.io'),(rq,'rq@t.io');
  -- post switch: off by default, writer controls it
  perform zz.become(a);
  p1 := public.create_post('A post about something hard.');
  perform zz.ok(not (public.get_post(p1)->>'allow_dm')::boolean, 'private messages are OFF by default');
  p2 := public.create_post('This one allows messages.', null, null, false, true);
  perform zz.ok((public.get_post(p2)->>'allow_dm')::boolean and not (public.get_post(p1)->>'allow_dm')::boolean, 'ON for one post does not turn it on for another');
  perform zz.become(b);
  perform zz.denied(format('select public.request_dm_via_post(%L)', p1), 'not available', 'no request when messages are off');
  perform zz.denied(format('select public.set_post_dm(%L, true)', p1), 'Not found', 'only the writer can switch it');
  -- request from a post
  r := public.request_dm_via_post(p2); perform zz.ok(r->>'state' = 'pending', 'request from a post is sent');
  perform zz.become(a); r := public.list_dm_requests();
  perform zz.ok(jsonb_array_length(r->'incoming') = 1 and r->'incoming'->0->>'context' = 'Request from your post', 'writer sees "Request from your post"');
  perform zz.ok(r->'incoming'->0->>'post_excerpt' like 'This one allows%', 'writer sees which post prompted it');
  perform zz.ok(not (r->'incoming'->0 ? 'from_account') and not (r->'incoming'->0 ? 'account_id'), 'no account id in the request');
  rid := (r->'incoming'->0->>'id')::uuid;
  conv := public.respond_dm_request(rid, true);
  perform zz.ok(conv is not null, 'accepting opens a normal private conversation');
  perform zz.root();
  perform zz.ok(not exists (select 1 from public.dm_aliases al where al.conversation_id = conv and al.username in (select alias from public.post_aliases where account_id in (a, b))), 'the chat uses brand-new names, none of the public post names');
  -- decline
  perform zz.become(c); perform public.request_dm_via_post(p2);
  perform zz.become(a); r := public.list_dm_requests(); rid := (r->'incoming'->0->>'id')::uuid; perform public.respond_dm_request(rid, false);
  perform zz.ok(jsonb_array_length(public.list_dm_requests()->'incoming') = 0, 'declined request leaves the list');
  -- turning it off stops NEW requests
  perform public.set_post_dm(p2, false);
  perform zz.become(d); perform zz.denied(format('select public.request_dm_via_post(%L)', p2), 'not available', 'writer can switch it off later');
  -- comments: the commenter decides
  perform zz.become(b); cm := public.add_comment(p1, 'I have been there.');
  perform zz.become(c); perform zz.denied(format('select public.request_dm_via_comment(%L)', cm), 'not available', 'comment messages are off by default');
  perform zz.become(a); perform public.add_comment(p1, 'Thank you.'); perform public.set_comment_dm(p1, true);
  perform zz.ok(not coalesce((select (x->>'allow_dm')::boolean from jsonb_array_elements(public.list_comments(p1)) x where x->>'body' = 'I have been there.'), false), 'the writer cannot turn messaging on for someone else''s comment');
  perform zz.become(d); perform zz.denied(format('select public.set_comment_dm(%L, true)', p2), 'Write a comment', 'cannot set it without a comment in that thread'); perform zz.become(a);
  perform zz.become(b); perform public.set_comment_dm(p1, true);
  perform zz.ok((public.my_thread_dm(p1)), 'commenter can switch their own on');
  perform zz.become(c); r := public.request_dm_via_comment(cm); perform zz.ok(r->>'state' = 'pending', 'request from a comment is sent');
  perform zz.become(b); r := public.list_dm_requests(); perform zz.ok(r->'incoming'->0->>'context' = 'Request from your comment', 'commenter sees "Request from your comment"');
  -- block from a request: later requests are silently dropped
  rid := (r->'incoming'->0->>'id')::uuid; perform public.block_dm_requester(rid);
  perform zz.ok(jsonb_array_length(public.list_dm_requests()->'incoming') = 0, 'blocked request is gone');
  perform zz.become(c); r := public.request_dm_via_comment(cm); perform zz.ok(r->>'state' = 'pending', 'a blocked person is told nothing');
  perform zz.become(b); perform zz.ok(jsonb_array_length(public.list_dm_requests()->'incoming') = 0, 'and nothing reaches the blocker');
  perform public.set_comment_dm(p1, false);
  perform zz.become(d); perform zz.denied(format('select public.request_dm_via_comment(%L)', cm), 'not available', 'commenter can switch it off');
  -- people who turned all requests off
  perform zz.root(); update public.account_settings set dm_policy = 'nobody' where account_id = a;
  perform zz.become(a); perform public.set_post_dm(p2, true);
  perform zz.become(d); r := public.request_dm_via_post(p2); perform zz.ok(r->>'state' = 'unavailable', '"nobody can message me" is respected');
  perform zz.root(); update public.account_settings set dm_policy = 'everyone' where account_id = a;
  -- ONE shared limit across Messages/groups, posts and comments
  pu := array[u1,u2,u3,u4]; 
  for i in 1..4 loop
    perform zz.become(pu[i]); ids[i] := public.create_post('Open post ' || i, null, null, false, true);
    if i > 2 then perform public.add_comment(ids[i], 'comment ' || i); perform public.set_comment_dm(ids[i], true); end if;
  end loop;
  perform zz.become(u5); g := public.create_group('Limit room','d',null,'general','public','open',null);
  perform zz.become(rq); perform public.join_group(g);
  perform zz.become(u5); ia := (public.get_group_info(g)->'my_identity'->>'id')::uuid;
  perform zz.become(rq);
  perform public.request_dm_via_post(ids[1]); perform public.request_dm_via_post(ids[2]);
  perform public.request_dm_via_comment((select (x->>'id')::uuid from jsonb_array_elements(public.list_comments(ids[3])) x limit 1));
  perform public.request_dm_via_comment((select (x->>'id')::uuid from jsonb_array_elements(public.list_comments(ids[4])) x limit 1));
  perform public.send_dm_request(g, ia);
  perform zz.become(u6); perform public.create_post('Another open post', null, null, false, true);
  perform zz.become(rq);
  perform zz.denied(format('select public.request_dm_via_post(%L)', (select (x->>'id')::uuid from jsonb_array_elements(public.list_feed()) x where x->>'body' = 'Another open post')), 'up to 5 new private chats', '6th request from a post is refused: the limit is shared');
  perform zz.root(); perform zz.ok((select count(*) from public.rate_events where account_id = rq and action = 'dm_request') = 5, 'posts, comments and groups all counted on ONE counter');
  perform zz.become(u6); perform public.join_group(g);
  perform zz.become(u6); ia := (public.get_group_info(g)->'my_identity'->>'id')::uuid;
  perform zz.become(rq); perform zz.denied(format('select public.send_dm_request(%L, %L)', g, ia), 'up to 5 new private chats', 'a group request is refused too: no way around the shared limit');
exception when others then raise;
end $$;
rollback;
