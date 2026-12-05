-- =============================================================
-- 會議助手｜Supabase 資料庫初始化
-- 在 Supabase 後台 → SQL Editor → New query，整份貼上後按 Run（只需執行一次）
--
-- ★ 執行前請先修改最下方「初始設定」的兩個值：
--   1. admin_emails    ：管理者的 Email（用這個 Email 註冊會自動成為管理者）
--   2. allowed_domains ：公司 Email 網域
--   新註冊的帳號預設為「待核准」，看不到任何資料，需管理者核准並分派部門。
--   設定好寄信伺服器並開啟 Email 驗證後，可在網站「權限與設定」開啟「公司網域自動開通」。
-- =============================================================

create extension if not exists pgcrypto;

-- ---------- 資料表 ----------
create table public.depts (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  name text not null default '',
  role text not null default 'pending' check (role in ('admin','manager','member','pending')),
  dept_id uuid references public.depts(id) on delete set null,
  created_at timestamptz not null default now()
);

create table public.app_settings (
  id int primary key default 1 check (id = 1),
  allowed_domains text[] not null default '{}',
  admin_emails text[] not null default '{}',
  beta boolean not null default false,
  auto_approve_domain boolean not null default false,
  updated_at timestamptz not null default now()
);

create table public.projects (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  dept_id uuid references public.depts(id) on delete set null,
  owner uuid references public.profiles(id) on delete set null,
  status text not null default '進行中',
  due_on date,
  descr text not null default '',
  color text not null default '#4573d2',
  sections jsonb not null default '[{"id":"s0","name":"待辦"},{"id":"s1","name":"進行中"},{"id":"s2","name":"審核中"}]',
  updates jsonb not null default '[]',
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.meetings (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  dept_id uuid references public.depts(id) on delete set null,
  project_id uuid references public.projects(id) on delete set null,
  mdate date default current_date,
  people text not null default '',
  summary text not null default '',
  decisions jsonb not null default '[]',
  risks jsonb not null default '[]',
  transcript text not null default '',
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);

create table public.tasks (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(title) between 1 and 500),
  project_id uuid references public.projects(id) on delete set null,
  dept_id uuid references public.depts(id) on delete set null,
  section text not null default '',
  assignee uuid references public.profiles(id) on delete set null,
  start_on date,
  due_on date,
  priority text not null default '' check (priority in ('','高','中','低')),
  done boolean not null default false,
  done_at date,
  descr text not null default '',
  subtasks jsonb not null default '[]',
  meeting_id uuid references public.meetings(id) on delete set null,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.comments (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null references public.tasks(id) on delete cascade,
  author uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  body text not null check (length(body) between 1 and 4000),
  created_at timestamptz not null default now()
);

create index tasks_project_idx on public.tasks(project_id);
create index tasks_dept_idx on public.tasks(dept_id);
create index tasks_assignee_idx on public.tasks(assignee);
create index comments_task_idx on public.comments(task_id);

-- ---------- 權限輔助函式 ----------
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid()
$$;

create or replace function public.my_dept() returns uuid
language sql stable security definer set search_path = public as $$
  select dept_id from public.profiles where id = auth.uid()
$$;

create or replace function public.is_active() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('admin','manager','member'), false)
$$;

-- 管理者：全部；部門主管：自己部門
create or replace function public.can_edit(d uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin'
     or (public.my_role() = 'manager' and d is not null and d = public.my_dept()), false)
$$;

-- ---------- 新使用者自動建立個人資料 ----------
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s public.app_settings;
  r text;
begin
  select * into s from public.app_settings where id = 1;
  r := case
    when lower(new.email) = any (select lower(x) from unnest(coalesce(s.admin_emails, '{}'::text[])) as x) then 'admin'
    when coalesce(s.auto_approve_domain, false)
         and lower(split_part(new.email, '@', 2)) = any (select lower(x) from unnest(coalesce(s.allowed_domains, '{}'::text[])) as x) then 'member'
    else 'pending'
  end;
  insert into public.profiles (id, email, name, role)
  values (new.id, new.email,
          coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)),
          r)
  on conflict (id) do nothing;
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

create trigger projects_touch before update on public.projects for each row execute function public.touch_updated_at();
create trigger tasks_touch before update on public.tasks for each row execute function public.touch_updated_at();

-- ---------- 開放資料表給已登入的使用者（實際能讀寫哪些列由下方 RLS 決定） ----------
-- 新版 Supabase 用 SQL 建立的資料表預設不開放，少了這段會出現 permission denied。
grant usage on schema public to authenticated;
grant select, insert, update, delete on
  public.depts, public.profiles, public.app_settings, public.projects,
  public.meetings, public.tasks, public.comments
