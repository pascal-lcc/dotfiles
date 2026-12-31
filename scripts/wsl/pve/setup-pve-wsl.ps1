param(
    [string]$Hostname = "",
    [ValidateSet("", "Mirrored", "NAT", "VirtioProxy")]
    [string]$NetworkingMode = "",
    [string]$Vlan10Cidr = "",
    [string]$Vlan20Cidr = "",
    [string]$InstallDrive = "",
    [string]$AptProxy = "",
    [switch]$Unattended
)

# ==========================================
# PVE on WSL 完整安裝與初始化腳本 (setup-pve-wsl.ps1)
# ==========================================

$scriptDir   = $PSScriptRoot
function Resolve-TargetDrive {
    param(
        [string]$RequestedDrive = "",
        [string]$Label = "安裝目標磁碟",
        [bool]$IsUnattended = $false
    )
    $drives = @(Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -match '^[A-Za-z]:\\$' } | Sort-Object Name)
    $driveLetters = @($drives | ForEach-Object { $_.Name.ToUpperInvariant() })
    $defaultLetter = if ($driveLetters -contains "D") { "D" } elseif ($driveLetters -contains "C") { "C" } else { $driveLetters[0] }

    if (-not [string]::IsNullOrWhiteSpace($RequestedDrive)) {
        $req = ($RequestedDrive.Trim().TrimEnd('\', '/')).TrimEnd(':').ToUpperInvariant()
        if ($driveLetters -contains $req) {
            return "${req}:"
        }
        Write-Host "[-] 指定的磁碟 ${req}: 不存在或不可用（可用: $($driveLetters -join ', ')）。" -ForegroundColor Red
        if ($IsUnattended) {
            throw "無人值守模式下指定的 -InstallDrive '$RequestedDrive' 無效。"
        }
    }

    if ($IsUnattended) {
        return "${defaultLetter}:"
    }

    Write-Host "[*] 可用磁碟清單：" -ForegroundColor Cyan
    foreach ($d in $drives) {
        $freeGb = if ($null -ne $d.Free) { "{0:N1} GB 可用" -f ($d.Free / 1GB) } else { "" }
        $tag = if ($d.Name.ToUpperInvariant() -eq $defaultLetter) { " [預設]" } else { "" }
        Write-Host ("    {0}: {1}{2}" -f $d.Name.ToUpperInvariant(), $freeGb, $tag)
    }

    while ($true) {
        $ans = Read-Host "[?] 請選擇 $Label [Enter=預設 ${defaultLetter}:]"
        if ([string]::IsNullOrWhiteSpace($ans)) {
            return "${defaultLetter}:"
        }
        $pick = ($ans.Trim().TrimEnd('\', '/')).TrimEnd(':').ToUpperInvariant()
        if ($driveLetters -contains $pick) {
            return "${pick}:"
        }
        Write-Host "[-] 無效的磁碟代號 '$ans'，請輸入: $($driveLetters -join ', ')" -ForegroundColor Red
    }
}
$targetDrive = Resolve-TargetDrive -RequestedDrive $InstallDrive -Label "PVE WSL 磁碟" -IsUnattended ([bool]$Unattended)
$targetDir   = "$targetDrive\Wsl\disk"
$pveInstDir  = "$targetDir\pve"
$tarPath     = "$targetDir\pve_temp.tar"
$shFullPath  = Join-Path $scriptDir "init-pve.sh"
$updateScriptFullPath = Join-Path $scriptDir "Update-PveZfsWslKernel.ps1"
if ($scriptDir -and -not (Test-Path -LiteralPath $updateScriptFullPath)) {
    $fallbackKernelScript = Join-Path (Split-Path -Parent $scriptDir) "kernel\Update-PveZfsWslKernel.ps1"
    if (Test-Path -LiteralPath $fallbackKernelScript) {
        $updateScriptFullPath = $fallbackKernelScript
    }
}

if (-not (Test-Path $targetDir)) {
    New-Item -Path $targetDir -ItemType Directory -Force | Out-Null
}

# ==========================================
# 0. Check and Auto-Install WSL (Safe Try/Catch Wrapper)
# ==========================================
Write-Host "[*] 正在檢查系統 WSL 狀態..." -ForegroundColor Cyan

$wslExitCode = 0
try {
    # 用 try/catch 強制包覆，徹底封鎖 PowerShell 的 NativeCommandError 紅字中斷
    $null = wsl --status 2>&1
    $wslExitCode =$LASTEXITCODE
} catch {
    # 如果外部指令噴錯被攔截，我們手動給它一個非零的 ExitCode 代表尚未就緒
    $wslExitCode = if ($LASTEXITCODE -ne 0) {$LASTEXITCODE } else { 1 }
}

# 只要 ExitCode 不為 0 (例如未安裝時回傳的 50)，就代表需要安裝或重開機
if ($wslExitCode -ne 0) {
    Write-Host "[!] 偵測到本機尚未完整安裝 WSL，或者尚未重新開機！ (ExitCode: $wslExitCode)" -ForegroundColor Red
    Write-Host "[*] 正在自動觸發 WSL 安裝 (wsl --install --no-launch)..." -ForegroundColor Yellow
    
    # 加入友善提示，避免使用者以為畫面卡死
    Write-Host "[*] 正在背景安裝 WSL 核心元件，這需要一點時間（約數十秒），請耐心等候..." -ForegroundColor Cyan

    # 執行無互動安裝
    try {
        # wsl --install --no-launch 2>&1 | Out-Null
        wsl --install 2>&1 | Out-Null
    } catch {
        # 吞掉錯誤
    }

    Write-Host "[+] WSL 安裝指令已執行完畢。" -ForegroundColor Green

    # 準備重開機後自動續傳的指令 (修正 Join-Path 空格)
    $resumeCommand = ""
    if ($PSScriptRoot) {
        $mainScriptPath = Join-Path $PSScriptRoot "setup-pve-wsl.ps1"
        if (Test-Path $mainScriptPath) {$resumeCommand = "powershell -NoExit -ExecutionPolicy Bypass -File `"$mainScriptPath`""
        }
    }
    if (-not $resumeCommand) {$resumeCommand = "powershell -NoExit -ExecutionPolicy Bypass -Command `"iex (irm 'https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl/pve/Install-PveZfs.ps1')`""
    }

    # 寫入 Windows RunOnce 登錄檔
    $RegistryPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce"
    Set-ItemProperty -Path $RegistryPath -Name "ResumePveWslInstall" -Value $resumeCommand -ErrorAction SilentlyContinue

    Write-Host ""
    Write-Host "================================================================" -ForegroundColor Yellow
    Write-Host " [重要通知] WSL 功能已安裝或啟用，系統必須重新開機才能生效！" -ForegroundColor Yellow
    Write-Host " -> 電腦重開機並登入後，安裝程式將會【自動繼續執行】。" -ForegroundColor Cyan
    Write-Host "================================================================" -ForegroundColor Yellow
    
    $rebootChoice = Read-Host "是否要現在立即重新啟動電腦？(Y/n)"
    if ($rebootChoice -eq 'y' -or $rebootChoice -eq 'Y' -or [string]::IsNullOrEmpty($rebootChoice)) {
        Write-Host "[+] 正在重新啟動電腦，請稍候..." -ForegroundColor Green
        Restart-Computer -Force
    } else {
        Write-Host "[-] 腳本已終止。請手動重開機後再次執行。" -ForegroundColor Red
        exit
    }
} else {
    Write-Host "[+] WSL 狀態正常，繼續執行後續部署..." -ForegroundColor Green
}

$wslList = wsl --list --quiet 2>$null

# 0.5 前置集中收集網路與 VLAN 參數（確保後續安裝過程無人值守不中斷）
function ConvertTo-PveIPv4UInt32 {
    param([string]$IpText)
    $parts = $IpText.Split('.')
    if ($parts.Count -ne 4) { return $null }
    [uint32]$val = 0
    foreach ($part in $parts) {
        [int]$oct = 0
        if (-not [int]::TryParse($part, [ref]$oct) -or $oct -lt 0 -or $oct -gt 255) { return $null }
        $val = ($val -shl 8) -bor [uint32]$oct
    }
    return $val
}

function ConvertFrom-PveIPv4UInt32 {
    param([uint32]$Val)
    return "{0}.{1}.{2}.{3}" -f (($Val -shr 24) -band 255), (($Val -shr 16) -band 255), (($Val -shr 8) -band 255), ($Val -band 255)
}

function Parse-PveCidr {
    param([string]$Cidr)
    if ($Cidr -notmatch '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') { return $null }
    $ipStr = $Matches[1]
    $prefix = [int]$Matches[2]
    if ($prefix -lt 1 -or $prefix -gt 30) { return $null }
    $ipInt = ConvertTo-PveIPv4UInt32 $ipStr
    if ($null -eq $ipInt) { return $null }
    [uint32]$mask = ([uint32]::MaxValue -shl (32 - $prefix))
    [uint32]$netInt = $ipInt -band $mask
    [uint32]$bcastInt = $netInt -bor ([uint32]::MaxValue -bxor $mask)
    return [pscustomobject]@{
        Raw      = "$ipStr/$prefix"
        Ip       = $ipStr
        Prefix   = $prefix
        NetIp    = (ConvertFrom-PveIPv4UInt32 $netInt)
        NetInt   = $netInt
        BcastInt = $bcastInt
    }
}

function Test-PveCidrOverlap {
    param($A, $B)
    return ($A.NetInt -le $B.BcastInt -and $B.NetInt -le $A.BcastInt)
}

function Get-PveHostCidrs {
    $list = New-Object System.Collections.Generic.List[object]
    try {
        $addrs = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object {
            $_.IPAddress -notmatch '^(127\.|169\.254\.)' -and $_.PrefixLength -ge 1 -and $_.PrefixLength -le 30
        }
        foreach ($a in $addrs) {
            $parsed = Parse-PveCidr "$($a.IPAddress)/$($a.PrefixLength)"
            if ($parsed) { $list.Add($parsed) }
        }
    } catch { }
    return $list
}

function Resolve-PveVlanCidr {
    param(
        [string]$Label,
        [string]$InitialValue,
        [string]$DefaultCidr,
        $OtherParsed,
        $HostCidrs,
        [bool]$IsUnattended
    )
    $current = if ([string]::IsNullOrWhiteSpace($InitialValue)) { $DefaultCidr } else { $InitialValue.Trim() }

    while ($true) {
        $candidate = $current
        if ($candidate.Trim().ToLowerInvariant() -eq 'none') { return $null }
        if (-not $IsUnattended -and [string]::IsNullOrWhiteSpace($InitialValue)) {
            $ans = Read-Host "[?] $Label IP/CIDR [Enter=預設 $current, 輸入 none 跳過, 例: 10.20.10.1/24]"
            if (-not [string]::IsNullOrWhiteSpace($ans)) {
                $candidate = $ans.Trim()
                if ($candidate.ToLowerInvariant() -eq 'none') { return $null }
            }
        }

        $parsed = Parse-PveCidr $candidate
        $errMsg = $null
        if (-not $parsed) {
            $errMsg = "格式無效（需為 IPv4/prefix，prefix 1-30）：$candidate"
        } elseif ($OtherParsed -and (Test-PveCidrOverlap $parsed $OtherParsed)) {
            $errMsg = "$Label ($($parsed.NetIp)/$($parsed.Prefix)) 與另一段 VLAN ($($OtherParsed.NetIp)/$($OtherParsed.Prefix)) 網段重疊。"
        } else {
            foreach ($h in $HostCidrs) {
                if (Test-PveCidrOverlap $parsed $h) {
                    $errMsg = "$Label ($($parsed.NetIp)/$($parsed.Prefix)) 與主機現有網段 ($($h.NetIp)/$($h.Prefix)) 衝突。"
                    break
                }
            }
        }

        if (-not $errMsg) {
            return $parsed
        }

        Write-Host "[-] $errMsg" -ForegroundColor Red
        if ($IsUnattended) {
            Write-Host "[!] 無人值守模式下改回預設值：$DefaultCidr" -ForegroundColor Yellow
            return (Parse-PveCidr $DefaultCidr)
        }
        $InitialValue = ""
        $current = $DefaultCidr
        Write-Host "[!] 請重新輸入（直接按 Enter 可改回預設 $DefaultCidr）。" -ForegroundColor Yellow
    }
}

Write-Host ""
Write-Host "[*] 前置設定：先確認網路與 VLAN 參數，後續安裝將全程自動執行。" -ForegroundColor Cyan

$selectedHostname = $Hostname
if ([string]::IsNullOrWhiteSpace($selectedHostname)) {
    if ($Unattended) {
        $selectedHostname = "pve"
    } else {
        while ($true) {
            $ansHost = Read-Host "[?] 請輸入 PVE 主機名稱（同時作為 WSL Distro 名稱）[Enter=預設 pve]"
            if ([string]::IsNullOrWhiteSpace($ansHost)) {
                $selectedHostname = "pve"
                break
            }
            $cand = $ansHost.Trim().ToLowerInvariant()
            if ($cand -match '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$') {
                $selectedHostname = $cand
                break
            }
            Write-Host "[-] 無效名稱：只能包含小寫英文、數字與連字號 (-)，且不能以 - 開頭或結尾。" -ForegroundColor Red
        }
    }
}
$pveInstDir = "$targetDir\$selectedHostname"

$selectedNetMode = $NetworkingMode
if ([string]::IsNullOrWhiteSpace($selectedNetMode)) {
    if ($Unattended) {
        $selectedNetMode = "Mirrored"
    } else {
        while ($true) {
            $ansMode = Read-Host "[?] 請選擇 WSL2 networkingMode [Mirrored/NAT/VirtioProxy] (Enter=預設 Mirrored)"
            if ([string]::IsNullOrWhiteSpace($ansMode)) {
                $selectedNetMode = "Mirrored"
                break
            }
            switch ($ansMode.Trim().ToLowerInvariant()) {
                "mirrored"    { $selectedNetMode = "Mirrored"; break }
                "nat"         { $selectedNetMode = "NAT"; break }
                "virtioproxy" { $selectedNetMode = "VirtioProxy"; break }
                default       { Write-Host "[-] 無效選項，請輸入 Mirrored、NAT 或 VirtioProxy。" -ForegroundColor Red }
            }
            if (-not [string]::IsNullOrWhiteSpace($selectedNetMode)) { break }
        }
    }
}

$hostCidrs = Get-PveHostCidrs
$vlan10Obj = Resolve-PveVlanCidr -Label "VLAN 10 (vmbr1.10)" -InitialValue $Vlan10Cidr -DefaultCidr "10.10.10.1/24" -OtherParsed $null -HostCidrs $hostCidrs -IsUnattended ([bool]$Unattended)
$vlan20Obj = Resolve-PveVlanCidr -Label "VLAN 20 (vmbr1.20)" -InitialValue $Vlan20Cidr -DefaultCidr "10.10.20.1/24" -OtherParsed $vlan10Obj -HostCidrs $hostCidrs -IsUnattended ([bool]$Unattended)
$selectedVlan10 = if ($vlan10Obj) { $vlan10Obj.Raw } else { "" }
$selectedVlan20 = if ($vlan20Obj) { $vlan20Obj.Raw } else { "" }
$vlan10Disp = if ($selectedVlan10) { $selectedVlan10 } else { "(none / 已跳過)" }
$vlan20Disp = if ($selectedVlan20) { $selectedVlan20 } else { "(none / 已跳過)" }

Write-Host "[+] 已鎖定本次安裝參數（後續不中斷）：" -ForegroundColor Green
Write-Host "    - WSL2 networkingMode : $selectedNetMode" -ForegroundColor Green
Write-Host "    - VLAN 10 (vmbr1.10)  : $vlan10Disp" -ForegroundColor Green
Write-Host "    - VLAN 20 (vmbr1.20)  : $vlan20Disp" -ForegroundColor Green
if (-not $AptProxy -and -not $Unattended) {
    $inputProxy = Read-Host "是否設定 APT 快取代理？（例: http://<your-ip>:3142，直接按 Enter 略過使用官方源）"
    if (-not [string]::IsNullOrWhiteSpace($inputProxy)) {
        $AptProxy = $inputProxy.Trim()
    }
}
if (-not [string]::IsNullOrWhiteSpace($AptProxy)) {
    $rawProxy = $AptProxy.Trim().TrimEnd('/')
    $scheme = "http"
    $rest = $rawProxy
    if ($rawProxy -match '^(https?)://(.*)$') {
        $scheme = $Matches[1].ToLowerInvariant()
        $rest   = $Matches[2]
    } elseif ($rawProxy -match '^(https?):/?/?(.*)$') {
        $scheme = $Matches[1].ToLowerInvariant()
        $rest   = $Matches[2]
    }
    $rest = $rest.TrimStart('/')
    if ($rest -notmatch ':\d+$') {
        $rest = "${rest}:3142"
    }
    $AptProxy = "${scheme}://${rest}"
}
$envAptProxyLine = if ($AptProxy) { $AptProxy } else { "(官方源 / 直連)" }
Write-Host "- APT Proxy           : $envAptProxyLine" -ForegroundColor Gray
Write-Host ""

# 1. 檢查 pve 實例是否存在

# if (0) {

if ($wslList -contains $selectedHostname) {
    Write-Host "[!] 警告：系統中已經存在名為 '$selectedHostname' 的 WSL 實例。" -ForegroundColor Yellow
    $choicePve = Read-Host "是否要刪除舊的 pve 並重新建立？(y/N)"
    if ($choicePve -eq 'y') {
        Write-Host "[*] 正在終止並註銷舊的 pve 實例..." -ForegroundColor Yellow
        wsl --terminate $selectedHostname 2>$null
        wsl --unregister $selectedHostname
    } else {
        Write-Host "[-] 操作已取消，結束腳本。" -ForegroundColor Red
        exit
    }
}

$sourceDistro = ""

# 2. 檢查是否有現成 Debian
if ($wslList -match "^Debian\s*$") {
    Write-Host "[*] 偵測到系統中原本已存在 Debian 實例。" -ForegroundColor Cyan
    Write-Host "請選擇處理方式："
    Write-Host "  1) 直接使用現有的 Debian 轉換成 pve（會被匯出並改名，原 Debian 移除）"
    Write-Host "  2) 保留現有的 Debian 不動，另外安裝一個新的乾淨 Debian 來轉成 pve"
    
    $ans = Read-Host "請輸入選項 (1 或 2，預設 2)"
    if ($ans -eq "1") {
        $sourceDistro = "Debian"
    } else {
        $sourceDistro = "Debian_Temp_Install"
    }
} else {
    $sourceDistro = "Debian_Temp_Install"
}


wsl --shutdown
Stop-Service WslService -Force -ErrorAction SilentlyContinue

$wslConfigPath = "$env:USERPROFILE\.wslconfig"
$shouldRestoreToTrue =$false

if (Test-Path $wslConfigPath) {
    Write-Host "[*] 正在檢查 .wslconfig 的 sparseVhd 設定..." -ForegroundColor Cyan
    $configContent = Get-Content $wslConfigPath -Raw
    
    if ($configContent -match 'sparseVhd\s*=\s*true') {
        # 情況 A：原本是 true。我們要暫時改成 false 供匯入使用，最後再改回 true
        $shouldRestoreToTrue =$true
        Write-Host "[*] 偵測到 sparseVhd 目前為 true，暫時改為 false 準備匯入..." -ForegroundColor Yellow
        $configContent = $configContent -replace '(?m)^(\[wsl2\]\s*\r?\n)sparseVhd\s*=\s*(?:true|false)\s*\r?\n', '$1'
        $configContent = $configContent -replace 'sparseVhd\s*=\s*true', 'sparseVhd=false'
        Set-Content -Path $wslConfigPath -Value $configContent -NoNewline
    }
    elseif ($configContent -match 'sparseVhd\s*=\s*false') {
        # 情況 B：原本就是 false。我們知道最後要把它統一改成 true
        $shouldRestoreToTrue =$true
        Write-Host "[+] 偵測到 sparseVhd 目前為 false（流程結束後將統一改為 true）。" -ForegroundColor Green
    }
    else {
        # 情況 C：原本沒有這一行。我們幫它補上 false 供匯入使用，最後也把它統一改成 true
        $shouldRestoreToTrue =$true
        Write-Host "[*] 未偵測到 sparseVhd 設定，暫時寫入 sparseVhd=false 準備匯入（流程結束後將改為 true）..." -ForegroundColor Yellow
        
        if ($configContent -match '(?m)^\[experimental\]\s*$') {
            $configContent = $configContent -replace '(?m)^\[experimental\]\s*$', "[experimental]`nsparseVhd=false"
        } else {
            $configContent = $configContent.TrimEnd() + "`n`n[experimental]`nsparseVhd=false`n"
        }
        Set-Content -Path $wslConfigPath -Value $configContent -NoNewline
    }
} else {
    # 如果連 .wslconfig 都沒有，我們也可以選擇建立它並設為 true（或者視你的需求而定）
    # $shouldRestoreToTrue =$true
}

# 3. 必要時安裝新 Debian
if ($sourceDistro -eq "Debian_Temp_Install") {
    Write-Host "[*] 正在安裝全新的 Debian 基礎環境..." -ForegroundColor Yellow
    wsl --install -d Debian --no-launch
    $sourceDistro = "Debian"
}

# 4. 匯出與重新匯入
Write-Host "[*] 正在將 $sourceDistro 匯出至暫存檔..." -ForegroundColor Yellow
wsl --export $sourceDistro $tarPath

Write-Host "[*] 清理來源發行版..." -ForegroundColor Yellow
wsl --unregister $sourceDistro

Write-Host "[*] 正在將 $selectedHostname 匯入至目標路徑: $pveInstDir ..." -ForegroundColor Yellow
wsl --import $selectedHostname $pveInstDir $tarPath

if (Test-Path $tarPath) {
    Remove-Item $tarPath -Force
}

Write-Host "[+] WSL $selectedHostname 實例基礎匯入完成！" -ForegroundColor Green

if ($shouldRestoreToTrue -and (Test-Path $wslConfigPath)) {
    $configContent = Get-Content $wslConfigPath -Raw
    # 把檔案裡的 sparseVhd=false 統一改回 true
    $configContent = $configContent -replace 'sparseVhd\s*=\s*false', 'sparseVhd=true'
    Set-Content -Path $wslConfigPath -Value $configContent -NoNewline
    Write-Host "[+] .wslconfig 的 sparseVhd 已順利還原/更新為 true。" -ForegroundColor Green
}
# }

# 5. 執行 Linux 側的初始化腳本 (init-pve.sh)
if (Test-Path $shFullPath) {
    $aptProxyCandidates = @(
        (Join-Path $PSScriptRoot "apt_proxy.sh"),
        (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "debian\apt_proxy.sh")
    )
    $aptProxyLocal = $aptProxyCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($aptProxyLocal) {
        $aptProxyBytes = [System.IO.File]::ReadAllBytes($aptProxyLocal)
        $aptProxyText  = ([System.Text.Encoding]::UTF8.GetString($aptProxyBytes) -replace "`r`n", "`n")
        $aptProxyB64   = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($aptProxyText))
        wsl.exe -d $selectedHostname -u root -- bash -lc "printf '%s' '$aptProxyB64' | base64 -d > /root/apt_proxy.sh && chmod +x /root/apt_proxy.sh"
    }
# 讓 WSL 系統自己去算出正確的 Linux 掛載路徑
    $wslScriptPath = "/mnt/" + $shFullPath.Substring(0,1).ToLower() + $shFullPath.Substring(2).Replace('\', '/')
    Write-Host "script [$wslScriptPath]" -ForegroundColor Yellow

    wsl -d $selectedHostname -u root bash -c "tr -d '\r' < '$wslScriptPath' > /root/init-pve.sh && chmod +x /root/init-pve.sh && APT_PROXY='$AptProxy' PVE_NONINTERACTIVE=1 PVE_HOSTNAME='$selectedHostname' PVE_VLAN10_CIDR='$selectedVlan10' PVE_VLAN20_CIDR='$selectedVlan20' /root/init-pve.sh; rm -f /root/init-pve.sh"
    # wsl -d $selectedHostname -u root bash -c "
    #     tr -d '\r' < '$wslScriptPath' > /tmp/init-pve.sh
    #     chmod +x /tmp/init-pve.sh
    #     /tmp/init-pve.sh
    # "
    # Write-Host "[*] 正在將 [$shFullPath] init-pve.sh 傳入 pve 內部並執行初始化..." -ForegroundColor Yellow
    # # 透過管線傳入 WSL，並在 Linux 側即時移除所有 \r 字元後再交由 bash 執行
    # Get-Content $shFullPath -Raw | wsl -d $selectedHostname -u root bash -c "tr -d '\r' | bash"
    # [System.IO.File]::ReadAllBytes($shFullPath) | wsl -d $selectedHostname -u root bash -c " tr -d '\r' | tee /root/init-pve.sh | bash"
    Write-Host "[+] WSL 內部初始化腳本執行完畢！" -ForegroundColor Green
} else {
    Write-Host "[-] 找不到初始化腳本: $shFullPath，跳過內部初始化。" -ForegroundColor Red
}

# 串接執行核心與模組更新腳本
if (Test-Path $updateScriptFullPath) {
    Write-Host "[*] 正在執行核心與 ZFS 模組更新腳本..." -ForegroundColor Cyan
    & $updateScriptFullPath -DistroName $selectedHostname -NetworkingMode $selectedNetMode -Unattended:$Unattended
} else {
    Write-Warning "[-] 找不到更新腳本：$updateScriptFullPath"
}
#
# 6. 重啟 WSL 實例使設定生效
Write-Host "[*] 正在重啟 $selectedHostname 實例（wsl --terminate）..." -ForegroundColor Yellow
wsl --terminate $selectedHostname
Write-Host "[+] pve 實例已成功重啟，所有基礎設定與網路已生效！" -ForegroundColor Cyan


