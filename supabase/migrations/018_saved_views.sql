-- =========================================================
-- 018：自訂任務檢視（我的檢視）
-- 每個人可以把常用的篩選條件存成有名字的檢視，例如「上週檢討」。
-- 檢視只存「條件」，任務內容仍依原本的權限顯示（看不到的任務不會因為檢視而出現）。
-- 只有自己看得到、改得到自己的檢視。
-- =========================================================
create table if not exists public.saved_views (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 40),
  filters jsonb not null default '{}'::jsonb check (pg_column_size(filters) < 8000),
  sort int not null default 100,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists saved_views_user_idx on public.saved_views(user_id, sort);

alter table public.saved_views enable row level security;
drop policy if exists views_select on public.saved_views;
drop policy if exists views_insert on public.saved_views;
drop policy if exists views_update on public.saved_views;
drop policy if exists views_delete on public.saved_views;
create policy views_select on public.saved_views for select to authenticated using (user_id = (select auth.uid()));
create policy views_insert on public.saved_views for insert to authenticated with check (user_id = (select auth.uid()) and (select public.is_active()));
create policy views_update on public.saved_views for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy views_delete on public.saved_views for delete to authenticated using (user_id = (select auth.uid()));

revoke all on public.saved_views from anon;
revoke truncate, trigger, references on public.saved_views from authenticated;
grant select, insert, update, delete on public.saved_views to authenticated;

drop trigger if exists saved_views_touch on public.saved_views;
create trigger saved_views_touch before update on public.saved_views
  for each row execute function public.touch_updated_at();
