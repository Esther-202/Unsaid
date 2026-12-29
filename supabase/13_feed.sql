-- =====================================================================
-- UNSAID  ·  13_feed.sql     (run after 12_today.sql; safe to repeat)
-- The Feed: short anonymous posts. Every post gets its OWN random name, so
-- two posts by the same person cannot be linked. In the comments under a
-- post, each person keeps one random name for that post only; the writer of
-- the post is marked "Author" inside that post only.
-- =====================================================================
create table if not exists public.posts (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  alias text not null,
  body text not null check (char_length(btrim(body)) between 1 and 1000),
  category text check (category is null or category in ('relationships','life','friendship','confessions','education','funny','random')),
  intent text check (intent is null or intent in ('venting','advice')),
  expires_at timestamptz,
  hidden boolean not null default false,
  edited_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists posts_feed_idx on public.posts(created_at desc) where not hidden;
create table if not exists public.post_comments (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  account_id uuid not null references public.accounts(id) on delete cascade,
  alias text not null,
  body text not null check (char_length(btrim(body)) between 1 and 500),
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists post_comments_post_idx on public.post_comments(post_id, created_at);
create table if not exists public.post_aliases (            -- one name per person per post
  post_id uuid not null references public.posts(id) on delete cascade,
  account_id uuid not null references public.accounts(id) on delete cascade,
  alias text not null,
  primary key (post_id, account_id),
  unique (post_id, alias)
);
do $$ declare t text; begin
  foreach t in array array['posts','post_comments','post_aliases'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- let the shared reaction / report tables also cover posts and comments
alter table public.daily_reactions drop constraint if exists daily_reactions_kind_check;
alter table public.daily_reactions add constraint daily_reactions_kind_check check (kind in ('answer','letter','post'));
alter table public.daily_flags drop constraint if exists daily_flags_kind_check;
alter table public.daily_flags add constraint daily_flags_kind_check check (kind in ('answer','letter','post','comment'));

create or replace function public._post_alias(p_acct uuid) returns text language plpgsql security definer set search_path = public, pg_temp as $$
begin return public._gen_username(p_acct, 'none', null); end $$;

-- posts --------------------------------------------------------------------
create or replace function public.create_post(p_body text, p_category text default null, p_intent text default null, p_fade boolean default false) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v uuid; a text;
begin
  perform public._assert_can_post();
  perform public._rl_check('post', 10, 3600, 'You are posting a lot. Please try again a little later.');
  if (select count(*) from public.posts where account_id = auth.uid() and created_at > now() - interval '24 hours') >= 20 then
    raise exception 'You can write up to 20 posts a day.'; end if;
  a := public._post_alias(auth.uid());
  insert into public.posts(account_id, alias, body, category, intent, expires_at)
    values (auth.uid(), a, btrim(p_body), nullif(p_category, ''), nullif(p_intent, ''), case when p_fade then now() + interval '24 hours' end) returning id into v;
  insert into public.post_aliases(post_id, account_id, alias) values (v, auth.uid(), a);
  perform public._touch_day(auth.uid());
  return v;
end $$;

create or replace function public.edit_post(p_id uuid, p_body text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_can_post();
  update public.posts set body = btrim(p_body), edited_at = now() where id = p_id and account_id = auth.uid();
  if not found then raise exception 'Not found.' using errcode = '42501'; end if;
end $$;

create or replace function public.delete_my_post(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  delete from public.posts where id = p_id and account_id = auth.uid();
  if found then
    delete from public.daily_reactions where kind = 'post' and target_id = p_id;
    delete from public.daily_flags where (kind = 'post' and target_id = p_id) or (kind = 'comment' and target_id in (select id from public.post_comments where post_id = p_id));
  end if;
end $$;

create or replace function public._post_json(p public.posts) returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', p.id, 'alias', p.alias, 'body', p.body, 'category', p.category, 'intent', p.intent, 'created_at', p.created_at,
    'edited', p.edited_at is not null, 'fades_at', p.expires_at, 'is_mine', p.account_id = auth.uid(),
    'main_count', (select count(*) from public.daily_reactions r where r.kind = 'post' and r.target_id = p.id and r.emoji = 'main'),
    'main_mine', exists (select 1 from public.daily_reactions r where r.kind = 'post' and r.target_id = p.id and r.emoji = 'main' and r.account_id = auth.uid()),
    'reactions', public._reactions_json('post', p.id),
    'comments', (select count(*) from public.post_comments c where c.post_id = p.id and not c.hidden),
    'seed', left(md5(p.id::text), 6)) $$;

create or replace function public.list_feed(p_category text default null, p_before timestamptz default null, p_limit int default 20) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((select jsonb_agg(public._post_json(x) order by x.created_at desc) from (
    select * from public.posts p where not p.hidden and (p.expires_at is null or p.expires_at > now())
       and (p_category is null or p.category = p_category) and (p_before is null or p.created_at < p_before)
     order by p.created_at desc limit least(greatest(p_limit, 1), 40)) x), '[]'::jsonb);
end $$;

create or replace function public.get_post(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.posts;
begin
  perform public._assert_ok();
  select * into p from public.posts where id = p_id and not hidden and (expires_at is null or expires_at > now());
  if p.id is null then raise exception 'This post is no longer available.'; end if;
  return public._post_json(p);
end $$;

-- comments -----------------------------------------------------------------------
create or replace function public.add_comment(p_post uuid, p_body text) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.posts; a text; v uuid; n int := 0;
begin
  perform public._assert_can_post();
  perform public._rl_check('post_comment', 40, 3600, 'You are commenting a lot. Please try again a little later.');
  select * into p from public.posts where id = p_post and not hidden and (expires_at is null or expires_at > now());
  if p.id is null then raise exception 'This post is no longer available.'; end if;
  select alias into a from public.post_aliases where post_id = p_post and account_id = auth.uid();
  while a is null loop
    n := n + 1; if n > 20 then raise exception 'Please try again.'; end if;
    begin
      a := public._post_alias(auth.uid());
      insert into public.post_aliases(post_id, account_id, alias) values (p_post, auth.uid(), a);
    exception when unique_violation then
      select alias into a from public.post_aliases where post_id = p_post and account_id = auth.uid();   -- raced with myself
    end;
  end loop;
  insert into public.post_comments(post_id, account_id, alias, body) values (p_post, auth.uid(), a, btrim(p_body)) returning id into v;
  perform public._touch_day(auth.uid());
  return v;
end $$;

create or replace function public.list_comments(p_post uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare owner uuid;
begin
  perform public._assert_ok();
  select account_id into owner from public.posts where id = p_post and not hidden and (expires_at is null or expires_at > now());
  if owner is null then raise exception 'This post is no longer available.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'alias', c.alias, 'body', c.body, 'created_at', c.created_at,
            'is_author', c.account_id = owner, 'is_mine', c.account_id = auth.uid()) order by c.created_at)
     from (select * from public.post_comments where post_id = p_post and not hidden order by created_at limit 300) c), '[]'::jsonb);
end $$;

create or replace function public.delete_my_comment(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  delete from public.post_comments where id = p_id and account_id = auth.uid();
  if found then delete from public.daily_flags where kind = 'comment' and target_id = p_id; end if;
end $$;

-- reactions & reports: extend the shared functions from 12_today.sql ------------------------
create or replace function public.react_daily(p_kind text, p_id uuid, p_emoji text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare owner uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('daily_react', 150, 3600);
  if p_kind = 'answer' then select account_id into owner from public.daily_answers where id = p_id and not hidden;
  elsif p_kind = 'letter' then select account_id into owner from public.letters where id = p_id and not hidden;
  elsif p_kind = 'post' then select account_id into owner from public.posts where id = p_id and not hidden and (expires_at is null or expires_at > now());
  else raise exception 'Invalid.'; end if;
  if owner is null then raise exception 'This is no longer available.'; end if;
  if p_emoji is null or not (p_emoji = 'main' or p_emoji ~ '^[^[:alnum:][:space:]<>&"''`]{1,12}$') then raise exception 'Invalid reaction.'; end if;
  if p_emoji = 'main' and owner = auth.uid() then raise exception 'You can''t say this about your own post.'; end if;
  if exists (select 1 from public.daily_reactions where kind = p_kind and target_id = p_id and account_id = auth.uid() and emoji = p_emoji) then
    delete from public.daily_reactions where kind = p_kind and target_id = p_id and account_id = auth.uid() and emoji = p_emoji;
  else
    if (select count(distinct emoji) from public.daily_reactions where kind = p_kind and target_id = p_id and emoji <> 'main') >= 12
       and not exists (select 1 from public.daily_reactions where kind = p_kind and target_id = p_id and emoji = p_emoji) then raise exception 'Too many different reactions on this.'; end if;
    insert into public.daily_reactions(kind, target_id, account_id, emoji) values (p_kind, p_id, auth.uid(), p_emoji);
  end if;
end $$;

create or replace function public.flag_daily(p_kind text, p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare owner uuid; n int;
begin
  perform public._assert_can_post();
  perform public._rl_check('daily_flag', 30, 3600);
  if p_kind = 'answer' then select account_id into owner from public.daily_answers where id = p_id;
  elsif p_kind = 'letter' then select account_id into owner from public.letters where id = p_id;
  elsif p_kind = 'post' then select account_id into owner from public.posts where id = p_id;
  elsif p_kind = 'comment' then select account_id into owner from public.post_comments where id = p_id;
  else raise exception 'Invalid.'; end if;
  if owner is null then return; end if;
  if owner = auth.uid() then raise exception 'You can''t report your own post.'; end if;
  insert into public.daily_flags(kind, target_id, account_id) values (p_kind, p_id, auth.uid()) on conflict do nothing;
  select count(*) into n from public.daily_flags where kind = p_kind and target_id = p_id;
  if n >= 3 then
    if p_kind = 'answer' then update public.daily_answers set hidden = true where id = p_id;
    elsif p_kind = 'letter' then update public.letters set hidden = true where id = p_id;
    elsif p_kind = 'post' then update public.posts set hidden = true where id = p_id;
    else update public.post_comments set hidden = true where id = p_id; end if;
  end if;
end $$;

-- admin tools: same screen, now also posts and comments ----------------------------------------
create or replace function public.admin_list_daily_flagged() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.flags desc, x.created_at desc) from (
    select 'answer'::text as kind, a.id, a.body, null::text as to_label, a.hidden, a.created_at, (select count(*) from public.daily_flags f where f.kind = 'answer' and f.target_id = a.id) as flags
      from public.daily_answers a where a.hidden or exists (select 1 from public.daily_flags f where f.kind = 'answer' and f.target_id = a.id)
    union all
    select 'letter', l.id, l.body, l.to_label, l.hidden, l.created_at, (select count(*) from public.daily_flags f where f.kind = 'letter' and f.target_id = l.id)
      from public.letters l where l.hidden or exists (select 1 from public.daily_flags f where f.kind = 'letter' and f.target_id = l.id)
    union all
    select 'post', p.id, p.body, p.alias, p.hidden, p.created_at, (select count(*) from public.daily_flags f where f.kind = 'post' and f.target_id = p.id)
      from public.posts p where p.hidden or exists (select 1 from public.daily_flags f where f.kind = 'post' and f.target_id = p.id)
    union all
    select 'comment', c.id, c.body, c.alias, c.hidden, c.created_at, (select count(*) from public.daily_flags f where f.kind = 'comment' and f.target_id = c.id)
      from public.post_comments c where c.hidden or exists (select 1 from public.daily_flags f where f.kind = 'comment' and f.target_id = c.id)
    limit 200) x), '[]'::jsonb);
end $$;

create or replace function public.admin_set_daily_hidden(p_kind text, p_id uuid, p_hidden boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  if p_kind = 'answer' then update public.daily_answers set hidden = p_hidden where id = p_id;
  elsif p_kind = 'letter' then update public.letters set hidden = p_hidden where id = p_id;
  elsif p_kind = 'post' then update public.posts set hidden = p_hidden where id = p_id;
  elsif p_kind = 'comment' then update public.post_comments set hidden = p_hidden where id = p_id;
  else raise exception 'Invalid.'; end if;
  if not p_hidden then delete from public.daily_flags where kind = p_kind and target_id = p_id; end if;
end $$;

create or replace function public.admin_delete_daily(p_kind text, p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  if p_kind = 'answer' then delete from public.daily_answers where id = p_id;
  elsif p_kind = 'letter' then delete from public.letters where id = p_id;
  elsif p_kind = 'post' then delete from public.posts where id = p_id;
  elsif p_kind = 'comment' then delete from public.post_comments where id = p_id;
  else raise exception 'Invalid.'; end if;
  delete from public.daily_reactions where kind = p_kind and target_id = p_id; delete from public.daily_flags where kind = p_kind and target_id = p_id;
end $$;

do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('create_post','edit_post','delete_my_post','list_feed','get_post','add_comment','list_comments','delete_my_comment','react_daily','flag_daily','admin_list_daily_flagged','admin_set_daily_hidden','admin_delete_daily') loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname in ('_post_alias','_post_json') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
