$ErrorActionPreference = 'Stop'

# 1. 取得所有 vmwp.exe，並各自記錄 PID 與 StartTime（加 10 秒緩衝避免同秒誤差）
$vmwpProcs = @(Get-Process vmwp -ErrorAction SilentlyContinue)
if ($vmwpProcs.Count -eq 0) {
    Write-Output 'FATAL|vmwp.exe not found'
    exit 2
}

$vmwpStartByPid = @{}
$earliestStart = [datetime]::MaxValue

foreach ($p in $vmwpProcs) {
    try {
        $st = $p.StartTime.AddSeconds(-10)
        $vmwpStartByPid[[int]$p.Id] = $st
        if ($st -lt $earliestStart) {
            $earliestStart = $st
        }
    }
    catch {
        # 若某個 vmwp 無法讀 StartTime，退回不限制時間下限
        $vmwpStartByPid[[int]$p.Id] = [datetime]::MinValue
        $earliestStart = [datetime]::MinValue
    }
}

# 2. 建構 FilterHashtable：若 earliestStart 有效就塞進去加速事件索引查詢
$filter = @{
    LogName = 'Microsoft-Windows-VHDMP-Operational'
    Id      = 17, 18
}
if ($earliestStart -ne [datetime]::MinValue) {
    $filter['StartTime'] = $earliestStart
}

$events = @(
    Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue |
    Where-Object {
        $evPid = [int]$_.ProcessId
        $vmwpStartByPid.ContainsKey($evPid) -and
        ($_.TimeCreated -ge $vmwpStartByPid[$evPid])
    } |
    Sort-Object RecordId
)

# 3. 依「PID + 正規化路徑（不分大小寫）」追蹤每個 VHD 的最新狀態
$stateByPidAndPath = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)

foreach ($ev in $events) {
    $msg = [string]$ev.Message
    # 支援一般磁碟機路徑與 \\?\ 長路徑前綴
    $m = [regex]::Match($msg, '(?i)(?:\\\\\?\\)?([A-Z]:\\[^"\r\n]*?\.(?:vhdx|vhd))')
    if (-not $m.Success) {
        continue
    }

    $rawPath = $m.Groups[1].Value.Trim()
    try {
        $normPath = [IO.Path]::GetFullPath($rawPath)
    }
    catch {
        $normPath = $rawPath
    }

    $evPid = [int]$ev.ProcessId
    $key = "$evPid|$normPath"

    $stateByPidAndPath[$key] = [pscustomobject]@{
        Pid     = $evPid
        Path    = $normPath
        EventId = $ev.Id
        Record  = $ev.RecordId
        Time    = $ev.TimeCreated
    }
}

# 4. 篩出最新狀態為 17 (attach) 的記錄，並判斷哪些 PID 屬於 WSL2
$attached = @(
    $stateByPidAndPath.Values |
    Where-Object { $_.EventId -eq 17 }
)

if ($attached.Count -eq 0) {
    Write-Output 'FATAL|No attached VHD paths found in VHDMP events'
    exit 2
}

# 識別 WSL2 vmwp PID（特徵：掛有 swap.vhdx 或系統 ext4.vhdx）
$wslPids = [System.Collections.Generic.HashSet[int]]::new()
foreach ($item in $attached) {
    if ($item.Path -imatch '\\swap\.vhdx$|\\ext4\.vhdx$') {
        [void]$wslPids.Add($item.Pid)
    }
}

# 若有找到明確的 WSL2 PID，就只保留它的 VHDX；否則全部輸出交給後續 Page 83 過濾
$finalItems = if ($wslPids.Count -gt 0) {
    @($attached | Where-Object { $wslPids.Contains($_.Pid) } | Sort-Object Path -Unique)
}
else {
    @($attached | Sort-Object Path -Unique)
}

# 5. 輸出：PATH|<pid>|<normalized_path>（或直接輸出路徑供後續接 Page 83）
foreach ($item in $finalItems) {
    $pathBytes = [Text.Encoding]::UTF8.GetBytes($item.Path)
    $pathB64 = [Convert]::ToBase64String($pathBytes)
    Write-Output "ATTACHED|$($item.Pid)|$pathB64|$($item.Path)"
}
