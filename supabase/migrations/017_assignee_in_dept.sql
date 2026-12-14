-- =========================================================
-- 017：任務只能指派給該部門體系內的人
-- 可指派對象＝任務所屬部門、它的下層部門、它的上層單位的成員（含協作者）。
-- 要請其他部門的人幫忙，先把對方加為該部門的「協作者」。
-- 只在「新增任務」或「負責人／部門有變動」時檢查，既有資料不受影響。
-- 沒有部門的任務、資料庫維護（沒有登入身分）不檢查。
-- =========================================================
create or replace function public.tasks_assignee_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or new.assignee is null or new.dept_id is null then
    return new;
  end if;
  if tg_op = 'UPDATE' and new.assignee is not distinct from old.assignee and new.dept_id is not distinct from old.dept_id then
    return new;
  end if;
  if not exists (
    select 1 from public.dept_members dm
    where dm.user_id = new.assignee
      and dm.dept_id = any(public.dept_desc(new.dept_id) || public.dept_anc(new.dept_id))
  ) then
    raise exception '負責人不在「%」這個部門，只能指派給部門內的人（需要其他部門協助時，請先把對方加為協作者）',
      coalesce((select name from public.depts where id = new.dept_id), '此');
  end if;
  return new;
end $$;
revoke execute on function public.tasks_assignee_check() from public, anon, authenticated;

drop trigger if exists tasks_assignee_check on public.tasks;
create trigger tasks_assignee_check before insert or update of assignee, dept_id on public.tasks
  for each row execute function public.tasks_assignee_check();
