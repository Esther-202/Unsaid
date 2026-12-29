-- =====================================================================
-- UNSAID  ·  03_messaging_functions.sql
-- Group messaging, polls, discovery, anonymous DMs, blocking.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Group messages
-- ---------------------------------------------------------------------
create or replace function public._poll_json(p_poll uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare p public.polls;
begin
  select * into p from public.polls where id = p_poll;
  if not found then return null; end if;
  return jsonb_build_object(
    'id', p.id, 'question', p.question, 'multiple', p.multiple,
    'closed', p.closes_at is not null and p.closes_at <= now(), 'closes_at', p.closes_at,
    'voters', (select count(distinct account_id) from public.poll_votes where poll_id = p.id),
    'options', coalesce((select jsonb_agg(jsonb_build_object(
        'id', o.id, 'label', o.label,
        'votes', (select count(*) from public.poll_votes v where v.option_id = o.id),
        'mine', exists (select 1 from public.poll_votes v where v.option_id = o.id and v.account_id = auth.uid())
      ) order by o.position) from public.poll_options o where o.poll_id = p.id), '[]'::jsonb));
end $$;

create or replace function public.get_group_messages(p_group uuid, p_before timestamptz default null, p_limit int default 50,
                                                     p_ids uuid[] default null, p_search text default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare me uuid;
begin
  perform public._assert_ok();
  if not public.is_group_member(p_group) then raise exception 'Not a member of this group.' using errcode = '42501'; end if;
  select identity_id into me from public.group_members where group_id = p_group and account_id = auth.uid();
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.created_at, x.id) from (
      select m.id, m.identity_id, i.username, i.avatar, gm.role as sender_role,
             case when m.deleted_at is null then m.body end as body,
             case when m.deleted_at is null then m.image_path end as image_path,
             m.reply_to, m.kind, m.pinned, m.edited_at, m.deleted_at, m.removed_by_moderation, m.created_at,
             (m.identity_id = me) as is_mine,
             (select jsonb_build_object('id', r.id, 'username', ri.username,
                       'body', left(coalesce(case when r.deleted_at is null then r.body end, ''), 120),
                       'deleted', r.deleted_at is not null, 'has_image', r.image_path is not null)
                from public.group_messages r join public.group_identities ri on ri.id = r.identity_id where r.id = m.reply_to) as reply,
             coalesce((select jsonb_agg(jsonb_build_object('emoji', e.emoji, 'count', e.c, 'mine', e.mine) order by e.first_at)
                         from (select emoji, count(*) c, bool_or(identity_id = me) mine, min(created_at) first_at
                                 from public.group_reactions where message_id = m.id group by emoji) e), '[]'::jsonb) as reactions,
             case when m.poll_id is not null and m.deleted_at is null then public._poll_json(m.poll_id) end as poll
        from public.group_messages m
        join public.group_identities i on i.id = m.identity_id
        left join public.group_members gm on gm.identity_id = m.identity_id
       where m.group_id = p_group
         and (p_ids is null or m.id = any(p_ids))
         and (p_before is null or m.created_at < p_before)
         and (p_search is null or (m.deleted_at is null and position(lower(p_search) in lower(coalesce(m.body, ''))) > 0))
         and (m.identity_id = me or not public.identity_blocked(m.identity_id))
       order by m.created_at desc
       limit least(greatest(p_limit, 1), 200)
    ) x), '[]'::jsonb);
end $$;

create or replace function public.get_pinned_messages(p_group uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  if not public.is_group_member(p_group) then raise exception 'Not a member of this group.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'username', i.username, 'body', left(coalesce(m.body, ''), 200), 'kind', m.kind)
                                    order by m.pinned_at desc)
                     from public.group_messages m join public.group_identities i on i.id = m.identity_id
                    where m.group_id = p_group and m.pinned and m.deleted_at is null), '[]'::jsonb);
end $$;

create or replace function public._valid_image_path(p_path text, p_prefix text) returns boolean
language sql immutable as $$ select p_path is null or p_path like p_prefix || '%' and p_path !~ '\.\.' $$;

