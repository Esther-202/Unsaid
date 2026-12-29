-- =====================================================================
-- UNSAID  ·  11_push.sql      (run after 10_keys_voice.sql; safe to repeat)
-- Push notifications when the app is closed (Web Push).
-- Stores each device's push address. A Supabase Edge Function (send-push,
-- see README) reads this table and sends a GENERIC push - never any message
-- text, names or group names. Nothing in this table is readable by users.
-- =====================================================================
create table if not exists public.push_subscriptions (
  id         uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  endpoint   text not null unique check (char_length(endpoint) between 30 and 700),
  p256dh     text not null check (p256dh ~ '^[A-Za-z0-9_-]{80,100}$'),
  auth       text not null check (auth ~ '^[A-Za-z0-9_-]{16,40}$'),
  created_at timestamptz not null default now()
);
create index if not exists push_subscriptions_account_idx on public.push_subscriptions(account_id);
alter table public.push_subscriptions enable row level security;   -- no policies and no grants: only the functions below and the Edge Function (service role) can touch it
revoke all on public.push_subscriptions from anon, authenticated;

-- Only the real browser push services are accepted (stops anyone from making the server call an address of their choice).
create or replace function public._push_endpoint_ok(p text) returns boolean language sql immutable as $$
  select p ~ '^https://([a-z0-9-]+\.)*(googleapis\.com|push\.services\.mozilla\.com|push\.apple\.com|notify\.windows\.com)(:[0-9]+)?/[^[:space:]]+$'
$$;

create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  perform public._rl_check('push_sub', 20, 3600);
  if not public._push_endpoint_ok(p_endpoint) then raise exception 'This browser''s push service is not supported.'; end if;
  insert into public.push_subscriptions(account_id, endpoint, p256dh, auth) values (auth.uid(), p_endpoint, p_p256dh, p_auth)
  on conflict (endpoint) do update set account_id = auth.uid(), p256dh = excluded.p256dh, auth = excluded.auth, created_at = now();   -- a shared phone follows whoever is signed in
  delete from public.push_subscriptions where account_id = auth.uid()
     and id not in (select id from public.push_subscriptions where account_id = auth.uid() order by created_at desc limit 5);   -- at most 5 devices
end $$;

create or replace function public.delete_push_subscription(p_endpoint text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  delete from public.push_subscriptions where account_id = auth.uid() and endpoint = p_endpoint;
end $$;

create or replace function public.my_push_state(p_endpoint text default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return jsonb_build_object('devices', (select count(*) from public.push_subscriptions where account_id = auth.uid()),
                            'this_device', p_endpoint is not null and exists (select 1 from public.push_subscriptions where account_id = auth.uid() and endpoint = p_endpoint));
end $$;

do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('save_push_subscription','delete_push_subscription','my_push_state') loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;
