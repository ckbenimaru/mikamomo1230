Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

$Script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script:DownloadDir = if (Test-Path -LiteralPath "D:\") { "D:\下载" } else { Join-Path $Script:AppDir "downloads" }
$Script:LogDir = Join-Path $Script:AppDir "logs"
New-Item -ItemType Directory -Force -Path $Script:DownloadDir, $Script:LogDir | Out-Null

$Script:Jobs = New-Object System.Collections.ArrayList
$Script:Stopping = $false
$Script:Paused = $false
$Script:RunConfig = $null
$Script:ChromeImpersonationCache = @{}

function Get-YtDlpPath {
    $local = Join-Path $Script:AppDir "yt-dlp.exe"
    if (Test-Path $local) { return $local }

    $cmd = Get-Command "yt-dlp.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

function Get-FFmpegPath {
    $local = Join-Path $Script:AppDir "ffmpeg.exe"
    if (Test-Path -LiteralPath $local) { return $local }

    $cmd = Get-Command "ffmpeg.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

function Get-FFprobePath {
    $local = Join-Path $Script:AppDir "ffprobe.exe"
    if (Test-Path -LiteralPath $local) { return $local }

    $cmd = Get-Command "ffprobe.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

function Test-ChromeImpersonation([string]$YtDlpPath) {
    if (-not $YtDlpPath) { return $false }
    if ($Script:ChromeImpersonationCache.ContainsKey($YtDlpPath)) {
        return [bool]$Script:ChromeImpersonationCache[$YtDlpPath]
    }

    $available = $false
    try {
        $targets = @(& $YtDlpPath "--ignore-config" "--list-impersonate-targets" 2>$null)
        $available = ($LASTEXITCODE -eq 0 -and [bool]($targets | Where-Object { $_ -match "Chrome" } | Select-Object -First 1))
    } catch {
        $available = $false
    }
    $Script:ChromeImpersonationCache[$YtDlpPath] = $available
    return $available
}

function Quote-CmdArg([string]$Value) {
    return (Quote-WindowsArg $Value)
}

function Quote-WindowsArg([string]$Value) {
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    # Windows CreateProcess 需要將結尾反斜線加倍，否則它會吞掉結尾引號。
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Resolve-CookiePath([string]$Cookies) {
    if ([string]::IsNullOrWhiteSpace($Cookies)) { return "" }
    $cookiePath = $Cookies.Trim().Trim('"')
    if (-not [System.IO.Path]::IsPathRooted($cookiePath)) {
        $cookiePath = Join-Path $Script:AppDir $cookiePath
    }
    return $cookiePath
}

function Get-ValidatedProxy([string]$Proxy) {
    if ([string]::IsNullOrWhiteSpace($Proxy)) { return "" }
    $value = $Proxy.Trim()
    try {
        $uri = [System.Uri]$value
        if ($uri.Scheme -notin @("http", "https", "socks4", "socks5", "socks5h")) {
            throw "不支援的代理協議：$($uri.Scheme)"
        }
        if ([string]::IsNullOrWhiteSpace($uri.Host) -or $uri.Port -lt 1) {
            throw "代理必須包含主機與有效端口"
        }
    } catch {
        throw "代理格式錯誤。請使用 http://、https:// 或 socks5://HOST:PORT。原值：$value"
    }
    return $value
}

function Test-TwitterUrl([string]$Url) {
    return [bool]($Url -match '(?i)(?:^|//)(?:[\w-]+\.)?(x\.com|twitter\.com)/')
}

function Get-LogSummary([string]$LogPath) {
    if (-not $LogPath -or -not (Test-Path $LogPath)) { return "沒有找到記錄檔" }

    $lines = @(Get-Content -Path $LogPath -Tail 18 -ErrorAction SilentlyContinue)
    $important = @($lines | Where-Object {
        $_ -match "WARNING|ERROR|Error|failed|Failed|Unable|unsupported|HTTP Error|cookies|ffmpeg|proxy|timed out|certificate|Private video|Sign in|Retrying|Got error"
    })

    if ($important.Count -gt 0) {
        return (($important | Select-Object -Last 3) -join " | ")
    }

    if ($lines.Count -gt 0) {
        return (($lines | Select-Object -Last 3) -join " | ")
    }

    return "記錄檔是空的"
}

function Get-LogFatalError([string]$LogPath, [string]$ErrPath) {
    $allLines = @()
    foreach ($path in @($ErrPath, $LogPath)) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            $allLines += @(Get-Content -LiteralPath $path -Tail 100 -ErrorAction SilentlyContinue)
        }
    }
    return ($allLines | Where-Object {
        $_ -match '^\s*ERROR:' -or
        $_ -match '^\s*Traceback' -or
        $_ -match '^\s*Exception:' -or
        $_ -match '^\s*Unable to download' -or
        $_ -match 'Postprocessing:.*(?:ERROR|failed)'
    } | Select-Object -First 1)
}

function Get-LogWarnings([string]$LogPath, [string]$ErrPath) {
    $allLines = @()
    foreach ($path in @($ErrPath, $LogPath)) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            $allLines += @(Get-Content -LiteralPath $path -Tail 120 -ErrorAction SilentlyContinue)
        }
    }
    return @($allLines | Where-Object {
        $_ -match '^\s*WARNING:' -or
        $_ -match '^\[download\]\s+Got error:' -or
        $_ -match '^\[download\].*Retrying'
    } | Select-Object -Last 3)
}

function Test-TlsTransportError([string]$LogPath, [string]$ErrPath) {
    $allLines = @()
    foreach ($path in @($ErrPath, $LogPath)) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            $allLines += @(Get-Content -LiteralPath $path -Tail 120 -ErrorAction SilentlyContinue)
        }
    }
    return [bool]($allLines | Where-Object {
        $_ -match '(?i)curl:\s*\(35\)' -or
        $_ -match '(?i)TLS\s+connect\s+error' -or
        $_ -match '(?i)invalid\s+library' -or
        $_ -match '(?i)OPENSSL_internal' -or
        $_ -match '(?i)SSL.*(?:error|failed|violation)'
    } | Select-Object -First 1)
}

