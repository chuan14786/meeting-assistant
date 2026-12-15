// 會議助手｜多模型 AI 閘道（Supabase Edge Function）
// 支援：Claude、ChatGPT（OpenAI）、Gemini、Grok（xAI）、MiniMax，以及任何 OpenAI 相容服務。
// 金鑰放在 Edge Functions → Secrets（只需設定要用的那幾家）：
//   ANTHROPIC_API_KEY / OPENAI_API_KEY / GEMINI_API_KEY / XAI_API_KEY / MINIMAX_API_KEY / CUSTOM_AI_API_KEY
// 每個用途要用哪一家、哪個模型、輸出上限、推理強度、用量限制，由管理者在網站「權限與設定 → AI 模型」設定（存在 app_settings.ai）。
// 金鑰永遠只存在這裡，不會出現在 GitHub 或瀏覽器。
//
// Token 節省設計：
// - 固定的指示放在 system（每次都一樣，放最前面），讓各家的「提示快取」能命中，重複部分以較低價格計費。
// - Grok 另外送 x-grok-conv-id，提高快取命中率；Claude 對 system 標記 cache_control。
// - 需要 JSON 的用途開啟 JSON 模式（不支援的服務自動退回），避免多餘文字與解析失敗重送。
// - 每個用途有輸入長度上限與輸出 token 上限；可設定推理強度（推理 token 也計費）。
// - 每次呼叫記錄 token 用量（輸入／快取命中／輸出／推理），並依設定擋下超額呼叫。
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

type Kind = "anthropic" | "openai";
type Prov = { kind: Kind; base: string; secret: string; tokenParam?: string; defaultModel?: string; convHeader?: string };
type Usage = { input: number; cached: number; output: number; reasoning: number };
type ChatReq = { system: string; prompt: string; json: boolean; maxTokens: number; reasoning: string; convId: string };

const PROVIDERS: Record<string, Prov> = {
  claude: { kind: "anthropic", base: "https://api.anthropic.com/v1", secret: "ANTHROPIC_API_KEY", defaultModel: "claude-sonnet-5-5" },
  openai: { kind: "openai", base: "https://api.openai.com/v1", secret: "OPENAI_API_KEY", tokenParam: "max_completion_tokens" },
  gemini: { kind: "openai", base: "https://generativelanguage.googleapis.com/v1beta/openai", secret: "GEMINI_API_KEY" },
  grok: { kind: "openai", base: "https://api.x.ai/v1", secret: "XAI_API_KEY", convHeader: "x-grok-conv-id" },
  minimax: { kind: "openai", base: "https://api.minimax.io/v1", secret: "MINIMAX_API_KEY" },
  groq: { kind: "openai", base: "https://api.groq.com/openai/v1", secret: "GROQ_API_KEY" },
  custom: { kind: "openai", base: "", secret: "CUSTOM_AI_API_KEY" },
};
const TASKS = ["meeting", "correct", "insight", "polish", "weekly"];
// 預設輸出上限（tokens）：逐字稿校正只回傳「修正清單」，不再回傳全文，所以很小
const DEF_OUT: Record<string, number> = { meeting: 5000, correct: 2000, insight: 2000, polish: 1200, weekly: 2500 };
// 輸入上限（字元，system＋內容）：超過就拒絕，避免一次燒掉大量 token
const MAX_IN: Record<string, number> = { meeting: 32000, correct: 26000, insight: 40000, polish: 8000, weekly: 32000 };
const JSON_KINDS = new Set(["meeting", "correct"]);
const EFFORTS = new Set(["low", "medium", "high"]);

