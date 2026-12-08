# 會議助手｜專案管理（GitHub Pages + Supabase 版）

全公司共用的專案管理工具：首頁、我的任務、專案（清單／看板／時程／總覽）、專案組合、部門報表、任務留言與子任務、角色權限。
AI 工具（會議記錄、AI 分析）為 Beta，預設關閉，之後部署 AI 功能再開啟。

- **網頁**：GitHub Pages（免費）
- **資料庫、登入、權限**：Supabase 免費版
- **AI（選用）**：Supabase Edge Function → Claude API（按用量付費）

> 還沒設定 Supabase 前，直接打開 `index.html` 會以「示範模式」執行，可以先看畫面。

---

## 檔案

| 檔案 | 用途 |
|---|---|
| `index.html` | 整個網站（單一檔案），放到 GitHub Pages |
| `supabase/setup.sql` | 建立資料表與權限規則，在 Supabase SQL Editor 執行一次 |
| `supabase/functions/ai/index.ts` | （選用）AI 功能的後端函式 |

---

## 步驟 1：建立 Supabase 專案

1. 到 <https://supabase.com> 註冊，按 **New project**。
2. Region 選離台灣近的區域（例如東京或新加坡），設定資料庫密碼並妥善保存。
3. 等待 1–2 分鐘建立完成。

## 步驟 2：建立資料表與權限

1. 打開 `supabase/setup.sql`，先改最下方兩個值：
   - `array['yourcompany.com.tw']` → 公司 Email 網域
   - `array['you@gmail.com']` → 你自己登入用的 Google 帳號（會自動成為管理者）
2. Supabase 後台 → **SQL Editor** → **New query**，整份貼上 → **Run**。
3. 出現 `Success` 即完成。
4. 再依序執行 `supabase/migrations/` 裡的檔案（例如 `002_multi_dept_progress_handoff.sql`），方法相同。每一版需要哪支檔案，請看 `CHANGELOG.md`（版本紀錄）。

權限規則摘要：
- 公司網域登入 → 自動成為「成員」；你的 Email → 「管理者」；其他帳號 → 「待核准」（看不到任何資料）。
- 管理者看全部；部門主管看並管理自己部門；成員看自己部門、只能改自己負責的任務。
- 這些規則在資料庫層執行，就算有人修改網頁程式也拿不到權限外的資料。

## 步驟 3：設定公司 Email 登入（必做）

Supabase 內建的寄信服務**只會寄給 Supabase 專案團隊成員**，而且每小時只能寄 2 封，同事會收不到登入信。必須改用自己的 SMTP：

1. 準備一個 SMTP 寄信帳號，擇一：
   - 公司郵件伺服器（請 IT 提供：主機、連接埠 587、帳號、密碼）
   - Google Workspace SMTP relay 或 Microsoft 365 SMTP
   - Resend、Brevo 等寄信服務（有免費額度）
2. Supabase 後台 → **Authentication** → **Emails** → **SMTP Settings** → 開啟 **Enable Custom SMTP**，填入資料。寄件者建議用 `noreply@公司網域`。
3. 同一頁 **Templates** → **Magic Link**，在內文加入驗證碼，例如：
   ```
   <p>你的登入驗證碼：<b>{{ .Token }}</b></p>
   <p>或點這裡登入：<a href="{{ .ConfirmationURL }}">登入會議助手</a></p>
   ```
   公司的郵件掃毒有時會先「點開」信裡的連結讓它失效，驗證碼可以避開這個問題。
4. **Authentication** → **Rate Limits**，視公司人數調高每小時寄信上限（例如 100）。

## 步驟 4：設定 Google 登入（你自己測試用）

1. 到 <https://console.cloud.google.com> → 建立專案 → **APIs & Services** → **OAuth consent screen**：
   User type 選 External（若公司用 Google Workspace 可選 Internal），填好應用程式名稱；測試階段把自己的 Gmail 加到 Test users。
2. **Credentials** → **Create credentials** → **OAuth client ID** → Application type 選 **Web application**。
3. **Authorized redirect URIs** 填：`https://你的專案代碼.supabase.co/auth/v1/callback`
   （專案代碼在 Supabase 後台網址或 Project Settings 可以看到）
