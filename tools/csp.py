#!/usr/bin/env python3
"""更新 index.html 的 Content-Security-Policy。

網站只允許執行「這一份」內嵌程式（以 SHA-256 雜湊鎖定）與 jsDelivr 上固定版本的 supabase-js（另有 SRI 驗證），
所以就算有人設法注入 <script>，瀏覽器也會拒絕執行。每次修改 index.html 的程式後都要執行一次：

    python3 tools/csp.py
"""
import base64, hashlib, re, sys, pathlib

p = pathlib.Path(__file__).resolve().parent.parent / "index.html"
s = p.read_text(encoding="utf-8")
m = re.search(r"<script>(.*?)</script>", s, re.S)
if not m:
    sys.exit("找不到內嵌程式")
digest = base64.b64encode(hashlib.sha256(m.group(1).encode("utf-8")).digest()).decode()
url = re.search(r"SUPABASE_URL:'(https://[^']+)'", s)
host = url.group(1).rstrip("/") if url else "https://*.supabase.co"
ws = host.replace("https://", "wss://")
csp = "; ".join([
    "default-src 'self'",
    f"script-src 'self' https://cdn.jsdelivr.net 'sha256-{digest}'",
    "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
    "font-src 'self' https://fonts.gstatic.com",
    f"connect-src 'self' {host} {ws}",
    f"img-src 'self' data: blob: {host}",
    "media-src 'self' blob:",
    "object-src 'none'",
    "frame-src blob:",  # PDF 預覽（附件下載後以 blob 顯示）
    "base-uri 'none'",
    "form-action 'self'",
    "upgrade-insecure-requests",
])
s2, n = re.subn(r'(<meta http-equiv="Content-Security-Policy" content=")[^"]*(">)', lambda x: x.group(1) + csp + x.group(2), s)
if n != 1:
    sys.exit("找不到 CSP meta 標籤")
if s2 != s:
    p.write_text(s2, encoding="utf-8")
print("CSP 已更新：sha256-" + digest)
