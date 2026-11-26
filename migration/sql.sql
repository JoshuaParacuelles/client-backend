-- ═══════════════════════════════════════════════════════════════════
-- Civil Registry — database setup (single, clean, re-runnable)
-- Run in the Supabase SQL editor. Safe to run again.
-- Sections:
--   1.  Tables
--   2.  Control number trigger
--   2b. Notification status sync trigger (bell pill = request status)
--   3.  OTP attempt counter
--   4.  Data integrity constraints
--   5.  Notification read-state functions
--   6.  Row Level Security + grants
--   7.  Realtime
--   8.  Backfill stale notification statuses
--   9.  Offline sync support (sync_operations, replay guard, cleanup)
-- ═══════════════════════════════════════════════════════════════════


-- ───────────────────────────────────────────────────────────────────
-- 1. TABLES
-- ───────────────────────────────────────────────────────────────────

-- 1a) Unified request table
create table if not exists civil_registry_request (
    id                      bigserial primary key,
    record_type             text not null check (record_type in ('birth', 'death', 'marriage')),
    control_no              text unique,
    status                  text not null default 'PENDING',

    -- birth-specific
    child_firstname         text,
    child_middlename        text,
    child_surname           text,
    birth_month             text,
    birth_date              text,
    birth_year              text,
    place_of_birth          text,

    -- death-specific
    deceased_firstname      text,
    deceased_middlename     text,
    deceased_surname        text,
    death_month             text,
    death_date              text,
    death_year              text,
    place_of_death          text,

    -- marriage-specific
    husband_fullname        text,
    wife_maiden_name        text,
    marriage_date           text,
    place_of_marriage       text,

    -- common to all three
    num_copies              text,
    purposes                text,
    form_type               text,
    requester_name          text,
    requester_relationship  text,
    requester_address       text,
    requester_telephone     text,
    registry_no             text,
    date_of_registration    date,
    book                    text,
    page                    text,
    search_by               text,

    signature_path          text,
    created_at              timestamptz not null default now()
);

alter table civil_registry_request add column if not exists updated_at      timestamptz not null default now();
alter table civil_registry_request add column if not exists requester_email text;

create index if not exists idx_civil_registry_request_type   on civil_registry_request (record_type);
create index if not exists idx_civil_registry_request_status on civil_registry_request (status);


-- 1b) Notifications
-- is_read / read_at / read_by are LEGACY (global read flag). Kept so the
-- Flask routes/notification.py keeps working. The frontend now uses
-- notification_reads (per admin).
create table if not exists notification (
    id                bigserial primary key,
    record_type       text not null,
    record_id         bigint not null,
    control_no        text,
    title             text not null,
    message           text not null,
    request_snapshot  jsonb,
    is_read           boolean not null default false,
    read_at           timestamptz,
    read_by           text,
    created_at        timestamptz not null default now()
);

create index if not exists idx_notification_is_read    on notification (is_read);
create index if not exists idx_notification_created_at on notification (created_at desc);


-- 1c) Per-admin read state (used by useNotifications.js)
-- The foreign key is REQUIRED: the frontend embeds notification_reads(username)
-- in its select, and PostgREST only allows that when a FK exists.
-- ON DELETE CASCADE removes read rows when a notification is deleted.
create table if not exists notification_reads (
    username         text        not null,
    notification_id  bigint      not null references notification (id) on delete cascade,
    read_at          timestamptz not null default now(),
    primary key (username, notification_id)
);

create index if not exists idx_notification_reads_notification on notification_reads (notification_id);


-- 1d) Storage bucket for signatures
insert into storage.buckets (id, name, public)
values ('signatures', 'signatures', false)
on conflict (id) do nothing;

-- 1e) Private storage for optional feedback screenshots and attachments.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
    'feedback-attachments',
    'feedback-attachments',
    false,
    5242880,
    array['image/png', 'image/jpeg', 'image/webp']
)
on conflict (id) do update
set name = excluded.name,
    public = false,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

