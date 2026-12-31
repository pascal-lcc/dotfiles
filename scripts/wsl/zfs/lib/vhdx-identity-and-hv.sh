
if ! declare -F run_win32 >/dev/null 2>&1; then
    run_win32() {
        local exe="$1"
        shift
        [[ -x "$exe" ]] || return 127
        (
            cd /mnt/c || exit 1
            "$exe" "$@"
        )
    }
fi

WSL_BACKUP_LOG="${WSL_BACKUP_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/wsl-vhdx-backups.log}"
finalize_or_keep_backup() {
    local backup_file="${1-}" target_file="${2-}" keep_on_success="${3:-0}"
    local log_path="${WSL_BACKUP_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/wsl-vhdx-backups.log}" log_dir lines sha ts
    [[ -n "$backup_file" && -f "$backup_file" ]] || return 0
    [[ "$keep_on_success" == "1" ]] && return 0
    ts="$(date -Iseconds 2>/dev/null || date)"
    lines="$(wc -l < "$backup_file" 2>/dev/null || echo 0)"
    sha="$(sha256sum "$backup_file" 2>/dev/null | awk "{print \$1}")"
    log_dir="$(dirname -- "$log_path")"
    if mkdir -p -- "$log_dir" 2>/dev/null; then
        { printf "[%s] target=%s backup=%s lines=%s sha256=%s\n" "$ts" "${target_file:-unknown}" "$(basename -- "$backup_file")" "$lines" "${sha:-unknown}"; if [[ "${target_file:-}" == /etc/wsl*.list || "${target_file:-}" == *wsl*list* ]]; then sed "s/^/  | /" -- "$backup_file" 2>/dev/null || true; fi; } >> "$log_path" 2>/dev/null || true
    fi
    rm -f -- "$backup_file" 2>/dev/null || true
}

#!/usr/bin/env bash
# VHDX Page 83 verification, Hyper-V events, and detach/cleanup helpers.

if [[ -n "${_LIB_VHDX_IDENTITY_AND_HV_LOADED-}" ]]; then
    return 0
fi
_LIB_VHDX_IDENTITY_AND_HV_LOADED=1

verify_map_byid_parent() {
    local map_byid="${1-}"
    local parent_device="${2-}"
    local byid_dir="${3:-/dev/disk/by-id}"
    local map_real parent_real

    # Empty BY_ID is permitted; WWID + Page83 remain mandatory
    # according to the caller's existing verification policy.
    [[ -z "$map_byid" ]] && return 0

    [[ "$map_byid" =~ ^scsi-[[:xdigit:]]+$ ]] || return 1
    [[ -n "$parent_device" ]] || return 1

    map_real="$(readlink -e -- "$byid_dir/$map_byid" 2>/dev/null)" || return 1
    parent_real="$(readlink -e -- "$parent_device" 2>/dev/null)" || return 1

    [[ -n "$map_real" && "$map_real" == "$parent_real" ]]
}

