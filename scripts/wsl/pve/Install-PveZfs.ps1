<#
.SYNOPSIS
    PVE WSL ZFS 遠端一鍵安裝引導程式 (Bootstrap)
.DESCRIPTION
    不需要 git clone，從 GitHub 下載相依腳本至暫存區執行，結束後自動清理環境。
#>

[CmdletBinding()]
param(
    [string]$InstallDrive = "",
    [ValidateSet("", "Mirrored", "NAT", "VirtioProxy")]
    [string]$NetworkingMode = "",
    [string]$Vlan10Cidr = "",
    [string]$Vlan20Cidr = "",
    [switch]$Unattended
)

$ErrorActionPreference = "Stop"

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "    PVE WSL ZFS 遠端一鍵安裝與部署工具引導器" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan

$BaseUrl = "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl"
$TempDir = "$env:TEMP\PveZfsWslInstall"

# 產生一個動態防快取的時間戳記 (Timestamp)
$cacheBuster = [DateTime]::UtcNow.Ticks

try {
    # 1. 建立本機暫存工作目錄
    if (!(Test-Path $TempDir)) {
        New-Item -ItemType Directory -Force -Path $TempDir | Out-Null
    }

    Write-Host "[*] 正在從 GitHub 下載最新安裝腳本..." -ForegroundColor Yellow
    # 2. 下載相依檔案 (加上 ?v= 參數強制避開 GitHub 快取)
    $Files = @("setup-pve-wsl.ps1", "init-pve.sh", "Update-PveZfsWslKernel.ps1")
try {
    $aptProxyUrl = "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/debian/apt_proxy.sh?v=$cacheBuster"
    $aptProxyDst = Join-Path $TempDir "apt_proxy.sh"
    Invoke-WebRequest -Uri $aptProxyUrl -OutFile $aptProxyDst -UseBasicParsing
} catch {
    Write-Warning "下載 apt_proxy.sh 失敗，將沿用 init-pve.sh 內建 fallback: $_"
}
    $RemotePaths = @{
        "setup-pve-wsl.ps1"          = "pve/setup-pve-wsl.ps1"
        "init-pve.sh"                = "pve/init-pve.sh"
        "Update-PveZfsWslKernel.ps1" = "kernel/Update-PveZfsWslKernel.ps1"
    }

    foreach ($file in $Files) {
        $fileUrl = "$BaseUrl/$($RemotePaths[$file])`?v=$cacheBuster"
        $destPath = Join-Path $TempDir $file
        Write-Host "    - 下載: $file ..." -NoNewline
        try {
            Invoke-WebRequest -Uri $fileUrl -OutFile $destPath -UseBasicParsing
            Write-Host " [成功]" -ForegroundColor Green
        } catch {
            Write-Host " [失敗]" -ForegroundColor Red
            throw "無法從遠端下載 $file，請檢查網路連線或 GitHub 路徑是否正確。錯誤: $_"
        }
    }

    Write-Host "[+] 所有相依檔案已成功下載至暫存區。" -ForegroundColor Green
    Write-Host "[*] 準備啟動主安裝程式 (setup-pve-wsl.ps1)..." -ForegroundColor Yellow
    Write-Host ""

    # 3. 執行主安裝腳本
    $MainScript = Join-Path $TempDir "setup-pve-wsl.ps1"
    $mainArgs = @{}
    if (-not [string]::IsNullOrWhiteSpace($NetworkingMode)) { $mainArgs['NetworkingMode'] = $NetworkingMode }
    if (-not [string]::IsNullOrWhiteSpace($Vlan10Cidr))     { $mainArgs['Vlan10Cidr']     = $Vlan10Cidr }
    if (-not [string]::IsNullOrWhiteSpace($Vlan20Cidr))     { $mainArgs['Vlan20Cidr']     = $Vlan20Cidr }
    if ($Unattended)                                       { $mainArgs['Unattended']     = $true }
    & $MainScript @mainArgs -InstallDrive $InstallDrive

} finally {
    # 4. 清理機制：無論成功或發生錯誤，結束前自動刪除暫存資料夾
    if (Test-Path $TempDir) {
        Write-Host ""
        Write-Host "[*] 正在清理暫存檔案..." -ForegroundColor Yellow
        $Files = @("setup-pve-wsl.ps1", "init-pve.sh", "Update-PveZfsWslKernel.ps1")
try {
    $aptProxyUrl = "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/debian/apt_proxy.sh?v=$cacheBuster"
    $aptProxyDst = Join-Path $TempDir "apt_proxy.sh"
    Invoke-WebRequest -Uri $aptProxyUrl -OutFile $aptProxyDst -UseBasicParsing
} catch {
    Write-Warning "下載 apt_proxy.sh 失敗，將沿用 init-pve.sh 內建 fallback: $_"
}
        foreach ($file in $Files) {
            $filePath = Join-Path $TempDir $file
            if (Test-Path $filePath) {
                Remove-Item -Force $filePath -ErrorAction SilentlyContinue
            }
        }
        Write-Host "[+] 暫存檔案已清理完畢。" -ForegroundColor Green
    }
    try {
        $null = wsl --status 2>&1
        if ($LASTEXITCODE -eq 0) {
            $null = wsl --shutdown 2>&1
        }
    } catch {
        # 就算 wsl.exe 噴錯或鬧脾氣，直接在這邊無視，不影響腳本收尾
    }
}

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "    部署引導流程執行完畢！" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
