# Smart Video Downloader

適用於 Windows 10／11 的 yt-dlp 圖形下載工具，以 PowerShell WinForms 製作。支援 YouTube、X/Twitter、PornHub、Eporner，以及 yt-dlp 能解析的其他網站。

> 請只下載你有權保存的內容，並遵守網站條款、著作權和所在地法律。

## 主要功能

- yt-dlp 原生下載，不整合 aria2。
- 多條網址排隊及同時下載。
- 即時顯示百分比、速度、ETA 和 HLS 分段進度。
- 有效的中途停止、暫停及斷點繼續。
- YouTube 提供 720p、1080p、最高畫質三種選擇。
- Mac 兼容模式：優先選擇 H.264 視訊與 AAC 音訊，合併為 MP4 並加入 faststart。
- 封面自動轉換為 JPG，避免裝置不支援 WebP。
- 下載完成後使用 ffprobe 驗證影片串流和時長。
- X/Twitter 支援 Netscape Cookies、Chrome impersonation，遇到部分 curl/TLS 錯誤時自動回退普通模式重試一次。
- UTF-8 日誌，正常顯示中文、韓文及其他 Unicode 標題。
- 日誌即時寫入；成功任務不會留下空白 `.error.log`。

## 系統需求

- Windows 10 或 Windows 11
- Windows PowerShell 5.1 或更新版本
- [yt-dlp](https://github.com/yt-dlp/yt-dlp/releases/latest)
- [FFmpeg](https://ffmpeg.org/download.html)，需要 `ffmpeg.exe` 和 `ffprobe.exe`
- 部分新版 YouTube 解析功能可能需要 Deno；請參考 yt-dlp 的最新說明

建議把以下檔案放在本專案資料夾，也可以加入 Windows `PATH`：

```text
yt-dlp.exe
ffmpeg.exe
ffprobe.exe
```

第三方執行檔不會提交到本儲存庫，請只從官方來源下載。

## 啟動方式

推薦雙擊：

```text
雙擊啟動 Smart Downloader.vbs
```

也可以雙擊：

```text
1啟動 Smart Downloader.bat
```

或在 PowerShell 執行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\SmartVideoDownloader.ps1
```

## 基本使用

1. 每行貼上一條影片網址。
2. 如需代理，勾選「使用代理」並輸入完整地址；預設示例為 `socks5://127.0.0.1:7898`。
3. 需要登入的網站可在程式旁放置 `cookies.txt`；不需要時可清空 Cookies 欄位。
4. YouTube 可選擇 720p、1080p 或最高畫質。
5. 如需在 Mac、iPhone、iPad 或 QuickTime 播放，保留「Mac 兼容（H.264 + AAC）」勾選。
6. 選擇下載封面時，WebP 封面會轉成 JPG。
7. 點擊「開始下載」，任務列表會即時顯示進度、速度和 ETA。

程式預設下載位置：

```text
D:\下载
```

若電腦沒有 D 槽，會使用專案旁的 `downloads` 資料夾。日誌位於專案旁的 `logs` 資料夾。

## Cookies 安全

X/Twitter 或需要登入的網站，請從已登入的瀏覽器匯出 Netscape 格式 Cookies。不要手動拼接 `auth_token` 或 `ct0`，也不要混用不同帳號的 Cookies。

`cookies.txt` 已加入 `.gitignore`，請勿把 Cookies、Token、影片或日誌提交到公開儲存庫。如果 Cookies 曾經公開，應立即在網站登出所有工作階段並重新登入。

## 代理說明

代理速度取決於網站 CDN、出口地區和節點品質。某個節點適合 X/Twitter，不代表同樣適合 YouTube、PornHub 或 Eporner。遇到速度突然下降或 TLS 錯誤時，先更換代理節點再測試。

支援的代理格式包括：

```text
http://HOST:PORT
https://HOST:PORT
socks5://HOST:PORT
```

## 日誌與故障排查

- 下載期間可以選擇任務後按「開啟記錄」。
- `.log` 保存完整下載過程；只有出現 stderr 時才會建立 `.error.log`。
- 單次 `TLS connect error`、`EOF occurred in violation of protocol` 或 fragment retry 後仍完成100%，通常是可恢復的網絡抖動。
- X/Twitter 顯示 `No video could be found in this tweet` 時，先重新匯出登入帳號的 Netscape Cookies。
- 若 YouTube 下載後 QuickTime 無法播放，請啟用 Mac 兼容模式再下載。
- 網站解析規則經常變動，出現新的 extractor 錯誤時先更新 yt-dlp。

更新 yt-dlp：

```powershell
.\yt-dlp.exe -U
```

## 專案檔案

```text
SmartVideoDownloader.ps1          圖形介面主程式
SmartDownloader-CLI.bat           簡易命令列備用入口
雙擊啟動 Smart Downloader.vbs     無黑色命令視窗的推薦啟動器
1啟動 Smart Downloader.bat        PowerShell 啟動器
使用說明.txt                      簡短離線說明
```

本儲存庫不包含下載影片、Cookies、日誌或第三方二進位檔。
