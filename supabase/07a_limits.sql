-- UNSAID . 07a_limits.sql  (step 1 of 3: private-chat and group limits)
-- Run these three in order in the Supabase SQL Editor: 07a, then 07b, then 07c. Each is safe to run again.

-- ##################### PART A : LIMITS #####################
-- who created each group (server-side only)
alter table public.groups add column if not exists created_by uuid references auth.users(id) on delete set null;
-- existing groups: treat the earliest admin member as the creator
update public.groups g set created_by = (
  select m.account_id from public.group_members m
   where m.group_id = g.id and m.role = 'admin' order by m.joined_at asc limit 1)
 where g.created_by is null;

-- the rate-limit helper now accepts a friendly message
drop function if exists public._rl_check(text, int, int);
create or replace function public._rl_check(p_action text, p_max int, p_seconds int, p_msg text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  select count(*) into n from public.rate_events
   where account_id = auth.uid() and action = p_action
     and created_at > now() - make_interval(secs => p_seconds);
  if n >= p_max then
    raise exception '%', coalesce(p_msg, 'Too many requests. Please slow down and try again shortly.') using errcode = 'P0429';
  end if;
  insert into public.rate_events(account_id, action) values (auth.uid(), p_action);
  if random() < 0.02 then
    delete from public.rate_events where created_at < now() - interval '1 day';
  end if;
end $$;
revoke all on function public._rl_check(text, int, int, text) from public, anon, authenticated;

create or replace function public.create_group(p_name text, p_description text, p_image_path text, p_category text,
                                               p_privacy text, p_join_mode text, p_rules text) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare g uuid; v_ident uuid;
begin
  perform public._assert_can_post();
  -- Limits: at most 3 groups at a time per person, and at most 3 new groups per day.
  if (select count(*) from public.groups where created_by = auth.uid()) >= 3 then
    raise exception 'You can have up to 3 groups. Delete one you no longer need to create another.' using errcode = 'P0429';
  end if;
  perform public._rl_check('create_group', 3, 86400, 'You can create up to 3 groups per day. Try again tomorrow.');
  insert into public.groups(name, description, image_path, category, privacy, join_mode, rules, created_by)
  values (btrim(p_name), nullif(btrim(p_description), ''), p_image_path, p_category,
          coalesce(p_privacy, 'public'), coalesce(p_join_mode, 'open'), nullif(btrim(p_rules), ''), auth.uid())
  returning id into g;
  v_ident := public._ensure_member(g, auth.uid(), 'active', 'admin');
  insert into public.group_invites(group_id, created_by_identity) values (g, v_ident);
  return g;
end $$;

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