function Get-OutputPathFromLog([string]$LogPath, [string]$ErrPath, [string]$OutputDir, [datetime]$StartedAt) {
    if ($StartedAt -eq [datetime]::MinValue) { $StartedAt = Get-Date }
    $candidates = New-Object System.Collections.Generic.List[string]
    $allLines = @()
    foreach ($path in @($LogPath, $ErrPath)) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            $allLines += @(Get-Content -LiteralPath $path -Tail 160 -ErrorAction SilentlyContinue)
        }
    }
    if ($allLines.Count -gt 0) {
        $lines = $allLines
        foreach ($line in $lines) {
            if ($line -match '^\[Metadata\].*?to\s+"(?<path>.+?)"\s*$' -or
                $line -match '^\[Merger\].*?into\s+"(?<path>.+?)"\s*$' -or
                $line -match '^\[(?:VideoRemuxer|MoveFiles)\].*?to\s+"(?<path>.+?)"\s*$' -or
                $line -match '^\[download\]\s+Destination:\s+(?<path>.+?)\s*$' -or
                $line -match '^\[download\]\s+(?<path>[A-Za-z]:\\.+\.(?:mp4|m4v|mov|mkv|webm))\s+has already been downloaded' -or
                $line -match '^(?<path>[A-Za-z]:\\.+\.(?:mp4|m4v|mov|mkv|webm))\s*$') {
                $path = $Matches.path.Trim().Trim('"')
                if ($path -and -not [System.IO.Path]::IsPathRooted($path)) {
                    $path = Join-Path $OutputDir $path
                }
                [void]$candidates.Add($path)
            }
        }
    }

    for ($i = $candidates.Count - 1; $i -ge 0; $i--) {
        if (Test-Path -LiteralPath $candidates[$i] -PathType Leaf) {
            return (Get-Item -LiteralPath $candidates[$i]).FullName
        }
    }

    # 某些 yt-dlp 版本不輸出 after_move 路徑；只在日誌解析不到時使用最近修改檔案作後備。
    if ($OutputDir -and (Test-Path -LiteralPath $OutputDir -PathType Container)) {
        $recent = @(Get-ChildItem -LiteralPath $OutputDir -File -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Extension -match '^\.(mp4|m4v|mov|mkv|webm)$' -and
                $_.LastWriteTime -ge $StartedAt.AddMinutes(-1)
            } | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
        if ($recent.Count -gt 0) { return $recent[0].FullName }
    }
    return ""
}

function Test-MediaFile([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Valid = $false; Reason = "找不到最終影片檔案"; VideoCodec = ""; AudioCodec = ""; MacCompatible = $false }
    }
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $item -or $item.Length -lt 1024) {
        return [pscustomobject]@{ Valid = $false; Reason = "影片檔案不存在或大小異常"; VideoCodec = ""; AudioCodec = ""; MacCompatible = $false }
    }

    $ffprobe = Get-FFprobePath
    if (-not $ffprobe) {
        return [pscustomobject]@{ Valid = $true; Reason = "未找到 ffprobe，未能驗證編碼"; VideoCodec = ""; AudioCodec = ""; MacCompatible = $false; ProbeWarning = $true }
    }

    try {
        $jsonText = (& $ffprobe -v error -show_entries "format=duration:stream=codec_type,codec_name" -of json $Path 2>$null | Out-String).Trim()
        $probeExit = $LASTEXITCODE
        if ($probeExit -ne 0 -or [string]::IsNullOrWhiteSpace($jsonText)) {
            return [pscustomobject]@{ Valid = $false; Reason = "ffprobe 無法讀取影片容器"; VideoCodec = ""; AudioCodec = ""; MacCompatible = $false }
        }
        $info = $jsonText | ConvertFrom-Json
        $streams = @($info.streams)
        $video = @($streams | Where-Object { $_.codec_type -eq "video" } | Select-Object -First 1)
        $audio = @($streams | Where-Object { $_.codec_type -eq "audio" } | Select-Object -First 1)
        $duration = 0.0
        if ($info.format.duration) { $duration = [double]$info.format.duration }
        if ($video.Count -eq 0 -or $duration -le 0) {
            return [pscustomobject]@{ Valid = $false; Reason = "影片缺少有效影片串流或時長"; VideoCodec = ""; AudioCodec = ""; MacCompatible = $false }
        }
        $videoCodec = [string]$video[0].codec_name
        $audioCodec = if ($audio.Count -gt 0) { [string]$audio[0].codec_name } else { "" }
        $macCompatible = ($videoCodec -match '^(h264|avc1)$' -and $audioCodec -match '^(aac|mp4a)$')
        return [pscustomobject]@{ Valid = $true; Reason = ""; VideoCodec = $videoCodec; AudioCodec = $audioCodec; MacCompatible = $macCompatible; ProbeWarning = $false }
    } catch {
        return [pscustomobject]@{ Valid = $false; Reason = "ffprobe 驗證失敗：$($_.Exception.Message)"; VideoCodec = ""; AudioCodec = ""; MacCompatible = $false }
    }
}

function Get-JobLogLines($Job) {
    $memoryLines = @()
    if ($Job.LogLines) { $memoryLines += @($Job.LogLines.ToArray()) }
    # 新版 LogLines 已經是 stdout + stderr 的合併佇列；只有在沒有合併佇列
    # 時才退回 ErrLines，避免錯誤行排在最後而遮蔽最新進度行。
    if ($memoryLines.Count -eq 0 -and $Job.ErrLines) { $memoryLines += @($Job.ErrLines.ToArray()) }
    if ($memoryLines.Count -gt 0) {
        $escapePattern = [char]27 + '\[[0-9;?]*[ -/]*[@-~]'
        return @($memoryLines | ForEach-Object {
            ([string]$_ -replace $escapePattern, '').TrimEnd("`r")
        })
    }

    $allLines = @()
    foreach ($path in @($Job.LogPath, $Job.ErrPath)) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            $allLines += @(Get-Content -LiteralPath $path -Tail 120 -ErrorAction SilentlyContinue)
        }
    }
    $escapePattern = [char]27 + '\[[0-9;?]*[ -/]*[@-~]'
    return @($allLines | ForEach-Object {
        ([string]$_ -replace $escapePattern, '').TrimEnd("`r")
    })
}