read_vhdx_page83() {

    local vhdx_path="$1"
    local path_b64
    local encoded
    local output
    local rc

    path_b64="$(printf '%s' "$vhdx_path" | base64 -w 0)"

    # Build PowerShell script without Bash variable expansion.
    ps_script=$(
        cat <<'PS'
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$pathB64 = "__PATH_B64__"

try {

    $path = [Text.Encoding]::UTF8.GetString(
        [Convert]::FromBase64String($pathB64)
    )

    $fs = [IO.File]::Open(
        $path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        [IO.FileShare]::ReadWrite
    )

    try {

        $reader = New-Object System.IO.BinaryReader($fs)

        function Read-BytesAt([long]$offset, [int]$count) {
            $fs.Position = $offset
            return $reader.ReadBytes($count)
        }

        function Read-UInt32At([long]$offset) {
            $fs.Position = $offset
            return $reader.ReadUInt32()
        }

        function Read-UInt16At([long]$offset) {
            $fs.Position = $offset
            return $reader.ReadUInt16()
        }

        function Guid-At([long]$offset) {
            $bytes = Read-BytesAt $offset 16
            return [System.Guid]([byte[]]$bytes)
        }

        # ----------------------------------------------------
        # Locate Metadata Region through Region Table
        # ----------------------------------------------------

        $regionOffsets = @(196608, 262144)
        $metadataOffset = 0
        $metadataLength = 0

        foreach ($regionOffset in $regionOffsets) {

            $signature = [Text.Encoding]::ASCII.GetString(
                (Read-BytesAt $regionOffset 4)
            )

            if ($signature -ne "regi") {
                continue
            }

            $entryCount = Read-UInt32At ($regionOffset + 8)

            if ($entryCount -gt 2047) {
                continue
            }

            for ($i = 0; $i -lt $entryCount; $i++) {

                $entryOffset = $regionOffset + 16 + ($i * 32)

                $regionGuid = Guid-At $entryOffset

                $regionFileOffset = [BitConverter]::ToUInt64(
                    (Read-BytesAt ($entryOffset + 16) 8), 0
                )

                $regionFileLength = Read-UInt32At ($entryOffset + 24)

                if ($regionGuid.ToString() -ieq "8b7ca206-4790-4b9a-b8fe-575f050f886e") {

                    $metadataOffset = [long]$regionFileOffset
                    $metadataLength = [long]$regionFileLength
                }
            }
        }

        if ($metadataOffset -eq 0 -or $metadataLength -lt 32) {
            throw "Metadata Region not found."
        }

        # ----------------------------------------------------
        # Validate Metadata Table
        # ----------------------------------------------------

        $metadataSignature = [Text.Encoding]::ASCII.GetString(
            (Read-BytesAt $metadataOffset 8)
        )

        if ($metadataSignature -ne "metadata") {
            throw "Invalid Metadata Table signature."
        }

        $itemCount = Read-UInt16At ($metadataOffset + 10)

        if ($itemCount -gt 2047) {
            throw "Invalid Metadata item count."
        }

        $page83Guid = "beca12ab-b2e6-4523-93ef-c309e000c746"
        $page83Found = $false
        $page83Hex = ""

        for ($i = 0; $i -lt $itemCount; $i++) {

            $itemOffset = $metadataOffset + 32 + ($i * 32)

            $itemGuid = Guid-At $itemOffset

            $valueOffset = Read-UInt32At ($itemOffset + 16)
            $valueLength = Read-UInt32At ($itemOffset + 20)

            if ($itemGuid.ToString() -ine $page83Guid) {
                continue
            }

            if ($valueLength -ne 16) {
                throw "Invalid Page 83 Data length."
            }

            if (($valueOffset + $valueLength) -gt $metadataLength) {
                throw "Page 83 Data exceeds Metadata Region."
            }

            $absoluteOffset = $metadataOffset + [long]$valueOffset

            $bytes = Read-BytesAt $absoluteOffset 16

            if ($bytes.Length -ne 16) {
                throw "Unable to read Page 83 Data."
            }

            $page83Hex = [BitConverter]::ToString($bytes).Replace("-", "").ToLowerInvariant()

            $page83Found = $true
            break
        }

        if (-not $page83Found) {
            throw "Page 83 Data not found."
        }

        Write-Output "@@VHDX|OK|$page83Hex"

    }
    finally {
        $fs.Dispose()
    }
}
catch {
    Write-Output "@@VHDX|ERROR|$($_.Exception.Message)"
    exit 1
}
PS
    )

    # Inject the Base64 path after the quoted heredoc is complete.
    ps_script=${ps_script//__PATH_B64__/$path_b64}

    # Encode PowerShell source as UTF-16LE Base64.
    encoded=$(printf '%s' "$ps_script" | ps_encode)

    output=$(run_win32 "$PS_EXE" -NoProfile -ExecutionPolicy Bypass -EncodedCommand "$encoded" 2>&1)
    rc=$?

    printf '%s\n' "$output"

    if [[ "$rc" -ne 0 ]]; then
        warn "VHDX Metadata 解析失敗：$vhdx_path"
        return "$rc"
    fi

    return 0
}

find_vhdx_by_page83() {
    local linux_t10="$1" key path page
    local -A matched_paths=()
    PAGE83_MATCH_PATH=""
    PAGE83_MATCH_KEY=""
    PAGE83_MATCH_PATH_COUNT=0
    PAGE83_MATCH_KEY_COUNT=0

    [[ -n "$linux_t10" ]] || return 1

    for key in "${!HV_ATTACHMENT_STATE[@]}"; do
        [[ "${HV_ATTACHMENT_STATE[$key]-}" == "ADD" ]] || continue
        path="${HV_ATTACHMENT_PATH[$key]-}"
        [[ -n "$path" ]] || continue
        page="${VHDX_PAGE83[$path]-}"
        [[ -n "$page" && "$page" == "$linux_t10" ]] || continue

        PAGE83_MATCH_KEY_COUNT=$((PAGE83_MATCH_KEY_COUNT + 1))
        [[ -n "$PAGE83_MATCH_KEY" ]] || PAGE83_MATCH_KEY="$key"
        matched_paths["$path"]=1
    done

    PAGE83_MATCH_PATH_COUNT="${#matched_paths[@]}"
    if ((PAGE83_MATCH_PATH_COUNT == 1)); then
        for path in "${!matched_paths[@]}"; do
            PAGE83_MATCH_PATH="$path"
        done
        return 0
    fi
    if ((PAGE83_MATCH_PATH_COUNT > 1)); then
        return 2
    fi
    return 1
}

declare -g -A HV_ATTACHMENT_CONTROLLER=() HV_ATTACHMENT_STATE=() HV_ATTACHMENT_PATH=()

query_windows_events_vhdmp() {
    local encoded=""
    local output=""
    local rc=0

    if [[ ! -x "$PS_EXE" ]]; then
        warn "找不到可執行的 PowerShell：$PS_EXE"
        return 1
    fi

    info "嘗試免 UAC 查詢（vmwp.exe + VHDMP-Operational Event 17/18）..."

    encoded=$(
        cat <<'PS' | ps_encode
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$vmwpProcs = @(Get-Process vmwp -ErrorAction SilentlyContinue)
if ($vmwpProcs.Count -eq 0) {
    Write-Output '[INFO] vmwp.exe not found.'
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
        $vmwpStartByPid[[int]$p.Id] = [datetime]::MinValue
        $earliestStart = [datetime]::MinValue
    }
}

$xpath = if ($earliestStart -ne [datetime]::MinValue) { $iso = $earliestStart.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.000Z"); "*[System[(EventID=17 or EventID=18) and TimeCreated[@SystemTime>='$iso']]]" } else { "*[System[(EventID=17 or EventID=18)]]" }
$query = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery("Microsoft-Windows-VHDMP-Operational", [System.Diagnostics.Eventing.Reader.PathType]::LogName, $xpath)
$query.ReverseDirection = $true
$reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
$rawEvents = New-Object System.Collections.Generic.List[object]
try { $maxScan=1000; $scanned=0; while ($scanned -lt $maxScan -and ($ev=$reader.ReadEvent())) { $scanned++; $evPid=[int]$ev.ProcessId; if ($vmwpStartByPid.ContainsKey($evPid) -and ($ev.TimeCreated -ge $vmwpStartByPid[$evPid])) { $msg=try{$ev.FormatDescription()}catch{""}; if([string]::IsNullOrEmpty($msg)){$msg=$ev.ToXml()}; $rawEvents.Add([pscustomobject]@{ProcessId=$evPid;TimeCreated=$ev.TimeCreated;RecordId=[long]$ev.RecordId;Id=[int]$ev.Id;Message=[string]$msg}) } } } finally { $reader.Dispose() }
$events = @($rawEvents | Sort-Object RecordId)

$stateByPidAndPath = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)

foreach ($ev in $events) {
    $msg = [string]$ev.Message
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
    }
}

$attached = @(
    $stateByPidAndPath.Values |
    Where-Object { $_.EventId -eq 17 } |
    Sort-Object Pid, Path -Unique
)

if ($attached.Count -eq 0) {
    Write-Output '[INFO] No attached VHD paths found in VHDMP events.'
    exit 3
}

$idx = 0
foreach ($item in $attached) {
    $pathBytes = [Text.Encoding]::UTF8.GetBytes($item.Path)
    $pathB64 = [Convert]::ToBase64String($pathBytes)
    Write-Output "@@ATTACHMENT|$($item.Pid)|$idx|ADD|$pathB64"
    $idx++
}
PS
    )

    output=$(run_win32 "$PS_EXE" -NoProfile -ExecutionPolicy Bypass -EncodedCommand "$encoded" 2>&1) || rc=$?
    printf '%s\n' "$output" | sed '/^@@ATTACHMENT|/d'

    if ((rc != 0)); then
        warn "免 UAC VHDMP 查詢失敗（exit code: $rc）。"
        return "$rc"
    fi

    HV_ATTACHMENT_CONTROLLER=()
    HV_ATTACHMENT_STATE=()
    HV_ATTACHMENT_PATH=()

    while IFS='|' read -r marker controller attachment state path_b64; do
        [[ "$marker" == "@@ATTACHMENT" ]] || continue
        [[ "$controller" =~ ^[0-9]+$ ]] || continue
        [[ "$attachment" =~ ^[0-9]+$ ]] || continue

        local decoded_path=""
        local attachment_key="${controller}:${attachment}"

        controller="${controller//$'
