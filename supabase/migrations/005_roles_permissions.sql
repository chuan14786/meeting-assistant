-- =============================================================
-- 會議助手｜Migration 005：Redmine 式角色與權限、使用者資料
-- 1. 自訂角色（roles）：每個角色勾選細項權限，在各部門指派給成員
-- 2. 使用者資料：帳號（登入名稱）、顯示名稱（真名）、職稱、電話、停用
-- 3. 可用「帳號」或 Email 登入；本人可修改自己的顯示名稱等資料
-- 4. 所有資料表權限改由角色權限判斷（has_perm）
-- 可重複執行。
-- =============================================================

-- ---------- 角色 ----------
create table if not exists public.roles (
  id text primary key check (id ~ '^[a-z0-9_]{2,40}$'),
  name text not null check (length(btrim(name)) between 1 and 40),
  position int not null default 100,
  permissions text[] not null default '{}',
  builtin boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.roles drop constraint if exists roles_permissions_check;
alter table public.roles add constraint roles_permissions_check check (permissions <@ array[
  'view_projects','add_project','edit_project','delete_project',
  'view_tasks','add_task','edit_tasks','delete_tasks',
  'view_meetings','record_meetings','confirm_meetings','manage_series',
  'use_ai_insight'
]::text[]);

insert into public.roles (id, name, position, permissions, builtin) values
  ('manager', '部門主管', 10, array[
     'view_projects','add_project','edit_project','delete_project',
     'view_tasks','add_task','edit_tasks','delete_tasks',
     'view_meetings','record_meetings','confirm_meetings','manage_series','use_ai_insight'], true),
  ('member', '成員', 20, array['view_projects','view_tasks','view_meetings','record_meetings'], true),
  ('viewer', '檢視者', 30, array['view_projects','view_tasks','view_meetings'], true)
on conflict (id) do nothing;

-- 部門成員的職務改為參照角色表
alter table public.dept_members drop constraint if exists dept_members_role_check;
alter table public.dept_members drop constraint if exists dept_members_role_fkey;
alter table public.dept_members add constraint dept_members_role_fkey
  foreign key (role) references public.roles(id) on update cascade on delete restrict;

-- ---------- 使用者資料 ----------
alter table public.profiles add column if not exists username text;
alter table public.profiles add column if not exists title text not null default '';
alter table public.profiles add column if not exists phone text not null default '';
alter table public.profiles add column if not exists locked boolean not null default false;
alter table public.profiles drop constraint if exists profiles_username_check;
alter table public.profiles add constraint profiles_username_check
  check (username is null or username ~ '^[a-z0-9][a-z0-9._-]{1,31}$');
alter table public.profiles drop constraint if exists profiles_fields_check;
alter table public.profiles add constraint profiles_fields_check
  check (length(name) <= 60 and length(title) <= 60 and length(phone) <= 40);
create unique index if not exists profiles_username_key on public.profiles(username);

-- 既有帳號：用 Email 前段當預設帳號（若格式符合且沒重複）
update public.profiles p set username = x.u
from (
  select id, lower(regexp_replace(split_part(email, '@', 1), '[^A-Za-z0-9._-]', '', 'g')) as u
  from public.profiles where username is null
) x
where p.id = x.id and x.u ~ '^[a-z0-9][a-z0-9._-]{1,31}$'
  and not exists (select 1 from public.profiles q where q.username = x.u)
  and (select count(*) from public.profiles r
       where r.username is null and lower(regexp_replace(split_part(r.email, '@', 1), '[^A-Za-z0-9._-]', '', 'g')) = x.u) = 1;

-- ---------- 權限輔助函式 ----------
-- 停用的帳號視為 locked，所有權限都失效
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select case when locked then 'locked' else role end from public.profiles where id = auth.uid()
$$;

create or replace function public.is_active() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('admin','member'), false)
$$;

-- 在某部門是否有某項權限（管理者全部都有）
create or replace function public.has_perm(d uuid, p text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin'
    or (public.is_active() and d is not null and exists (
      select 1 from public.dept_members dm join public.roles r on r.id = dm.role
      where dm.user_id = auth.uid() and dm.dept_id = d and p = any(r.permissions))), false)
$$;

-- 在任何一個部門有某項權限
create or replace function public.has_any_perm(p text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin'
    or (public.is_active() and exists (
      select 1 from public.dept_members dm join public.roles r on r.id = dm.role
      where dm.user_id = auth.uid() and p = any(r.permissions))), false)
$$;

-- 相容舊函式：「可管理任務」＝ edit_tasks
create or replace function public.can_edit(d uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.has_perm(d, 'edit_tasks')
$$;

create or replace function public.my_mgr_depts() returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(dm.dept_id), '{}') from public.dept_members dm join public.roles r on r.id = dm.role
  where dm.user_id = auth.uid() and 'edit_tasks' = any(r.permissions)