function Update-JobProgress($Job) {
    if ((-not $Job.LogPath -or -not (Test-Path -LiteralPath $Job.LogPath)) -and
        (-not $Job.ErrPath -or -not (Test-Path -LiteralPath $Job.ErrPath))) { return $false }

    # yt-dlp 在非互動式 Windows 程序中可能把進度寫到 stdout 或 stderr，兩者都要讀。
    $lines = @(Get-JobLogLines $Job)
    $progressLines = @($lines | Where-Object { $_ -match '^\s*\[download\]\s+\d+(?:\.\d+)?%' })
    if ($progressLines.Count -eq 0) { return $false }

    $line = $progressLines[-1]
    $changed = $false

    if ($line -match '^\s*\[download\]\s+(?<percent>\d+(?:\.\d+)?)%') {
        # 兩個參數都明確使用 Double，避免 .NET 選到 Min(Int32,Int32) 而把 12.3% 截成 12%。
        $newProgress = [Math]::Min([double]100, [Math]::Max([double]0, [double]$Matches.percent))
        if ($Job.Progress -ne $newProgress) {
            $Job.Progress = $newProgress
            $changed = $true
        }
    }

    if ($line -match " at\s+(?<speed>.+?)\s+ETA\s+(?<eta>\S+)") {
        if ($Job.Speed -ne $Matches.speed.Trim()) {
            $Job.Speed = $Matches.speed.Trim()
            $changed = $true
        }
        if ($Job.Eta -ne $Matches.eta.Trim()) {
            $Job.Eta = $Matches.eta.Trim()
            $changed = $true
        }
    } elseif ($line -match " in\s+(?<time>\S+)\s+at\s+(?<speed>.+?)\s*$") {
        if ($Job.Progress -ne 100) {
            $Job.Progress = 100
            $changed = $true
        }
        if ($Job.Speed -ne $Matches.speed.Trim()) {
            $Job.Speed = $Matches.speed.Trim()
            $changed = $true
        }
        if ($Job.Eta -ne "完成") {
            $Job.Eta = "完成"
            $changed = $true
        }
    }

    if ($line -match "\(frag\s+(?<frag>\d+/\d+)\)") {
        if ($Job.Fragment -ne $Matches.frag) {
            $Job.Fragment = $Matches.frag
            $changed = $true
        }
    }

    return $changed
}

function New-DownloadArguments {
    param(
        [string]$Url,
        [string]$Proxy,
        [string]$Cookies,
        [string]$OutputDir,
        [int]$Fragments,
        [string]$Quality,
        [bool]$MacCompatible,
        [bool]$DownloadThumbnail,
        [string]$YtDlpPath,
        [bool]$UseImpersonate = $true
    )

    $args = New-Object System.Collections.Generic.List[string]
    # 使用程式內明確設定，避免使用者環境中的 yt-dlp.conf 偷偷注入外部下載器、代理或其他參數。
    $args.Add("--ignore-config")
    # 官方獨立版 yt-dlp.exe 在中文 Windows 重導向輸出時預設使用 GBK，
    # 會令 UTF-8 日誌中的中文／韓文標題變成亂碼；由 yt-dlp 源頭強制輸出 UTF-8。
    $args.Add("--encoding")
    $args.Add("utf-8")
    if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
        $args.Add("--proxy")
        $args.Add($Proxy.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($Cookies)) {
        $cookiePath = Resolve-CookiePath $Cookies
        $args.Add("--cookies")
        $args.Add($cookiePath)
    }
    # 同時支援 https://x.com、https://www.x.com 及不帶協議的網址。
    $isYouTube = $Url -match '(?i)(?:^|//)(?:[\w-]+\.)?(youtube\.com|youtu\.be)/'
    $isTwitter = Test-TwitterUrl $Url
    $format = if ($isYouTube -and $MacCompatible) {
        switch ($Quality) {
            "720p"  { "bv*[vcodec^=avc1][height<=720]+ba[acodec^=mp4a]/b[ext=mp4][vcodec^=avc1][height<=720]" }
            "1080p" { "bv*[vcodec^=avc1][height<=1080]+ba[acodec^=mp4a]/b[ext=mp4][vcodec^=avc1][height<=1080]" }
            default  { "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4][vcodec^=avc1]" }
        }
    } elseif ($isYouTube) {
        switch ($Quality) {
            "720p"  { "bv*[height<=720]+ba/b[height<=720]" }
            "1080p" { "bv*[height<=1080]+ba/b[height<=1080]" }
            default  { "bv*+ba/b" }
        }
    } else {
        "bv*+ba/b"
    }
    $args.Add("-f")
    $args.Add($format)
    $args.Add("--merge-output-format")
    $args.Add("mp4")
    if ($DownloadThumbnail) {
        $args.Add("--write-thumbnail")
        # YouTube 常提供 WebP 封面；統一轉為相容性較高的 JPEG/JPG。
        $args.Add("--convert-thumbnails")
        $args.Add("jpg")
    }
    $args.Add("--embed-metadata")
    $args.Add("--newline")
    $args.Add("--no-mtime")
    $args.Add("--no-playlist")
    $args.Add("--no-overwrites")
    $args.Add("--socket-timeout")
    $args.Add("30")
    $args.Add("--extractor-retries")
    $args.Add("3")
    $args.Add("--file-access-retries")
    $args.Add("3")
    $args.Add("--retry-sleep")
    $args.Add("exp=1:10")
    $args.Add("--print")
    $args.Add("after_move:filepath")
    # --print 會隱含啟用 quiet；若不明確關閉，yt-dlp 只會在完成時輸出最終路徑，
    # 主介面便只能由 0% 跳到 100%。強制顯示進度並每 0.5 秒輸出一次。
    $args.Add("--no-quiet")
    $args.Add("--progress")
    $args.Add("--progress-delta")
    $args.Add("0.5")
    if ($MacCompatible) {
        # 將 moov atom 放到檔案前端，提升 QuickTime、Safari 及行動裝置讀取兼容性。
        $args.Add("--postprocessor-args")
        $args.Add("Merger:-movflags +faststart")
    }
    $args.Add("--windows-filenames")
    if (-not $isYouTube) {
        $args.Add("--restrict-filenames")
    }
    $args.Add("--retries")
    $args.Add("10")
    $args.Add("--fragment-retries")
    $args.Add("10")
    if ($isTwitter -and $UseImpersonate -and (Test-ChromeImpersonation $YtDlpPath)) {
        # X GraphQL 經部分代理使用 Python SSL 時可能出現 EOF；
        # Chrome 指紋會改用 curl_cffi 傳輸，提高登入貼文與影片解析穩定性。
        $args.Add("--impersonate")
        $args.Add("chrome")
    }
    $args.Add("--concurrent-fragments")
    $args.Add([Math]::Max(1, $Fragments).ToString())
    $args.Add("-P")
    $args.Add($OutputDir)
    $args.Add("-o")
    if ($isYouTube) {
        # 保留 YouTube 原始標題及中文字；限制 UTF-8 位元組長度，避免 Windows 路徑過長。
        $args.Add("%(title).150B.%(ext)s")
    } else {
        $args.Add("%(title).80s-%(id)s.%(ext)s")
    }
    $args.Add($Url)

    $quoted = @()
    foreach ($arg in $args) { $quoted += (Quote-WindowsArg $arg) }
    return ($quoted -join " ")
}