4. 複製 Client ID、Client secret → Supabase **Authentication** → **Sign In / Providers** → **Google** → 開啟並貼上 → Save。

不需要 Google 登入時，把 `index.html` 裡的 `ENABLE_GOOGLE` 改成 `false`。

## 步驟 5：把 Supabase 資訊填入網頁

1. Supabase 後台 → **Project Settings** → **API Keys**（或首頁 **Connect**），複製：
   - Project URL（`https://xxxx.supabase.co`）
   - **anon** 或 **publishable** key
2. 用文字編輯器打開 `index.html`，搜尋 `CONFIG`，填入：
   ```js
   SUPABASE_URL:'https://xxxx.supabase.co',
   SUPABASE_KEY:'貼上 anon 或 publishable key',
   COMPANY_DOMAIN:'yourcompany.com.tw',
   ```
   ⚠️ 只能貼 anon / publishable key。**絕對不要**貼 `service_role` 或 `secret` key，那把金鑰可以繞過所有權限。

## 步驟 6：發布到 GitHub Pages

1. 到 <https://github.com> → **New repository**，名稱例如 `meeting-assistant`，選 **Public**（GitHub 免費版的 Pages 需要公開 repo）。
   公開的只有程式碼，裡面沒有任何密碼；資料都在 Supabase，要登入且符合權限才讀得到。
2. 按 **uploading an existing file**，上傳 `index.html`（`supabase` 資料夾可一併上傳當備份，裡面沒有機密）。
3. repo → **Settings** → **Pages** → Source 選 **Deploy from a branch**，Branch 選 `main`、資料夾 `/ (root)` → Save。
4. 約 1–2 分鐘後，網址會是：`https://你的帳號.github.io/meeting-assistant/`

## 步驟 7：設定登入後的回傳網址

Supabase 後台 → **Authentication** → **URL Configuration**：
- **Site URL**：`https://你的帳號.github.io/meeting-assistant/`
- **Redirect URLs**：加入同一個網址

## 步驟 8：第一次使用

1. 打開網址，用你的 Google 帳號登入 → 你會是管理者。
2. 左側 **權限與設定** → 建立部門（或按「載入示範專案」先試用）。
3. 請同事打開同一個網址，按「註冊」填姓名、公司 Email、密碼。之後都用 Email＋密碼登入。
4. 同事註冊後會出現在「權限與設定 → 待核准」，確認身分後替他們設定**角色**與**部門**即可開通。
5. 設定好寄信伺服器並開啟 Email 驗證後，可勾選「公司網域註冊後自動開通」，公司網域的同事就不需逐一核准。

---

## 備份到公司 NAS（建議每週一次）

Supabase 免費版**沒有自動備份**，建議定期匯出到 NAS：

