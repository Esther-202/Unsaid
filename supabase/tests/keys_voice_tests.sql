-- =====================================================================
-- UNSAID . tests/keys_voice_tests.sql
-- Pre-made keys (send while the other person is offline), key backup, permission-based voice notes.
-- Run after 01-05, 07a-07c, 08, 09 and 10_keys_voice.sql. Rolls back.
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
create function zz.pk(tag text, i int) returns text language sql as $$ select tag || lpad(i::text, 86, 'x') $$;
create function zz.keys(tag text, n int, from_idx int default 0) returns jsonb language sql as $$ select jsonb_agg(jsonb_build_object('idx', i, 'pub', zz.pk(tag, i))) from generate_series(from_idx, from_idx + n - 1) i $$;
grant execute on all functions in schema zz to authenticated;
do $$
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid(); d uuid := gen_random_uuid(); g uuid; conv uuid; conv2 uuid; conv3 uuid; req uuid; ia uuid; ic uuid;
        r jsonb; n int; mid uuid; vid uuid; p text; st jsonb; rid uuid; snap jsonb; ct text := 'e2e1.' || repeat('x', 30);
begin
  insert into auth.users(id, email) values (a, 'a@t.io'), (b, 'b@t.io'), (c, 'c@t.io'), (d, 'd@t.io');
  perform zz.become(a); g := public.create_group('Keys room','d',null,'general','public','open',null);
  perform zz.become(b); perform public.join_group(g);
  perform zz.become(c); perform public.join_group(g);
  perform zz.become(a); ia := (public.get_group_info(g)->'my_identity'->>'id')::uuid;
  perform zz.become(c); ic := (public.get_group_info(g)->'my_identity'->>'id')::uuid;

  -- ===== pre-made keys =====
  perform zz.become(a); st := public.my_key_state();
  perform zz.ok((st->>'has_seed')::boolean = false and (st->>'unused')::int = 0 and (st->>'next_idx')::int = 0, 'a new account has no seed yet');
  perform public.upload_prekeys(zz.keys('A', 5));
  st := public.my_key_state();
  perform zz.ok((st->>'has_seed')::boolean and (st->>'unused')::int = 5 and (st->>'next_idx')::int = 5, 'after upload: 5 unused pre-made keys, next index 5');
  perform public.upload_prekeys(zz.keys('A', 5));
  perform zz.ok(public.my_key_state()->>'first_pub' = zz.pk('A', 0), 'key state carries a fingerprint of the seed (first pre-made key)');
  perform zz.ok((public.my_key_state()->>'unused')::int = 5, 're-uploading the same keys changes nothing');
  perform zz.denied($q$select public.upload_prekeys('[{"idx":9,"pub":"short"}]'::jsonb)$q$, 'Invalid keys', 'a malformed public key is refused');
  perform zz.denied($q$select public.upload_prekeys('{"a":1}'::jsonb)$q$, 'Invalid keys', 'keys must be an array');
  perform zz.denied('select public.upload_prekeys(zz.keys(''Z'', 101))', 'Invalid keys', 'at most 100 keys per upload');
  perform zz.denied('select count(*) from public.dm_prekeys', 'permission denied', 'the prekey table cannot be read directly');
  perform zz.denied('select count(*) from public.key_backups', 'permission denied', 'the backup table cannot be read directly');
  perform zz.become(b); perform public.upload_prekeys(zz.keys('B', 5));
  perform zz.become(c);   -- c is an OLD-style user: no pre-made keys

  -- b asks a; a accepts while b is offline; both get a pre-made key and sending works at once
  perform zz.become(b); perform public.send_dm_request(g, ia);
  perform zz.become(a);
  select (x->>'id')::uuid into req from jsonb_array_elements(public.list_dm_requests()->'incoming') x limit 1;
  conv := public.respond_dm_request(req, true);
  r := public.get_conversation(conv);
  perform zz.ok(r->>'my_key' = zz.pk('A', 0) and (r->>'my_prekey_idx')::int = 0 and r->>'other_key' = zz.pk('B', 0), 'a new chat gets each person''s next pre-made key (a: #0, b: #0)');
  perform zz.ok((public.my_key_state()->>'unused')::int = 4, 'the pre-made key is used up (4 left)');
  mid := public.send_dm(conv, ct || '1');
  perform zz.ok(mid is not null, 'a can send immediately, while b has not opened the chat');
  perform zz.become(b); r := public.get_conversation(conv);
  perform zz.ok(r->>'my_key' = zz.pk('B', 0) and (r->>'my_prekey_idx')::int = 0, 'b sees which pre-made key is theirs');
  perform zz.ok(public.send_dm(conv, ct || '2') is not null, 'b can reply right away');

  -- c (no pre-made keys) is requested by b: key stays empty until the app makes one
  perform zz.become(b); perform public.send_dm_request(g, ic);
  perform zz.become(c);
  select (x->>'id')::uuid into req from jsonb_array_elements(public.list_dm_requests()->'incoming') x limit 1;
  conv2 := public.respond_dm_request(req, true);
  r := public.get_conversation(conv2);
  perform zz.ok(r->>'my_key' is null and r->>'my_prekey_idx' is null, 'someone without pre-made keys: key empty (fallback)');
  perform zz.ok(public.convs_needing_key() ? conv2::text, 'convs_needing_key lists that chat so the app can make a key from the seed');
  perform zz.denied(format('select public.send_dm(%L, %L)', conv2, ct), 'waiting for the other person', 'sending is blocked until both keys exist (fallback still safe)');
  perform public.set_dm_key(conv2, zz.pk('C', 1));
  perform zz.ok(not (public.convs_needing_key() ? conv2::text), 'after the app publishes the key the chat is no longer listed');
  perform zz.ok((public.get_conversation(conv2)->>'my_prekey_idx') is null, 'a key made from the seed has no pre-made index');

  -- replacing a key forgets the pre-made index and notifies the other person
  perform zz.become(a); perform public.set_dm_key(conv, zz.pk('N', 1), true);
  perform zz.ok((public.get_conversation(conv)->>'my_prekey_idx') is null and public.get_conversation(conv)->>'my_key' = zz.pk('N', 1), 'start fresh replaces the key and clears the pre-made index');
  perform zz.denied(format('select public.set_dm_key(%L, %L)', conv, zz.pk('M', 1)), 'already has a key', 'a second key cannot silently replace the first');
  perform zz.root();
  perform zz.ok(exists (select 1 from public.notifications where type = 'dm_key_change' and account_id = (select account_id from public.dm_participants where conversation_id = conv and account_id <> a)), 'the other person is told the security code changed');

  -- a reset deletes the old pre-made keys (new seed on a new device)
  perform zz.become(a); perform public.upload_prekeys(zz.keys('R', 3), true);
  st := public.my_key_state();
  perform zz.ok((st->>'unused')::int = 3 and (st->>'next_idx')::int = 3, 'reset replaces the stack with the new seed''s keys');
  perform public.upload_prekeys(zz.keys('Q', 100, 10)); perform public.upload_prekeys(zz.keys('Y', 90, 200));
  perform zz.denied('select public.upload_prekeys(zz.keys(''X'', 10, 400))', 'Too many unused keys', 'the stack of unused keys is capped (200)');

  -- ===== key backup =====
  perform zz.become(a);
  perform zz.ok(public.get_key_backup() is null and (public.my_key_state()->>'has_backup')::boolean = false, 'no backup yet');
  perform public.save_key_backup('passphrase', repeat('s', 22), 600000, repeat('b', 80));
  r := public.get_key_backup();
  perform zz.ok(r->>'kind' = 'passphrase' and (r->>'iters')::int = 600000 and r->>'blob' = repeat('b', 80), 'backup saved and returned to its owner');
  perform zz.ok((public.my_key_state()->>'has_backup')::boolean and public.my_key_state()->>'backup_kind' = 'passphrase', 'key state shows the backup');
  perform public.save_key_backup('recovery', repeat('t', 22), 600000, repeat('c', 80));
  perform zz.ok(public.get_key_backup()->>'kind' = 'recovery' and public.get_key_backup()->>'blob' = repeat('c', 80), 'saving again replaces the backup (one per person)');
  perform public.save_key_backup('account', repeat('u', 22), 600000, repeat('d', 80));
  perform zz.ok(public.get_key_backup()->>'kind' = 'account' and public.my_key_state()->>'backup_kind' = 'account', 'an automatic account-password backup is accepted');
  perform zz.denied(format('select public.save_key_backup(%L, %L, 600000, %L)', 'other', repeat('s', 22), repeat('b', 80)), 'Invalid backup', 'unknown backup kind refused');
  perform zz.denied(format('select public.save_key_backup(%L, %L, 10, %L)', 'passphrase', repeat('s', 22), repeat('b', 80)), 'violates check constraint', 'too few key-stretching rounds refused');
  perform zz.denied(format('select public.save_key_backup(%L, %L, 600000, %L)', 'passphrase', 'bad salt!', repeat('b', 80)), 'violates check constraint', 'malformed salt refused');
  perform zz.become(b);
  perform zz.ok(public.get_key_backup() is null, 'someone else cannot read my backup');
  perform zz.become(a); perform public.delete_key_backup();
  perform zz.ok(public.get_key_backup() is null, 'backup can be deleted');

  -- ===== voice notes: permission based =====
  perform zz.become(a); perform public.upload_prekeys(zz.keys('V', 3), true);   -- fresh stack, irrelevant here
  perform zz.become(a); r := public.get_conversation(conv);
  perform zz.ok(r->>'voice_state' = 'off', 'voice notes are OFF by default');
  p := 'd/' || conv || '/' || gen_random_uuid() || '.bin';
  perform zz.denied(format('select public.send_dm_voice(%L, %L)', conv, p), 'not turned on', 'cannot send a voice note before permission');
  perform public.request_dm_voice(conv);
  r := public.get_conversation(conv);
  perform zz.ok(r->>'voice_state' = 'requested' and (r->>'voice_by_me')::boolean, 'a asks to use voice notes');
  perform zz.denied(format('select public.respond_dm_voice(%L, true)', conv), 'no voice note request', 'the person who asked cannot approve their own request');
  perform zz.denied(format('select public.send_dm_voice(%L, %L)', conv, p), 'not turned on', 'still cannot send until the other person accepts');
  perform zz.root();
  perform zz.ok(exists (select 1 from public.notifications where type = 'dm_voice' and title = 'Voice notes requested' and account_id = (select account_id from public.dm_participants where conversation_id = conv and account_id <> a)), 'the other person gets a notification');
  perform zz.become(b);
  r := public.get_conversation(conv);
  perform zz.ok(r->>'voice_state' = 'requested' and not (r->>'voice_by_me')::boolean, 'b sees the request');
  perform public.respond_dm_voice(conv, false);
  perform zz.ok(public.get_conversation(conv)->>'voice_state' = 'off', 'b can decline: stays off');
  perform zz.denied(format('select public.respond_dm_voice(%L, true)', conv), 'no voice note request', 'nothing to answer after declining');
  perform zz.become(a); perform public.request_dm_voice(conv); perform zz.become(b); perform public.respond_dm_voice(conv, true);
  perform zz.ok(public.get_conversation(conv)->>'voice_state' = 'on', 'b accepts: voice notes are ON');

  -- sending
  perform zz.become(a);
  perform zz.denied(format('select public.send_dm_voice(%L, %L)', conv, 'd/' || conv2 || '/' || gen_random_uuid() || '.bin'), 'Invalid voice note', 'path must belong to THIS conversation');
  perform zz.denied(format('select public.send_dm_voice(%L, %L)', conv, 'x/../etc.bin'), 'Invalid voice note', 'odd path refused');
  vid := public.send_dm_voice(conv, p);
  perform zz.ok(vid is not null, 'a sends a voice note');
  r := public.get_dm_messages(conv);
  perform zz.ok(exists (select 1 from jsonb_array_elements(r) x where x->>'voice_path' = p and x->>'body' is null), 'the message list carries the voice file path (no text)');
  perform zz.root(); update public.dm_messages set created_at = now() + interval '1 hour' where id = vid; perform zz.become(a);
  perform zz.ok(exists (select 1 from jsonb_array_elements(public.my_conversations()) x where x->'last_message'->>'body' = '🎤 Voice message'), 'the chat list shows "🎤 Voice message"');
  perform zz.become(b);
  perform zz.ok((select count(*) from public.notifications where account_id = b and type = 'dm_message' and coalesce(data->>'cleared','') <> 'true') = 1, 'b gets one grouped message alert');
  mid := public.send_dm_voice(conv, 'd/' || conv || '/' || gen_random_uuid() || '.bin', vid);
  perform zz.ok(mid is not null, 'b can reply to a voice note with a voice note');
  perform zz.ok(exists (select 1 from jsonb_array_elements(public.get_dm_messages(conv)) x where x->>'id' = mid::text and (x->'reply'->>'has_voice')::boolean), 'reply preview knows it is a voice note');

  -- non-participants
  perform zz.become(c);
  perform zz.denied(format('select public.request_dm_voice(%L)', conv), 'not found', 'a stranger cannot request voice notes');
  perform zz.denied(format('select public.send_dm_voice(%L, %L)', conv, p), 'not found', 'a stranger cannot send a voice note');
  perform zz.denied(format('select public.disable_dm_voice(%L)', conv), 'not found', 'a stranger cannot switch voice notes off');
  perform zz.ok(not public.dm_voice_access(p, false), 'storage: a stranger cannot read the audio file');
  perform zz.ok(not public.dm_voice_access(p, true), 'storage: a stranger cannot upload into this chat');
  perform zz.become(a);
  perform zz.ok(public.dm_voice_access(p, false) and public.dm_voice_access(p, true), 'storage: a participant can read and upload while voice is on');
  perform zz.ok(not public.dm_voice_access('d/' || conv || '/not-a-uuid.bin', false), 'storage: odd file names are not allowed');

  -- turn off: either person, old notes stay playable
  perform public.disable_dm_voice(conv);
  perform zz.ok(public.get_conversation(conv)->>'voice_state' = 'off', 'either person can switch voice notes off');
  perform zz.denied(format('select public.send_dm_voice(%L, %L)', conv, 'd/' || conv || '/' || gen_random_uuid() || '.bin'), 'not turned on', 'sending stops once off');
  perform zz.ok(not public.dm_voice_access('d/' || conv || '/' || gen_random_uuid() || '.bin', true), 'storage: uploads stop once off');
  perform zz.ok(exists (select 1 from jsonb_array_elements(public.get_dm_messages(conv)) x where x->>'voice_path' = p), 'old voice notes are still there');
  perform zz.root();
  perform zz.ok(exists (select 1 from public.notifications where type = 'dm_voice' and title = 'Voice notes turned off'), 'the other person is told voice notes were turned off');

  -- both ask at once: becomes on
  perform zz.become(a); perform public.request_dm_voice(conv); perform zz.become(b); perform public.request_dm_voice(conv);
  perform zz.ok(public.get_conversation(conv)->>'voice_state' = 'on', 'if both ask, voice notes turn on');

  -- delete clears the file path
  perform zz.become(a); perform public.delete_dm_message(vid);
  perform zz.ok(exists (select 1 from jsonb_array_elements(public.get_dm_messages(conv)) x where x->>'id' = vid::text and x->>'voice_path' is null and x->>'deleted_at' is not null), 'deleting a voice note removes its file reference');

  -- voice needs keys
  perform zz.become(c);
  perform zz.denied(format('select public.request_dm_voice(%L)', conv2) || '; select public.respond_dm_voice(' || quote_literal(conv2) || ', true)', 'no voice note request', 'sanity: no self-approval');

  -- limit
  perform zz.become(a);
  begin
    for n in 1..25 loop perform public.send_dm_voice(conv, 'd/' || conv || '/' || gen_random_uuid() || '.bin'); end loop;
    raise exception 'FAIL: voice rate limit missing';
  exception when sqlstate 'P0429' then raise notice 'ok    voice notes are rate limited (20 per hour)'; end;

  -- ===== reports: the voice file is part of the evidence =====
  perform zz.become(a);
  rid := public.submit_report('dm_message', null, mid, conv, null, 'harassment', 'x', repeat('K', 43));
  perform zz.root();
  select snapshot into snap from public.reports where id = rid;
  perform zz.ok(exists (select 1 from jsonb_array_elements(snap->'context') x where x->>'voice_path' is not null), 'report snapshot keeps the voice file path');
  perform zz.ok(snap->>'conversation_id' = conv::text, 'report snapshot keeps the conversation id');
  raise notice '=========  KEYS + VOICE TESTS PASSED  =========';
end $$;
rollback;
