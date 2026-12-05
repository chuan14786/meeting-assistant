-- =============================================================
-- 會議助手｜Migration 006：AI 用量紀錄與限制
-- 每次 AI 呼叫記錄 token 用量（輸入、快取命中、輸出、推理），
-- 供管理者查看，並由 AI 函式依設定的上限擋下超額呼叫。
-- 用量只由 AI 函式（伺服器端）寫入，使用者無法自行新增或竄改。
-- 可重複執行。
-- =============================================================

create table if not exists public.ai_usage (
  id bigint generated always as identity primary key,
  user_id uuid references public.profiles(id) on delete set null,
  kind text not null,
  provider text not null,
  model text not null,
  input_tokens int not null default 0,
  cached_tokens int not null default 0,
  output_tokens int not null default 0,
  reasoning_tokens int not null default 0,
  ms int not null default 0,
  fallback boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists ai_usage_created_idx on public.ai_usage(created_at);
create index if not exists ai_usage_user_idx on public.ai_usage(user_id, created_at);

alter table public.ai_usage enable row level security;
-- 只有管理者可直接讀取明細；沒有 insert/update/delete 政策 → 一般使用者不能寫入
drop policy if exists ai_usage_admin_read on public.ai_usage;
create policy ai_usage_admin_read on public.ai_usage for select to authenticated using (public.my_role() = 'admin');
revoke insert, update, delete on public.ai_usage from authenticated, anon;
grant select on public.ai_usage to authenticated;
grant select, insert on public.ai_usage to service_role;

-- 用量統計（台北時間的「今天」與「本月」）— 只給 AI 函式（service_role）使用
create or replace function public.ai_usage_totals(p_user uuid)
returns table (my_today_calls int, my_month_tokens bigint, org_month_tokens bigint)
language sql stable security definer set search_path = public as $$
  with b as (
    select (date_trunc('day', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei') as d0,
           (date_trunc('month', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei') as m0
  )
  select
    (select count(*) from public.ai_usage u, b where u.user_id = p_user and u.created_at >= b.d0)::int,
    (select coalesce(sum(input_tokens + output_tokens), 0) from public.ai_usage u, b where u.user_id = p_user and u.created_at >= b.m0)::bigint,
    (select coalesce(sum(input_tokens + output_tokens), 0) from public.ai_usage u, b where u.created_at >= b.m0)::bigint
$$;
revoke execute on function public.ai_usage_totals(uuid) from public, anon, authenticated;
grant execute on function public.ai_usage_totals(uuid) to service_role;

-- 管理者用量報表：本月依模型／用途／成員彙總
create or replace function public.ai_usage_report()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  m0 timestamptz := date_trunc('month', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei';
  r jsonb;
begin
  if coalesce(public.my_role(), '') <> 'admin' then raise exception '僅管理者可使用'; end if;
  select jsonb_build_object(
    'since', m0,
    'total', (select jsonb_build_object('calls', count(*), 'input', coalesce(sum(input_tokens),0), 'cached', coalesce(sum(cached_tokens),0),
                                        'output', coalesce(sum(output_tokens),0), 'reasoning', coalesce(sum(reasoning_tokens),0))
              from public.ai_usage where created_at >= m0),
    'by_model', coalesce((select jsonb_agg(x order by x->>'tokens' desc) from (
        select jsonb_build_object('provider', provider, 'model', model, 'calls', count(*), 'input', sum(input_tokens), 'cached', sum(cached_tokens),
                                  'output', sum(output_tokens), 'reasoning', sum(reasoning_tokens), 'tokens', sum(input_tokens + output_tokens)) x
        from public.ai_usage where created_at >= m0 group by provider, model) s), '[]'::jsonb),
    'by_kind', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('kind', kind, 'calls', count(*), 'input', sum(input_tokens), 'output', sum(output_tokens),
                                  'avg_in', round(avg(input_tokens)), 'avg_out', round(avg(output_tokens))) x
        from public.ai_usage where created_at >= m0 group by kind) s), '[]'::jsonb),
    'by_user', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('user_id', user_id, 'calls', count(*), 'tokens', sum(input_tokens + output_tokens)) x
        from public.ai_usage where created_at >= m0 group by user_id order by sum(input_tokens + output_tokens) desc limit 10) s), '[]'::jsonb)
  ) into r;
  return r;
end $$;
revoke execute on function public.ai_usage_report() from public, anon;
grant execute on function public.ai_usage_report() to authenticated;
