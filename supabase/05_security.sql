-- =====================================================================
-- UNSAID  ·  05_security.sql
-- Row Level Security, grants, Realtime, Storage.
-- RE-RUN THIS FILE after changing any function/table in 01-04 so grants
-- stay locked down.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Lock everything, then open only what is needed
-- ---------------------------------------------------------------------
alter table public.accounts            enable row level security;
alter table public.general_identities  enable row level security;
alter table public.account_settings    enable row level security;
alter table public.admin_roles         enable row level security;
alter table public.identity_ledger     enable row level security;
alter table public.banned_identifiers  enable row level security;
alter table public.groups              enable row level security;
alter table public.group_identities    enable row level security;
alter table public.group_members       enable row level security;
alter table public.group_invites       enable row level security;
alter table public.group_messages      enable row level security;
alter table public.group_reactions     enable row level security;
alter table public.polls               enable row level security;
alter table public.poll_options        enable row level security;
alter table public.poll_votes          enable row level security;
alter table public.dm_conversations    enable row level security;
alter table public.dm_aliases          enable row level security;
alter table public.dm_participants     enable row level security;
alter table public.dm_requests         enable row level security;
alter table public.dm_messages         enable row level security;
alter table public.dm_reactions        enable row level security;
alter table public.notifications       enable row level security;
alter table public.blocks              enable row level security;
alter table public.reports             enable row level security;
alter table public.moderation_actions  enable row level security;
alter table public.account_suspensions enable row level security;
alter table public.audit_logs          enable row level security;
alter table public.rate_events         enable row level security;

revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke all on all functions in schema public from public, anon, authenticated;
grant usage on schema public to anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Policies (SELECT only; ALL writes go through audited functions).
--    The private identity-mapping tables intentionally have NO policy and
--    NO grant: they are unreachable from the API.
-- ---------------------------------------------------------------------
drop policy if exists p_group_messages_select on public.group_messages;
create policy p_group_messages_select on public.group_messages for select to authenticated
  using (public.is_group_member(group_id) and (public.identity_blocked(identity_id) = false));

drop policy if exists p_group_reactions_select on public.group_reactions;
create policy p_group_reactions_select on public.group_reactions for select to authenticated
  using (public.is_group_member(group_id));

drop policy if exists p_dm_messages_select on public.dm_messages;
create policy p_dm_messages_select on public.dm_messages for select to authenticated
  using (public.is_dm_participant(conversation_id));

drop policy if exists p_dm_reactions_select on public.dm_reactions;
create policy p_dm_reactions_select on public.dm_reactions for select to authenticated
  using (public.is_dm_participant(conversation_id));

drop policy if exists p_notifications_select on public.notifications;
create policy p_notifications_select on public.notifications for select to authenticated
  using (account_id = auth.uid() and public.auth_ok());

drop policy if exists p_notifications_update on public.notifications;
create policy p_notifications_update on public.notifications for update to authenticated
  using (account_id = auth.uid() and public.auth_ok()) with check (account_id = auth.uid());

drop policy if exists p_notifications_delete on public.notifications;
create policy p_notifications_delete on public.notifications for delete to authenticated
  using (account_id = auth.uid() and public.auth_ok());

-- Table privileges for the API role (kept minimal on purpose)
grant select on public.group_messages, public.group_reactions, public.dm_messages, public.dm_reactions to authenticated;
grant select, delete on public.notifications to authenticated;
grant update (read) on public.notifications to authenticated;

-- ---------------------------------------------------------------------
-- 3. Function grants: every public function NOT starting with "_"
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 4. Realtime (RLS is applied to every change event)
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['group_messages','group_reactions','dm_messages','dm_reactions','notifications'] loop
      begin
        execute format('alter publication supabase_realtime add table public.%I', t);
      exception when duplicate_object then null;
      end;
    end loop;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 5. Storage
--    group-images : public bucket, random file names (group avatars)
--    chat-images  : PRIVATE bucket; paths  g/<group_id>/<file>  and
--                   d/<conversation_id>/<file>; only members/participants
--                   can read or upload. Clients re-encode images to strip
--                   EXIF before upload (see js/images.js).
-- ---------------------------------------------------------------------
create or replace function public.chat_image_access(p_name text, p_write boolean) returns boolean
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if p_name ~ '^g/[0-9a-f-]{36}/[^/]+$' then
    return case when p_write then public.is_group_member(split_part(p_name, '/', 2)::uuid) and public.can_post()
                else public.is_group_member(split_part(p_name, '/', 2)::uuid) or public.is_platform_admin() end;   -- admins read images attached to reports
  elsif p_name ~ '^d/[0-9a-f-]{36}/[^/]+$' then
    return case when p_write then public.is_dm_participant(split_part(p_name, '/', 2)::uuid) and public.can_post()
                else public.is_dm_participant(split_part(p_name, '/', 2)::uuid) or public.is_platform_admin() end;
  end if;
  return false;
end $$;
grant execute on function public.chat_image_access(text, boolean) to authenticated;

do $$
begin
  if to_regclass('storage.buckets') is null then
    raise notice 'storage schema not found - skipping storage setup';
    return;
  end if;

  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
    ('group-images', 'group-images', true,  2097152, array['image/jpeg','image/png','image/webp']),
    ('chat-images',  'chat-images',  false, 5242880, array['image/jpeg','image/png','image/webp'])
  on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit,
                                 allowed_mime_types = excluded.allowed_mime_types;

  drop policy if exists unsaid_chat_read   on storage.objects;
  drop policy if exists unsaid_chat_upload on storage.objects;
  drop policy if exists unsaid_group_upload on storage.objects;

  create policy unsaid_chat_read on storage.objects for select to authenticated
    using (bucket_id = 'chat-images' and public.chat_image_access(name, false));
  create policy unsaid_chat_upload on storage.objects for insert to authenticated
    with check (bucket_id = 'chat-images' and public.chat_image_access(name, true));
  create policy unsaid_group_upload on storage.objects for insert to authenticated
    with check (bucket_id = 'group-images' and public.can_post() and name ~ '^[0-9a-f-]{36}\.(jpg|png|webp)$');
exception when insufficient_privilege then
  raise notice 'Storage policies need to be created in Dashboard > Storage > Policies (insufficient privilege).';
end $$;

-- Storage records the uploader's auth id as object "owner" and some list
-- endpoints return it. Blank it on insert so uploads cannot be linked to an
-- account (best effort: needs permission to create a trigger on storage.objects).
do $$
begin
  if to_regclass('storage.objects') is null then return; end if;
  create or replace function public._anonymise_storage_owner() returns trigger
    language plpgsql security definer set search_path = public, pg_temp as $f$
    begin
      new.owner := null;
      begin new.owner_id := null; exception when undefined_column then null; end;
      return new;
    end $f$;
  drop trigger if exists trg_unsaid_anon_owner on storage.objects;
  create trigger trg_unsaid_anon_owner before insert on storage.objects
    for each row execute function public._anonymise_storage_owner();
exception when others then
  raise notice 'Could not install the storage owner-anonymising trigger (%). See README > Known limits.', sqlerrm;
end $$;
