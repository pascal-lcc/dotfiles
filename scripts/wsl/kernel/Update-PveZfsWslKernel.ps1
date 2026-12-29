param(
    [string]$GitHubRepo = "pascal-lcc/dotfiles",
    [string]$DistroName = "pve",
    [string]$Tag = "",
    [ValidateSet("", "Mirrored", "NAT", "VirtioProxy")]
    [string]$NetworkingMode = "",
    [ValidateSet("All", "TargetOnly")]
    [string]$ModuleScope = "All",
    [switch]$KeepOldKernels,
    [switch]$AutoShutdown,
    [switch]$IsRetry,
    [switch]$Unattended,
    [switch]$Help
)

if ($Help -or $args -contains "--help") {
    Write-Host @"
====================================================================
 腳本名稱：Update-PveZfsWslKernel.ps1
====================================================================
【主要功能】
1. 自動偵測最佳磁碟槽位 (優先使用 D:\Wsl，若無則降級至 C:\Wsl)。
2. 查詢指定 GitHub 儲存庫的最新（或 -Tag 指定）核心 Release。
3. 下載 bzImage-* 與 module-*.tgz 並透過 SHA256SUMS.txt 驗證完整性。
4. 智慧合併 %USERPROFILE%\.wslconfig（無 BOM UTF-8 + LF，保留額外設定、註解衝突舊值並備份 .bak）。
5. 預設將核心模組安裝至所有一般 WSL2 發行版（自動排除 docker-desktop* 與 WSL1）。
6. 僅在目標 ZFS/PVE 發行版檢查並安裝 zfsutils-linux、ipset，並封鎖 nfs-blkmap.service。
7. 有實際變更時詢問是否立即執行 wsl --shutdown 載入新核心。

【可用參數】
  -GitHubRepo <owner/repo>     預設：pascal-lcc/dotfiles
  -DistroName <name>           目標 PVE/ZFS 發行版名稱（預設：pve）
  -Tag <vX.Y.Z>                指定特定 Release Tag（留空則抓最新核心版）
  -ModuleScope All|TargetOnly  模組安裝範圍（預設：All，安裝至所有一般 WSL2）
  -KeepOldKernels              保留目錄中的舊版 bzImage 與 module 壓縮檔
  -AutoShutdown                略過確認直接執行 wsl --shutdown
====================================================================
"@ -ForegroundColor Cyan
    exit 0
}

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

function Download-VerifiedFile {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$OutFile,
        [string]$ExpectedSha256 = ""
    )

    $tmpFile = "$OutFile.tmp"
    if (Test-Path -LiteralPath $tmpFile) {
        Remove-Item -LiteralPath $tmpFile -Force
    }

    Invoke-WebRequest -Uri $Uri -OutFile $tmpFile -UseBasicParsing -Headers @{ "User-Agent" = "Update-PveZfsWslKernel" }

    if (!(Test-Path -LiteralPath $tmpFile) -or ((Get-Item -LiteralPath $tmpFile).Length -eq 0)) {
        Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        throw "下載檔案為空：$Uri"
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        $actualHash = (Get-FileHash -LiteralPath $tmpFile -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $ExpectedSha256.ToLowerInvariant()) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
            throw "SHA256 驗證失敗 ($(Split-Path -Leaf $OutFile))：預期 $ExpectedSha256，實際 $actualHash"
        }
    }

    Move-Item -LiteralPath $tmpFile -Destination $OutFile -Force
}

function Get-WslDistros {
    $prevWslUtf8 = $env:WSL_UTF8
    $prevConsoleEnc = [Console]::OutputEncoding
    try {
        $env:WSL_UTF8 = "1"
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $rawLines = wsl.exe --list --verbose 2>&1
    } finally {
        [Console]::OutputEncoding = $prevConsoleEnc
        if ($null -eq $prevWslUtf8) { Remove-Item Env:WSL_UTF8 -ErrorAction SilentlyContinue } else { $env:WSL_UTF8 = $prevWslUtf8 }
    }
    $distros = @()
    foreach ($line in $rawLines) {
        $clean = ($line -replace "`0", "").Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { continue }
        if ($clean -match '^NAME\s+STATE\s+VERSION$') { continue }
        $clean = $clean -replace '^\*\s*', ''
        if ($clean -match '^(?<Name>.+?)\s+(?<State>Running|Stopped|Installing|Converting)\s+(?<Version>[12])$') {
            $distros += [pscustomobject]@{
                Name    = $Matches['Name'].Trim()
                State   = $Matches['State'].Trim()
                Version = [int]$Matches['Version']
            }
        }
    }
    return $distros
}

Write-Host "[*] 正在檢查 WSL 系統環境..." -ForegroundColor Cyan

# 1. 檢查 WSL 是否已安裝
try {
    $null = wsl.exe --status 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "WSL 狀態異常"
    }
} catch {
    Write-Host "[-] 偵測到系統未安裝 WSL，或 WSL 狀態異常。" -ForegroundColor Red
    Write-Host "[!] 請先在 Windows 中啟用並安裝 WSL（例如執行：wsl --install），完成後重新開機再執行此腳本。" -ForegroundColor Yellow
    exit 1
}