create or replace function public.send_group_message(p_group uuid, p_body text, p_image text default null,
                                                     p_reply uuid default null, p_kind text default 'message') returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_role text; g public.groups; v_ident uuid; v_body text; v_id uuid; parent public.group_messages; v_acct uuid; v_name text;
begin
  perform public._assert_can_post();
  perform public._rl_check('group_msg', 30, 60);
  v_role := public.group_role(p_group);
  if v_role is null then raise exception 'You are not a member of this group.' using errcode = '42501'; end if;
  select * into g from public.groups where id = p_group;
  if g.posting_policy = 'staff' and v_role = 'member' then raise exception 'Only admins and moderators can post in this group.' using errcode = '42501'; end if;
  if p_kind not in ('message','announcement') then raise exception 'Invalid message type.'; end if;
  if p_kind = 'announcement' and v_role = 'member' then raise exception 'Only admins and moderators can post announcements.' using errcode = '42501'; end if;
  if not public._valid_image_path(p_image, 'g/' || p_group || '/') then raise exception 'Invalid image.'; end if;
  v_body := nullif(btrim(coalesce(p_body, '')), '');
  if v_body is null and p_image is null then raise exception 'Message is empty.'; end if;
  select identity_id into v_ident from public.group_members where group_id = p_group and account_id = auth.uid();
  if v_body is not null and exists (select 1 from public.group_messages where identity_id = v_ident and body = v_body
                                     and created_at > now() - interval '30 seconds' and deleted_at is null) then
    raise exception 'Duplicate message detected.';
  end if;
  if p_reply is not null then
    select * into parent from public.group_messages where id = p_reply and group_id = p_group;
    if not found then raise exception 'The message you are replying to no longer exists.'; end if;
  end if;
  insert into public.group_messages(group_id, identity_id, body, image_path, reply_to, kind)
  values (p_group, v_ident, v_body, p_image, p_reply, p_kind) returning id into v_id;
  select username into v_name from public.group_identities where id = v_ident;

  if parent.id is not null and parent.identity_id <> v_ident then
    select account_id into v_acct from public.group_members where identity_id = parent.identity_id and status = 'active';
    if v_acct is not null and not exists (select 1 from public.blocks b join public.group_members gm on gm.account_id = b.blocked
                                           where b.blocker = v_acct and b.blocked_identity_id = v_ident) then
      perform public._push(v_acct, 'reply', g.name, v_name || ' replied to your message.', '#/g/' || p_group || '?m=' || v_id);
    end if;
  end if;

  if p_kind = 'announcement' then
    insert into public.notifications(account_id, type, title, body, link)
    select gm.account_id, 'announcement', g.name, left(coalesce(v_body, 'New announcement'), 140), '#/g/' || p_group
      from public.group_members gm join public.account_settings s on s.account_id = gm.account_id
     where gm.group_id = p_group and gm.status = 'active' and gm.account_id <> auth.uid() and s.notify_announcements;
  else
    -- rolling "N new messages" notification per member (respects mute + settings + blocks)
    with targets as (
      select gm.account_id from public.group_members gm join public.account_settings s on s.account_id = gm.account_id
       where gm.group_id = p_group and gm.status = 'active' and not gm.muted and s.notify_group_messages and gm.account_id <> auth.uid()
         and not exists (select 1 from public.blocks b where b.blocker = gm.account_id and b.blocked_identity_id = v_ident)),
    upd as (
      update public.notifications n set
        data = jsonb_set(n.data, '{count}', to_jsonb(coalesce((n.data->>'count')::int, 1) + 1)),
        body = (coalesce((n.data->>'count')::int, 1) + 1) || ' new messages', created_at = now()
       from targets t
      where n.account_id = t.account_id and n.type = 'group_message' and not n.read and n.data->>'key' = p_group::text
      returning n.account_id)
    insert into public.notifications(account_id, type, title, body, link, data)
    select t.account_id, 'group_message', g.name, '1 new message', '#/g/' || p_group,
           jsonb_build_object('key', p_group::text, 'count', 1)
      from targets t where t.account_id not in (select account_id from upd);
  end if;
  update public.group_members set last_read_at = now() where group_id = p_group and account_id = auth.uid();
  return v_id;
end $$;

