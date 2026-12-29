-- =====================================================================
-- UNSAID  ·  14_post_dm.sql     (run after 13_feed.sql; safe to repeat)
-- Optional private chats that start from a public post or comment.
--   * A post's writer can switch "Allow private messages" on (off by default).
--   * A commenter decides, per post, whether people may ask to chat with them.
--   * Both use the SAME request system, the SAME shared limit and the SAME
--     blocking as chats started from groups. The chat itself gets brand-new
--     random names, so nothing links a person's different public names.
-- =====================================================================
alter table public.posts add column if not exists allow_dm boolean not null default false;
alter table public.post_aliases add column if not exists allow_dm boolean not null default false;
alter table public.dm_requests add column if not exists origin text not null default 'group';
alter table public.dm_requests drop constraint if exists dm_requests_origin_chk;
alter table public.dm_requests add constraint dm_requests_origin_chk check (origin in ('group','post','comment'));
alter table public.dm_requests add column if not exists via_post_id uuid references public.posts(id) on delete set null;
alter table public.dm_requests add column if not exists from_label text;   -- a fresh random name made just for this request

-- ONE place that defines the limit for every way of starting a new private chat -----------------
create or replace function public._dm_request_quota() returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._rl_check('dm_request', 5, 43200, 'You can start up to 5 new private chats every 12 hours. Try again later.');
end $$;

-- the existing group entry point now uses the shared quota function (behaviour unchanged)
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
  perform public._dm_request_quota();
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

