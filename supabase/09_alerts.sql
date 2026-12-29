-- =====================================================================
-- UNSAID  ·  09_alerts.sql   (run AFTER 01–05, 07a–07c; independent of 08)
-- Cleaner Alerts:
--   * ONE card per private chat / per group (messages, replies, reactions)
--     with a running count: "5 new messages", "3 new replies".
--   * Opening the chat clears that card automatically (it disappears from Alerts).
--   * Existing duplicate cards are merged once.
-- Safe to run more than once. Messaging itself is not changed.
-- =====================================================================

-- 1. replies / reactions in the same group now roll up into one card -----
create or replace function public._push(p_account uuid, p_type text, p_title text, p_body text,
                                        p_link text, p_data jsonb default '{}'::jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if p_account is null or not public._notif_enabled(p_account, p_type) then return; end if;
  if p_type in ('reply', 'reaction') and p_link ~ '^#/g/[0-9a-f-]{36}' then
    perform public._bump(p_account, p_type, substring(p_link from '^#/g/([0-9a-f-]{36})'), p_title, p_body, p_link);
    return;
  end if;
  insert into public.notifications(account_id, type, title, body, link, data)
  values (p_account, p_type, p_title, p_body, p_link, p_data);
end $$;

-- 2. one rolling unread card per (type, chat/group) ---------------------
create or replace function public._bump(p_account uuid, p_type text, p_key text, p_title text,
                                        p_body text, p_link text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if p_account is null or not public._notif_enabled(p_account, p_type) then return; end if;
  update public.notifications set
    data = jsonb_set(data, '{count}', to_jsonb(coalesce((data->>'count')::int, 1) + 1)),
    body = (coalesce((data->>'count')::int, 1) + 1) || case p_type when 'reply' then ' new replies' when 'reaction' then ' new reactions' else ' new messages' end,
    link = case when p_type in ('reply', 'reaction') then p_link else link end,
    created_at = now()
  where account_id = p_account and type = p_type and not read and data->>'key' = p_key;
  if not found then
    insert into public.notifications(account_id, type, title, body, link, data)
    values (p_account, p_type, p_title, p_body, p_link, jsonb_build_object('key', p_key, 'count', 1));
  end if;
end $$;

-- 3. opening a chat clears its card (read + hidden; the app never shows "cleared" cards) ----
create or replace function public.mark_group_read(p_group uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.group_members set last_read_at = now() where group_id = p_group and account_id = auth.uid() and status = 'active';
  update public.notifications set read = true, data = data || '{"cleared": true}'::jsonb
   where account_id = auth.uid() and type in ('group_message', 'reply', 'reaction') and data->>'key' = p_group::text
     and coalesce(data->>'cleared', '') <> 'true';
  delete from public.notifications where account_id = auth.uid() and data->>'cleared' = 'true' and created_at < now() - interval '1 day';
end $$;

create or replace function public.mark_dm_read(p_conv uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  update public.dm_participants set last_read_at = now() where conversation_id = p_conv and account_id = auth.uid();
  update public.notifications set read = true, data = data || '{"cleared": true}'::jsonb
   where account_id = auth.uid() and type = 'dm_message' and data->>'key' = p_conv::text and coalesce(data->>'cleared', '') <> 'true';
  delete from public.notifications where account_id = auth.uid() and data->>'cleared' = 'true' and created_at < now() - interval '1 day';
end $$;

-- 4. tidy what already exists -------------------------------------------
update public.notifications
   set data = data || jsonb_build_object('key', substring(link from '^#/g/([0-9a-f-]{36})'), 'count', 1)
 where type in ('reply', 'reaction') and data->>'key' is null and link ~ '^#/g/[0-9a-f-]{36}';

drop table if exists _alerts_dedupe;
create temp table _alerts_dedupe as
  select id, row_number() over w as rn, sum(coalesce((data->>'count')::int, 1)) over w as tot
    from public.notifications
   where not read and type in ('dm_message', 'group_message', 'reply', 'reaction') and data->>'key' is not null
  window w as (partition by account_id, type, data->>'key' order by created_at desc
               rows between unbounded preceding and unbounded following);
update public.notifications n
   set data = jsonb_set(n.data, '{count}', to_jsonb(d.tot)),
       body = d.tot || case n.type when 'reply' then ' new replies' when 'reaction' then ' new reactions' else ' new messages' end
  from _alerts_dedupe d where n.id = d.id and d.rn = 1 and d.tot > 1;
delete from public.notifications n using _alerts_dedupe d where n.id = d.id and d.rn > 1;
drop table if exists _alerts_dedupe;

update public.notifications set data = data || '{"cleared": true}'::jsonb
 where read and type in ('dm_message', 'group_message', 'reply', 'reaction') and coalesce(data->>'cleared', '') <> 'true';

-- 5. grants (same rule as 05_security.sql) ------------------------------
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
