-- =====================================================================
-- UNSAID  ·  10_keys_voice.sql   (run AFTER 08_e2ee.sql and 09_alerts.sql)
--   1. Master-seed keys: each person's app makes ONE secret seed on first launch
--      and uploads a stack of one-time PUBLIC keys ("pre-made locks"). When a
--      private chat starts, the other person's next unused lock is assigned to
--      it, so the first message can be sent while they are offline.
--   2. Key backup: the seed, encrypted in the browser with a passphrase or
--      recovery code, stored here as an opaque blob. We cannot read it.
--   3. Voice notes in private chats: permission based (request -> accept),
--      end-to-end encrypted audio files in a private storage bucket.
-- Safe to run more than once.
-- =====================================================================

-- 1. tables --------------------------------------------------------------
create table if not exists public.dm_prekeys (
  account_id uuid not null references public.accounts(id) on delete cascade,
  idx        int  not null check (idx between 0 and 1000000),
  pub        text not null check (pub ~ '^[A-Za-z0-9_-]{80,120}$'),
  used       boolean not null default false,
  primary key (account_id, idx)
);
alter table public.dm_prekeys enable row level security;       -- no policy, no grant: reachable only through the functions below
revoke all on public.dm_prekeys from anon, authenticated;

create table if not exists public.key_backups (
  account_id uuid primary key references public.accounts(id) on delete cascade,
  kind       text not null,
  salt       text not null check (salt ~ '^[A-Za-z0-9_-]{16,64}$'),
  iters      int  not null check (iters between 100000 and 5000000),
  blob       text not null check (blob ~ '^[A-Za-z0-9_-]{40,200}$'),
  updated_at timestamptz not null default now()
);
do $$ declare c record; begin    -- 'account' = locked with the account password (automatic); 'passphrase' / 'recovery' = chosen by the person
  for c in select conname from pg_constraint where conrelid = 'public.key_backups'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%kind%' and conname <> 'key_backups_kind_chk' loop
    execute format('alter table public.key_backups drop constraint %I', c.conname);
  end loop;
  if not exists (select 1 from pg_constraint where conname = 'key_backups_kind_chk') then
    alter table public.key_backups add constraint key_backups_kind_chk check (kind in ('passphrase','recovery','account'));
  end if;
end $$;
alter table public.key_backups enable row level security;
revoke all on public.key_backups from anon, authenticated;

alter table public.dm_participants add column if not exists prekey_idx int;
alter table public.dm_conversations add column if not exists voice_state text not null default 'off';
alter table public.dm_conversations add column if not exists voice_requested_by uuid;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'dm_conversations_voice_chk') then
    alter table public.dm_conversations add constraint dm_conversations_voice_chk check (voice_state in ('off','requested','on'));
  end if;
end $$;
alter table public.dm_messages add column if not exists voice_path text;
do $$ declare c record; begin
  for c in select conname from pg_constraint where conrelid = 'public.dm_messages'::regclass and contype = 'c'
            and pg_get_constraintdef(oid) ilike '%image_path IS NOT NULL%' and conname <> 'dm_messages_content_chk' loop
    execute format('alter table public.dm_messages drop constraint %I', c.conname);
  end loop;
  if not exists (select 1 from pg_constraint where conname = 'dm_messages_content_chk') then
    alter table public.dm_messages add constraint dm_messages_content_chk
      check (deleted_at is not null or char_length(coalesce(btrim(body), '')) > 0 or image_path is not null or voice_path is not null);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'dm_messages_voice_path_chk') then
    alter table public.dm_messages add constraint dm_messages_voice_path_chk
      check (voice_path is null or voice_path ~ '^d/[0-9a-f-]{36}/[0-9a-f-]{36}\.bin$');
  end if;
end $$;

-- 2. pre-made public keys ----------------------------------------------
create or replace function public.upload_prekeys(p_keys jsonb, p_reset boolean default false) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare k jsonb; n int := 0;
begin
  perform public._assert_ok();
  perform public._rl_check('prekeys', 30, 3600);
  if jsonb_typeof(p_keys) <> 'array' or jsonb_array_length(p_keys) > 100 then raise exception 'Invalid keys.'; end if;
  if p_reset then delete from public.dm_prekeys where account_id = auth.uid(); end if;
  if (select count(*) from public.dm_prekeys where account_id = auth.uid() and not used) + jsonb_array_length(p_keys) > 200 then
    raise exception 'Too many unused keys.';
  end if;
  for k in select * from jsonb_array_elements(p_keys) loop
    if jsonb_typeof(k->'idx') <> 'number' or (k->>'idx') !~ '^[0-9]{1,7}$' or coalesce(k->>'pub','') !~ '^[A-Za-z0-9_-]{80,120}$' then raise exception 'Invalid keys.'; end if;
    insert into public.dm_prekeys(account_id, idx, pub) values (auth.uid(), (k->>'idx')::int, k->>'pub') on conflict do nothing;
  end loop;