create or replace function public.edit_group_message(p_message uuid, p_body text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.group_messages; v_ident uuid; v_body text;
begin
  perform public._assert_can_post();
  select * into m from public.group_messages where id = p_message;
  if not found then raise exception 'Message not found.'; end if;
  select identity_id into v_ident from public.group_members where group_id = m.group_id and account_id = auth.uid() and status = 'active';
  if v_ident is null or v_ident <> m.identity_id then raise exception 'You can only edit your own messages.' using errcode = '42501'; end if;
  if m.deleted_at is not null or m.kind = 'poll' then raise exception 'This message cannot be edited.'; end if;
  v_body := nullif(btrim(coalesce(p_body, '')), '');
  if v_body is null and m.image_path is null then raise exception 'Message is empty.'; end if;
  update public.group_messages set body = v_body, edited_at = now() where id = p_message;
end $$;

create or replace function public.delete_group_message(p_message uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.group_messages; v_ident uuid; v_role text;
begin
  perform public._assert_can_post();
  select * into m from public.group_messages where id = p_message;
  if not found then raise exception 'Message not found.'; end if;
  select identity_id, role into v_ident, v_role from public.group_members where group_id = m.group_id and account_id = auth.uid() and status = 'active';
  if v_ident is null then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if v_ident <> m.identity_id and v_role not in ('admin','moderator') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  update public.group_messages set body = null, image_path = null, deleted_at = now(), pinned = false,
         removed_by_moderation = (v_ident <> m.identity_id) where id = p_message;
end $$;

create or replace function public.pin_group_message(p_message uuid, p_pinned boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare g uuid;
begin
  perform public._assert_can_post();
  select group_id into g from public.group_messages where id = p_message and deleted_at is null;
  if g is null or not public.is_group_staff(g) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  update public.group_messages set pinned = p_pinned, pinned_at = case when p_pinned then now() end where id = p_message;
end $$;

create or replace function public.react_group_message(p_message uuid, p_emoji text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.group_messages; v_ident uuid; v_acct uuid; v_name text; gname text;
begin
  perform public._assert_can_post();
  perform public._rl_check('react', 90, 60);
  select * into m from public.group_messages where id = p_message and deleted_at is null;
  if not found then raise exception 'Message not found.'; end if;
  select identity_id into v_ident from public.group_members where group_id = m.group_id and account_id = auth.uid() and status = 'active';
  if v_ident is null then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if exists (select 1 from public.group_reactions where message_id = p_message and identity_id = v_ident and emoji = p_emoji) then
    delete from public.group_reactions where message_id = p_message and identity_id = v_ident and emoji = p_emoji;
  else
    insert into public.group_reactions(message_id, group_id, identity_id, emoji) values (p_message, m.group_id, v_ident, p_emoji);
    if m.identity_id <> v_ident then
      select account_id into v_acct from public.group_members where identity_id = m.identity_id and status = 'active';
      select username into v_name from public.group_identities where id = v_ident;
      select name into gname from public.groups where id = m.group_id;
      if v_acct is not null and not exists (select 1 from public.blocks where blocker = v_acct and blocked_identity_id = v_ident) then
        perform public._push(v_acct, 'reaction', gname, v_name || ' reacted ' || p_emoji || ' to your message.', '#/g/' || m.group_id || '?m=' || p_message);
      end if;
    end if;
  end if;
end $$;

-- polls ---------------------------------------------------------------
create or replace function public.create_poll(p_group uuid, p_question text, p_options text[], p_multiple boolean default false,
                                              p_hours int default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_role text; g public.groups; v_ident uuid; v_poll uuid; v_msg uuid; opts text[]; i int;
begin
  perform public._assert_can_post();
  perform public._rl_check('group_msg', 30, 60);
  v_role := public.group_role(p_group);
  if v_role is null then raise exception 'You are not a member of this group.' using errcode = '42501'; end if;
  select * into g from public.groups where id = p_group;
  if g.posting_policy = 'staff' and v_role = 'member' then raise exception 'Only admins and moderators can post in this group.' using errcode = '42501'; end if;
  select array_agg(btrim(o)) into opts from unnest(p_options) o where btrim(o) <> '';
  if coalesce(array_length(opts, 1), 0) < 2 or array_length(opts, 1) > 8 then raise exception 'A poll needs between 2 and 8 options.'; end if;
  select identity_id into v_ident from public.group_members where group_id = p_group and account_id = auth.uid();
  insert into public.polls(group_id, question, multiple, closes_at)
    values (p_group, btrim(p_question), coalesce(p_multiple, false), case when p_hours is not null then now() + make_interval(hours => p_hours) end)
    returning id into v_poll;
  for i in 1 .. array_length(opts, 1) loop
    insert into public.poll_options(poll_id, group_id, label, position) values (v_poll, p_group, opts[i], i);
  end loop;
  insert into public.group_messages(group_id, identity_id, body, kind, poll_id) values (p_group, v_ident, btrim(p_question), 'poll', v_poll) returning id into v_msg;
  update public.polls set message_id = v_msg where id = v_poll;
  return v_msg;
end $$;

create or replace function public.vote_poll(p_poll uuid, p_option uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.polls;
begin
  perform public._assert_can_post();
  perform public._rl_check('vote', 60, 60);
  select * into p from public.polls where id = p_poll;
  if not found or not public.is_group_member(p.group_id) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if p.closes_at is not null and p.closes_at <= now() then raise exception 'This poll is closed.'; end if;
  if not exists (select 1 from public.poll_options where id = p_option and poll_id = p_poll) then raise exception 'Invalid option.'; end if;
  if exists (select 1 from public.poll_votes where option_id = p_option and account_id = auth.uid()) then
    delete from public.poll_votes where option_id = p_option and account_id = auth.uid();
  else
    if not p.multiple then delete from public.poll_votes where poll_id = p_poll and account_id = auth.uid(); end if;
    insert into public.poll_votes(poll_id, option_id, account_id) values (p_poll, p_option, auth.uid());
  end if;
  return public._poll_json(p_poll);
end $$;

create or replace function public.get_poll(p_poll uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare g uuid;
begin
  perform public._assert_ok();
  select group_id into g from public.polls where id = p_poll;
  if g is null or not public.is_group_member(g) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return public._poll_json(p_poll);
end $$;

-- identity profile inside a context -------------------------------------
create or replace function public.get_identity_profile(p_group uuid, p_identity uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.group_identities; m public.group_members; me public.group_members; s public.account_settings;
        dm text := 'available'; conv uuid;
begin
  perform public._assert_ok();
  if not public.is_group_member(p_group) then raise exception 'Not a member of this group.' using errcode = '42501'; end if;
  select * into i from public.group_identities where id = p_identity and group_id = p_group;
  if not found then raise exception 'Profile not found.'; end if;
  select * into m from public.group_members where identity_id = p_identity;
  select * into me from public.group_members where group_id = p_group and account_id = auth.uid();
  if m.account_id is null then
    dm := 'unavailable';
  elsif m.account_id = auth.uid() then
    dm := 'self';
  else
    select * into s from public.account_settings where account_id = m.account_id;
    select a.conversation_id into conv from public.dm_participants a join public.dm_participants b on a.conversation_id = b.conversation_id
      where a.account_id = auth.uid() and b.account_id = m.account_id and a.deleted_at is null and b.deleted_at is null limit 1;
    if conv is not null then dm := 'connected';
    elsif exists (select 1 from public.dm_requests where from_account = auth.uid() and to_account = m.account_id and status = 'pending') then dm := 'pending';
    elsif m.status <> 'active' or s.dm_policy = 'nobody' or public._effective_status(m.account_id) <> 'active' then dm := 'unavailable';
    end if;
  end if;
  return jsonb_build_object('identity_id', i.id, 'username', i.username, 'bio', i.bio, 'avatar', i.avatar,
         'role', m.role, 'is_me', m.account_id = auth.uid(), 'dm_state', dm, 'conversation_id', conv,
         'blocked', public.identity_blocked(i.id), 'joined_at', m.joined_at);
end $$;

create or replace function public.update_group_profile(p_group uuid, p_bio text, p_avatar smallint) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_ident uuid;
begin
  perform public._assert_ok();
  select identity_id into v_ident from public.group_members where group_id = p_group and account_id = auth.uid() and status = 'active';
  if v_ident is null then raise exception 'Not allowed.' using errcode = '42501'; end if;
  update public.group_identities set bio = nullif(btrim(p_bio), ''), avatar = p_avatar where id = v_ident;
end $$;

-- ---------------------------------------------------------------------
-- Explore & discovery (public groups only; never exposes accounts)
-- ---------------------------------------------------------------------
create or replace function public.explore_groups(p_query text default null, p_category text default null,
                                                 p_sort text default 'trending', p_limit int default 24, p_offset int default 0) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((
    select jsonb_agg(to_jsonb(t)) from (
      select g.id, g.name, g.description, g.image_path, g.category, g.join_mode, g.member_count, g.created_at,
             (select count(*) from public.group_messages x where x.group_id = g.id and x.created_at > now() - interval '7 days') as recent_messages,
             mine.status as my_status
        from public.groups g
        left join public.group_members mine on mine.group_id = g.id and mine.account_id = auth.uid()
       where g.privacy = 'public'
         and (p_category is null or p_category = '' or g.category = p_category)
         and (p_query is null or btrim(p_query) = '' or g.name ilike '%' || btrim(p_query) || '%' or g.description ilike '%' || btrim(p_query) || '%')
       order by case p_sort
                  when 'new' then extract(epoch from g.created_at)::numeric
                  when 'popular' then g.member_count::numeric
                  else ((select count(*) from public.group_messages x where x.group_id = g.id and x.created_at > now() - interval '7 days') * 10 + g.member_count)::numeric
                end desc, g.created_at desc
       limit least(greatest(p_limit, 1), 60) offset greatest(p_offset, 0)
    ) t), '[]'::jsonb);
end $$;

create or replace function public.recommended_groups(p_limit int default 6) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((
    select jsonb_agg(to_jsonb(t)) from (
      select g.id, g.name, g.description, g.image_path, g.category, g.join_mode, g.member_count
        from public.groups g
       where g.privacy = 'public'
         and not exists (select 1 from public.group_members m where m.group_id = g.id and m.account_id = auth.uid() and m.status in ('active','pending','banned'))
       order by (g.category in (select g2.category from public.group_members m2 join public.groups g2 on g2.id = m2.group_id
                                 where m2.account_id = auth.uid() and m2.status = 'active')) desc,
                g.member_count desc, g.created_at desc
       limit least(greatest(p_limit, 1), 20)
    ) t), '[]'::jsonb);
end $$;

create or replace function public.public_discussions(p_limit int default 12) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((
    select jsonb_agg(to_jsonb(t)) from (
      select m.id as message_id, g.id as group_id, g.name as group_name, g.category, i.username, i.avatar,
             left(m.body, 280) as body, m.created_at
        from public.group_messages m
        join public.groups g on g.id = m.group_id and g.privacy = 'public'
        join public.group_identities i on i.id = m.identity_id
       where m.deleted_at is null and m.body is not null and m.kind <> 'poll'
         and not public.identity_blocked(m.identity_id)
       order by m.created_at desc
       limit least(greatest(p_limit, 1), 40)
    ) t), '[]'::jsonb);
end $$;

create or replace function public.search_discussions(p_query text, p_limit int default 20) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  perform public._rl_check('search', 40, 60);
  if p_query is null or char_length(btrim(p_query)) < 2 then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(t)) from (
      select m.id as message_id, g.id as group_id, g.name as group_name, g.category, i.username, i.avatar,
             left(m.body, 280) as body, m.created_at
        from public.group_messages m
        join public.groups g on g.id = m.group_id and g.privacy = 'public'
        join public.group_identities i on i.id = m.identity_id
       where m.deleted_at is null and m.body ilike '%' || replace(replace(btrim(p_query), '%', '\%'), '_', '\_') || '%'
         and not public.identity_blocked(m.identity_id)
       order by m.created_at desc
       limit least(greatest(p_limit, 1), 40)
    ) t), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- Anonymous one-to-one messaging
-- ---------------------------------------------------------------------
create or replace function public._existing_conversation(p_a uuid, p_b uuid) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select a.conversation_id from public.dm_participants a join public.dm_participants b on a.conversation_id = b.conversation_id
   where a.account_id = p_a and b.account_id = p_b and a.deleted_at is null and b.deleted_at is null limit 1
$$;

create or replace function public._is_blocked_pair(p_a uuid, p_b uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.blocks where (blocker = p_a and blocked = p_b) or (blocker = p_b and blocked = p_a))
$$;

create or replace function public.send_dm_request(p_group uuid, p_identity uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare target uuid; tstatus text; s public.account_settings; my_ident uuid; gname text; conv uuid; uname text;
begin
  perform public._assert_can_post();
  perform public._rl_check('dm_request_try', 60, 3600);
  select identity_id into my_ident from public.group_members where group_id = p_group and account_id = auth.uid() and status = 'active';
  if my_ident is null then raise exception 'You must share a group with this user.' using errcode = '42501'; end if;
  select account_id, status into target, tstatus from public.group_members where group_id = p_group and identity_id = p_identity;
  if target is null or tstatus <> 'active' or target = auth.uid() then raise exception 'This user is unavailable.'; end if;
  conv := public._existing_conversation(auth.uid(), target);
  if conv is not null then return jsonb_build_object('state', 'connected', 'conversation_id', conv); end if;
  if exists (select 1 from public.dm_requests where from_account = auth.uid() and to_account = target and status = 'pending') then
    return jsonb_build_object('state', 'pending');
  end if;
  select * into s from public.account_settings where account_id = target;
  if s.dm_policy = 'nobody' then return jsonb_build_object('state', 'unavailable'); end if;
  -- At most 5 NEW private-chat requests per 12 hours. Counted before the block check so a blocked
  -- request uses up the allowance exactly like a delivered one (nothing leaks about blocks).
  perform public._rl_check('dm_request', 5, 43200, 'You can start up to 5 new private chats every 12 hours. Try again later.');
  -- blocked (either way) or unavailable target: answer exactly like success so nothing leaks
  if public._is_blocked_pair(auth.uid(), target) or public._effective_status(target) <> 'active' then
    return jsonb_build_object('state', 'pending');
  end if;
  insert into public.dm_requests(from_account, to_account, via_group_id, from_identity_id, to_identity_id)
    values (auth.uid(), target, p_group, my_ident, p_identity);
  select name into gname from public.groups where id = p_group;
  select username into uname from public.group_identities where id = my_ident;
  perform public._push(target, 'dm_request', 'New private chat request', uname || ' (in ' || gname || ') would like to chat privately.', '#/messages/requests');
  return jsonb_build_object('state', 'pending');
end $$;

create or replace function public.list_dm_requests() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return jsonb_build_object(
    'incoming', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'username', fi.username, 'avatar', fi.avatar,
                   'group_name', g.name, 'created_at', r.created_at) order by r.created_at desc)
                 from public.dm_requests r left join public.group_identities fi on fi.id = r.from_identity_id
                 left join public.groups g on g.id = r.via_group_id
                where r.to_account = auth.uid() and r.status = 'pending'), '[]'::jsonb),
    'outgoing', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'username', ti.username, 'avatar', ti.avatar,
                   'group_name', g.name, 'status', r.status, 'created_at', r.created_at) order by r.created_at desc)
                 from public.dm_requests r left join public.group_identities ti on ti.id = r.to_identity_id
                 left join public.groups g on g.id = r.via_group_id
                where r.from_account = auth.uid() and r.created_at > now() - interval '30 days' and r.status in ('pending','accepted','declined')), '[]'::jsonb));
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
  end if;
  update public.dm_requests set status = 'accepted', conversation_id = conv, responded_at = now() where id = p_request;
  perform public._push(r.from_account, 'dm_accept', 'Private chat request accepted', 'Your private conversation is ready.', '#/messages/' || conv);
  return conv;
