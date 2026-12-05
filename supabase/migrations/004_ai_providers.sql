-- 004：多模型 AI 設定
-- 存放「每個用途用哪一家、哪個模型」與備援設定。這裡沒有任何金鑰，金鑰只放在 Edge Function Secrets。
-- 格式範例：
-- {"tasks":{"meeting":{"provider":"claude","model":"claude-sonnet-5-5"},
--           "correct":{"provider":"gemini","model":"..."}},
--  "fallback":{"provider":"openai","model":"..."},
--  "custom_base":"https://api.deepseek.com/v1","minimax_region":"global"}
alter table public.app_settings add column if not exists ai jsonb not null default '{}'::jsonb;

-- 防呆：只允許 https 自訂網址（避免把金鑰送到非加密網址）
alter table public.app_settings drop constraint if exists app_settings_ai_custom_https;
alter table public.app_settings add constraint app_settings_ai_custom_https
  check (coalesce(ai->>'custom_base','') = '' or ai->>'custom_base' like 'https://%');
