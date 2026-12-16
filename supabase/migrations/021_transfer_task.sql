-- =========================================================
-- 021：任務移交到其他部門
-- 會議產出的任務如果屬於別的部門，可以「移交部門」：
--   ・任務改到新部門，預設交給新部門的部門負責人（沒有就找部門主管，都沒有就標「待分配」）
--   ・origin_dept 記住原本的部門，原部門有「查看任務」權限的人仍看得到後續進度（唯讀）
--   ・在指派紀錄與進度回報各留一筆「已移交給…」
-- 可以移交的人：管理者、原部門有「管理任務」權限的人、任務目前的負責人。
-- 指定的負責人必須是新部門體系內的人（由 017 的檢查把關）。
-- =========================================================
alter table public.tasks add column if not exists origin_dept uuid references public.depts(id) on delete set null;
create index if not exists tasks_origin_dept_idx on public.tasks(origin_dept) where origin_dept is not null;

-- 原部門仍看得到移交出去的任務
drop policy if exists tasks_read on public.tasks;
create policy tasks_read on public.tasks for select to authenticated using (
  (select public.is_admin())
  or dept_id = any ((select public.my_perm_depts('view_tasks'))::uuid[])
  or origin_dept = any ((select public.my_perm_depts('view_tasks'))::uuid[])
  or ((select public.is_active()) and (assignee = (select auth.uid()) or reviewer = (select auth.uid())))
);

create or replace function public.transfer_task(p_task uuid, p_dept uuid, p_assignee uuid default null, p_note text default '')
returns uuid language plpgsql security definer set search_path = public as $$
declare
  t public.tasks;
  a uuid := p_assignee;
  from_name text;
  to_name text;
  note text := left(coalesce(trim(p_note), ''), 500);
begin
  if auth.uid() is null or not public.is_active() then raise exception '請先登入'; end if;
  select * into t from public.tasks where id = p_task for update;
  if not found then raise exception '找不到這個任務'; end if;
  if not (public.is_admin() or public.has_perm(t.dept_id, 'edit_tasks') or t.assignee = auth.uid()) then
    raise exception '只有管理者、部門內可管理任務的人或任務負責人可以移交';
  end if;
  select name into to_name from public.depts where id = p_dept;
  if to_name is null then raise exception '找不到要移交的部門'; end if;
  if p_dept is not distinct from t.dept_id then raise exception '任務已經在「%」', to_name; end if;
  if a is null then
    select dm.user_id into a from public.dept_members dm join public.profiles p on p.id = dm.user_id
     where dm.dept_id = p_dept and dm.role in ('head', 'manager') and not p.locked and p.role <> 'pending'
     order by (dm.role = 'head') desc limit 1;
  end if;
  from_name := coalesce((select name from public.depts where id = t.dept_id), '未分部門');

  update public.tasks set
    origin_dept = coalesce(origin_dept, t.dept_id),
    dept_id = p_dept,
    assignee = a,
    needs_assign = (a is null),
    handoffs = coalesce(handoffs, '[]'::jsonb) || jsonb_build_object(
      'from', t.assignee, 'to', a, 'by', auth.uid(), 'at', now(), 'note', note,
      'fromDept', t.dept_id, 'toDept', p_dept)
  where id = p_task;

  insert into public.comments(task_id, author, body)
  values (p_task, auth.uid(), '已移交給「' || to_name || '」' ||
    coalesce('，由 ' || (select name from public.profiles where id = a) || ' 負責', '，待分配負責人') ||
    '（原屬「' || from_name || '」）' || case when note <> '' then '：' || note else '' end);
  return a;
end $$;
revoke execute on function public.transfer_task(uuid, uuid, uuid, text) from public, anon;
grant execute on function public.transfer_task(uuid, uuid, uuid, text) to authenticated;

-- 移交紀錄不重複發「回報」通知（新負責人已收到指派通知）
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
     and new.body !~ '^(已(指派|交接|移交)給|退回：)' then
    perform public.notify(t.assignee, 'comment', t.id, actor_name || ' 回報了「' || t.title || '」的進度：' || snippet);
  end if;
  return new;
end $$;
revoke execute on function public.comments_notify() from public, anon, authenticated;