-- shared core for post / comment requests ---------------------------------------------------------
create or replace function public._request_dm_core(p_target uuid, p_origin text, p_post uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.account_settings; conv uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('dm_request_try', 60, 3600);
  if p_target is null or p_target = auth.uid() then raise exception 'This user is unavailable.'; end if;
  conv := public._existing_conversation(auth.uid(), p_target);
  if conv is not null then return jsonb_build_object('state', 'connected', 'conversation_id', conv); end if;
  if exists (select 1 from public.dm_requests where from_account = auth.uid() and to_account = p_target and status = 'pending') then
    return jsonb_build_object('state', 'pending');
  end if;
  select * into s from public.account_settings where account_id = p_target;
  if s.dm_policy = 'nobody' then return jsonb_build_object('state', 'unavailable'); end if;
  perform public._dm_request_quota();        -- the SAME counter as chats started from Messages or a group
  if public._is_blocked_pair(auth.uid(), p_target) or public._effective_status(p_target) <> 'active' then
    return jsonb_build_object('state', 'pending');
  end if;
  insert into public.dm_requests(from_account, to_account, origin, via_post_id, from_label)
    values (auth.uid(), p_target, p_origin, p_post, public._gen_username(auth.uid(), 'none', null));
  perform public._push(p_target, 'dm_request', 'New private chat request',
    case when p_origin = 'comment' then 'Someone would like to chat privately about your comment.' else 'Someone would like to chat privately about your post.' end, '#/messages/requests');
  return jsonb_build_object('state', 'pending');
end $$;

create or replace function public.request_dm_via_post(p_post uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.posts;
begin
  perform public._assert_can_post();
  select * into p from public.posts where id = p_post and not hidden and (expires_at is null or expires_at > now());
  if p.id is null or not p.allow_dm then raise exception 'Private messages are not available on this post.'; end if;
  return public._request_dm_core(p.account_id, 'post', p.id);
end $$;

create or replace function public.request_dm_via_comment(p_comment uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.post_comments; ok boolean;
begin
  perform public._assert_can_post();
  select c2.* into c from public.post_comments c2 join public.posts p on p.id = c2.post_id
   where c2.id = p_comment and not c2.hidden and not p.hidden and (p.expires_at is null or p.expires_at > now());
  if c.id is null then raise exception 'Private messages are not available on this comment.'; end if;
  select allow_dm into ok from public.post_aliases where post_id = c.post_id and account_id = c.account_id;
  if not coalesce(ok, false) then raise exception 'Private messages are not available on this comment.'; end if;
  return public._request_dm_core(c.account_id, 'comment', c.post_id);
end $$;

-- the writer / commenter controls the setting ---------------------------------------------------------------------
create or replace function public.set_post_dm(p_post uuid, p_allow boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.posts set allow_dm = coalesce(p_allow, false) where id = p_post and account_id = auth.uid();
  if not found then raise exception 'Not found.' using errcode = '42501'; end if;
end $$;

create or replace function public.set_comment_dm(p_post uuid, p_allow boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.post_aliases set allow_dm = coalesce(p_allow, false) where post_id = p_post and account_id = auth.uid();
  if not found then raise exception 'Write a comment first.' using errcode = '42501'; end if;
end $$;

-- create_post gets the new switch (off by default). The old 4-argument version is replaced. ---------------------------
drop function if exists public.create_post(text, text, text, boolean);
create or replace function public.create_post(p_body text, p_category text default null, p_intent text default null, p_fade boolean default false, p_allow_dm boolean default false) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v uuid; a text;
begin
  perform public._assert_can_post();
  perform public._rl_check('post', 10, 3600, 'You are posting a lot. Please try again a little later.');
  if (select count(*) from public.posts where account_id = auth.uid() and created_at > now() - interval '24 hours') >= 20 then
    raise exception 'You can write up to 20 posts a day.'; end if;
  a := public._post_alias(auth.uid());
  insert into public.posts(account_id, alias, body, category, intent, expires_at, allow_dm)
    values (auth.uid(), a, btrim(p_body), nullif(p_category, ''), nullif(p_intent, ''), case when p_fade then now() + interval '24 hours' end, coalesce(p_allow_dm, false)) returning id into v;
  insert into public.post_aliases(post_id, account_id, alias) values (v, auth.uid(), a);
  perform public._touch_day(auth.uid());
  return v;
end $$;

-- the JSON the app reads gets: can I message the writer? / is it on for me? ---------------------------------------------
create or replace function public._post_json(p public.posts) returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', p.id, 'alias', p.alias, 'body', p.body, 'category', p.category, 'intent', p.intent, 'created_at', p.created_at,
    'edited', p.edited_at is not null, 'fades_at', p.expires_at, 'is_mine', p.account_id = auth.uid(),
    'allow_dm', p.allow_dm,
    'main_count', (select count(*) from public.daily_reactions r where r.kind = 'post' and r.target_id = p.id and r.emoji = 'main'),
    'main_mine', exists (select 1 from public.daily_reactions r where r.kind = 'post' and r.target_id = p.id and r.emoji = 'main' and r.account_id = auth.uid()),
    'reactions', public._reactions_json('post', p.id),
    'comments', (select count(*) from public.post_comments c where c.post_id = p.id and not c.hidden),
    'seed', left(md5(p.id::text), 6)) $$;

create or replace function public.list_comments(p_post uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare owner uuid;
begin
  perform public._assert_ok();
  select account_id into owner from public.posts where id = p_post and not hidden and (expires_at is null or expires_at > now());
  if owner is null then raise exception 'This post is no longer available.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'alias', c.alias, 'body', c.body, 'created_at', c.created_at,
            'is_author', c.account_id = owner, 'is_mine', c.account_id = auth.uid(),
            'allow_dm', coalesce((select a.allow_dm from public.post_aliases a where a.post_id = p_post and a.account_id = c.account_id), false)) order by c.created_at)
     from (select * from public.post_comments where post_id = p_post and not hidden order by created_at limit 300) c), '[]'::jsonb);
end $$;

create or replace function public.my_thread_dm(p_post uuid) returns boolean
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((select allow_dm from public.post_aliases where post_id = p_post and account_id = auth.uid()), false);
end $$;

-- requests list: show WHY someone is asking, never who they are elsewhere --------------------------------------------------
create or replace function public.list_dm_requests() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return jsonb_build_object(
    'incoming', coalesce((select jsonb_agg(jsonb_build_object('id', r.id,
                   'username', coalesce(fi.username, r.from_label, 'Someone'), 'avatar', fi.avatar,
                   'origin', r.origin,
                   'context', case r.origin when 'post' then 'Request from your post' when 'comment' then 'Request from your comment' else null end,
                   'post_excerpt', case when r.origin in ('post','comment') then left((select p.body from public.posts p where p.id = r.via_post_id), 80) end,
                   'group_name', g.name, 'created_at', r.created_at) order by r.created_at desc)
                 from public.dm_requests r left join public.group_identities fi on fi.id = r.from_identity_id
                 left join public.groups g on g.id = r.via_group_id
                where r.to_account = auth.uid() and r.status = 'pending'), '[]'::jsonb),
    'outgoing', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'username', coalesce(ti.username, 'Post author'), 'avatar', ti.avatar,
                   'origin', r.origin, 'group_name', g.name, 'status', r.status, 'created_at', r.created_at) order by r.created_at desc)
                 from public.dm_requests r left join public.group_identities ti on ti.id = r.to_identity_id
                 left join public.groups g on g.id = r.via_group_id
                where r.from_account = auth.uid() and r.created_at > now() - interval '30 days' and r.status in ('pending','accepted','declined')), '[]'::jsonb));
end $$;

-- block and report straight from a request (never reveals the sender's other names) -------------------------------------------
create or replace function public.block_dm_requester(p_request uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.dm_requests;
begin
  perform public._assert_ok();
  select * into r from public.dm_requests where id = p_request and to_account = auth.uid();
  if not found then raise exception 'Request not found.'; end if;
  insert into public.blocks(blocker, blocked, context, scope_id, blocked_identity_id, label)
    values (auth.uid(), r.from_account, 'dm', r.id, r.id, coalesce(r.from_label, 'Private chat request') || ' · message request');
  update public.dm_requests set status = 'declined', responded_at = now() where from_account = r.from_account and to_account = auth.uid() and status = 'pending';
end $$;

do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('request_dm_via_post','request_dm_via_comment','set_post_dm','set_comment_dm','create_post','list_comments','my_thread_dm','list_dm_requests','block_dm_requester','send_dm_request') loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname in ('_dm_request_quota','_request_dm_core','_post_json') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
