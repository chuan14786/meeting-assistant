-- =========================================================
-- 013：通知中心、留言 @提及、審核流程、里程碑
-- notifications：每位使用者自己的通知，只能看到、標記已讀、刪除自己的
--   由資料庫觸發器產生（前端不能偽造別人的通知）：
--   assign      有人把任務指派給你
--   mention     有人在留言中 @你
--   comment     你負責的任務有新留言
--   review_req  有任務送給你審核
--   review_ok   你送審的任務通過了
--   review_back 你送審的任務被退回
-- 到期、逾期提醒由前端依截止日計算，不寫入資料表。
-- =========================================================

-- 1. 審核人、@提及欄位
alter table public.tasks add column if not exists reviewer uuid references public.profiles(id) on delete set null;
alter table public.comments add column if not exists mentions uuid[] not null default '{}';
-- 里程碑：專案的關鍵日期（上線日、驗收日…），在時程與行事曆以菱形標示
alter table public.tasks add column if not exists milestone boolean not null default false;

-- 2. 通知表
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('assign','mention','comment','review_req','review_ok','review_back')),
  task_id uuid references public.tasks(id) on delete cascade,
  actor uuid references public.profiles(id) on delete set null,
  body text not null default '',
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists notifications_user_idx on public.notifications(user_id, created_at desc);
create index if not exists notifications_task_idx on public.notifications(task_id);

alter table public.notifications enable row level security;
drop policy if exists notif_select on public.notifications;
drop policy if exists notif_update on public.notifications;
drop policy if exists notif_delete on public.notifications;
create policy notif_select on public.notifications for select to authenticated using (user_id = (select auth.uid()));
create policy notif_update on public.notifications for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy notif_delete on public.notifications for delete to authenticated using (user_id = (select auth.uid()));
-- 沒有 insert 政策：只能由下面的觸發器（security definer）新增
revoke insert, update, truncate, references, trigger on public.notifications from anon, authenticated;
revoke all on public.notifications from anon;
grant select, update (read_at), delete on public.notifications to authenticated;

-- 3. 產生通知的共用函式
create or replace function public.notify(p_user uuid, p_kind text, p_task uuid, p_body text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_user is null or p_user = auth.uid() then return; end if;
  -- 停用或待核准的帳號不通知
  if not exists (select 1 from public.profiles where id = p_user and not locked and role <> 'pending') then return; end if;
  insert into public.notifications(user_id, kind, task_id, actor, body)
  values (p_user, p_kind, p_task, auth.uid(), left(coalesce(p_body, ''), 300));
end $$;
revoke execute on function public.notify(uuid, text, uuid, text) from public, anon, authenticated;

-- 4. 任務：指派、送審、審核結果
create or replace function public.tasks_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  actor_name text := coalesce((select name from public.profiles where id = auth.uid()), '系統');
begin
  if auth.uid() is null then return new; end if;   -- 資料庫維護、批次匯入不發通知

  if new.assignee is not null and (tg_op = 'INSERT' or new.assignee is distinct from old.assignee) then
    perform public.notify(new.assignee, 'assign', new.id, actor_name || ' 指派任務給你：' || new.title);
  end if;

  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if new.status = 'review' and new.reviewer is not null then
      perform public.notify(new.reviewer, 'review_req', new.id, actor_name || ' 請你審核：' || new.title);
    elsif old.status = 'review' and new.status = 'done' then
      perform public.notify(new.assignee, 'review_ok', new.id, actor_name || ' 審核通過：' || new.title);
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
create trigger tasks_notify after insert or update of assignee, status, reviewer on public.tasks
  for each row execute function public.tasks_notify();

-- 5. 留言：@提及、負責人收到新留言
create or replace function public.comments_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  t public.tasks;
  actor_name text := coalesce((select name from public.profiles where id = new.author), '有人');
  u uuid;
  snippet text := left(regexp_replace(new.body, '\s+', ' ', 'g'), 80);
begin
  if auth.uid() is null then return new; end if;
  select * into t from public.tasks where id = new.task_id;
  if not found then return new; end if;

  -- @提及：只通知看得到這個任務的有效成員（避免把內容通知給無權限的人）
  foreach u in array coalesce(new.mentions, '{}') loop
    if exists (select 1 from public.profiles p where p.id = u and not p.locked and p.role <> 'pending'
               and (p.role in ('admin','superadmin') or t.assignee = u or t.reviewer = u
                    or exists (select 1 from public.dept_members dm where dm.user_id = u and dm.dept_id = t.dept_id))) then
      perform public.notify(u, 'mention', t.id, actor_name || ' 在「' || t.title || '」提到你：' || snippet);
    end if;
  end loop;

  -- 負責人收到新留言（已經被 @ 的不重複通知；系統自動產生的指派紀錄不通知）
  if t.assignee is not null and not (t.assignee = any(coalesce(new.mentions, '{}')))
     and new.body !~ '^(已(指派|交接)給|退回：)' then
    perform public.notify(t.assignee, 'comment', t.id, actor_name || ' 在「' || t.title || '」留言：' || snippet);
  end if;
  return new;
end $$;
revoke execute on function public.comments_notify() from public, anon, authenticated;

drop trigger if exists comments_notify on public.comments;
create trigger comments_notify after insert on public.comments
  for each row execute function public.comments_notify();

-- 6. 即時推送
do $$ begin
  alter publication supabase_realtime add table public.notifications;
exception when duplicate_object then null; when undefined_object then null; end $$;