$$;

-- ---------- 角色表權限 ----------
alter table public.roles enable row level security;
drop policy if exists roles_read on public.roles;
create policy roles_read on public.roles for select to authenticated using (public.is_active());
drop policy if exists roles_write on public.roles;
create policy roles_write on public.roles for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

-- ---------- 專案 ----------
drop policy if exists projects_read on public.projects;
create policy projects_read on public.projects for select to authenticated using (
  public.has_perm(dept_id, 'view_projects')
  or (public.is_active() and exists (select 1 from public.tasks t where t.project_id = projects.id and t.assignee = auth.uid()))
);
drop policy if exists projects_insert on public.projects;
create policy projects_insert on public.projects for insert to authenticated with check (public.has_perm(dept_id, 'add_project'));
drop policy if exists projects_update on public.projects;
create policy projects_update on public.projects for update to authenticated
  using (public.has_perm(dept_id, 'edit_project')) with check (public.has_perm(dept_id, 'edit_project'));
drop policy if exists projects_delete on public.projects;
create policy projects_delete on public.projects for delete to authenticated using (public.has_perm(dept_id, 'delete_project'));

-- ---------- 任務 ----------
drop policy if exists tasks_read on public.tasks;
create policy tasks_read on public.tasks for select to authenticated using (
  public.has_perm(dept_id, 'view_tasks') or (public.is_active() and assignee = auth.uid())
);
-- 有「新增任務」權限可在部門內新增；任何啟用中的人都可新增指派給自己的任務
drop policy if exists tasks_insert on public.tasks;
create policy tasks_insert on public.tasks for insert to authenticated with check (
  public.is_active() and (public.has_perm(dept_id, 'add_task') or assignee = auth.uid())
);
-- 有「管理任務」權限可改部門內所有任務；其他人只能改自己負責的（且不能轉派）
drop policy if exists tasks_update on public.tasks;
create policy tasks_update on public.tasks for update to authenticated
  using (public.has_perm(dept_id, 'edit_tasks') or (public.is_active() and assignee = auth.uid()))
  with check (public.has_perm(dept_id, 'edit_tasks') or (public.is_active() and assignee = auth.uid()));
drop policy if exists tasks_delete on public.tasks;
create policy tasks_delete on public.tasks for delete to authenticated using (public.has_perm(dept_id, 'delete_tasks'));

-- ---------- 會議記錄 ----------
drop policy if exists meetings_read on public.meetings;
create policy meetings_read on public.meetings for select to authenticated using (public.has_perm(dept_id, 'view_meetings'));
drop policy if exists meetings_insert on public.meetings;
create policy meetings_insert on public.meetings for insert to authenticated with check (
  public.has_perm(dept_id, 'confirm_meetings') or (public.has_perm(dept_id, 'record_meetings') and status = 'draft')
);
drop policy if exists meetings_update on public.meetings;
create policy meetings_update on public.meetings for update to authenticated
  using (public.has_perm(dept_id, 'confirm_meetings')) with check (public.has_perm(dept_id, 'confirm_meetings'));
drop policy if exists meetings_update_own_draft on public.meetings;
create policy meetings_update_own_draft on public.meetings for update to authenticated
  using (created_by = auth.uid() and status = 'draft' and public.has_perm(dept_id, 'record_meetings'))
  with check (created_by = auth.uid() and status = 'draft' and public.has_perm(dept_id, 'record_meetings'));
drop policy if exists meetings_delete on public.meetings;
create policy meetings_delete on public.meetings for delete to authenticated using (public.has_perm(dept_id, 'confirm_meetings'));

-- ---------- 會議系列 ----------
drop policy if exists series_read on public.meeting_series;
create policy series_read on public.meeting_series for select to authenticated using (public.has_perm(dept_id, 'view_meetings'));
drop policy if exists series_insert on public.meeting_series;
create policy series_insert on public.meeting_series for insert to authenticated with check (public.has_perm(dept_id, 'manage_series'));
drop policy if exists series_update on public.meeting_series;
create policy series_update on public.meeting_series for update to authenticated
  using (public.has_perm(dept_id, 'manage_series')) with check (public.has_perm(dept_id, 'manage_series'));
drop policy if exists series_delete on public.meeting_series;
create policy series_delete on public.meeting_series for delete to authenticated using (public.has_perm(dept_id, 'manage_series'));

-- ---------- 延續議題：改為需要「確認會議」權限 ----------
create or replace function public.mention_task(p_task uuid, p_meeting uuid, p_note text default '')
returns void
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  m public.meetings;
  t public.tasks;