function Get-ReadableLogPath($Job) {
    if ($Job.ErrPath -and (Test-Path $Job.ErrPath) -and ((Get-Item $Job.ErrPath).Length -gt 0)) {
        return $Job.ErrPath
    }
    return $Job.LogPath
}

function Update-Buttons {
    $runningCount = @($Script:Jobs | Where-Object { $_.Status -eq "下載中" }).Count
    $pendingCount = @($Script:Jobs | Where-Object { $_.Status -eq "等待中" }).Count
    $pausedCount = @($Script:Jobs | Where-Object { $_.Status -eq "已暫停" }).Count
    $btnStart.Enabled = ($runningCount -eq 0 -and $pendingCount -eq 0 -and $pausedCount -eq 0)
    $btnStop.Enabled = ($runningCount -gt 0 -or $pendingCount -gt 0 -or $pausedCount -gt 0)
    $btnPause.Enabled = ($runningCount -gt 0 -or $pausedCount -gt 0 -or ($Script:Paused -and $pendingCount -gt 0))
    $btnPause.Text = if ($Script:Paused) { "繼續下載" } else { "暫停全部" }
}

function Refresh-List {
    $selectedJob = if ($list.SelectedItems.Count -gt 0) { $list.SelectedItems[0].Tag } else { $null }
    $list.BeginUpdate()
    try {
        $list.Items.Clear()
        foreach ($job in $Script:Jobs) {
            $item = New-Object System.Windows.Forms.ListViewItem($job.Status)
            [void]$item.SubItems.Add($job.Url)
            [void]$item.SubItems.Add(("{0:N1}%" -f [double]$job.Progress))
            [void]$item.SubItems.Add($job.Speed)
            [void]$item.SubItems.Add($job.Eta)
            [void]$item.SubItems.Add($job.Fragment)
            [void]$item.SubItems.Add($job.Error)
            [void]$item.SubItems.Add($job.LogPath)
            $item.Tag = $job
            [void]$list.Items.Add($item)
            if ($selectedJob -and $job.Url -eq $selectedJob.Url -and $job.LogPath -eq $selectedJob.LogPath) {
                $item.Selected = $true
            }
        }
    } finally {
        $list.EndUpdate()
    }
    Update-Buttons
}

function Close-JobLogWriters($Job) {
    foreach ($writerName in @("LogWriter", "ErrWriter")) {
        $writer = $Job.$writerName
        if ($writer) {
            try {
                $writer.Flush()
                $writer.Dispose()
            } catch {}
            $Job.$writerName = $null
        }
    }
}

function Add-JobOutputLine($Job, [string]$Line, [bool]$IsError) {
    if ($null -eq $Line) { return }
    try { [void]$Job.LogLines.Enqueue($Line) } catch {}
    if ($IsError) {
        try { [void]$Job.ErrLines.Enqueue($Line) } catch {}
    }
    # .log 是完整合併記錄；.error.log 額外保留 stderr，方便定位警告及錯誤。
    try { $Job.LogWriter.WriteLine($Line) } catch {}
    if ($IsError) {
        # 成功下載通常沒有 stderr；延遲到第一條 stderr 才建立錯誤檔，
        # 避免每次任務都留下令人誤會的 0-byte .error.log。
        if (-not $Job.ErrWriter) {
            try {
                $errUtf8 = New-Object System.Text.UTF8Encoding($false)
                $Job.ErrWriter = New-Object System.IO.StreamWriter($Job.ErrPath, $false, $errUtf8)
                $Job.ErrWriter.AutoFlush = $true
            } catch {}
        }
        try { $Job.ErrWriter.WriteLine($Line) } catch {}
    }
}

function Drain-JobOutput($Job) {
    if (-not $Job.Process) { return }
    foreach ($stream in @(@("StdoutTask", $false, "StdoutEof"), @("StderrTask", $true, "StderrEof"))) {
        $taskName = [string]$stream[0]
        $isError = [bool]$stream[1]
        $eofName = [string]$stream[2]
        for ($i = 0; $i -lt 64; $i++) {
            $task = $Job.$taskName
            if (-not $task -or -not $task.IsCompleted) { break }
            $line = $null
            try { $line = $task.GetAwaiter().GetResult() } catch { $line = $null }
            if ($null -eq $line) {
                $Job.$taskName = $null
                $Job.$eofName = $true
                break
            }
            Add-JobOutputLine $Job ([string]$line) $isError
            try {
                if ($isError) {
                    $Job.$taskName = $Job.Process.StandardError.ReadLineAsync()
                } else {
                    $Job.$taskName = $Job.Process.StandardOutput.ReadLineAsync()
                }
            } catch {
                $Job.$taskName = $null
                $Job.$eofName = $true
                break
            }
        }
    }
}