end $$;

create or replace function public.cancel_dm_request(p_request uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.dm_requests set status = 'cancelled', responded_at = now() where id = p_request and from_account = auth.uid() and status = 'pending';
end $$;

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
             (select jsonb_build_object('body', left(coalesce(x.body, '📷 Photo'), 90), 'created_at', x.created_at, 'mine', x.alias_id = me.alias_id)
                from public.dm_messages x where x.conversation_id = c.id and x.deleted_at is null order by x.created_at desc limit 1) as last_message
        from public.dm_participants me
        join public.dm_conversations c on c.id = me.conversation_id
        join public.dm_aliases ma on ma.id = me.alias_id
        join public.dm_participants op on op.conversation_id = c.id and op.account_id <> me.account_id
        join public.dm_aliases oa on oa.id = op.alias_id
       where me.account_id = auth.uid() and me.deleted_at is null
    ) t), '[]'::jsonb);
end $$;

create or replace function public.get_conversation(p_conv uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return (select jsonb_build_object('id', c.id, 'my_alias_id', me.alias_id, 'my_alias', ma.username, 'other_alias_id', oa.id,
                 'other_alias', oa.username, 'other_avatar', oa.avatar, 'muted', me.muted, 'closed', op.deleted_at is not null)
            from public.dm_participants me
            join public.dm_conversations c on c.id = me.conversation_id
            join public.dm_aliases ma on ma.id = me.alias_id
            join public.dm_participants op on op.conversation_id = c.id and op.account_id <> me.account_id
            join public.dm_aliases oa on oa.id = op.alias_id
           where me.conversation_id = p_conv and me.account_id = auth.uid() and me.deleted_at is null);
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
             m.reply_to, m.deleted_at, m.created_at, (m.alias_id = me) as is_mine,
             (select jsonb_build_object('id', r.id, 'username', ra.username, 'body', left(coalesce(case when r.deleted_at is null then r.body end, ''), 120),
                       'deleted', r.deleted_at is not null, 'has_image', r.image_path is not null)
                from public.dm_messages r join public.dm_aliases ra on ra.id = r.alias_id where r.id = m.reply_to) as reply,
             coalesce((select jsonb_agg(jsonb_build_object('emoji', e.emoji, 'count', e.c, 'mine', e.mine))
                         from (select emoji, count(*) c, bool_or(alias_id = me) mine from public.dm_reactions where message_id = m.id group by emoji) e), '[]'::jsonb) as reactions
        from public.dm_messages m join public.dm_aliases a on a.id = m.alias_id
       where m.conversation_id = p_conv and (p_ids is null or m.id = any(p_ids)) and (p_before is null or m.created_at < p_before)
       order by m.created_at desc limit least(greatest(p_limit, 1), 200)
    ) x), '[]'::jsonb);
