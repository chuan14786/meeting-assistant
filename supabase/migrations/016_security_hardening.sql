-- =========================================================
-- 016：資安健檢後的收斂（Supabase Security Advisor 建議）
-- 1. 移除未登入（anon）與一般登入者對資料表不需要的權限：TRUNCATE、TRIGGER、REFERENCES
--    （RLS 不會攔 TRUNCATE，這些權限網頁完全用不到）
-- 2. 未登入者不能呼叫權限判斷用的函式（只保留登入前要用的 login_email）
-- 3. 觸發器函式固定 search_path，避免被同名物件劫持
-- =========================================================

-- 1. 資料表權限
do $$
declare t record;
begin
  for t in select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname = 'public' and c.relkind = 'r' loop
    execute format('revoke truncate, trigger, references on public.%I from anon, authenticated', t.relname);
  end loop;
end $$;

-- 未登入者在 public schema 之後新建的資料表也不自動取得權限
alter default privileges in schema public revoke all on tables from anon;

-- 2. 函式：未登入者不可呼叫（登入後的使用者照常可用，RLS 需要這些函式）
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public'
             and p.proname in ('can_edit','in_dept','is_active','my_depts','my_mgr_depts','my_role','my_perm_depts',
                               'has_perm','has_any_perm','is_admin','is_super','dept_desc','dept_anc','task_file_count') loop
    execute format('revoke execute on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;

-- 只給觸發器用的函式：任何人都不能直接呼叫
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public'
             and p.proname in ('handle_new_user','touch_updated_at','task_status_sync','tasks_needs_assign_sync',
                               'audit_trg','profiles_guard','depts_guard','tasks_notify','comments_notify','notify','user_has_perm') loop
    execute format('revoke execute on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;

-- 新建函式預設不開放給未登入者
alter default privileges in schema public revoke execute on functions from public, anon;

-- 3. 觸發器函式固定 search_path
alter function public.touch_updated_at() set search_path = public;
alter function public.task_status_sync() set search_path = public;
alter function public.tasks_needs_assign_sync() set search_path = public;
