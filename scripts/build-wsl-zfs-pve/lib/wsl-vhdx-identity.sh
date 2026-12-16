#!/usr/bin/env bash
# Shared WSL VHDX <-> Linux block-device identity functions.
# Page83 SHA256 is authoritative; WWID/by-id are independent cross-checks.


wsl_vhdx_normalize_path() {
    local value="${1-}"
    value="${value//\\//}"
    value="${value,,}"
    if [[ "${value:0:4}" == '//?/' ]]; then value="${value:4}"; fi
    # VHDX registrations are drive-letter paths, so repeated separators
    # are equivalent and can be collapsed without affecting UNC semantics.
    while [[ "$value" == *//* ]]; do value="${value//\/\//\/}"; done
    value="${value%/}"
    printf '%s' "$value"
}

_wsl_identity_sys_root() { printf '%s' "${WSL_IDENTITY_SYS_ROOT:-/sys}"; }
_wsl_identity_dev_root() { printf '%s' "${WSL_IDENTITY_DEV_ROOT:-/dev}"; }

_wsl_identity_is_block_device() {
    if [[ "${WSL_IDENTITY_TEST_MODE:-0}" == 1 ]]; then
        [[ -e "$1" ]]
    else
        [[ -b "$1" ]]
    fi
}

# Normalize WWID values from sysfs and by-id to the map's canonical form.
# Example: naa.60022480... -> 60022480...
_wsl_identity_normalize_wwid() {
    local value="${1-}"
    value="${value,,}"
    value="${value#naa.}"
    printf '%s' "$value"
}

# Compare WWIDs while accepting the known SCSI designator representation:
# 3 + 32-digit NAA, versus the equivalent 32-digit NAA reported by sysfs.
# No arbitrary prefix stripping or partial matching is permitted.
_wsl_identity_wwid_matches() {
    local expected actual expected_naa="" actual_naa=""

    expected="$(_wsl_identity_normalize_wwid "${1-}")"
    actual="$(_wsl_identity_normalize_wwid "${2-}")"

    [[ -n "$expected" && -n "$actual" ]] || return 1
    [[ "$expected" == "$actual" ]] && return 0

    if [[ "$expected" =~ ^3(6[0-9a-f]{31})$ ]]; then
        expected_naa="${BASH_REMATCH[1]}"
    fi
    if [[ "$actual" =~ ^3(6[0-9a-f]{31})$ ]]; then
        actual_naa="${BASH_REMATCH[1]}"
    fi

    [[ -n "$expected_naa" && "$actual" == "$expected_naa" ]] && return 0
    [[ -n "$actual_naa" && "$expected" == "$actual_naa" ]] && return 0
    return 1
}

# Return PAGE83_SHA256|WWID|BY_ID for the whole disk, accepting a partition.
# sysfs WWID is preferred; by-id is a secondary source and cross-check.
read_live_disk_identity() {
    local device="${1:?device is required}"
    local sys_root dev_root real sysfs_real parent candidate resolved
    local sha="" wwid="" byid="" sysfs_wwid="" byid_wwid="" byid_naa=""

    sys_root="$(_wsl_identity_sys_root)"
    dev_root="$(_wsl_identity_dev_root)"

    real="$(readlink -f "$device" 2>/dev/null)" || return 1
    _wsl_identity_is_block_device "$real" || return 1

    sysfs_real="$(readlink -f "$sys_root/class/block/${real##*/}" 2>/dev/null)" || return 1
    [[ -d "$sysfs_real" ]] || return 1
    if [[ -e "$sysfs_real/partition" ]]; then
        parent="$(basename "$(dirname "$sysfs_real")")"
    else
        parent="$(basename "$sysfs_real")"
    fi

    real="$(readlink -f "$dev_root/$parent" 2>/dev/null)" || return 1
    _wsl_identity_is_block_device "$real" || return 1

    if [[ -r "$sys_root/block/$parent/device/vpd_pg83" ]]; then
        sha="$(sha256sum "$sys_root/block/$parent/device/vpd_pg83" 2>/dev/null | awk '{print $1}')"
    fi

    if [[ -r "$sys_root/block/$parent/device/wwid" ]]; then
        IFS= read -r sysfs_wwid < "$sys_root/block/$parent/device/wwid" || true
        sysfs_wwid="$(_wsl_identity_normalize_wwid "$sysfs_wwid")"
    fi

    for candidate in "$dev_root"/disk/by-id/scsi-*; do
        [[ -L "$candidate" ]] || continue
        resolved="$(readlink -f "$candidate" 2>/dev/null)" || continue
        [[ "$resolved" == "$real" ]] || continue

        byid="${candidate##*/}"
        byid_wwid="$(_wsl_identity_normalize_wwid "${byid#scsi-}")"
        break
    done

    # by-id may include a SCSI designator prefix "3" before a 32-digit NAA.
    # Accept that representation only when its NAA value matches sysfs.
    if [[ -n "$sysfs_wwid" && -n "$byid_wwid" && "$sysfs_wwid" != "$byid_wwid" ]]; then
        if [[ "$byid_wwid" =~ ^3(6[0-9a-f]{31})$ ]]; then
            byid_naa="${BASH_REMATCH[1]}"
            if [[ "$sysfs_wwid" == "$byid_naa" ]]; then
                wwid="$byid_wwid"
            else
                wwid="__WWID_CONFLICT__"
            fi
        else
            wwid="__WWID_CONFLICT__"
        fi
    elif [[ -n "$byid_wwid" ]]; then
        wwid="$byid_wwid"
    else
        wwid="$sysfs_wwid"
    fi

    printf '%s|%s|%s\n' "$sha" "$wwid" "$byid"
}

# Resolve one map row without changing the map.
# Results: ATTACHED, DETACHED, AMBIGUOUS, WWID-MISMATCH, WWID-UNAVAILABLE.
# A Page83 match with a configured WWID is accepted only when WWID also agrees.
resolve_map_identity() {
    local map_byid="${1-}" map_wwid="${2-}" map_sha="${3-}"
    local sys_root dev_root candidate real parent live_sha live_wwid live_byid identity
    local map_wwid_normalized
    local -a exact_matches=() mismatch_matches=() legacy_matches=()
    local -A seen=()

    RESOLVED_DEVICE='-'
    RESOLVED_STATUS='DETACHED'
    map_wwid_normalized="$(_wsl_identity_normalize_wwid "$map_wwid")"
    sys_root="$(_wsl_identity_sys_root)"
    dev_root="$(_wsl_identity_dev_root)"

    if [[ -n "$map_sha" ]]; then
        for candidate in "$sys_root"/block/*/device/vpd_pg83; do
            [[ -r "$candidate" ]] || continue
            live_sha="$(sha256sum "$candidate" 2>/dev/null | awk '{print $1}')"
            [[ -n "$live_sha" && "${live_sha,,}" == "${map_sha,,}" ]] || continue
            parent="${candidate#"$sys_root"/block/}"
            parent="${parent%%/*}"
            real="$(readlink -f "$dev_root/$parent" 2>/dev/null)" || continue
            _wsl_identity_is_block_device "$real" || continue
            [[ -n "${seen[$real]:-}" ]] && continue
            seen[$real]=1

            identity="$(read_live_disk_identity "$real" 2>/dev/null || true)"
            IFS='|' read -r _live_sha live_wwid live_byid <<< "$identity"
            if [[ -n "$map_wwid_normalized" ]]; then
                live_wwid="$(_wsl_identity_normalize_wwid "$live_wwid")"
                if [[ -n "$live_wwid" ]] &&
                   _wsl_identity_wwid_matches "$map_wwid_normalized" "$live_wwid"; then
                    exact_matches+=("$real")
                else
                    mismatch_matches+=("$real")
                fi
            else
                exact_matches+=("$real")
            fi
        done

        if (( ${#exact_matches[@]} == 1 )); then
            RESOLVED_DEVICE="${exact_matches[0]}"
            RESOLVED_STATUS='ATTACHED'
        elif (( ${#exact_matches[@]} > 1 )); then
            RESOLVED_STATUS='AMBIGUOUS'
        elif (( ${#mismatch_matches[@]} == 1 )); then
            RESOLVED_DEVICE="${mismatch_matches[0]}"
            identity="$(read_live_disk_identity "$RESOLVED_DEVICE" 2>/dev/null || true)"
            IFS='|' read -r _live_sha live_wwid _live_byid <<< "$identity"
            live_wwid="$(_wsl_identity_normalize_wwid "$live_wwid")"
            if [[ -n "$map_wwid_normalized" && -n "$live_wwid" ]]; then
                RESOLVED_STATUS='WWID-MISMATCH'
            else
                RESOLVED_STATUS='WWID-UNAVAILABLE'
            fi
        elif (( ${#mismatch_matches[@]} > 1 )); then
            RESOLVED_STATUS='AMBIGUOUS'
        fi
        return 0
    fi

    # Legacy map rows without Page83: require a unique by-id/WWID match.
    [[ -n "$map_wwid" || -n "$map_byid" ]] || return 0
    for candidate in "$dev_root"/disk/by-id/scsi-*; do
        [[ -L "$candidate" ]] || continue
        live_byid="${candidate##*/}"
        live_wwid="${live_byid#scsi-}"
        [[ -z "$map_wwid" || "${live_wwid,,}" == "${map_wwid,,}" ]] || continue
        [[ -z "$map_byid" || "$live_byid" == "$map_byid" ]] || continue
        real="$(readlink -f "$candidate" 2>/dev/null)" || continue
        _wsl_identity_is_block_device "$real" || continue
        [[ -n "${seen[$real]:-}" ]] && continue
        seen[$real]=1
        legacy_matches+=("$real")
    done

    if (( ${#legacy_matches[@]} == 1 )); then
        RESOLVED_DEVICE="${legacy_matches[0]}"
        RESOLVED_STATUS='ATTACHED'
    elif (( ${#legacy_matches[@]} > 1 )); then
        RESOLVED_STATUS='AMBIGUOUS'
    fi
    return 0
}


# Read 16-byte Page 83 Data GUID (32 lowercase hex chars) directly from a Windows VHDX file.
# Tries direct Linux /mnt/<drive> read first; falls back to PowerShell FileShare.ReadWrite if locked.
read_vhdx_file_page83_guid() {
    local win_path="${1:?Windows VHDX path is required}"
    local ps_exe="${PS_EXE:-${WSL_VHDX_POWERSHELL_EXE:-/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe}}"
    python3 - "$win_path" "$ps_exe" <<'PYVHDX'
import base64, os, re, struct, subprocess, sys, uuid

win_path = sys.argv[1].strip()
ps_exe = sys.argv[2]

META_GUID = uuid.UUID("8b7ca206-4790-4b9a-b8fe-575f050f886e").bytes_le
PAGE83_GUID = uuid.UUID("beca12ab-b2e6-4523-93ef-c309e000c746").bytes_le

def clean_win_path(p: str) -> str:
    p = p.strip()
    if p.startswith("\\\\?\\") or p.startswith("//?/"):
        p = p[4:]
    return p

def to_linux_path(p: str):
    c = clean_win_path(p).replace("\\", "/")
    m = re.match(r"^([A-Za-z]):/(.*)$", c)
    if not m:
        return None
    return f"/mnt/{m.group(1).lower()}/{m.group(2)}"

def parse_vhdx_linux(path: str) -> str:
    with open(path, "rb") as f:
        if f.read(8) != b"vhdxfile":
            raise ValueError("not a VHDX file")
        meta_off = None
        for reg_off in (0x30000, 0x40000):
            f.seek(reg_off)
            hdr = f.read(16)
            if len(hdr) < 16 or hdr[:4] != b"regi":
                continue
            count = struct.unpack_from("<I", hdr, 8)[0]
            entries = f.read(count * 32)
            for i in range(count):
                g = entries[i*32 : i*32+16]
                if g == META_GUID:
                    meta_off = struct.unpack_from("<Q", entries, i*32+16)[0]
                    break
            if meta_off is not None:
                break
        if meta_off is None:
            raise ValueError("metadata region not found")
        f.seek(meta_off)
        mhdr = f.read(32)
        if len(mhdr) < 32 or mhdr[:8] != b"metadata":
            raise ValueError("invalid metadata header")
        mcount = struct.unpack_from("<H", mhdr, 10)[0]
        mentries = f.read(mcount * 32)
        for i in range(mcount):
            g = mentries[i*32 : i*32+16]
            if g == PAGE83_GUID:
                item_off, item_len = struct.unpack_from("<II", mentries, i*32+16)
                if item_len < 16:
                    raise ValueError("invalid Page83 length")
                f.seek(meta_off + item_off)
                raw = f.read(16)
                if len(raw) != 16:
                    raise ValueError("truncated Page83 data")
                return raw.hex()
        raise ValueError("Page83 metadata item not found")

def parse_vhdx_ps(wpath: str) -> str:
    cpath = clean_win_path(wpath).replace("/", "\\").replace("'", "''")
    ps_script = f"""
$ErrorActionPreference = 'Stop'
$metaGuid = [Guid]'8b7ca206-4790-4b9a-b8fe-575f050f886e'
$p83Guid  = [Guid]'beca12ab-b2e6-4523-93ef-c309e000c746'
$fs = [System.IO.File]::Open('{cpath}', [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
try {{
  $br = New-Object System.IO.BinaryReader($fs)
  if ([System.Text.Encoding]::ASCII.GetString($br.ReadBytes(8)) -ne 'vhdxfile') {{ throw 'not vhdx' }}
  $metaOff = -1L
  foreach ($ro in @(0x30000, 0x40000)) {{
    $fs.Seek($ro, [System.IO.SeekOrigin]::Begin) | Out-Null
    if ([System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4)) -ne 'regi') {{ continue }}
    $null = $br.ReadUInt32()
    $cnt = $br.ReadUInt32()
    $null = $br.ReadUInt32()
    for ($i = 0; $i -lt $cnt; $i++) {{
      $g = [Guid]::new([byte[]]$br.ReadBytes(16))
      $off = $br.ReadUInt64()
      $null = $br.ReadUInt32()
      $null = $br.ReadUInt32()
      if ($g -eq $metaGuid) {{ $metaOff = [int64]$off; break }}
    }}
    if ($metaOff -ge 0) {{ break }}
  }}
  if ($metaOff -lt 0) {{ throw 'no metadata region' }}
  $fs.Seek($metaOff, [System.IO.SeekOrigin]::Begin) | Out-Null
  if ([System.Text.Encoding]::ASCII.GetString($br.ReadBytes(8)) -ne 'metadata') {{ throw 'bad metadata' }}
  $null = $br.ReadUInt16()
  $mcnt = $br.ReadUInt16()
  $null = $br.ReadBytes(20)
  for ($i = 0; $i -lt $mcnt; $i++) {{
    $g = [Guid]::new([byte[]]$br.ReadBytes(16))
    $ioff = $br.ReadUInt32()
    $ilen = $br.ReadUInt32()
    $null = $br.ReadBytes(8)
    if ($g -eq $p83Guid -and $ilen -ge 16) {{
      $fs.Seek($metaOff + [int64]$ioff, [System.IO.SeekOrigin]::Begin) | Out-Null
      $raw = [byte[]]$br.ReadBytes(16)
      Write-Output ([System.BitConverter]::ToString($raw).Replace('-','').ToLowerInvariant())
      exit 0
    }}
  }}
  throw 'no page83'
}} finally {{
  $fs.Dispose()
}}
"""
    enc = base64.b64encode(ps_script.encode("utf-16le")).decode("ascii")
    res = subprocess.run([ps_exe, "-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", enc],
                         capture_output=True, text=True, cwd="/mnt/c" if os.path.isdir("/mnt/c") else None)
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or f"powershell rc={res.returncode}")
    for ln in reversed(res.stdout.splitlines()):
        val = ln.strip().lower()
        if re.fullmatch(r"[0-9a-f]{32}", val):
            return val
    raise ValueError("unexpected PowerShell Page83 output")

lpath = to_linux_path(win_path)
if lpath and os.path.isfile(lpath):
    try:
        print(parse_vhdx_linux(lpath))
        sys.exit(0)
    except OSError:
        pass

if os.path.isfile(ps_exe) and os.access(ps_exe, os.X_OK):
    print(parse_vhdx_ps(win_path))
    sys.exit(0)

raise SystemExit(f"unable to read VHDX Page83: {win_path}")
PYVHDX
}

# Resolve a Linux block device by matching VHDX 32-hex Page 83 GUID against sysfs vpd_pg83.
# Sets RESOLVED_DEVICE and RESOLVED_STATUS (ATTACHED, DETACHED, AMBIGUOUS).
resolve_vhdx_page83_identity() {
    local target_guid="${1-}"
    local sys_root dev_root candidate parent real vpd_hex
    local -a matches=()
    local -A seen=()

    RESOLVED_DEVICE='-'
    RESOLVED_STATUS='DETACHED'
    target_guid="${target_guid,,}"
    [[ "$target_guid" =~ ^[0-9a-f]{32}$ ]] || return 1

    sys_root="$(_wsl_identity_sys_root)"
    dev_root="$(_wsl_identity_dev_root)"

    for candidate in "$sys_root"/block/*/device/vpd_pg83; do
        [[ -r "$candidate" ]] || continue
        vpd_hex="$(od -An -tx1 "$candidate" 2>/dev/null | tr -d ' \n' | tr '[:upper:]' '[:lower:]')"
        [[ -n "$vpd_hex" && "$vpd_hex" == *"$target_guid"* ]] || continue
        parent="${candidate#"$sys_root"/block/}"
        parent="${parent%%/*}"
        real="$(readlink -f "$dev_root/$parent" 2>/dev/null)" || continue
        _wsl_identity_is_block_device "$real" || continue
        [[ -n "${seen[$real]:-}" ]] && continue
        seen[$real]=1
        matches+=("$real")
    done

    if (( ${#matches[@]} == 1 )); then
        RESOLVED_DEVICE="${matches[0]}"
        RESOLVED_STATUS='ATTACHED'
    elif (( ${#matches[@]} > 1 )); then
        RESOLVED_STATUS='AMBIGUOUS'
    fi
    return 0
}
