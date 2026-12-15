-- =========================================================
-- 020：檢視可與部門共用、上週週報權限
-- 1. saved_views.shared_dept：設定後，該部門（含下層部門）的成員都看得到這個檢視。
--    上層部門（例如事業部負責人）也看得到。只有建立者能修改或刪除；共用的人只能看、或另存一份自己的。
--    檢視只存條件，任務仍依每個人自己的權限顯示。
-- 2. 新權限 weekly_report（整理週報）：預設給部門負責人、部門主管。
--    之後要開放給所有人，到「角色與權限」勾選即可。
-- =========================================================

-- 1. 共用檢視
alter table public.saved_views add column if not exists shared_dept uuid references public.depts(id) on delete set null;
create index if not exists saved_views_shared_idx on public.saved_views(shared_dept) where shared_dept is not null;

-- 我是否屬於這個部門、它的下層部門，或它的上層部門（例如事業部負責人）
create or replace function public.in_dept_tree(d uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(d is not null and public.is_active() and exists (
    select 1 from public.dept_members dm
    where dm.user_id = auth.uid() and dm.dept_id = any(public.dept_desc(d) || public.dept_anc(d))), false)
$$;
revoke execute on function public.in_dept_tree(uuid) from public, anon;
grant execute on function public.in_dept_tree(uuid) to authenticated;

drop policy if exists views_select on public.saved_views;
drop policy if exists views_insert on public.saved_views;
drop policy if exists views_update on public.saved_views;
create policy views_select on public.saved_views for select to authenticated using (
  user_id = (select auth.uid())
  or (shared_dept is not null and ((select public.is_admin()) or public.in_dept_tree(shared_dept)))
);
create policy views_insert on public.saved_views for insert to authenticated with check (
  user_id = (select auth.uid()) and (select public.is_active())
  and (shared_dept is null or (select public.is_admin()) or public.in_dept_tree(shared_dept))
);
create policy views_update on public.saved_views for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid())
    and (shared_dept is null or (select public.is_admin()) or public.in_dept_tree(shared_dept)));

-- 2. 週報權限
alter table public.roles drop constraint if exists roles_permissions_check;
alter table public.roles add constraint roles_permissions_check check (permissions <@ array[
  'view_projects','add_project','edit_project','delete_project',
  'view_tasks','add_task','edit_tasks','delete_tasks',
  'view_meetings','record_meetings','confirm_meetings','manage_series',
  'use_ai_insight','weekly_report'
]::text[]);
update public.roles set permissions = array_append(permissions, 'weekly_report')
  where id in ('head', 'manager') and not ('weekly_report' = any(permissions));
