-- =============================================================
-- 會議助手｜Migration 002
-- 1. 一人可屬多個部門，每個部門各自設定職務（主管／成員）
-- 2. 專案加上開始日
-- 3. 任務加上進度（0–100%）、階段交接規則、交接紀錄
-- 4. 交接用的安全函式 handoff_task（目前負責人也能把任務交給別人）
-- 已經跑過 setup.sql 的專案，在 SQL Editor 執行這份即可（可重複執行）。
-- =============================================================

-- ---------- 部門成員（多對多） ----------
create table if not exists public.dept_members (
  user_id uuid not null references public.profiles(id) on delete cascade,
  dept_id uuid not null references public.depts(id) on delete cascade,
  role text not null default 'member' check (role in ('manager','member')),
  created_at timestamptz not null default now(),
  primary key (user_id, dept_id)
);
create index if not exists dept_members_dept_idx on public.dept_members(dept_id);

-- 舊資料搬移：profiles.dept_id → dept_members
do $$
begin
  if exists (select 1 from information_schema.columns where table_schema='public' and table_name='profiles' and column_name='dept_id') then
    insert into public.dept_members (user_id, dept_id, role)
    select id, dept_id, case when role = 'manager' then 'manager' else 'member' end
    from public.profiles where dept_id is not null
    on conflict do nothing;
  end if;
end $$;

-- 系統角色只剩：管理者／一般成員／待核准（部門職務改記在 dept_members）
alter table public.profiles drop constraint if exists profiles_role_check;
update public.profiles set role = 'member' where role = 'manager';
alter table public.profiles add constraint profiles_role_check check (role in ('admin','member','pending'));

-- ---------- 專案開始日、任務進度與交接 ----------
alter table public.projects add column if not exists start_on date;
alter table public.tasks add column if not exists progress int not null default 0;
alter table public.tasks drop constraint if exists tasks_progress_check;
alter table public.tasks add constraint tasks_progress_check check (progress between 0 and 100);
alter table public.tasks add column if not exists stages jsonb not null default '[]';
alter table public.tasks add column if not exists handoffs jsonb not null default '[]';
update public.tasks set progress = 100 where done and progress < 100;

-- ---------- 權限輔助函式 ----------
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid()
$$;

create or replace function public.is_active() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('admin','member'), false)
$$;

-- 我所屬的所有部門
create or replace function public.my_depts() returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(dept_id), '{}') from public.dept_members where user_id = auth.uid()
$$;

-- 我擔任主管的部門
create or replace function public.my_mgr_depts() returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(dept_id), '{}') from public.dept_members where user_id = auth.uid() and role = 'manager'
$$;

-- 管理者：全部；部門主管：自己擔任主管的部門
create or replace function public.can_edit(d uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin'
     or (public.is_active() and d is not null and d = any(public.my_mgr_depts())), false)
$$;

-- 是否屬於某部門（任何職務）
create or replace function public.in_dept(d uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.is_active() and d is not null and d = any(public.my_depts()), false)
$$;

-- ---------- 重建會用到部門的權限規則 ----------
drop policy if exists projects_read on public.projects;
create policy projects_read on public.projects for select to authenticated using (
  public.my_role() = 'admin'
  or public.in_dept(dept_id)
  or exists (select 1 from public.tasks t where t.project_id = projects.id and t.assignee = auth.uid())
);

drop policy if exists tasks_read on public.tasks;
create policy tasks_read on public.tasks for select to authenticated using (
  public.my_role() = 'admin'
  or public.in_dept(dept_id)
  or (public.is_active() and assignee = auth.uid())
);

drop policy if exists meetings_read on public.meetings;
create policy meetings_read on public.meetings for select to authenticated using (
  public.my_role() = 'admin' or public.in_dept(dept_id)
);
drop policy if exists meetings_insert on public.meetings;
create policy meetings_insert on public.meetings for insert to authenticated with check (
  public.my_role() = 'admin' or public.in_dept(dept_id)
);

alter table public.dept_members enable row level security;
drop policy if exists dept_members_read on public.dept_members;
create policy dept_members_read on public.dept_members for select to authenticated using (public.is_active() or user_id = auth.uid());
drop policy if exists dept_members_write on public.dept_members;
create policy dept_members_write on public.dept_members for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

-- 舊的單一部門函式與欄位不再使用
drop function if exists public.my_dept();
alter table public.profiles drop column if exists dept_id;

-- ---------- 交接：目前負責人或部門主管可把任務交給其他成員 ----------
create or replace function public.handoff_task(p_task uuid, p_to uuid, p_note text default '', p_progress int default null, p_stage int default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  t public.tasks;
  me uuid := auth.uid();
  newp int;
  to_name text;
begin
  select * into t from public.tasks where id = p_task for update;
  if not found then raise exception '找不到任務'; end if;
  -- coalesce：任務沒有負責人時 t.assignee = me 會是 NULL，不能讓 NULL 略過檢查
  if me is null or not coalesce(public.can_edit(t.dept_id) or (public.is_active() and t.assignee = me), false) then
    raise exception '只有目前負責人或部門主管可以交接這個任務';
  end if;
  if p_to is not null then
    select name into to_name from public.profiles where id = p_to and role in ('admin','member');
    if to_name is null then raise exception '交接對象不是有效成員'; end if;
  end if;
  newp := least(100, greatest(0, coalesce(p_progress, t.progress)));
  update public.tasks set
    assignee = p_to,
    progress = newp,
    done = (newp = 100),
    done_at = case when newp = 100 then coalesce(t.done_at, current_date) else null end,
    handoffs = t.handoffs || jsonb_build_array(jsonb_build_object(
      'from', t.assignee, 'to', p_to, 'by', me, 'at', now(), 'progress', newp, 'note', coalesce(p_note, ''))),
    stages = case
      when p_stage is not null and p_stage >= 0 and p_stage < jsonb_array_length(t.stages)
      then jsonb_set(t.stages, array[p_stage::text, 'done'], 'true'::jsonb)
      else t.stages end
  where id = p_task;
  insert into public.comments (task_id, author, body)
  values (p_task, me, '已交接給 ' || coalesce(to_name, '（未指派）') || '（進度 ' || newp || '%）'
          || case when coalesce(p_note, '') <> '' then '：' || p_note else '' end);
end $$;

-- ---------- 授權 ----------
grant select, insert, update, delete on public.dept_members to authenticated;
revoke execute on function public.handoff_task(uuid, uuid, text, int, int) from public, anon;
grant execute on function public.my_role(), public.is_active(), public.my_depts(), public.my_mgr_depts(),
  public.can_edit(uuid), public.in_dept(uuid), public.handoff_task(uuid, uuid, text, int, int) to authenticated;

do $$ begin
  alter publication supabase_realtime add table public.dept_members;
exception when duplicate_object then null; end $$;