# 2. 解析所有已安裝的 WSL 發行版（含狀態與 WSL1/WSL2 版本）
$allDistros = @(Get-WslDistros)
$installedNames = @($allDistros | ForEach-Object { $_.Name })

if ($allDistros.Count -eq 0) {
    Write-Host "[-] 系統中找不到任何已安裝的 WSL 分發版。" -ForegroundColor Red
    exit 1
}

if ($installedNames -notcontains $DistroName) {
    Write-Host "[-] 找不到指定的目標 ZFS/PVE 分發版 [$DistroName]。" -ForegroundColor Red
    Write-Host ""
    Write-Host "[?] 請從下列已安裝的 WSL 分發版中選擇主要 ZFS/PVE 目標：" -ForegroundColor Yellow

    for ($i = 0; $i -lt $allDistros.Count; $i++) {
        $idx = $i + 1
        $d = $allDistros[$i]
        Write-Host "  [$idx] $($d.Name) (WSL$($d.Version), $($d.State))" -ForegroundColor Cyan
    }
    $quitIdx = $allDistros.Count + 1
    Write-Host "  [$quitIdx] 取消並離開 (Quit)" -ForegroundColor Gray
    Write-Host ""

    $choice = Read-Host "請輸入選項編號 [1-$quitIdx]"
    if ($choice -eq "$quitIdx" -or [string]::IsNullOrWhiteSpace($choice)) {
        Write-Host "[*] 已取消操作，結束離開。" -ForegroundColor Yellow
        exit 0
    }

    $selectedIdx = 0
    if ([int]::TryParse($choice, [ref]$selectedIdx) -and $selectedIdx -ge 1 -and $selectedIdx -le $allDistros.Count) {
        $DistroName = $allDistros[$selectedIdx - 1].Name
        Write-Host "[+] 已切換主要目標 Distro 為：$DistroName" -ForegroundColor Green
    } else {
        Write-Host "[-] 輸入無效，結束離開。" -ForegroundColor Red
        exit 1
    }
}

Write-Host "[+] WSL 環境檢查通過，主要 ZFS/PVE 目標：$DistroName（模組安裝範圍：$ModuleScope）" -ForegroundColor Green

# 3. 決定 D 槽或 C 槽基礎路徑
$BaseDir = if (Test-Path "D:\") { "D:\Wsl" } else { "C:\Wsl" }
$DiskDir = "$BaseDir\disk"
$KernelDir = "$BaseDir\kernel"

New-Item -ItemType Directory -Force -Path $DiskDir, $KernelDir | Out-Null
Write-Host "[+] 基礎路徑：$BaseDir（核心目錄：$KernelDir）" -ForegroundColor Green

# 4. 查詢 GitHub Release
Write-Host "[*] 正在查詢 $GitHubRepo 的核心 Release..." -ForegroundColor Cyan
$ghHeaders = @{ "User-Agent" = "Update-PveZfsWslKernel" }

try {
    if (-not [string]::IsNullOrWhiteSpace($Tag)) {
        $apiUrl = "https://api.github.com/repos/$GitHubRepo/releases/tags/$Tag"
        $releaseInfo = Invoke-RestMethod -Uri $apiUrl -Headers $ghHeaders -UseBasicParsing
    } else {
        $apiUrl = "https://api.github.com/repos/$GitHubRepo/releases?per_page=50"
        $releases = Invoke-RestMethod -Uri $apiUrl -Headers $ghHeaders -UseBasicParsing
        $releaseInfo = $releases | Where-Object {
            (-not $_.draft) -and (-not $_.prerelease) -and ($_.assets | Where-Object { $_.name -match '^bzImage-' })
        } | Select-Object -First 1
    }

    if ($null -eq $releaseInfo) {
        throw "找不到包含 bzImage-* 資產的正式 Release。"
    }

    $latestTag = $releaseInfo.tag_name
    Write-Host "[+] 鎖定 Release Tag：$latestTag" -ForegroundColor Green

    $kernelAsset = $releaseInfo.assets | Where-Object { $_.name -match '^bzImage-' } | Select-Object -First 1
    $moduleAsset = $releaseInfo.assets | Where-Object { $_.name -match '^module-.*\.tgz$' } | Select-Object -First 1
    $sumAsset    = $releaseInfo.assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1

    if ($null -eq $kernelAsset) {
        throw "在 Release $latestTag 中找不到 bzImage-* 檔案。"
    }
} catch {
    Write-Host "[-] 無法取得 GitHub Release 資訊：$_" -ForegroundColor Red
    exit 1
}

# 5. 下載 SHA256SUMS.txt（若有）並驗證/下載核心與模組壓縮檔
$shaMap = @{}
if ($null -ne $sumAsset) {
    try {
        $sumResp = Invoke-WebRequest -Uri $sumAsset.browser_download_url -Headers $ghHeaders -UseBasicParsing
        $sumText = if ($sumResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($sumResp.Content) } else { [string]$sumResp.Content }
        $sumText = $sumText.TrimStart([char]0xFEFF)
        foreach ($line in ($sumText -split "`r?`n")) {
            if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
                $shaMap[$Matches[2].Trim()] = $Matches[1].ToLowerInvariant()
            }
        }
    } catch {
        Write-Host "[!] 無法讀取 SHA256SUMS.txt，將略過雜湊比對：$_" -ForegroundColor Yellow
    }
}

