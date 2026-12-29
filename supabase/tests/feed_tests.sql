-- UNSAID . tests/feed_tests.sql  (after 13_feed.sql; rolls back)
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
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid(); d uuid := gen_random_uuid(); p1 uuid; p2 uuid; p3 uuid; cm uuid; r jsonb; ca text; cb text;
begin
  insert into auth.users(id, email) values (a,'a@t.io'),(b,'b@t.io'),(c,'c@t.io'),(d,'d@t.io');
  perform zz.become(a);
  perform zz.denied('select count(*) from public.posts', 'permission denied', 'posts table closed');
  perform zz.denied('select count(*) from public.post_comments', 'permission denied', 'comments table closed');
  perform zz.denied('select count(*) from public.post_aliases', 'permission denied', 'aliases table closed');
  perform zz.become(a);
  p1 := public.create_post('I wish people said what they mean.', 'relationships', 'venting', false);
  p2 := public.create_post('How do you know when to let a friendship go?', 'friendship', 'advice', false);
  p3 := public.create_post('Optional everything.');
  r := public.list_feed();
  perform zz.ok(jsonb_array_length(r) = 3, 'feed lists my 3 posts');
  perform zz.ok((select count(distinct x->>'alias') from jsonb_array_elements(r) x) = 3, 'each post has its own random name');
  perform zz.ok(not (r->0 ? 'account_id') and (r->0->>'is_mine')::boolean, 'no account id exposed; I can tell mine');
  perform zz.ok((select x->>'category' is null and x->>'intent' is null from jsonb_array_elements(r) x where x->>'body' = 'Optional everything.'), 'category and venting/advice are optional');
  perform zz.denied($q$select public.create_post('x', 'bogus')$q$, 'check', 'unknown category refused');
  perform zz.denied($q$select public.create_post('x', null, 'bogus')$q$, 'check', 'unknown intent refused');
  perform zz.denied($q$select public.create_post('   ')$q$, 'check', 'empty post refused');
  perform zz.denied(format('select public.create_post(%L)', repeat('x', 1001)), 'check', '1000 char limit');
  perform zz.ok(jsonb_array_length(public.list_feed('friendship')) = 1, 'category filter works');
  -- others
  perform zz.become(b); r := public.list_feed();
  perform zz.ok(jsonb_array_length(r) = 3 and not (r->0->>'is_mine')::boolean, 'others see the posts, none marked mine');
  perform public.react_daily('post', p1, 'main'); perform public.react_daily('post', p1, '🥹');
  perform zz.ok((public.get_post(p1)->>'main_count')::int = 1 and (public.get_post(p1)->>'main_mine')::boolean, '"Me too" counted');
  perform zz.become(a); perform zz.denied(format('select public.react_daily(%L,%L,%L)', 'post', p1, 'main'), 'your own', 'no "me too" on my own post');
  -- comments and thread aliases
  perform zz.become(b); cm := public.add_comment(p1, 'Same here.'); perform public.add_comment(p1, 'Really, same.');
  perform zz.become(c); perform public.add_comment(p1, 'Hugs.');
  perform zz.become(a); perform public.add_comment(p1, 'Thank you all.');
  r := public.list_comments(p1);
  perform zz.ok(jsonb_array_length(r) = 4, '4 comments');
  perform zz.ok(r->0->>'alias' = r->1->>'alias', 'one person keeps one name inside a post');
  perform zz.ok((select count(distinct x->>'alias') from jsonb_array_elements(r) x) = 3, 'three people, three different names');
  perform zz.ok((r->3->>'is_author')::boolean and not (r->0->>'is_author')::boolean, 'only the writer is marked Author');
  perform zz.ok(not (r->0 ? 'account_id'), 'comments carry no account id');
  perform zz.ok((public.get_post(p1)->>'comments')::int = 4, 'comment count on the post');
  perform zz.become(b); perform public.add_comment(p2, 'Depends.');
  perform zz.root(); perform zz.ok((select alias from public.post_aliases where post_id = p1 and account_id = b) <> (select alias from public.post_aliases where post_id = p2 and account_id = b), 'a person gets a different name on a different post');
  perform zz.ok((select alias from public.post_aliases where post_id = p1 and account_id = a) = (select alias from public.posts where id = p1), 'the author comments under the post name');
  -- edit / delete
  perform zz.become(b); perform zz.denied(format('select public.edit_post(%L, %L)', p1, 'hacked'), 'Not found', 'others cannot edit my post');
  perform zz.become(a); perform public.edit_post(p3, 'Edited text.'); perform zz.ok((public.get_post(p3)->>'edited')::boolean and public.get_post(p3)->>'body' = 'Edited text.', 'author can edit; marked edited');
  perform zz.become(b); perform public.delete_my_post(p3);
  perform zz.ok(jsonb_array_length(public.list_feed()) = 3, 'others cannot delete my post');
  perform zz.become(a); perform public.delete_my_post(p3); perform zz.ok(jsonb_array_length(public.list_feed()) = 2, 'author can delete');
  perform zz.become(b); perform public.delete_my_comment(cm); perform zz.ok(jsonb_array_length(public.list_comments(p1)) = 3, 'a commenter can delete their comment');
  -- fade
  perform zz.become(a); p3 := public.create_post('This will fade.', null, null, true);
  perform zz.ok(jsonb_array_length(public.list_feed()) = 3, 'fading post visible now');
  perform zz.root(); update public.posts set expires_at = now() - interval '1 minute' where id = p3;
  perform zz.become(a); perform zz.ok(jsonb_array_length(public.list_feed()) = 2, 'faded post leaves the feed');
  perform zz.denied(format('select public.get_post(%L)', p3), 'no longer available', 'faded post cannot be opened');
  perform zz.denied(format('select public.add_comment(%L, %L)', p3, 'hi'), 'no longer available', 'cannot comment on a faded post');
  -- reports
  perform zz.become(b); perform public.flag_daily('post', p2); perform zz.become(c); perform public.flag_daily('post', p2);
  perform zz.ok(jsonb_array_length(public.list_feed()) = 2, 'two reports do not hide a post');
  perform zz.become(d); perform public.flag_daily('post', p2);
  perform zz.ok(jsonb_array_length(public.list_feed()) = 1, 'three reports hide it');
  perform zz.denied(format('select public.list_comments(%L)', p2), 'no longer available', 'hidden post comments are closed');
  perform zz.become(a); perform zz.denied(format('select public.flag_daily(%L,%L)', 'post', p1), 'own post', 'no self-report');
  perform zz.become(c); perform zz.denied(format('select public.admin_list_daily_flagged()'), 'Not found', 'moderation list is admin only');
  -- comment reports
  perform zz.become(a); cm := public.add_comment(p1, 'rude comment');
  perform zz.become(b); perform public.flag_daily('comment', cm); perform zz.become(c); perform public.flag_daily('comment', cm); perform zz.become(d); perform public.flag_daily('comment', cm);
  perform zz.ok(not exists (select 1 from jsonb_array_elements(public.list_comments(p1)) x where x->>'body' = 'rude comment'), 'three reports hide a comment');
  -- limits
  perform zz.become(a);
  perform zz.denied($q$select public.create_post('p'||n) from generate_series(1,12) n$q$, 'posting a lot', 'hourly post limit');
end $$;
rollback;