// 只允許公司網站呼叫（可用 ALLOWED_ORIGINS secret 覆寫，多個以逗號分隔）
const ORIGINS = (Deno.env.get("ALLOWED_ORIGINS") ?? "https://chuan14786.github.io").split(",").map((x) => x.trim().replace(/\/+$/, "")).filter(Boolean);
let cors: Record<string, string> = {};
function setCors(req: Request) {
  const o = (req.headers.get("origin") ?? "").replace(/\/+$/, "");
  cors = {
    "Access-Control-Allow-Origin": ORIGINS.includes(o) ? o : ORIGINS[0],
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
    "X-Content-Type-Options": "nosniff",
  };
  return !o || ORIGINS.includes(o);
}
const BURST_PER_MIN = 10; // 每人每分鐘最多 10 次，防止誤觸連點或被濫用
const BURST_STT = 40;     // 語音轉文字是分段上傳，上限放寬
// 語音轉文字（錄音）：支援 OpenAI、Groq 與自訂的 OpenAI 相容服務（/audio/transcriptions）
const STT_DEFAULT: Record<string, string> = { openai: "gpt-4o-mini-transcribe", groq: "whisper-large-v3-turbo" };
const STT_MAX = 25 * 1024 * 1024;

async function transcribe(p: Prov, model: string, file: File, prompt: string): Promise<{ text: string; usage: Usage; sec: number }> {
  const key = keyOf(p);
  if (!key) throw new Error(`尚未設定 ${p.secret}`);
  const fd = new FormData();
  fd.append("file", file, file.name || "audio.webm");
  fd.append("model", model);
  fd.append("language", "zh");
  fd.append("response_format", /whisper/i.test(model) ? "verbose_json" : "json");
  if (prompt) fd.append("prompt", prompt.slice(0, 800));
  const r = await timed(`${p.base}/audio/transcriptions`, { method: "POST", headers: { Authorization: `Bearer ${key}` }, body: fd }, 140000);
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(j?.error?.message ?? j?.message ?? `HTTP ${r.status}`);
  const u = j.usage ?? {};
  return {
    text: String(j.text ?? "").trim(),
    usage: { input: num(u.input_tokens), cached: 0, output: num(u.output_tokens), reasoning: 0 },
    sec: Math.round(num(j.duration) || num(u.seconds)),
  };
}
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
const num = (v: unknown) => (typeof v === "number" && isFinite(v) ? v : 0);

// 伺服器端專用連線（寫入用量、查詢額度）；沒有服務金鑰時略過用量功能
function serviceClient() {
  let key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!key) {
    try { key = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default ?? ""; } catch { key = ""; }
  }
  return key ? createClient(Deno.env.get("SUPABASE_URL")!, key, { auth: { persistSession: false } }) : null;
}

async function timed(url: string, init: RequestInit, ms = 120000) {
  const ac = new AbortController();
  const t = setTimeout(() => ac.abort(), ms);
  try { return await fetch(url, { ...init, signal: ac.signal }); } finally { clearTimeout(t); }
}
const cleanText = (s: string) => s.replace(/<think>[\s\S]*?<\/think>/g, "").trim();
const LEN_MSG = "輸出達到上限而中斷（推理模型的思考也會用掉輸出 token）。請到 AI 設定調高這個用途的輸出上限、降低推理強度，或改用非推理模型。";