begin
  select * into m from public.meetings where id = p_meeting;
  if not found then raise exception '找不到會議'; end if;
  if me is null or not public.has_perm(m.dept_id, 'confirm_meetings') then
    raise exception '你沒有確認這個部門會議的權限';
  end if;
  select * into t from public.tasks where id = p_task for update;
  if not found then raise exception '找不到任務'; end if;
  if not coalesce(public.has_perm(t.dept_id, 'view_tasks') or (t.series_id is not null and t.series_id = m.series_id), false) then
    raise exception '這個任務不在你的權限範圍內';
  end if;
  if exists (select 1 from jsonb_array_elements(t.mentions) e where e->>'meeting' = p_meeting::text) then
    return;
  end if;
  update public.tasks set mentions = t.mentions || jsonb_build_array(jsonb_build_object(
      'meeting', p_meeting, 'date', m.mdate, 'title', m.title, 'note', coalesce(p_note, ''), 'by', me, 'at', now()))
  where id = p_task;
  insert into public.comments (task_id, author, body)
  values (p_task, me, '在「' || m.title || '」（' || coalesce(m.mdate::text, '') || '）再次被提出'
          || case when coalesce(p_note, '') <> '' then '：' || p_note else '' end);
end $$;

-- ---------- 本人修改自己的資料（不能改角色、部門、停用狀態） ----------
create or replace function public.update_my_profile(p_name text, p_username text, p_title text default '', p_phone text default '')
returns void
language plpgsql security definer set search_path = public as $$
declare
  u text := nullif(lower(btrim(coalesce(p_username, ''))), '');
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if length(btrim(coalesce(p_name, ''))) = 0 then raise exception '請填寫顯示名稱'; end if;
  if u is not null and u !~ '^[a-z0-9][a-z0-9._-]{1,31}$' then
    raise exception '帳號只能用英文小寫、數字與 . _ -，2 到 32 個字元';
  end if;
  if u is not null and exists (select 1 from public.profiles where username = u and id <> auth.uid()) then
    raise exception '這個帳號已經有人使用';
  end if;
  update public.profiles set name = btrim(p_name), username = u,
    title = btrim(coalesce(p_title, '')), phone = btrim(coalesce(p_phone, ''))
  where id = auth.uid();
end $$;

-- ---------- 用帳號登入：查出對應的 Email（停用或待核准的帳號查不到） ----------
create or replace function public.login_email(p_login text) returns text
language sql stable security definer set search_path = public as $$
  select email from public.profiles
  where username = lower(btrim(p_login)) and not locked and role in ('admin','member')
  limit 1
$$;

-- ---------- 管理者查看最後登入時間 ----------
create or replace function public.admin_last_logins() returns table (id uuid, last_sign_in_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.my_role(), '') <> 'admin' then raise exception '僅管理者可使用'; end if;
  return query select u.id, u.last_sign_in_at from auth.users u;
end $$;

-- ---------- 註冊時：帶入帳號（沒填就用 Email 前段） ----------
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s public.app_settings;
  r text;
  u text;
begin
  select * into s from public.app_settings where id = 1;
  r := case
    when lower(new.email) = any (select lower(x) from unnest(coalesce(s.admin_emails, '{}'::text[])) as x) then 'admin'
    when coalesce(s.auto_approve_domain, false)
         and lower(split_part(new.email, '@', 2)) = any (select lower(x) from unnest(coalesce(s.allowed_domains, '{}'::text[])) as x) then 'member'
    else 'pending'
  end;
  u := lower(btrim(coalesce(new.raw_user_meta_data->>'username', '')));
  if u = '' then u := lower(regexp_replace(split_part(new.email, '@', 1), '[^A-Za-z0-9._-]', '', 'g')); end if;
  if u !~ '^[a-z0-9][a-z0-9._-]{1,31}$' or exists (select 1 from public.profiles where username = u) then u := null; end if;
  insert into public.profiles (id, email, name, role, username)
  values (new.id, new.email,
          left(coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)), 60),
          r, u)
  on conflict (id) do nothing;
  return new;
end $$;

-- ---------- 授權 ----------
grant select, insert, update, delete on public.roles to authenticated;
revoke execute on function public.update_my_profile(text, text, text, text) from public, anon;
revoke execute on function public.admin_last_logins() from public, anon;
revoke execute on function public.has_perm(uuid, text), public.has_any_perm(text) from public, anon;
grant execute on function public.has_perm(uuid, text), public.has_any_perm(text), public.can_edit(uuid),
  public.my_mgr_depts(), public.update_my_profile(text, text, text, text), public.admin_last_logins() to authenticated;
grant execute on function public.login_email(text) to anon, authenticated;

do $$ begin
  alter publication supabase_realtime add table public.roles;
exception when duplicate_object then null; end $$;