-- 1f) Citizen feedback reports (Flask service role only)
create table if not exists feedback_reports (
    id               uuid primary key,
    issue_type       text not null,
    issue_subtype    text,
    description      text not null check (char_length(description) between 1 and 500),
    page_url         text not null default '',
    user_agent       text not null default '',
    screenshot_path  text,
    attachment_path  text,
    status           text not null default 'open'
                     check (status in ('open', 'in_progress', 'closed')),
    created_at       timestamptz not null default now()
);

alter table feedback_reports add column if not exists issue_subtype text;

-- Migrate the column used by the earlier feedback widget implementation.
do $$
begin
    if exists (
        select 1
        from information_schema.columns
        where table_schema = 'public'
          and table_name = 'feedback_reports'
          and column_name = 'other_issue_type'
    ) then
        execute 'update public.feedback_reports
                 set issue_subtype = other_issue_type
                 where issue_subtype is null';
    end if;
end $$;

alter table feedback_reports drop constraint if exists feedback_reports_issue_type_check;
alter table feedback_reports
    add constraint feedback_reports_issue_type_check check (issue_type in (
                         'Bug Report', 'Feature Suggestion',
                         'General Feedback', 'Content Error', 'Other Issue'
                     ));
alter table feedback_reports drop constraint if exists feedback_reports_other_issue_type_check;
alter table feedback_reports drop constraint if exists feedback_reports_issue_subtype_check;
alter table feedback_reports
    add constraint feedback_reports_issue_subtype_check check (
        (issue_type = 'Other Issue' and issue_subtype is not null
            and char_length(btrim(issue_subtype)) between 1 and 100)
        or (issue_type <> 'Other Issue' and issue_subtype is null)
    );

create index if not exists idx_feedback_reports_created_at
    on feedback_reports (created_at desc);


-- ───────────────────────────────────────────────────────────────────
-- 2. CONTROL NUMBER (atomic, Manila date)
-- ───────────────────────────────────────────────────────────────────
create or replace function set_control_no() returns trigger
language plpgsql as $$
begin
  if new.control_no is null then
    new.control_no :=
      (case new.record_type when 'birth' then 'BR' when 'death' then 'DR' else 'MR' end)
      || '-' || to_char(now() at time zone 'Asia/Manila', 'YYYYMMDD')
      || '-' || lpad(new.id::text, 5, '0');
  end if;
  return new;
end $$;

drop trigger if exists trg_set_control_no on civil_registry_request;
create trigger trg_set_control_no
before insert on civil_registry_request
for each row execute function set_control_no();


-- ───────────────────────────────────────────────────────────────────
-- 2b. SYNC NOTIFICATION BELL STATUS WITH REQUEST STATUS
-- Kung mausab ang civil_registry_request.status, ma-update sad ang
-- status sa request_snapshot sa mga notification sa maong request.
-- Online requests ra (source = 'online_request'); ang PAY-/record
-- notifications dili masagolan.
-- ───────────────────────────────────────────────────────────────────
create or replace function public.sync_notification_request_status()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status is distinct from old.status then
    update public.notification n
    set request_snapshot = jsonb_set(
          jsonb_set(n.request_snapshot, '{status}', to_jsonb(upper(new.status)), true),
          '{updated_at}', to_jsonb(coalesce(new.updated_at, now())), true
        )
    where n.control_no = new.control_no
      and lower(n.record_type) = lower(new.record_type)
      and n.request_snapshot->>'source' = 'online_request';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_sync_notification_request_status on civil_registry_request;
create trigger trg_sync_notification_request_status
after update of status on civil_registry_request
for each row execute function public.sync_notification_request_status();


-- ───────────────────────────────────────────────────────────────────
-- 3. OTP ATTEMPT COUNTER (atomic)
-- Requires the email_verification table to already exist.
-- ───────────────────────────────────────────────────────────────────
create or replace function bump_verification_attempts(p_email text)
returns int
language sql security definer set search_path = public as $$
  update email_verification
     set attempts = coalesce(attempts, 0) + 1
   where email = p_email
  returning attempts;
$$;