1. 在 NAS 或一台常開的電腦安裝 [Supabase CLI](https://supabase.com/docs/guides/cli)。
2. Supabase 後台 → **Connect** → 複製 Session pooler 的連線字串（含資料庫密碼）。
3. 執行：
   ```bash
   supabase db dump --db-url "連線字串" -f schema.sql
   supabase db dump --db-url "連線字串" --data-only -f data-$(date +%F).sql
   ```
4. Synology 可用「控制台 → 任務排程表」每週自動執行，檔案存到 NAS 共用資料夾。連線字串含密碼，請放在只有管理者能讀的位置。

## 免費版注意事項

- 專案**連續 7 天幾乎沒人使用會被暫停**（會先寄警告信）。試行期間每天有人用就不會發生；正式上線建議升級 Pro（每月 25 美元起，含每日備份、不會暫停）。
- 資料庫 0.5 GB，純文字的任務與專案資料夠用很久。

---

## （選用）開啟 AI 功能：多模型串接

網站支援 **Claude、ChatGPT（OpenAI）、Gemini、Grok（xAI）、MiniMax**，以及任何 **OpenAI 相容服務**（DeepSeek、OpenRouter、Groq…）。可以只接一家，也可以多家並用、依用途分配。

1. 部署 AI 函式（見下方「部署 AI 函式」）。
2. 到要用的 AI 網站申請 API 金鑰，在 Supabase **Edge Functions → Secrets** 新增對應名稱：

   | AI | Secret 名稱 | 申請金鑰 |
   |---|---|---|
   | Claude | `ANTHROPIC_API_KEY` | console.anthropic.com |
   | ChatGPT | `OPENAI_API_KEY` | platform.openai.com/api-keys |
   | Gemini | `GEMINI_API_KEY` | aistudio.google.com/apikey |
   | Grok | `XAI_API_KEY` | console.x.ai |
   | MiniMax | `MINIMAX_API_KEY` | platform.minimax.io |
   | 自訂服務 | `CUSTOM_AI_API_KEY` | 該服務後台（網址在網站上填） |

3. 網站 **權限與設定 → AI 模型**：
   - 每家顯示「已連接／未設定金鑰」，按「載入模型」取得該家可用模型清單，按「測試連線」確認。
   - **用途分配**：會議分析、逐字稿校正、AI 分析、Email 潤飾各自選供應商與模型；沒選的用途預設使用 Claude。
   - **備援**：指定的模型失敗（額度用完、服務中斷）時，自動改用備援模型。
4. 勾選「顯示 AI 工具」→ 儲存。

金鑰只存在 Supabase 後端，不會出現在 GitHub 或使用者的瀏覽器；網站只看得到「有沒有設定」。函式會先確認登入者身分，只有管理者能看金鑰狀態與測試，部門分析只開放管理者與部門主管。
會議錄音使用瀏覽器內建語音辨識（Chrome / Edge），不額外收費。

---

## AI 會議記錄

1. **會議系列**：到「會議記錄 → 新增會議系列」，設定部門、頻率、會議背景、固定與會者，以及專有名詞表（分店、人名、產品…，可填「常被誤寫成」的寫法）。
2. **開會**：在系列卡片按「開始這次會議」，用 Chrome／Edge 即時錄音（常見誤寫會即時改正），或匯入逐字稿。
3. **校正**：「名詞自動替換」立即改正誤寫；「AI 校正逐字稿」依名詞表與背景修正錯字（需部署 AI 函式）。
4. **分析與確認**：AI 產生摘要、決議、風險與待辦，並比對系列中未完成的任務：
   - 新議題 → 建立任務；會議中沒指定負責人時，先指派給部門主管並標記「待分配」。
   - 重複提出的議題 → 記錄在原任務上（任務顯示「再提 N 次」並自動留言，會議記錄列出延續議題）。
5. **權限**：部門主管／管理者可直接確認；一般成員記錄的會議會存成草稿，由主管確認後才建立任務。
6. **追蹤清單**：系列頁可一鍵產生「下次會議追蹤事項」，複製或寄給與會者。

### 部署 AI 函式（Supabase 後台，不需安裝工具）
1. **Edge Functions → Deploy a new function → Via Editor**，名稱填 `ai`，貼上 `supabase/functions/ai/index.ts` 全部內容 → Deploy。
2. **Edge Functions → Secrets**，新增要用的 AI 金鑰（名稱見上方表格）。
   更新版本時，在函式頁 **Code** 分頁貼上新內容 → Deploy；並到 SQL Editor 執行 `supabase/migrations/004_ai_providers.sql`（只需一次）。
3. 沒有部署時，網站會自動改用「名詞替換＋規則擷取＋相似度比對」，功能仍可使用，只是準確度較低。

---

## 會議錄音（優化版）與 Plaud 匯入

**錄音**：按「開始錄音」後完整錄下聲音（不再依賴瀏覽器語音辨識，不會因安靜或網路中斷而漏掉），每 4 分鐘切一段並送到語音轉文字服務，附上系列的專有名詞與與會者名單提高準確度，結果依序接到逐字稿。每 10 秒把錄音存進這台裝置，當機或誤關頁面後重新打開會議記錄，可「接回並轉錄」。畫面顯示錄音時間與收音音量，超過 25 秒沒聲音會提醒。

- 需要語音轉文字服務：在 Supabase Secrets 新增 `OPENAI_API_KEY`（預設 gpt-4o-mini-transcribe）或 `GROQ_API_KEY`（預設 whisper-large-v3-turbo），並在「權限與設定 → AI 模型 → 語音轉文字」選擇。
- 尚未設定時，自動改用瀏覽器即時辨識當備援，錄音仍保留，設定後按「重新轉錄」即可。
- 「上傳錄音檔」：手機錄音或 Plaud 匯出的 MP3／WAV 也能轉錄（大檔案會在瀏覽器切段）。

**匯入會議內容**（任何錄音筆或 AI 工具：Plaud、其他錄音筆 App、Teams／Zoom 摘要、ChatGPT 整理等）：會議記錄按「匯入會議內容」，貼上或選擇檔案（TXT、Markdown、DOCX、SRT、VTT，可多選）。

- **自動判斷**（預設）：內容有「重點／待辦事項／決議」等整理結構 → **直接建立待辦**（不花 AI，幾秒完成，支援條列、勾選框、表格，自動抓負責人、期限、優先）；只有逐字稿 → **AI 完整分析**。
- 也可以手動選「直接建立待辦」或「AI 完整分析」。直接建立的結果上方有「AI 完整分析」按鈕，可讓 AI 對照完整內容檢查遺漏。
- 直接貼在逐字稿欄位也行：按「直接取出待辦」或「AI 完整分析」。
- 兩種方式都會比對既有任務與過去討論，重複的議題標為「延續既有議題」。

## 任務附件

需執行 `supabase/migrations/008_task_files.sql`（會建立私有 Storage bucket「attachments」）。

- 任務詳情可上傳圖片或檔案：按「上傳圖片或檔案」、拖曳到附件區，或直接貼上截圖。
- **上傳前在瀏覽器壓縮**：圖片長邊縮到 1920px 並轉 WebP（通常省 70–90%）；txt、csv、json 等文字檔以 gzip 儲存，下載時自動解壓；PDF、Office、zip 已是壓縮格式，直接儲存。
- 限制：原始檔 25 MB、壓縮後 10 MB、每個任務 30 個附件；只接受常見圖片、PDF、Office、CSV、文字與 zip（不接受 svg、html、執行檔）。
- 權限：看得到任務的人才看得到附件；上傳者本人、任務管理者與管理者可刪除；刪除會記入稽核紀錄。
- 用量：「權限與設定 → 資料」顯示附件數、實際使用空間與壓縮省下的比例（免費方案 1 GB）。

## 任務狀態與分組檢視（參考 Asana／Jira／ClickUp）

- **狀態**是任務本身的欄位：未開始 → 進行中 → 待審核 → 已完成，與勾選完成、進度條自動同步（migration `009_task_status.sql` 的 trigger 也會在資料庫端同步）。
- **區段**改回用途：專案階段或分類（例如「規劃／執行／收尾」），不再拿來表示狀態。
- 清單與看板上方可切換「分組」：狀態／區段／負責人／截止日／優先度；另有「只看我的」、「顯示已完成」。分組設定會記在瀏覽器。
- 在某個分組底下快速新增，任務會自動帶入該分組的值（例如在「待審核」下新增就是待審核）；看板拖曳到另一欄也會改成那一欄的值。
- 舊專案若區段名稱是「待辦／進行中／審核中／已完成」，會出現「一鍵整理區段」提示：把區段合併為「任務」並保留各任務的狀態。

## 管理者直接新增帳號、重設密碼

- 「權限與設定 → 使用者 → 新增帳號」：填 Email、姓名、職稱、部門與角色後建立。系統產生一組臨時密碼（只顯示一次），可複製或開啟通知信交給同仁。
- 同仁第一次登入會被要求先設定自己的密碼。
- 編輯成員視窗有「重設密碼」：公司尚未設定寄信伺服器、忘記密碼信寄不出去時，由管理者重設並給新的臨時密碼。
- 需要部署 Edge Function `admin-users`（`supabase/functions/admin-users/index.ts`），只有管理者能呼叫；服務金鑰只存在 Supabase 環境變數。

## 系統管理員（在管理者之上）

| 角色 | 可以做的事 |
|---|---|
| 系統管理員 | 管理者的全部權限，另外**只有系統管理員**可以：修改「角色與權限」、「登入與模組」、「AI 模型」、「資料」；任命或撤銷管理者／系統管理員；編輯、停用、重設密碼或移除管理者帳號 |
| 管理者 | 看全公司資料；新增帳號、核准與管理一般成員、部門、專案與任務；上述重要設定只能檢視 |
| 一般成員 | 依部門角色決定權限 |

- 規則由資料庫強制執行（`011_superadmin.sql`），不是只有畫面隱藏。
- 系統至少要保留一位有效的系統管理員，無法把最後一位降級、停用或刪除。
- 執行 migration 時，「管理者 Email」名單中的管理者會自動成為第一位系統管理員。

## 通知、審核、會前議程、行事曆與健康報告

- **通知中心**（右上角鈴鐺）：被指派、被 @提到、負責的任務有新留言、有任務請你審核、你送審的任務通過或被退回，都會即時通知。上方「需要注意」列出逾期、今天／明天到期、等我審核。通知由資料庫觸發器產生（`013_notifications_review.sql`），每人只看得到自己的。
- **@提及**：留言輸入 `@` 會跳出同事名單；只會通知看得到該任務的人。
- **審核流程**：狀態改成「待審核」或拖到待審核欄時，指定審核人並可附說明；審核人可「通過」（任務完成）或「退回」（附原因）。首頁有「等我審核」。
- **會前議程**：會議系列的「會前議程」整理上次會議回顧、優先討論（逾期、重複提出、待審核、一週以上無進度）與其他追蹤事項，可直接開始會議、複製或寄送。
- **行事曆**：專案與「我的任務」都可切換月曆檢視；手機改成逐日清單。
- **里程碑**：任務「類型」可設為里程碑，在時程上以 ◆ 標示。
- **成員工作量**與**每週健康報告**（部門報表）：逾期、可能延誤、一週以上沒更新、工作量偏高、反覆提出的議題；可一鍵請 AI 摘要並提出建議（只送統計與清單標題）。

## 跨部門會議與需求驗收（v1.17，`014_cross_dept.sql`）

適用於工總會議這類「主辦單位召開、各事業部與後勤部門出席」的會議，以及事業部直接向後勤部門提出需求。

- **部門類型**：權限與設定 → 部門，把各部門設為「事業單位」或「後勤單位」。
- **跨部門會議**：會議系列（或單次會議）的「部門」選主辦單位（例如工總單位），再勾選「出席部門」。出席部門看得到這個系列的會議記錄。
- **待辦的執行單位與需求單位**：AI 分析跨部門會議時，會判斷每項待辦由哪個部門執行、哪個部門提出需求，確認前可以手動修改。任務預設交給**執行單位主管**，主辦單位也會一直追蹤。
- **驗收**：需求單位與執行單位不同時，執行單位標完成會自動改成「待驗收」，由**需求單位主管（驗收人）**按「驗收通過」或「退回」（要填原因）。這條規則由資料庫強制執行，執行單位無法自行結案，也不能自己拿掉需求單位或更換驗收人。
- **自動驗收**：需求單位超過設定天數（預設 3 天，在「登入與模組」修改，填 0 代表不自動結案）沒有回應，系統自動結案並通知雙方。
  - 建議到 Supabase → Database → Extensions 啟用 **pg_cron**，再執行一次 `014_cross_dept.sql`，每天台灣時間 09:10 自動執行。
  - 沒有啟用 pg_cron 時，管理者每次開啟網站也會執行一次。
- **跨部門需求頁**（左側選單）：待我驗收、我部門提出的需求、交給我部門處理、需求矩陣（需求單位 × 執行單位）、各執行單位負荷，也可以直接「提出需求」。
- 這次也修正：部門外的人被指定為審核人時，原本看不到也無法通過該任務；現在審核與驗收一律透過資料庫函式 `review_task` 處理。

## 資安與擴容

詳見 [SECURITY.md](SECURITY.md)。需執行 `supabase/migrations/007_security_scale.sql`。重點：CSP＋SRI 防注入、AI 函式來源白名單與限流、稽核紀錄（權限與設定 → 稽核紀錄）、分頁讀取、逐字稿延遲載入、即時增量更新、RLS 效能最佳化、NAS 每日備份腳本。

**修改 index.html 的程式後，請執行 `python3 tools/csp.py`**，否則瀏覽器會擋下網站程式。

## AI token 節省與用量控管

需執行 `supabase/migrations/006_ai_usage.sql`。

- **固定指示放在 system 並放最前面**：每次呼叫相同，可命中各家的提示快取（Grok 另送 `x-grok-conv-id`、Claude 標記 `cache_control`），重複部分以較低價格計費。
- **輸入精簡**：去除語助詞、口吃重複與重複行；名詞表只送逐字稿裡有出現的；成員只送該部門與與會者；既有任務只送最相關的 25 筆，並用 #1、#2 短代號取代長 id；AI 分析的資料改用表格文字（欄位名稱只寫一次），已完成任務只給統計。
- **輸出精簡**：逐字稿校正只回傳「修正清單」再由網站套用，不再回傳整份逐字稿；需要 JSON 的用途開啟 JSON 模式。
- **上限與限制**：每個用途有輸入長度上限、可調的輸出上限與推理強度；可設定全公司每月 token、每人每天次數、每人每月 token 上限。
- **用量報表**：「權限與設定 → AI 模型 → 本月用量」顯示各模型的輸入、快取命中、輸出、推理 token。
- 同樣的請求 30 分鐘內直接使用上次結果，不重複計費。

## 權限與帳號（參考 Redmine）

- **使用者資料**：每位成員有「顯示名稱（真實姓名）」、「帳號」（英文小寫，可用來登入）、Email、職稱、電話。成員可在左下角「我的帳號」自行修改，管理者可在「權限與設定 → 成員」修改任何人。
- **登入**：可輸入帳號或 Email ＋ 密碼。
- **停用帳號**：管理者可停用離職或暫停的帳號，停用後無法登入、也看不到任何資料（保留歷史紀錄）。
- **角色與權限**：在「權限與設定 → 角色與權限」勾選每個角色可以做的事，可新增自訂角色（例如專案經理、店長）。預設角色：部門主管（全部權限）、成員（檢視＋記錄會議草稿）、檢視者（唯讀）。
- **部門與角色**：一個人可屬於多個部門，在每個部門指定不同角色，權限依該部門的角色計算；系統管理者不受角色限制。
- 所有權限同時由資料庫規則（RLS）強制執行。需先執行 `supabase/migrations/005_roles_permissions.sql`。

## 常見問題

| 狀況 | 解法 |
|---|---|
| 同事收不到登入信，或出現 `Email address not authorized` | 尚未完成步驟 3（自訂 SMTP） |
| 登入後一直顯示「等待核准」 | Email 網域和 `setup.sql` 設定的不同；到「權限與設定 → 待核准」開通，或修改公司網域設定 |
| Google 登入後跳到錯誤頁 | 檢查步驟 4 的 redirect URI 與步驟 7 的網址是否完全一致（含結尾 `/`） |
| 點登入連結顯示失效 | 連結被郵件掃毒先點過，改輸入信中的驗證碼（步驟 3-3） |
| 「寄信太頻繁」 | 同一個 Email 60 秒內只能寄一次；或調高 Rate Limits |
| 改了 `index.html` 網站沒更新 | 等 1–2 分鐘，再按 Ctrl+Shift+R 強制重新整理 |
| 登入後跳出「permission denied」 | 資料表沒有開放給已登入使用者，在 SQL Editor 執行 `setup.sql` 中「開放資料表給已登入的使用者」那段 grant 指令 |
| 在執行 SQL 前就先登入過，結果不是管理者 | 在 SQL Editor 執行：`update public.profiles set role='admin' where email='你的Email';` |
