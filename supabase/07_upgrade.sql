-- =====================================================================
-- UNSAID . 07_upgrade.sql   -- RUN THIS ONCE on a database that already has 01-05.
-- Safe to run again. Nothing is deleted: existing accounts, groups, messages,
-- replies and private chats keep working.
--
--  PART A  Limits ......... max 5 new private-chat requests / 12 h,
--                           max 3 groups per person, max 3 new groups / day
--  PART B  Usernames ...... SilentMoon27-style names replace User_123456
--                           (existing users are migrated), plus the suggestion box
--  PART C  Security ....... email must be verified, login sessions, suspicious-
--                           activity flags, sign out other devices, admin revoke
-- =====================================================================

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

-- ##################### PART B : USERNAMES + SUGGESTION BOX #####################
-- ---------------------------------------------------------------------
-- 1. USERNAMES
-- ---------------------------------------------------------------------

-- allow both old and new formats while we migrate
alter table public.general_identities drop constraint if exists general_identities_username_check;
alter table public.group_identities   drop constraint if exists group_identities_username_check;
alter table public.dm_aliases         drop constraint if exists dm_aliases_username_check;
alter table public.general_identities drop constraint if exists username_format;
alter table public.group_identities   drop constraint if exists username_format;
alter table public.dm_aliases         drop constraint if exists username_format;
alter table public.general_identities add constraint username_format check (username ~ '^[A-Za-z][A-Za-z0-9]{3,31}$') not valid;
alter table public.group_identities   add constraint username_format check (username ~ '^[A-Za-z][A-Za-z0-9]{3,31}$') not valid;
alter table public.dm_aliases         add constraint username_format check (username ~ '^[A-Za-z][A-Za-z0-9]{3,31}$') not valid;

-- Generator: Adjective + Noun + number, no spaces. Unique per context (case-insensitive),
-- and one account never holds the same name in two contexts (identity_ledger).
-- Uses no personal information at all.
create or replace function public._gen_username(p_account uuid, p_scope text, p_scope_id uuid) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  adj  text[] := array['Amber','Autumn','Blue','Brave','Bright','Calm','Clever','Cobalt','Cosmic','Crimson','Curious','Daring','Distant','Dreamy','Drifting','Dusky','Eager','Echoing','Elusive','Faded','Fading','Faint','Fierce','Foggy','Frosty','Gentle','Gleaming','Glowing','Golden','Hazy','Hidden','Honey','Humble','Hushed','Idle','Inky','Ivory','Jade','Jolly','Kind','Lazy','Lilac','Little','Lonely','Lost','Lucky','Lunar','Mellow','Merry','Midnight','Misty','Mossy','Mystic','Nameless','Neon','Nimble','Noble','Opal','Pale','Pastel','Patient','Proud','Quiet','Radiant','Rainy','Restless','Rusty','Sable','Sandy','Satin','Scarlet','Secret','Serene','Shadowy','Shy','Silent','Silver','Sincere','Sleepy','Slow','Smoky','Soft','Solar','Somber','Spirited','Starry','Steady','Still','Stormy','Subtle','Summer','Sunlit','Swift','Tender','Thorny','Timid','Twilight','Velvet','Violet','Wandering','Warm','Weary','Whispering','Wild','Winter','Wistful'];
  noun text[] := array['Anchor','Aura','Aurora','Beacon','Bloom','Breeze','Cactus','Canyon','Cedar','Cinder','Cloud','Clover','Comet','Compass','Coral','Crow','Dawn','Dew','Dolphin','Dragonfly','Dusk','Echo','Ember','Falcon','Feather','Fern','Firefly','Fjord','Flame','Fox','Frost','Garden','Glacier','Grove','Harbor','Harvest','Hawk','Heron','Hollow','Horizon','Island','Ivy','Jasmine','Kite','Lagoon','Lantern','Lark','Leaf','Lighthouse','Lily','Lotus','Maple','Marsh','Meadow','Mirage','Mist','Moon','Moth','Nebula','Night','Oak','Ocean','Orbit','Otter','Owl','Path','Pearl','Pebble','Petal','Pine','Pond','Quill','Rain','Raven','Reed','Ridge','River','Robin','Sage','Shadow','Shore','Sky','Spark','Sparrow','Spruce','Star','Stone','Storm','Stream','Summit','Sun','Swan','Thistle','Thunder','Tide','Trail','Tulip','Valley','Wave','Whisper','Willow','Wind','Wolf','Wren','Zephyr'];
  cand text; n int := 0; digits int;
