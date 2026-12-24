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
                        Copy-Item -LiteralPath $r.Full -Destination $stageData -Recurse -Force
                    } else {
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
                    Copy-Item -LiteralPath $one.Full -Destination $stageData -Recurse -Force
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

    Write-Host ("Sent {0}: slot=#{1} source={2} name={3} items={4} size={5}" -f $rxType, $slot, $rxSource, $displayName, $itemNames.Count, $size)
} finally {
    if (Test-Path -LiteralPath $stageDir) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