function Start-NextDownloads {
    if ($Script:Stopping -or $Script:Paused) { return }

    if (-not $Script:RunConfig) { return }

    $yt = Get-YtDlpPath
    if (-not $yt) {
        $status.Text = "找不到 yt-dlp.exe"
        return
    }

    $max = [int]$numParallel.Value
    $running = @($Script:Jobs | Where-Object { $_.Status -eq "下載中" }).Count
    $slots = $max - $running
    if ($slots -le 0) { return }

    $pending = @($Script:Jobs | Where-Object { $_.Status -eq "等待中" } | Select-Object -First $slots)
    foreach ($job in $pending) {
        $job.Status = "下載中"
        $job.Error = ""
        $job.StartedAt = Get-Date
        $job.OutputPath = ""
        $logName = "{0:yyyyMMdd-HHmmss}-{1}.log" -f (Get-Date), ([Guid]::NewGuid().ToString("N").Substring(0, 8))
            $job.LogPath = Join-Path $Script:LogDir $logName
            $job.ErrPath = Join-Path $Script:LogDir ($logName -replace "\.log$", ".error.log")

        try {
            $arguments = New-DownloadArguments `
                -Url $job.Url `
                -Proxy $Script:RunConfig.Proxy `
                -Cookies $Script:RunConfig.Cookies `
                -OutputDir $Script:RunConfig.OutputDir `
                -Fragments $Script:RunConfig.Fragments `
                -Quality $Script:RunConfig.Quality `
                -MacCompatible $Script:RunConfig.MacCompatible `
                -DownloadThumbnail $Script:RunConfig.DownloadThumbnail `
                -YtDlpPath $yt `
                -UseImpersonate ([bool]$job.UseImpersonate)

            # 使用非同步 ReadLineAsync 即時接收 stdout/stderr。
            # Start-Process 的檔案重導向在 yt-dlp 執行期間可能仍停留在系統緩衝區，
            # 導致主介面一直顯示 0%，並令使用者看到空白 log。AutoFlush 及記憶體佇列
            # 讓進度解析與日誌檔案同步更新；錯誤輸出則另外保存到 .error.log。
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            $job.LogLines = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
            $job.ErrLines = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
            $job.LogWriter = New-Object System.IO.StreamWriter($job.LogPath, $false, $utf8)
            $job.ErrWriter = $null
            $job.LogWriter.AutoFlush = $true

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $yt
            $psi.Arguments = $arguments
            $psi.WorkingDirectory = $Script:AppDir
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            # Windows 中文系統的 yt-dlp 可能把重導向輸出寫成系統碼頁；統一為 UTF-8，
            # 避免日誌內的中文標題及路徑顯示成亂碼。
            $psi.EnvironmentVariables["PYTHONUTF8"] = "1"
            $psi.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8"
            try {
                $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            } catch {}

            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            if (-not $proc.Start()) { throw "yt-dlp 進程未能啟動" }
            $job.Process = $proc
            $job.StdoutEof = $false
            $job.StderrEof = $false
            $job.ExitedAt = [datetime]::MinValue
            $job.StdoutTask = $proc.StandardOutput.ReadLineAsync()
            $job.StderrTask = $proc.StandardError.ReadLineAsync()
        } catch {
            Close-JobLogWriters $job
            $job.Status = "失敗"
            $job.Error = "無法啟動 yt-dlp：$($_.Exception.Message)"
            $job.Process = $null
            try {
                Add-Content -LiteralPath $job.ErrPath -Value ("[SmartDownloader] " + $job.Error) -Encoding UTF8
            } catch {}
        }
    }
    Refresh-List
}

function Stop-JobProcess($Job) {
    if (-not $Job.Process) {
        Close-JobLogWriters $Job
        return $true
    }
    try {
        $Job.Process.Refresh()
        if (-not $Job.Process.HasExited) {
            try { & taskkill.exe /PID $Job.Process.Id /T /F 2>$null | Out-Null } catch {}
            try { [void]$Job.Process.WaitForExit(2000) } catch {}
        }
        $Job.Process.Refresh()
        if (-not $Job.Process.HasExited) {
            try { $Job.Process.Kill() } catch {}
            try { [void]$Job.Process.WaitForExit(2000) } catch {}
        }
        $Job.Process.Refresh()
        $exited = [bool]$Job.Process.HasExited
        if ($exited) { Close-JobLogWriters $Job }
        return $exited
    } catch {
        Close-JobLogWriters $Job
        return $false
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "Smart Video Downloader"
$form.StartPosition = "CenterScreen"
$form.Size = New-Object System.Drawing.Size(900, 720)
$form.MinimumSize = New-Object System.Drawing.Size(820, 660)
$form.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 9)

$title = New-Object System.Windows.Forms.Label
$title.Text = "Smart Video Downloader"
$title.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 16, [System.Drawing.FontStyle]::Bold)
$title.AutoSize = $true
$title.Location = New-Object System.Drawing.Point(18, 16)
$form.Controls.Add($title)

$lblUrls = New-Object System.Windows.Forms.Label
$lblUrls.Text = "影片網址（一行一條）"
$lblUrls.AutoSize = $true
$lblUrls.Location = New-Object System.Drawing.Point(20, 60)
$form.Controls.Add($lblUrls)

$txtUrls = New-Object System.Windows.Forms.TextBox
$txtUrls.Multiline = $true
$txtUrls.ScrollBars = "Vertical"
$txtUrls.Location = New-Object System.Drawing.Point(20, 84)
$txtUrls.Size = New-Object System.Drawing.Size(840, 130)
$txtUrls.Anchor = "Top,Left,Right"
$form.Controls.Add($txtUrls)

$chkProxy = New-Object System.Windows.Forms.CheckBox
$chkProxy.Text = "使用代理"
$chkProxy.Checked = $true
$chkProxy.AutoSize = $true
$chkProxy.Location = New-Object System.Drawing.Point(20, 232)
$form.Controls.Add($chkProxy)

$txtProxy = New-Object System.Windows.Forms.TextBox
$txtProxy.Text = "socks5://127.0.0.1:7898"
$txtProxy.Location = New-Object System.Drawing.Point(100, 228)
$txtProxy.Size = New-Object System.Drawing.Size(242, 25)
$form.Controls.Add($txtProxy)

$lblCookies = New-Object System.Windows.Forms.Label
$lblCookies.Text = "Cookies"
$lblCookies.AutoSize = $true
$lblCookies.Location = New-Object System.Drawing.Point(370, 232)
$form.Controls.Add($lblCookies)

$txtCookies = New-Object System.Windows.Forms.TextBox
$txtCookies.Text = "cookies.txt"
$txtCookies.Location = New-Object System.Drawing.Point(438, 228)
$txtCookies.Size = New-Object System.Drawing.Size(180, 25)
$form.Controls.Add($txtCookies)

$lblQuality = New-Object System.Windows.Forms.Label
$lblQuality.Text = "YouTube 畫質"
$lblQuality.AutoSize = $true
$lblQuality.Location = New-Object System.Drawing.Point(630, 232)
$form.Controls.Add($lblQuality)

$cmbQuality = New-Object System.Windows.Forms.ComboBox
$cmbQuality.DropDownStyle = "DropDownList"
[void]$cmbQuality.Items.AddRange(@("最高畫質", "1080p", "720p"))
$cmbQuality.SelectedIndex = 0
$cmbQuality.Location = New-Object System.Drawing.Point(730, 228)
$cmbQuality.Size = New-Object System.Drawing.Size(130, 25)
$cmbQuality.Anchor = "Top,Right"
$form.Controls.Add($cmbQuality)

