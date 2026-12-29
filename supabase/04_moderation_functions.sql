-- =====================================================================
-- UNSAID  ·  04_moderation_functions.sql
-- User reports + platform administration.
-- Platform admins (admin_roles) are NOT group admins. Every admin RPC
-- answers "Not found" to anyone else, and every identity reveal is audited.
-- =====================================================================

-- ---------------------------------------------------------------------
-- User-facing reporting
-- ---------------------------------------------------------------------
create or replace function public.submit_report(p_target_type text, p_group uuid, p_message uuid, p_conversation uuid,
                                                p_identity uuid, p_category text, p_details text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare rid uuid; reported uuid; lbl text; snap jsonb := '{}'::jsonb; gname text; m public.group_messages; dmm public.dm_messages;
        ctx jsonb;
begin
  perform public._assert_ok();
  perform public._rl_check('report', 10, 3600);

  if p_target_type in ('user','group_message','image','group') and p_group is not null and p_conversation is null then
    if not public.is_group_member(p_group) then raise exception 'Not allowed.' using errcode = '42501'; end if;
    select name into gname from public.groups where id = p_group;

    if p_target_type = 'group' then
      lbl := 'Group: ' || gname;
      snap := (select jsonb_build_object('group', to_jsonb(g) - 'image_path') from public.groups g where g.id = p_group);
    elsif p_target_type = 'user' then
      select gm.account_id, i.username || ' in ' || gname into reported, lbl
        from public.group_members gm join public.group_identities i on i.id = gm.identity_id
       where gm.group_id = p_group and gm.identity_id = p_identity;
      if lbl is null then raise exception 'User not found.'; end if;
      snap := jsonb_build_object('username', split_part(lbl, ' in ', 1), 'bio', (select bio from public.group_identities where id = p_identity));
    else  -- group_message / image
      select * into m from public.group_messages where id = p_message and group_id = p_group;
      if not found then raise exception 'Message not found.'; end if;
      select gm.account_id, i.username || ' in ' || gname into reported, lbl
        from public.group_members gm join public.group_identities i on i.id = gm.identity_id where gm.identity_id = m.identity_id;
      if lbl is null then select i.username || ' in ' || gname into lbl from public.group_identities i where i.id = m.identity_id; end if;
      select coalesce(jsonb_agg(jsonb_build_object('username', i.username, 'body', x.body, 'image_path', x.image_path, 'at', x.created_at) order by x.created_at), '[]'::jsonb)
        into ctx from (select * from public.group_messages where group_id = p_group and created_at <= m.created_at and deleted_at is null
                        order by created_at desc limit 12) x join public.group_identities i on i.id = x.identity_id;
      snap := jsonb_build_object('message', jsonb_build_object('id', m.id, 'body', m.body, 'image_path', m.image_path, 'at', m.created_at,
                                  'username', split_part(lbl, ' in ', 1)), 'context', ctx);
    end if;
  elsif p_conversation is not null then
    if not public.is_dm_participant(p_conversation) then raise exception 'Not allowed.' using errcode = '42501'; end if;
    select p.account_id into reported from public.dm_participants p where p.conversation_id = p_conversation and p.account_id <> auth.uid();
    lbl := 'Private conversation';
    if p_target_type in ('dm_message','image') and p_message is not null then
      select * into dmm from public.dm_messages where id = p_message and conversation_id = p_conversation;
      if not found then raise exception 'Message not found.'; end if;
      select p.account_id into reported from public.dm_participants p where p.alias_id = dmm.alias_id;
      if reported = auth.uid() then raise exception 'You cannot report your own message.'; end if;
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('username', a.username, 'body', x.body, 'image_path', x.image_path, 'at', x.created_at) order by x.created_at), '[]'::jsonb)
      into ctx from (select * from public.dm_messages where conversation_id = p_conversation and deleted_at is null order by created_at desc limit 40) x
      join public.dm_aliases a on a.id = x.alias_id;
    snap := jsonb_build_object('context', ctx, 'flagged_message', p_message);
    if p_target_type not in ('dm_message','image') then p_target_type := 'conversation'; end if;
  else
    raise exception 'Invalid report.';
  end if;

  if reported = auth.uid() then raise exception 'You cannot report yourself.'; end if;
  insert into public.reports(reporter_account, reported_account, target_type, category, details, group_id, message_id, conversation_id, target_label, snapshot)
  values (auth.uid(), reported, p_target_type, p_category, nullif(btrim(p_details), ''), p_group, p_message, p_conversation, lbl, snap)
  returning id into rid;
  return rid;
end $$;

