-- UNSAID . 07c_security.sql  (step 3 of 3: verified email, login sessions, suspicious-activity flags)
-- Run these three in order in the Supabase SQL Editor: 07a, then 07b, then 07c. Each is safe to run again.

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

