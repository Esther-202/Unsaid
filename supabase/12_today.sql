-- =====================================================================
-- UNSAID  ·  12_today.sql     (run after 11_push.sql; safe to repeat)
-- "Today": anonymous answers to the daily question ("me too" + any emoji),
-- a one-tap mood check-in with crowd results, "Unsent letters", personal
-- streaks, and a streak for two people who keep chatting.
-- Everything is anonymous: no names are stored with or shown on answers,
-- moods or letters. A "day" is the UTC calendar day.
-- =====================================================================
create table if not exists public.daily_answers (
  id uuid primary key default gen_random_uuid(),
  day date not null,
  account_id uuid not null references public.accounts(id) on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 280),
  hidden boolean not null default false,
  created_at timestamptz not null default now(),
  unique (day, account_id)
);
create index if not exists daily_answers_day_idx on public.daily_answers(day, created_at desc);
create table if not exists public.daily_moods (
  day date not null,
  account_id uuid not null references public.accounts(id) on delete cascade,
  mood smallint not null check (mood between 1 and 6),
  primary key (day, account_id)
);
create table if not exists public.letters (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  to_label text check (to_label is null or char_length(btrim(to_label)) between 1 and 40),
  body text not null check (char_length(btrim(body)) between 20 and 1500),
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists letters_created_idx on public.letters(created_at desc);
create table if not exists public.daily_reactions (
  kind text not null check (kind in ('answer','letter')),
  target_id uuid not null,
  account_id uuid not null references public.accounts(id) on delete cascade,
  emoji text not null check (emoji = 'main' or emoji ~ '^[^[:alnum:][:space:]<>&"''`]{1,12}$'),
  created_at timestamptz not null default now(),
  primary key (kind, target_id, account_id, emoji)
);
create index if not exists daily_reactions_target_idx on public.daily_reactions(kind, target_id);
create table if not exists public.daily_flags (
  kind text not null check (kind in ('answer','letter')),
  target_id uuid not null,
  account_id uuid not null references public.accounts(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (kind, target_id, account_id)
);
create table if not exists public.daily_activity (
  account_id uuid not null references public.accounts(id) on delete cascade,
  day date not null,
  primary key (account_id, day)
);
do $$ declare t text; begin
  foreach t in array array['daily_answers','daily_moods','letters','daily_reactions','daily_flags','daily_activity'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);     -- only the functions below can touch these
  end loop;
end $$;

-- helpers --------------------------------------------------------------
create or replace function public._today() returns date language sql stable as $$ select (now() at time zone 'utc')::date $$;
create or replace function public._touch_day(p_acct uuid) returns void language sql security definer set search_path = public, pg_temp as $$
  insert into public.daily_activity(account_id, day) values (p_acct, (now() at time zone 'utc')::date) on conflict do nothing $$;

-- consecutive active days ending today (or yesterday, so the streak is still alive until the day is over)
create or replace function public._streak(p_acct uuid) returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare d date := public._today(); cur int := 0; done boolean; best int;
begin
  done := exists (select 1 from public.daily_activity where account_id = p_acct and day = d);
  if not done then d := d - 1; end if;
  while exists (select 1 from public.daily_activity where account_id = p_acct and day = d) loop cur := cur + 1; d := d - 1; end loop;
  select coalesce(max(c), 0) into best from (select count(*) c from (select day - (row_number() over (order by day))::int as g from public.daily_activity where account_id = p_acct) x group by g) y;
  return jsonb_build_object('current', cur, 'best', greatest(best, cur), 'done_today', done);
end $$;

-- answers ---------------------------------------------------------------
create or replace function public.answer_today(p_body text) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('daily_answer', 20, 3600);
  insert into public.daily_answers(day, account_id, body) values (public._today(), auth.uid(), btrim(p_body))
  on conflict (day, account_id) do update set body = excluded.body returning id into v;
  perform public._touch_day(auth.uid());
  return v;
end $$;

create or replace function public.delete_my_answer() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v uuid;
begin
  perform public._assert_ok();
  delete from public.daily_answers where day = public._today() and account_id = auth.uid() returning id into v;
  if v is not null then delete from public.daily_reactions where kind = 'answer' and target_id = v; delete from public.daily_flags where kind = 'answer' and target_id = v; end if;
end $$;

create or replace function public._reactions_json(p_kind text, p_id uuid) returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('emoji', e.emoji, 'count', e.c, 'mine', e.mine) order by e.c desc, e.first_at), '[]'::jsonb)
    from (select emoji, count(*) c, bool_or(account_id = auth.uid()) mine, min(created_at) first_at from public.daily_reactions
           where kind = p_kind and target_id = p_id and emoji <> 'main' group by emoji) e $$;

