# Personal Dotfiles

A modular, lightweight, and modern dev environment tailored for **Cross-Platform Linux Workflows** (WSL2 on Windows, Linux VMs, and Proxmox VE LXC Containers).

## 🚀 Key Features

- **Cross-Platform Support**: Seamlessly works across Windows WSL2, native Linux, Proxmox VE (PVE) nodes, LXC containers (CT), and virtual machines (VM).
- **Zsh Shell Environment**: Custom completion, plugins (autosuggestions, syntax-highlighting), and optimized interactive shell setup.
- **Vim / Neovim Integration**: Streamlined configurations with fast keybindings and plugin management.
- **Terminal & Multiplexer**: Configured for modern terminal setups and workflow efficiency.

## 🛠️ Quick Installation

### 1. Standard Dotfiles Installation
Clone this repository to your home directory:

```bash
git clone --recursive https://github.com/pascal-lcc/dotfiles.git ~/.dotfiles
```

### 2. ⚡PVE on WSL & ZFS Quick Deployment (Advanced)
Deploy a Proxmox VE environment with ZFS storage on Windows WSL2 without manually cloning the repository.

**Interactive (prompts once upfront for networkingMode & VLANs):**
```powershell
iex (irm "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl/pve/Install-PveZfs.ps1")
```
**Specify install drive (default: D: → C: when pressing Enter):**
```powershell
& ([scriptblock]::Create((irm "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl/pve/Install-PveZfs.ps1"))) -InstallDrive E
```

**Unattended (pre-configured defaults):**
```powershell
$s = "$env:TEMP\Install-PveZfs.ps1"
Invoke-RestMethod -Uri "[https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl/pve/Install-PveZfs.ps1](https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl/pve/Install-PveZfs.ps1)" -OutFile $s
try { & $s -InstallDrive "D" -Hostname "pve" -NetworkingMode Mirrored -Vlan10Cidr "10.10.10.1/24" -Vlan20Cidr "10.10.20.1/24" -Unattended } finally { Remove-Item $s -Force -ErrorAction SilentlyContinue }
```

**Local execution (if repo is already cloned):**
```PowerShell
.\scripts\wsl\pve\setup-pve-wsl.ps1
.\scripts\wsl\pve\setup-pve-wsl.ps1 -InstallDrive "D" -Hostname "pve01"
.\scripts\wsl\pve\setup-pve-wsl.ps1 -InstallDrive "D" -NetworkingMode Mirrored -Vlan10Cidr "10.10.10.1/24" -Vlan20Cidr "10.10.20.1/24" -Unattended
```

### 3. 🚀 Windows 11 Dotfiles Quick Setup (No Git Required)
If you are on a fresh Windows 11 machine without Git pre-installed, you can quickly download, extract, and deploy these dotfiles using a single PowerShell command:

**Interactive (no Git required; prompts for Scoop install drive if not installed, default: D: → C: when pressing Enter):**
```powershell
iex (irm "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/setup-dotfiles.ps1")
```

**Specify Scoop install drive (remote):**
```powershell
& ([scriptblock]::Create((irm "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/setup-dotfiles.ps1"))) -InstallDrive E
```

**Local execution (if repo is already cloned):**
```powershell
.\scripts\deploy.ps1
.\scripts\deploy.ps1 -InstallDrive E
.\scripts\deploy.ps1 -InstallDrive E -Unattended
```

### 4. 🐧 Linux Dotfiles Quick Setup (No Git Required)
If you are on a fresh Linux machine or a minimal server without Git pre-installed, you can automatically install dependencies, download the dotfiles with all submodules, clean up git traces, and deploy everything using a single shell command:

```shell
bash <(curl -s https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/setup-dotfiles.sh)
```

### 5. 🔄 Update WSL PVE & ZFS Kernel (Advanced)
If you already have your PVE WSL environment set up and want to check, download, and update to the latest custom ZFS-enabled Linux kernel and modules, run the following command in PowerShell:

```powershell
$scriptPath = "$env:TEMP\Update-PveZfsWslKernel.ps1"; $scriptUrl = "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl/kernel/Update-PveZfsWslKernel.ps1?v=$([DateTime]::UtcNow.Ticks)"; Invoke-RestMethod -Uri $scriptUrl -OutFile $scriptPath; try { & $scriptPath } finally { Remove-Item $scriptPath -Force -ErrorAction SilentlyContinue }
```

#### Common Examples
```powershell
$scriptPath = "$env:TEMP\Update-PveZfsWslKernel.ps1"
$scriptUrl = "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/wsl/kernel/Update-PveZfsWslKernel.ps1?v=$([DateTime]::UtcNow.Ticks)"
try {
    Invoke-RestMethod -Uri $scriptUrl -OutFile $scriptPath

    # Keep previous bzImage and module archives for testing or rollback
    & $scriptPath -KeepOldKernels

    # Pin to a specific Release tag
    & $scriptPath -Tag v6.18.64.2 -KeepOldKernels

    # Install modules only into the target WSL2 distro
    & $scriptPath -DistroName pve -ModuleScope TargetOnly

    # Unattended update with preset networkingMode
    & $scriptPath -DistroName pve -ModuleScope All -NetworkingMode Mirrored -AutoShutdown -Unattended
} finally {
    Remove-Item $scriptPath -Force -ErrorAction SilentlyContinue
}
```