end $$;

create or replace function public.my_key_state() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare kb public.key_backups;
begin
  perform public._assert_ok();
  select * into kb from public.key_backups where account_id = auth.uid();
  return jsonb_build_object(
    'has_seed', exists (select 1 from public.dm_prekeys where account_id = auth.uid()) or kb.account_id is not null,
    'unused', (select count(*) from public.dm_prekeys where account_id = auth.uid() and not used),
    'next_idx', coalesce((select max(idx) + 1 from public.dm_prekeys where account_id = auth.uid()), 0),
    'first_pub', (select pub from public.dm_prekeys where account_id = auth.uid() order by idx limit 1),   -- lets a device check its seed is the account's seed
    'has_backup', kb.account_id is not null, 'backup_kind', kb.kind, 'backup_at', kb.updated_at);
end $$;

-- conversations where I have no public key yet (the app makes one for each, from the seed)
create or replace function public.convs_needing_key() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((select jsonb_agg(conversation_id) from public.dm_participants
                    where account_id = auth.uid() and deleted_at is null and public_key is null), '[]'::jsonb);
end $$;

-- hands the person's next unused pre-made key to a new conversation
create or replace function public._assign_prekey(p_conv uuid, p_account uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.dm_prekeys;
begin
  select * into r from public.dm_prekeys where account_id = p_account and not used order by idx limit 1 for update skip locked;
  if not found then return; end if;
  update public.dm_prekeys set used = true where account_id = p_account and idx = r.idx;
  update public.dm_participants set public_key = r.pub, prekey_idx = r.idx where conversation_id = p_conv and account_id = p_account and public_key is null;
end $$;

create or replace function public.respond_dm_request(p_request uuid, p_accept boolean) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.dm_requests; conv uuid; a1 uuid; a2 uuid;
begin
  perform public._assert_can_post();
  select * into r from public.dm_requests where id = p_request and to_account = auth.uid() and status = 'pending';
  if not found then raise exception 'Request not found.'; end if;
  if not p_accept then
    update public.dm_requests set status = 'declined', responded_at = now() where id = p_request;
    return null;   -- a declined request never creates a conversation
  end if;
  if public._is_blocked_pair(r.from_account, r.to_account) then
    update public.dm_requests set status = 'declined', responded_at = now() where id = p_request;
    raise exception 'This request is no longer available.';
  end if;
  conv := public._existing_conversation(r.from_account, r.to_account);
  if conv is null then
    insert into public.dm_conversations default values returning id into conv;
    insert into public.dm_aliases(conversation_id, username) values (conv, public._gen_username(r.from_account, 'dm', conv)) returning id into a1;
    insert into public.dm_aliases(conversation_id, username) values (conv, public._gen_username(r.to_account, 'dm', conv)) returning id into a2;
    insert into public.dm_participants(conversation_id, account_id, alias_id) values (conv, r.from_account, a1), (conv, r.to_account, a2);
    perform public._assign_prekey(conv, r.from_account);   -- so the first message can be sent while the requester is offline
    perform public._assign_prekey(conv, r.to_account);
  end if;
  update public.dm_requests set status = 'accepted', conversation_id = conv, responded_at = now() where id = p_request;
  perform public._push(r.from_account, 'dm_accept', 'Private chat request accepted', 'Your private conversation is ready.', '#/messages/' || conv);
  return conv;
end $$;

-- publish my public key (replacing one also forgets which pre-made key it was)
create or replace function public.set_dm_key(p_conv uuid, p_key text, p_replace boolean default false) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare me public.dm_participants; op public.dm_participants;
begin
  perform public._assert_ok();
  perform public._rl_check('dm_key', 60, 3600);
  if p_key is null or p_key !~ '^[A-Za-z0-9_-]{80,120}$' then raise exception 'Invalid key.'; end if;
  select * into me from public.dm_participants where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null;
  if not found then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  if me.public_key is not null then
    if me.public_key = p_key then return; end if;
    if not p_replace then raise exception 'This chat already has a key on another device.'; end if;
  end if;
  update public.dm_participants set public_key = p_key, prekey_idx = null where conversation_id = p_conv and account_id = auth.uid();
  if me.public_key is not null then
    select * into op from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid();
    if found and not op.muted then
      perform public._push(op.account_id, 'dm_key_change', 'Security code changed',
        'In a private chat, the other person started fresh on a new device. Older messages there can no longer be opened.', '#/messages/' || p_conv);
    end if;
  end if;
end $$;

-- 3. backup of the (already encrypted) seed ----------------------------
create or replace function public.save_key_backup(p_kind text, p_salt text, p_iters int, p_blob text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  perform public._rl_check('key_backup', 20, 3600);
  if p_kind not in ('passphrase','recovery','account') then raise exception 'Invalid backup.'; end if;
  insert into public.key_backups(account_id, kind, salt, iters, blob) values (auth.uid(), p_kind, p_salt, p_iters, p_blob)
  on conflict (account_id) do update set kind = excluded.kind, salt = excluded.salt, iters = excluded.iters, blob = excluded.blob, updated_at = now();
end $$;

create or replace function public.get_key_backup() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  perform public._rl_check('key_backup_get', 30, 3600);
  return (select jsonb_build_object('kind', kind, 'salt', salt, 'iters', iters, 'blob', blob, 'updated_at', updated_at)
            from public.key_backups where account_id = auth.uid());
end $$;

create or replace function public.delete_key_backup() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  delete from public.key_backups where account_id = auth.uid();
end $$;

-- 4. conversation info: + prekey index and voice state ------------------
create or replace function public.get_conversation(p_conv uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return (select jsonb_build_object('id', c.id, 'my_alias_id', me.alias_id, 'my_alias', ma.username, 'other_alias_id', oa.id,
                 'other_alias', oa.username, 'other_avatar', oa.avatar, 'muted', me.muted, 'closed', op.deleted_at is not null,
                 'my_key', me.public_key, 'other_key', op.public_key, 'my_prekey_idx', me.prekey_idx,
                 'voice_state', c.voice_state, 'voice_by_me', c.voice_requested_by = me.account_id)
            from public.dm_participants me
            join public.dm_conversations c on c.id = me.conversation_id
            join public.dm_aliases ma on ma.id = me.alias_id
            join public.dm_participants op on op.conversation_id = c.id and op.account_id <> me.account_id
            join public.dm_aliases oa on oa.id = op.alias_id
           where me.conversation_id = p_conv and me.account_id = auth.uid() and me.deleted_at is null);
end $$;

-- 5. voice notes ---------------------------------------------------------
create or replace function public._dm_other(p_conv uuid) returns public.dm_participants
language sql stable security definer set search_path = public, pg_temp as $$
  select * from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid()
$$;

create or replace function public.request_dm_voice(p_conv uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.dm_conversations; op public.dm_participants;
begin
  perform public._assert_can_post();
  perform public._rl_check('dm_voice_req', 10, 3600);
  if not public.is_dm_participant(p_conv) then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  select * into c from public.dm_conversations where id = p_conv for update;
  select * into op from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid();
  if op.deleted_at is not null or public._is_blocked_pair(auth.uid(), op.account_id) then raise exception 'This conversation has been closed.'; end if;
  if c.voice_state = 'on' then return; end if;
  if c.voice_state = 'requested' then
    if c.voice_requested_by = auth.uid() then return; end if;
    update public.dm_conversations set voice_state = 'on' where id = p_conv; return;    -- both want it
  end if;
  update public.dm_conversations set voice_state = 'requested', voice_requested_by = auth.uid() where id = p_conv;
  if not op.muted then
    perform public._push(op.account_id, 'dm_voice', 'Voice notes requested', 'In a private chat, the other person would like to send voice notes. You choose.', '#/messages/' || p_conv);
  end if;
end $$;

create or replace function public.respond_dm_voice(p_conv uuid, p_accept boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.dm_conversations; op public.dm_participants;
begin
  perform public._assert_can_post();
  if not public.is_dm_participant(p_conv) then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  select * into c from public.dm_conversations where id = p_conv for update;
  if c.voice_state <> 'requested' or c.voice_requested_by = auth.uid() then raise exception 'There is no voice note request to answer.'; end if;
  update public.dm_conversations set voice_state = case when p_accept then 'on' else 'off' end, voice_requested_by = case when p_accept then voice_requested_by else null end where id = p_conv;
  select * into op from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid();
  if not op.muted then
    perform public._push(op.account_id, 'dm_voice', case when p_accept then 'Voice notes turned on' else 'Voice notes not accepted' end,
      case when p_accept then 'You can now send each other voice notes in a private chat.' else 'The other person chose not to use voice notes in a private chat.' end, '#/messages/' || p_conv);
  end if;
end $$;

create or replace function public.disable_dm_voice(p_conv uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare op public.dm_participants;
begin
  perform public._assert_ok();
  if not public.is_dm_participant(p_conv) then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  update public.dm_conversations set voice_state = 'off', voice_requested_by = null where id = p_conv and voice_state <> 'off';
  if found then
    select * into op from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid();
    if not op.muted then
      perform public._push(op.account_id, 'dm_voice', 'Voice notes turned off', 'The other person turned voice notes off in a private chat. Older voice notes can still be played.', '#/messages/' || p_conv);
    end if;
  end if;
end $$;

create or replace function public.send_dm_voice(p_conv uuid, p_path text, p_reply uuid default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me public.dm_participants; op public.dm_participants; c public.dm_conversations; v_id uuid; uname text; present boolean := true;
begin
  perform public._assert_can_post();
  perform public._rl_check('dm_voice', 20, 3600, 'You have sent a lot of voice notes. Please try again a little later.');
  select * into me from public.dm_participants where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null;
  if not found then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  select * into op from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid();
  if op.deleted_at is not null or public._is_blocked_pair(me.account_id, op.account_id) then raise exception 'This conversation has been closed.' using errcode = '42501'; end if;
  select * into c from public.dm_conversations where id = p_conv;
  if c.voice_state <> 'on' then raise exception 'Voice notes are not turned on in this chat.'; end if;
  if me.public_key is null or op.public_key is null then raise exception 'This chat is waiting for the other person to open it, so it can be end-to-end encrypted.'; end if;
  if p_path is null or p_path !~ ('^d/' || p_conv::text || '/[0-9a-f-]{36}\.bin$') then raise exception 'Invalid voice note.'; end if;
  if to_regclass('storage.objects') is not null then
    execute 'select exists (select 1 from storage.objects where bucket_id = ''dm-voice'' and name = $1)' into present using p_path;
    if not present then raise exception 'The voice note did not finish uploading. Please try again.'; end if;
  end if;
  if p_reply is not null and not exists (select 1 from public.dm_messages where id = p_reply and conversation_id = p_conv) then
    raise exception 'The message you are replying to no longer exists.';
  end if;
  insert into public.dm_messages(conversation_id, alias_id, body, image_path, voice_path, reply_to) values (p_conv, me.alias_id, null, null, p_path, p_reply) returning id into v_id;
  update public.dm_participants set last_read_at = now() where conversation_id = p_conv and account_id = auth.uid();
  if not op.muted then
    select username into uname from public.dm_aliases where id = me.alias_id;
    perform public._bump(op.account_id, 'dm_message', p_conv::text, 'Private message from ' || uname, '1 new message', '#/messages/' || p_conv);
  end if;
  return v_id;
end $$;

create or replace function public.delete_dm_message(p_message uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.dm_messages; me uuid;
begin
  perform public._assert_can_post();
  select * into m from public.dm_messages where id = p_message;
  select alias_id into me from public.dm_participants where conversation_id = m.conversation_id and account_id = auth.uid() and deleted_at is null;
  if m.id is null or me is null or me <> m.alias_id then raise exception 'You can only delete your own messages.' using errcode = '42501'; end if;
  update public.dm_messages set body = null, image_path = null, voice_path = null, deleted_at = now() where id = p_message;
end $$;

-- lists + message feed know about voice notes
create or replace function public.my_conversations() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((
    select jsonb_agg(to_jsonb(t) order by t.last_message_at desc) from (
      select c.id, c.last_message_at, me.muted,
             ma.username as my_alias, oa.username as other_alias, oa.avatar as other_avatar,
             (op.deleted_at is not null) as closed,
             (select count(*) from public.dm_messages x where x.conversation_id = c.id and x.created_at > me.last_read_at
                and x.alias_id <> me.alias_id and x.deleted_at is null) as unread,
             (select jsonb_build_object('body', case when x.voice_path is not null then '🎤 Voice message' when x.body like 'e2e1.%' then '🔒 Encrypted message' else left(coalesce(x.body, '📷 Photo'), 90) end,
                                        'created_at', x.created_at, 'mine', x.alias_id = me.alias_id)
                from public.dm_messages x where x.conversation_id = c.id and x.deleted_at is null order by x.created_at desc limit 1) as last_message
        from public.dm_participants me
        join public.dm_conversations c on c.id = me.conversation_id
        join public.dm_aliases ma on ma.id = me.alias_id
        join public.dm_participants op on op.conversation_id = c.id and op.account_id <> me.account_id
        join public.dm_aliases oa on oa.id = op.alias_id
       where me.account_id = auth.uid() and me.deleted_at is null
    ) t), '[]'::jsonb);
end $$;

create or replace function public.get_dm_messages(p_conv uuid, p_before timestamptz default null, p_limit int default 50,
                                                  p_ids uuid[] default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare me uuid;
begin
  perform public._assert_ok();
  select alias_id into me from public.dm_participants where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null;
  if me is null then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.created_at, x.id) from (
      select m.id, m.alias_id, a.username, a.avatar,
             case when m.deleted_at is null then m.body end as body,
             case when m.deleted_at is null then m.image_path end as image_path,
             case when m.deleted_at is null then m.voice_path end as voice_path,
             m.reply_to, m.deleted_at, m.created_at, (m.alias_id = me) as is_mine,
             (select jsonb_build_object('id', r.id, 'alias_id', r.alias_id, 'username', ra.username,
                       'body', case when r.deleted_at is not null then '' when r.body like 'e2e1.%' then r.body else left(coalesce(r.body, ''), 120) end,
                       'deleted', r.deleted_at is not null, 'has_image', r.image_path is not null, 'has_voice', r.voice_path is not null)
                from public.dm_messages r join public.dm_aliases ra on ra.id = r.alias_id where r.id = m.reply_to) as reply,
             coalesce((select jsonb_agg(jsonb_build_object('emoji', e.emoji, 'count', e.c, 'mine', e.mine))
                         from (select emoji, count(*) c, bool_or(alias_id = me) mine from public.dm_reactions where message_id = m.id group by emoji) e), '[]'::jsonb) as reactions
        from public.dm_messages m join public.dm_aliases a on a.id = m.alias_id
       where m.conversation_id = p_conv and (p_ids is null or m.id = any(p_ids)) and (p_before is null or m.created_at < p_before)
       order by m.created_at desc limit least(greatest(p_limit, 1), 200)
    ) x), '[]'::jsonb);
end $$;

-- 6. storage for encrypted voice notes ----------------------------------
create or replace function public.dm_voice_access(p_name text, p_write boolean) returns boolean
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare conv uuid;
begin
  if p_name !~ '^d/[0-9a-f-]{36}/[0-9a-f-]{36}\.bin$' then return false; end if;
  conv := split_part(p_name, '/', 2)::uuid;
  if p_write then
    return public.is_dm_participant(conv) and public.can_post()
       and exists (select 1 from public.dm_conversations where id = conv and voice_state = 'on');
  end if;
  return public.is_dm_participant(conv) or public.is_platform_admin();     -- admins open voice notes attached to reports
end $$;
grant execute on function public.dm_voice_access(text, boolean) to authenticated;

do $$
begin
  if to_regclass('storage.buckets') is null then
    raise notice 'storage schema not found - skipping voice storage setup';
    return;
  end if;
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('dm-voice', 'dm-voice', false, 2097152, array['application/octet-stream'])
  on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
  drop policy if exists unsaid_voice_read   on storage.objects;
  drop policy if exists unsaid_voice_upload on storage.objects;
  create policy unsaid_voice_read on storage.objects for select to authenticated
    using (bucket_id = 'dm-voice' and public.dm_voice_access(name, false));
  create policy unsaid_voice_upload on storage.objects for insert to authenticated
    with check (bucket_id = 'dm-voice' and public.dm_voice_access(name, true));
exception when insufficient_privilege then
  raise notice 'Storage policies need to be created in Dashboard > Storage > Policies (insufficient privilege).';
end $$;

-- 7. reports include voice notes (ciphertext paths; the reporter's key opens them) ----
create or replace function public.submit_report(p_target_type text, p_group uuid, p_message uuid, p_conversation uuid,
                                                p_identity uuid, p_category text, p_details text default null,
                                                p_evidence_key text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare rid uuid; reported uuid; lbl text; snap jsonb := '{}'::jsonb; gname text; m public.group_messages; dmm public.dm_messages;
        ctx jsonb;
begin
  perform public._assert_ok();
  perform public._rl_check('report', 10, 3600);

  if p_target_type in ('user','group_message','image','group') and p_group is not null and p_conversation is null then
    if not public.is_group_member(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
    select name into gname from public.groups where id = p_group;

    if p_target_type = 'group' then
      lbl := 'Group: ' || gname;
      snap := (select jsonb_build_object('group', to_jsonb(g) - 'image_path') from public.groups g where g.id = p_group);
    elsif p_target_type = 'user' then
      select gm.account_id, i.username || ' in ' || gname into reported, lbl
        from public.group_members gm join public.group_identities i on i.id = gm.identity_id
       where gm.group_id = p_group and gm.identity_id = p_identity;
      if lbl is null then raise exception 'User not found.'; end if;
      snap := jsonb_build_object('username', split_part(lbl, ' in ', 1), 'bio', (select bio from public.group_identities where id = p_identity));
    else
      select * into m from public.group_messages where id = p_message and group_id = p_group;
      if not found then raise exception 'Message not found.'; end if;
      select gm.account_id, i.username || ' in ' || gname into reported, lbl
        from public.group_members gm join public.group_identities i on i.id = gm.identity_id where gm.identity_id = m.identity_id;
      if lbl is null then select i.username || ' in ' || gname into lbl from public.group_identities i where i.id = m.identity_id; end if;
      select coalesce(jsonb_agg(jsonb_build_object('username', i.username, 'body', x.body, 'image_path', x.image_path, 'at', x.created_at) order by x.created_at), '[]'::jsonb)
        into ctx from (select * from public.group_messages where group_id = p_group and created_at <= m.created_at and deleted_at is null
                        order by created_at desc limit 12) x join public.group_identities i on i.id = x.identity_id;
      snap := jsonb_build_object('message', jsonb_build_object('id', m.id, 'body', m.body, 'image_path', m.image_path, 'at', m.created_at,
                                  'username', split_part(lbl, ' in ', 1)), 'context', ctx);
    end if;
  elsif p_conversation is not null then
    if not public.is_dm_participant(p_conversation) then raise exception 'Not allowed.' using errcode = '42501'; end if;
    select p.account_id into reported from public.dm_participants p where p.conversation_id = p_conversation and p.account_id <> auth.uid();
    lbl := 'Private conversation';
    if p_target_type in ('dm_message','image') and p_message is not null then
      select * into dmm from public.dm_messages where id = p_message and conversation_id = p_conversation;
      if not found then raise exception 'Message not found.'; end if;
      select p.account_id into reported from public.dm_participants p where p.alias_id = dmm.alias_id;
      if reported = auth.uid() then raise exception 'You cannot report your own message.'; end if;
    end if;
    if p_evidence_key is not null and p_evidence_key !~ '^[A-Za-z0-9_-]{40,50}$' then raise exception 'Invalid report.'; end if;
    select coalesce(jsonb_agg(jsonb_build_object('alias_id', x.alias_id, 'username', a.username, 'body', x.body, 'image_path', x.image_path, 'voice_path', x.voice_path, 'at', x.created_at) order by x.created_at), '[]'::jsonb)
      into ctx from (select * from public.dm_messages where conversation_id = p_conversation and deleted_at is null order by created_at desc limit 40) x
      join public.dm_aliases a on a.id = x.alias_id;
    -- ciphertext in "context" comes from the database itself; the key only lets moderators open it
    snap := jsonb_build_object('context', ctx, 'flagged_message', p_message, 'conversation_id', p_conversation, 'e2e_key', p_evidence_key);
    if p_target_type not in ('dm_message','image') then p_target_type := 'conversation'; end if;
  else
    raise exception 'Invalid report.';
  end if;

  if reported = auth.uid() then raise exception 'You cannot report yourself.'; end if;
  insert into public.reports(reporter_account, reported_account, target_type, category, details, group_id, message_id, conversation_id, target_label, snapshot)
  values (auth.uid(), reported, p_target_type, p_category, nullif(btrim(p_details), ''), p_group, p_message, p_conversation, lbl, snap)
  returning id into rid;
  return rid;
end $$;

-- 9. grants for the new / replaced functions (same rule as 05_security.sql) --
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig, p.proname
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prokind = 'f' loop
    if left(r.proname, 1) = '_' then continue; end if;
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;
end $$;