create or replace function public.list_answers(p_day date default null, p_sort text default 'top', p_limit int default 30, p_offset int default 0) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare d date := coalesce(p_day, public._today());
begin
  perform public._assert_ok();
  if d < public._today() - 14 or d > public._today() then raise exception 'Invalid day.'; end if;
  return coalesce((select jsonb_agg(to_jsonb(x)) from (
    select a.id, a.body, a.created_at, (a.account_id = auth.uid()) as is_mine,
           (select count(*) from public.daily_reactions r where r.kind = 'answer' and r.target_id = a.id and r.emoji = 'main') as main_count,
           exists (select 1 from public.daily_reactions r where r.kind = 'answer' and r.target_id = a.id and r.emoji = 'main' and r.account_id = auth.uid()) as main_mine,
           public._reactions_json('answer', a.id) as reactions,
           left(md5(a.id::text), 6) as seed
      from public.daily_answers a
     where a.day = d and not a.hidden
     order by case when p_sort = 'new' then null else (select count(*) from public.daily_reactions r where r.kind = 'answer' and r.target_id = a.id and r.emoji = 'main') end desc nulls last, a.created_at desc
     limit least(greatest(p_limit, 1), 60) offset greatest(p_offset, 0)) x), '[]'::jsonb);
end $$;

