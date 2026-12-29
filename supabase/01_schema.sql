-- =====================================================================
-- UNSAID  ·  01_schema.sql
-- Tables, constraints, indexes, triggers.
-- Run files 01 → 05 in order in the Supabase SQL editor (or run
-- schema_all.sql once). Safe to re-run: uses IF NOT EXISTS / OR REPLACE.
--
-- ANONYMITY MODEL (read this first)
--   * accounts / general_identities / group_members / dm_participants /
--     identity_ledger / blocks / reports are PRIVATE: no API access at all.
--     They are the only places that link an account to an identity.
--   * group_identities and dm_aliases hold ONLY the public pseudonym
--     (User_XXXXXX) of a context. They carry no account reference.
--   * Messages point at an identity row, never at an account.
--   * Clients can only touch data through SECURITY DEFINER functions
--     (see 02-04) or the few RLS-protected tables used for Realtime.
-- =====================================================================

-- Anything created from now on is NOT callable/readable by API roles until
-- explicitly granted (05_security.sql grants only what is needed).
alter default privileges in schema public revoke all on tables from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- Accounts (private internal account record; id == auth.users.id)
-- ---------------------------------------------------------------------
create table if not exists public.accounts (
  id            uuid primary key references auth.users(id) on delete cascade,
  status        text not null default 'active'
                check (status in ('active','restricted','suspended','banned','deactivated')),
  status_reason text,
  status_until  timestamptz,                -- null = indefinite
  created_at    timestamptz not null default now(),
  last_seen_at  timestamptz
);

-- General anonymous identity (default platform identity)
create table if not exists public.general_identities (
  account_id uuid primary key references public.accounts(id) on delete cascade,
  username   text not null unique check (username ~ '^User_[0-9]{6,9}$'),
  bio        text check (char_length(bio) <= 300),
  avatar     smallint check (avatar between 0 and 11),
  created_at timestamptz not null default now()
);

create table if not exists public.account_settings (
  account_id            uuid primary key references public.accounts(id) on delete cascade,
  dm_policy             text    not null default 'everyone' check (dm_policy in ('everyone','nobody')),
  notify_group_messages boolean not null default true,
  notify_replies        boolean not null default true,
  notify_reactions      boolean not null default true,
  notify_invites        boolean not null default true,
  notify_dm             boolean not null default true,
  notify_announcements  boolean not null default true
);

create table if not exists public.admin_roles (
  account_id uuid primary key references public.accounts(id) on delete cascade,
  role       text not null default 'admin' check (role in ('admin','super_admin')),
  granted_at timestamptz not null default now()
);

-- Every username an account has ever been given, across ALL contexts.
-- (account_id, username) unique => a user can never hold the same
-- pseudonym in two different spaces.
create table if not exists public.identity_ledger (
  account_id uuid not null references public.accounts(id) on delete cascade,
  username   text not null,
  primary key (account_id, username)
);

