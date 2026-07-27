-- ═══════════════════════════════════════════════════════════════════════════
--  CLASSROOM HUB — Supabase schema
--  Run this whole file in: Supabase Dashboard → SQL Editor → New query → Run
--
--  It creates: profiles, messages, notes (+votes), queries (+answers),
--  faculty, notifications, xp_events — plus RLS policies, the XP/streak
--  engine, notification triggers, realtime publication and the storage
--  bucket for PDF notes.
-- ═══════════════════════════════════════════════════════════════════════════


-- ───────────────────────────────────────────────────────────────────────────
-- 1. PROFILES — one row per student, auto-created on signup
-- ───────────────────────────────────────────────────────────────────────────
create table public.profiles (
  id               uuid primary key references auth.users (id) on delete cascade,
  username         text unique not null check (char_length(username) between 2 and 32),
  full_name        text default '',
  avatar_url       text,
  bio              text default '' check (char_length(bio) <= 280),
  subjects         text[] not null default '{}',          -- e.g. {'Math','Physics'}
  xp               integer not null default 0,
  streak_count     integer not null default 0,            -- consecutive active days
  last_active_date date not null default current_date,
  created_at       timestamptz not null default now()
);

alter table public.profiles enable row level security;

create policy "profiles: viewable by signed-in students"
  on public.profiles for select to authenticated using (true);

create policy "profiles: users update their own"
  on public.profiles for update to authenticated
  using (auth.uid() = id) with check (auth.uid() = id);

-- Column-level hardening: students edit identity fields only. XP, streaks and
-- activity dates belong to the XP engine (security-definer functions run as
-- the table owner, so award_xp() is unaffected by these grants).
revoke update on public.profiles from authenticated;
grant update (username, full_name, avatar_url, bio, subjects)
  on public.profiles to authenticated;

-- Auto-create a profile whenever someone signs up.
-- Username comes from signup metadata, falling back to the email local part.
create or replace function public.handle_new_user()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  base_name text;
begin
  base_name := coalesce(
    nullif(new.raw_user_meta_data ->> 'username', ''),
    split_part(new.email, '@', 1)
  );
  begin
    insert into public.profiles (id, username, full_name, avatar_url)
    values (
      new.id,
      base_name,
      coalesce(new.raw_user_meta_data ->> 'full_name', ''),
      coalesce(
        new.raw_user_meta_data ->> 'avatar_url',
        'https://api.dicebear.com/9.x/thumbs/svg?seed=' || new.id
      )
    );
  exception when unique_violation then
    -- Username taken → append a short random suffix and retry once.
    insert into public.profiles (id, username, full_name, avatar_url)
    values (
      new.id,
      base_name || '_' || substr(md5(new.id::text), 1, 4),
      coalesce(new.raw_user_meta_data ->> 'full_name', ''),
      'https://api.dicebear.com/9.x/thumbs/svg?seed=' || new.id
    );
  end;
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();


-- ───────────────────────────────────────────────────────────────────────────
-- 2. XP & STREAK ENGINE (gamification core)
--    award_xp() is only callable from security-definer triggers/functions,
--    never directly by clients — so XP can't be farmed from the console.
-- ───────────────────────────────────────────────────────────────────────────
create table public.xp_events (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  amount     integer not null,
  reason     text not null,
  created_at timestamptz not null default now()
);

alter table public.xp_events enable row level security;

create policy "xp_events: users read their own history"
  on public.xp_events for select to authenticated using (auth.uid() = user_id);

create or replace function public.award_xp(target uuid, amount integer, reason text)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if target is null then return; end if;

  insert into public.xp_events (user_id, amount, reason) values (target, amount, reason);

  update public.profiles p
  set xp = greatest(0, p.xp + amount),
      -- Streak logic: same day → unchanged, yesterday → +1, older → reset to 1
      streak_count = case
        when p.last_active_date = current_date then p.streak_count
        when p.last_active_date = current_date - 1 then p.streak_count + 1
        else 1
      end,
      last_active_date = current_date
  where p.id = target;
end;
$$;

-- Lock it down: only definer functions/triggers may award XP.
revoke execute on function public.award_xp(uuid, integer, text) from public, anon, authenticated;

-- Called by the Pomodoro widget when a focus session completes (+5 XP).
create or replace function public.complete_pomodoro()
returns void
language plpgsql security definer set search_path = public
as $$
begin
  perform public.award_xp(auth.uid(), 5, 'Completed a Pomodoro focus session');
end;
$$;