begin
  loop
    n := n + 1;
    if n > 600 then raise exception 'Could not generate a unique username'; end if;
    digits := 2 + least(2, n / 60);   -- 2 digits, widening to 3 then 4 only if the space gets crowded
    cand := adj[1 + floor(random() * array_length(adj, 1))::int]
         || noun[1 + floor(random() * array_length(noun, 1))::int]
         || lpad(floor(random() * (10 ^ digits - 10 ^ (digits - 1)) + 10 ^ (digits - 1))::bigint::text, digits, '0');
    if p_scope = 'general' and exists (select 1 from public.general_identities where lower(username) = lower(cand)) then continue; end if;
    if p_scope = 'group'   and exists (select 1 from public.group_identities where group_id = p_scope_id and lower(username) = lower(cand)) then continue; end if;
    if p_scope = 'dm'      and exists (select 1 from public.dm_aliases where conversation_id = p_scope_id and lower(username) = lower(cand)) then continue; end if;
    if p_account is null then return cand; end if;
    begin
      insert into public.identity_ledger(account_id, username) values (p_account, cand);
      return cand;
    exception when unique_violation then
      continue;
    end;
  end loop;
end $$;

-- migrate every existing User_123456 name (identities keep their IDs, so every message,
-- reply, membership and chat keeps pointing at the right person; only the label changes)
do $$
declare r record; newn text;
begin
  for r in select account_id from public.general_identities where username ~ '^User_[0-9]+$' loop
    newn := public._gen_username(r.account_id, 'general', null);
    update public.general_identities set username = newn where account_id = r.account_id;
  end loop;

  for r in select i.id, i.group_id, m.account_id, i.username as old_name
             from public.group_identities i left join public.group_members m on m.identity_id = i.id
            where i.username ~ '^User_[0-9]+$' loop
    newn := public._gen_username(r.account_id, 'group', r.group_id);
    update public.group_identities set username = newn where id = r.id;
    update public.blocks set label = replace(label, r.old_name, newn) where context = 'group' and blocked_identity_id = r.id;
  end loop;

  for r in select a.id, a.conversation_id, p.account_id, a.username as old_name
             from public.dm_aliases a left join public.dm_participants p on p.alias_id = a.id
            where a.username ~ '^User_[0-9]+$' loop
    newn := public._gen_username(r.account_id, 'dm', r.conversation_id);
    update public.dm_aliases set username = newn where id = r.id;
    update public.blocks set label = replace(label, r.old_name, newn) where context = 'dm' and blocked_identity_id = r.id;
  end loop;

  -- old names inside stored notification text no longer match anyone
  update public.notifications
     set title = regexp_replace(title, 'User_[0-9]+', 'Someone', 'g'),
         body  = regexp_replace(body,  'User_[0-9]+', 'Someone', 'g')
   where title ~ 'User_[0-9]+' or body ~ 'User_[0-9]+';
end $$;

alter table public.general_identities validate constraint username_format;
alter table public.group_identities   validate constraint username_format;
alter table public.dm_aliases         validate constraint username_format;

-- stronger uniqueness: names are unique regardless of capital letters
create unique index if not exists general_username_lower_idx on public.general_identities (lower(username));
create unique index if not exists group_username_lower_idx   on public.group_identities (group_id, lower(username));
create unique index if not exists dm_username_lower_idx      on public.dm_aliases (conversation_id, lower(username));

-- inviting by username is not case sensitive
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
  select account_id into target from public.general_identities where lower(username) = lower(btrim(p_username));
  if target is not null and target <> auth.uid()
     and not exists (select 1 from public.blocks where (blocker = target and blocked = auth.uid())) then
    insert into public.group_invites(group_id, expires_at, max_uses) values (p_group, now() + interval '7 days', 1) returning group_invites.code into code;
    perform public._push(target, 'invite', 'Invitation to ' || g.name, 'A member invited you to join this group.', '#/join/' || code);
  end if;
  return 'ok';
