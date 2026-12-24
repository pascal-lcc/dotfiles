# wez-clip-send.ps1 - Write local files/dirs/text/clipboard directly to WezTerm clip-rx v2 slots
# Compatible with Windows PowerShell 5.1 and PowerShell 7+
$ErrorActionPreference = "Stop"
$pipeItems = @($input)

Add-Type -AssemblyName System.Windows.Forms

function Show-Usage {
    Write-Host @"
Usage:
  wez-clip-send [options] [path ...]
  <cmd> | wez-clip-send [-f] [-n name]

Options:
  -f, --file, -File                  Save single file or stdin as file [F] instead of text [T]
  -n, --name, -Name <name>           Custom display/output name
  -c, --from-clipboard, -FromClipboard
                                     Snapshot current Windows clipboard (text or FileDrop) into clip-rx
  -h, --help, -Help                  Show this help

Notes:
  * 2+ paths default to multi [M] (files and/or dirs, basenames must be unique).
  * Directory defaults to dir [D].
  * Single file without -f defaults to text [T] (checked against NUL bytes and max size).
  * Env: WEZTERM_CLIP_DIR, WEZTERM_CLIP_KEEP (default 20), CLIP_MAX_TEXT_BYTES (default 2097152).
"@
}

$forceFile = $false
$fromClipboard = $false
$customName = ""
$targets = New-Object System.Collections.Generic.List[string]
$afterDashDash = $false

for ($i = 0; $i -lt $args.Count; $i++) {
    $a = [string]$args[$i]
    if ($afterDashDash) {
        $targets.Add($a)
        continue
    }
    switch ($a.ToLowerInvariant()) {
        "--" { $afterDashDash = $true }
        "-f" { $forceFile = $true }
        "--file" { $forceFile = $true }
        "-file" { $forceFile = $true }
        "-c" { $fromClipboard = $true }
        "--from-clipboard" { $fromClipboard = $true }
        "-fromclipboard" { $fromClipboard = $true }
        "-n" {
            if ($i + 1 -ge $args.Count -or [string]::IsNullOrEmpty([string]$args[$i + 1])) {
                throw "Missing value for option: $a"
            }
            $i++
            $customName = [string]$args[$i]
        }
        "--name" {
            if ($i + 1 -ge $args.Count -or [string]::IsNullOrEmpty([string]$args[$i + 1])) {
                throw "Missing value for option: $a"
            }
            $i++
            $customName = [string]$args[$i]
        }
        "-name" {
            if ($i + 1 -ge $args.Count -or [string]::IsNullOrEmpty([string]$args[$i + 1])) {
                throw "Missing value for option: $a"
            }
            $i++
            $customName = [string]$args[$i]
        }
        "-h" { Show-Usage; exit 0 }
        "--help" { Show-Usage; exit 0 }
        "-help" { Show-Usage; exit 0 }
        default {
            if ($a.StartsWith("-")) {
                throw "Unknown option: $a"
            }
            $targets.Add($a)
        }
    }
}

$keepN = 20
if ($env:WEZTERM_CLIP_KEEP) {
    $parsedKeep = 0
    if ([int]::TryParse($env:WEZTERM_CLIP_KEEP, [ref]$parsedKeep) -and $parsedKeep -ge 1) {
        $keepN = $parsedKeep
    }
}

$maxTextBytes = 2097152
if ($env:CLIP_MAX_TEXT_BYTES) {
    $parsedMax = 0
    if ([int]::TryParse($env:CLIP_MAX_TEXT_BYTES, [ref]$parsedMax) -and $parsedMax -ge 1) {
        $maxTextBytes = $parsedMax
    }
}

function Resolve-RxDir {
    if ($env:WEZTERM_CLIP_DIR -and $env:WEZTERM_CLIP_DIR.Trim() -ne "") {
        return $env:WEZTERM_CLIP_DIR
    }
    if ($env:LOCALAPPDATA -and $env:LOCALAPPDATA.Trim() -ne "") {
        return (Join-Path $env:LOCALAPPDATA "wezterm\clip-rx")
    }
    $tmp = if ($env:TEMP) { $env:TEMP } elseif ($env:TMP) { $env:TMP } else { "C:\Windows\Temp" }
    return (Join-Path $tmp "wezterm-clip-rx")
}

