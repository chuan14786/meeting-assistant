-- =========================================================
-- 014：部門階層（事業部 › 部門）、部門負責人、協作者
--
-- 部門階層
--   depts.parent_id 指向上層單位，例如「百貨事業部 › 營業部」。
--   在上層單位擔任的角色，自動涵蓋底下所有部門：
--   百貨事業部的部門負責人，看得到、管得到營業部、商品部、行銷企劃部。
--
-- 新角色
--   head   部門負責人：部門最高主管，擁有部門全部權限；每個部門只能有一位。
--   collab 協作者：只看得到「指派給自己」或「請自己審核」的任務，
--          看不到該部門的其他任務、專案、會議與議題。
-- =========================================================

-- 1. 部門階層欄位
alter table public.depts add column if not exists parent_id uuid references public.depts(id) on delete restrict;
alter table public.depts add column if not exists sort int not null default 100;
create index if not exists depts_parent_idx on public.depts(parent_id);
alter table public.depts drop constraint if exists depts_name_len;
alter table public.depts add constraint depts_name_len check (length(btrim(name)) between 1 and 40);

-- 自己與所有下層部門
create or replace function public.dept_desc(d uuid) returns uuid[]
language sql stable security definer set search_path = public as $$
  with recursive t(id, lvl) as (
    select d, 0 where d is not null
    union all
    select x.id, t.lvl + 1 from public.depts x join t on x.parent_id = t.id where t.lvl < 10
  ) select coalesce(array_agg(id), '{}'::uuid[]) from t
$$;
-- 自己與所有上層單位
create or replace function public.dept_anc(d uuid) returns uuid[]
language sql stable security definer set search_path = public as $$
  with recursive t(id, parent_id, lvl) as (
    select id, parent_id, 0 from public.depts where id = d
    union all
    select x.id, x.parent_id, t.lvl + 1 from public.depts x join t on x.id = t.parent_id where t.lvl < 10
  ) select coalesce(array_agg(id), '{}'::uuid[]) from t
$$;
revoke execute on function public.dept_desc(uuid), public.dept_anc(uuid) from public, anon;
grant execute on function public.dept_desc(uuid), public.dept_anc(uuid) to authenticated;

-- 不允許把部門移到自己底下（形成循環），最多 5 層
create or replace function public.depts_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.parent_id is not null then
    if new.parent_id = new.id or new.parent_id = any(public.dept_desc(new.id)) then
      raise exception '不能把部門移到它自己或它的下層部門底下';
    end if;
    if array_length(public.dept_anc(new.parent_id), 1) >= 5 then
      raise exception '部門最多 5 層';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.depts_guard() from public, anon, authenticated;
drop trigger if exists depts_guard on public.depts;
create trigger depts_guard before insert or update of parent_id on public.depts
  for each row execute function public.depts_guard();

-- 2. 權限判斷改為「含上層單位」
create or replace function public.user_has_perm(u uuid, d uuid, p text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(d is not null and exists (
    select 1 from public.dept_members dm join public.roles r on r.id = dm.role
    where dm.user_id = u and dm.dept_id = any(public.dept_anc(d)) and p = any(r.permissions)), false)
$$;
revoke execute on function public.user_has_perm(uuid, uuid, text) from public, anon, authenticated;

create or replace function public.has_perm(d uuid, p text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin'
    or (public.is_active() and public.user_has_perm(auth.uid(), d, p)), false)
$$;

create or replace function public.my_perm_depts(p text) returns uuid[]
language sql stable security definer set search_path = public as $$
  select case when not public.is_active() then '{}'::uuid[] else coalesce((
    select array_agg(distinct x) from public.dept_members dm join public.roles r on r.id = dm.role
    cross join lateral unnest(public.dept_desc(dm.dept_id)) as x
    where dm.user_id = auth.uid() and p = any(r.permissions)), '{}'::uuid[]) end
$$;

create or replace function public.my_depts() returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce((select array_agg(distinct x) from public.dept_members dm
    cross join lateral unnest(public.dept_desc(dm.dept_id)) as x where dm.user_id = auth.uid()), '{}'::uuid[])
$$;

create or replace function public.my_mgr_depts() returns uuid[]
language sql stable security definer set search_path = public as $$
  select public.my_perm_depts('edit_tasks')
$$;

-- 3. 新角色
insert into public.roles (id, name, position, permissions, builtin) values
  ('head', '部門負責人', 5, array[
     'view_projects','add_project','edit_project','delete_project',
     'view_tasks','add_task','edit_tasks','delete_tasks',
     'view_meetings','record_meetings','confirm_meetings','manage_series','use_ai_insight'], true),
  ('collab', '協作者', 40, '{}'::text[], true)
on conflict (id) do nothing;

-- 每個部門只能有一位部門負責人
create unique index if not exists dept_members_one_head on public.dept_members(dept_id) where role = 'head';

-- 4. 任務可見範圍：審核人也看得到請他審核的任務（協作者被指定為審核人時需要）
drop policy if exists tasks_read on public.tasks;
create policy tasks_read on public.tasks for select to authenticated using (
  (select public.is_admin())
  or dept_id = any ((select public.my_perm_depts('view_tasks'))::uuid[])
  or ((select public.is_active()) and (assignee = (select auth.uid()) or reviewer = (select auth.uid())))
);

-- 5. @提及通知：上層單位的成員也算看得到
create or replace function public.comments_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  t public.tasks;
  actor_name text := coalesce((select name from public.profiles where id = new.author), '有人');
  u uuid;
  snippet text := left(regexp_replace(new.body, '\s+', ' ', 'g'), 80);
begin
  if auth.uid() is null then return new; end if;
  select * into t from public.tasks where id = new.task_id;
  if not found then return new; end if;

  foreach u in array coalesce(new.mentions, '{}') loop
    if exists (select 1 from public.profiles p where p.id = u and not p.locked and p.role <> 'pending'
               and (p.role in ('admin','superadmin') or t.assignee = u or t.reviewer = u
                    or public.user_has_perm(u, t.dept_id, 'view_tasks'))) then
      perform public.notify(u, 'mention', t.id, actor_name || ' 在「' || t.title || '」提到你：' || snippet);
    end if;
  end loop;

  if t.assignee is not null and not (t.assignee = any(coalesce(new.mentions, '{}')))
     and new.body !~ '^(已(指派|交接)給|退回：)' then
    perform public.notify(t.assignee, 'comment', t.id, actor_name || ' 在「' || t.title || '」留言：' || snippet);
  end if;
  return new;
end $$;
revoke execute on function public.comments_notify() from public, anon, authenticated;