-- Hashes of banned e-mails so a permanent ban survives delete + re-register.
create table if not exists public.banned_identifiers (
  email_hash text primary key,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- Groups
-- ---------------------------------------------------------------------
create table if not exists public.groups (
  id               uuid primary key default gen_random_uuid(),
  name             text not null check (char_length(name) between 3 and 60),
  description      text check (char_length(description) <= 500),
  image_path       text,
  category         text not null check (category in
                    ('education','technology','relationships','entertainment','career',
                     'lifestyle','personal','confessions','general','health','other')),
  privacy          text not null default 'public'  check (privacy in ('public','private')),
  join_mode        text not null default 'open'    check (join_mode in ('open','approval')),
  rules            text check (char_length(rules) <= 2000),
  posting_policy   text not null default 'everyone' check (posting_policy in ('everyone','staff')),
  member_count     integer not null default 0,
  last_activity_at timestamptz not null default now(),
  created_at       timestamptz not null default now()
);
create index if not exists groups_discover_idx on public.groups (privacy, category);
create index if not exists groups_popular_idx  on public.groups (member_count desc);
create index if not exists groups_new_idx      on public.groups (created_at desc);

-- PUBLIC pseudonym of a member inside ONE group (no account reference!)
create table if not exists public.group_identities (
  id         uuid primary key default gen_random_uuid(),
  group_id   uuid not null references public.groups(id) on delete cascade,
  username   text not null check (username ~ '^User_[0-9]{6,9}$'),
  bio        text check (char_length(bio) <= 300),
  avatar     smallint check (avatar between 0 and 11),
  created_at timestamptz not null default now(),
  unique (group_id, username)
);

-- PRIVATE mapping account -> group identity + membership state
create table if not exists public.group_members (
  group_id     uuid not null references public.groups(id) on delete cascade,
  account_id   uuid not null references public.accounts(id) on delete cascade,
  identity_id  uuid not null unique references public.group_identities(id) on delete cascade,
  role         text not null default 'member' check (role in ('admin','moderator','member')),
  status       text not null default 'active' check (status in ('active','pending','banned','left')),
  muted        boolean not null default false,
  ban_reason   text,
  last_read_at timestamptz not null default now(),
  joined_at    timestamptz not null default now(),
  primary key (group_id, account_id)
);
create index if not exists group_members_account_idx on public.group_members (account_id, status);
create index if not exists group_members_group_idx   on public.group_members (group_id, status);

create table if not exists public.group_invites (
  id                  uuid primary key default gen_random_uuid(),
  group_id            uuid not null references public.groups(id) on delete cascade,
  code                text not null unique default replace(gen_random_uuid()::text, '-', ''),
  created_by_identity uuid references public.group_identities(id) on delete set null,
  expires_at          timestamptz,
  max_uses            integer check (max_uses is null or max_uses > 0),
  uses                integer not null default 0,
  requires_approval   boolean not null default false,
  revoked             boolean not null default false,
  created_at          timestamptz not null default now()
);
create index if not exists group_invites_group_idx on public.group_invites (group_id);

-- ---------------------------------------------------------------------
-- Group messages
-- ---------------------------------------------------------------------
create table if not exists public.group_messages (
  id                   uuid primary key default gen_random_uuid(),
  group_id             uuid not null references public.groups(id) on delete cascade,
  identity_id          uuid not null references public.group_identities(id) on delete cascade,
  body                 text check (char_length(body) <= 4000),
  image_path           text,
  reply_to             uuid references public.group_messages(id) on delete set null,
  kind                 text not null default 'message' check (kind in ('message','announcement','poll')),
  poll_id              uuid,
  pinned               boolean not null default false,
  pinned_at            timestamptz,
  edited_at            timestamptz,
  deleted_at           timestamptz,
  removed_by_moderation boolean not null default false,
  created_at           timestamptz not null default now(),
  check (deleted_at is not null or kind = 'poll'
         or char_length(coalesce(btrim(body), '')) > 0 or image_path is not null)
);
create index if not exists group_messages_feed_idx   on public.group_messages (group_id, created_at desc);
create index if not exists group_messages_pinned_idx on public.group_messages (group_id) where pinned;
create index if not exists group_messages_ident_idx  on public.group_messages (identity_id);

create table if not exists public.group_reactions (
  message_id  uuid not null references public.group_messages(id) on delete cascade,
  group_id    uuid not null references public.groups(id) on delete cascade,
  identity_id uuid not null references public.group_identities(id) on delete cascade,
  emoji       text not null check (char_length(emoji) between 1 and 16),
  created_at  timestamptz not null default now(),
  primary key (message_id, identity_id, emoji)
);

create table if not exists public.polls (
  id         uuid primary key default gen_random_uuid(),
  group_id   uuid not null references public.groups(id) on delete cascade,
  message_id uuid,
  question   text not null check (char_length(question) between 3 and 300),
  multiple   boolean not null default false,
  closes_at  timestamptz,
  created_at timestamptz not null default now()
);
create table if not exists public.poll_options (
  id       uuid primary key default gen_random_uuid(),
  poll_id  uuid not null references public.polls(id) on delete cascade,
  group_id uuid not null references public.groups(id) on delete cascade,
  label    text not null check (char_length(label) between 1 and 120),
  position smallint not null default 0
);
-- PRIVATE: who voted for what (votes are anonymous even inside the group)
create table if not exists public.poll_votes (
  poll_id    uuid not null references public.polls(id) on delete cascade,
  option_id  uuid not null references public.poll_options(id) on delete cascade,
  account_id uuid not null references public.accounts(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (option_id, account_id)
);
create index if not exists poll_votes_poll_idx on public.poll_votes (poll_id);

-- ---------------------------------------------------------------------
-- Private (one-to-one) conversations
-- ---------------------------------------------------------------------
create table if not exists public.dm_conversations (
  id              uuid primary key default gen_random_uuid(),
  created_at      timestamptz not null default now(),
  last_message_at timestamptz not null default now()
);

-- PUBLIC pseudonym of a participant inside ONE conversation
create table if not exists public.dm_aliases (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.dm_conversations(id) on delete cascade,
  username        text not null check (username ~ '^User_[0-9]{6,9}$'),
  avatar          smallint check (avatar between 0 and 11),
  unique (conversation_id, username)
);

-- PRIVATE mapping
create table if not exists public.dm_participants (
  conversation_id uuid not null references public.dm_conversations(id) on delete cascade,
  account_id      uuid not null references public.accounts(id) on delete cascade,
  alias_id        uuid not null unique references public.dm_aliases(id) on delete cascade,
  muted           boolean not null default false,
  deleted_at      timestamptz,
  last_read_at    timestamptz not null default now(),
  primary key (conversation_id, account_id)
);
create index if not exists dm_participants_account_idx on public.dm_participants (account_id);

create table if not exists public.dm_requests (
  id               uuid primary key default gen_random_uuid(),
  from_account     uuid not null references public.accounts(id) on delete cascade,
  to_account       uuid not null references public.accounts(id) on delete cascade,
  via_group_id     uuid references public.groups(id) on delete set null,
  from_identity_id uuid references public.group_identities(id) on delete set null,
  to_identity_id   uuid references public.group_identities(id) on delete set null,
  status           text not null default 'pending' check (status in ('pending','accepted','declined','cancelled')),
  conversation_id  uuid references public.dm_conversations(id) on delete set null,
  created_at       timestamptz not null default now(),
  responded_at     timestamptz,
  check (from_account <> to_account)
);
create unique index if not exists dm_requests_one_pending on public.dm_requests (from_account, to_account) where status = 'pending';
create index if not exists dm_requests_to_idx   on public.dm_requests (to_account, status);
create index if not exists dm_requests_from_idx on public.dm_requests (from_account);

create table if not exists public.dm_messages (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.dm_conversations(id) on delete cascade,
  alias_id        uuid not null references public.dm_aliases(id) on delete cascade,
  body            text check (char_length(body) <= 4000),
  image_path      text,
  reply_to        uuid references public.dm_messages(id) on delete set null,
  deleted_at      timestamptz,
  created_at      timestamptz not null default now(),
  check (deleted_at is not null or char_length(coalesce(btrim(body), '')) > 0 or image_path is not null)
);
create index if not exists dm_messages_feed_idx on public.dm_messages (conversation_id, created_at desc);

create table if not exists public.dm_reactions (
  message_id      uuid not null references public.dm_messages(id) on delete cascade,
  conversation_id uuid not null references public.dm_conversations(id) on delete cascade,
  alias_id        uuid not null references public.dm_aliases(id) on delete cascade,
  emoji           text not null check (char_length(emoji) between 1 and 16),
  primary key (message_id, alias_id, emoji)
);

-- ---------------------------------------------------------------------
-- Notifications, blocks
-- ---------------------------------------------------------------------
create table if not exists public.notifications (
  id         uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  type       text not null,
  title      text not null,
  body       text,
  link       text,
  data       jsonb not null default '{}'::jsonb,
  read       boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists notifications_feed_idx   on public.notifications (account_id, created_at desc);
create index if not exists notifications_unread_idx on public.notifications (account_id) where not read;

-- Blocks are scoped to the context they were made in, so blocking never
-- reveals which identity elsewhere belongs to the same person.
create table if not exists public.blocks (
  id                 uuid primary key default gen_random_uuid(),
  blocker            uuid not null references public.accounts(id) on delete cascade,
  blocked            uuid not null references public.accounts(id) on delete cascade,
  context            text not null check (context in ('group','dm')),
  scope_id           uuid,
  blocked_identity_id uuid,
  label              text not null,
  created_at         timestamptz not null default now(),
  check (blocker <> blocked)
);
create unique index if not exists blocks_unique_idx on public.blocks (blocker, context, blocked_identity_id);
create index if not exists blocks_blocker_idx on public.blocks (blocker);
create index if not exists blocks_blocked_idx on public.blocks (blocked);

-- ---------------------------------------------------------------------
-- Moderation
-- ---------------------------------------------------------------------
create table if not exists public.reports (
  id               uuid primary key default gen_random_uuid(),
  reporter_account uuid references public.accounts(id) on delete set null,
  reported_account uuid references public.accounts(id) on delete set null,
  target_type      text not null check (target_type in ('user','group_message','dm_message','group','image','conversation')),
  category         text not null check (category in ('harassment','bullying','threats','spam','impersonation','inappropriate_image','other')),
  details          text check (char_length(details) <= 2000),
  group_id         uuid references public.groups(id) on delete set null,
  message_id       uuid,
  conversation_id  uuid references public.dm_conversations(id) on delete set null,
  target_label     text,
  snapshot         jsonb not null default '{}'::jsonb,
  status           text not null default 'pending' check (status in ('pending','investigating','resolved','dismissed')),
  outcome          text check (outcome in ('action_taken','no_action')),
  resolution_note  text,
  resolved_by      uuid references public.accounts(id) on delete set null,
  created_at       timestamptz not null default now(),
  resolved_at      timestamptz
);
create index if not exists reports_queue_idx    on public.reports (status, created_at desc);
create index if not exists reports_reported_idx on public.reports (reported_account);
create index if not exists reports_reporter_idx on public.reports (reporter_account);

create table if not exists public.moderation_actions (
  id             uuid primary key default gen_random_uuid(),
  admin_account  uuid references public.accounts(id) on delete set null,
  admin_label    text,
  action         text not null check (action in ('warn','restrict','suspend','ban','reinstate',
                                                 'remove_content','remove_group','dismiss_report','resolve_report','investigate_report')),
  reason         text not null,
  report_id      uuid references public.reports(id) on delete set null,
  target_account uuid references public.accounts(id) on delete set null,
  expires_at     timestamptz,
  created_at     timestamptz not null default now()
);
create index if not exists moderation_actions_recent_idx on public.moderation_actions (created_at desc);
create index if not exists moderation_actions_target_idx on public.moderation_actions (target_account);

create table if not exists public.account_suspensions (
  id         uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  kind       text not null check (kind in ('restriction','suspension','ban')),
  reason     text not null,
  starts_at  timestamptz not null default now(),
  ends_at    timestamptz,
  lifted_at  timestamptz,
  created_by uuid references public.accounts(id) on delete set null,
  report_id  uuid references public.reports(id) on delete set null
);
create index if not exists account_suspensions_acct_idx on public.account_suspensions (account_id);

create table if not exists public.audit_logs (
  id         bigint generated always as identity primary key,
  actor      uuid references public.accounts(id) on delete set null,
  action     text not null,
  entity     text,
  entity_id  text,
  meta       jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists audit_logs_recent_idx on public.audit_logs (created_at desc);

create table if not exists public.rate_events (
  id         bigint generated always as identity primary key,
  account_id uuid not null,
  action     text not null,
  created_at timestamptz not null default now()
);
create index if not exists rate_events_idx on public.rate_events (account_id, action, created_at desc);

-- ---------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------
create or replace function public._sync_member_count() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare g uuid;
begin
  g := coalesce(new.group_id, old.group_id);
  update public.groups set member_count =
    (select count(*) from public.group_members where group_id = g and status = 'active')
  where id = g;
  return null;
end $$;
drop trigger if exists trg_member_count on public.group_members;
create trigger trg_member_count after insert or update of status or delete on public.group_members
  for each row execute function public._sync_member_count();

create or replace function public._touch_group_activity() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.groups set last_activity_at = now() where id = new.group_id;
  return null;
end $$;
drop trigger if exists trg_group_activity on public.group_messages;
create trigger trg_group_activity after insert on public.group_messages
  for each row execute function public._touch_group_activity();

create or replace function public._touch_conversation() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.dm_conversations set last_message_at = now() where id = new.conversation_id;
  return null;
end $$;
drop trigger if exists trg_dm_touch on public.dm_messages;
create trigger trg_dm_touch after insert on public.dm_messages
  for each row execute function public._touch_conversation();

-- Safe account deletion: hand groups to another admin, wipe 1:1 chats.
-- Group messages stay (attributed to an orphaned pseudonym with no owner).
create or replace function public._before_account_delete() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record;
begin
  for r in select group_id from public.group_members
           where account_id = old.id and role = 'admin' and status = 'active' loop
    if not exists (select 1 from public.group_members
                   where group_id = r.group_id and role = 'admin' and status = 'active' and account_id <> old.id) then
      update public.group_members gm set role = 'admin'
      from (select group_id, account_id from public.group_members
            where group_id = r.group_id and status = 'active' and account_id <> old.id
            order by (role = 'moderator') desc, joined_at asc limit 1) t
      where gm.group_id = t.group_id and gm.account_id = t.account_id;
    end if;
  end loop;
  delete from public.dm_conversations
   where id in (select conversation_id from public.dm_participants where account_id = old.id);
  return old;
end $$;
drop trigger if exists trg_account_delete on public.accounts;
create trigger trg_account_delete before delete on public.accounts
  for each row execute function public._before_account_delete();

-- Who created a group (server-side only; no API access to this table). Used for the per-person group cap.
alter table public.groups add column if not exists created_by uuid references auth.users(id) on delete set null;