-- ───────────────────────────────────────────────────────────────────────────
-- 3. MESSAGES — global classroom chat + direct messages ("The Pulse")
--    recipient_id NULL  → message in the global #general room
--    recipient_id set   → private DM between sender and recipient
-- ───────────────────────────────────────────────────────────────────────────
create table public.messages (
  id           bigint generated always as identity primary key,
  sender_id    uuid not null references public.profiles (id) on delete cascade,
  recipient_id uuid references public.profiles (id) on delete cascade,
  content      text not null check (char_length(content) between 1 and 2000),
  created_at   timestamptz not null default now()
);

create index messages_global_idx on public.messages (created_at) where recipient_id is null;
create index messages_dm_idx     on public.messages (sender_id, recipient_id, created_at);

alter table public.messages enable row level security;

create policy "messages: read global or your own DMs"
  on public.messages for select to authenticated
  using (recipient_id is null or auth.uid() in (sender_id, recipient_id));

create policy "messages: send as yourself"
  on public.messages for insert to authenticated
  with check (auth.uid() = sender_id);


-- ───────────────────────────────────────────────────────────────────────────
-- 4. NOTES — the resource sharing hub (PDFs live in the 'notes' bucket)
-- ───────────────────────────────────────────────────────────────────────────
create table public.notes (
  id          uuid primary key default gen_random_uuid(),
  uploader_id uuid not null references public.profiles (id) on delete cascade,
  title       text not null check (char_length(title) between 3 and 120),
  description text not null default '',
  subject     text not null,                       -- e.g. 'Math'
  topic       text not null default '',            -- e.g. 'Fourier Series'
  file_path   text not null,                       -- path inside the 'notes' bucket
  file_size   bigint not null default 0,           -- bytes, for the UI badge
  downloads   integer not null default 0,
  score       integer not null default 0,          -- denormalised Σ votes (trigger-maintained)
  created_at  timestamptz not null default now()
);

create index notes_subject_idx on public.notes (subject);
create index notes_score_idx   on public.notes (score desc, created_at desc);

alter table public.notes enable row level security;

create policy "notes: viewable by signed-in students"
  on public.notes for select to authenticated using (true);

create policy "notes: upload as yourself"
  on public.notes for insert to authenticated with check (auth.uid() = uploader_id);

create policy "notes: uploader can edit"
  on public.notes for update to authenticated
  using (auth.uid() = uploader_id) with check (auth.uid() = uploader_id);

-- Uploaders may fix metadata, but score/downloads stay trigger-territory.
revoke update on public.notes from authenticated;
grant update (title, description, subject, topic)
  on public.notes to authenticated;

create policy "notes: uploader can delete"
  on public.notes for delete to authenticated using (auth.uid() = uploader_id);

-- Upvote / downvote (one vote per student per note)
create table public.note_votes (
  note_id    uuid not null references public.notes (id) on delete cascade,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  value      smallint not null check (value in (-1, 1)),
  created_at timestamptz not null default now(),
  primary key (note_id, user_id)
);

alter table public.note_votes enable row level security;

create policy "note_votes: viewable by signed-in students"
  on public.note_votes for select to authenticated using (true);

create policy "note_votes: vote as yourself"
  on public.note_votes for insert to authenticated with check (auth.uid() = user_id);

create policy "note_votes: change your vote"
  on public.note_votes for update to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

create policy "note_votes: remove your vote"
  on public.note_votes for delete to authenticated using (auth.uid() = user_id);

-- Keep notes.score in sync with the votes table.
create or replace function public.sync_note_score()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  target_note uuid := coalesce(new.note_id, old.note_id);
begin
  update public.notes n
  set score = coalesce((select sum(value) from public.note_votes v where v.note_id = target_note), 0)
  where n.id = target_note;
  return coalesce(new, old);
end;
$$;

create trigger on_note_vote_change
  after insert or update or delete on public.note_votes
  for each row execute function public.sync_note_score();

-- +25 XP for sharing a note.
create or replace function public.on_note_created()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  perform public.award_xp(new.uploader_id, 25, 'Uploaded a note: ' || new.title);
  return new;
end;
$$;

create trigger trg_note_created
  after insert on public.notes
  for each row execute function public.on_note_created();

-- Download counter (RLS would block non-owners from a raw UPDATE).
create or replace function public.increment_downloads(note uuid)
returns void
language sql security definer set search_path = public
as $$
  update public.notes set downloads = downloads + 1 where id = note;
$$;


-- ───────────────────────────────────────────────────────────────────────────
-- 5. QUERIES + ANSWERS — the Reddit-style Q&A board
-- ───────────────────────────────────────────────────────────────────────────
create table public.queries (
  id         uuid primary key default gen_random_uuid(),
  author_id  uuid not null references public.profiles (id) on delete cascade,
  title      text not null check (char_length(title) between 5 and 160),
  body       text not null,
  tags       text[] not null default '{}',          -- e.g. {'Math','Urgent'}
  is_solved  boolean not null default false,
  created_at timestamptz not null default now()
);

