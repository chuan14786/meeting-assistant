-- =============================================================
-- 會議助手｜Migration 008：任務附件（圖片與檔案）
-- 檔案存在 Supabase Storage 的私有 bucket「attachments」，路徑：<任務 id>/<隨機 id>-<檔名>
-- 網站上傳前會先壓縮（圖片縮圖轉 WebP、文字類檔案 gzip），bucket 限制單檔 10 MB 與允許的檔案類型。
-- 看得到任務的人才看得到附件；上傳者、任務管理者、管理者可刪除。
-- 可重複執行。
-- =============================================================

-- ---------- 附件資料 ----------
create table if not exists public.task_files (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null references public.tasks(id) on delete cascade,
  name text not null check (length(name) between 1 and 200),
  path text not null unique,
  mime text not null default 'application/octet-stream',
  size bigint not null check (size >= 0),            -- 實際儲存大小（壓縮後）
  orig_size bigint not null default 0,               -- 原始大小
  gz boolean not null default false,                 -- 以 gzip 儲存，下載時解壓
  width int, height int,
  uploaded_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists task_files_task_idx on public.task_files(task_id);

alter table public.task_files enable row level security;
-- 每個任務最多 30 個附件（用函式計數，避免政策自我參照）
create or replace function public.task_file_count(p_task uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.task_files where task_id = p_task
$$;
revoke execute on function public.task_file_count(uuid) from public, anon;
grant execute on function public.task_file_count(uuid) to authenticated;
-- 看得到任務就看得到附件（子查詢會套用 tasks 的權限規則）
drop policy if exists task_files_read on public.task_files;
create policy task_files_read on public.task_files for select to authenticated using (
  (select public.is_active()) and exists (select 1 from public.tasks t where t.id = task_files.task_id)
);
drop policy if exists task_files_insert on public.task_files;
create policy task_files_insert on public.task_files for insert to authenticated with check (
  (select public.is_active()) and uploaded_by = (select auth.uid())
  and exists (select 1 from public.tasks t where t.id = task_files.task_id)
  and path like task_id::text || '/%'
  and public.task_file_count(task_id) < 30
);
drop policy if exists task_files_delete on public.task_files;
create policy task_files_delete on public.task_files for delete to authenticated using (
  uploaded_by = (select auth.uid())
  or exists (select 1 from public.tasks t where t.id = task_files.task_id and public.has_perm(t.dept_id, 'edit_tasks'))
);
grant select, insert, delete on public.task_files to authenticated;

-- 刪除附件記入稽核紀錄
drop trigger if exists audit_task_files_del on public.task_files;
create trigger audit_task_files_del after delete on public.task_files for each row execute function public.audit_trg();

do $$ begin
  alter publication supabase_realtime add table public.task_files;
exception when duplicate_object then null; end $$;

-- ---------- Storage bucket（私有、單檔 10 MB、限定檔案類型） ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('attachments', 'attachments', false, 10485760, array[
  'image/jpeg','image/png','image/webp','image/gif',
  'application/pdf','text/plain','text/csv','application/json',
  'application/gzip','application/zip','application/x-zip-compressed',
  'application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'application/octet-stream'
])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- 讀取：有對應的附件紀錄且看得到該任務
drop policy if exists attachments_read on storage.objects;
create policy attachments_read on storage.objects for select to authenticated using (
  bucket_id = 'attachments' and exists (select 1 from public.task_files f where f.path = storage.objects.name)
);
-- 上傳：路徑第一層必須是自己看得到的任務
drop policy if exists attachments_insert on storage.objects;
create policy attachments_insert on storage.objects for insert to authenticated with check (
  bucket_id = 'attachments' and (select public.is_active())
  and exists (select 1 from public.tasks t where t.id::text = (storage.foldername(name))[1])
);
-- 刪除：上傳者本人，或可管理該任務的人
drop policy if exists attachments_delete on storage.objects;
create policy attachments_delete on storage.objects for delete to authenticated using (
  bucket_id = 'attachments' and (
    owner_id = (select auth.uid())::text
    or exists (select 1 from public.tasks t where t.id::text = (storage.foldername(name))[1] and public.has_perm(t.dept_id, 'edit_tasks'))
  )
);

-- ---------- 管理者查看附件用量 ----------
create or replace function public.storage_usage() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.my_role(), '') <> 'admin' then raise exception '僅管理者可使用'; end if;
  return (select jsonb_build_object('files', count(*), 'stored', coalesce(sum(size), 0), 'original', coalesce(sum(orig_size), 0))
          from public.task_files);
end $$;
revoke execute on function public.storage_usage() from public, anon;
grant execute on function public.storage_usage() to authenticated;
