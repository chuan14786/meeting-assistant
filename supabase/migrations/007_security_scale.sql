-- =============================================================
-- 會議助手｜Migration 007：資安與擴容
-- 1. 稽核紀錄（audit_log）：權限、角色、成員、設定變更與資料刪除，自動記錄、不可竄改
-- 2. RLS 效能：讀取政策改用「每次查詢只算一次」的權限陣列，資料量變大時不會逐列重算
-- 3. 常用查詢索引
-- 4. AI 突發限流用的統計（每分鐘次數）
-- 可重複執行。
-- =============================================================

-- ---------- 1. 稽核紀錄 ----------
create table if not exists public.audit_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor uuid,
  action text not null,          -- insert / update / delete
  tbl text not null,
  row_id text,
  summary text not null default '',
  detail jsonb not null default '{}'::jsonb
);
create index if not exists audit_log_at_idx on public.audit_log(at desc);
alter table public.audit_log enable row level security;
drop policy if exists audit_admin_read on public.audit_log;
create policy audit_admin_read on public.audit_log for select to authenticated using (public.my_role() = 'admin');
revoke insert, update, delete on public.audit_log from authenticated, anon;
grant select on public.audit_log to authenticated;

create or replace function public.audit_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op in ('UPDATE','DELETE') then to_jsonb(old) else '{}'::jsonb end;
  n jsonb := case when tg_op in ('INSERT','UPDATE') then to_jsonb(new) else '{}'::jsonb end;
  ch jsonb := '{}'::jsonb;
  k text;
  rid text;
  s text := '';
begin
  -- 只記錄有變動的欄位；大型文字欄位不記內容
  if tg_op = 'UPDATE' then
    for k in select jsonb_object_keys(n) loop
      if k not in ('updated_at','transcript','raw_transcript') and (o->k) is distinct from (n->k) then
        ch := ch || jsonb_build_object(k, jsonb_build_object('from', o->k, 'to', n->k));
      end if;
    end loop;
    if ch = '{}'::jsonb then return new; end if;
  end if;
  rid := coalesce(n->>'id', o->>'id', n->>'user_id', o->>'user_id');
  s := case tg_table_name
    when 'profiles' then coalesce(n->>'name', o->>'name', '') || '（' || coalesce(n->>'email', o->>'email', '') || '）'
    when 'dept_members' then coalesce((select name from public.profiles where id = coalesce((n->>'user_id')::uuid, (o->>'user_id')::uuid)), '')
         || ' @ ' || coalesce((select name from public.depts where id = coalesce((n->>'dept_id')::uuid, (o->>'dept_id')::uuid)), '')
         || ' ・ ' || coalesce(n->>'role', o->>'role', '')
    when 'roles' then coalesce(n->>'name', o->>'name', '')
    when 'app_settings' then '系統設定'
    else coalesce(n->>'title', o->>'title', n->>'name', o->>'name', '')
  end;
  insert into public.audit_log (actor, action, tbl, row_id, summary, detail)
  values (auth.uid(), lower(tg_op), tg_table_name, rid, left(s, 200),
          case when tg_op = 'UPDATE' then ch
               when tg_op = 'DELETE' then o - 'transcript' - 'raw_transcript'
               else n - 'transcript' - 'raw_transcript' end);
  return coalesce(new, old);
end $$;
revoke execute on function public.audit_trg() from public, anon, authenticated;

-- 權限相關：所有變動；業務資料：刪除
drop trigger if exists audit_profiles on public.profiles;
create trigger audit_profiles after update or delete on public.profiles for each row execute function public.audit_trg();
drop trigger if exists audit_dept_members on public.dept_members;
create trigger audit_dept_members after insert or update or delete on public.dept_members for each row execute function public.audit_trg();
drop trigger if exists audit_roles on public.roles;
create trigger audit_roles after insert or update or delete on public.roles for each row execute function public.audit_trg();
drop trigger if exists audit_settings on public.app_settings;
create trigger audit_settings after update on public.app_settings for each row execute function public.audit_trg();
drop trigger if exists audit_depts on public.depts;
create trigger audit_depts after insert or delete on public.depts for each row execute function public.audit_trg();
drop trigger if exists audit_projects_del on public.projects;
create trigger audit_projects_del after delete on public.projects for each row execute function public.audit_trg();
drop trigger if exists audit_tasks_del on public.tasks;
create trigger audit_tasks_del after delete on public.tasks for each row execute function public.audit_trg();
drop trigger if exists audit_meetings_del on public.meetings;
create trigger audit_meetings_del after delete on public.meetings for each row execute function public.audit_trg();
drop trigger if exists audit_series_del on public.meeting_series;
create trigger audit_series_del after delete on public.meeting_series for each row execute function public.audit_trg();

