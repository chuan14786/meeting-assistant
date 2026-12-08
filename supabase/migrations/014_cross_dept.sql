-- =========================================================
-- 014：跨部門會議與需求驗收（例如工總會議：工總單位主辦，各事業部與後勤部門出席）
--
-- 1. 部門分類：事業單位（bu）／後勤單位（support）
-- 2. 會議與會議系列可設定「出席部門」：有設定就是跨部門會議，主辦單位＝會議的部門
-- 3. 任務新增：
--      req_dept_id   需求單位（提出需求、要驗收的部門）
--      requester     需求人／驗收人（預設為需求單位主管）
--      host_dept_id  主辦單位（例如工總單位，負責追蹤）
--      review_at     送審（送驗收）的時間，用來計算自動驗收
--    執行單位沿用原本的 dept_id。需求單位與執行單位不同時，就是「跨部門需求」。
-- 4. 跨部門需求完成時，一律先進入「待審核」由需求單位驗收；
--    執行單位自己標完成，資料庫會自動改成送驗收（前端也無法繞過）。
-- 5. 需求單位超過設定天數（預設 3 天）沒有回應，自動驗收結案。
-- 6. 審核／驗收改用 review_task 函式（也修正：部門外的審核人原本看不到、改不了任務）。
-- 7. 權限：執行單位、需求單位、主辦單位都看得到這個任務；出席部門看得到跨部門會議記錄。
-- 可重複執行。
-- =========================================================

-- ---------- 1. 欄位 ----------
alter table public.depts add column if not exists kind text not null default 'support';
alter table public.depts drop constraint if exists depts_kind_check;
alter table public.depts add constraint depts_kind_check check (kind in ('bu','support'));

alter table public.meetings add column if not exists attend_depts uuid[] not null default '{}';
alter table public.meeting_series add column if not exists attend_depts uuid[] not null default '{}';

alter table public.tasks add column if not exists req_dept_id uuid references public.depts(id) on delete set null;
alter table public.tasks add column if not exists requester uuid references public.profiles(id) on delete set null;
alter table public.tasks add column if not exists host_dept_id uuid references public.depts(id) on delete set null;
alter table public.tasks add column if not exists review_at timestamptz;
create index if not exists tasks_req_dept_idx on public.tasks(req_dept_id) where req_dept_id is not null;
create index if not exists tasks_host_dept_idx on public.tasks(host_dept_id) where host_dept_id is not null;
create index if not exists tasks_requester_idx on public.tasks(requester) where requester is not null;
create index if not exists tasks_review_idx on public.tasks(review_at) where status = 'review';

alter table public.app_settings add column if not exists accept_days int not null default 3;
alter table public.app_settings drop constraint if exists app_settings_accept_days_check;
alter table public.app_settings add constraint app_settings_accept_days_check check (accept_days between 0 and 30);

-- 既有送審中的任務：補上送審時間（從現在起算）
update public.tasks set review_at = now() where status = 'review' and review_at is null;