to authenticated;
grant execute on function public.my_role(), public.my_dept(), public.is_active(), public.can_edit(uuid) to authenticated;

-- ---------- 列層級權限（RLS） ----------
alter table public.depts enable row level security;
alter table public.profiles enable row level security;
alter table public.app_settings enable row level security;
alter table public.projects enable row level security;
alter table public.meetings enable row level security;
alter table public.tasks enable row level security;
alter table public.comments enable row level security;

-- 部門：已核准者可讀，管理者可改
create policy depts_read on public.depts for select to authenticated using (public.is_active());
create policy depts_write on public.depts for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

-- 成員資料：已核准者可看到所有人（指派任務用），自己看得到自己；只有管理者能改角色與部門
create policy profiles_read on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_active());
create policy profiles_admin_update on public.profiles for update to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');
create policy profiles_admin_delete on public.profiles for delete to authenticated
  using (public.my_role() = 'admin');

-- 系統設定：已核准者可讀，管理者可改
create policy settings_read on public.app_settings for select to authenticated using (public.is_active());
create policy settings_update on public.app_settings for update to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

-- 專案：管理者全部；其他人看自己部門，或自己有被指派任務的專案
create policy projects_read on public.projects for select to authenticated using (
  public.my_role() = 'admin'
  or (public.is_active() and dept_id = public.my_dept())
  or exists (select 1 from public.tasks t where t.project_id = projects.id and t.assignee = auth.uid())
);
create policy projects_insert on public.projects for insert to authenticated with check (public.can_edit(dept_id));
create policy projects_update on public.projects for update to authenticated
  using (public.can_edit(dept_id)) with check (public.can_edit(dept_id));
create policy projects_delete on public.projects for delete to authenticated using (public.can_edit(dept_id));

-- 任務：管理者全部；其他人看自己部門或指派給自己的
create policy tasks_read on public.tasks for select to authenticated using (
  public.my_role() = 'admin'
  or (public.is_active() and (dept_id = public.my_dept() or assignee = auth.uid()))
);
-- 主管可在本部門新增；任何已核准者可新增指派給自己的任務
create policy tasks_insert on public.tasks for insert to authenticated with check (
  public.is_active() and (public.can_edit(dept_id) or assignee = auth.uid())
);
-- 主管可改本部門；成員只能改自己負責的（且不能轉派給別人）
create policy tasks_update on public.tasks for update to authenticated
  using (public.can_edit(dept_id) or (public.is_active() and assignee = auth.uid()))
  with check (public.can_edit(dept_id) or (public.is_active() and assignee = auth.uid()));
create policy tasks_delete on public.tasks for delete to authenticated using (public.can_edit(dept_id));

-- 留言：看得到任務的人就能看與留言；本人或管理者可刪
create policy comments_read on public.comments for select to authenticated
  using (exists (select 1 from public.tasks t where t.id = comments.task_id));
create policy comments_insert on public.comments for insert to authenticated with check (
  author = auth.uid() and public.is_active()
  and exists (select 1 from public.tasks t where t.id = comments.task_id)
);
create policy comments_delete on public.comments for delete to authenticated
  using (author = auth.uid() or public.my_role() = 'admin');

-- 會議記錄
create policy meetings_read on public.meetings for select to authenticated using (
  public.my_role() = 'admin' or (public.is_active() and dept_id = public.my_dept())
);
create policy meetings_insert on public.meetings for insert to authenticated with check (
  public.is_active() and (public.my_role() = 'admin' or dept_id = public.my_dept())
);
create policy meetings_update on public.meetings for update to authenticated
  using (public.can_edit(dept_id)) with check (public.can_edit(dept_id));
create policy meetings_delete on public.meetings for delete to authenticated using (public.can_edit(dept_id));

-- ---------- 即時同步 ----------
alter publication supabase_realtime add table
  public.depts, public.profiles, public.app_settings, public.projects,
  public.meetings, public.tasks, public.comments;

-- ---------- 初始設定（★ 請修改這兩個值） ----------
insert into public.app_settings (id, allowed_domains, admin_emails, beta)
values (
  1,
  array['j-mart.com.tw'],        -- 公司 Email 網域
  array['bill0578@gmail.com'],   -- 管理者的登入 Email
  false                          -- AI 工具（Beta）先關閉
)
on conflict (id) do update
  set allowed_domains = excluded.allowed_domains,
      admin_emails = excluded.admin_emails;

-- 如果你在執行這份 SQL 之前就已經登入過，請手動把自己設為管理者：
-- update public.profiles set role = 'admin' where email = 'bill0578@gmail.com';
