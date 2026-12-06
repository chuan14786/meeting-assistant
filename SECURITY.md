# 會議助手｜資安與擴容架構

## 架構

```
瀏覽器（GitHub Pages：index.html，靜態檔）
  │  只持有 publishable key（公開金鑰），所有權限由資料庫判斷
  ├─► Supabase Auth（帳號密碼登入、JWT）
  ├─► Supabase Postgres（RLS 列級權限：每一筆資料都檢查角色權限）
  ├─► Supabase Realtime（只推送使用者有權限看的資料變動）
  └─► Edge Function「ai」（驗證身分 → 檢查權限與額度 → 呼叫 AI；金鑰只在這裡）
            └─► Claude／ChatGPT／Gemini／Grok／MiniMax
```

## 已實作的防護

| 項目 | 做法 |
|---|---|
| 權限 | 所有資料表啟用 RLS；角色細項權限在資料庫強制執行，改網頁程式也拿不到權限外的資料 |
| 帳號 | 新帳號預設待核准；可停用帳號（立即失去所有權限）；本人只能改自己的顯示資料 |
| 金鑰 | AI 金鑰只存在 Edge Function Secrets；網站與 GitHub 只有公開金鑰 |
| 注入攻擊 | 所有輸出都經過跳脫；CSP 只允許執行指定雜湊的程式與固定版本的 supabase-js（SRI 驗證） |
| AI 函式 | 只接受公司網站來源（CORS 白名單）；每人每分鐘 10 次限流；每日／每月用量上限；輸入長度上限 |
| 稽核 | 權限、角色、成員、部門、設定的變更與資料刪除自動記錄，任何人都無法修改或刪除紀錄 |
| 用量 | AI 用量只能由伺服器寫入，使用者無法竄改 |

## 擴容設計

- **分頁讀取**：突破 Supabase 單次 1000 筆的上限，資料多時分批取完。
- **逐字稿延遲載入**：會議清單不含逐字稿，開啟會議時才讀取（逐字稿通常佔資料量最大宗）。
- **即時增量更新**：別人修改任務時只更新那一筆，不再每次整份重新讀取；權限相關變動才整份重讀。
- **RLS 效能**：讀取政策的權限判斷每次查詢只算一次，不會逐列重算。
- **索引**：任務、會議、專案、留言的常用查詢都有索引。

### 容量參考（Supabase 免費方案）

| 項目 | 免費上限 | 估計可支撐 |
|---|---|---|
| 資料庫 | 500 MB | 約 20 萬筆任務＋5,000 場含逐字稿的會議 |
| 每月活躍使用者 | 50,000 | 全公司綽綽有餘 |
| Realtime 同時連線 | 200 | 約 200 人同時開著網站 |
| Edge Function 呼叫 | 每月 50 萬次 | AI 呼叫遠低於此 |

免費方案的專案**一週沒有使用會被暫停**，正式上線建議升級 Pro（每月 25 美元），同時取得每日自動備份。

## 需要管理者在 Supabase 後台設定的項目

這些是帳號層級的安全設定，需由管理者自行決定與操作：

1. **Authentication → Providers → Email**：密碼最短長度設為 10 以上，並要求包含大小寫與數字。
2. **Authentication → URL Configuration**：Site URL 與 Redirect URLs 只保留 `https://chuan14786.github.io/meeting-assistant/`。
3. **Authentication → Rate Limits**：確認登入、註冊的頻率限制已開啟（預設已開）。
4. **寄信伺服器（SMTP）**：設定公司寄信伺服器後開啟「Confirm email」，再考慮開啟「公司網域自動開通」。
5. **Pro 方案**：開啟 Leaked Password Protection（擋下外洩過的密碼）與 Point-in-Time Recovery。
6. **管理者帳號**：使用長密碼、不與其他網站共用。

## 備份

- `tools/backup_to_nas.sh`：每天把資料庫備份到公司 NAS，保留 30 天（說明在檔案開頭）。
- 不要把備份放到 GitHub：儲存庫是公開的。

## 維護

- 修改 `index.html` 的程式後，執行 `python3 tools/csp.py` 更新 CSP 雜湊，否則網站程式會被瀏覽器擋下。
- 資料庫變更依序執行 `supabase/migrations/` 下的檔案，每個檔案都可以重複執行。