'/}"
        attachment="${attachment//$'
'/}"
        state="${state//$'
'/}"
        path_b64="${path_b64//$'
'/}"
        attachment_key="${controller}:${attachment}"

        if [[ -n "$path_b64" ]]; then
            if ! decoded_path=$(printf '%s' "$path_b64" | tr -d '\r\n ' | base64 -d 2>/dev/null); then
                warn "PID $controller 項目 $attachment 路徑 Base64 解碼失敗（raw: [$path_b64]）。"
                continue
            fi
        fi

        HV_ATTACHMENT_CONTROLLER["$attachment_key"]="$controller"
        HV_ATTACHMENT_STATE["$attachment_key"]="$state"
        HV_ATTACHMENT_PATH["$attachment_key"]="$decoded_path"
    done <<<"$output"

    if [[ ${#HV_ATTACHMENT_STATE[@]} -eq 0 ]]; then
        warn "VHDMP 未解析出任何有效的掛載路徑。"
        return 1
    fi

    section "Bash: Parsed VHDMP attachments (no UAC)"
    printf '%-12s %-12s %-12s %s\n' "VMWP_PID" "INDEX" "STATE" "VHDX PATH"
    local attachment_key
    for attachment_key in "${!HV_ATTACHMENT_STATE[@]}"; do
        printf '%-12s %-12s %-12s %s\n' \
            "${HV_ATTACHMENT_CONTROLLER[$attachment_key]}" \
            "${attachment_key#*:}" \
            "${HV_ATTACHMENT_STATE[$attachment_key]}" \
            "${HV_ATTACHMENT_PATH[$attachment_key]}"
    done

    return 0
}

query_windows_events() {
    local answer

    section "Windows: VHDMP events (no UAC)"

    if query_windows_events_vhdmp; then
        return 0
    fi

    section "Windows: Hyper-V Compute events (fallback)"
    warn "免 UAC 查詢未取得資料，改回詢問是否使用 UAC 查詢 Event ID 2007。"
    printf '\n'
    read -r -p "是否透過 UAC 以管理員權限查詢？ [y/N] " answer || answer=""

    case "$answer" in
    y | Y | yes | YES)
        if query_windows_events_elevated; then
            return 0
        fi
        warn "未能取得管理員權限或 Hyper-V 事件讀取失敗。"
        warn "因此本次禁止執行 ZFS Destroy，也禁止刪除任何 VHDX。"
        return 1
        ;;
    *)
        warn "已略過 UAC 查詢；無法驗證 VHDX ↔ SCSI Page 83 身分。"
        warn "因此本次禁止執行 ZFS Destroy，也禁止刪除任何 VHDX。"
        return 1
        ;;
    esac
}

