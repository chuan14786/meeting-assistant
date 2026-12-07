-- =============================================================
-- 會議助手｜Migration 009：任務狀態
-- 把「狀態」（未開始／進行中／待審核／已完成）從「區段」中獨立出來，成為任務本身的欄位。
-- 區段改回用來分「階段或分類」（例如：規劃／執行／收尾、各分店、各模組）。
-- 狀態與完成勾選、進度自動同步：
--   勾選完成 ⇄ 已完成；進度大於 0 時「未開始」自動變「進行中」。
-- 可重複執行。
-- =============================================================
alter table public.tasks add column if not exists status text not null default 'todo';
alter table public.tasks drop constraint if exists tasks_status_check;
alter table public.tasks add constraint tasks_status_check check (status in ('todo','doing','review','done'));

-- 舊資料：依完成、進度與區段名稱推算狀態
update public.tasks t set status = case
  when t.done then 'done'
  when exists (select 1 from public.projects p, jsonb_array_elements(p.sections) s
               where p.id = t.project_id and s->>'id' = t.section and s->>'name' ~ '審核|審查|待確認|Review') then 'review'
  when coalesce(t.progress, 0) > 0
    or exists (select 1 from public.projects p, jsonb_array_elements(p.sections) s
               where p.id = t.project_id and s->>'id' = t.section and s->>'name' ~ '進行|處理中|執行中|Doing|In Progress') then 'doing'
  else 'todo' end
where t.status = 'todo';

create or replace function public.task_status_sync() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    if new.done then new.status := 'done';
    elsif new.status = 'done' then new.done := true; new.done_at := coalesce(new.done_at, current_date);
    elsif new.status = 'todo' and coalesce(new.progress, 0) > 0 then new.status := 'doing';
    end if;
    return new;
  end if;
  if new.status is distinct from old.status then
    -- 直接改狀態
    if new.status = 'done' then new.done := true; new.done_at := coalesce(new.done_at, current_date); new.progress := 100;
    elsif old.status = 'done' then new.done := false; new.done_at := null; if new.progress = 100 then new.progress := 90; end if;
    end if;
  elsif new.done is distinct from old.done then
    -- 勾選／取消完成
    new.status := case when new.done then 'done' when coalesce(new.progress, 0) > 0 then 'doing' else 'todo' end;
  elsif new.status = 'todo' and coalesce(new.progress, 0) > 0 then
    new.status := 'doing';
  end if;
  return new;
end $$;
drop trigger if exists task_status_sync on public.tasks;
create trigger task_status_sync before insert or update on public.tasks for each row execute function public.task_status_sync();

create index if not exists tasks_project_status_idx on public.tasks(project_id, status);