$NeedWslRestart = $false

$kernelName = $kernelAsset.name
$TargetKernelPath = Join-Path $KernelDir $kernelName
$expectedKernelSha = if ($shaMap.ContainsKey($kernelName)) { $shaMap[$kernelName] } else { "" }

$needDownloadKernel = $true
if ((Test-Path -LiteralPath $TargetKernelPath) -and ((Get-Item -LiteralPath $TargetKernelPath).Length -gt 0)) {
    if (-not [string]::IsNullOrWhiteSpace($expectedKernelSha)) {
        $localKernelSha = (Get-FileHash -LiteralPath $TargetKernelPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($localKernelSha -eq $expectedKernelSha) {
            Write-Host "[+] 本地核心已存在且 SHA256 吻合：$TargetKernelPath" -ForegroundColor Yellow
            $needDownloadKernel = $false
        } else {
            Write-Host "[!] 本地核心 SHA256 不符，重新下載：$kernelName" -ForegroundColor Yellow
        }
    } else {
        Write-Host "[+] 本地已存在相同檔名核心：$TargetKernelPath" -ForegroundColor Yellow
        $needDownloadKernel = $false
    }
}

if ($needDownloadKernel) {
    Write-Host "[*] 下載核心檔案至 $TargetKernelPath ..." -ForegroundColor Cyan
    Download-VerifiedFile -Uri $kernelAsset.browser_download_url -OutFile $TargetKernelPath -ExpectedSha256 $expectedKernelSha
    $NeedWslRestart = $true
}

$HasModule = ($null -ne $moduleAsset)
$TargetModulePath = ""
$moduleName = ""
$pkgVer = ""

if ($HasModule) {
    $moduleName = $moduleAsset.name
    $TargetModulePath = Join-Path $KernelDir $moduleName
    $pkgVer = $moduleName -replace '^module-', '' -replace '\.tgz$', ''
    $expectedModuleSha = if ($shaMap.ContainsKey($moduleName)) { $shaMap[$moduleName] } else { "" }

    $needDownloadModule = $true
    if ((Test-Path -LiteralPath $TargetModulePath) -and ((Get-Item -LiteralPath $TargetModulePath).Length -gt 0)) {
        if (-not [string]::IsNullOrWhiteSpace($expectedModuleSha)) {
            $localModuleSha = (Get-FileHash -LiteralPath $TargetModulePath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($localModuleSha -eq $expectedModuleSha) {
                Write-Host "[+] 本地模組壓縮檔已存在且 SHA256 吻合：$TargetModulePath" -ForegroundColor Yellow
                $needDownloadModule = $false
            } else {
                Write-Host "[!] 本地模組 SHA256 不符，重新下載：$moduleName" -ForegroundColor Yellow
            }
        } else {
            Write-Host "[+] 本地已存在模組壓縮檔：$TargetModulePath" -ForegroundColor Yellow
            $needDownloadModule = $false
        }
    }

    if ($needDownloadModule) {
        Write-Host "[*] 下載模組壓縮檔至 $TargetModulePath ..." -ForegroundColor Cyan
        Download-VerifiedFile -Uri $moduleAsset.browser_download_url -OutFile $TargetModulePath -ExpectedSha256 $expectedModuleSha
    }
} else {
    Write-Host "[!] 此 Release 未包含 module-*.tgz，僅更新核心映像檔。" -ForegroundColor Yellow
}

# 6. 智慧合併並產生無 BOM UTF-8 + LF 的 .wslconfig（保留使用者額外設定、註解衝突舊值）
function Merge-WslConfig {
    param(
        [string]$ExistingContent,
        [Parameter(Mandatory = $true)]$ManagedSections
    )

    $applied = @{}
    foreach ($sec in $ManagedSections.Keys) {
        $applied[$sec] = @{}
    }

    $overriddenLog = New-Object System.Collections.Generic.List[string]
    $addedLog      = New-Object System.Collections.Generic.List[string]
    $outLines      = New-Object System.Collections.Generic.List[string]

    function Flush-SectionMissingKeys {
        param(
            [string]$SectionName,
            $SectionsMap,
            $AppliedMap,
            $LinesList,
            $AddedList
        )
        if ([string]::IsNullOrWhiteSpace($SectionName)) { return }
        if (-not $SectionsMap.Contains($SectionName)) { return }

        $secMap = $SectionsMap[$SectionName]
        foreach ($k in $secMap.Keys) {
            if (-not $AppliedMap[$SectionName].ContainsKey($k)) {
                if (-not [string]::IsNullOrWhiteSpace($secMap[$k].Comment)) {
                    $LinesList.Add($secMap[$k].Comment)
                }
                $LinesList.Add($secMap[$k].Line)
                $AppliedMap[$SectionName][$k] = $true
                $AddedList.Add("[$SectionName] $($secMap[$k].Line)")
            }
        }
    }

    $currentSection = ""
    if (-not [string]::IsNullOrEmpty($ExistingContent)) {
        $trimmed = $ExistingContent -replace "(\r?\n)+$", ""
        $lines = $trimmed -split "\r?\n"

        foreach ($line in $lines) {
            # 1. 偵測區段標頭 [section]（大小寫不敏感）
            if ($line -match '^\s*\[([^\]]+)\]\s*$') {
                Flush-SectionMissingKeys -SectionName $currentSection -SectionsMap $ManagedSections -AppliedMap $applied -LinesList $outLines -AddedList $addedLog
                $currentSection = $Matches[1].Trim().ToLowerInvariant()
                $outLines.Add($line)
                continue
            }

            # 2. 偵測非註解的 key = value 設定行
            if ((-not [string]::IsNullOrWhiteSpace($currentSection)) -and
                $ManagedSections.Contains($currentSection) -and
                ($line -match '^(?<indent>\s*)(?<key>[A-Za-z0-9_.-]+)\s*=\s*(?<val>.*)$')) {

                $indent   = $Matches['indent']
                $rawKey   = $Matches['key']
                $rawVal   = $Matches['val']
                $keyLower = $rawKey.ToLowerInvariant()
                $secMap   = $ManagedSections[$currentSection]

                if ($secMap.Contains($keyLower)) {
                    $desired = $secMap[$keyLower]
                    if (-not $applied[$currentSection].ContainsKey($keyLower)) {
                        if ($rawVal.Trim().ToLowerInvariant() -eq $desired.Value.Trim().ToLowerInvariant()) {
                            # 值與我們的設定一致，原樣保留
                            $outLines.Add($line)
                        } else {
                            # 衝突時：註解使用者原本的設定，並以我們的設定覆蓋
                            $outLines.Add("${indent}# [overridden by Update-PveZfsWslKernel] $($line.Trim())")
                            $outLines.Add("${indent}$($desired.Line)")
                            $overriddenLog.Add("[$currentSection] $($line.Trim())  -->  $($desired.Line)")
                        }
                        $applied[$currentSection][$keyLower] = $true
                    } else {
                        # 同 section 內若重複出現相同 managed key，註解掉避免設定歧義
                        $outLines.Add("${indent}# [duplicate overridden by Update-PveZfsWslKernel] $($line.Trim())")
                    }
                    continue
                }
            }

            # 3. 使用者既有的其他設定、註解、空行或其他 section 一律原樣保留
            $outLines.Add($line)
        }

        Flush-SectionMissingKeys -SectionName $currentSection -SectionsMap $ManagedSections -AppliedMap $applied -LinesList $outLines -AddedList $addedLog
    }

    # 4. 補上使用者原本完全沒有的 managed section（例如全新檔案，或原本沒有 [experimental]）
    foreach ($sec in $ManagedSections.Keys) {
        $secMap = $ManagedSections[$sec]
        $hasUnapplied = $false
        foreach ($k in $secMap.Keys) {
            if (-not $applied[$sec].ContainsKey($k)) {
                $hasUnapplied = $true
                break
            }
        }
        if ($hasUnapplied) {
            if ($outLines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($outLines[$outLines.Count - 1])) {
                $outLines.Add("")
            }
            $outLines.Add("[$sec]")
            Flush-SectionMissingKeys -SectionName $sec -SectionsMap $ManagedSections -AppliedMap $applied -LinesList $outLines -AddedList $addedLog
        }
    }

    return [pscustomobject]@{
        Content    = (($outLines -join "`n") + "`n")
        Overridden = $overriddenLog
        Added      = $addedLog
    }
}

Write-Host "[*] 正在計算硬體規格並合併 .wslconfig..." -ForegroundColor Cyan
$winCpu = [int]$env:NUMBER_OF_PROCESSORS
$totalBytes = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
$totalGb = [int]($totalBytes / 1GB)

$wslCpu = [Math]::Max(2, $winCpu - 2)
$wslMemGb = [int]($totalGb * 0.75)
$zfsMax = [long]($wslMemGb * 0.75 * 1GB)
$zfsMin = [long]($wslMemGb * 0.25 * 1GB)
$wslSwapGb = [int]($totalGb * 0.2)


$selectedNetMode = $NetworkingMode
if ([string]::IsNullOrWhiteSpace($selectedNetMode)) {
    if ($Unattended) {
        $selectedNetMode = "Mirrored"
    } else {
        $ansMode = Read-Host "請選擇 WSL2 networkingMode [Mirrored/NAT/VirtioProxy] (預設: Mirrored)"
    if ([string]::IsNullOrWhiteSpace($ansMode)) {
        $selectedNetMode = "Mirrored"
        } else {
            $selectedNetMode = $ansMode.Trim()
        }
    }
}
Write-Host "[+] 使用 networkingMode: $selectedNetMode" -ForegroundColor Green

$escapedKernelPath = $TargetKernelPath.Replace('\', '\\')
$kernelCmdLineVal = "elevator=none sysctl.vm.vfs_cache_pressure=50 sysctl.vm.swappiness=10 zfs.zfs_arc_max=$zfsMax zfs.zfs_arc_min=$zfsMin zfs.zfs_arc_meta_limit_percent=75"

$managedSections = [ordered]@{
    "wsl2" = [ordered]@{
        "memory"               = @{ Value = "${wslMemGb}GB";        Line = "memory=${wslMemGb}GB";               Comment = "" }
        "processors"           = @{ Value = "$wslCpu";              Line = "processors=$wslCpu";                 Comment = "" }
        "kernel"               = @{ Value = "$escapedKernelPath";   Line = "kernel=$escapedKernelPath";          Comment = "" }
        "swap"                 = @{ Value = "${wslSwapGb}GB";       Line = "swap=${wslSwapGb}GB";                Comment = "" }
        "nestedvirtualization" = @{ Value = "true";                 Line = "nestedVirtualization=true";          Comment = "" }
        "networkingmode"       = @{ Value = "$selectedNetMode";       Line = "networkingMode=$selectedNetMode";      Comment = "" }
        "ipv6"                 = @{ Value = "false";                Line = "ipv6=false";                         Comment = "" }
        "dhcp"                 = @{ Value = "false";                Line = "dhcp=false";                         Comment = "" }
        "kernelcommandline"    = @{ Value = "$kernelCmdLineVal";    Line = "kernelCommandLine = $kernelCmdLineVal"; Comment = "# ZFS ARC 自動根據分配的記憶體調整" }
    }
    "experimental" = [ordered]@{
        "dnstunneling"         = @{ Value = "false";                Line = "dnsTunneling=false";                 Comment = "" }
        "automemoryreclaim"    = @{ Value = "gradual";              Line = "autoMemoryReclaim=gradual";          Comment = "" }
        "hostaddressloopback"  = @{ Value = "true";                 Line = "hostAddressLoopback=true";           Comment = "" }
        "sparsevhd"            = @{ Value = "true";                 Line = "sparseVhd=true";                     Comment = "" }
    }
}

$wslConfigPath = "$env:USERPROFILE\.wslconfig"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

if (Test-Path -LiteralPath $wslConfigPath) {
    $oldConfigRaw = [System.IO.File]::ReadAllText($wslConfigPath, [System.Text.Encoding]::UTF8)
    $oldConfigNormalized = ($oldConfigRaw -replace "`r`n", "`n").TrimEnd("`n") + "`n"

    $mergeResult = Merge-WslConfig -ExistingContent $oldConfigRaw -ManagedSections $managedSections
    $configContent = $mergeResult.Content

    if ($oldConfigNormalized -ne $configContent) {
        $wslConfigBak = "$wslConfigPath.bak"
        Copy-Item -LiteralPath $wslConfigPath -Destination $wslConfigBak -Force
        [System.IO.File]::WriteAllText($wslConfigPath, $configContent, $utf8NoBom)

        Write-Host "[+] 已合併更新 .wslconfig（${totalGb}GB RAM 系統，原檔已備份至 $wslConfigBak）" -ForegroundColor Green
        if ($mergeResult.Overridden.Count -gt 0) {
            Write-Host "[*] 以下原有設定與新核心需求衝突，已註解保留並套用新值：" -ForegroundColor Yellow
            foreach ($item in $mergeResult.Overridden) {
                Write-Host "    $item" -ForegroundColor Yellow
            }
        }
        if ($mergeResult.Added.Count -gt 0) {
            Write-Host "[*] 以下為新增的必要設定（原有其他設定皆已保留）：" -ForegroundColor Cyan
            foreach ($item in $mergeResult.Added) {
                Write-Host "    $item" -ForegroundColor Cyan
            }
        }
        $NeedWslRestart = $true
    } else {
        Write-Host "[+] .wslconfig 內容已是最新（既有個人設定已保留），無需覆寫。" -ForegroundColor Yellow
    }
} else {
    $mergeResult = Merge-WslConfig -ExistingContent "" -ManagedSections $managedSections
    [System.IO.File]::WriteAllText($wslConfigPath, $mergeResult.Content, $utf8NoBom)
    Write-Host "[+] 已建立全新 .wslconfig（${totalGb}GB RAM 系統）" -ForegroundColor Green
    $NeedWslRestart = $true
}

$failedModuleDistros = New-Object System.Collections.Generic.List[string]

# 7. 將核心模組安裝至目標 / 所有一般 WSL2 發行版（自動排除 docker-desktop* 與 WSL1）
if ($HasModule -and (Test-Path -LiteralPath $TargetModulePath)) {
    if ($ModuleScope -eq "All") {
        $moduleTargets = @(
            $allDistros | Where-Object {
                ($_.Version -eq 2) -and ($_.Name -notmatch '^docker-desktop')
            }
        )
    } else {
        $moduleTargets = @($allDistros | Where-Object { $_.Name -eq $DistroName })
    }

    Write-Host "[*] 準備檢查並安裝核心模組 ($pkgVer) 至 $($moduleTargets.Count) 個 WSL2 發行版..." -ForegroundColor Cyan

    foreach ($target in $moduleTargets) {
        $dName = $target.Name
        $wasStopped = ($target.State -eq "Stopped")

        wsl.exe -d $dName -u root test -f "/lib/modules/$pkgVer/modules.dep"
        if ($LASTEXITCODE -ne 0) {
            if ($pkgVer -notmatch '^[0-9A-Za-z._+-]+$') {
                Write-Host "[-] 不合法的核心模組版本名稱：$pkgVer" -ForegroundColor Red
                exit 1
            }
            Write-Host "[*] [$dName] 正在透過 Stdin 安裝模組至 /lib/modules/$pkgVer ..." -ForegroundColor Cyan
            $wslExe = Join-Path $env:SystemRoot "System32\wsl.exe"
            if (-not (Test-Path -LiteralPath $wslExe)) { $wslExe = "wsl.exe" }
            $remoteCmd = "export PATH=/usr/local/sbin:/usr/sbin:/sbin:`$PATH && mkdir -p /lib/modules && tar --no-same-owner -xzf - -C /lib/modules && depmod -a '$pkgVer'"
            $safeDistroArg = if ($dName -match '\s') { '"' + $dName + '"' } else { $dName }

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $wslExe
            $psi.Arguments = "-d $safeDistroArg -u root --exec sh -c `"$remoteCmd`""
            $psi.UseShellExecute = $false
            $psi.RedirectStandardInput = $true

            $proc = $null
            $fs = $null
            $installExit = 1
            try {
                $proc = [System.Diagnostics.Process]::Start($psi)
                $fs = [System.IO.File]::OpenRead($TargetModulePath)
                try {
                    $fs.CopyTo($proc.StandardInput.BaseStream)
                    $proc.StandardInput.BaseStream.Flush()
                } catch [System.IO.IOException] {
                    # wsl.exe 提前退出時交由後方 ExitCode 報錯
                } finally {
                    $proc.StandardInput.BaseStream.Close()
                }
                $proc.WaitForExit()
                $installExit = $proc.ExitCode
            } finally {
                if ($null -ne $fs) { $fs.Dispose() }
                if ($null -ne $proc) { $proc.Dispose() }
            }

            if ($installExit -ne 0) {
                Write-Host "[-] [$dName] 模組解壓或 depmod 失敗 (exit=$installExit)，將於流程結束前提供補救。" -ForegroundColor Red
                $failedModuleDistros.Add($dName)
                continue
            }
            Write-Host "[+] [$dName] 核心模組 $pkgVer 安裝完成。" -ForegroundColor Green
            $NeedWslRestart = $true
        } else {
            Write-Host "[+] [$dName] 已存在 /lib/modules/$pkgVer/modules.dep，略過。" -ForegroundColor Yellow
        }

        # 若該發行版原本是 Stopped 且暫不執行全機 wsl --shutdown，可先維持不額外常駐
        if ($wasStopped -and (-not $NeedWslRestart)) {
            wsl.exe --terminate $dName *> $null
        }
    }
}

# 8. 僅在主要 ZFS/PVE 發行版 ($DistroName) 檢查 ZFS/ipset 工具與封鎖 nfs-blkmap.service
Write-Host "[*] 檢查主要目標 [$DistroName] 內的 ZFS / ipset 工具與 nfs-blkmap.service..." -ForegroundColor Cyan
$postCheckScript = @'
#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/local/sbin:/usr/sbin:/sbin:$PATH"

# 1. 檢查並安裝必要使用者空間工具 (ZFS 工具 + ipset)
MISSING_PKGS=()
PKG_MGR=""

if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
    command -v zpool >/dev/null 2>&1 || MISSING_PKGS+=("zfsutils-linux")
    command -v ipset >/dev/null 2>&1 || MISSING_PKGS+=("ipset")
elif command -v pacman >/dev/null 2>&1; then
    PKG_MGR="pacman"
    command -v zpool >/dev/null 2>&1 || MISSING_PKGS+=("zfs-utils")
    command -v ipset >/dev/null 2>&1 || MISSING_PKGS+=("ipset")
elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
    command -v zpool >/dev/null 2>&1 || MISSING_PKGS+=("zfs")
    command -v ipset >/dev/null 2>&1 || MISSING_PKGS+=("ipset")
elif command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
    command -v zpool >/dev/null 2>&1 || MISSING_PKGS+=("zfs")
    command -v ipset >/dev/null 2>&1 || MISSING_PKGS+=("ipset")
fi

if (( ${#MISSING_PKGS[@]} > 0 )); then
    echo "[WSL] 缺少工具套件，準備安裝：${MISSING_PKGS[*]}"
    case "$PKG_MGR" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y
            apt-get install -y "${MISSING_PKGS[@]}"
            ;;
        pacman)
            pacman -Sy --noconfirm "${MISSING_PKGS[@]}"
            ;;
        dnf)
            dnf install -y "${MISSING_PKGS[@]}"
            ;;
        apk)
            apk add "${MISSING_PKGS[@]}"
            ;;
    esac
elif [[ -z "$PKG_MGR" ]]; then
    echo "[WARNING] 未知的套件管理器；請確認 zpool 與 ipset 已手動安裝。"
else
    echo "[WSL] zpool 與 ipset 皆已就緒。"
fi

# 2. PVE 環境停用並封鎖 nfs-blkmap.service（無 pNFS 環境避免啟動報錯）
if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    if command -v pveversion >/dev/null 2>&1 || command -v pve-firewall >/dev/null 2>&1; then
        if systemctl list-unit-files --no-legend nfs-blkmap.service 2>/dev/null | grep '^nfs-blkmap\.service' >/dev/null; then
            blkmap_state="$(systemctl is-enabled nfs-blkmap.service 2>/dev/null || true)"
            if [[ "$blkmap_state" != "masked" ]]; then
                echo "[WSL] 偵測到 nfs-blkmap.service 狀態為 '${blkmap_state:-unknown}'，執行 disable --now 與 mask..."
                systemctl disable --now nfs-blkmap.service >/dev/null 2>&1 || true
                systemctl mask nfs-blkmap.service
                echo "[WSL] 已封鎖 nfs-blkmap.service。"
            else
                echo "[WSL] nfs-blkmap.service 已是 masked，略過。"
            fi
        else
            echo "[WSL] 系統未安裝 nfs-blkmap.service，略過。"
        fi
    else
        echo "[WSL] 非 PVE 環境（找不到 pveversion/pve-firewall），略過 nfs-blkmap.service 封鎖。"
    fi
else
    echo "[WSL] 目前非 systemd 環境，略過 nfs-blkmap.service 處理。"
fi
'@

$wslExe = Join-Path $env:SystemRoot "System32\wsl.exe"
if (-not (Test-Path -LiteralPath $wslExe)) { $wslExe = "wsl.exe" }
$safeDistroArg = if ($DistroName -match '\s') { '"' + $DistroName + '"' } else { $DistroName }
$cleanPostScript = ($postCheckScript.TrimStart([char]0xFEFF) -replace "`r`n", "`n") + "`n"
$utf8NoBomBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($cleanPostScript)
$postB64 = [Convert]::ToBase64String($utf8NoBomBytes)

$psiPost = New-Object System.Diagnostics.ProcessStartInfo
$psiPost.FileName = $wslExe
$psiPost.Arguments = "-d $safeDistroArg -u root --exec sh -c `"printf '%s' '$postB64' | base64 -d | bash -s`""
$psiPost.UseShellExecute = $false
$psiPost.CreateNoWindow = $true

$postProc = $null
$postExit = 1
try {
    $postProc = [System.Diagnostics.Process]::Start($psiPost)
    $postProc.WaitForExit()
    $postExit = $postProc.ExitCode
} finally {
    if ($null -ne $postProc) { $postProc.Dispose() }
}

if ($postExit -ne 0) {
    Write-Host "[-] [$DistroName] 檢查工具或設定 nfs-blkmap.service 時發生錯誤 (exit=$postExit)。" -ForegroundColor Red
    exit 1
}

# 9. 清理舊版核心與模組暫存檔（除非指定 -KeepOldKernels）
if (-not $KeepOldKernels) {
    Get-ChildItem -LiteralPath $KernelDir -File | Where-Object {
        ($_.Name -like 'bzImage-*' -or $_.Name -like 'module-*.tgz') -and
        ($_.Name -ne $kernelName) -and
        ($_.Name -ne $moduleName)
    } | ForEach-Object {
        Write-Host "[*] 清理舊版產物：$($_.Name)" -ForegroundColor Gray
        Remove-Item -LiteralPath $_.FullName -Force
    }
}

# 9.5 若有發行版核心模組安裝失敗，統一詢問是否執行補救或顯示手動指令
if ($failedModuleDistros.Count -gt 0) {
    $isTempBootstrap = $false
    $currentScriptPath = $PSCommandPath
    if (-not [string]::IsNullOrWhiteSpace($currentScriptPath)) {
        $tempBase = [System.IO.Path]::GetFullPath($env:TEMP)
        $fullScript = [System.IO.Path]::GetFullPath($currentScriptPath)
        if ($fullScript.StartsWith($tempBase, [System.StringComparison]::OrdinalIgnoreCase)) {
            $isTempBootstrap = $true
        }
    }

    $localKernelScript = $null
    if (-not $isTempBootstrap -and -not [string]::IsNullOrWhiteSpace($currentScriptPath) -and (Test-Path -LiteralPath $currentScriptPath)) {
        $localKernelScript = $currentScriptPath
    }

    Write-Host ""
    Write-Host "[!] 以下 WSL2 發行版核心模組安裝失敗：$($failedModuleDistros -join ', ')" -ForegroundColor Yellow

    if ($localKernelScript) {
        $manualCmd = @"
wsl --shutdown
& "$localKernelScript" -DistroName "$DistroName" -ModuleScope "$ModuleScope" -NetworkingMode "$selectedNetMode"
"@
    } else {
        $manualCmd = @"
`$tmp = Join-Path `$env:TEMP "PveKernelFix"
New-Item -ItemType Directory -Force -Path `$tmp | Out-Null
try {
    wsl --shutdown
    `$s = Join-Path `$tmp "Update-PveZfsWslKernel.ps1"
    Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$GitHubRepo/main/scripts/wsl/kernel/Update-PveZfsWslKernel.ps1" -OutFile `$s -UseBasicParsing
    & `$s -DistroName "$DistroName" -ModuleScope "$ModuleScope" -NetworkingMode "$selectedNetMode"
} finally {
    Remove-Item -Recurse -Force `$tmp -ErrorAction SilentlyContinue
}
"@
    }

    if (-not $IsRetry -and -not $Unattended) {
        Write-Host "[!] 補救動作將先執行 wsl --shutdown（會關閉目前所有執行中的 WSL 實例），再重新補裝失敗的模組。" -ForegroundColor Yellow
        $ansFix = Read-Host "是否立即執行補救動作？ [y/N]"
        if ($ansFix -match '^(y|yes)$') {
            Write-Host "[*] 正在執行 wsl --shutdown..." -ForegroundColor Cyan
            wsl.exe --shutdown
            if ($localKernelScript) {
                Write-Host "[*] 偵測到本機腳本，重新執行補裝：$localKernelScript" -ForegroundColor Cyan
                $global:LASTEXITCODE = 0
                & $localKernelScript -GitHubRepo $GitHubRepo -DistroName $DistroName -Tag $Tag -NetworkingMode $selectedNetMode -ModuleScope $ModuleScope -KeepOldKernels:$KeepOldKernels -AutoShutdown:$AutoShutdown -IsRetry
                exit $LASTEXITCODE
            } else {
                Write-Host "[*] 下載核心更新腳本至暫存區進行補裝..." -ForegroundColor Cyan
                $tmpFix = Join-Path $env:TEMP "PveKernelFix"
                New-Item -ItemType Directory -Force -Path $tmpFix | Out-Null
                $retryExit = 1
                try {
                    $tmpScript = Join-Path $tmpFix "Update-PveZfsWslKernel.ps1"
                    Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$GitHubRepo/main/scripts/wsl/kernel/Update-PveZfsWslKernel.ps1" -OutFile $tmpScript -UseBasicParsing
                    $global:LASTEXITCODE = 0
                    & $tmpScript -GitHubRepo $GitHubRepo -DistroName $DistroName -Tag $Tag -NetworkingMode $selectedNetMode -ModuleScope $ModuleScope -KeepOldKernels:$KeepOldKernels -AutoShutdown:$AutoShutdown -IsRetry
                    $retryExit = $LASTEXITCODE
                } finally {
                    Remove-Item -Recurse -Force $tmpFix -ErrorAction SilentlyContinue
                }
                exit $retryExit
            }
        }
    } else {
        Write-Host "[-] 重試後仍有發行版模組安裝失敗。" -ForegroundColor Red
    }

    Write-Host "[*] 請於存檔後手動執行以下補救指令：" -ForegroundColor Cyan
    Write-Host $manualCmd -ForegroundColor Cyan
    exit 1
}

# 10. 詢問或自動執行 wsl --shutdown 載入新核心
if ($NeedWslRestart) {
    $runningList = @((Get-WslDistros | Where-Object { $_.State -eq "Running" }) | ForEach-Object { $_.Name })
    $otherRunning = @($runningList | Where-Object { $_ -ne $DistroName })

    Write-Host ""
    Write-Host "[!] 核心或模組已更新，需要執行 wsl --shutdown 才會載入新核心 ($latestTag / $pkgVer)。" -ForegroundColor Yellow

    $doShutdown = $false
    if ($AutoShutdown -or $otherRunning.Count -eq 0) {
        if ($otherRunning.Count -eq 0) {
            if ($runningList.Count -gt 0) {
                Write-Host "[*] 僅有本次安裝目標 [$($runningList -join ', ')] 在背景執行，等待 2 秒後自動執行 wsl --shutdown..." -ForegroundColor Cyan
            } else {
                Write-Host "[*] 目前無執行中的 WSL 發行版，等待 2 秒後自動執行 wsl --shutdown 以載入新核心..." -ForegroundColor Cyan
            }
            Start-Sleep -Seconds 2
        }
        $doShutdown = $true
    } else {
        Write-Host "[!] 偵測到其他執行中的 WSL 發行版（將會被關閉）：$($otherRunning -join ', ')" -ForegroundColor Yellow
        $ans = Read-Host "是否現在執行 wsl --shutdown？ [y/N]"
        if ($ans -match '^(y|yes)$') {
            $doShutdown = $true
        }
    }

    if ($doShutdown) {
        Write-Host "[*] 正在執行 wsl --shutdown..." -ForegroundColor Cyan
        wsl.exe --shutdown
        Write-Host "[+] 完成！下次啟動任何 WSL2 發行版即會載入 $latestTag ($pkgVer)。" -ForegroundColor Green
    } else {
        Write-Host "[*] 已略過立即重啟。所有檔案與模組皆已就緒，請於存檔後手動執行：wsl --shutdown" -ForegroundColor Cyan
    }
} else {
    Write-Host "[+] 核心、模組與設定皆已是最新狀態，無需重啟 WSL。" -ForegroundColor Green
}
