-- =====================================================================
-- UNSAID  ·  08_e2ee.sql   (run AFTER 01–05 and 07a, 07b, 07c)
-- End-to-end encryption for PRIVATE CHATS (DMs).
--   * Each person creates a key pair PER CONVERSATION in their own browser.
--     Only the PUBLIC half is stored here (so keys can't link identities).
--   * Messages are encrypted in the browser (ECDH P-256 + AES-GCM). The
--     server only ever stores "e2e1.<ciphertext>" and cannot read it.
--   * Photos are not allowed in encrypted chats (yet).
--   * Reports: the reporter's app attaches the conversation key so moderators
--     can open the REAL stored ciphertext (it cannot be forged by the reporter).
-- Safe to run more than once.
-- =====================================================================

-- 1. public key per participant per conversation ----------------------
alter table public.dm_participants add column if not exists public_key text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'dm_participants_key_chk') then
    alter table public.dm_participants add constraint dm_participants_key_chk
      check (public_key is null or public_key ~ '^[A-Za-z0-9_-]{80,120}$');
  end if;
end $$;

-- 2. encrypted messages are longer than plain text ---------------------
alter table public.dm_messages drop constraint if exists dm_messages_body_check;
alter table public.dm_messages drop constraint if exists dm_messages_body_len;
alter table public.dm_messages add constraint dm_messages_body_len check (char_length(body) <= 16000);

-- 3. publish my public key ---------------------------------------------
create or replace function public.set_dm_key(p_conv uuid, p_key text, p_replace boolean default false) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare me public.dm_participants; op public.dm_participants;
begin
  perform public._assert_ok();
  perform public._rl_check('dm_key', 30, 3600);
  if p_key is null or p_key !~ '^[A-Za-z0-9_-]{80,120}$' then raise exception 'Invalid key.'; end if;
  select * into me from public.dm_participants where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null;
  if not found then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  if me.public_key is not null then
    if me.public_key = p_key then return; end if;
    if not p_replace then raise exception 'This chat already has a key on another device.'; end if;
  end if;
  update public.dm_participants set public_key = p_key where conversation_id = p_conv and account_id = auth.uid();
  if me.public_key is not null then
    select * into op from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid();
    if found and not op.muted then
      perform public._push(op.account_id, 'dm_key_change', 'Security code changed',
        'In a private chat, the other person started fresh on a new device. Older messages there can no longer be opened.', '#/messages/' || p_conv);
    end if;
  end if;
end $$;

-- 4. conversation info now includes both public keys -------------------
create or replace function public.get_conversation(p_conv uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return (select jsonb_build_object('id', c.id, 'my_alias_id', me.alias_id, 'my_alias', ma.username, 'other_alias_id', oa.id,
                 'other_alias', oa.username, 'other_avatar', oa.avatar, 'muted', me.muted, 'closed', op.deleted_at is not null,
                 'my_key', me.public_key, 'other_key', op.public_key)
            from public.dm_participants me
            join public.dm_conversations c on c.id = me.conversation_id
            join public.dm_aliases ma on ma.id = me.alias_id
            join public.dm_participants op on op.conversation_id = c.id and op.account_id <> me.account_id
            join public.dm_aliases oa on oa.id = op.alias_id
           where me.conversation_id = p_conv and me.account_id = auth.uid() and me.deleted_at is null);
end $$;

-- 5. list: never show ciphertext as a "preview" ------------------------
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
             (select jsonb_build_object('body', case when x.body like 'e2e1.%' then '🔒 Encrypted message' else left(coalesce(x.body, '📷 Photo'), 90) end,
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

-- 6. messages: reply previews of encrypted messages keep the full text ---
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
             m.reply_to, m.deleted_at, m.created_at, (m.alias_id = me) as is_mine,
             (select jsonb_build_object('id', r.id, 'alias_id', r.alias_id, 'username', ra.username,
                       'body', case when r.deleted_at is not null then '' when r.body like 'e2e1.%' then r.body else left(coalesce(r.body, ''), 120) end,
                       'deleted', r.deleted_at is not null, 'has_image', r.image_path is not null)
                from public.dm_messages r join public.dm_aliases ra on ra.id = r.alias_id where r.id = m.reply_to) as reply,
             coalesce((select jsonb_agg(jsonb_build_object('emoji', e.emoji, 'count', e.c, 'mine', e.mine))
                         from (select emoji, count(*) c, bool_or(alias_id = me) mine from public.dm_reactions where message_id = m.id group by emoji) e), '[]'::jsonb) as reactions
        from public.dm_messages m join public.dm_aliases a on a.id = m.alias_id
       where m.conversation_id = p_conv and (p_ids is null or m.id = any(p_ids)) and (p_before is null or m.created_at < p_before)
       order by m.created_at desc limit least(greatest(p_limit, 1), 200)
    ) x), '[]'::jsonb);
end $$;

-- 7. sending: only encrypted text, only once BOTH people have keys -----
create or replace function public.send_dm(p_conv uuid, p_body text, p_image text default null, p_reply uuid default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me public.dm_participants; op public.dm_participants; v_body text; v_id uuid; uname text;
begin
  perform public._assert_can_post();
  perform public._rl_check('dm_msg', 40, 60);
  select * into me from public.dm_participants where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null;
  if not found then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  select * into op from public.dm_participants where conversation_id = p_conv and account_id <> auth.uid();
  if op.deleted_at is not null or public._is_blocked_pair(me.account_id, op.account_id) then
    raise exception 'This conversation has been closed.' using errcode = '42501';
  end if;
  if me.public_key is null or op.public_key is null then
    raise exception 'This chat is waiting for the other person to open it, so it can be end-to-end encrypted.';
  end if;
  if p_image is not null then raise exception 'Photos can''t be sent in encrypted chats yet.'; end if;
  v_body := nullif(btrim(coalesce(p_body, '')), '');
  if v_body is null or char_length(v_body) not between 25 and 15990 or v_body !~ '^e2e1\.[A-Za-z0-9_-]+$' then
    raise exception 'Messages in private chats must be encrypted. Please reload the app and try again.';
  end if;
  if p_reply is not null and not exists (select 1 from public.dm_messages where id = p_reply and conversation_id = p_conv) then
    raise exception 'The message you are replying to no longer exists.';
  end if;
  insert into public.dm_messages(conversation_id, alias_id, body, image_path, reply_to) values (p_conv, me.alias_id, v_body, null, p_reply) returning id into v_id;
  update public.dm_participants set last_read_at = now() where conversation_id = p_conv and account_id = auth.uid();
  if not op.muted then
    select username into uname from public.dm_aliases where id = me.alias_id;
    perform public._bump(op.account_id, 'dm_message', p_conv::text, 'Private message from ' || uname, '1 new message', '#/messages/' || p_conv);
  end if;
  return v_id;
end $$;

-- 8. reports: reporter attaches the conversation key -------------------
drop function if exists public.submit_report(text, uuid, uuid, uuid, uuid, text, text);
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
    select coalesce(jsonb_agg(jsonb_build_object('alias_id', x.alias_id, 'username', a.username, 'body', x.body, 'image_path', x.image_path, 'at', x.created_at) order by x.created_at), '[]'::jsonb)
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
