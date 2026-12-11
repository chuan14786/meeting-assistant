-- =========================================================
-- 015：刪除會議記錄時，一併刪除這場會議建立的待辦
-- 原本 tasks.meeting_id 是 on delete set null，刪除會議後任務會留下來、變成沒有來源。
-- delete_meeting()：同一個交易裡刪除「由這場會議建立」的任務（附件資料列隨 cascade 刪除）
-- 與會議本身。延續議題（之前就存在、這次再次提出的任務）不屬於這場會議，不會被刪除。
-- 權限：會議所屬部門的 confirm_meetings（與刪除會議相同）。稽核紀錄照常寫入。
-- =========================================================
create or replace function public.delete_meeting(p_id uuid, p_with_tasks boolean default true)
returns int
language plpgsql security definer set search_path = public as $$
declare
  d uuid;
  n int := 0;
begin
  select dept_id into d from public.meetings where id = p_id;
  if not found then
    raise exception '找不到會議或沒有權限';
  end if;
  if not public.has_perm(d, 'confirm_meetings') then
    raise exception '沒有刪除這場會議的權限';
  end if;

  if p_with_tasks then
    delete from public.tasks where meeting_id = p_id;
    get diagnostics n = row_count;
  end if;

  delete from public.meetings where id = p_id;
  return n;
end $$;

revoke execute on function public.delete_meeting(uuid, boolean) from public, anon;
grant execute on function public.delete_meeting(uuid, boolean) to authenticated;
