-- =============================================================
-- 會議助手｜Migration 003：AI 會議記錄
-- 1. 會議系列（定期會議）：背景說明、專有名詞表、預設與會者
-- 2. 會議草稿 → 主管確認流程
-- 3. 任務記錄來源系列、是否待分配、在哪些會議再次被提出
-- 4. mention_task：把會議中再次提出的議題記到既有任務上
-- 可重複執行。
-- =============================================================

create table if not exists public.meeting_series (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 1 and 120),
  dept_id uuid references public.depts(id) on delete set null,
  cadence text not null default '',
  context text not null default '',
  glossary jsonb not null default '[]',
  attendees uuid[] not null default '{}',
  active boolean not null default true,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.meetings add column if not exists series_id uuid references public.meeting_series(id) on delete set null;
alter table public.meetings add column if not exists status text not null default 'confirmed';
alter table public.meetings drop constraint if exists meetings_status_check;
alter table public.meetings add constraint meetings_status_check check (status in ('draft','confirmed'));
alter table public.meetings add column if not exists items jsonb not null default '[]';
alter table public.meetings add column if not exists raw_transcript text not null default '';
create index if not exists meetings_series_idx on public.meetings(series_id);

alter table public.tasks add column if not exists series_id uuid references public.meeting_series(id) on delete set null;
alter table public.tasks add column if not exists needs_assign boolean not null default false;
alter table public.tasks add column if not exists mentions jsonb not null default '[]';
create index if not exists tasks_series_idx on public.tasks(series_id);

drop trigger if exists series_touch on public.meeting_series;
create trigger series_touch before update on public.meeting_series for each row execute function public.touch_updated_at();

-- ---------- 權限 ----------
alter table public.meeting_series enable row level security;
drop policy if exists series_read on public.meeting_series;
create policy series_read on public.meeting_series for select to authenticated
  using (public.my_role() = 'admin' or public.in_dept(dept_id));
drop policy if exists series_insert on public.meeting_series;
create policy series_insert on public.meeting_series for insert to authenticated with check (public.can_edit(dept_id));
drop policy if exists series_update on public.meeting_series;
create policy series_update on public.meeting_series for update to authenticated
  using (public.can_edit(dept_id)) with check (public.can_edit(dept_id));
drop policy if exists series_delete on public.meeting_series;
create policy series_delete on public.meeting_series for delete to authenticated using (public.can_edit(dept_id));

-- 成員可以新增會議草稿；確認（status = confirmed）只能由部門主管或管理者
drop policy if exists meetings_insert on public.meetings;
create policy meetings_insert on public.meetings for insert to authenticated with check (
  public.can_edit(dept_id) or (public.in_dept(dept_id) and status = 'draft')
);
-- 建立者可以繼續編輯自己的草稿，但不能自行改成已確認
drop policy if exists meetings_update_own_draft on public.meetings;
create policy meetings_update_own_draft on public.meetings for update to authenticated
  using (created_by = auth.uid() and status = 'draft' and public.in_dept(dept_id))
  with check (created_by = auth.uid() and status = 'draft' and public.in_dept(dept_id));

-- ---------- 延續議題：記錄在既有任務上 ----------
create or replace function public.mention_task(p_task uuid, p_meeting uuid, p_note text default '')
returns void
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  m public.meetings;
  t public.tasks;
begin
  select * into m from public.meetings where id = p_meeting;
  if not found then raise exception '找不到會議'; end if;
  if me is null or not coalesce(public.my_role() = 'admin' or public.can_edit(m.dept_id), false) then
    raise exception '只有部門主管或管理者可以確認會議結果';
  end if;
  select * into t from public.tasks where id = p_task for update;
  if not found then raise exception '找不到任務'; end if;
  if not coalesce(public.my_role() = 'admin' or public.can_edit(t.dept_id) or public.in_dept(t.dept_id)
                  or (t.series_id is not null and t.series_id = m.series_id), false) then
    raise exception '這個任務不在你的權限範圍內';
  end if;
  -- 同一場會議只記一次
  if exists (select 1 from jsonb_array_elements(t.mentions) e where e->>'meeting' = p_meeting::text) then
    return;
  end if;
  update public.tasks set mentions = t.mentions || jsonb_build_array(jsonb_build_object(
      'meeting', p_meeting, 'date', m.mdate, 'title', m.title, 'note', coalesce(p_note, ''), 'by', me, 'at', now()))
  where id = p_task;
  insert into public.comments (task_id, author, body)
  values (p_task, me, '在「' || m.title || '」（' || coalesce(m.mdate::text, '') || '）再次被提出'
          || case when coalesce(p_note, '') <> '' then '：' || p_note else '' end);
end $$;

grant select, insert, update, delete on public.meeting_series to authenticated;
revoke execute on function public.mention_task(uuid, uuid, text) from public, anon;
grant execute on function public.mention_task(uuid, uuid, text) to authenticated;

do $$ begin
  alter publication supabase_realtime add table public.meeting_series;
exception when duplicate_object then null; end $$;
