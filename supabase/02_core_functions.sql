-- =====================================================================
-- UNSAID  ·  02_core_functions.sql
-- Helpers, identity generation, accounts, groups, invites.
-- Convention: functions starting with "_" are INTERNAL (never granted to
-- API roles). Everything else is callable by signed-in users and performs
-- its own authorisation checks.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------
create or replace function public._effective_status(p_account uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select case when a.status in ('suspended','restricted')
               and a.status_until is not null and a.status_until <= now()
              then 'active' else a.status end
  from public.accounts a where a.id = p_account
$$;

-- Unique pseudonym generator. Format User_XXXXXX (6 digits; widens to 7-9
-- digits automatically if the namespace becomes crowded).
-- Uniqueness: global for general identities, per-group for group identities,
-- per-conversation for DM aliases, and never repeated for the same account
-- across contexts (identity_ledger).
create or replace function public._gen_username(p_account uuid, p_scope text, p_scope_id uuid) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare cand text; n int := 0; digits int;
begin
  loop
    n := n + 1;
    if n > 400 then raise exception 'Could not generate a unique username'; end if;
    digits := 6 + least(3, n / 30);
    cand := 'User_' || lpad(floor(random() * (10 ^ digits - 10 ^ (digits - 1)) + 10 ^ (digits - 1))::bigint::text, digits, '0');
    if p_scope = 'general' and exists (select 1 from public.general_identities where username = cand) then continue; end if;
    if p_scope = 'group' and exists (select 1 from public.group_identities where group_id = p_scope_id and username = cand) then continue; end if;
    if p_scope = 'dm' and exists (select 1 from public.dm_aliases where conversation_id = p_scope_id and username = cand) then continue; end if;
    begin
      insert into public.identity_ledger(account_id, username) values (p_account, cand);
      return cand;
    exception when unique_violation then
      continue;
    end;
  end loop;
end $$;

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

create or replace function public._notif_enabled(p_account uuid, p_type text) returns boolean
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s public.account_settings;
begin
  select * into s from public.account_settings where account_id = p_account;
  if not found then return true; end if;
  return case p_type
    when 'group_message' then s.notify_group_messages
    when 'reply'         then s.notify_replies
    when 'reaction'      then s.notify_reactions
    when 'invite'        then s.notify_invites
    when 'membership'    then s.notify_invites
    when 'join_request'  then s.notify_invites
    when 'dm_request'    then s.notify_dm
    when 'dm_accept'     then s.notify_dm
    when 'dm_message'    then s.notify_dm
    when 'announcement'  then s.notify_announcements
    else true end;
end $$;

create or replace function public._push(p_account uuid, p_type text, p_title text, p_body text,
                                        p_link text, p_data jsonb default '{}'::jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if p_account is null or not public._notif_enabled(p_account, p_type) then return; end if;
  insert into public.notifications(account_id, type, title, body, link, data)
  values (p_account, p_type, p_title, p_body, p_link, p_data);
end $$;

-- One rolling unread notification per (type, key) -> "3 new messages"
create or replace function public._bump(p_account uuid, p_type text, p_key text, p_title text,
                                        p_body text, p_link text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if p_account is null or not public._notif_enabled(p_account, p_type) then return; end if;
  update public.notifications set
    data = jsonb_set(data, '{count}', to_jsonb(coalesce((data->>'count')::int, 1) + 1)),
    body = (coalesce((data->>'count')::int, 1) + 1) || ' new messages',
    created_at = now()
  where account_id = p_account and type = p_type and not read and data->>'key' = p_key;
  if not found then
    insert into public.notifications(account_id, type, title, body, link, data)
    values (p_account, p_type, p_title, p_body, p_link, jsonb_build_object('key', p_key, 'count', 1));
  end if;
end $$;

create or replace function public._assert_ok() returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then raise exception 'Please sign in.' using errcode = '28000'; end if;
  if coalesce(public._effective_status(auth.uid()), 'none') not in ('active','restricted') then
    raise exception 'Your account is not available.' using errcode = '42501';
  end if;
end $$;

create or replace function public._assert_can_post() returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then raise exception 'Please sign in.' using errcode = '28000'; end if;
  if coalesce(public._effective_status(auth.uid()), 'none') <> 'active' then
    raise exception 'Your account is restricted and cannot perform this action.' using errcode = '42501';
  end if;
end $$;

create or replace function public._assert_admin() returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not public.is_platform_admin() then
    raise exception 'Not found' using errcode = '42501';
  end if;
end $$;

create or replace function public._audit(p_action text, p_entity text, p_entity_id text, p_meta jsonb default '{}'::jsonb) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into public.audit_logs(actor, action, entity, entity_id, meta) values (auth.uid(), p_action, p_entity, p_entity_id, p_meta)
$$;

-- ---------------------------------------------------------------------
-- Helpers used by RLS policies (granted; they only describe the CALLER)
-- ---------------------------------------------------------------------
create or replace function public.auth_ok() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(public._effective_status(auth.uid()) in ('active','restricted'), false)
$$;

create or replace function public.can_post() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(public._effective_status(auth.uid()) = 'active', false)
$$;

create or replace function public.is_platform_admin() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.admin_roles where account_id = auth.uid())
     and coalesce(public._effective_status(auth.uid()) = 'active', false)
$$;

create or replace function public.group_role(p_group uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select gm.role from public.group_members gm
  where gm.group_id = p_group and gm.account_id = auth.uid() and gm.status = 'active' and public.auth_ok()
$$;

create or replace function public.is_group_member(p_group uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select public.group_role(p_group) is not null
$$;

create or replace function public.is_group_staff(p_group uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(public.group_role(p_group) in ('admin','moderator'), false)
$$;

create or replace function public.has_pending_request(p_group uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.group_members
                 where group_id = p_group and account_id = auth.uid() and status = 'pending') and public.auth_ok()
$$;

create or replace function public.is_dm_participant(p_conv uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select public.auth_ok() and exists (select 1 from public.dm_participants
         where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null)
$$;

-- true only for identities the CALLER blocked (cannot be used to probe others)
create or replace function public.identity_blocked(p_identity uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.blocks where blocker = auth.uid() and blocked_identity_id = p_identity)
$$;

-- ---------------------------------------------------------------------
-- New user bootstrap: account + settings + general anonymous username
-- ---------------------------------------------------------------------
create or replace function public._handle_new_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare is_banned boolean;
begin
  select exists (select 1 from public.banned_identifiers where email_hash = encode(sha256(convert_to(lower(coalesce(new.email, '')), 'utf8')), 'hex'))
    into is_banned;
  insert into public.accounts(id, status, status_reason)
    values (new.id, case when is_banned then 'banned' else 'active' end,
            case when is_banned then 'This email address was permanently banned.' end);
  insert into public.account_settings(account_id) values (new.id);
  insert into public.general_identities(account_id, username)
    values (new.id, public._gen_username(new.id, 'general', null));
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public._handle_new_user();

-- Backfill for users that existed before this script ran
insert into public.accounts(id) select id from auth.users on conflict do nothing;
insert into public.account_settings(account_id) select id from public.accounts on conflict do nothing;
insert into public.general_identities(account_id, username)
  select a.id, public._gen_username(a.id, 'general', null) from public.accounts a
  where not exists (select 1 from public.general_identities g where g.account_id = a.id);

-- ---------------------------------------------------------------------
-- Account RPCs
-- ---------------------------------------------------------------------
create or replace function public.my_account() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.accounts; g public.general_identities; s public.account_settings;
begin
  if auth.uid() is null then raise exception 'Please sign in.' using errcode = '28000'; end if;
  select * into a from public.accounts where id = auth.uid();
  if not found then raise exception 'Account not found.'; end if;
  update public.accounts set last_seen_at = now()
   where id = a.id and (last_seen_at is null or last_seen_at < now() - interval '5 minutes');
  select * into g from public.general_identities where account_id = a.id;
  select * into s from public.account_settings where account_id = a.id;
  return jsonb_build_object(
    'username', g.username, 'bio', g.bio, 'avatar', g.avatar,
    'status', public._effective_status(a.id),
    'status_reason', a.status_reason, 'status_until', a.status_until,
    'is_admin', exists (select 1 from public.admin_roles where account_id = a.id),
    'settings', to_jsonb(s) - 'account_id',
    'created_at', a.created_at);
end $$;

create or replace function public.update_my_profile(p_bio text, p_avatar smallint) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.general_identities set bio = nullif(btrim(p_bio), ''), avatar = p_avatar where account_id = auth.uid();
end $$;

create or replace function public.update_settings(p_settings jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.account_settings set
    dm_policy             = coalesce(p_settings->>'dm_policy', dm_policy),
    notify_group_messages = coalesce((p_settings->>'notify_group_messages')::boolean, notify_group_messages),
    notify_replies        = coalesce((p_settings->>'notify_replies')::boolean, notify_replies),
    notify_reactions      = coalesce((p_settings->>'notify_reactions')::boolean, notify_reactions),
    notify_invites        = coalesce((p_settings->>'notify_invites')::boolean, notify_invites),
    notify_dm             = coalesce((p_settings->>'notify_dm')::boolean, notify_dm),
    notify_announcements  = coalesce((p_settings->>'notify_announcements')::boolean, notify_announcements)
  where account_id = auth.uid();
end $$;

create or replace function public.deactivate_account() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if public._effective_status(auth.uid()) <> 'active' then
    raise exception 'Only active accounts can be deactivated.' using errcode = '42501';
  end if;
  update public.accounts set status = 'deactivated' where id = auth.uid();
end $$;

create or replace function public.reactivate_account() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.accounts set status = 'active' where id = auth.uid() and status = 'deactivated';
end $$;

create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then raise exception 'Please sign in.' using errcode = '28000'; end if;
  -- a banned/suspended user may not escape moderation by deleting
  if public._effective_status(auth.uid()) in ('suspended','banned') then
    raise exception 'This account cannot be deleted while under moderation.' using errcode = '42501';
  end if;
  delete from auth.users where id = auth.uid();   -- cascades through every private table
end $$;

-- ---------------------------------------------------------------------
-- Group helpers
-- ---------------------------------------------------------------------
-- Create (or reuse) the member row + identity of an account in a group.
create or replace function public._ensure_member(p_group uuid, p_account uuid, p_status text, p_role text default 'member') returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_identity uuid;
begin
  select identity_id into v_identity from public.group_members where group_id = p_group and account_id = p_account;
  if v_identity is null then
    insert into public.group_identities(group_id, username)
      values (p_group, public._gen_username(p_account, 'group', p_group)) returning id into v_identity;
    insert into public.group_members(group_id, account_id, identity_id, role, status)
      values (p_group, p_account, v_identity, p_role, p_status);
  else
    update public.group_members set status = p_status, last_read_at = now()
     where group_id = p_group and account_id = p_account and status <> p_status;
  end if;
  return v_identity;
end $$;

create or replace function public._group_staff_accounts(p_group uuid) returns setof uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select account_id from public.group_members where group_id = p_group and status = 'active' and role in ('admin','moderator')
$$;

-- caller must outrank target; returns target account
create or replace function public._manage_target(p_group uuid, p_identity uuid) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me text; t public.group_members;
begin
  perform public._assert_can_post();
  me := public.group_role(p_group);
  if me is null or me = 'member' then raise exception 'Not allowed.' using errcode = '42501'; end if;
  select * into t from public.group_members where group_id = p_group and identity_id = p_identity;
  if not found then raise exception 'Member not found.'; end if;
  if t.account_id = auth.uid() then raise exception 'You cannot do that to yourself.'; end if;
  if t.role = 'admin' or (t.role = 'moderator' and me <> 'admin') then
    raise exception 'You cannot manage this member.' using errcode = '42501';
  end if;
  return t.account_id;
end $$;

-- ---------------------------------------------------------------------
-- Group RPCs
-- ---------------------------------------------------------------------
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

create or replace function public.update_group(p_group uuid, p_name text, p_description text, p_image_path text,
                                               p_category text, p_privacy text, p_join_mode text, p_rules text,
                                               p_posting_policy text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_can_post();
  if public.group_role(p_group) is distinct from 'admin' then raise exception 'Only group admins can do that.' using errcode = '42501'; end if;
  update public.groups set
    name = btrim(p_name), description = nullif(btrim(p_description), ''),
    image_path = coalesce(p_image_path, image_path), category = p_category,
    privacy = p_privacy, join_mode = p_join_mode, rules = nullif(btrim(p_rules), ''),
    posting_policy = p_posting_policy
  where id = p_group;
end $$;

create or replace function public.delete_group(p_group uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_can_post();
  if public.group_role(p_group) is distinct from 'admin' then raise exception 'Only group admins can do that.' using errcode = '42501'; end if;
  delete from public.groups where id = p_group;
end $$;

create or replace function public.join_group(p_group uuid) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare g public.groups; m public.group_members; st text; ident uuid; a uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('join_group', 30, 3600);
  select * into g from public.groups where id = p_group and privacy = 'public';
  if not found then raise exception 'Group not found.'; end if;
  select * into m from public.group_members where group_id = p_group and account_id = auth.uid();
  if found then
    if m.status = 'banned' then raise exception 'You cannot join this group.' using errcode = '42501'; end if;
    if m.status in ('active','pending') then return m.status; end if;
  end if;
  st := case when g.join_mode = 'open' then 'active' else 'pending' end;
  ident := public._ensure_member(p_group, auth.uid(), st);
  if st = 'pending' then
    for a in select public._group_staff_accounts(p_group) loop
      perform public._push(a, 'join_request', g.name, 'A new membership request is waiting.', '#/g/' || p_group || '/info');
    end loop;
  end if;
  return st;
end $$;

create or replace function public.join_via_invite(p_code text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare inv public.group_invites; g public.groups; m public.group_members; st text; a uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('join_invite', 30, 3600);
  select * into inv from public.group_invites where code = p_code and not revoked
     and (expires_at is null or expires_at > now()) and (max_uses is null or uses < max_uses);
  if not found then raise exception 'This invitation link is invalid or has expired.'; end if;
  select * into g from public.groups where id = inv.group_id;
  select * into m from public.group_members where group_id = g.id and account_id = auth.uid();
  if found then
    if m.status = 'banned' then raise exception 'You cannot join this group.' using errcode = '42501'; end if;
    if m.status in ('active','pending') then return jsonb_build_object('group_id', g.id, 'status', m.status); end if;
  end if;
  st := case when inv.requires_approval then 'pending' else 'active' end;
  perform public._ensure_member(g.id, auth.uid(), st);
  update public.group_invites set uses = uses + 1 where id = inv.id;
  if st = 'pending' then
    for a in select public._group_staff_accounts(g.id) loop
      perform public._push(a, 'join_request', g.name, 'A new membership request is waiting.', '#/g/' || g.id || '/info');
    end loop;
  end if;
  return jsonb_build_object('group_id', g.id, 'status', st);
end $$;

create or replace function public.preview_invite(p_code text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare r jsonb;
begin
  perform public._assert_ok();
  select jsonb_build_object('group_id', g.id, 'name', g.name, 'description', g.description, 'image_path', g.image_path,
                            'category', g.category, 'member_count', g.member_count, 'privacy', g.privacy,
                            'requires_approval', i.requires_approval)
    into r
    from public.group_invites i join public.groups g on g.id = i.group_id
   where i.code = p_code and not i.revoked and (i.expires_at is null or i.expires_at > now())
     and (i.max_uses is null or i.uses < i.max_uses);
  return r;
end $$;

create or replace function public.leave_group(p_group uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare me text;
begin
  perform public._assert_ok();
  me := public.group_role(p_group);
  if me is null then
    -- cancel a pending request
    delete from public.group_members where group_id = p_group and account_id = auth.uid() and status = 'pending';
    return;
  end if;
  if me = 'admin' and not exists (select 1 from public.group_members where group_id = p_group and role = 'admin'
                                   and status = 'active' and account_id <> auth.uid()) then
    raise exception 'Promote another admin before leaving, or delete the group.';
  end if;
  update public.group_members set status = 'left', role = 'member' where group_id = p_group and account_id = auth.uid();
end $$;

create or replace function public.get_group_info(p_group uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare g public.groups; m public.group_members; ident public.group_identities;
begin
  perform public._assert_ok();
  select * into g from public.groups where id = p_group;
  if not found then raise exception 'Group not found.'; end if;
  select * into m from public.group_members where group_id = p_group and account_id = auth.uid();
  if g.privacy = 'private' and (m.status is null or m.status not in ('active','pending')) then
    raise exception 'Group not found.';
  end if;
  if m.identity_id is not null and m.status in ('active','pending') then
    select * into ident from public.group_identities where id = m.identity_id;
  end if;
  return jsonb_build_object(
    'id', g.id, 'name', g.name, 'description', g.description, 'image_path', g.image_path, 'category', g.category,
    'privacy', g.privacy, 'join_mode', g.join_mode, 'rules', g.rules, 'posting_policy', g.posting_policy,
    'member_count', g.member_count, 'created_at', g.created_at,
    'my_status', case when m.status in ('active','pending','banned') then m.status end,
    'my_role', case when m.status = 'active' then m.role end,
    'muted', coalesce(m.muted, false),
    'my_identity', case when ident.id is not null then
        jsonb_build_object('id', ident.id, 'username', ident.username, 'bio', ident.bio, 'avatar', ident.avatar) end);
end $$;

create or replace function public.my_groups() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((
    select jsonb_agg(row_to_json(t)::jsonb order by t.sort_at desc) from (
      select g.id, g.name, g.image_path, g.category, g.privacy, g.member_count,
             m.status, m.role, m.muted, i.username as my_username,
             (select count(*) from public.group_messages x
               where x.group_id = g.id and x.created_at > m.last_read_at and x.identity_id <> m.identity_id
                 and x.deleted_at is null and not public.identity_blocked(x.identity_id)) as unread,
             (select jsonb_build_object('username', xi.username, 'body', left(coalesce(x.body, case when x.image_path is not null then '📷 Photo' else '' end), 90), 'created_at', x.created_at)
                from public.group_messages x join public.group_identities xi on xi.id = x.identity_id
               where x.group_id = g.id and x.deleted_at is null and not public.identity_blocked(x.identity_id)
               order by x.created_at desc limit 1) as last_message,
             coalesce((select max(x.created_at) from public.group_messages x where x.group_id = g.id), g.created_at) as sort_at
        from public.group_members m
        join public.groups g on g.id = m.group_id
        join public.group_identities i on i.id = m.identity_id
       where m.account_id = auth.uid() and m.status in ('active','pending')
    ) t), '[]'::jsonb);
end $$;

create or replace function public.mark_group_read(p_group uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.group_members set last_read_at = now() where group_id = p_group and account_id = auth.uid() and status = 'active';
  update public.notifications set read = true
   where account_id = auth.uid() and type = 'group_message' and not read and data->>'key' = p_group::text;
end $$;

create or replace function public.mute_group(p_group uuid, p_muted boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.group_members set muted = p_muted where group_id = p_group and account_id = auth.uid() and status = 'active';
end $$;

-- ----- members & moderation (group level) -----
create or replace function public.list_group_members(p_group uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  if not public.is_group_member(p_group) then raise exception 'Not a member of this group.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('identity_id', i.id, 'username', i.username, 'avatar', i.avatar,
                      'role', m.role, 'is_me', m.account_id = auth.uid()) order by (m.role = 'admin') desc, (m.role = 'moderator') desc, i.username)
                     from public.group_members m join public.group_identities i on i.id = m.identity_id
                    where m.group_id = p_group and m.status = 'active'), '[]'::jsonb);
end $$;

create or replace function public.list_join_requests(p_group uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  if not public.is_group_staff(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('identity_id', i.id, 'username', i.username, 'requested_at', m.joined_at) order by m.joined_at)
                     from public.group_members m join public.group_identities i on i.id = m.identity_id
                    where m.group_id = p_group and m.status = 'pending'), '[]'::jsonb);
end $$;

create or replace function public.resolve_join_request(p_group uuid, p_identity uuid, p_approve boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.group_members; gname text;
begin
  perform public._assert_can_post();
  if not public.is_group_staff(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  select * into m from public.group_members where group_id = p_group and identity_id = p_identity and status = 'pending';
  if not found then raise exception 'Request not found.'; end if;
  select name into gname from public.groups where id = p_group;
  if p_approve then
    update public.group_members set status = 'active', last_read_at = now() where group_id = p_group and identity_id = p_identity;
    perform public._push(m.account_id, 'membership', gname, 'Your request to join was approved.', '#/g/' || p_group);
  else
    delete from public.group_members where group_id = p_group and identity_id = p_identity;
    delete from public.group_identities where id = p_identity;
  end if;
end $$;

create or replace function public.remove_member(p_group uuid, p_identity uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare t uuid;
begin
  t := public._manage_target(p_group, p_identity);
  update public.group_members set status = 'left', role = 'member' where group_id = p_group and account_id = t;
end $$;

create or replace function public.ban_member(p_group uuid, p_identity uuid, p_reason text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare t uuid;
begin
  t := public._manage_target(p_group, p_identity);
  update public.group_members set status = 'banned', role = 'member', ban_reason = nullif(btrim(p_reason), '')
   where group_id = p_group and account_id = t;
end $$;

create or replace function public.unban_member(p_group uuid, p_identity uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_can_post();
  if not public.is_group_staff(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  update public.group_members set status = 'left', ban_reason = null where group_id = p_group and identity_id = p_identity and status = 'banned';
end $$;

create or replace function public.list_banned(p_group uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  if not public.is_group_staff(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('identity_id', i.id, 'username', i.username, 'reason', m.ban_reason) order by i.username)
                     from public.group_members m join public.group_identities i on i.id = m.identity_id
                    where m.group_id = p_group and m.status = 'banned'), '[]'::jsonb);
end $$;

create or replace function public.set_member_role(p_group uuid, p_identity uuid, p_role text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_can_post();
  if public.group_role(p_group) is distinct from 'admin' then raise exception 'Only group admins can do that.' using errcode = '42501'; end if;
  if p_role not in ('admin','moderator','member') then raise exception 'Invalid role.'; end if;
  if exists (select 1 from public.group_members where group_id = p_group and identity_id = p_identity and account_id = auth.uid()) then
    raise exception 'You cannot change your own role.';
  end if;
  update public.group_members set role = p_role where group_id = p_group and identity_id = p_identity and status = 'active';
end $$;

-- ----- invitations -----
create or replace function public.create_invite(p_group uuid, p_hours int default null, p_max_uses int default null,
                                                p_requires_approval boolean default false) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare c text;
begin
  perform public._assert_can_post();
  if not public.is_group_staff(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  insert into public.group_invites(group_id, created_by_identity, expires_at, max_uses, requires_approval)
  values (p_group, (select identity_id from public.group_members where group_id = p_group and account_id = auth.uid()),
          case when p_hours is not null then now() + make_interval(hours => p_hours) end, p_max_uses, coalesce(p_requires_approval, false))
  returning code into c;
  return c;
end $$;

create or replace function public.list_invites(p_group uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  if not public.is_group_staff(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'code', code, 'expires_at', expires_at, 'max_uses', max_uses,
                    'uses', uses, 'requires_approval', requires_approval, 'revoked', revoked, 'created_at', created_at) order by created_at desc)
                    from public.group_invites where group_id = p_group and created_by_identity is not null), '[]'::jsonb);
end $$;

create or replace function public.revoke_invite(p_invite uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare g uuid;
begin
  perform public._assert_can_post();
  select group_id into g from public.group_invites where id = p_invite;
  if g is null or not public.is_group_staff(g) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  update public.group_invites set revoked = true where id = p_invite;
end $$;

-- Invite a person by their GENERAL username (which they chose to share).
-- Always answers "ok" so it cannot be used to test whether a username exists.
create or replace function public.invite_user(p_group uuid, p_username text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare g public.groups; target uuid; code text;
begin
  perform public._assert_can_post();
  perform public._rl_check('invite_user', 20, 3600);
  if not public.is_group_member(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  select * into g from public.groups where id = p_group;
  if g.privacy = 'private' and not public.is_group_staff(p_group) then
    raise exception 'Only admins and moderators can invite to private groups.' using errcode = '42501';
  end if;
  select account_id into target from public.general_identities where username = btrim(p_username);
  if target is not null and target <> auth.uid()
     and not exists (select 1 from public.blocks where (blocker = target and blocked = auth.uid())) then
    insert into public.group_invites(group_id, expires_at, max_uses) values (p_group, now() + interval '7 days', 1) returning group_invites.code into code;
    perform public._push(target, 'invite', 'Invitation to ' || g.name, 'A member invited you to join this group.', '#/join/' || code);
  end if;
  return 'ok';
end $$;
