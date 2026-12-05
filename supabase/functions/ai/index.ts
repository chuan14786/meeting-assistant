// 會議助手｜多模型 AI 閘道（Supabase Edge Function）
// 支援：Claude、ChatGPT（OpenAI）、Gemini、Grok（xAI）、MiniMax，以及任何 OpenAI 相容服務。
// 金鑰放在 Edge Functions → Secrets（只需設定要用的那幾家）：
//   ANTHROPIC_API_KEY / OPENAI_API_KEY / GEMINI_API_KEY / XAI_API_KEY / MINIMAX_API_KEY / CUSTOM_AI_API_KEY
// 每個用途要用哪一家、哪個模型，由管理者在網站「權限與設定 → AI 模型」設定（存在 app_settings.ai）。
// 金鑰永遠只存在這裡，不會出現在 GitHub 或瀏覽器。
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

type Kind = "anthropic" | "openai";
type Prov = { kind: Kind; base: string; secret: string; tokenParam?: string; defaultModel?: string };

const PROVIDERS: Record<string, Prov> = {
  claude: { kind: "anthropic", base: "https://api.anthropic.com/v1", secret: "ANTHROPIC_API_KEY", defaultModel: "claude-sonnet-5-5" },
  openai: { kind: "openai", base: "https://api.openai.com/v1", secret: "OPENAI_API_KEY", tokenParam: "max_completion_tokens" },
  gemini: { kind: "openai", base: "https://generativelanguage.googleapis.com/v1beta/openai", secret: "GEMINI_API_KEY" },
  grok: { kind: "openai", base: "https://api.x.ai/v1", secret: "XAI_API_KEY" },
  minimax: { kind: "openai", base: "https://api.minimax.io/v1", secret: "MINIMAX_API_KEY" },
  custom: { kind: "openai", base: "", secret: "CUSTOM_AI_API_KEY" },
};
const TASKS = ["meeting", "correct", "insight", "polish"];
const MAX_TOKENS: Record<string, number> = { meeting: 4000, correct: 12000, insight: 3000, polish: 1500, test: 50 };

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

// deno-lint-ignore no-explicit-any
type AiCfg = any;

