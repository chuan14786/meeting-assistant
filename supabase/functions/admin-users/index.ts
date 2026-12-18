// =========================================================
// admin-users：管理者在系統內直接建立帳號、重設密碼
// - 只有管理者（is_admin，含系統管理員）可以呼叫；重設管理者／系統管理員的密碼需要系統管理員
// - 建立帳號：Email 直接標記為已驗證，產生一組臨時密碼回傳給管理者（只顯示一次）
// - 使用者第一次登入時，前端會要求先改成自己的密碼（user_metadata.must_change_password）
// - 服務金鑰只存在 Edge Function 環境變數，不會出現在網頁
// =========================================================
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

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
    "Cache-Control": "no-store",
  };
  return !o || ORIGINS.includes(o);
}
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function serviceKey() {
  let key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!key) {
    try { key = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default ?? ""; } catch { key = ""; }
  }
  return key;
}

// 臨時密碼：12 碼，去掉容易看錯的字元（0 O 1 l I）
function tempPassword() {
  const A = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789";
  for (;;) {
    const b = crypto.getRandomValues(new Uint8Array(12));
    const p = Array.from(b, (x) => A[x % A.length]).join("");
    if (/[A-Z]/.test(p) && /[a-z]/.test(p) && /[0-9]/.test(p)) return p;
  }
}
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

Deno.serve(async (req) => {
  const okOrigin = setCors(req);
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (!okOrigin) return json({ error: "來源網站不被允許" }, 403);
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);

  // 1. 確認呼叫者是管理者（用呼叫者自己的身分查）
  const url = Deno.env.get("SUPABASE_URL")!;
  const apikey = req.headers.get("apikey") ?? Deno.env.get("SUPABASE_ANON_KEY") ?? "";
  const sb = createClient(url, apikey, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    auth: { persistSession: false },
  });
  const { data: { user } } = await sb.auth.getUser();
  if (!user) return json({ error: "請先登入" }, 401);
  const { data: isAdmin, error: e0 } = await sb.rpc("is_admin");
  if (e0 || isAdmin !== true) return json({ error: "只有管理者可以新增帳號" }, 403);

  const key = serviceKey();
  if (!key) return json({ error: "伺服器缺少服務金鑰，請聯絡系統維護者" }, 500);
  const admin = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });

  let body: Record<string, unknown> = {};
  try { body = await req.json(); } catch { return json({ error: "格式錯誤" }, 400); }
  const action = String(body.action ?? "");

  // 2. 建立帳號
  if (action === "create") {
    const email = String(body.email ?? "").trim().toLowerCase();
    const name = String(body.name ?? "").trim().slice(0, 60);
    if (!EMAIL.test(email) || email.length > 254) return json({ error: "Email 格式不正確" }, 400);
    const password = tempPassword();
    const { data, error } = await admin.auth.admin.createUser({
      email,
      password,
      email_confirm: true,
      user_metadata: { full_name: name, must_change_password: true, created_by: user.id },
    });
    if (error) {
      const m = error.message || "";
      if (/already|registered|exists/i.test(m)) return json({ error: "這個 Email 已經有帳號了，請到使用者清單中編輯" }, 409);
      return json({ error: "建立失敗：" + m }, 400);
    }
    return json({ id: data.user!.id, email, password });
  }

  // 3. 重設密碼（公司尚未設定寄信伺服器時，忘記密碼信寄不出去，由管理者重設）
  if (action === "reset") {
    const id = String(body.id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ error: "參數錯誤" }, 400);
    if (id === user.id) return json({ error: "請用「我的帳號 → 修改密碼」變更自己的密碼" }, 400);
    const { data: tp } = await admin.from("profiles").select("role").eq("id", id).maybeSingle();
    if (tp && (tp.role === "superadmin" || tp.role === "admin")) {
      const { data: sup } = await sb.rpc("is_super");
      if (sup !== true) return json({ error: "只有系統管理員可以重設管理者的密碼" }, 403);
    }
    const { data: u0, error: e1 } = await admin.auth.admin.getUserById(id);
    if (e1 || !u0?.user) return json({ error: "找不到這個帳號" }, 404);
    const password = tempPassword();
    const { error } = await admin.auth.admin.updateUserById(id, {
      password,
      user_metadata: { ...(u0.user.user_metadata ?? {}), must_change_password: true },
    });
    if (error) return json({ error: "重設失敗：" + error.message }, 400);
    return json({ id, email: u0.user.email, password });
  }

  // 4. 刪除成員：連同登入帳號一起刪除（成員資料、部門關係隨之刪除；負責的任務變成未指派；進度回報保留）
  if (action === "delete") {
    const id = String(body.id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ error: "參數錯誤" }, 400);
    if (id === user.id) return json({ error: "不能刪除自己的帳號" }, 400);
    const { data: tp } = await admin.from("profiles").select("role").eq("id", id).maybeSingle();
    if (tp?.role === "superadmin") return json({ error: "系統管理員帳號不能刪除" }, 403);
    if (tp?.role === "admin") {
      const { data: sup } = await sb.rpc("is_super");
      if (sup !== true) return json({ error: "只有系統管理員可以刪除管理者" }, 403);
    }
    const { error } = await admin.auth.admin.deleteUser(id);
    if (error && !/not.?found/i.test(error.message || "")) return json({ error: "刪除失敗：" + error.message }, 400);
    // 登入帳號已不存在時，仍清掉殘留的成員資料
    await admin.from("profiles").delete().eq("id", id);
    return json({ id, deleted: true });
  }

  return json({ error: "未知的操作" }, 400);
});
