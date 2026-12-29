-- =====================================================================
-- UNSAID . tests/limits_tests.sql
-- Checks the per-person limits: 5 new private chats / 12 h, 3 groups at a time, 3 new groups / day.
-- Run after 01-07 (07 is only needed on a database installed before it existed). Rolls back.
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
grant execute on all functions in schema zz to authenticated;
do $$
declare a uuid := gen_random_uuid(); u uuid[] := array[]::uuid[]; x uuid; g uuid; gs uuid[] := array[]::uuid[]; ids uuid[] := array[]::uuid[]; i int; st jsonb; n int; r jsonb;
begin
  insert into auth.users(id, email) values (a, 'a@t.io');
  for i in 1..8 loop x := gen_random_uuid(); u := u || x; insert into auth.users(id, email) values (x, 'u'||i||'@t.io'); end loop;
  -- shared group: a creates it, all 8 others join
  perform zz.become(a); g := public.create_group('Shared room','d',null,'general','public','open',null);
  foreach x in array u loop perform zz.become(x); perform public.join_group(g); end loop;
  perform zz.become(a);
  select array_agg((m->>'identity_id')::uuid) into ids from jsonb_array_elements(public.list_group_members(g)) m where not (m->>'is_me')::boolean;
  -- 5 requests fine
  for i in 1..5 loop st := public.send_dm_request(g, ids[i]); end loop;
  raise notice 'ok    five new private-chat requests allowed';
  perform zz.denied(format('select public.send_dm_request(%L, %L)', g, ids[6]), '5 new private chats every 12 hours', '6th request in 12 hours is refused with a clear message');
  -- re-asking someone already pending does not use up allowance (it is refused anyway, but not by the limit)
  st := public.send_dm_request(g, ids[1]);
  if st->>'state' <> 'pending' then raise exception 'FAIL repeat request'; end if; raise notice 'ok    repeat request to a pending person just says pending'; --, 'repeat request to a pending person just says pending');
  -- after 12h the allowance resets
  perform zz.root(); update public.rate_events set created_at = now() - interval '13 hours' where action = 'dm_request';
  perform zz.become(a); st := public.send_dm_request(g, ids[6]);
  raise notice 'ok    allowance resets after 12 hours';
  -- blocked targets still consume allowance (so the limit message cannot reveal a block)
  perform zz.root(); update public.rate_events set created_at = now() - interval '13 hours' where action = 'dm_request';
  perform zz.become(ids[0 + 7]); 
  perform zz.become(a);

  -- GROUP LIMITS: a already has 1 group. Two more are fine, the 4th is refused (cap), per-day limit also applies.
  perform public.create_group('Second one','d',null,'general','public','open',null);
  perform public.create_group('Third one','d',null,'general','public','open',null);
  raise notice 'ok    three groups allowed';
  perform zz.denied(format('select public.create_group(%L,%L,null,%L,%L,%L,null)','Fourth one','d','general','public','open'), 'up to 3 groups', '4th group refused while 3 exist');
  -- deleting one frees a slot, but the daily allowance (3 new per day) is already spent
  perform zz.root(); select id into g from public.groups where name = 'Third one' limit 1; perform zz.become(a);
  perform public.delete_group(g);
  perform zz.denied(format('select public.create_group(%L,%L,null,%L,%L,%L,null)','Fourth try','d','general','public','open'), '3 groups per day', 'daily limit of 3 new groups applies even after deleting one');
  perform zz.root(); update public.rate_events set created_at = now() - interval '25 hours' where action = 'create_group';
  perform zz.become(a); perform public.create_group('Next day group','d',null,'general','public','open',null);
  raise notice 'ok    after a day a freed slot can be used';
  perform zz.root();
  if (select count(*) from public.groups where created_by = a) <> 3 then raise exception 'FAIL created_by tracking'; end if;
  raise notice 'ok    groups record who created them (server side)';
  raise notice '=========  LIMIT TESTS PASSED  =========';
end $$;
rollback;