-- mood -------------------------------------------------------------------
create or replace function public.mood_stats(p_day date default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare d date := coalesce(p_day, public._today()); c jsonb; tot int; mine smallint;
begin
  perform public._assert_ok();
  select coalesce(jsonb_object_agg(mood::text, n), '{}'::jsonb), coalesce(sum(n), 0) into c, tot from (select mood, count(*) n from public.daily_moods where day = d group by mood) q;
  select mood into mine from public.daily_moods where day = d and account_id = auth.uid();
  return jsonb_build_object('counts', c, 'total', tot, 'mine', mine);
end $$;

create or replace function public.set_mood(p_mood int) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_can_post();
  perform public._rl_check('daily_mood', 30, 3600);
  if p_mood is null or p_mood not between 1 and 6 then raise exception 'Invalid mood.'; end if;
  insert into public.daily_moods(day, account_id, mood) values (public._today(), auth.uid(), p_mood) on conflict (day, account_id) do update set mood = excluded.mood;
  perform public._touch_day(auth.uid());
  return public.mood_stats();
end $$;

-- everything the Home card needs in one call
create or replace function public.today_state() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a record;
begin
  perform public._assert_ok();
  select id, body into a from public.daily_answers where day = public._today() and account_id = auth.uid();
  return jsonb_build_object('answer', case when a.id is null then null else jsonb_build_object('id', a.id, 'body', a.body) end,
    'answers', (select count(*) from public.daily_answers where day = public._today() and not hidden),
    'mood', public.mood_stats(), 'streak', public._streak(auth.uid()));
end $$;

-- unsent letters -------------------------------------------------------------
create or replace function public.write_letter(p_body text, p_to text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('letter', 5, 3600, 'You have written a lot of letters. Please try again a little later.');
  if (select count(*) from public.letters where account_id = auth.uid() and created_at > now() - interval '24 hours') >= 3 then
    raise exception 'You can post up to 3 letters a day.'; end if;
  insert into public.letters(account_id, to_label, body) values (auth.uid(), nullif(btrim(coalesce(p_to, '')), ''), btrim(p_body)) returning id into v;
  perform public._touch_day(auth.uid());
  return v;
end $$;

create or replace function public.delete_my_letter(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  delete from public.letters where id = p_id and account_id = auth.uid();
  if found then delete from public.daily_reactions where kind = 'letter' and target_id = p_id; delete from public.daily_flags where kind = 'letter' and target_id = p_id; end if;
end $$;

create or replace function public.list_letters(p_sort text default 'new', p_limit int default 20, p_offset int default 0) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_ok();
  return coalesce((select jsonb_agg(to_jsonb(x)) from (
    select l.id, l.to_label, l.body, l.created_at, (l.account_id = auth.uid()) as is_mine,
           (select count(*) from public.daily_reactions r where r.kind = 'letter' and r.target_id = l.id and r.emoji = 'main') as main_count,
           exists (select 1 from public.daily_reactions r where r.kind = 'letter' and r.target_id = l.id and r.emoji = 'main' and r.account_id = auth.uid()) as main_mine,
           public._reactions_json('letter', l.id) as reactions, left(md5(l.id::text), 6) as seed
      from public.letters l
     where not l.hidden and (p_sort <> 'top' or l.created_at > now() - interval '30 days')
     order by case when p_sort = 'top' then (select count(*) from public.daily_reactions r where r.kind = 'letter' and r.target_id = l.id and r.emoji = 'main') end desc nulls last, l.created_at desc
     limit least(greatest(p_limit, 1), 50) offset greatest(p_offset, 0)) x), '[]'::jsonb);
end $$;

-- reactions and reports (shared by answers and letters) -----------------------------
create or replace function public.react_daily(p_kind text, p_id uuid, p_emoji text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare owner uuid;
begin
  perform public._assert_can_post();
  perform public._rl_check('daily_react', 150, 3600);
  if p_kind = 'answer' then select account_id into owner from public.daily_answers where id = p_id and not hidden;
  elsif p_kind = 'letter' then select account_id into owner from public.letters where id = p_id and not hidden;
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

-- anyone can flag; three different people hide it until an admin looks
create or replace function public.flag_daily(p_kind text, p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare owner uuid; n int;
begin
  perform public._assert_can_post();
  perform public._rl_check('daily_flag', 30, 3600);
  if p_kind = 'answer' then select account_id into owner from public.daily_answers where id = p_id;
  elsif p_kind = 'letter' then select account_id into owner from public.letters where id = p_id;
  else raise exception 'Invalid.'; end if;
  if owner is null then return; end if;
  if owner = auth.uid() then raise exception 'You can''t report your own post.'; end if;
  insert into public.daily_flags(kind, target_id, account_id) values (p_kind, p_id, auth.uid()) on conflict do nothing;
  select count(*) into n from public.daily_flags where kind = p_kind and target_id = p_id;
  if n >= 3 then
    if p_kind = 'answer' then update public.daily_answers set hidden = true where id = p_id; else update public.letters set hidden = true where id = p_id; end if;
  end if;
end $$;

-- admin tools ----------------------------------------------------------------------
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
    limit 200) x), '[]'::jsonb);
end $$;

create or replace function public.admin_set_daily_hidden(p_kind text, p_id uuid, p_hidden boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  if p_kind = 'answer' then update public.daily_answers set hidden = p_hidden where id = p_id;
  elsif p_kind = 'letter' then update public.letters set hidden = p_hidden where id = p_id;
  else raise exception 'Invalid.'; end if;
  if not p_hidden then delete from public.daily_flags where kind = p_kind and target_id = p_id; end if;
end $$;

create or replace function public.admin_delete_daily(p_kind text, p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._assert_admin();
  if p_kind = 'answer' then delete from public.daily_answers where id = p_id;
  elsif p_kind = 'letter' then delete from public.letters where id = p_id;
  else raise exception 'Invalid.'; end if;
  delete from public.daily_reactions where kind = p_kind and target_id = p_id; delete from public.daily_flags where kind = p_kind and target_id = p_id;
end $$;

-- a streak for two people who keep chatting (uses only message DATES, never content) --------
create or replace function public.chat_streak(p_conv uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare d date := public._today(); cur int := 0; me uuid; me_today boolean; other_today boolean; both_today boolean;
begin
  perform public._assert_ok();
  select alias_id into me from public.dm_participants where conversation_id = p_conv and account_id = auth.uid() and deleted_at is null;
  if me is null then raise exception 'Conversation not found.' using errcode = '42501'; end if;
  me_today := exists (select 1 from public.dm_messages where conversation_id = p_conv and alias_id = me and (created_at at time zone 'utc')::date = d);
  other_today := exists (select 1 from public.dm_messages where conversation_id = p_conv and alias_id <> me and (created_at at time zone 'utc')::date = d);
  both_today := me_today and other_today;
  if not both_today then d := d - 1; end if;
  while (select count(distinct alias_id) from public.dm_messages where conversation_id = p_conv and (created_at at time zone 'utc')::date = d) = 2 loop cur := cur + 1; d := d - 1; end loop;
  return jsonb_build_object('current', cur, 'both_today', both_today, 'me_today', me_today, 'other_today', other_today);
end $$;

do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('answer_today','delete_my_answer','list_answers','mood_stats','set_mood','today_state','write_letter','delete_my_letter','list_letters','react_daily','flag_daily','admin_list_daily_flagged','admin_set_daily_hidden','admin_delete_daily','chat_streak') loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('_today','_touch_day','_streak','_reactions_json') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
