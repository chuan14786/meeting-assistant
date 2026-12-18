-- =========================================================
-- 022：使用者列表的「最後使用」
-- auth.users.last_sign_in_at 只在「輸入帳密登入」時更新；
-- 保持登入狀態的人每天在用，這個時間卻停在幾天前。
-- 改為同時回傳：
--   last_active：所有登入工作階段最近一次使用（換發權杖）的時間 → 實際最後使用
--   sessions：目前有效的登入裝置數
-- （auth.sessions.refreshed_at 是不帶時區的 UTC 時間，明確轉換）
-- =========================================================
drop function if exists public.admin_last_logins();
create function public.admin_last_logins()
returns table (id uuid, last_sign_in_at timestamptz, last_active timestamptz, sessions int)
language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.my_role(), '') <> 'admin' then raise exception '僅管理者可使用'; end if;
  return query
    select u.id, u.last_sign_in_at,
      greatest(u.last_sign_in_at, max(coalesce(s.refreshed_at at time zone 'UTC', s.updated_at, s.created_at))),
      count(s.id)::int
    from auth.users u left join auth.sessions s on s.user_id = u.id
    group by u.id, u.last_sign_in_at;
end $$;
revoke execute on function public.admin_last_logins() from public, anon;
grant execute on function public.admin_last_logins() to authenticated;
