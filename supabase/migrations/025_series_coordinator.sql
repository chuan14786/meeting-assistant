-- =========================================================
-- 025：會議系列的「行政窗口」
-- 每個會議系列可指定一位行政窗口（不一定是部門主管）。
-- 這個系列的會議產生待辦時，預設指派給行政窗口；沒有設定才指派給部門主管。
-- 行政窗口必須是該部門體系內的人（同任務負責人的規則）。
-- =========================================================
alter table public.meeting_series add column if not exists coordinator uuid references public.profiles(id) on delete set null;

create or replace function public.series_coordinator_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.coordinator is null or new.dept_id is null then return new; end if;
  if tg_op = 'UPDATE' and new.coordinator is not distinct from old.coordinator and new.dept_id is not distinct from old.dept_id then
    return new;
  end if;
  if not exists (
    select 1 from public.dept_members dm
    where dm.user_id = new.coordinator
      and dm.dept_id = any(public.dept_desc(new.dept_id) || public.dept_anc(new.dept_id))
  ) then
    raise exception '行政窗口必須是「%」部門內的人', coalesce((select name from public.depts where id = new.dept_id), '此');
  end if;
  return new;
end $$;
revoke execute on function public.series_coordinator_check() from public, anon, authenticated;
drop trigger if exists series_coordinator_check on public.meeting_series;
create trigger series_coordinator_check before insert or update of coordinator, dept_id on public.meeting_series
  for each row execute function public.series_coordinator_check();