$lblParallel = New-Object System.Windows.Forms.Label
$lblParallel.Text = "同時下載"
$lblParallel.AutoSize = $true
$lblParallel.Location = New-Object System.Drawing.Point(20, 272)
$form.Controls.Add($lblParallel)

$numParallel = New-Object System.Windows.Forms.NumericUpDown
$numParallel.Minimum = 1
$numParallel.Maximum = 8
$numParallel.Value = 3
$numParallel.Location = New-Object System.Drawing.Point(82, 268)
$numParallel.Size = New-Object System.Drawing.Size(70, 25)
$form.Controls.Add($numParallel)

$lblFragments = New-Object System.Windows.Forms.Label
$lblFragments.Text = "分段連線"
$lblFragments.AutoSize = $true
$lblFragments.Location = New-Object System.Drawing.Point(180, 272)
$form.Controls.Add($lblFragments)

$numFragments = New-Object System.Windows.Forms.NumericUpDown
$numFragments.Minimum = 1
$numFragments.Maximum = 16
$numFragments.Value = 8
$numFragments.Location = New-Object System.Drawing.Point(248, 268)
$numFragments.Size = New-Object System.Drawing.Size(70, 25)
$form.Controls.Add($numFragments)

$chkThumbnail = New-Object System.Windows.Forms.CheckBox
$chkThumbnail.Text = "下載封面"
$chkThumbnail.Checked = $true
$chkThumbnail.AutoSize = $true
$chkThumbnail.Location = New-Object System.Drawing.Point(335, 270)
$form.Controls.Add($chkThumbnail)

$lblOutput = New-Object System.Windows.Forms.Label
$lblOutput.Text = "儲存位置"
$lblOutput.AutoSize = $true
$lblOutput.Location = New-Object System.Drawing.Point(438, 272)
$form.Controls.Add($lblOutput)

$txtOutput = New-Object System.Windows.Forms.TextBox
$txtOutput.Text = $Script:DownloadDir
$txtOutput.Location = New-Object System.Drawing.Point(512, 268)
$txtOutput.Size = New-Object System.Drawing.Size(250, 25)
$txtOutput.Anchor = "Top,Left,Right"
$form.Controls.Add($txtOutput)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = "選擇"
$btnBrowse.Location = New-Object System.Drawing.Point(774, 266)
$btnBrowse.Size = New-Object System.Drawing.Size(86, 30)
$btnBrowse.Anchor = "Top,Right"
$form.Controls.Add($btnBrowse)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = "開始下載"
$btnStart.Location = New-Object System.Drawing.Point(20, 315)
$btnStart.Size = New-Object System.Drawing.Size(120, 36)
$form.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = "中途停止"
$btnStop.Location = New-Object System.Drawing.Point(150, 315)
$btnStop.Size = New-Object System.Drawing.Size(120, 36)
$btnStop.Enabled = $false
$form.Controls.Add($btnStop)

$btnPause = New-Object System.Windows.Forms.Button
$btnPause.Text = "暫停全部"
$btnPause.Location = New-Object System.Drawing.Point(280, 315)
$btnPause.Size = New-Object System.Drawing.Size(120, 36)
$btnPause.Enabled = $false
$form.Controls.Add($btnPause)

$btnOpen = New-Object System.Windows.Forms.Button
$btnOpen.Text = "開啟下載資料夾"
$btnOpen.Location = New-Object System.Drawing.Point(410, 315)
$btnOpen.Size = New-Object System.Drawing.Size(140, 36)
$form.Controls.Add($btnOpen)

$btnLog = New-Object System.Windows.Forms.Button
$btnLog.Text = "開啟記錄"
$btnLog.Location = New-Object System.Drawing.Point(560, 315)
$btnLog.Size = New-Object System.Drawing.Size(120, 36)
$form.Controls.Add($btnLog)

$chkMacCompatible = New-Object System.Windows.Forms.CheckBox
$chkMacCompatible.Text = "Mac 兼容（H.264 + AAC）"
$chkMacCompatible.Checked = $true
$chkMacCompatible.AutoSize = $true
$chkMacCompatible.Location = New-Object System.Drawing.Point(690, 324)
$form.Controls.Add($chkMacCompatible)

$list = New-Object System.Windows.Forms.ListView
$list.View = "Details"
$list.FullRowSelect = $true
$list.GridLines = $true
$list.Location = New-Object System.Drawing.Point(20, 370)
$list.Size = New-Object System.Drawing.Size(840, 235)
$list.Anchor = "Top,Bottom,Left,Right"
[void]$list.Columns.Add("狀態", 90)
[void]$list.Columns.Add("網址", 250)
[void]$list.Columns.Add("進度", 80)
[void]$list.Columns.Add("速度", 100)
[void]$list.Columns.Add("ETA", 70)
[void]$list.Columns.Add("分段", 70)
[void]$list.Columns.Add("錯誤摘要", 190)
[void]$list.Columns.Add("記錄檔", 140)
$form.Controls.Add($list)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Minimum = 0
$progress.Maximum = 1000
$progress.Value = 0
$progress.Location = New-Object System.Drawing.Point(20, 615)
$progress.Size = New-Object System.Drawing.Size(840, 16)
$progress.Anchor = "Bottom,Left,Right"
$form.Controls.Add($progress)

$status = New-Object System.Windows.Forms.Label
$status.Text = "準備就緒"
$status.AutoSize = $false
$status.Location = New-Object System.Drawing.Point(20, 635)
$status.Size = New-Object System.Drawing.Size(840, 24)
$status.Anchor = "Bottom,Left,Right"
$form.Controls.Add($status)

$btnBrowse.Add_Click({
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.SelectedPath = $txtOutput.Text
    if ($dialog.ShowDialog() -eq "OK") {
        $txtOutput.Text = $dialog.SelectedPath
    }
})

$btnOpen.Add_Click({
    New-Item -ItemType Directory -Force -Path $txtOutput.Text | Out-Null
    Start-Process explorer.exe -ArgumentList (Quote-CmdArg $txtOutput.Text)
})