end $$;

-- ---------------------------------------------------------------------
-- 2. SUGGESTION BOX
-- ---------------------------------------------------------------------
create table if not exists public.suggestions (
  id          uuid primary key default gen_random_uuid(),
  account_id  uuid references public.accounts(id) on delete set null,   -- kept only for abuse control; never shown to admins
  category    text not null default 'idea' check (category in ('idea','problem','other')),
  body        text not null check (char_length(body) between 10 and 1000),
  status      text not null default 'new' check (status in ('new','reviewed','planned','done','dismissed')),
  admin_note  text check (char_length(admin_note) <= 500),
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz
);
create index if not exists suggestions_status_idx on public.suggestions (status, created_at desc);
alter table public.suggestions enable row level security;
revoke all on table public.suggestions from anon, authenticated;

create or replace function public.submit_suggestion(p_category text, p_body text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare b text := btrim(coalesce(p_body, ''));
begin
  perform public._assert_can_post();
  if char_length(b) < 10 then raise exception 'Please write at least 10 characters so we can understand your idea.'; end if;
  if char_length(b) > 1000 then raise exception 'Please keep suggestions under 1000 characters.'; end if;
  if coalesce(p_category, 'idea') not in ('idea','problem','other') then raise exception 'Invalid category.'; end if;
  -- an identical suggestion sent again today is accepted silently and not stored twice
  if exists (select 1 from public.suggestions where account_id = auth.uid() and body = b and created_at > now() - interval '1 day') then return 'ok'; end if;
  perform public._rl_check('suggestion', 3, 86400, 'You can send up to 3 suggestions a day. Thank you for helping us improve!');
  insert into public.suggestions(account_id, category, body) values (auth.uid(), coalesce(p_category, 'idea'), b);
  return 'ok';
end $$;

-- Admins see the text, never who wrote it.
create or replace function public.admin_list_suggestions(p_status text default null, p_limit int default 100) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  return jsonb_build_object(
    'counts', (select coalesce(jsonb_object_agg(status, c), '{}'::jsonb) from (select status, count(*) c from public.suggestions group by status) x),
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'category', category, 'body', body, 'status', status, 'admin_note', admin_note, 'created_at', created_at) order by created_at desc)
                         from (select * from public.suggestions where (p_status is null or p_status = '' or status = p_status)
                                order by created_at desc limit least(greatest(p_limit, 1), 200)) s), '[]'::jsonb));
end $$;

