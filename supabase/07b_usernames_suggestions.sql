-- UNSAID . 07b_usernames_suggestions.sql  (step 2 of 3: new usernames + suggestion box)
-- Run these three in order in the Supabase SQL Editor: 07a, then 07b, then 07c. Each is safe to run again.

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