revoke all on function bump_verification_attempts(text) from public, anon, authenticated;
grant execute on function bump_verification_attempts(text) to service_role;


-- ───────────────────────────────────────────────────────────────────
-- 4. DATA INTEGRITY (NOT VALID = old rows are not checked)
-- ───────────────────────────────────────────────────────────────────
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'chk_status') then
    alter table civil_registry_request
      add constraint chk_status
      check (status in ('PENDING','PROCESSING','COMPLETED','REJECTED')) not valid;
  end if;

  if not exists (select 1 from pg_constraint where conname = 'chk_email') then
    alter table civil_registry_request
      add constraint chk_email
      check (requester_email ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$') not valid;
  end if;
end $$;


-- ───────────────────────────────────────────────────────────────────
-- 5. NOTIFICATION READ-STATE FUNCTIONS (called via supabase.rpc)
-- p_types = document types this user handles ('birth','marriage','death').
-- NULL means all types.
-- ───────────────────────────────────────────────────────────────────

drop function if exists notification_unread_count(text);
drop function if exists notification_mark_all_read(text);
drop function if exists notification_unread_count_for_types(text, text[]);
drop function if exists notification_mark_all_read_for_types(text, text[]);

create or replace function notification_unread_count(p_username text, p_types text[] default null)
returns int
language sql stable as $$
  select count(*)::int
    from notification n
   where (p_types is null or n.record_type = any(p_types))
     and not exists (
       select 1 from notification_reads r
        where r.notification_id = n.id
          and r.username = p_username
     );
$$;

create or replace function notification_mark_all_read(p_username text, p_types text[] default null)
returns void
language sql as $$
  insert into notification_reads (username, notification_id)
  select p_username, n.id
    from notification n
   where p_types is null or n.record_type = any(p_types)
  on conflict do nothing;
$$;

grant execute on function notification_unread_count(text, text[])  to anon, authenticated;
grant execute on function notification_mark_all_read(text, text[]) to anon, authenticated;


-- ───────────────────────────────────────────────────────────────────
-- 6. ROW LEVEL SECURITY + GRANTS
-- Flask uses the service role (bypasses RLS).
-- The React app uses the anon key, so it needs explicit access to
-- ONLY the two notification tables.
-- ───────────────────────────────────────────────────────────────────

-- 6a) Locked down completely (Flask / service role only)
alter table civil_registry_request enable row level security;
revoke all on civil_registry_request from anon, authenticated;

alter table feedback_reports enable row level security;
revoke all on feedback_reports from anon, authenticated;
grant all on feedback_reports to service_role;

do $$
begin
  if to_regclass('public.email_verification') is not null then
    alter table email_verification enable row level security;
    revoke all on email_verification from anon, authenticated;
  end if;
end $$;

-- 6b) notification: frontend may read and delete (Flask inserts)
alter table notification enable row level security;
revoke all on notification from anon, authenticated;
grant select, delete on notification to anon, authenticated;

drop policy if exists "notification_select_anon" on notification;
create policy "notification_select_anon"
  on notification for select
  to anon, authenticated
  using (true);

drop policy if exists "notification_delete_anon" on notification;
create policy "notification_delete_anon"
  on notification for delete
  to anon, authenticated
  using (true);

-- 6c) notification_reads: frontend manages its own read rows
alter table notification_reads enable row level security;
revoke all on notification_reads from anon, authenticated;
grant select, insert, update, delete on notification_reads to anon, authenticated;

drop policy if exists "notification_reads_all_anon" on notification_reads;
create policy "notification_reads_all_anon"
  on notification_reads for all
  to anon, authenticated
  using (true)
  with check (true);

-- 6d) No sequence access for the public roles
revoke all on all sequences in schema public from anon, authenticated;


-- ───────────────────────────────────────────────────────────────────
-- 7. REALTIME
-- Full replica identity so DELETE/UPDATE events carry the old row
-- (the frontend filters read events by username).
-- ───────────────────────────────────────────────────────────────────
alter table notification       replica identity full;
alter table notification_reads replica identity full;

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'notification'
  ) then
    alter publication supabase_realtime add table public.notification;
  end if;

  if not exists (
    select 1 from pg_publication_tables
     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'notification_reads'
  ) then
    alter publication supabase_realtime add table public.notification_reads;
  end if;