create or replace function public.admin_update_suggestion(p_id uuid, p_status text, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  if p_status not in ('new','reviewed','planned','done','dismissed') then raise exception 'Invalid status.'; end if;
  update public.suggestions set status = p_status, admin_note = nullif(left(btrim(coalesce(p_note, '')), 500), ''), reviewed_at = now() where id = p_id;
  perform public._audit('review_suggestion', 'suggestion', p_id::text, jsonb_build_object('status', p_status));
end $$;

-- ---------------------------------------------------------------------
-- permissions for everything this file added
-- ---------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('submit_suggestion','admin_list_suggestions','admin_update_suggestion','invite_user') loop
    execute format('revoke all on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;
end $$;
revoke all on function public._gen_username(uuid, text, uuid) from public, anon, authenticated;

-- ##################### PART C : SECURITY (verified email, sessions, flags) #####################
-- ---------------------------------------------------------------------
-- 1. Sessions table
-- ---------------------------------------------------------------------
create table if not exists public.account_sessions (
  id              uuid primary key default gen_random_uuid(),
  account_id      uuid not null references public.accounts(id) on delete cascade,
  auth_session_id uuid,                       -- the Supabase login session this row belongs to
  client_hash     text not null,              -- hash of a random key kept in that browser (not a fingerprint)
  browser         text,
  os              text,
  device          text,
  created_at      timestamptz not null default now(),
  last_seen_at    timestamptz not null default now(),
  revoked_at      timestamptz,
  revoked_by      text check (revoked_by in ('user','admin')),
  unique (account_id, client_hash)
);
create index if not exists account_sessions_account_idx on public.account_sessions (account_id, last_seen_at desc);
create index if not exists account_sessions_auth_idx    on public.account_sessions (auth_session_id);

create table if not exists public.security_flags (
  id          bigint generated always as identity primary key,
  account_id  uuid not null references public.accounts(id) on delete cascade,
  kind        text not null,
  severity    text not null default 'low' check (severity in ('low','medium')),
  detail      jsonb not null default '{}'::jsonb,
  status      text not null default 'open' check (status in ('open','reviewed','dismissed')),
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz
);
create index if not exists security_flags_idx on public.security_flags (status, created_at desc);

alter table public.account_sessions enable row level security;
alter table public.security_flags   enable row level security;
revoke all on table public.account_sessions, public.security_flags from anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Account status now also covers "email not verified" and "session revoked"
-- ---------------------------------------------------------------------
create or replace function public._session_revoked() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.account_sessions s
     where s.account_id = auth.uid() and s.revoked_at is not null and s.auth_session_id is not null
       and s.auth_session_id::text = (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'session_id'))
$$;

create or replace function public._effective_status(p_account uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select case
           when not exists (select 1 from auth.users u where u.id = p_account and u.email_confirmed_at is not null) then 'unverified'
           when p_account = auth.uid() and public._session_revoked() then 'signed_out'
           when a.status in ('suspended','restricted') and a.status_until is not null and a.status_until <= now() then 'active'
           else a.status end
  from public.accounts a where a.id = p_account
$$;

-- ---------------------------------------------------------------------
-- 3. Reading the browser family (coarse on purpose)
-- ---------------------------------------------------------------------
create or replace function public._ua_info(p_ua text) returns jsonb
language sql immutable as $$
  select jsonb_build_object(
    'browser', case when p_ua ~ 'Edg(e|A|iOS)?/' then 'Edge' when p_ua ~ 'OPR/|Opera' then 'Opera' when p_ua ~ 'SamsungBrowser' then 'Samsung Internet'
                    when p_ua ~ 'Firefox/|FxiOS' then 'Firefox' when p_ua ~ 'Chrome/|CriOS' then 'Chrome' when p_ua ~ 'Safari/' then 'Safari' else 'Other' end,
    'os',      case when p_ua ~ 'iPhone|iPad|iPod' then 'iOS' when p_ua ~ 'Android' then 'Android' when p_ua ~ 'Windows' then 'Windows'
                    when p_ua ~ 'Mac OS X|Macintosh' then 'macOS' when p_ua ~ 'CrOS' then 'ChromeOS' when p_ua ~ 'Linux' then 'Linux' else 'Other' end,
    'device',  case when p_ua ~ 'iPad|Tablet' then 'tablet' when p_ua ~ 'Mobi|Android|iPhone' then 'mobile' else 'desktop' end)
$$;

-- ---------------------------------------------------------------------
-- 4. Flags: patterns worth a human look. Nothing here blocks anyone.
-- ---------------------------------------------------------------------
create or replace function public._flag(p_account uuid, p_kind text, p_severity text, p_detail jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.security_flags where account_id = p_account and kind = p_kind
               and (status = 'open' or created_at > now() - interval '7 days')) then return; end if;
  insert into public.security_flags(account_id, kind, severity, detail) values (p_account, p_kind, p_severity, p_detail);
end $$;

create or replace function public._detect_session_flags(p_account uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare n_active int; n_new int; n_kinds int;
begin
  select count(*) into n_active from public.account_sessions where account_id = p_account and revoked_at is null and last_seen_at > now() - interval '30 days';
  select count(*) into n_new from public.account_sessions where account_id = p_account and created_at > now() - interval '1 hour';
  select count(distinct coalesce(browser,'') || '/' || coalesce(os,'')) into n_kinds
    from public.account_sessions where account_id = p_account and revoked_at is null and last_seen_at > now() - interval '24 hours';
  if n_active >= 4 then perform public._flag(p_account, 'many_active_sessions', 'low', jsonb_build_object('active_sessions', n_active)); end if;
  if n_new >= 3 then perform public._flag(p_account, 'rapid_new_sessions', 'medium', jsonb_build_object('new_in_last_hour', n_new)); end if;
  if n_kinds >= 3 then perform public._flag(p_account, 'many_browsers_24h', 'medium', jsonb_build_object('browser_system_combinations', n_kinds)); end if;
end $$;

-- ---------------------------------------------------------------------
-- 5. For signed-in people
-- ---------------------------------------------------------------------
create or replace function public.register_session(p_client_key text, p_user_agent text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare h text; sid uuid; info jsonb; s public.account_sessions; ua text := left(coalesce(p_user_agent, ''), 400);
begin
  perform public._assert_ok();
  if p_client_key is null or char_length(p_client_key) not between 16 and 100 then raise exception 'Invalid request.'; end if;
  perform public._rl_check('session_register', 60, 3600);
  h := encode(sha256(convert_to(p_client_key, 'utf8')), 'hex');
  begin sid := (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'session_id')::uuid; exception when others then sid := null; end;
  info := public._ua_info(ua);
  select * into s from public.account_sessions where account_id = auth.uid() and client_hash = h;
  if not found then
    insert into public.account_sessions(account_id, auth_session_id, client_hash, browser, os, device)
    values (auth.uid(), sid, h, info->>'browser', info->>'os', info->>'device');
  elsif s.revoked_at is not null and sid is not null and s.auth_session_id is not distinct from sid then
    return jsonb_build_object('revoked', true);                      -- same login that was revoked
  else
    update public.account_sessions
       set auth_session_id = coalesce(sid, auth_session_id), last_seen_at = now(),
           browser = info->>'browser', os = info->>'os', device = info->>'device',
           created_at = case when revoked_at is not null then now() else created_at end,
           revoked_at = null, revoked_by = null
     where id = s.id;
  end if;
  delete from public.account_sessions where last_seen_at < now() - interval '90 days';
  perform public._detect_session_flags(auth.uid());
  return jsonb_build_object('revoked', false);
end $$;

create or replace function public.touch_session(p_client_key text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare h text; s public.account_sessions;
begin
  if auth.uid() is null then raise exception 'Please sign in.' using errcode = '28000'; end if;
  if p_client_key is null or char_length(p_client_key) not between 16 and 100 then return jsonb_build_object('known', false, 'revoked', false); end if;
  h := encode(sha256(convert_to(p_client_key, 'utf8')), 'hex');
  select * into s from public.account_sessions where account_id = auth.uid() and client_hash = h;
  if not found then return jsonb_build_object('known', false, 'revoked', false); end if;
  if s.revoked_at is not null then return jsonb_build_object('known', true, 'revoked', true); end if;
  if s.last_seen_at < now() - interval '2 minutes' then update public.account_sessions set last_seen_at = now() where id = s.id; end if;
  return jsonb_build_object('known', true, 'revoked', false);
end $$;

create or replace function public.my_sessions(p_client_key text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare h text := encode(sha256(convert_to(coalesce(p_client_key, ''), 'utf8')), 'hex');
begin
  perform public._assert_ok();
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'browser', browser, 'os', os, 'device', device,
                    'created_at', created_at, 'last_seen_at', last_seen_at, 'current', client_hash = h) order by (client_hash = h) desc, last_seen_at desc)
                    from public.account_sessions where account_id = auth.uid() and revoked_at is null and last_seen_at > now() - interval '90 days'), '[]'::jsonb);
end $$;

create or replace function public._revoke_session(p_session uuid, p_by text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.account_sessions;
begin
  select * into s from public.account_sessions where id = p_session;
  if not found then return; end if;
  update public.account_sessions set revoked_at = now(), revoked_by = p_by where id = p_session;
  -- also end the real login so the browser cannot refresh it (the API already refuses revoked sessions either way)
  begin
    if s.auth_session_id is not null then delete from auth.sessions where id = s.auth_session_id and user_id = s.account_id; end if;
  exception when others then null;
  end;
end $$;

-- Signing out on this device ends its record (so it stops showing as "signed in").
create or replace function public.end_current_session(p_client_key text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare h text := encode(sha256(convert_to(coalesce(p_client_key, ''), 'utf8')), 'hex');
begin
  if auth.uid() is null then return; end if;
  update public.account_sessions set revoked_at = now(), revoked_by = 'user' where account_id = auth.uid() and client_hash = h and revoked_at is null;
end $$;

create or replace function public.revoke_my_session(p_session uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  if not exists (select 1 from public.account_sessions where id = p_session and account_id = auth.uid()) then raise exception 'Not found.'; end if;
  perform public._revoke_session(p_session, 'user');
end $$;

create or replace function public.revoke_my_other_sessions(p_client_key text) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare h text := encode(sha256(convert_to(coalesce(p_client_key, ''), 'utf8')), 'hex'); r record; n int := 0;
begin
  perform public._assert_ok();
  for r in select id from public.account_sessions where account_id = auth.uid() and revoked_at is null and client_hash <> h loop
    perform public._revoke_session(r.id, 'user'); n := n + 1;
  end loop;
  return n;
end $$;

-- ---------------------------------------------------------------------
-- 6. For administrators (everything here is written to the audit log)
-- ---------------------------------------------------------------------
create or replace function public.admin_list_flags(p_status text default 'open', p_limit int default 100) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  perform public._audit('list_security_flags', 'security_flag', null, jsonb_build_object('status', p_status));
  return jsonb_build_object(
    'counts', (select coalesce(jsonb_object_agg(status, c), '{}'::jsonb) from (select status, count(*) c from public.security_flags group by status) x),
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'account_id', f.account_id, 'username', g.username, 'kind', f.kind, 'severity', f.severity,
                         'detail', f.detail, 'status', f.status, 'created_at', f.created_at) order by f.created_at desc)
                       from (select * from public.security_flags where (p_status is null or p_status = '' or status = p_status)
                              order by created_at desc limit least(greatest(p_limit, 1), 200)) f
                       left join public.general_identities g on g.account_id = f.account_id), '[]'::jsonb));
end $$;

create or replace function public.admin_get_sessions(p_account uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  perform public._audit('view_sessions', 'account', p_account::text);
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'browser', browser, 'os', os, 'device', device, 'created_at', created_at,
                    'last_seen_at', last_seen_at, 'revoked_at', revoked_at, 'revoked_by', revoked_by) order by last_seen_at desc)
                    from public.account_sessions where account_id = p_account), '[]'::jsonb);