| Parameter | Default | Description |
| --- | --- | --- |
| `-GitHubRepo <owner/repo>` | `pascal-lcc/dotfiles` | Source repository hosting kernel Releases |
| `-DistroName <name>` | `pve` | Primary ZFS/PVE WSL2 distro for userland checks |
| `-Tag <vX.Y.Z>` | *(latest)* | Download a specific Release tag instead of latest |
| `-ModuleScope All\|TargetOnly` | `All` | Install modules into all WSL2 distros or only the target distro |
| `-KeepOldKernels` | `off` | Keep previous `bzImage-*` and `module-*.tgz` files in the runtime directory |
| `-AutoShutdown` | `off` | Run `wsl --shutdown` automatically when changes occur |
| `-NetworkingMode <mode>` | *(prompt / Mirrored)* | Set WSL2 networkingMode (`Mirrored`, `NAT`, `VirtioProxy`) |
| `-Unattended` | `off` | Non-interactive mode (use defaults and skip prompts) |
| `-Help` | `off` | Show usage help |

**Local build deployment:** Local kernel builds live under `~/build-kernel/linux-msft-wsl-*`. To deploy or inspect local builds without a GitHub Release, run `./scripts/wsl/kernel/setup-kernel.sh --status` inside WSL2.

### 6. 🪟 Setup RDP Wrapper for Windows (Remote Desktop)
If you need to enable concurrent multi-session Remote Desktop on Windows using RDP Wrapper and automatically download and apply the latest configuration (`rdpwrap.ini`), run the following command in an **Administrator PowerShell**:

```powershell
$scriptPath = "$env:TEMP\setup-rdpwrap.ps1"; Invoke-RestMethod -Uri "https://raw.githubusercontent.com/pascal-lcc/dotfiles/main/scripts/setup-rdpwrap.ps1" -OutFile $scriptPath; powershell -ExecutionPolicy Bypass -File $scriptPath; Remove-Item $scriptPath -Force
```

### 7. 🌐 Change APT Proxy (Debian / WSL2)
Switch `/etc/apt/apt.conf.d/02proxy` and normalize `deb.debian.org` / `security.debian.org` URLs when using a local `apt-cacher-ng` proxy (auto-completes missing `http://` and default port `3142`).

**Remote (no local clone required):**
```bash
ts=$(date +%s)
curl -fsSL -H 'Cache-Control: no-cache' "https://raw.githubusercontent.com/pascal-lcc/dotfiles/refs/heads/main/scripts/debian/apt_proxy.sh?v=${ts}" | bash -s -- status
curl -fsSL -H 'Cache-Control: no-cache' "https://raw.githubusercontent.com/pascal-lcc/dotfiles/refs/heads/main/scripts/debian/apt_proxy.sh?v=${ts}" | bash -s -- on 10.20.24.171
curl -fsSL -H 'Cache-Control: no-cache' "https://raw.githubusercontent.com/pascal-lcc/dotfiles/refs/heads/main/scripts/debian/apt_proxy.sh?v=${ts}" | bash -s -- off
```

**Local execution (if repo is already cloned):**
```bash
~/.dotfiles/scripts/debian/apt_proxy.sh status
~/.dotfiles/scripts/debian/apt_proxy.sh on 10.20.24.171
~/.dotfiles/scripts/debian/apt_proxy.sh on 10.20.24.171:3142
~/.dotfiles/scripts/debian/apt_proxy.sh off
```

> Bypassing cache by `RequestUri` (proxy side): Configure non-cached URLs/rules on the `apt-cacher-ng` server (`/etc/apt-cacher-ng/acng.conf`, e.g. passthrough/skip rules) and verify syntax before reloading.

## 📜 License (MIT + NO Claude)

Licensed under the **MIT License** with an additional **NO Claude** restriction:

- **No Claude / Anthropic Use:** Anthropic, Claude, and related tools or training/indexing pipelines (including Claude Code) are **not permitted** to access, ingest, train on, reproduce, or use this repository.
- **No Claude Contributions:** Pull requests or patches generated by Claude are not accepted.
- **Note:** Because of this added restriction, this is a custom variant of MIT rather than pure OSI-approved MIT.

## ⚠️ Disclaimer

This repository and its scripts are provided **"AS IS"**, without warranty of any kind. Deployment and kernel/ZFS scripts modify Windows WSL2 configuration (`.wslconfig`), virtual disks, and Linux network settings—please back up important data before running and use at your own risk.