end $$;


-- ───────────────────────────────────────────────────────────────────
-- 8. BACKFILL: ayohon ang daan nga online-request notifications nga
-- stale o walay status sa snapshot. Re-runnable; walay mausab kung
-- sync na ang tanan.
-- ───────────────────────────────────────────────────────────────────
update public.notification n
set request_snapshot = jsonb_set(
      n.request_snapshot, '{status}', to_jsonb(upper(r.status)), true
    )
from public.civil_registry_request r
where n.control_no = r.control_no
  and lower(n.record_type) = lower(r.record_type)
  and n.request_snapshot->>'source' = 'online_request'
  and upper(coalesce(n.request_snapshot->>'status', '')) is distinct from upper(r.status);


-- ───────────────────────────────────────────────────────────────────
-- 9. OFFLINE SYNC SUPPORT
--
-- 9a) sync_operations: one row per replayed offline request. The Flask
--     replay guard (routes/sync.py) claims an op_id here before running
--     the route, so a retried request cannot create a second record.
--     response_body keeps the original JSON response so a duplicate
--     replay can return the same id (needed for Document Tracking
--     offline creates).
--
-- 9b) Cleanup: notifications created by an offline replay are only
--     inserted once (the replay guard runs the route exactly once), so
--     no trigger is needed. This section removes any duplicate
--     notification rows left by earlier replays of the same transaction
--     (same record_type, record_id, control_no, title, created within
--     the same minute). Keeps the oldest row.
--
-- 9c) Document Tracking never writes to notification. This section
--     adds a CHECK so a stray 'tracking' or 'document' row cannot be
--     inserted later. NOT VALID skips existing rows.
-- ───────────────────────────────────────────────────────────────────

-- 9a) sync_operations
create table if not exists sync_operations (
    op_id          text primary key,
    status         text not null default 'processing'
                   check (status in ('processing', 'applied')),
    status_code    int,
    user_id        text,
    claimed_at     timestamptz not null default now(),
    applied_at     timestamptz,
    response_body  jsonb
);

-- For databases where sync_operations already exists without the new column.
alter table sync_operations add column if not exists response_body jsonb;
alter table sync_operations add column if not exists status_code   int;
alter table sync_operations add column if not exists user_id       text;
alter table sync_operations add column if not exists claimed_at    timestamptz not null default now();
alter table sync_operations add column if not exists applied_at    timestamptz;

create index if not exists idx_sync_operations_status     on sync_operations (status);
create index if not exists idx_sync_operations_claimed_at on sync_operations (claimed_at);

-- Only the Flask backend (service role) touches this table.
alter table sync_operations enable row level security;
revoke all on sync_operations from anon, authenticated;

-- Old claims (applied more than 30 days ago) are no longer needed for the
-- duplicate check. Run this manually or from a scheduled job:
--   delete from sync_operations
--    where status = 'applied' and applied_at < now() - interval '30 days';


-- 9b) Remove duplicate notifications from earlier replays.
-- Keeps the lowest id in each group. Read-state rows for the deleted
-- duplicates are removed by ON DELETE CASCADE.
delete from notification n
using notification d
where n.record_type = d.record_type
  and n.record_id   = d.record_id
  and coalesce(n.control_no, '') = coalesce(d.control_no, '')
  and n.title       = d.title
  and date_trunc('minute', n.created_at) = date_trunc('minute', d.created_at)
  and n.id > d.id;


-- 9c) Only the three vital-record types may exist in notification.
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'chk_notification_record_type') then
    alter table notification
      add constraint chk_notification_record_type
      check (record_type in ('birth', 'death', 'marriage')) not valid;
  end if;
end $$;


-- Refresh PostgREST's schema cache so the new table/functions are visible.
-- Keep this LAST so every change above is included.
notify pgrst, 'reload schema';