query_windows_events_elevated() {
    local encoded=""
    local output
    local rc

    info "準備呼叫 Windows RunAs..."

    encoded=$(
        cat <<'PS' | ps_encode
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

try {
    $prefix = Join-Path $env:TEMP (
        'wsl-zpool-' + [guid]::NewGuid().ToString()
    )

    $outFile   = "$prefix.xml"
    $errFile   = "$prefix.err"
    $exitFile  = "$prefix.exit"
    $debugFile = "$prefix.debug"
    $childFile = "$prefix.child.ps1"

    $childScript = @'
param(
    [string]$OutFile,
    [string]$ErrFile,
    [string]$ExitFile,
    [string]$DebugFile
)

$ErrorActionPreference = 'Stop'

try {
    [IO.File]::WriteAllText(
        $DebugFile,
        "CHILD_STARTED`r`n"
    )

    [IO.File]::AppendAllText(
        $DebugFile,
        "IDENTITY: $(& whoami.exe)`r`n"
    )

    $channel = 'Microsoft-Windows-Hyper-V-Compute-Operational'
    $query = '*[System[(EventID=2007)]]'
    $wevtutil = "$env:SystemRoot\System32\wevtutil.exe"

    [IO.File]::AppendAllText(
        $DebugFile,
        "BEFORE_WEVTUTIL`r`n"
    )

    & $wevtutil qe $channel "/q:$query" /rd:true /c:500 /f:xml `
        1> $OutFile `
        2> $ErrFile

    $rc = $LASTEXITCODE

    [IO.File]::AppendAllText(
        $DebugFile,
        "WEVTUTIL_EXIT: $rc`r`n"
    )

    [IO.File]::WriteAllText(
        $ExitFile,
        [string]$rc,
        [Text.Encoding]::ASCII
    )

    [IO.File]::AppendAllText(
        $DebugFile,
        "EXITFILE_WRITTEN`r`n"
    )

    exit $rc
}
catch {
    try {
        [IO.File]::AppendAllText(
            $DebugFile,
            "CHILD_EXCEPTION: $($_.Exception.ToString())`r`n"
        )
    }
    catch {
        # Debug logging failure must not hide the original error.
    }

    exit 90
}
'@

    [IO.File]::WriteAllText(
        $childFile,
        $childScript,
        [Text.Encoding]::Unicode
    )

    $argumentList = @(
        '-NoProfile'
        '-ExecutionPolicy'
        'Bypass'
        '-File'
        "`"$childFile`""
        '-OutFile'
        "`"$outFile`""
        '-ErrFile'
        "`"$errFile`""
        '-ExitFile'
        "`"$exitFile`""
        '-DebugFile'
        "`"$debugFile`""
    ) -join ' '

    $process = Start-Process `
        -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
        -Verb RunAs `
        -Wait `
        -PassThru `
        -ArgumentList $argumentList

    Write-Output "Elevated child exit code: $($process.ExitCode)"

    Write-Output '=== Elevated wevtutil result ==='

    if (Test-Path -LiteralPath $exitFile) {
        $queryExit = [int](Get-Content -LiteralPath $exitFile -Raw)
        Write-Output "wevtutil exit code: $queryExit"
    }
    else {
        Write-Output '[ERROR] Elevated process did not write exit code.'
        Write-Output "PowerShell process exit code: $($process.ExitCode)"
        $queryExit = 1
    }

if (Test-Path -LiteralPath $outFile) {

    try {
        $rawXml = Get-Content -LiteralPath $outFile -Raw

        # Remove XML declaration if present.
        $rawXml = $rawXml -replace '^\s*<\?xml[^>]*\?>', ''

        # Wrap multiple Event elements in one root element.
        [xml]$doc = "<Events>$rawXml</Events>"

        $parsedEvents = @()

        foreach ($event in $doc.SelectNodes(
            "/*[local-name()='Events']/*[local-name()='Event']"
        )) {
            $system = $event.SelectSingleNode(
                "./*[local-name()='System']"
            )

            if (-not $system) {
                continue
            }

            $timeNode = $system.SelectSingleNode(
                "./*[local-name()='TimeCreated']"
            )

            $recordNode = $system.SelectSingleNode(
                "./*[local-name()='EventRecordID']"
            )
$userData = $event.SelectSingleNode(
    ".//*[local-name()='VmlEventLog']"
)

if (-not $userData) {
    continue
}

$paramNode = $userData.SelectSingleNode(
    "./*[local-name()='Parameter0']"
)

$resultNode = $userData.SelectSingleNode(
    "./*[local-name()='Result']"
)

if (-not $paramNode) {
    continue
}

$data = $paramNode.InnerText | ConvertFrom-Json
$resourcePath = [string]$data.ResourcePath

if ($resourcePath -notmatch '^VirtualMachine/Devices/Scsi/(\d+)/Attachments/(\d+)$') {
    continue
}

$controller = $Matches[1]
$attachment = $Matches[2]

$timeLocal = $null

if ($timeNode) {
    $timeLocal = [DateTimeOffset]::Parse(
        $timeNode.GetAttribute('SystemTime')
    ).ToLocalTime()
}

$recordID = ''

if ($recordNode) {
    $recordID = [string]$recordNode.InnerText
}

$result = ''

if ($resultNode) {
    $result = [string]$resultNode.InnerText
}

$parsedEvents += [pscustomobject]@{
    TimeCreated = $timeLocal
    RecordID    = $recordID
    RequestType = [string]$data.RequestType
    Attachment  = $attachment
    Result      = $result
    Path        = [string]$data.Settings.Path
    Controller = $controller
}
        }

                # ------------------------------------------------------------
        # Emit latest Hyper-V attachment state for Bash
        # ------------------------------------------------------------

        $latestByAttachment = @(
            $parsedEvents |
                Group-Object -Property {
                    "$($_.Controller)|$($_.Attachment)"
                } |
                ForEach-Object {
                    $_.Group |
                        Sort-Object {
                            [long]$_.RecordID
                        } -Descending |
                        Select-Object -First 1
                }
        )

        foreach ($event in $latestByAttachment) {
            $controller = [string]$event.Controller
            $attachment = [string]$event.Attachment
            $requestType = ([string]$event.RequestType).ToUpperInvariant()
            $result = ([string]$event.Result).Trim()

            if ($result -ne '0x00000000') {
                $state = 'UNKNOWN'
            }
            elseif ($requestType -eq 'ADD') {
                $state = 'ADD'
            }
            elseif ($requestType -eq 'REMOVE') {
                $state = 'REMOVE'
            }
            else {
                $state = 'UNKNOWN'
            }

            $path = [string]$event.Path
            $pathBytes = [System.Text.Encoding]::UTF8.GetBytes($path)
            $pathBase64 = [Convert]::ToBase64String($pathBytes)

            Write-Output "@@ATTACHMENT|$controller|$attachment|$state|$pathBase64"
        }

        if ($parsedEvents.Count -eq 0) {
            Write-Output '[INFO] No SCSI attachment events found.'
        }
    }
    catch {
        Write-Output "[XML_PARSE_ERROR] $($_.Exception.Message)"
        Write-Output '[INFO] Raw XML is preserved at:'
        Write-Output $outFile
    }
}

if (Test-Path -LiteralPath $errFile) {
    $err = Get-Content -LiteralPath $errFile -Raw

    if (-not [string]::IsNullOrWhiteSpace($err)) {
        Write-Output '=== wevtutil stderr ==='
        Write-Output $err
    }
}

    exit $queryExit
}
catch {
    Write-Output "[UAC_ERROR] $($_.Exception.Message)"
    exit 6
}
PS
    )

    output=$(run_win32 "$PS_EXE" -NoProfile -ExecutionPolicy Bypass -EncodedCommand "$encoded" 2>&1)
    rc=$?

    printf '%s\n' "$output" | sed '/^@@ATTACHMENT|/d'

    if [[ "$rc" -ne 0 ]]; then
        warn "管理員查詢失敗，PowerShell exit code: $rc"
        return "$rc"
    fi

    # ------------------------------------------------------------
    # Parse machine-readable Hyper-V attachment records
    # ------------------------------------------------------------

    HV_ATTACHMENT_CONTROLLER=()
    HV_ATTACHMENT_STATE=()
    HV_ATTACHMENT_PATH=()

    while IFS='|' read -r marker controller attachment state path_b64; do
        [[ "$marker" == "@@ATTACHMENT" ]] || continue
        [[ "$controller" =~ ^[0-9]+$ ]] || continue
        [[ "$attachment" =~ ^[0-9]+$ ]] || continue

        local decoded_path=""
        local attachment_key="${controller}:${attachment}"

        # Remove Windows CRLF carriage return.
        controller="${controller//$'\r'/}"
        attachment="${attachment//$'\r'/}"
        state="${state//$'\r'/}"
        path_b64="${path_b64//$'\r'/}"

        attachment_key="${controller}:${attachment}"

        if [[ -n "$path_b64" ]]; then
            if ! decoded_path=$(printf '%s' "$path_b64" | tr -d '\r\n ' | base64 -d 2>/dev/null); then
                warn "Controller $controller Attachment $attachment 路徑 Base64 解碼失敗。"
                continue
            fi
        fi

        HV_ATTACHMENT_CONTROLLER["$attachment_key"]="$controller"
        HV_ATTACHMENT_STATE["$attachment_key"]="$state"
        HV_ATTACHMENT_PATH["$attachment_key"]="$decoded_path"

    done <<<"$output"

    # ------------------------------------------------------------
    # Display parsed attachment records
    # ------------------------------------------------------------

    section "Bash: Parsed Hyper-V attachments"

    if [[ ${#HV_ATTACHMENT_STATE[@]} -eq 0 ]]; then
        warn "沒有取得任何有效的 Attachment 資料。"
    else
        printf '%-12s %-12s %-12s %s\n' \
            "CONTROLLER" "ATTACHMENT" "STATE" "VHDX PATH"

        for attachment_key in "${!HV_ATTACHMENT_STATE[@]}"; do
            printf '%-12s %-12s %-12s %s\n' \
                "${HV_ATTACHMENT_CONTROLLER[$attachment_key]}" \
                "${attachment_key#*:}" \
                "${HV_ATTACHMENT_STATE[$attachment_key]}" \
                "${HV_ATTACHMENT_PATH[$attachment_key]}"
        done
    fi

    return 0
}

classify_hv_attachment_evidence() {
    local expected_path="$1" query_rc="$2"
    local expected_normalized key state path normalized
    local matching_add="" matching_remove=""

    ((query_rc == 0)) || return 2
    [[ -n "$expected_path" ]] || return 2

    expected_normalized="$(printf '%s' "$expected_path" | sed 's#\\#/#g' | sed -E 's#^//\?/##' | tr '[:upper:]' '[:lower:]')"

    for key in "${!HV_ATTACHMENT_STATE[@]}"; do
        state="${HV_ATTACHMENT_STATE[$key]-}"
        path="${HV_ATTACHMENT_PATH[$key]-}"
        [[ -n "$path" ]] || continue
        normalized="$(printf '%s' "$path" | sed 's#\\#/#g' | sed -E 's#^//\?/##' | tr '[:upper:]' '[:lower:]')"
        [[ "$normalized" == "$expected_normalized" ]] || continue

        case "${state^^}" in
            ADD) matching_add="$key" ;;
            REMOVE) matching_remove="$key" ;;
        esac
    done

    if [[ -n "$matching_add" ]]; then
        printf '%s\n' "$matching_add"
        return 0
    fi
    if [[ -n "$matching_remove" ]]; then
        printf '%s\n' "$matching_remove"
        return 1
    fi
    return 2
}

run_wsl_unmount_elevated() {
    local vhdx_path="$1" path_b64 encoded rc
    if [[ ! -x "$PS_EXE" ]]; then
        warn "找不到 PowerShell，無法透過 UAC 重試卸載。"
        return 1
    fi
    path_b64="$(printf '%s' "$vhdx_path" | iconv -f UTF-8 -t UTF-16LE | base64 -w 0)" || return 1
    encoded="$(cat <<PS | ps_encode
\$ErrorActionPreference = 'Stop'
\$path = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$path_b64'))
try {
    \$wsl = Join-Path \$env:WINDIR 'System32\wsl.exe'
    \$arguments = '--unmount "' + \$path + '"'
    \$process = Start-Process -FilePath \$wsl -ArgumentList \$arguments -Verb RunAs -Wait -PassThru
    Write-Output "WSL_UNMOUNT_EXIT=\$(\$process.ExitCode)"
    exit [int]\$process.ExitCode
} catch {
    Write-Error \$_
    exit 125
}
PS
)" || return 1
    # Do not capture Windows PowerShell stdout in a Bash variable: Windows
    # interop output may contain NUL bytes. Keep stderr visible and trust the
    # process exit code for success/failure.
    if run_win32 "$PS_EXE" -NoProfile -ExecutionPolicy Bypass -EncodedCommand "$encoded" >/dev/null; then
        rc=0
    else
        rc=$?
    fi
    return "$rc"
}

detach_vhdx_from_wsl() {
    local vhdx_path="$1" rc
    local wsl_exe="${WSL_EXE:-/mnt/c/Windows/System32/wsl.exe}"

    section "Detach target VHDX from WSL"
    if [[ -z "$vhdx_path" ]]; then
        warn "目標 VHDX 路徑為空；拒絕呼叫 wsl --unmount。"
        return 1
    fi
    case "$vhdx_path" in
        [A-Za-z]:\\*|\\\\?\\[A-Za-z]:\\*) ;;
        *)
            warn "VHDX 路徑不是可辨識的 Windows 絕對路徑；拒絕卸載。"
            return 1
            ;;
    esac
    if [[ ! -x "$wsl_exe" ]]; then
        warn "找不到可執行的 wsl.exe：$wsl_exe"
        return 1
    fi

    info "只對指定 VHDX 執行 wsl.exe --unmount；不會省略 DiskPath。"
    # wsl.exe may emit NUL-containing Windows interop output. Its stdout is
    # not needed; leave stderr visible and capture only the real exit status.
    if run_win32 "$wsl_exe" --unmount "$vhdx_path" >/dev/null; then
        rc=0
    else
        rc=$?
    fi
    if ((rc != 0)); then
        warn "一般權限的 wsl.exe --unmount 回傳非零（$rc）。"
        local elevate_answer=""
        read -r -p "是否透過 UAC 以管理員權限重試指定 VHDX 卸載？ [y/N] " elevate_answer || elevate_answer=""
        case "$elevate_answer" in
            y|Y|yes|YES)
                if run_wsl_unmount_elevated "$vhdx_path"; then
                    rc=0
                else
                    warn "UAC 卸載重試失敗或遭取消。"
                    return 1
                fi
                ;;
            *)
                warn "未進行 UAC 重試；VHDX detach 尚未確認。"
                return 1
                ;;
        esac
    fi
    printf '[PASS] 指定 VHDX 的 WSL unmount 命令已成功返回。\n'
    return 0
}

remove_vhdx_from_mount_list() {
    local vhdx_path="$1"
    local list_file="${WSL_VHD_MOUNT_LIST_TEST_FILE:-$VHDX_MOUNT_LIST}"

    section "Remove VHDX from shared mount list"
    if [[ -z "$vhdx_path" ]]; then
        warn "沒有唯一的目標 VHDX；不修改 mount list。"
        return 1
    fi
    if [[ ! -e "$list_file" ]]; then
        info "Mount list 不存在：$list_file；沒有需要移除的項目。"
        return 0
    fi
    if [[ ! -f "$list_file" ]]; then
        warn "Mount list 不是一般檔案：$list_file；拒絕修改。"
        return 1
    fi

    sudo python3 - "$list_file" "$vhdx_path" <<'PY'
import os, shutil, stat, sys, tempfile
from datetime import datetime
from pathlib import Path

path = Path(sys.argv[1])
target = sys.argv[2]

def norm(value):
    value = value.strip().replace('\\', '/').rstrip('/')
    while value.startswith('//?/'):
        value = value[4:]
    return value.casefold()

try:
    st = path.stat()
    original = path.read_bytes()
except Exception as exc:
    raise SystemExit(f"ERROR: cannot read mount list: {exc}")

text = original.decode('utf-8')
lines = text.splitlines(keepends=True)
kept, removed = [], []
for line in lines:
    body = line.rstrip('\r\n')
    stripped = body.strip()
    if stripped and not stripped.startswith('#') and norm(stripped) == norm(target):
        removed.append(line)
    else:
        kept.append(line)

print(f"Mount list : {path}")
print(f"Target     : {target}")
if not removed:
    print("[UNCHANGED] Exact VHDX path is not present; no file modification.")
    raise SystemExit(0)

updated = ''.join(kept).encode('utf-8')
print("----- BEFORE -----")
print(text, end='' if text.endswith(('\n', '\r')) else '\n')
print("----- AFTER -----")
print(updated.decode('utf-8'), end='' if updated.endswith((b'\n', b'\r')) else '\n')
print(f"[INFO] Exact matching entries to remove: {len(removed)}")

stamp = datetime.now().strftime('%Y%m%d-%H%M%S')
backup = path.with_name(f"{path.name}.bak.{stamp}.{os.getpid()}")
shutil.copy2(path, backup)
fd, temp_name = tempfile.mkstemp(prefix=f'.{path.name}.', dir=str(path.parent))
try:
    with os.fdopen(fd, 'wb') as out:
        out.write(updated)
        out.flush()
        os.fsync(out.fileno())
        os.fchmod(out.fileno(), stat.S_IMODE(st.st_mode))
        if os.geteuid() == 0:
            os.fchown(out.fileno(), st.st_uid, st.st_gid)
    os.replace(temp_name, path)
except Exception:
    try: os.unlink(temp_name)
    except OSError: pass
    raise

if path.read_bytes() != updated:
    raise SystemExit(f"ERROR: post-write verification failed; backup retained: {backup}")
print("[PASS] Removed exact VHDX path from mount list.")
print(f"[INFO] Backup: {backup}")
PY
}


delete_vhdx_file() {
    local vhdx_path="$1" expected_page83="$2"
    local page_output="" page_record="" fresh_page83=""
    local path_b64="" encoded="" rc=0

    section "Delete verified VHDX file"

    if [[ -z "$vhdx_path" || -z "$expected_page83" ]]; then
        warn "VHDX 路徑或原始 Page83 身分缺失；拒絕刪除。"
        return 1
    fi
    if [[ ! -x "$PS_EXE" ]]; then
        warn "找不到 PowerShell；無法安全刪除 VHDX。"
        return 1
    fi

    # Re-read the VHDX metadata immediately before deletion. This is a
    # direct file parse; it does not use Get-VHD or infer identity by path.
    page_output="$(read_vhdx_page83 "$vhdx_path" 2>&1)" || rc=$?
    page_record="$(printf '%s\n' "$page_output" | tr -d '\r' | grep '^@@VHDX|' | tail -n 1 || true)"
    if ((rc != 0)) || [[ ! "$page_record" =~ ^@@VHDX\|OK\|([[:xdigit:]]{32})$ ]]; then
        warn "刪除前無法重新讀取 VHDX Page83；拒絕刪除。"
        printf '%s\n' "$page_output" | grep -v '^@@VHDX|' || true
        return 1
    fi
    fresh_page83="${BASH_REMATCH[1],,}"
    if [[ "$fresh_page83" != "${expected_page83,,}" ]]; then
        warn "刪除前 VHDX Page83 與 Destroy 前記錄不一致；拒絕刪除。"
        warn "Expected: ${expected_page83,,}"
        warn "Current : $fresh_page83"
        return 1
    fi

    path_b64="$(printf '%s' "$vhdx_path" | iconv -f UTF-8 -t UTF-16LE | base64 -w 0)" || return 1
    encoded="$(cat <<PS | ps_encode
\$ErrorActionPreference = 'Stop'
try {
    \$path = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$path_b64'))
    if (-not [IO.File]::Exists(\$path)) {
        throw "Target VHDX file does not exist or is not a regular file."
    }
    [IO.File]::Delete(\$path)
    if ([IO.File]::Exists(\$path)) {
        throw "VHDX still exists after deletion."
    }
    exit 0
}
catch {
    [Console]::Error.WriteLine(\$_.Exception.Message)
    exit 1
}
PS
)" || return 1

    # Do not capture Windows PowerShell stdout in Bash; preserve stderr and
    # use the process exit code as the deletion result.
    if run_win32 "$PS_EXE" -NoProfile -ExecutionPolicy Bypass -EncodedCommand "$encoded" >/dev/null; then
        printf '[PASS] VHDX Page83 身分再次確認、指定 VHDX 已刪除。\n'
        return 0
    else
        rc=$?
        warn "VHDX 刪除失敗（PowerShell exit code: $rc）。"
        return 1
    fi
}