create or replace function public.my_reports() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'target_type', target_type, 'category', category, 'status', status,
                     'outcome', outcome, 'created_at', created_at, 'resolved_at', resolved_at) order by created_at desc)
                     from public.reports where reporter_account = auth.uid()), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- Platform administration
-- ---------------------------------------------------------------------
create or replace function public.admin_stats() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  return jsonb_build_object(
    'total_users',      (select count(*) from public.accounts),
    'active_users',     (select count(*) from public.accounts where public._effective_status(id) = 'active'),
    'seen_7d',          (select count(*) from public.accounts where last_seen_at > now() - interval '7 days'),
    'suspended',        (select count(*) from public.accounts where public._effective_status(id) in ('suspended','banned')),
    'restricted',       (select count(*) from public.accounts where public._effective_status(id) = 'restricted'),
    'total_groups',     (select count(*) from public.groups),
    'public_groups',    (select count(*) from public.groups where privacy = 'public'),
    'private_groups',   (select count(*) from public.groups where privacy = 'private'),
    'total_reports',    (select count(*) from public.reports),
    'pending_reports',  (select count(*) from public.reports where status in ('pending','investigating')),
    'resolved_reports', (select count(*) from public.reports where status in ('resolved','dismissed')),
    'recent_actions',   coalesce((select jsonb_agg(to_jsonb(a)) from (select id, admin_label, action, reason, created_at, report_id
                                   from public.moderation_actions order by created_at desc limit 8) a), '[]'::jsonb));
end $$;

create or replace function public.admin_list_reports(p_status text default null, p_limit int default 50, p_offset int default 0) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  return coalesce((select jsonb_agg(to_jsonb(t)) from (
    select r.id, r.created_at, r.target_type, r.category, r.status, r.outcome, r.target_label,
           r.reported_account is not null as has_account,
           (select count(*) from public.reports r2 where r2.reported_account = r.reported_account and r.reported_account is not null) as reports_against
      from public.reports r
     where (p_status is null or p_status = '' or (p_status = 'open' and r.status in ('pending','investigating')) or r.status = p_status)
     order by (r.status in ('pending','investigating')) desc, r.created_at desc
     limit least(greatest(p_limit, 1), 100) offset greatest(p_offset, 0)) t), '[]'::jsonb);
end $$;

create or replace function public._admin_account_card(p_account uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'account_id', a.id, 'email', u.email, 'username', g.username,
    'status', public._effective_status(a.id), 'status_reason', a.status_reason, 'status_until', a.status_until,
    'created_at', a.created_at, 'last_seen_at', a.last_seen_at, 'email_confirmed', u.email_confirmed_at is not null,
    'is_admin', exists (select 1 from public.admin_roles where account_id = a.id),
    'reports_against', (select count(*) from public.reports where reported_account = a.id),
    'groups', (select count(*) from public.group_members where account_id = a.id and status = 'active'))
  from public.accounts a join auth.users u on u.id = a.id join public.general_identities g on g.account_id = a.id
  where a.id = p_account
$$;

create or replace function public.admin_get_report(p_report uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.reports;
begin
  perform public._assert_admin();
  select * into r from public.reports where id = p_report;
  if not found then raise exception 'Not found'; end if;
  perform public._audit('reveal_reported_account', 'report', p_report::text, jsonb_build_object('account', r.reported_account));
  return jsonb_build_object(
    'report', to_jsonb(r) - 'reporter_account' - 'resolved_by',
    'reported', case when r.reported_account is not null then public._admin_account_card(r.reported_account) end,
    'previous_reports', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'category', x.category, 'target_type', x.target_type,
                                    'status', x.status, 'created_at', x.created_at) order by x.created_at desc)
                                    from public.reports x where x.reported_account = r.reported_account and x.id <> r.id), '[]'::jsonb),
    'actions', coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc)
                          from (select id, admin_label, action, reason, created_at, expires_at from public.moderation_actions
                                 where report_id = r.id or (target_account = r.reported_account and r.reported_account is not null)) m), '[]'::jsonb));
end $$;

create or replace function public.admin_search_accounts(p_query text default null, p_status text default null, p_limit int default 30) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare q text := btrim(coalesce(p_query, ''));
begin
  perform public._assert_admin();
  perform public._audit('search_accounts', 'account', null, jsonb_build_object('query', q, 'status', p_status));
  return coalesce((select jsonb_agg(public._admin_account_card(a.id)) from (
      select a.id from public.accounts a join auth.users u on u.id = a.id join public.general_identities g on g.account_id = a.id
       where (q = '' or u.email ilike '%' || q || '%' or g.username ilike '%' || q || '%' or a.id::text = q)
         and (p_status is null or p_status = '' or public._effective_status(a.id) = p_status)
       order by a.created_at desc limit least(greatest(p_limit, 1), 100)) a), '[]'::jsonb);
