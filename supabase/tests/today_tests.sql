-- UNSAID . tests/today_tests.sql  (after 12_today.sql; rolls back)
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
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid(); d uuid := gen_random_uuid(); g uuid; ia uuid; req uuid; conv uuid; aid uuid; lid uuid; r jsonb; i int; ct text := 'e2e1.' || repeat('x', 30); ab uuid; aa uuid; ba uuid;
begin
  insert into auth.users(id, email) values (a,'a@t.io'),(b,'b@t.io'),(c,'c@t.io'),(d,'d@t.io');
  perform zz.become(a); g := public.create_group('Today room','d',null,'general','public','open',null);
  perform zz.become(b); perform public.join_group(g);
  perform zz.become(c); perform public.join_group(g);
  perform zz.become(d); perform public.join_group(g);
  perform zz.denied('select count(*) from public.daily_answers', 'permission denied', 'answers table closed');
  perform zz.denied('select count(*) from public.letters', 'permission denied', 'letters table closed');
  perform zz.denied('select count(*) from public.daily_moods', 'permission denied', 'moods table closed');
  -- answers
  perform zz.become(a); aid := public.answer_today('Coffee and quiet.');
  perform public.answer_today('Coffee, quiet, and rain.');
  r := public.list_answers();
  perform zz.ok(jsonb_array_length(r) = 1 and r->0->>'body' = 'Coffee, quiet, and rain.' and (r->0->>'is_mine')::boolean, 'one answer per day, editable');
  perform zz.ok(not (r->0 ? 'account_id'), 'answers carry no account id');
  perform zz.denied($q$select public.answer_today('   ')$q$, 'check', 'empty answer refused');
  perform zz.denied(format('select public.answer_today(%L)', repeat('x', 281)), 'check', 'over 280 chars refused');
  perform zz.become(b); perform public.answer_today('Sleep.');
  perform zz.become(c);
  perform public.react_daily('answer', aid, 'main'); perform public.react_daily('answer', aid, '🔥'); perform public.react_daily('answer', aid, '😂');
  perform zz.denied(format('select public.react_daily(%L,%L,%L)', 'answer', aid, '<b>'), 'Invalid reaction', 'markup is not an emoji');
  perform zz.denied(format('select public.react_daily(%L,%L,%L)', 'answer', aid, 'abc'), 'Invalid reaction', 'letters are not an emoji');
  perform zz.become(d); perform public.react_daily('answer', aid, 'main');
  perform zz.become(a);
  r := public.list_answers();
  perform zz.ok(r->0->>'body' = 'Coffee, quiet, and rain.' and (r->0->>'main_count')::int = 2, 'most "me too" first; count is 2');
  perform zz.denied(format('select public.react_daily(%L,%L,%L)', 'answer', aid, 'main'), 'your own', 'no "me too" on your own post');
  perform public.react_daily('answer', aid, '🔥');
  perform zz.ok(jsonb_array_length(public.list_answers()->0->'reactions') = 2, 'free emoji reactions are counted');
  perform zz.become(c); perform public.react_daily('answer', aid, 'main');
  perform zz.ok(not (public.list_answers()->0->>'main_mine')::boolean and (public.list_answers()->0->>'main_count')::int = 1, 'tapping again removes my reaction');
  perform zz.denied('select public.list_answers(current_date - 30)', 'Invalid day', 'only the last 2 weeks can be read');
  -- reports hide at 3
  perform zz.become(b); perform public.flag_daily('answer', aid);
  perform zz.become(c); perform public.flag_daily('answer', aid);
  perform zz.ok(exists (select 1 from jsonb_array_elements(public.list_answers()) x where x->>'body' like 'Coffee%'), 'two reports do not hide');
  perform zz.become(d); perform public.flag_daily('answer', aid); perform public.flag_daily('answer', aid);
  perform zz.ok(not exists (select 1 from jsonb_array_elements(public.list_answers()) x where x->>'body' like 'Coffee%'), 'three different people hide it');
  perform zz.become(a); perform zz.denied(format('select public.flag_daily(%L,%L)', 'answer', aid), 'own post', 'no self-report');
  perform zz.denied(format('select public.admin_list_daily_flagged()'), 'Not found', 'moderation list is admin only');
  -- mood
  perform zz.become(a); r := public.set_mood(3); perform zz.ok((r->>'total')::int = 1 and (r->>'mine')::int = 3, 'mood saved');
  r := public.set_mood(5); perform zz.ok((r->>'total')::int = 1 and (r->>'mine')::int = 5, 'mood can be changed, still one per day');
  perform zz.become(b); r := public.set_mood(5);
  perform zz.ok((r->>'total')::int = 2 and (r->'counts'->>'5')::int = 2 and not (r ? 'accounts'), 'only totals are shared');
  perform zz.denied('select public.set_mood(7)', 'Invalid mood', 'mood must be 1-6');
  -- letters
  perform zz.become(a);
  perform zz.denied($q$select public.write_letter('too short')$q$, 'check', 'a letter needs 20+ characters');
  lid := public.write_letter('I never said thank you, and I should have, a long time ago.', 'my teacher');
  r := public.list_letters();
  perform zz.ok(jsonb_array_length(r) = 1 and r->0->>'to_label' = 'my teacher' and not (r->0 ? 'account_id'), 'letter listed anonymously');
  perform public.write_letter('Second letter that is also long enough to count.'); perform public.write_letter('Third letter that is also long enough to count.');
  perform zz.denied($q$select public.write_letter('Fourth letter that is also long enough to count.')$q$, 'up to 3 letters', '3 letters a day');
  perform zz.become(b); perform public.react_daily('letter', lid, 'main'); perform public.react_daily('letter', lid, '🥹');
  perform zz.become(a); perform zz.ok((select (x->>'main_count')::int from jsonb_array_elements(public.list_letters('top')) x where x->>'id' = lid::text) = 1, 'I felt this counted');
  perform public.delete_my_letter(lid);
  perform zz.ok(not exists (select 1 from jsonb_array_elements(public.list_letters()) x where x->>'id' = lid::text), 'author can delete a letter');
  perform zz.become(b); perform public.delete_my_letter((select (x->>'id')::uuid from jsonb_array_elements(public.list_letters()) x limit 1));
  perform zz.ok(jsonb_array_length(public.list_letters()) = 2, 'others cannot delete my letters');
  -- personal streak
  perform zz.become(a); r := public.today_state();
  perform zz.ok((r->'streak'->>'current')::int = 1 and (r->'streak'->>'done_today')::boolean, 'today counts: streak 1');
  perform zz.root();
  insert into public.daily_activity(account_id, day) select a, public._today() - n from generate_series(1,4) n;
  insert into public.daily_activity(account_id, day) values (a, public._today() - 10), (a, public._today() - 11), (a, public._today() - 12), (a, public._today() - 13);
  perform zz.become(a); r := public.today_state();
  perform zz.ok((r->'streak'->>'current')::int = 5 and (r->'streak'->>'best')::int = 5, 'streak counts 5 consecutive days (today + 4)');
  perform zz.root(); delete from public.daily_activity where account_id = a and day = public._today();
  perform zz.become(a); r := public.today_state();
  perform zz.ok((r->'streak'->>'current')::int = 4 and not (r->'streak'->>'done_today')::boolean, 'streak stays alive until the day ends (4, not done today)');
  perform zz.root(); delete from public.daily_activity where account_id = a and day = public._today() - 1;
  perform zz.become(a); r := public.today_state();
  perform zz.ok((r->'streak'->>'current')::int = 0 and (r->'streak'->>'best')::int = 4, 'a missed day resets current to 0; best kept (4)');
  -- chat streak
  perform zz.become(a); perform public.upload_prekeys((select jsonb_agg(jsonb_build_object('idx', k, 'pub', 'A' || lpad(k::text, 86, 'x'))) from generate_series(0,2) k));
  perform zz.become(b); perform public.upload_prekeys((select jsonb_agg(jsonb_build_object('idx', k, 'pub', 'B' || lpad(k::text, 86, 'x'))) from generate_series(0,2) k));
  perform zz.become(a); ia := (public.get_group_info(g)->'my_identity'->>'id')::uuid;
  perform zz.become(b); perform public.send_dm_request(g, ia);
  perform zz.become(a); select (x->>'id')::uuid into req from jsonb_array_elements(public.list_dm_requests()->'incoming') x limit 1;
  conv := public.respond_dm_request(req, true);
  perform zz.ok((public.chat_streak(conv)->>'current')::int = 0, 'new chat: no streak');
  perform public.send_dm(conv, ct || '1');
  perform zz.ok(not (public.chat_streak(conv)->>'both_today')::boolean and (public.chat_streak(conv)->>'me_today')::boolean, 'only me today: not yet');
  perform zz.become(b); perform public.send_dm(conv, ct || '2');
  perform zz.ok((public.chat_streak(conv)->>'current')::int = 1 and (public.chat_streak(conv)->>'both_today')::boolean, 'both wrote today: streak 1');
  perform zz.root();
  insert into public.dm_messages(conversation_id, alias_id, body, created_at)
    select conv, alias_id, ct || 'old', now() - make_interval(days => n) from public.dm_participants, generate_series(1,2) n where conversation_id = conv;
  perform zz.become(a); perform zz.ok((public.chat_streak(conv)->>'current')::int = 3, 'three days in a row: streak 3');
  perform zz.root(); delete from public.dm_messages where conversation_id = conv and (created_at at time zone 'utc')::date = public._today() - 1 and alias_id = (select alias_id from public.dm_participants where conversation_id = conv and account_id = b);
  perform zz.become(a); perform zz.ok((public.chat_streak(conv)->>'current')::int = 1, 'a day where only one wrote breaks the run (1)');
  perform zz.become(c); perform zz.denied(format('select public.chat_streak(%L)', conv), 'not found', 'strangers cannot read a chat streak');
end $$;
rollback;
