-- =========================================================
-- 012：「待分配負責人」只代表真的還沒有負責人
-- 以前會議任務暫時指派給部門主管時也標成待分配，主管或成員改派後標記沒有清掉，
-- 造成議題追蹤上已經有人負責的項目仍顯示「待分配」。
-- 現在：任務一有負責人，就自動清除待分配標記（不論從哪裡指派）。
-- =========================================================
create or replace function public.tasks_needs_assign_sync() returns trigger
language plpgsql as $$
begin
  if new.assignee is not null then
    new.needs_assign := false;
  end if;
  return new;
end $$;

drop trigger if exists tasks_needs_assign_sync on public.tasks;
create trigger tasks_needs_assign_sync before insert or update of assignee, needs_assign on public.tasks
  for each row execute function public.tasks_needs_assign_sync();

-- 既有資料：已經有負責人的任務，清除待分配標記
update public.tasks set needs_assign = false where needs_assign and assignee is not null;