end $$;

create or replace function public.admin_get_account(p_account uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  perform public._audit('view_account', 'account', p_account::text);
  return jsonb_build_object(
    'account', public._admin_account_card(p_account),
    'reports', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'category', category, 'target_type', target_type, 'status', status, 'created_at', created_at)
                          order by created_at desc) from public.reports where reported_account = p_account), '[]'::jsonb),
    'actions', coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc) from (
                          select id, admin_label, action, reason, created_at, expires_at from public.moderation_actions where target_account = p_account) m), '[]'::jsonb),
    'activity', jsonb_build_object(
      'group_messages', (select count(*) from public.group_messages gm join public.group_members m on m.identity_id = gm.identity_id where m.account_id = p_account),
      'dm_messages', (select count(*) from public.dm_messages dm join public.dm_participants p on p.alias_id = dm.alias_id where p.account_id = p_account),
      'groups_joined', (select count(*) from public.group_members where account_id = p_account and status = 'active'),
      'blocks_received', (select count(*) from public.blocks where blocked = p_account)));
end $$;

-- warn | restrict | suspend | ban | reinstate
create or replace function public.admin_take_action(p_account uuid, p_action text, p_reason text, p_hours int default null,
                                                    p_report uuid default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare lbl text; until_ts timestamptz; email_ text;
begin
  perform public._assert_admin();
  if p_account = auth.uid() then raise exception 'You cannot moderate your own account.'; end if;
  if exists (select 1 from public.admin_roles where account_id = p_account) then raise exception 'Platform admins cannot be moderated here.'; end if;
  if btrim(coalesce(p_reason, '')) = '' then raise exception 'A reason is required.'; end if;
  if p_action not in ('warn','restrict','suspend','ban','reinstate') then raise exception 'Invalid action.'; end if;
  if not exists (select 1 from public.accounts where id = p_account) then raise exception 'Account not found.'; end if;
  select email into lbl from auth.users where id = auth.uid();
  until_ts := case when p_hours is not null and p_action in ('restrict','suspend') then now() + make_interval(hours => p_hours) end;

  if p_action = 'warn' then
    perform public._push(p_account, 'moderation', 'Warning from the UNSAID team', p_reason, '#/settings');
  elsif p_action in ('restrict','suspend') then
    update public.accounts set status = case p_action when 'restrict' then 'restricted' else 'suspended' end,
           status_reason = p_reason, status_until = until_ts where id = p_account;
    update public.account_suspensions set lifted_at = now() where account_id = p_account and lifted_at is null;
    insert into public.account_suspensions(account_id, kind, reason, ends_at, created_by, report_id)
      values (p_account, case p_action when 'restrict' then 'restriction' else 'suspension' end, p_reason, until_ts, auth.uid(), p_report);
    perform public._push(p_account, 'moderation', case p_action when 'restrict' then 'Your account was restricted' else 'Your account was suspended' end, p_reason, '#/settings');
  elsif p_action = 'ban' then
    update public.accounts set status = 'banned', status_reason = p_reason, status_until = null where id = p_account;
    update public.account_suspensions set lifted_at = now() where account_id = p_account and lifted_at is null;
    insert into public.account_suspensions(account_id, kind, reason, created_by, report_id) values (p_account, 'ban', p_reason, auth.uid(), p_report);
    select email into email_ from auth.users where id = p_account;
    insert into public.banned_identifiers(email_hash) values (encode(sha256(convert_to(lower(coalesce(email_, '')), 'utf8')), 'hex')) on conflict do nothing;
    begin   -- also stop new sign-ins and kill existing sessions (best effort across Supabase versions)
      update auth.users set banned_until = now() + interval '100 years' where id = p_account;
      delete from auth.sessions where user_id = p_account;
    exception when others then null;
    end;
  elsif p_action = 'reinstate' then
    update public.accounts set status = 'active', status_reason = null, status_until = null where id = p_account;
    update public.account_suspensions set lifted_at = now() where account_id = p_account and lifted_at is null;
    select email into email_ from auth.users where id = p_account;
    delete from public.banned_identifiers where email_hash = encode(sha256(convert_to(lower(coalesce(email_, '')), 'utf8')), 'hex');
    begin update auth.users set banned_until = null where id = p_account; exception when others then null; end;
    perform public._push(p_account, 'moderation', 'Your account was reinstated', p_reason, '#/home');
  end if;

  insert into public.moderation_actions(admin_account, admin_label, action, reason, report_id, target_account, expires_at)
    values (auth.uid(), lbl, p_action, btrim(p_reason), p_report, p_account, until_ts);
  perform public._audit('moderation_' || p_action, 'account', p_account::text, jsonb_build_object('report', p_report));
  if p_report is not null then
    update public.reports set status = case when status = 'pending' then 'investigating' else status end where id = p_report;
  end if;
end $$;

-- remove the reported message / group
create or replace function public.admin_remove_content(p_report uuid, p_reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.reports; lbl text; done boolean := false;
begin
  perform public._assert_admin();
  if btrim(coalesce(p_reason, '')) = '' then raise exception 'A reason is required.'; end if;
  select * into r from public.reports where id = p_report;
  if not found then raise exception 'Not found'; end if;
  select email into lbl from auth.users where id = auth.uid();
  if r.target_type in ('group_message','image') and r.group_id is not null and r.message_id is not null then
    update public.group_messages set body = null, image_path = null, deleted_at = now(), pinned = false, removed_by_moderation = true where id = r.message_id;
    done := true;
  elsif r.target_type in ('dm_message','image') and r.message_id is not null and r.conversation_id is not null then
    update public.dm_messages set body = null, image_path = null, deleted_at = now() where id = r.message_id;
    done := true;
  elsif r.target_type = 'group' and r.group_id is not null then
    delete from public.groups where id = r.group_id;
    insert into public.moderation_actions(admin_account, admin_label, action, reason, report_id, target_account) values (auth.uid(), lbl, 'remove_group', btrim(p_reason), p_report, r.reported_account);
    perform public._audit('remove_group', 'report', p_report::text);
    return;
  end if;
  if not done then raise exception 'This report has no removable content.'; end if;
  insert into public.moderation_actions(admin_account, admin_label, action, reason, report_id, target_account) values (auth.uid(), lbl, 'remove_content', btrim(p_reason), p_report, r.reported_account);
  perform public._audit('remove_content', 'report', p_report::text);
end $$;

create or replace function public.admin_resolve_report(p_report uuid, p_status text, p_note text, p_outcome text default 'no_action') returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.reports; lbl text;
begin
  perform public._assert_admin();
  if p_status not in ('investigating','resolved','dismissed') then raise exception 'Invalid status.'; end if;
  if p_status in ('resolved','dismissed') and btrim(coalesce(p_note, '')) = '' then raise exception 'A reason is required to close a report.'; end if;
  select * into r from public.reports where id = p_report;
  if not found then raise exception 'Not found'; end if;
  select email into lbl from auth.users where id = auth.uid();
  update public.reports set status = p_status, resolution_note = coalesce(nullif(btrim(p_note), ''), resolution_note),
         outcome = case when p_status = 'investigating' then null when p_status = 'dismissed' then 'no_action' else coalesce(p_outcome, 'no_action') end,
         resolved_by = case when p_status = 'investigating' then null else auth.uid() end,
         resolved_at = case when p_status = 'investigating' then null else now() end
   where id = p_report;
  insert into public.moderation_actions(admin_account, admin_label, action, reason, report_id, target_account)
    values (auth.uid(), lbl, case p_status when 'dismissed' then 'dismiss_report' when 'resolved' then 'resolve_report' else 'investigate_report' end,
            coalesce(nullif(btrim(p_note), ''), 'Under investigation'), p_report, r.reported_account);
  if p_status in ('resolved','dismissed') then
    perform public._push(r.reporter_account, 'report_update', 'Your report was reviewed',
      case when p_status = 'resolved' and p_outcome = 'action_taken' then 'Thank you. We reviewed your report and took action.'
           else 'Thank you. We reviewed your report and found no violation that required action.' end, '#/settings/privacy');
  end if;
end $$;

create or replace function public.admin_list_actions(p_limit int default 100) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  return coalesce((select jsonb_agg(to_jsonb(a)) from (
      select m.id, m.admin_label, m.action, m.reason, m.report_id, m.created_at, m.expires_at, g.username as target_username
        from public.moderation_actions m left join public.general_identities g on g.account_id = m.target_account
       order by m.created_at desc limit least(greatest(p_limit, 1), 500)) a), '[]'::jsonb);
end $$;

create or replace function public.admin_list_audit(p_limit int default 100) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  return coalesce((select jsonb_agg(to_jsonb(a)) from (
      select l.id, u.email as admin_email, l.action, l.entity, l.entity_id, l.meta, l.created_at
        from public.audit_logs l left join auth.users u on u.id = l.actor
       order by l.created_at desc limit least(greatest(p_limit, 1), 500)) a), '[]'::jsonb);
end $$;