$btnLog.Add_Click({
    $job = if ($list.SelectedItems.Count -gt 0) {
        $list.SelectedItems[0].Tag
    } else {
        @($Script:Jobs | Where-Object { $_.LogPath } | Select-Object -Last 1)[0]
    }
    if (-not $job) { $status.Text = "目前沒有可開啟的記錄檔"; return }
    $path = Get-ReadableLogPath $job
    if ($path -and (Test-Path $path)) {
        Start-Process notepad.exe -ArgumentList (Quote-CmdArg $path)
    } else {
        $status.Text = "目前任務尚未產生記錄檔"
    }
})

$list.Add_DoubleClick({
    $job = if ($list.SelectedItems.Count -gt 0) { $list.SelectedItems[0].Tag } else { $null }
    if (-not $job) { return }
    $path = Get-ReadableLogPath $job
    if ($path -and (Test-Path $path)) {
        Start-Process notepad.exe -ArgumentList (Quote-CmdArg $path)
    }
})

$btnStart.Add_Click({
    $urls = @($txtUrls.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 } | Select-Object -Unique)
    if ($urls.Count -eq 0) {
        $status.Text = "請先輸入至少一條影片網址"
        [System.Windows.Forms.MessageBox]::Show("請先輸入至少一條影片網址。", "Smart Downloader", "OK", "Information") | Out-Null
        return
    }

    if (-not (Get-YtDlpPath)) {
        $status.Text = "找不到 yt-dlp.exe"
        [System.Windows.Forms.MessageBox]::Show("找不到 yt-dlp.exe。請把 yt-dlp.exe 放到此工具資料夾，或加入 Windows PATH。", "Smart Downloader", "OK", "Warning") | Out-Null
        return
    }

    $dependencyWarnings = @()
    if (-not (Get-FFmpegPath)) {
        $dependencyWarnings += "找不到 ffmpeg.exe，合成、Metadata 及 JPG 封面可能失敗"
    }
    if (-not (Get-FFprobePath)) {
        $dependencyWarnings += "找不到 ffprobe.exe，完成檔案只能做基本存在性檢查"
    }

    $proxyValue = ""
    if ($chkProxy.Checked) {
        try {
            $proxyValue = Get-ValidatedProxy $txtProxy.Text
        } catch {
            $status.Text = $_.Exception.Message
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "代理設定錯誤", "OK", "Warning") | Out-Null
            return
        }
    }

    $cookiePath = Resolve-CookiePath $txtCookies.Text
    if ($cookiePath -and -not (Test-Path $cookiePath)) {
        $dependencyWarnings += "找不到 Cookies 檔案，將不使用 Cookies：$cookiePath"
        $cookiePath = ""
    }

    $outputPath = [Environment]::ExpandEnvironmentVariables($txtOutput.Text.Trim().Trim('"'))
    if ([string]::IsNullOrWhiteSpace($outputPath)) {
        $status.Text = "請輸入有效的下載目錄"
        [System.Windows.Forms.MessageBox]::Show("請輸入有效的下載目錄。", "Smart Downloader", "OK", "Warning") | Out-Null
        return
    }
    try {
        New-Item -ItemType Directory -Force -Path $outputPath -ErrorAction Stop | Out-Null
    } catch {
        $status.Text = "無法建立下載目錄：$outputPath"
        [System.Windows.Forms.MessageBox]::Show("無法建立下載目錄：`r`n$outputPath`r`n`r`n$($_.Exception.Message)", "下載目錄錯誤", "OK", "Warning") | Out-Null
        return
    }

    $txtOutput.Text = $outputPath
    $Script:Jobs.Clear()
    $Script:Stopping = $false
    $Script:Paused = $false
    $Script:RunConfig = [pscustomobject]@{
        Proxy = $proxyValue
        Cookies = $cookiePath
        OutputDir = $outputPath
        Fragments = [int]$numFragments.Value
        Quality = $cmbQuality.SelectedItem.ToString()
        MacCompatible = [bool]$chkMacCompatible.Checked
        DownloadThumbnail = [bool]$chkThumbnail.Checked
        DependencyWarnings = @($dependencyWarnings)
    }

    foreach ($url in $urls) {
        [void]$Script:Jobs.Add([PSCustomObject]@{
            Url = $url
            Status = "等待中"
            Process = $null
            LogPath = ""
            ErrPath = ""
            Error = ""
            Progress = 0
            Speed = ""
            Eta = ""
            Fragment = ""
            StartedAt = [datetime]::MinValue
            OutputPath = ""
            UseImpersonate = $true
            TlsFallbackTried = $false
            # 由即時 stdout/stderr 讀取器填入，不能在 PSCustomObject 建立後才新增屬性。
            LogLines = $null
            ErrLines = $null
            LogWriter = $null
            ErrWriter = $null
            StdoutTask = $null
            StderrTask = $null
            StdoutEof = $false
            StderrEof = $false
            ExitedAt = [datetime]::MinValue
        })
    }
    $status.Text = "已建立 $($urls.Count) 個下載任務"
    if ($dependencyWarnings.Count -gt 0) {
        $status.Text += "　警告：$($dependencyWarnings -join '；')"
    }
    Refresh-List
    Start-NextDownloads
})

$btnPause.Add_Click({
    if ($Script:Paused) {
        $Script:Paused = $false
        foreach ($job in $Script:Jobs) {
            if ($job.Status -eq "已暫停") {
                $job.Status = "等待中"
            }
        }
        $status.Text = "已繼續下載，正在恢復未完成任務"
        Refresh-List
        Start-NextDownloads
        return
    }

    $hasWork = @($Script:Jobs | Where-Object { $_.Status -eq "下載中" -or $_.Status -eq "等待中" }).Count -gt 0
    if (-not $hasWork) { return }
    $Script:Paused = $true
    foreach ($job in $Script:Jobs) {
        if ($job.Status -eq "下載中") {
            if (Stop-JobProcess $job) {
                $job.Status = "已暫停"
            } else {
                $job.Status = "失敗"
                $job.Error = "無法停止下載程序"
            }
        }
    }
    $status.Text = "已暫停，未完成任務會保留暫存檔並可繼續"
    Refresh-List
})

$btnStop.Add_Click({
    $Script:Stopping = $true
    $Script:Paused = $false
    foreach ($job in $Script:Jobs) {
        if ($job.Status -eq "等待中") {
            $job.Status = "已取消"
        }
        if ($job.Status -eq "下載中") {
            if (Stop-JobProcess $job) {
                $job.Status = "已停止"
            } else {
                $job.Status = "失敗"
                $job.Error = "無法停止下載程序"
            }
        }
        if ($job.Status -eq "已暫停") {
            $job.Status = "已停止"
        }
    }
    $status.Text = "已停止未完成任務"
    Refresh-List
})