end $$;

create or replace function public.admin_revoke_session(p_session uuid, p_reason text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare acct uuid;
begin
  perform public._assert_admin();
  select account_id into acct from public.account_sessions where id = p_session;
  if acct is null then raise exception 'Not found.'; end if;
  if exists (select 1 from public.admin_roles where account_id = acct) and acct <> auth.uid() then raise exception 'Platform admins cannot be changed here.'; end if;
  perform public._revoke_session(p_session, 'admin');
  perform public._audit('revoke_session', 'account', acct::text, jsonb_build_object('session', p_session, 'reason', left(coalesce(p_reason, ''), 300)));
end $$;

create or replace function public.admin_review_flag(p_flag bigint, p_status text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  if p_status not in ('open','reviewed','dismissed') then raise exception 'Invalid status.'; end if;
  update public.security_flags set status = p_status, reviewed_at = now() where id = p_flag;
  perform public._audit('review_security_flag', 'security_flag', p_flag::text, jsonb_build_object('status', p_status));
end $$;

-- ---------------------------------------------------------------------
-- permissions for everything this file added
-- ---------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('register_session','touch_session','my_sessions','end_current_session','revoke_my_session','revoke_my_other_sessions',
                  'admin_list_flags','admin_get_sessions','admin_revoke_session','admin_review_flag') loop
    execute format('revoke all on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;
  for r in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('_session_revoked','_ua_info','_flag','_detect_session_flags','_revoke_session') loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
  end loop;
end $$;