function Sanitize-FileName([string]$name) {
    $s = if ([string]::IsNullOrEmpty($name)) { "payload.bin" } else { $name }
    $s = $s -replace '[/\\:*?"<>|]', '_'
    if ($s -eq "" -or $s -eq "." -or $s -eq "..") { return "payload.bin" }
    return $s
}

function Format-SrcDir([string]$dirPath) {
    if ([string]::IsNullOrEmpty($dirPath)) { return "" }
    $d = $dirPath.TrimEnd('\', '/')
    if ($d -match '^[A-Za-z]:$') { $d = $d + '\' }
    if ($env:USERPROFILE) {
        $homeDir = $env:USERPROFILE.TrimEnd('\', '/')
        if ($d -ieq $homeDir) {
            return "~"
        }
        if ($d.StartsWith($homeDir + "\", [StringComparison]::OrdinalIgnoreCase)) {
            return "~" + $d.Substring($homeDir.Length)
        }
    }
    return $d
}

function Get-TextPreview([string]$text, [int]$maxChars = 48) {
    if ([string]::IsNullOrEmpty($text)) { return "" }
    $head = if ($text.Length -gt 512) { $text.Substring(0, 512) } else { $text }
    $flat = ($head -replace '[\r\n\t]+', ' ' -replace '\s+', ' ').Trim()
    if ($flat.Length -le $maxChars) { return $flat }
    $cut = $maxChars
    if ($cut -gt 0 -and [char]::IsHighSurrogate($flat[$cut - 1])) {
        $cut--
    }
    return $flat.Substring(0, $cut) + "..."
}

function Get-LineCount([byte[]]$bytes) {
    if ($null -eq $bytes -or $bytes.Length -eq 0) { return 0 }
    $count = 0
    $idx = [Array]::IndexOf($bytes, [byte]10, 0)
    while ($idx -ge 0) {
        $count++
        if ($idx + 1 -ge $bytes.Length) { break }
        $idx = [Array]::IndexOf($bytes, [byte]10, $idx + 1)
    }
    if ($bytes[$bytes.Length - 1] -ne 10) {
        $count++
    }
    return $count
}

function Get-DirBytes([string]$path) {
    $m = Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum
    if ($null -eq $m -or $null -eq $m.Sum) { return [int64]0 }
    return [int64]$m.Sum
}

function Get-MaxSeq([string]$rxDir) {
    $maxSeq = 0
    if (-not (Test-Path -LiteralPath $rxDir)) { return 0 }
    $dirs = Get-ChildItem -LiteralPath $rxDir -Directory -Force -ErrorAction SilentlyContinue
    foreach ($d in $dirs) {
        if ($d.Name -notmatch '^\d+$') { continue }
        $mp = Join-Path $d.FullName "meta.json"
        if (-not (Test-Path -LiteralPath $mp)) { continue }
        try {
            $raw = [IO.File]::ReadAllText($mp, [System.Text.Encoding]::UTF8)
            $obj = $raw | ConvertFrom-Json
            if ($null -ne $obj -and $null -ne $obj.seq) {
                $s = [int64]$obj.seq
                if ($s -gt $maxSeq) { $maxSeq = $s }
            }
        } catch {
            # Ignore unreadable/corrupt slot metadata
        }
    }
    return $maxSeq
}

function Set-ClipboardFiles([string[]]$paths) {
    if ($null -eq $paths -or $paths.Count -eq 0) { return }
    if ([Threading.Thread]::CurrentThread.ApartmentState -eq [Threading.ApartmentState]::STA) {
        $sc = New-Object System.Collections.Specialized.StringCollection
        foreach ($p in $paths) {
            if (Test-Path -LiteralPath $p) {
                [void]$sc.Add([IO.Path]::GetFullPath($p))
            }
        }
        if ($sc.Count -gt 0) {
            [System.Windows.Forms.Clipboard]::SetFileDropList($sc)
        }
        return
    }
    $clipExe = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "wezterm\bin\clipfile.exe" } else { "" }
    if ($clipExe -and (Test-Path -LiteralPath $clipExe)) {
        & $clipExe @paths
    } else {
        Set-Clipboard -LiteralPath $paths
    }
}

function Select-ClipEntries {
    param([string]$StartDir)

    $esc = [char]27
    $curDir = (Get-Item -LiteralPath $StartDir).FullName
    $cursor = 0
    $scroll = 0
    $msg = ""
    $showHidden = $true
    $filter = ""
    $basket = New-Object System.Collections.Generic.List[string]
    $entries = New-Object System.Collections.Generic.List[hashtable]

    function Load-Dir([string]$FocusName = "") {
        $entries.Clear()
        try {
            $rawItems = @(Get-ChildItem -LiteralPath $curDir -Force -ErrorAction Stop)
        } catch {
            $script:_tuiErr = "權限不足，無法讀取目錄: $curDir"
            return $false
        }
        $dirs = New-Object System.Collections.Generic.List[object]
        $files = New-Object System.Collections.Generic.List[object]
        foreach ($it in $rawItems) {
            $nm = $it.Name
            if (-not $showHidden) {
                $isHid = ($nm.StartsWith(".")) -or (($it.Attributes -band [IO.FileAttributes]::Hidden) -ne 0)
                if ($isHid) { continue }
            }
            if ($filter -ne "") {
                if ($nm.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            }
            if ($it.PSIsContainer) { $dirs.Add($it) } else { $files.Add($it) }
        }
        foreach ($d in ($dirs | Sort-Object Name)) {
            $entries.Add(@{ Kind = "D"; Name = $d.Name; Path = $d.FullName })
        }
        foreach ($f in ($files | Sort-Object Name)) {
            $entries.Add(@{ Kind = "F"; Name = $f.Name; Path = $f.FullName })
        }
        if ($FocusName -ne "" -and $entries.Count -gt 0) {
            for ($i = 0; $i -lt $entries.Count; $i++) {
                if ($entries[$i].Name -eq $FocusName) {
                    $script:_tuiCursor = $i
                    break
                }
            }
        } elseif ($entries.Count -eq 0) {
            $script:_tuiCursor = 0
            $script:_tuiScroll = 0
        } elseif ($script:_tuiCursor -ge $entries.Count) {
            $script:_tuiCursor = $entries.Count - 1
        }
        return $true
    }

    function Test-Readable([hashtable]$Item) {
        if ($Item.Kind -eq "D") {
            try {
                $null = Get-ChildItem -LiteralPath $Item.Path -Force -ErrorAction Stop | Select-Object -First 1
                return $true
            } catch {
                $script:_tuiErr = "權限不足，無法讀取目錄: $($Item.Path)"
                return $false
            }
        } else {
            try {
                $fs = [IO.File]::Open($Item.Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                $fs.Close()
                return $true
            } catch {
                $script:_tuiErr = "權限不足，無法讀取檔案: $($Item.Path)"
                return $false
            }
        }
    }

    function Toggle-Select([string]$PathStr) {
        if ($basket.Contains($PathStr)) {
            $null = $basket.Remove($PathStr)
        } else {
            $basket.Add($PathStr)
        }
    }

    function Test-IsBinary([string]$FilePath) {
        try {
            $fs = [IO.File]::Open($FilePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                $buf = New-Object byte[] 4096
                $n = $fs.Read($buf, 0, $buf.Length)
                for ($i = 0; $i -lt $n; $i++) {
                    if ($buf[$i] -eq 0) { return $true }
                }
                return $false
            } finally {
                $fs.Close()
            }
        } catch {
            return $false
        }
    }

    $script:_tuiCursor = 0
    $script:_tuiScroll = 0
    $script:_tuiErr = ""
    [Console]::Write("$esc[?1049h$esc[?25l")
    try {
        if (-not (Load-Dir "")) {
            $msg = $script:_tuiErr
            $script:_tuiErr = ""
        }
        while ($true) {
            $cursor = $script:_tuiCursor
            $scroll = $script:_tuiScroll
            $rows = 24
            try { $rows = [Console]::WindowHeight } catch {}
            $viewRows = [Math]::Max(3, $rows - 4)

            $total = $entries.Count
            if ($cursor -lt $scroll) {
                $scroll = $cursor
            } elseif ($cursor -ge ($scroll + $viewRows)) {
                $scroll = $cursor - $viewRows + 1
            }
            $script:_tuiScroll = $scroll

            $sb = New-Object System.Text.StringBuilder
            $null = $sb.Append("$esc[H$esc[2J")
            $null = $sb.Append("$esc[1;34mwez-clip-send$esc[0m  $curDir")
            if ($basket.Count -gt 0) {
                $null = $sb.Append("  $esc[33m[已選 $($basket.Count)]$esc[0m")
            }
            $null = $sb.Append("$esc[K`n`n")

            if ($total -eq 0) {
                $null = $sb.Append("  $esc[2m(空目錄)$esc[0m$esc[K`n")
            } else {
                $end = [Math]::Min($scroll + $viewRows, $total)
                for ($i = $scroll; $i -lt $end; $i++) {
                    $it = $entries[$i]
                    $ptr = if ($i -eq $cursor) { ">" } else { " " }
                    $mark = if ($basket.Contains($it.Path)) { "*" } else { " " }
                    if ($it.Kind -eq "D") {
                        $line = "$ptr $mark [D] $($it.Name)\"
                    } else {
                        $line = "$ptr $mark [F] $($it.Name)"
                    }
                    if ($i -eq $cursor) {
                        $null = $sb.Append("$esc[7m$line$esc[0m$esc[K`n")
                    } elseif ($mark -eq "*") {
                        $null = $sb.Append("$esc[33m$line$esc[0m$esc[K`n")
                    } elseif ($it.Kind -eq "D") {
                        $null = $sb.Append("$esc[1;36m$line$esc[0m$esc[K`n")
                    } else {
                        $null = $sb.Append("$line$esc[K`n")
                    }
                }
            }

            $null = $sb.Append("`n")
            if ($msg -ne "") {
                $null = $sb.Append("$esc[33m$msg$esc[0m$esc[K`n")
                $msg = ""
            }
            $null = $sb.Append("$esc[2mj/k/↑/↓ 移動 | l/→ 進 | h/← 回 | Space/Tab 多選 | Enter/y 送出 | . 隱藏 | r 重整 | / 過濾 | q/Esc 離開$esc[0m$esc[K")
            [Console]::Write($sb.ToString())

            $ki = [Console]::ReadKey($true)
            $key = $ki.Key
            $ch = $ki.KeyChar

            if ($key -eq [ConsoleKey]::Escape -or $ch -eq 'q' -or $ch -eq 'Q') {
                return @{ Paths = @(); ForceFile = $false }
            }
            elseif ($key -eq [ConsoleKey]::DownArrow -or $ch -eq 'j') {
                if ($total -gt 0 -and $cursor -lt ($total - 1)) { $script:_tuiCursor = $cursor + 1 }
            }
            elseif ($key -eq [ConsoleKey]::UpArrow -or $ch -eq 'k') {
                if ($total -gt 0 -and $cursor -gt 0) { $script:_tuiCursor = $cursor - 1 }
            }
            elseif ($key -eq [ConsoleKey]::RightArrow -or $ch -eq 'l') {
                if ($total -gt 0 -and $entries[$cursor].Kind -eq "D") {
                    if (Test-Readable $entries[$cursor]) {
                        $curDir = $entries[$cursor].Path
                        $script:_tuiCursor = 0
                        $script:_tuiScroll = 0
                        $null = Load-Dir ""
                    } else {
                        $msg = $script:_tuiErr
                        $script:_tuiErr = ""
                    }
                }
            }
            elseif ($key -eq [ConsoleKey]::LeftArrow -or $ch -eq 'h') {
                $parent = [IO.Path]::GetDirectoryName($curDir.TrimEnd('\', '/'))
                if ($parent -and $parent -ne $curDir) {
                    $leaveName = [IO.Path]::GetFileName($curDir.TrimEnd('\', '/'))
                    $curDir = $parent
                    $script:_tuiCursor = 0
                    $script:_tuiScroll = 0
                    $null = Load-Dir $leaveName
                }
            }
            elseif ($key -eq [ConsoleKey]::Spacebar) {
                if ($total -gt 0) {
                    if (Test-Readable $entries[$cursor]) {
                        Toggle-Select $entries[$cursor].Path
                    } else {
                        $msg = $script:_tuiErr
                        $script:_tuiErr = ""
                    }
                }
            }
            elseif ($key -eq [ConsoleKey]::Tab) {
                if ($total -gt 0) {
                    if (Test-Readable $entries[$cursor]) {
                        Toggle-Select $entries[$cursor].Path
                        if ($cursor -lt ($total - 1)) { $script:_tuiCursor = $cursor + 1 }
                    } else {
                        $msg = $script:_tuiErr
                        $script:_tuiErr = ""
                    }
                }
            }
            elseif ($ch -eq '.') {
                $keep = if ($total -gt 0) { $entries[$cursor].Name } else { "" }
                $showHidden = -not $showHidden
                $msg = if ($showHidden) { "已顯示隱藏檔" } else { "已隱藏 dotfiles" }
                $null = Load-Dir $keep
            }
            elseif ($ch -eq 'r' -or $ch -eq 'R') {
                $keep = if ($total -gt 0) { $entries[$cursor].Name } else { "" }
                $null = Load-Dir $keep
                $msg = "已重整目錄"
            }
            elseif ($ch -eq '/') {
                [Console]::Write("`r$esc[K$esc[36m/過濾 (空 Enter 清除): $esc[0m$esc[?25h")
                $newFilter = [Console]::ReadLine()
                [Console]::Write("$esc[?25l")
                $filter = if ($null -ne $newFilter) { $newFilter } else { "" }
                $script:_tuiCursor = 0
                $script:_tuiScroll = 0
                $null = Load-Dir ""
                $msg = if ($filter -ne "") { "已套用過濾: $filter" } else { "已清除過濾" }
            }
            elseif ($key -eq [ConsoleKey]::Enter -or $ch -eq 'y' -or $ch -eq 'Y') {
                if ($basket.Count -gt 0) {
                    $ff = ($basket.Count -eq 1 -and (Test-Path -LiteralPath $basket[0] -PathType Leaf))
                    return @{ Paths = @($basket.ToArray()); ForceFile = $ff }
                } elseif ($total -gt 0) {
                    $it = $entries[$cursor]
                    if ($it.Kind -eq "D") {
                        if (Test-Readable $it) {
                            $curDir = $it.Path
                            $script:_tuiCursor = 0
                            $script:_tuiScroll = 0
                            $null = Load-Dir ""
                        } else {
                            $msg = $script:_tuiErr
                            $script:_tuiErr = ""
                        }
                    } else {
                        if (-not (Test-Readable $it)) {
                            $msg = $script:_tuiErr
                            $script:_tuiErr = ""
                        } else {
                            $ff = Test-IsBinary $it.Path
                            return @{ Paths = @($it.Path); ForceFile = $ff }
                        }
                    }
                }
            }
        }
    } finally {
        [Console]::Write("$esc[?25h$esc[?1049l")
    }
}

function Write-ProgressLine([string]$text) {
    if ([Console]::IsOutputRedirected) { return }
    $w = 80
    try { $w = [Math]::Max(40, [Console]::WindowWidth - 1) } catch {}
    if ($text.Length -gt $w) { $text = $text.Substring(0, $w - 1) }
    [Console]::Write("`r" + $text.PadRight($w))
}

function Clear-ProgressLine {
    if ([Console]::IsOutputRedirected) { return }
    $w = 80
    try { $w = [Math]::Max(40, [Console]::WindowWidth - 1) } catch {}
    [Console]::Write("`r" + (" " * $w) + "`r")
}

function Copy-DirWithProgress([string]$srcDir, [string]$dstRoot, [string]$leafName) {
    $srcFull = $srcDir.TrimEnd('\', '/')
    $dstBase = Join-Path $dstRoot $leafName
    if (-not (Test-Path -LiteralPath $dstBase)) {
        New-Item -ItemType Directory -Force -Path $dstBase | Out-Null
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $maxBytes = [int64]209715200 # 200 MB
    if ($env:CLIP_MAX_COPY_BYTES -match '^[0-9]+$') { $maxBytes = [int64]$env:CLIP_MAX_COPY_BYTES }
    $totalBytes = [int64]0
    $files = New-Object System.Collections.Generic.List[object]
    $dirs = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($srcFull)

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        $entries = @(Get-ChildItem -LiteralPath $cur -Force -ErrorAction Stop)
        foreach ($e in $entries) {
            if ($e.PSIsContainer) {
                $dirs.Add($e.FullName)
                $stack.Push($e.FullName)
            } else {
                $totalBytes += [int64]$e.Length
                if ($totalBytes -gt $maxBytes) {
                    Clear-ProgressLine
                    $mb = [Math]::Round($totalBytes / 1MB, 1)
                    $limitMb = [Math]::Round($maxBytes / 1MB, 1)
                    throw ("已中止: 目錄總大小 ({0} MB) 超過上限 ({1} MB)。" -f $mb, $limitMb)
                }
                $files.Add($e)
            }
        }
        if ($sw.ElapsedMilliseconds -ge 100) {
            Write-ProgressLine ("[1/3] 掃描目錄中: {0} (已找到 {1} 個檔案)" -f $leafName, $files.Count)
            $sw.Restart()
        }
    }

    foreach ($d in $dirs) {
        $rel = $d.Substring($srcFull.Length).TrimStart('\', '/')
        $targetDir = Join-Path $dstBase $rel
        if (-not (Test-Path -LiteralPath $targetDir)) {
            New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
        }
    }

    $total = $files.Count
    $done = 0
    $sw.Restart()
    foreach ($f in $files) {
        $done++
        $rel = $f.FullName.Substring($srcFull.Length).TrimStart('\', '/')
        $dstFile = Join-Path $dstBase $rel
        $parent = Split-Path -Parent $dstFile
        if (-not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        [IO.File]::Copy($f.FullName, $dstFile, $true)
        if ($sw.ElapsedMilliseconds -ge 100 -or $done -eq $total) {
            $pct = if ($total -gt 0) { [int](($done * 100) / $total) } else { 100 }
            Write-ProgressLine ("[2/3] 複製中 {0}/{1} ({2}%) - {3}" -f $done, $total, $pct, $rel)
            $sw.Restart()
        }
    }
}

$rxDir = Resolve-RxDir
$tmpDir = Join-Path $rxDir "_tmp"
$unixTs = [int64](([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds)
$rand = Get-Random -Minimum 1000 -Maximum 9999
$id = "CLIP-$unixTs-$PID-$rand"
$hostName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { "" }
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$stageDir = Join-Path $tmpDir ($id + "_stage")
$stageData = Join-Path $stageDir "data"

$rxType = ""
$rxSource = "win"
$displayName = ""
$srcPath = ""
$size = [int64]0
$lines = 0
$preview = ""
$itemNames = New-Object System.Collections.Generic.List[string]
$textToClip = $null

try {
    New-Item -ItemType Directory -Force -Path $stageData | Out-Null

    if ($fromClipboard) {
        $rxSource = "win-clip"
        if ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
            $drop = [System.Windows.Forms.Clipboard]::GetFileDropList()
            foreach ($p in $drop) {
                if ($p -and (Test-Path -LiteralPath $p)) {
                    $targets.Add([string]$p)
                }
            }
            if ($targets.Count -eq 0) {
                throw "Clipboard FileDrop list has no accessible paths."
            }
        } elseif ([System.Windows.Forms.Clipboard]::ContainsText()) {
            $clipText = [System.Windows.Forms.Clipboard]::GetText()
            $bytes = $utf8NoBom.GetBytes($clipText)
            if ($bytes.Length -gt $maxTextBytes) {
                throw "Clipboard text ($($bytes.Length)B) exceeds limit ($($maxTextBytes)B)."
            }
            $stamp = Get-Date -Format "HHmmss"
            $fname = Sanitize-FileName ($(if ($customName) { $customName } else { "clip-$stamp.txt" }))
            [IO.File]::WriteAllBytes((Join-Path $stageData $fname), $bytes)
            $rxType = "text"
            $displayName = $fname
            $srcPath = Format-SrcDir (Get-Location).ProviderPath
            $size = [int64]$bytes.Length
            $lines = Get-LineCount $bytes
            $preview = Get-TextPreview $clipText 48
            $itemNames.Add($fname)
        } else {
            throw "Clipboard does not contain text or files."
        }
    }

    if ($rxType -eq "") {
        if ($targets.Count -eq 0 -and $pipeItems.Count -eq 0 -and -not [Console]::IsInputRedirected) {
            $pick = Select-ClipEntries -StartDir (Get-Location).ProviderPath
            if ($pick.Paths.Count -eq 0) {
                return
            }
            foreach ($pp in $pick.Paths) {
                $targets.Add([string]$pp)
            }
            if ($pick.ForceFile) {
                $forceFile = $true
            }
        }
        if ($targets.Count -eq 0) {
            $hasStdin = $false
            $bytes = $null
            $clipStr = $null

            if ($pipeItems.Count -gt 0) {
                $hasStdin = $true
                $allStrings = $true
                foreach ($pi in $pipeItems) {
                    if ($null -ne $pi -and -not ($pi -is [string])) {
                        $allStrings = $false
                        break
                    }
                }
                if ($allStrings) {
                    $clipStr = ($pipeItems -join [Environment]::NewLine)
                } else {
                    $clipStr = ($pipeItems | Out-String).TrimEnd("`r", "`n")
                }
                $bytes = $utf8NoBom.GetBytes($clipStr)
            } elseif ([Console]::IsInputRedirected) {
                $hasStdin = $true
                $inStream = [Console]::OpenStandardInput()
                $ms = New-Object System.IO.MemoryStream
                try {
                    $inStream.CopyTo($ms)
                    $bytes = $ms.ToArray()
                } finally {
                    $ms.Dispose()
                }
            }

            if ($hasStdin) {
                $stamp = Get-Date -Format "HHmmss"
                $srcPath = Format-SrcDir (Get-Location).ProviderPath
                if ($forceFile) {
                    $fname = Sanitize-FileName ($(if ($customName) { $customName } else { "stdin-$stamp.bin" }))
                    [IO.File]::WriteAllBytes((Join-Path $stageData $fname), $bytes)
                    $rxType = "file"
                    $displayName = $fname
                    $size = [int64]$bytes.Length
                    $itemNames.Add($fname)
                } else {
                    if ($bytes.Length -gt $maxTextBytes) {
                        throw "Buffer size ($($bytes.Length)B) exceeds limit ($($maxTextBytes)B); use -f."
                    }
                    if ($bytes.Length -gt 0 -and [Array]::IndexOf($bytes, [byte]0) -ge 0) {
                        throw "Binary / NUL byte detected; use -f to save as file."
                    }
                    if ($null -eq $clipStr) {
                        $clipStr = [System.Text.Encoding]::UTF8.GetString($bytes)
                    }
                    $fname = Sanitize-FileName ($(if ($customName) { $customName } else { "stdin-$stamp.txt" }))
                    [IO.File]::WriteAllBytes((Join-Path $stageData $fname), $bytes)
                    $rxType = "text"
                    $displayName = $fname
                    $size = [int64]$bytes.Length
                    $lines = Get-LineCount $bytes
                    $preview = Get-TextPreview $clipStr 48
                    $itemNames.Add($fname)
                    $textToClip = $clipStr
                }
            } else {
                Show-Usage
                exit 1
            }
        } else {
            # Resolve and validate all target paths
            $resolved = New-Object System.Collections.Generic.List[object]
            $seenNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            $commonSrc = ""
            $commonSet = $false
            $rxFull = [IO.Path]::GetFullPath($rxDir).TrimEnd('\') + '\'

            foreach ($rawT in $targets) {
                $cleanT = $rawT.TrimEnd('\', '/')
                if ($cleanT -match '^[A-Za-z]:$' -or $cleanT -eq "") {
                    throw "Invalid target path: $rawT"
                }
                if (-not (Test-Path -LiteralPath $cleanT)) {
                    throw "Target not found: $rawT"
                }
                $item = Get-Item -LiteralPath $cleanT -Force
                $full = $item.FullName.TrimEnd('\')
                if ($item.PSIsContainer -and ($full + '\').StartsWith($rxFull, [StringComparison]::OrdinalIgnoreCase) -and $rxSource -eq "win") {
                    throw "Cannot copy clip-rx directory into itself: $full"
                }
                $leaf = Split-Path -Leaf $full
                if ([string]::IsNullOrEmpty($leaf)) {
                    throw "Invalid target name: $rawT"
                }
                if (-not $seenNames.Add($leaf)) {
                    throw "Duplicate basename aborted: $leaf"
                }
                $parent = Split-Path -Parent $full
                $fmtParent = Format-SrcDir $parent
                if (-not $commonSet) {
                    $commonSrc = $fmtParent
                    $commonSet = $true
                } elseif ($fmtParent -ne $commonSrc) {
                    $commonSrc = ""
                }
                $resolved.Add([PSCustomObject]@{
                    Full = $full
                    Leaf = $leaf
                    IsDir = $item.PSIsContainer
                })
            }

            $srcPath = $commonSrc

            if ($resolved.Count -ge 2) {
                $rxType = "multi"
                $displayName = if ($customName) { $customName } else { "$($resolved.Count) items" }
                foreach ($r in $resolved) {
                    if ($r.IsDir) {
                        Copy-DirWithProgress -srcDir $r.Full -dstRoot $stageData -leafName $r.Leaf
                    } else {
                        Write-ProgressLine ("[2/3] 複製檔案: {0}" -f $r.Leaf)
                        Copy-Item -LiteralPath $r.Full -Destination (Join-Path $stageData $r.Leaf) -Force
                    }
                    $itemNames.Add($r.Leaf)
                }
                $size = Get-DirBytes $stageData
            } else {
                $one = $resolved[0]
                if ($one.IsDir) {
                    $rxType = "dir"
                    $displayName = if ($customName) { $customName } else { $one.Leaf }
                    Copy-DirWithProgress -srcDir $one.Full -dstRoot $stageData -leafName $one.Leaf
                    $itemNames.Add($one.Leaf)
                    $size = Get-DirBytes $stageData
                } elseif ($forceFile) {
                    $rxType = "file"
                    $fname = Sanitize-FileName ($(if ($customName) { $customName } else { $one.Leaf }))
                    Copy-Item -LiteralPath $one.Full -Destination (Join-Path $stageData $fname) -Force
                    $displayName = $fname
                    $itemNames.Add($fname)
                    $size = [int64](Get-Item -LiteralPath (Join-Path $stageData $fname) -Force).Length
                } else {
                    $bytes = [IO.File]::ReadAllBytes($one.Full)
                    if ($bytes.Length -gt $maxTextBytes) {
                        throw "Buffer size ($($bytes.Length)B) exceeds limit ($($maxTextBytes)B); use -f."
                    }
                    if ($bytes.Length -gt 0 -and [Array]::IndexOf($bytes, [byte]0) -ge 0) {
                        throw "Binary / NUL byte detected; use -f to save as file."
                    }
                    $fname = Sanitize-FileName ($(if ($customName) { $customName } else { $one.Leaf }))
                    [IO.File]::WriteAllBytes((Join-Path $stageData $fname), $bytes)
                    $clipStr = [System.Text.Encoding]::UTF8.GetString($bytes)
                    $rxType = "text"
                    $displayName = $fname
                    $itemNames.Add($fname)
                    $size = [int64]$bytes.Length
                    $lines = Get-LineCount $bytes
                    $preview = Get-TextPreview $clipStr 48
                    if ($rxSource -eq "win") {
                        $textToClip = $clipStr
                    }
                }
            }
        }
    }

    # Commit into next ring slot (scheme A: lock-free scan + atomic meta rename)
    $nextSeq = (Get-MaxSeq $rxDir) + 1
    $slot = [int]($nextSeq % $keepN)
    $slotDir = Join-Path $rxDir ([string]$slot)
    $slotData = Join-Path $slotDir "data"
    $metaPath = Join-Path $slotDir "meta.json"
    $metaTmp = Join-Path $stageDir "meta.tmp"

    New-Item -ItemType Directory -Force -Path $slotDir | Out-Null
    if (Test-Path -LiteralPath $slotData) {
        Remove-Item -LiteralPath $slotData -Recurse -Force
    }
    Move-Item -LiteralPath $stageData -Destination $slotData -Force

    $metaObj = [ordered]@{
        v = 2
        seq = $nextSeq
        slot = $slot
        ts = $unixTs
        id = $id
        type = $rxType
        source = $rxSource
        mode = "copy"
        data_dir = "data"
        name = $displayName
        size = $size
        lines = $lines
        items = @($itemNames.ToArray())
        preview = $preview
        host = $hostName
        src = $srcPath
    }
    $metaJson = $metaObj | ConvertTo-Json -Compress -Depth 4
    [IO.File]::WriteAllText($metaTmp, $metaJson, $utf8NoBom)
    Move-Item -LiteralPath $metaTmp -Destination $metaPath -Force

    Write-ProgressLine "[3/3] 寫入剪貼簿..."
    # Only overwrite system clipboard when source is "win" (not -FromClipboard snapshot)
    if ($rxSource -eq "win") {
        if ($rxType -eq "text") {
            if ([string]::IsNullOrEmpty($textToClip)) {
                [System.Windows.Forms.Clipboard]::Clear()
            } else {
                [System.Windows.Forms.Clipboard]::SetText($textToClip)
            }
        } else {
            $clipPaths = New-Object System.Collections.Generic.List[string]
            foreach ($nm in $itemNames) {
                $clipPaths.Add((Join-Path $slotData $nm))
            }
            Set-ClipboardFiles ($clipPaths.ToArray())
        }
    }

    Clear-ProgressLine
    Write-Host ("Sent {0}: slot=#{1} source={2} name={3} items={4} size={5}" -f $rxType, $slot, $rxSource, $displayName, $itemNames.Count, $size)
} finally {
    if (Test-Path -LiteralPath $stageDir) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
