-- UNSAID . tests/push_tests.sql  (after 11_push.sql; rolls back)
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
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); ep text := 'https://fcm.googleapis.com/fcm/send/abc123def456ghi789jkl012mno345'; p text := repeat('P', 87); au text := repeat('A', 22); i int;
begin
  insert into auth.users(id, email) values (a, 'a@t.io'), (b, 'b@t.io');
  perform zz.become(a);
  perform public.save_push_subscription(ep, p, au);
  perform zz.ok((public.my_push_state(ep)->>'this_device')::boolean and (public.my_push_state(ep)->>'devices')::int = 1, 'a device can be registered');
  perform public.save_push_subscription(ep, p, au);
  perform zz.ok((public.my_push_state()->>'devices')::int = 1, 'registering the same device twice keeps one row');
  perform zz.ok(public._push_endpoint_ok('https://web.push.apple.com/QWxs') and public._push_endpoint_ok('https://updates.push.services.mozilla.com/wpush/v2/xyz') and public._push_endpoint_ok('https://wns2-par02p.notify.windows.com/w/?token=abc'), 'Apple, Mozilla and Microsoft push services are accepted');
  perform zz.denied(format('select public.save_push_subscription(%L, %L, %L)', 'https://evil.example.com/hook', p, au), 'not supported', 'an arbitrary address is refused (no server-side request to addresses of choice)');
  perform zz.denied(format('select public.save_push_subscription(%L, %L, %L)', 'http://fcm.googleapis.com/fcm/send/abc123def456ghi789jkl012mno345', p, au), 'not supported', 'plain http refused');
  perform zz.denied(format('select public.save_push_subscription(%L, %L, %L)', 'https://fcm.googleapis.com.evil.com/fcm/send/abc123def456ghi789jkl012mno', p, au), 'not supported', 'look-alike host refused');
  perform zz.denied(format('select public.save_push_subscription(%L, %L, %L)', 'https://fcm.googleapis.com/fcm/send/zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz', 'bad', au), 'violates check', 'malformed keys refused');
  perform zz.denied('select count(*) from public.push_subscriptions', 'permission denied', 'the table cannot be read directly');
  perform zz.become(b);
  perform zz.ok(not (public.my_push_state(ep)->>'this_device')::boolean, 'another account does not see my device');
  perform public.delete_push_subscription(ep);
  perform zz.become(a); perform zz.ok((public.my_push_state(ep)->>'this_device')::boolean, 'another account cannot delete my device');
  -- shared phone: the next person who signs in takes over the address
  perform zz.become(b); perform public.save_push_subscription(ep, p, au);
  perform zz.ok((public.my_push_state(ep)->>'this_device')::boolean, 'a shared phone moves to the account that is signed in');
  perform zz.become(a); perform zz.ok(not (public.my_push_state(ep)->>'this_device')::boolean, '... and the first account no longer gets its pushes');
  -- cap
  for i in 1..7 loop perform public.save_push_subscription('https://fcm.googleapis.com/fcm/send/device' || lpad(i::text, 30, '0'), p, au); end loop;
  perform zz.ok((public.my_push_state()->>'devices')::int = 5, 'at most 5 devices per account');
  perform zz.root(); select endpoint into ep from public.push_subscriptions where account_id = a limit 1; perform zz.become(a);
  perform public.delete_push_subscription(ep);
  perform zz.ok((public.my_push_state()->>'devices')::int = 4, 'a device can be removed');
  reset role; set local role anon;
  perform zz.denied('select public.my_push_state()', 'permission denied', 'signed-out visitors cannot use it');
  raise notice '=========  PUSH TESTS PASSED  =========';
end $$;
rollback;
