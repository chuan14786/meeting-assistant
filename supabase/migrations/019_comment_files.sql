-- =========================================================
-- 019：進度回報（原「留言」）可以附檔案
-- task_files.comment_id：附件屬於哪一則進度回報；沒有值＝任務本身的附件。
-- 附件仍掛在任務底下，權限與原本的任務附件相同；刪除回報時，它的附件資料列一併刪除。
-- 通知文字由「留言」改為「回報進度」。
-- =========================================================
alter table public.task_files add column if not exists comment_id uuid references public.comments(id) on delete cascade;
create index if not exists task_files_comment_idx on public.task_files(comment_id);

-- 附件只能掛在同一個任務的回報上
create or replace function public.task_files_comment_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.comment_id is not null and not exists (
    select 1 from public.comments c where c.id = new.comment_id and c.task_id = new.task_id
  ) then
    raise exception '附件與進度回報不屬於同一個任務';
  end if;
  return new;
end $$;
revoke execute on function public.task_files_comment_check() from public, anon, authenticated;
drop trigger if exists task_files_comment_check on public.task_files;
create trigger task_files_comment_check before insert or update of comment_id, task_id on public.task_files
  for each row execute function public.task_files_comment_check();

-- 通知文字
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

  foreach u in array coalesce(new.mentions, '{}') loop
    if exists (select 1 from public.profiles p where p.id = u and not p.locked and p.role <> 'pending'
               and (p.role in ('admin','superadmin') or t.assignee = u or t.reviewer = u
                    or public.user_has_perm(u, t.dept_id, 'view_tasks'))) then
      perform public.notify(u, 'mention', t.id, actor_name || ' 在「' || t.title || '」提到你：' || snippet);
    end if;
  end loop;

  if t.assignee is not null and not (t.assignee = any(coalesce(new.mentions, '{}')))
     and new.body !~ '^(已(指派|交接)給|退回：)' then
    perform public.notify(t.assignee, 'comment', t.id, actor_name || ' 回報了「' || t.title || '」的進度：' || snippet);
  end if;
  return new;
end $$;
revoke execute on function public.comments_notify() from public, anon, authenticated;
