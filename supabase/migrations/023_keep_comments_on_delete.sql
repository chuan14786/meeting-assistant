-- =========================================================
-- 023：刪除成員時保留他寫過的進度回報
-- 原本 comments.author 設為 on delete cascade：刪除成員會連帶刪掉他所有的進度回報。
-- 改為 on delete set null：回報保留，作者顯示為「已刪除的成員」。
-- （刪除成員現在會一併刪除登入帳號，由 admin-users 函式處理）
-- =========================================================
alter table public.comments alter column author drop not null;
do $$
declare c text;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.comments'::regclass and contype = 'f'
             and conkey = array[(select attnum from pg_attribute where attrelid = 'public.comments'::regclass and attname = 'author')]
  loop
    execute format('alter table public.comments drop constraint %I', c);
  end loop;
end $$;
alter table public.comments add constraint comments_author_fkey
  foreign key (author) references public.profiles(id) on delete set null;