create index queries_tags_idx    on public.queries using gin (tags);
create index queries_created_idx on public.queries (created_at desc);

alter table public.queries enable row level security;

create policy "queries: viewable by signed-in students"
  on public.queries for select to authenticated using (true);

create policy "queries: ask as yourself"
  on public.queries for insert to authenticated with check (auth.uid() = author_id);

create policy "queries: author can edit / mark solved"
  on public.queries for update to authenticated
  using (auth.uid() = author_id) with check (auth.uid() = author_id);

create policy "queries: author can delete"
  on public.queries for delete to authenticated using (auth.uid() = author_id);

create table public.answers (
  id          uuid primary key default gen_random_uuid(),
  query_id    uuid not null references public.queries (id) on delete cascade,
  author_id   uuid not null references public.profiles (id) on delete cascade,
  body        text not null check (char_length(body) >= 1),
  is_accepted boolean not null default false,
  created_at  timestamptz not null default now()
);

create index answers_query_idx on public.answers (query_id, created_at);

alter table public.answers enable row level security;

create policy "answers: viewable by signed-in students"
  on public.answers for select to authenticated using (true);

create policy "answers: reply as yourself"
  on public.answers for insert to authenticated with check (auth.uid() = author_id);

-- The answer's author may edit it; the QUERY's author may accept it.
create policy "answers: author edits, query-author accepts"
  on public.answers for update to authenticated
  using (
    auth.uid() = author_id
    or auth.uid() = (select q.author_id from public.queries q where q.id = query_id)
  );

-- Belt & braces: only the query's author can flip is_accepted (stops
-- answer authors self-accepting for the +50 XP payout).
create or replace function public.guard_answer_acceptance()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if new.is_accepted is distinct from old.is_accepted
     and auth.uid() is distinct from (select author_id from public.queries where id = new.query_id)
  then
    raise exception 'Only the query author can accept an answer';
  end if;
  return new;
end;
$$;

create trigger trg_guard_answer_acceptance
  before update on public.answers
  for each row execute function public.guard_answer_acceptance();

-- +10 XP for answering, and notify the query author.
create or replace function public.on_answer_created()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  q record;
  responder text;
begin
  perform public.award_xp(new.author_id, 10, 'Answered a query');

  select author_id, title into q from public.queries where id = new.query_id;
  select username into responder from public.profiles where id = new.author_id;

  if q.author_id is distinct from new.author_id then
    insert into public.notifications (user_id, actor_id, type, title, body, link)
    values (
      q.author_id, new.author_id, 'reply',
      coalesce(responder, 'Someone') || ' answered your query',
      q.title, '/queries'
    );
  end if;
  return new;
end;
$$;

create trigger trg_answer_created
  after insert on public.answers
  for each row execute function public.on_answer_created();

-- Accepting an answer: marks the query solved, +50 XP, notifies the answerer.
create or replace function public.on_answer_accepted()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if new.is_accepted and not old.is_accepted then
    update public.queries set is_solved = true where id = new.query_id;
    perform public.award_xp(new.author_id, 50, 'Answer accepted');

    insert into public.notifications (user_id, actor_id, type, title, body, link)
    values (
      new.author_id,
      (select author_id from public.queries where id = new.query_id),
      'solved',
      'Your answer was accepted! 🎉',
      '+50 XP added to your account',
      '/queries'
    );
  end if;
  return new;
end;
$$;

create trigger trg_answer_accepted
  after update of is_accepted on public.answers
  for each row execute function public.on_answer_accepted();


-- ───────────────────────────────────────────────────────────────────────────
-- 6. FACULTY DIRECTORY — read-only for students, managed by admins
-- ───────────────────────────────────────────────────────────────────────────
create table public.faculty (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  title        text not null default '',            -- 'Professor', 'Asst. Professor'…
  subject      text not null,
  department   text not null default '',
  photo_url    text,
  phone        text,
  email        text,
  office_hours text,                                -- 'Mon & Wed · 2–4 PM'
  room         text
);

alter table public.faculty enable row level security;

create policy "faculty: viewable by signed-in students"
  on public.faculty for select to authenticated using (true);
-- (No insert/update policies → only the service role / dashboard can manage rows.)


-- ───────────────────────────────────────────────────────────────────────────
-- 7. NOTIFICATIONS — written only by security-definer triggers
-- ───────────────────────────────────────────────────────────────────────────
create table public.notifications (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  actor_id   uuid references public.profiles (id) on delete set null,
  type       text not null check (type in ('reply', 'message', 'note', 'solved')),
  title      text not null,
  body       text not null default '',
  link       text not null default '',
  read       boolean not null default false,
  created_at timestamptz not null default now()
);