async function chat(p: Prov, model: string, r: ChatReq): Promise<{ text: string; usage: Usage }> {
  const key = keyOf(p);
  if (!key) throw new Error(`尚未設定 ${p.secret}`);

  if (p.kind === "anthropic") {
    // deno-lint-ignore no-explicit-any
    const body: any = { model, max_tokens: r.maxTokens, messages: [{ role: "user", content: r.prompt }] };
    if (r.system) body.system = [{ type: "text", text: r.system, cache_control: { type: "ephemeral" } }];
    const res = await timed(`${p.base}/messages`, {
      method: "POST",
      headers: { "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify(body),
    });
    const j = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(j?.error?.message ?? `HTTP ${res.status}`);
    // deno-lint-ignore no-explicit-any
    const text = cleanText((j.content ?? []).filter((b: any) => b.type === "text").map((b: any) => b.text).join(""));
    if (!text && j.stop_reason === "max_tokens") throw new Error(LEN_MSG);
    const u = j.usage ?? {};
    const cached = num(u.cache_read_input_tokens);
    return { text, usage: { input: num(u.input_tokens) + cached + num(u.cache_creation_input_tokens), cached, output: num(u.output_tokens), reasoning: 0 } };
  }

  // OpenAI 相容（ChatGPT、Gemini、Grok、MiniMax、自訂）
  const messages = r.system ? [{ role: "system", content: r.system }, { role: "user", content: r.prompt }] : [{ role: "user", content: r.prompt }];
  // deno-lint-ignore no-explicit-any
  const body: any = { model, messages };
  body[p.tokenParam || "max_tokens"] = r.maxTokens;
  if (r.json) body.response_format = { type: "json_object" };
  if (r.reasoning) body.reasoning_effort = r.reasoning;
  const headers: Record<string, string> = { Authorization: `Bearer ${key}`, "content-type": "application/json" };
  if (p.convHeader && r.convId) headers[p.convHeader] = r.convId;

  let res = await timed(`${p.base}/chat/completions`, { method: "POST", headers, body: JSON.stringify(body) });
  let j = await res.json().catch(() => ({}));
  // 有些模型不支援 JSON 模式或推理強度參數：拿掉選用參數再試一次
  if (!res.ok && res.status === 400 && (body.response_format || body.reasoning_effort)) {
    delete body.response_format; delete body.reasoning_effort;
    res = await timed(`${p.base}/chat/completions`, { method: "POST", headers, body: JSON.stringify(body) });
    j = await res.json().catch(() => ({}));
  }
  if (!res.ok) throw new Error(j?.error?.message ?? j?.message ?? `HTTP ${res.status}`);
  const ch = j?.choices?.[0];
  const c = ch?.message?.content;
  // deno-lint-ignore no-explicit-any
  const text = cleanText(Array.isArray(c) ? c.map((x: any) => x?.text ?? "").join("") : String(c ?? ""));
  if (!text && ch?.finish_reason === "length") throw new Error(LEN_MSG);
  const u = j.usage ?? {};
  return {
    text,
    usage: {
      input: num(u.prompt_tokens),
      cached: num(u.prompt_tokens_details?.cached_tokens) || num(u.prompt_cache_hit_tokens),
      output: num(u.completion_tokens),
      reasoning: num(u.completion_tokens_details?.reasoning_tokens),
    },
  };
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

// 依設定決定這個用途要用的供應商與模型；沒設定時用 Claude 預設模型
function pick(task: string, cfg: AiCfg): { id: string; model: string }[] {
  const out: { id: string; model: string }[] = [];
  const t = cfg?.tasks?.[task];
  if (t?.provider) out.push({ id: t.provider, model: t.model || PROVIDERS[t.provider]?.defaultModel || "" });
  if (cfg?.fallback?.provider) out.push({ id: cfg.fallback.provider, model: cfg.fallback.model || PROVIDERS[cfg.fallback.provider]?.defaultModel || "" });
  // 沒指定的用途：沿用其他用途已設定的供應商與模型（會議分析優先）
  if (!out.length) {
    for (const k of ["meeting", ...TASKS]) {
      const o = cfg?.tasks?.[k];
      if (o?.provider && (o.model || PROVIDERS[o.provider]?.defaultModel)) { out.push({ id: o.provider, model: o.model || PROVIDERS[o.provider]!.defaultModel! }); break; }
    }
  }
  if (!out.length) {
    for (const id of Object.keys(PROVIDERS)) {
      const p = resolveProv(id, cfg);
      if (p && keyOf(p) && PROVIDERS[id].defaultModel) { out.push({ id, model: PROVIDERS[id].defaultModel! }); break; }
    }
  }
  return out;
}

const clampInt = (v: unknown, lo: number, hi: number, d: number) => {
  const n = Math.round(Number(v));
  return isFinite(n) && n > 0 ? Math.min(hi, Math.max(lo, n)) : d;
};

Deno.serve(async (req) => {
  const okOrigin = setCors(req);
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (!okOrigin) return json({ error: "來源網站不被允許" }, 403);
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
  let audio: File | null = null;
  if ((req.headers.get("content-type") ?? "").includes("multipart/form-data")) {
    try {
      const fd = await req.formData();
      const f = fd.get("file");
      audio = f instanceof File ? f : null;
      body = { kind: String(fd.get("kind") ?? ""), prompt: String(fd.get("prompt") ?? "") };
    } catch { return json({ error: "格式錯誤" }, 400); }
  } else {
    try { body = await req.json(); } catch { return json({ error: "格式錯誤" }, 400); }
  }
  const kind = String(body?.kind ?? "");
  const isAdmin = prof.role === "admin";

  // 語音轉文字是否可用（給錄音畫面判斷要用哪種模式）
  if (kind === "stt_status") {
    const st = cfg?.stt ?? {};
    const sid = String(st.provider || (Deno.env.get("OPENAI_API_KEY") ? "openai" : Deno.env.get("GROQ_API_KEY") ? "groq" : ""));
    const p = sid ? resolveProv(sid, cfg) : null;
    return json({ ready: !!(p && keyOf(p)), provider: sid, model: String(st.model || STT_DEFAULT[sid] || "") });
  }
  // 語音轉文字（錄音分段上傳）
  if (kind === "transcribe") {
    if (!audio || !audio.size) return json({ error: "沒有收到錄音檔" }, 400);
    if (audio.size > STT_MAX) return json({ error: "錄音檔超過 25 MB，請分段上傳" }, 413);
    if (!isAdmin) {
      const { data: a } = await sb.rpc("has_any_perm", { p: "record_meetings" });
      const { data: b } = a ? { data: true } : await sb.rpc("has_any_perm", { p: "confirm_meetings" });
      if (!a && !b) return json({ error: "你的角色沒有記錄會議的權限" }, 403);
    }
    const st = cfg?.stt ?? {};
    const sid = String(st.provider || (Deno.env.get("OPENAI_API_KEY") ? "openai" : Deno.env.get("GROQ_API_KEY") ? "groq" : ""));
    const p = sid ? resolveProv(sid, cfg) : null;
    if (!p || !keyOf(p)) return json({ error: "尚未設定語音轉文字服務：請到「權限與設定 → AI 模型」選擇並新增 OPENAI_API_KEY 或 GROQ_API_KEY", code: "no_stt" }, 503);
    const model = String(st.model || STT_DEFAULT[sid] || "");
    if (!model) return json({ error: "請設定語音轉文字的模型名稱" }, 400);
    const svc0 = serviceClient();
    if (svc0) {
      const { data: tot } = await svc0.rpc("ai_usage_totals", { p_user: user.id });
      const u = Array.isArray(tot) ? tot[0] : tot;
      if (u && Number(u.my_minute_calls) >= BURST_STT) return json({ error: "上傳太頻繁，請稍候再試" }, 429);
      const L0 = cfg?.limits ?? {};
      if (u && L0.org_month_tokens && Number(u.org_month_tokens) >= L0.org_month_tokens) return json({ error: "本月全公司 AI 用量已達上限" }, 429);
    }
    const t0 = Date.now();
    try {
      const r = await transcribe(p, model, audio, String(body.prompt ?? ""));
      if (svc0) {
        await svc0.from("ai_usage").insert({ user_id: user.id, kind, provider: sid, model, ms: Date.now() - t0,
          input_tokens: r.usage.input, output_tokens: r.usage.output, cached_tokens: 0, reasoning_tokens: 0 }).then(() => {}, () => {});
      }
      return json({ text: r.text, provider: sid, model, sec: r.sec });
    } catch (e) {
      return json({ error: (e as Error).message }, 502);
    }
  }

  // 2. 管理用：金鑰狀態、模型清單、測試連線（僅管理者）
  if (kind === "status" || kind === "models" || kind === "test") {
    if (!isAdmin) return json({ error: "僅管理者可使用" }, 403);
    if (kind === "status") {
      const keys: Record<string, boolean> = {};
      for (const id of Object.keys(PROVIDERS)) keys[id] = !!Deno.env.get(PROVIDERS[id].secret);
      return json({ keys, custom_ready: !!resolveProv("custom", cfg), usage_log: !!serviceClient() });
    }
    const p = resolveProv(String(body.provider ?? ""), cfg);
    if (!p) return json({ error: "供應商設定不完整（自訂服務需填 https 網址）" }, 400);
    try {
      if (kind === "models") return json({ models: await listModels(p) });
      const t0 = Date.now();
      const r = await chat(p, String(body.model || PROVIDERS[body.provider]?.defaultModel || ""),
        { system: "", prompt: "請只回覆四個字：連線成功", json: false, maxTokens: 300, reasoning: "", convId: "" });
      return json({ text: r.text, ms: Date.now() - t0, usage: r.usage });
    } catch (e) {
      return json({ error: (e as Error).message }, 502);
    }
  }

  // 3. 一般用途
  if (!TASKS.includes(kind)) return json({ error: "不支援的功能" }, 400);
  const prompt = body?.prompt, system = typeof body?.system === "string" ? body.system : "";
  if (typeof prompt !== "string" || !prompt.trim()) return json({ error: "內容空白" }, 400);
  if (prompt.length + system.length > MAX_IN[kind]) return json({ error: `內容過長（上限約 ${MAX_IN[kind]} 字），請分段處理` }, 413);
  if (kind === "insight" && !isAdmin) {
    // 依角色權限判斷（權限與設定 → 角色與權限 →「AI 分析部門狀態」）
    const { data: ok } = await sb.rpc("has_any_perm", { p: "use_ai_insight" });
    if (!ok) return json({ error: "你的角色沒有 AI 分析權限" }, 403);
  }
  if (kind === "weekly" && !isAdmin) {
    // 權限與設定 → 角色與權限 →「整理上週週報」
    const { data: ok } = await sb.rpc("has_any_perm", { p: "weekly_report" });
    if (!ok) return json({ error: "你的角色沒有週報整理權限" }, 403);
  }

  // 4. 用量限制（0 或空白＝不限）
  const svc = serviceClient();
  const L = cfg?.limits ?? {};
  if (svc) {
    const { data: tot } = await svc.rpc("ai_usage_totals", { p_user: user.id });
    const u = Array.isArray(tot) ? tot[0] : tot;
    if (u) {
      if (Number(u.my_minute_calls) >= BURST_PER_MIN)
        return json({ error: "操作太頻繁，請稍候一分鐘再試" }, 429);
      if (L.org_month_tokens && Number(u.org_month_tokens) >= L.org_month_tokens)
        return json({ error: "本月全公司 AI 用量已達上限，請聯絡管理者調整" }, 429);
      if (!isAdmin && L.user_daily_calls && Number(u.my_today_calls) >= L.user_daily_calls)
        return json({ error: `你今天的 AI 使用次數已達上限（${L.user_daily_calls} 次），明天再試` }, 429);
      if (!isAdmin && L.user_month_tokens && Number(u.my_month_tokens) >= L.user_month_tokens)
        return json({ error: "你本月的 AI 用量已達上限，請聯絡管理者" }, 429);
    }
  }

  // 5. 呼叫模型（失敗時改用備援）
  const tc = cfg?.tasks?.[kind] ?? {};
  const maxTokens = clampInt(tc.max_tokens, 256, 32000, DEF_OUT[kind]);
  const reasoning = EFFORTS.has(tc.reasoning) ? tc.reasoning : "";
  const chain = pick(kind, cfg);
  if (!chain.length) return json({ error: "尚未設定 AI 模型：請到「權限與設定 → AI 模型」新增金鑰並選擇模型" }, 500);
  const errors: string[] = [];
  for (const c of chain) {
    const p = resolveProv(c.id, cfg);
    if (!p || !c.model) { errors.push(`${c.id}：設定不完整`); continue; }
    const t0 = Date.now();
    try {
      const r = await chat(p, c.model, { system, prompt, json: JSON_KINDS.has(kind), maxTokens, reasoning, convId: `mtg-${kind}` });
      const fallback = c !== chain[0];
      if (svc) {
        await svc.from("ai_usage").insert({
          user_id: user.id, kind, provider: c.id, model: c.model, ms: Date.now() - t0, fallback,
          input_tokens: r.usage.input, cached_tokens: r.usage.cached, output_tokens: r.usage.output, reasoning_tokens: r.usage.reasoning,
        }).then(() => {}, () => {});
      }
      return json({ text: r.text, provider: c.id, model: c.model, fallback, usage: r.usage });
    } catch (e) {
      errors.push(`${c.id}：${(e as Error).message}`);
    }
  }
  return json({ error: errors.join("；") }, 502);
});