end $$;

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
  if not public._valid_image_path(p_image, 'd/' || p_conv || '/') then raise exception 'Invalid image.'; end if;
  v_body := nullif(btrim(coalesce(p_body, '')), '');
  if v_body is null and p_image is null then raise exception 'Message is empty.'; end if;
  if p_reply is not null and not exists (select 1 from public.dm_messages where id = p_reply and conversation_id = p_conv) then
    raise exception 'The message you are replying to no longer exists.';
  end if;
  insert into public.dm_messages(conversation_id, alias_id, body, image_path, reply_to) values (p_conv, me.alias_id, v_body, p_image, p_reply) returning id into v_id;
  update public.dm_participants set last_read_at = now() where conversation_id = p_conv and account_id = auth.uid();
  if not op.muted then
    select username into uname from public.dm_aliases where id = me.alias_id;
    perform public._bump(op.account_id, 'dm_message', p_conv::text, 'Private message from ' || uname, '1 new message', '#/messages/' || p_conv);
  end if;
  return v_id;
end $$;

create or replace function public.react_dm_message(p_message uuid, p_emoji text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.dm_messages; me uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('react', 90, 60);
  select * into m from public.dm_messages where id = p_message and deleted_at is null;
  if not found then raise exception 'Message not found.'; end if;
  select alias_id into me from public.dm_participants where conversation_id = m.conversation_id and account_id = auth.uid() and deleted_at is null;
  if me is null then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if exists (select 1 from public.dm_reactions where message_id = p_message and alias_id = me and emoji = p_emoji) then
    delete from public.dm_reactions where message_id = p_message and alias_id = me and emoji = p_emoji;
  else
    insert into public.dm_reactions(message_id, conversation_id, alias_id, emoji) values (p_message, m.conversation_id, me, p_emoji);
  end if;
end $$;

create or replace function public.delete_dm_message(p_message uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.dm_messages; me uuid;
begin
  perform public._assert_can_post();
  select * into m from public.dm_messages where id = p_message;
  select alias_id into me from public.dm_participants where conversation_id = m.conversation_id and account_id = auth.uid() and deleted_at is null;
  if m.id is null or me is null or me <> m.alias_id then raise exception 'You can only delete your own messages.' using errcode = '42501'; end if;
  update public.dm_messages set body = null, image_path = null, deleted_at = now() where id = p_message;
end $$;

create or replace function public.mute_conversation(p_conv uuid, p_muted boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.dm_participants set muted = p_muted where conversation_id = p_conv and account_id = auth.uid();
end $$;

create or replace function public.mark_dm_read(p_conv uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.dm_participants set last_read_at = now() where conversation_id = p_conv and account_id = auth.uid();
  update public.notifications set read = true where account_id = auth.uid() and type = 'dm_message' and not read and data->>'key' = p_conv::text;
end $$;

-- Deleting hides the chat for you and closes it for the other person. When
-- both have deleted, the conversation and its images are removed.
create or replace function public.delete_conversation(p_conv uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.dm_participants set deleted_at = now() where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null;
  if not exists (select 1 from public.dm_participants where conversation_id = p_conv and deleted_at is null) then
    delete from public.dm_conversations where id = p_conv;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Blocking (context-scoped: never links identities across spaces)
-- ---------------------------------------------------------------------
create or replace function public.block_identity(p_context text, p_scope uuid, p_identity uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare target uuid; lbl text; uname text;
begin
  perform public._assert_ok();
  if p_context = 'group' then
    if not public.is_group_member(p_scope) then raise exception 'Not allowed.' using errcode = '42501'; end if;
    select m.account_id, i.username || ' · ' || g.name into target, lbl
      from public.group_members m join public.group_identities i on i.id = m.identity_id join public.groups g on g.id = m.group_id
     where m.group_id = p_scope and m.identity_id = p_identity;
  elsif p_context = 'dm' then
    if not public.is_dm_participant(p_scope) then raise exception 'Not allowed.' using errcode = '42501'; end if;
    select p.account_id, a.username || ' · private chat' into target, lbl
      from public.dm_participants p join public.dm_aliases a on a.id = p.alias_id
     where p.conversation_id = p_scope and p.alias_id = p_identity;
  else
    raise exception 'Invalid context.';
  end if;
  if target is null then raise exception 'User not found.'; end if;
  if target = auth.uid() then raise exception 'You cannot block yourself.'; end if;
  insert into public.blocks(blocker, blocked, context, scope_id, blocked_identity_id, label)
    values (auth.uid(), target, p_context, p_scope, p_identity, lbl) on conflict do nothing;
  -- close every private conversation with that person and cancel pending requests
  update public.dm_participants set deleted_at = now()
   where account_id = auth.uid() and deleted_at is null
     and conversation_id in (select conversation_id from public.dm_participants where account_id = target);
  update public.dm_requests set status = 'cancelled', responded_at = now()
   where status = 'pending' and ((from_account = auth.uid() and to_account = target) or (from_account = target and to_account = auth.uid()));
end $$;

create or replace function public.unblock(p_block uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  delete from public.blocks where id = p_block and blocker = auth.uid();
end $$;

create or replace function public.list_blocks() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'label', label, 'created_at', created_at) order by created_at desc)
                     from public.blocks where blocker = auth.uid()), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- Notifications helper
-- ---------------------------------------------------------------------
create or replace function public.mark_notifications_read(p_ids uuid[] default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.notifications set read = true where account_id = auth.uid() and not read and (p_ids is null or id = any(p_ids));
end $$;

create or replace function public.unread_counts() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return jsonb_build_object(
    'notifications', (select count(*) from public.notifications where account_id = auth.uid() and not read),
    'dm_requests', (select count(*) from public.dm_requests where to_account = auth.uid() and status = 'pending'));
end $$;