-- ---------- 2. RLS 效能 ----------
-- 回傳「我在哪些部門有這項權限」；管理者回傳 null（代表全部）
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin', false)
$$;
create or replace function public.my_perm_depts(p text) returns uuid[]
language sql stable security definer set search_path = public as $$
  select case when not public.is_active() then '{}'::uuid[] else coalesce(array_agg(dm.dept_id), '{}'::uuid[]) end
  from public.dept_members dm join public.roles r on r.id = dm.role
  where dm.user_id = auth.uid() and p = any(r.permissions)
$$;
revoke execute on function public.is_admin(), public.my_perm_depts(text) from public, anon;
grant execute on function public.is_admin(), public.my_perm_depts(text) to authenticated;

-- (select …) 讓 Postgres 每次查詢只算一次，不會每一列都重算
drop policy if exists projects_read on public.projects;
create policy projects_read on public.projects for select to authenticated using (
  (select public.is_admin())
  or dept_id = any ((select public.my_perm_depts('view_projects'))::uuid[])
  or ((select public.is_active()) and exists (select 1 from public.tasks t where t.project_id = projects.id and t.assignee = (select auth.uid())))
);
drop policy if exists tasks_read on public.tasks;
create policy tasks_read on public.tasks for select to authenticated using (
  (select public.is_admin())
  or dept_id = any ((select public.my_perm_depts('view_tasks'))::uuid[])
  or ((select public.is_active()) and assignee = (select auth.uid()))
);
drop policy if exists meetings_read on public.meetings;
create policy meetings_read on public.meetings for select to authenticated using (
  (select public.is_admin()) or dept_id = any ((select public.my_perm_depts('view_meetings'))::uuid[])
);
drop policy if exists series_read on public.meeting_series;
create policy series_read on public.meeting_series for select to authenticated using (
  (select public.is_admin()) or dept_id = any ((select public.my_perm_depts('view_meetings'))::uuid[])
);
drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select to authenticated
  using (id = (select auth.uid()) or (select public.is_active()));

-- ---------- 3. 索引 ----------
create index if not exists tasks_meeting_idx on public.tasks(meeting_id);
create index if not exists tasks_open_due_idx on public.tasks(dept_id, due_on) where not done;
create index if not exists meetings_dept_date_idx on public.meetings(dept_id, mdate desc);
create index if not exists projects_dept_idx on public.projects(dept_id);
create index if not exists series_dept_idx on public.meeting_series(dept_id);
create index if not exists comments_created_idx on public.comments(created_at);

-- ---------- 4. AI 突發限流 ----------
drop function if exists public.ai_usage_totals(uuid);
create or replace function public.ai_usage_totals(p_user uuid)
returns table (my_today_calls int, my_month_tokens bigint, org_month_tokens bigint, my_minute_calls int)
language sql stable security definer set search_path = public as $$
  with b as (
    select (date_trunc('day', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei') as d0,
           (date_trunc('month', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei') as m0
  )
  select
    (select count(*) from public.ai_usage u, b where u.user_id = p_user and u.created_at >= b.d0)::int,
    (select coalesce(sum(input_tokens + output_tokens), 0) from public.ai_usage u, b where u.user_id = p_user and u.created_at >= b.m0)::bigint,
    (select coalesce(sum(input_tokens + output_tokens), 0) from public.ai_usage u, b where u.created_at >= b.m0)::bigint,
    (select count(*) from public.ai_usage u where u.user_id = p_user and u.created_at >= now() - interval '1 minute')::int
$$;
revoke execute on function public.ai_usage_totals(uuid) from public, anon, authenticated;
grant execute on function public.ai_usage_totals(uuid) to service_role;