-- ---------- 2. 輔助函式 ----------
-- 某部門可負責驗收的主管（優先「部門主管」角色，其次有管理任務權限的人）
create or replace function public.dept_manager(p_dept uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select dm.user_id from public.dept_members dm
  join public.roles r on r.id = dm.role
  join public.profiles p on p.id = dm.user_id
  where dm.dept_id = p_dept and 'edit_tasks' = any(r.permissions)
    and not p.locked and p.role in ('superadmin','admin','member')
  order by (dm.role = 'manager') desc, dm.created_at
  limit 1
$$;

-- 目前登入者能不能驗收這個跨部門需求：需求人、需求單位主管、管理者
create or replace function public.can_accept(p_req_dept uuid, p_requester uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(auth.uid() is not null and (
    public.is_admin()
    or (public.is_active() and auth.uid() = p_requester)
    or (p_req_dept is not null and public.has_perm(p_req_dept, 'edit_tasks'))
  ), false)
$$;

revoke execute on function public.dept_manager(uuid), public.can_accept(uuid, uuid) from public, anon;
grant execute on function public.dept_manager(uuid), public.can_accept(uuid, uuid) to authenticated;

-- ---------- 3. 跨部門需求的驗收規則（觸發器） ----------
-- 觸發器依名稱排序執行：task_status_sync（完成勾選與狀態同步）先跑，這個再跑
create or replace function public.tasks_xaccept() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  xd boolean;
  was_x boolean;
begin
  xd := new.req_dept_id is not null and new.req_dept_id is distinct from new.dept_id;

  if tg_op = 'UPDATE' and auth.uid() is not null then
    was_x := old.req_dept_id is not null and old.req_dept_id is distinct from old.dept_id;
    -- 執行單位不能自行拿掉需求單位或更換驗收人來跳過驗收
    if was_x and (new.req_dept_id is distinct from old.req_dept_id
                  or new.requester is distinct from old.requester
                  or new.host_dept_id is distinct from old.host_dept_id)
       and not (public.is_admin()
                or public.has_perm(old.req_dept_id, 'edit_tasks')
                or (old.host_dept_id is not null and public.has_perm(old.host_dept_id, 'edit_tasks'))) then
      raise exception '只有需求單位或主辦單位的主管可以修改需求單位與驗收人';
    end if;
  end if;

  if xd and new.requester is null then
    new.requester := public.dept_manager(new.req_dept_id);
  end if;

  if xd and new.requester is not null then
    -- 執行單位標完成 → 改成送需求單位驗收
    if new.status = 'done' and (tg_op = 'INSERT' or old.status is distinct from 'done')
       and auth.uid() is not null and not public.can_accept(new.req_dept_id, new.requester) then
      new.status := 'review';
      new.done := false;
      new.done_at := null;
      new.progress := 100;
    end if;
    -- 跨部門需求的審核人一律是需求人
    if new.status = 'review' then
      new.reviewer := new.requester;
    end if;
  end if;

  if new.status = 'review' then
    if tg_op = 'INSERT' or old.status is distinct from 'review' or new.review_at is null then
      new.review_at := now();
    end if;
  else
    new.review_at := null;
  end if;
  return new;
end $$;
revoke execute on function public.tasks_xaccept() from public, anon, authenticated;

drop trigger if exists tasks_xaccept on public.tasks;
create trigger tasks_xaccept before insert or update on public.tasks
  for each row execute function public.tasks_xaccept();

-- ---------- 4. 審核／驗收 ----------
-- p_ok = true：通過（任務完成）；false：退回（回到進行中，原因寫進留言）
create or replace function public.review_task(p_task uuid, p_ok boolean, p_reason text default '')
returns void
language plpgsql security definer set search_path = public as $$
declare
  t public.tasks;
  me uuid := auth.uid();
  xd boolean;
  r text := btrim(coalesce(p_reason, ''));
begin
  select * into t from public.tasks where id = p_task for update;
  if not found then raise exception '找不到任務'; end if;
  if me is null or not public.is_active() then raise exception '請先登入'; end if;
  if t.status <> 'review' then raise exception '這個任務目前不是待審核狀態'; end if;
  xd := t.req_dept_id is not null and t.req_dept_id is distinct from t.dept_id;
  if not coalesce(
       public.is_admin()
       or (xd and t.requester is not null and public.can_accept(t.req_dept_id, t.requester))
       or (not (xd and t.requester is not null) and (t.reviewer = me or public.can_edit(t.dept_id))), false) then
    raise exception '%', case when xd then '只有需求單位（驗收人或主管）可以驗收這個任務' else '你不是這個任務的審核人' end;
  end if;

  if p_ok then
    update public.tasks set status = 'done' where id = p_task;
    if r <> '' then
      insert into public.comments (task_id, author, body)
      values (p_task, me, left(case when xd then '驗收通過：' else '審核通過：' end || r, 4000));
    end if;
  else
    if r = '' then raise exception '請填寫退回原因'; end if;
    update public.tasks set status = 'doing', progress = least(coalesce(t.progress, 0), 90) where id = p_task;
    insert into public.comments (task_id, author, body) values (p_task, me, left('退回：' || r, 4000));
  end if;
end $$;
revoke execute on function public.review_task(uuid, boolean, text) from public, anon;
grant execute on function public.review_task(uuid, boolean, text) to authenticated;

-- ---------- 5. 自動驗收 ----------
-- 由排程（pg_cron）每天執行；沒有啟用 pg_cron 時，管理者開啟網站時前端也會呼叫一次。
-- accept_days = 0 代表不自動驗收。
create or replace function public.auto_accept_cross() returns int
language plpgsql security definer set search_path = public as $$
declare
  d int;
  n int := 0;
  x record;
begin
  if auth.uid() is not null and not public.is_admin() then
    raise exception '僅管理者可執行';
  end if;
  d := coalesce((select accept_days from public.app_settings where id = 1), 3);
  if d <= 0 then return 0; end if;
  for x in
    select id, title, requester, assignee from public.tasks
    where status = 'review' and req_dept_id is not null and req_dept_id is distinct from dept_id
      and review_at < now() - make_interval(days => d)
    for update skip locked
  loop
    -- 以系統身分結案（觸發器只在有登入者時才擋）
    perform set_config('request.jwt.claim.sub', '', true);
    perform set_config('request.jwt.claims', '{}', true);
    update public.tasks set status = 'done' where id = x.id;
    if coalesce(x.requester, x.assignee) is not null then
      insert into public.comments (task_id, author, body)
      values (x.id, coalesce(x.requester, x.assignee), '【系統】需求單位 ' || d || ' 天內沒有回應，已自動驗收結案');
    end if;
    perform public.notify(x.assignee, 'review_ok', x.id, '需求單位 ' || d || ' 天內沒有回應，系統已自動驗收：' || x.title);
    perform public.notify(x.requester, 'review_ok', x.id, '你超過 ' || d || ' 天沒有驗收，系統已自動結案：' || x.title);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.auto_accept_cross() from public, anon;
grant execute on function public.auto_accept_cross() to authenticated;

-- ---------- 6. 通知：新增「需求」類型 ----------
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('assign','mention','comment','review_req','review_ok','review_back','request'));

create or replace function public.tasks_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  actor_name text := coalesce((select name from public.profiles where id = auth.uid()), '系統');
  xd boolean := new.req_dept_id is not null and new.req_dept_id is distinct from new.dept_id;
  exec_name text := coalesce((select name from public.depts where id = new.dept_id), '執行單位');
begin
  if auth.uid() is null then return new; end if;   -- 資料庫維護、批次匯入、自動驗收不發通知

  if new.assignee is not null and (tg_op = 'INSERT' or new.assignee is distinct from old.assignee) then
    perform public.notify(new.assignee, 'assign', new.id, actor_name || ' 指派任務給你：' || new.title);
  end if;

  -- 跨部門需求建立時，通知需求人（完成後由他驗收）
  if xd and new.requester is not null and (tg_op = 'INSERT' or new.requester is distinct from old.requester) then
    perform public.notify(new.requester, 'request', new.id,
      exec_name || ' 將處理你部門的需求：' || new.title || '（完成後由你驗收）');
  end if;

  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if new.status = 'review' and new.reviewer is not null then
      perform public.notify(new.reviewer, 'review_req', new.id,
        actor_name || case when xd then ' 已完成，請你驗收：' else ' 請你審核：' end || new.title);
    elsif old.status = 'review' and new.status = 'done' then
      perform public.notify(new.assignee, 'review_ok', new.id,
        actor_name || case when xd then ' 驗收通過：' else ' 審核通過：' end || new.title);
    elsif old.status = 'review' and new.status in ('doing','todo') then
      perform public.notify(new.assignee, 'review_back', new.id, actor_name || ' 退回了：' || new.title);
    end if;
  elsif tg_op = 'UPDATE' and new.status = 'review' and new.reviewer is distinct from old.reviewer and new.reviewer is not null then
    perform public.notify(new.reviewer, 'review_req', new.id, actor_name || ' 請你審核：' || new.title);
  end if;
  return new;
end $$;
revoke execute on function public.tasks_notify() from public, anon, authenticated;

drop trigger if exists tasks_notify on public.tasks;
-- 不限定欄位：只改「完成」勾選時，狀態是由前置觸發器改的，也要能發通知
create trigger tasks_notify after insert or update on public.tasks
  for each row execute function public.tasks_notify();

-- 留言通知：需求人也會收到；@提及可提到需求單位、主辦單位的人
create or replace function public.comments_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  t public.tasks;
  actor_name text := coalesce((select name from public.profiles where id = new.author), '有人');
  u uuid;
  snippet text := left(regexp_replace(new.body, '\s+', ' ', 'g'), 80);
  auto boolean := new.body ~ '^(已(指派|交接)給|退回：|【系統】)';
begin
  if auth.uid() is null then return new; end if;
  select * into t from public.tasks where id = new.task_id;
  if not found then return new; end if;

  foreach u in array coalesce(new.mentions, '{}') loop
    if exists (select 1 from public.profiles p where p.id = u and not p.locked and p.role <> 'pending'
               and (p.role in ('admin','superadmin') or t.assignee = u or t.reviewer = u or t.requester = u
                    or exists (select 1 from public.dept_members dm where dm.user_id = u
                               and dm.dept_id in (t.dept_id, t.req_dept_id, t.host_dept_id)))) then
      perform public.notify(u, 'mention', t.id, actor_name || ' 在「' || t.title || '」提到你：' || snippet);
    end if;
  end loop;

  if not auto then
    if t.assignee is not null and not (t.assignee = any(coalesce(new.mentions, '{}'))) then
      perform public.notify(t.assignee, 'comment', t.id, actor_name || ' 在「' || t.title || '」留言：' || snippet);
    end if;
    if t.requester is not null and t.requester is distinct from t.assignee
       and not (t.requester = any(coalesce(new.mentions, '{}'))) then
      perform public.notify(t.requester, 'comment', t.id, actor_name || ' 在「' || t.title || '」留言：' || snippet);
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.comments_notify() from public, anon, authenticated;

-- ---------- 7. 權限 ----------
drop policy if exists tasks_read on public.tasks;
create policy tasks_read on public.tasks for select to authenticated using (
  (select public.is_admin())
  or dept_id = any ((select public.my_perm_depts('view_tasks'))::uuid[])
  or req_dept_id = any ((select public.my_perm_depts('view_tasks'))::uuid[])
  or host_dept_id = any ((select public.my_perm_depts('view_tasks'))::uuid[])
  or ((select public.is_active()) and (assignee = (select auth.uid()) or requester = (select auth.uid()) or reviewer = (select auth.uid())))
);

-- 主辦單位（有確認會議權限）可以把會議決議交辦給出席部門；需求單位可以向其他部門提出需求
drop policy if exists tasks_insert on public.tasks;
create policy tasks_insert on public.tasks for insert to authenticated with check (
  (select public.is_active()) and (
    public.has_perm(dept_id, 'add_task')
    or assignee = (select auth.uid())
    or (host_dept_id is not null and host_dept_id = any ((select public.my_perm_depts('confirm_meetings'))::uuid[]))
    or (req_dept_id is not null and req_dept_id = any ((select public.my_perm_depts('add_task'))::uuid[]))
  )
);

-- 主辦單位主管可以調整交辦事項（期限、負責人…）；驗收一律走 review_task
drop policy if exists tasks_update on public.tasks;
create policy tasks_update on public.tasks for update to authenticated
  using (public.has_perm(dept_id, 'edit_tasks')
         or (host_dept_id is not null and public.has_perm(host_dept_id, 'edit_tasks'))
         or ((select public.is_active()) and assignee = (select auth.uid())))
  with check (public.has_perm(dept_id, 'edit_tasks')
         or (host_dept_id is not null and public.has_perm(host_dept_id, 'edit_tasks'))
         or ((select public.is_active()) and assignee = (select auth.uid())));

drop policy if exists meetings_read on public.meetings;
create policy meetings_read on public.meetings for select to authenticated using (
  (select public.is_admin())
  or dept_id = any ((select public.my_perm_depts('view_meetings'))::uuid[])
  or attend_depts && ((select public.my_perm_depts('view_meetings'))::uuid[])
);
drop policy if exists series_read on public.meeting_series;
create policy series_read on public.meeting_series for select to authenticated using (
  (select public.is_admin())
  or dept_id = any ((select public.my_perm_depts('view_meetings'))::uuid[])
  or attend_depts && ((select public.my_perm_depts('view_meetings'))::uuid[])
);

-- 延續議題：主辦單位、需求單位看得到的任務也可以延續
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
  if me is null or not public.has_perm(m.dept_id, 'confirm_meetings') then
    raise exception '你沒有確認這個部門會議的權限';
  end if;
  select * into t from public.tasks where id = p_task for update;
  if not found then raise exception '找不到任務'; end if;
  if not coalesce(public.has_perm(t.dept_id, 'view_tasks')
                  or (t.req_dept_id is not null and public.has_perm(t.req_dept_id, 'view_tasks'))
                  or (t.host_dept_id is not null and public.has_perm(t.host_dept_id, 'view_tasks'))
                  or (t.series_id is not null and t.series_id = m.series_id), false) then
    raise exception '這個任務不在你的權限範圍內';
  end if;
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

-- ---------- 8. 每天自動驗收（需要在 Supabase → Database → Extensions 啟用 pg_cron） ----------
do $$
begin
  create extension if not exists pg_cron;
  perform cron.schedule('auto-accept-cross', '10 1 * * *', 'select public.auto_accept_cross()');  -- 每天台灣時間 09:10
exception when others then
  raise notice '沒有啟用 pg_cron，略過排程（管理者開啟網站時仍會自動執行）：%', sqlerrm;
end $$;