function resolveProv(id: string, cfg: AiCfg): Prov | null {
  const p = PROVIDERS[id];
  if (!p) return null;
  const out = { ...p };
  if (id === "minimax" && cfg?.minimax_region === "cn") out.base = "https://api.minimaxi.com/v1";
  if (id === "custom") {
    const b = String(cfg?.custom_base || "").trim().replace(/\/+$/, "");
    if (!/^https:\/\//.test(b)) return null;
    out.base = b;
    if (cfg?.custom_token_param) out.tokenParam = String(cfg.custom_token_param);
  }
  return out;
}
const keyOf = (p: Prov) => Deno.env.get(p.secret) ?? "";

async function timed(url: string, init: RequestInit, ms = 120000) {
  const ac = new AbortController();
  const t = setTimeout(() => ac.abort(), ms);
  try { return await fetch(url, { ...init, signal: ac.signal }); } finally { clearTimeout(t); }
}
const cleanText = (s: string) => s.replace(/<think>[\s\S]*?<\/think>/g, "").trim();

async function chat(p: Prov, model: string, prompt: string, maxTokens: number): Promise<string> {
  const key = keyOf(p);
  if (!key) throw new Error(`尚未設定 ${p.secret}`);
  if (p.kind === "anthropic") {
    const r = await timed(`${p.base}/messages`, {
      method: "POST",
      headers: { "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({ model, max_tokens: maxTokens, messages: [{ role: "user", content: prompt }] }),
    });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(j?.error?.message ?? `HTTP ${r.status}`);
    // deno-lint-ignore no-explicit-any
    return cleanText((j.content ?? []).filter((b: any) => b.type === "text").map((b: any) => b.text).join(""));
  }
  // deno-lint-ignore no-explicit-any
  const body: any = { model, messages: [{ role: "user", content: prompt }] };
  body[p.tokenParam || "max_tokens"] = maxTokens;
  const r = await timed(`${p.base}/chat/completions`, {
    method: "POST",
    headers: { Authorization: `Bearer ${key}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(j?.error?.message ?? j?.message ?? `HTTP ${r.status}`);
  const c = j?.choices?.[0]?.message?.content;
  // deno-lint-ignore no-explicit-any
  const text = Array.isArray(c) ? c.map((x: any) => x?.text ?? "").join("") : String(c ?? "");
  return cleanText(text);
}

async function listModels(p: Prov): Promise<string[]> {
  const key = keyOf(p);
  if (!key) throw new Error(`尚未設定 ${p.secret}`);
  const headers: Record<string, string> = p.kind === "anthropic"
    ? { "x-api-key": key, "anthropic-version": "2023-06-01" }
    : { Authorization: `Bearer ${key}` };
  const r = await timed(`${p.base}/models${p.kind === "anthropic" ? "?limit=100" : ""}`, { headers }, 30000);
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(j?.error?.message ?? `HTTP ${r.status}`);
  // deno-lint-ignore no-explicit-any
  const ids = (j.data ?? j.models ?? []).map((m: any) => String(m.id ?? m.name ?? "").replace(/^models\//, "")).filter(Boolean);
  return [...new Set(ids as string[])].sort();
}

// 依設定決定這個用途要用的供應商與模型；沒設定時自動挑第一個有金鑰的供應商
function pick(task: string, cfg: AiCfg): { id: string; model: string }[] {
  const out: { id: string; model: string }[] = [];
  const t = cfg?.tasks?.[task];
  if (t?.provider) out.push({ id: t.provider, model: t.model || PROVIDERS[t.provider]?.defaultModel || "" });
  if (cfg?.fallback?.provider) out.push({ id: cfg.fallback.provider, model: cfg.fallback.model || PROVIDERS[cfg.fallback.provider]?.defaultModel || "" });
  if (!out.length) {
    for (const id of Object.keys(PROVIDERS)) {
      const p = resolveProv(id, cfg);
      if (p && keyOf(p) && PROVIDERS[id].defaultModel) { out.push({ id, model: PROVIDERS[id].defaultModel! }); break; }
    }
  }
  return out;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);

  // 1. 確認登入者身分（用呼叫者自己的權限查資料庫）
  const apikey = req.headers.get("apikey") ?? Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? "";
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, apikey, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
  });
  const { data: { user } } = await sb.auth.getUser();
  if (!user) return json({ error: "請先登入" }, 401);
  const { data: prof } = await sb.from("profiles").select("role, locked").eq("id", user.id).single();
  if (!prof || prof.role === "pending") return json({ error: "帳號尚未核准" }, 403);
  if (prof.locked) return json({ error: "帳號已停用" }, 403);
  const { data: settings } = await sb.from("app_settings").select("ai").eq("id", 1).maybeSingle();
  const cfg: AiCfg = settings?.ai ?? {};

  // deno-lint-ignore no-explicit-any
  let body: any;
  try { body = await req.json(); } catch { return json({ error: "格式錯誤" }, 400); }
  const kind = String(body?.kind ?? "");
  const isAdmin = prof.role === "admin";

  // 2. 管理用：金鑰狀態、模型清單、測試連線（僅管理者）
  if (kind === "status" || kind === "models" || kind === "test") {
    if (!isAdmin) return json({ error: "僅管理者可使用" }, 403);
    if (kind === "status") {
      const keys: Record<string, boolean> = {};
      for (const id of Object.keys(PROVIDERS)) keys[id] = !!Deno.env.get(PROVIDERS[id].secret);
      return json({ keys, custom_ready: !!resolveProv("custom", cfg) });
    }
    const p = resolveProv(String(body.provider ?? ""), cfg);
    if (!p) return json({ error: "供應商設定不完整（自訂服務需填 https 網址）" }, 400);
    try {
      if (kind === "models") return json({ models: await listModels(p) });
      const t0 = Date.now();
      const text = await chat(p, String(body.model || PROVIDERS[body.provider]?.defaultModel || ""), "請只回覆四個字：連線成功", MAX_TOKENS.test);
      return json({ text, ms: Date.now() - t0 });
    } catch (e) {
      return json({ error: (e as Error).message }, 502);
    }
  }

  // 3. 一般用途
  if (!TASKS.includes(kind)) return json({ error: "不支援的功能" }, 400);
  const prompt = body?.prompt;
  if (typeof prompt !== "string" || !prompt.trim() || prompt.length > 80000) return json({ error: "內容過長或空白" }, 400);
  if (kind === "insight" && !isAdmin) {
    // 依角色權限判斷（權限與設定 → 角色與權限 →「AI 分析部門狀態」）
    const { data: ok } = await sb.rpc("has_any_perm", { p: "use_ai_insight" });
    if (!ok) return json({ error: "你的角色沒有 AI 分析權限" }, 403);
  }
  const chain = pick(kind, cfg);
  if (!chain.length) return json({ error: "尚未設定 AI 模型：請到「權限與設定 → AI 模型」新增金鑰並選擇模型" }, 500);
  const errors: string[] = [];
  for (const c of chain) {
    const p = resolveProv(c.id, cfg);
    if (!p || !c.model) { errors.push(`${c.id}：設定不完整`); continue; }
    try {
      const text = await chat(p, c.model, prompt, MAX_TOKENS[kind] ?? 4000);
      return json({ text, provider: c.id, model: c.model, fallback: c !== chain[0] });
    } catch (e) {
      errors.push(`${c.id}：${(e as Error).message}`);
    }
  }
  return json({ error: errors.join("；") }, 502);
});