create index notifications_user_idx on public.notifications (user_id, read, created_at desc);

alter table public.notifications enable row level security;

create policy "notifications: read your own"
  on public.notifications for select to authenticated using (auth.uid() = user_id);

create policy "notifications: mark your own as read"
  on public.notifications for update to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- DM → notify the recipient.
create or replace function public.on_message_created()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  sender_name text;
begin
  if new.recipient_id is not null then
    select username into sender_name from public.profiles where id = new.sender_id;
    insert into public.notifications (user_id, actor_id, type, title, body, link)
    values (
      new.recipient_id, new.sender_id, 'message',
      'New message from ' || coalesce(sender_name, 'a classmate'),
      left(new.content, 90), '/chat'
    );
  end if;
  return new;
end;
$$;

create trigger trg_message_created
  after insert on public.messages
  for each row execute function public.on_message_created();


-- ───────────────────────────────────────────────────────────────────────────
-- 8. LEADERBOARD VIEW
-- ───────────────────────────────────────────────────────────────────────────
create view public.leaderboard
with (security_invoker = true) as
  select id, username, full_name, avatar_url, xp, streak_count
  from public.profiles
  order by xp desc, streak_count desc
  limit 50;


-- ───────────────────────────────────────────────────────────────────────────
-- 9. REALTIME — broadcast INSERTs to subscribed clients (RLS still applies)
-- ───────────────────────────────────────────────────────────────────────────
alter publication supabase_realtime add table public.messages;
alter publication supabase_realtime add table public.notifications;
alter publication supabase_realtime add table public.notes;


-- ───────────────────────────────────────────────────────────────────────────
-- 10. STORAGE — public bucket for shared PDF notes
-- ───────────────────────────────────────────────────────────────────────────
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('notes', 'notes', true, 26214400, array['application/pdf'])   -- 25 MB cap
on conflict (id) do nothing;

create policy "notes bucket: students can upload to their own folder"
  on storage.objects for insert to authenticated
  with check (bucket_id = 'notes' and (storage.foldername(name))[1] = auth.uid()::text);

create policy "notes bucket: anyone signed-in can read"
  on storage.objects for select to authenticated
  using (bucket_id = 'notes');

create policy "notes bucket: owner can delete"
  on storage.objects for delete to authenticated
  using (bucket_id = 'notes' and (storage.foldername(name))[1] = auth.uid()::text);


-- ───────────────────────────────────────────────────────────────────────────
-- 11. SEED — a few faculty rows so the directory isn't empty
-- ───────────────────────────────────────────────────────────────────────────
insert into public.faculty (name, title, subject, department, photo_url, phone, email, office_hours, room) values
  ('Dr. Anita Deshmukh', 'Professor',        'Discrete Mathematics', 'Mathematics',      'https://api.dicebear.com/9.x/notionists/svg?seed=Anita',  '+977-980-111-2233', 'anita.deshmukh@campus.edu', 'Mon & Wed · 2–4 PM',  'B-204'),
  ('Prof. Rajan Koirala', 'Professor',       'Data Structures',      'Computer Science', 'https://api.dicebear.com/9.x/notionists/svg?seed=Rajan',  '+977-980-222-3344', 'rajan.koirala@campus.edu',  'Tue & Thu · 11–1 PM', 'C-101'),
  ('Dr. Meera Shrestha',  'Asst. Professor', 'Quantum Physics',      'Physics',          'https://api.dicebear.com/9.x/notionists/svg?seed=Meera',  '+977-981-333-4455', 'meera.shrestha@campus.edu', 'Fri · 10–12 AM',      'A-310'),
  ('Prof. David Chen',    'Professor',       'Microeconomics',       'Economics',        'https://api.dicebear.com/9.x/notionists/svg?seed=David',  '+977-982-444-5566', 'david.chen@campus.edu',     'Mon · 3–5 PM',        'D-112'),
  ('Dr. Sunita Rai',      'Assoc. Professor','Organic Chemistry',    'Chemistry',        'https://api.dicebear.com/9.x/notionists/svg?seed=Sunita', '+977-984-555-6677', 'sunita.rai@campus.edu',     'Wed & Fri · 1–3 PM',  'E-208');

-- ═══════════════════════════════════════════════════════════════════════════
--  Done ✔  Next steps in the dashboard:
--  1. Authentication → Providers → enable Email (and Google if you like).
--  2. Authentication → URL Configuration → add http://localhost:3000/**
-- ═══════════════════════════════════════════════════════════════════════════