$timer = New-Object System.Windows.Forms.Timer
# 半秒更新一次，進度及日誌不再等到下載完成才刷新。
$timer.Interval = 500
$timer.Add_Tick({
    $changed = $false
    foreach ($job in $Script:Jobs) {
        if ($job.Status -eq "下載中") {
            Drain-JobOutput $job
            if (Update-JobProgress $job) { $changed = $true }
        }

        if ($job.Status -eq "下載中" -and $job.Process -and $job.Process.HasExited) {
            # 進程退出後仍可能有少量非同步 ReadLineAsync 尚未完成，先給它最多 5 秒
            # 排空；避免完成檢查早於最後一行 100%／after_move:filepath。
            Drain-JobOutput $job
            if ($job.ExitedAt -eq [datetime]::MinValue) { $job.ExitedAt = Get-Date }
            $streamsSettled = [bool]$job.StdoutEof -and [bool]$job.StderrEof
            if (-not $streamsSettled -and ((Get-Date) - $job.ExitedAt).TotalSeconds -lt 5) {
                continue
            }
            if (-not $streamsSettled) {
                $job.StdoutEof = $true
                $job.StderrEof = $true
            }
            try { [void]$job.Process.WaitForExit(1000) } catch {}
            Drain-JobOutput $job
            Close-JobLogWriters $job
            [void](Update-JobProgress $job)

            # curl 35／OpenSSL invalid library 通常是 impersonation 傳輸層與代理不相容；X 任務自動回退一次普通模式。
            if ($job.Process.ExitCode -ne 0 -and
                (Test-TwitterUrl $job.Url) -and
                [bool]$job.UseImpersonate -and
                -not [bool]$job.TlsFallbackTried -and
                (Test-TlsTransportError $job.LogPath $job.ErrPath)) {
                $job.TlsFallbackTried = $true
                $job.UseImpersonate = $false
                $job.Status = "等待中"
                $job.Error = "X TLS／curl 連線錯誤，正在以普通 yt-dlp 模式重試"
                $job.Progress = 0
                $job.Speed = ""
                $job.Eta = "重試中"
                $changed = $true
                continue
            }

            $job.OutputPath = Get-OutputPathFromLog $job.LogPath $job.ErrPath $Script:RunConfig.OutputDir $job.StartedAt
            $validation = Test-MediaFile $job.OutputPath
            $fatal = Get-LogFatalError $job.LogPath $job.ErrPath
            $logWarnings = Get-LogWarnings $job.LogPath $job.ErrPath
            $summary = Get-LogSummary $job.ErrPath
            if ($summary -eq "記錄檔是空的" -or $summary -eq "沒有找到記錄檔") {
                $summary = Get-LogSummary $job.LogPath
            }

            if ($validation.Valid) {
                $job.Progress = 100
                $job.Eta = "完成"
                $warnings = @()
                if ($fatal) { $warnings += [string]$fatal }
                if ($logWarnings.Count -gt 0) { $warnings += $logWarnings }
                if ($Script:RunConfig.DependencyWarnings.Count -gt 0) { $warnings += $Script:RunConfig.DependencyWarnings }
                if ($validation.ProbeWarning) { $warnings += [string]$validation.Reason }
                if ($Script:RunConfig.MacCompatible -and -not $validation.MacCompatible) {
                    $warnings += "編碼為 $($validation.VideoCodec)/$($validation.AudioCodec)，Mac 兼容性未能確認"
                }
                if ($job.Process.ExitCode -ne 0 -and $summary -and $summary -notin @("記錄檔是空的", "沒有找到記錄檔")) {
                    $warnings += $summary
                }
                if ($warnings.Count -gt 0) {
                    $job.Status = "完成（有警告）"
                    $job.Error = (($warnings | Select-Object -Unique) -join " | ")
                } else {
                    $job.Status = "完成"
                    $job.Error = ""
                }
            } else {
                $job.Status = "失敗"
                $job.Error = if ($validation.Reason) { $validation.Reason } elseif ($fatal) { [string]$fatal } else { $summary }
            }
            $changed = $true
        }
    }

    Start-NextDownloads

    $running = @($Script:Jobs | Where-Object { $_.Status -eq "下載中" }).Count
    $done = @($Script:Jobs | Where-Object { $_.Status -eq "完成" -or $_.Status -eq "完成（有警告）" }).Count
    $failed = @($Script:Jobs | Where-Object { $_.Status -eq "失敗" }).Count
    $pending = @($Script:Jobs | Where-Object { $_.Status -eq "等待中" }).Count
    $paused = @($Script:Jobs | Where-Object { $_.Status -eq "已暫停" }).Count
    $visibleJob = @($Script:Jobs | Where-Object { $_.Status -eq "下載中" } | Select-Object -First 1)
    if ($visibleJob.Count -eq 0) {
        $visibleJob = @($Script:Jobs | Where-Object { $_.Progress -gt 0 } | Select-Object -Last 1)
    }
    if ($visibleJob.Count -gt 0) {
        $progress.Value = [Math]::Min(1000, [Math]::Max(0, [int]([double]$visibleJob[0].Progress * 10)))
    } else {
        $progress.Value = 0
    }

    if ($failed -gt 0) {
        $lastFailed = @($Script:Jobs | Where-Object { $_.Status -eq "失敗" } | Select-Object -Last 1)[0]
        $status.Text = "完成：$done　失敗：$failed　下載中：$running　等待：$pending　暫停：$paused　最近錯誤：$($lastFailed.Error)"
    } elseif ($running -gt 0 -and $visibleJob.Count -gt 0) {
        $active = $visibleJob[0]
        $status.Text = "完成：$done　下載中：$running　等待：$pending　暫停：$paused　目前：$('{0:N1}' -f [double]$active.Progress)%　速度：$($active.Speed)　ETA：$($active.Eta)"
    } else {
        $status.Text = "完成：$done　失敗：$failed　下載中：$running　等待：$pending　暫停：$paused"
    }

    if ($changed) { Refresh-List }
})
$timer.Start()

$form.Add_FormClosing({
    foreach ($job in $Script:Jobs) {
        if ($job.Status -eq "下載中") {
            [void](Stop-JobProcess $job)
        }
    }
})

[void]$form.ShowDialog()
