-- =========================================================
-- 024：子任務改為獨立任務
-- 子任務和一般任務一樣（負責人、日期、狀態、進度回報、附件都有），
-- 用 parent_id 指向母任務。只有一層：子任務底下不能再有子任務。
-- 刪除母任務時，子任務一起刪除。
-- 原本存在 tasks.subtasks（勾選清單）的項目轉成子任務：
--   繼承母任務的專案、區段、部門、負責人；已勾選的轉為「已完成」。
-- =========================================================
alter table public.tasks add column if not exists parent_id uuid references public.tasks(id) on delete cascade;
create index if not exists tasks_parent_idx on public.tasks(parent_id) where parent_id is not null;

create or replace function public.tasks_parent_check() returns trigger
language plpgsql security definer set search_path = public as $$
declare p public.tasks;
begin
  if new.parent_id is null then return new; end if;
  if new.parent_id = new.id then raise exception '任務不能是自己的子任務'; end if;
  select * into p from public.tasks where id = new.parent_id;
  if not found then raise exception '找不到母任務'; end if;
  if p.parent_id is not null then raise exception '子任務底下不能再建立子任務'; end if;
  if exists (select 1 from public.tasks where parent_id = new.id) then
    raise exception '這個任務已經有子任務，不能再變成別人的子任務';
  end if;
  return new;
end $$;
revoke execute on function public.tasks_parent_check() from public, anon, authenticated;
drop trigger if exists tasks_parent_check on public.tasks;
create trigger tasks_parent_check before insert or update of parent_id on public.tasks
  for each row execute function public.tasks_parent_check();

-- 舊的勾選清單 → 子任務
insert into public.tasks (title, parent_id, project_id, dept_id, section, assignee, done, done_at, status, progress,
                          created_by, created_at, updated_at)
select left(btrim(s.item->>'t'), 500), t.id, t.project_id, t.dept_id, t.section, t.assignee,
       coalesce((s.item->>'done')::boolean, false),
       case when coalesce((s.item->>'done')::boolean, false) then current_date end,
       case when coalesce((s.item->>'done')::boolean, false) then 'done' else 'todo' end,
       case when coalesce((s.item->>'done')::boolean, false) then 100 else 0 end,
       t.created_by, t.created_at + s.n * interval '1 millisecond', now()
from public.tasks t
cross join lateral jsonb_array_elements(case when jsonb_typeof(t.subtasks) = 'array' then t.subtasks else '[]'::jsonb end)
  with ordinality as s(item, n)
where t.parent_id is null and btrim(coalesce(s.item->>'t', '')) <> '';
update public.tasks set subtasks = '[]'::jsonb where subtasks <> '[]'::jsonb;
