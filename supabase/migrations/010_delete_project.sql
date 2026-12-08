-- =========================================================
-- 010：刪除專案時可一併刪除底下的任務
-- 原本 tasks.project_id 是 on delete set null，刪專案後任務會變成「個人任務」留下。
-- 改用 delete_project()：在同一個交易裡刪除任務（附件資料列隨 task_files 的 cascade 一起刪除）
-- 與專案，權限以專案所屬部門的 delete_project 為準。稽核紀錄照常寫入。
-- 附件實體檔由前端在呼叫前先從 Storage 移除。
-- =========================================================
create or replace function public.delete_project(p_id uuid, p_with_tasks boolean default true)
returns int
language plpgsql security definer set search_path = public as $$
declare
  d uuid;
  n int := 0;
begin
  select dept_id into d from public.projects where id = p_id;
  if not found then
    raise exception '找不到專案或沒有權限';
  end if;
  if not public.has_perm(d, 'delete_project') then
    raise exception '沒有刪除這個專案的權限';
  end if;

  if p_with_tasks then
    delete from public.tasks where project_id = p_id;
    get diagnostics n = row_count;
  else
    update public.tasks set project_id = null, section = '' where project_id = p_id;
  end if;

  delete from public.projects where id = p_id;
  return n;
end $$;

revoke execute on function public.delete_project(uuid, boolean) from public, anon;
grant execute on function public.delete_project(uuid, boolean) to authenticated;
