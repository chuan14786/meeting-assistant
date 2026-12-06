#!/bin/sh
# =============================================================
# 會議助手｜每日備份 Supabase 資料庫到公司 NAS
#
# 為什麼放在 NAS 而不是 GitHub：GitHub 儲存庫是公開的，備份檔放在那裡任何人都能下載。
#
# 用法（Synology「任務排程器」→ 使用者定義的指令碼，每天凌晨執行）：
#   SUPABASE_DB_URL='postgresql://...（Supabase → Connect → Session pooler 連線字串）' \
#   sh /volume1/scripts/backup_to_nas.sh /volume1/backup/meeting-assistant
#
# 需求：NAS 已安裝 Container Manager（Docker）。資料庫密碼只放在排程設定的環境變數，不要寫進這個檔案。
# 保留最近 30 天的備份。
# =============================================================
set -eu
DEST="${1:-/volume1/backup/meeting-assistant}"
KEEP_DAYS="${KEEP_DAYS:-30}"
: "${SUPABASE_DB_URL:?請設定 SUPABASE_DB_URL 環境變數}"

mkdir -p "$DEST"
STAMP="$(date +%Y%m%d-%H%M)"
OUT="$DEST/meeting-assistant-$STAMP.sql.gz"

# 只備份 public（業務資料）與 auth.users（帳號）；不含密碼雜湊以外的 Supabase 內部資料
docker run --rm -e PGURL="$SUPABASE_DB_URL" postgres:17-alpine \
  sh -c 'pg_dump "$PGURL" --no-owner --no-privileges --schema=public --format=plain && pg_dump "$PGURL" --no-owner --no-privileges --data-only --table=auth.users --format=plain' \
  | gzip -9 > "$OUT.tmp"

# 檢查備份不是空的
if [ "$(gzip -dc "$OUT.tmp" | head -c 1000 | wc -c)" -lt 500 ]; then
  rm -f "$OUT.tmp"; echo "備份失敗：內容為空" >&2; exit 1
fi
mv "$OUT.tmp" "$OUT"
chmod 600 "$OUT"
find "$DEST" -name 'meeting-assistant-*.sql.gz' -mtime +"$KEEP_DAYS" -delete
echo "備份完成：$OUT（$(du -h "$OUT" | cut -f1)）"
