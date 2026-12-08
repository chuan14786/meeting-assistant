-- =========================================================
-- 011：系統管理員（superadmin），權限在管理者之上
-- 系統管理員：擁有管理者的一切權限，另外「只有系統管理員」可以：
--   - 修改系統設定（登入網域、管理者 Email、模組開關、AI 模型）→ app_settings
--   - 修改角色與權限表 → roles
--   - 任命或撤銷管理者／系統管理員
--   - 編輯、停用、刪除系統管理員與管理者帳號
-- 管理者：照常管理成員（核准、部門、角色）、部門、專案與任務，但上述項目只能檢視。
-- 系統至少要保留一位有效的系統管理員。
-- =========================================================

-- 1. 角色值
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('superadmin','admin','member','pending'));

-- 2. my_role()：系統管理員在既有規則中一律視為管理者，所有管理者權限自動適用
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select case when locked then 'locked' when role = 'superadmin' then 'admin' else role end
  from public.profiles where id = auth.uid()
$$;

create or replace function public.is_super() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'superadmin' and not locked from public.profiles where id = auth.uid()), false)
$$;
revoke execute on function public.is_super() from public, anon;
grant execute on function public.is_super() to authenticated;

-- 3. 系統設定與角色權限表：只有系統管理員可改（管理者仍可讀）
drop policy if exists settings_update on public.app_settings;
create policy settings_update on public.app_settings for update to authenticated
  using ((select public.is_super())) with check ((select public.is_super()));

drop policy if exists roles_write on public.roles;
drop policy if exists roles_insert on public.roles;
drop policy if exists roles_update on public.roles;
drop policy if exists roles_delete on public.roles;
create policy roles_insert on public.roles for insert to authenticated with check ((select public.is_super()));
create policy roles_update on public.roles for update to authenticated using ((select public.is_super())) with check ((select public.is_super()));
create policy roles_delete on public.roles for delete to authenticated using ((select public.is_super()));

-- 4. 帳號保護：管理者不能動系統管理員／管理者帳號，也不能任命管理者
create or replace function public.profiles_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  sup boolean := public.is_super();
  left_sup int;
begin
  -- 伺服器端（服務金鑰、資料庫維護）不受限
  if auth.uid() is null then
    return case when tg_op = 'DELETE' then old else new end;
  end if;

  if tg_op = 'DELETE' then
    if not sup and old.role in ('superadmin','admin') then
      raise exception '只有系統管理員可以移除管理者帳號';
    end if;
    if old.role = 'superadmin' and not old.locked then
      select count(*) into left_sup from public.profiles where role = 'superadmin' and not locked and id <> old.id;
      if left_sup = 0 then raise exception '系統至少要保留一位系統管理員'; end if;
    end if;
    return old;
  end if;

  -- UPDATE
  if not sup then
    if old.role = 'superadmin' and old.id <> auth.uid() then
      raise exception '只有系統管理員可以修改系統管理員的帳號';
    end if;
    if new.role is distinct from old.role and (old.role in ('superadmin','admin') or new.role in ('superadmin','admin')) then
      raise exception '只有系統管理員可以任命或撤銷管理者';
    end if;
    if new.locked is distinct from old.locked and old.role in ('superadmin','admin') then
      raise exception '只有系統管理員可以停用管理者帳號';
    end if;
  end if;
  if old.role = 'superadmin' and not old.locked and (new.role <> 'superadmin' or new.locked) then
    select count(*) into left_sup from public.profiles where role = 'superadmin' and not locked and id <> old.id;
    if left_sup = 0 then raise exception '系統至少要保留一位系統管理員'; end if;
  end if;
  return new;
end $$;
revoke execute on function public.profiles_guard() from public, anon, authenticated;

drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before update or delete on public.profiles
  for each row execute function public.profiles_guard();

-- 5. 直接比對 profiles.role 的函式，加入 superadmin
create or replace function public.login_email(p_login text) returns text
language sql stable security definer set search_path = public as $$
  select email from public.profiles
  where username = lower(btrim(p_login)) and not locked and role in ('superadmin','admin','member')
  limit 1
$$;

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
  if me is null or not coalesce(public.can_edit(t.dept_id) or (public.is_active() and t.assignee = me), false) then
    raise exception '只有目前負責人或部門主管可以指派這個任務';
  end if;
  if p_to is not null then
    select name into to_name from public.profiles where id = p_to and role in ('superadmin','admin','member') and not locked;
    if to_name is null then raise exception '指派對象不是有效成員'; end if;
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
  values (p_task, me, '已指派給 ' || coalesce(to_name, '（未指派）')
          || case when coalesce(p_note, '') <> '' then '：' || p_note else '' end);
end $$;

-- 6. 第一位系統管理員：設定中「管理者 Email」名單裡、目前是管理者的帳號
update public.profiles p set role = 'superadmin'
from public.app_settings s
where s.id = 1 and p.role = 'admin'
  and lower(p.email) = any (select lower(x) from unnest(coalesce(s.admin_emails, '{}'::text[])) as x);
