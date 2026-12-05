// 會議助手｜AI 代理（Supabase Edge Function，選用）
// 部署：supabase functions deploy ai
// 金鑰：supabase secrets set ANTHROPIC_API_KEY=sk-ant-...
// 選填：supabase secrets set AI_MODEL=claude-sonnet-5-5
//
// 網頁只呼叫這個函式，Claude API 金鑰永遠不會出現在 GitHub 或瀏覽器裡。
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);

  // 1. 確認登入者身分（用呼叫者自己的權限查資料庫）
  // 新版專案用 publishable key、舊版用 anon key；優先用瀏覽器送來的 apikey
  const apikey = req.headers.get("apikey") ?? Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? "";
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, apikey, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
  });
  const { data: { user } } = await sb.auth.getUser();
  if (!user) return json({ error: "請先登入" }, 401);
  const { data: prof } = await sb.from("profiles").select("role").eq("id", user.id).single();
  if (!prof || prof.role === "pending") return json({ error: "帳號尚未核准" }, 403);

  // 2. 檢查請求
  let body: { kind?: string; prompt?: string };
  try { body = await req.json(); } catch { return json({ error: "格式錯誤" }, 400); }
  const { kind, prompt } = body;
  if (!["meeting", "correct", "insight", "polish"].includes(kind ?? "")) return json({ error: "不支援的功能" }, 400);
  if (typeof prompt !== "string" || !prompt.trim() || prompt.length > 80000) return json({ error: "內容過長或空白" }, 400);
  if (kind === "insight" && prof.role !== "admin") {
    const { data: mgr } = await sb.from("dept_members").select("dept_id").eq("user_id", user.id).eq("role", "manager").limit(1);
    if (!mgr || !mgr.length) return json({ error: "AI 分析僅開放管理者與部門主管" }, 403);
  }

  // 3. 呼叫 Claude
  const key = Deno.env.get("ANTHROPIC_API_KEY");
  if (!key) return json({ error: "伺服器尚未設定 ANTHROPIC_API_KEY" }, 500);
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json" },
    body: JSON.stringify({
      model: Deno.env.get("AI_MODEL") ?? "claude-sonnet-5-5",
      max_tokens: kind === "correct" ? 12000 : kind === "polish" ? 1500 : 4000,
      messages: [{ role: "user", content: prompt }],
    }),
  });
  const j = await r.json();
  if (!r.ok) return json({ error: j?.error?.message ?? "AI 服務錯誤" }, 502);
  const text = (j.content ?? []).filter((b: { type: string }) => b.type === "text").map((b: { text: string }) => b.text).join("");
  return json({ text });
});
