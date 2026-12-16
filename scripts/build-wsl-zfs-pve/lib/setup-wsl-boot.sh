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
# Setup PowerShell invocation, boot helper installation, and VHDX boot mount registration (extracted from setup-wsl-zpool.sh).

run_powershell() {
    local ps_command="${1:?PowerShell command is required}"
    [[ -x "$PS_EXE" ]] || { echo "ERROR: 找不到或無法執行 PowerShell：$PS_EXE" >&2; return 1; }
    ( cd /mnt/c || exit 1; "$PS_EXE" -NoLogo -NoProfile -NonInteractive -Command "\$ErrorActionPreference = 'Stop'; ${ps_command}" )
}

install_boot_helper() {
    local src_helper="$SCRIPT_DIR/pve-wsl-mount-vhd.sh"
    local src_library="$SCRIPT_DIR/lib/wsl-vhdx-identity.sh"
    local stamp backup

    [[ -f "$src_helper" && -f "$src_library" ]] || {
        echo "[ERROR] 專案中缺少 boot helper 或 shared identity library。" >&2
        echo "        預期：$src_helper" >&2
        echo "        預期：$src_library" >&2
        return 1
    }

    echo "[PLAN] 安裝共用開機掛載元件："
    echo "       $src_library -> $VHDX_IDENTITY_LIB"
    echo "       $src_helper -> $VHDX_MOUNT_HELPER"

    stamp="$(date +%Y%m%d-%H%M%S)"
    if run_sudo test -e "$VHDX_IDENTITY_LIB" && run_sudo cmp -s -- "$src_library" "$VHDX_IDENTITY_LIB"; then
        echo "[INFO] Shared identity library 已是相同版本，不需更新。"
    else
        if run_sudo test -e "$VHDX_IDENTITY_LIB"; then
            backup="${VHDX_IDENTITY_LIB}.bak.${stamp}"
            echo "[BACKUP] $VHDX_IDENTITY_LIB -> $backup"
            run_sudo cp -a -- "$VHDX_IDENTITY_LIB" "$backup" || return 1
        fi
        run_sudo install -D -m 0644 -- "$src_library" "$VHDX_IDENTITY_LIB" || return 1
    fi

    if run_sudo test -e "$VHDX_MOUNT_HELPER" && run_sudo cmp -s -- "$src_helper" "$VHDX_MOUNT_HELPER"; then
        echo "[INFO] Boot mount helper 已是相同版本，不需更新。"
    else
        if run_sudo test -e "$VHDX_MOUNT_HELPER"; then
            backup="${VHDX_MOUNT_HELPER}.bak.${stamp}"
            echo "[BACKUP] $VHDX_MOUNT_HELPER -> $backup"
            run_sudo cp -a -- "$VHDX_MOUNT_HELPER" "$backup" || return 1
        fi
        run_sudo install -D -m 0755 -- "$src_helper" "$VHDX_MOUNT_HELPER" || return 1
    fi
    run_sudo test -x "$VHDX_MOUNT_HELPER" && run_sudo test -r "$VHDX_IDENTITY_LIB" || return 1
    for _b in "${VHDX_IDENTITY_LIB}".bak.* "${VHDX_MOUNT_HELPER}".bak.*; do [[ -e "$_b" ]] && finalize_or_keep_backup "$_b" "${_b%%.bak.*}" 0; done
    echo "[PASS] Boot helper 與 shared identity library 已安裝。"
}

section() {
    echo
    echo "=================================================="
    echo "$*"
    echo "=================================================="
}

register_vhdx_boot_mount() {
    (( $# >= 1 )) || { echo "ERROR: 至少需要一個 VHDX 路徑" >&2; return 1; }
    local -a target_vhdxs=("$@")
    if ! run_sudo python3 - "$WSL_CONF_PATH" "$VHDX_MOUNT_LIST" "${target_vhdxs[@]}" "$VHDX_MOUNT_HELPER" <<'PY'
import os, re, shutil, stat, sys, tempfile
from datetime import datetime
from pathlib import Path

conf = Path(sys.argv[1])
mount_list = Path(sys.argv[2])
new_vhdxs = sys.argv[3:-1]
helper = sys.argv[-1]
if not new_vhdxs:
    raise SystemExit('[ERROR] No VHDX paths supplied.')

section_re = re.compile(r'^\s*\[\s*([^\]]+?)\s*\]\s*(?:[;#].*)?$')
command_re = re.compile(r'^(\s*command\s*=\s*)(.*)$', re.I)
path_re = re.compile(r'--vhd\s+["\']?([A-Za-z]:[/\\][^\s"\']+?\.vhdx)', re.I)

def norm(s):
    s = s.strip().replace('\\', '/').rstrip('/')
    while s.startswith('//?/'):
        s = s[4:]
    return s.casefold()

def read_file(path, default=''):
    if not path.exists():
        return default, None
    st = path.stat()
    with path.open('r', encoding='utf-8', newline='') as f:
        return f.read(), st

def atomic_write(path, content, old_stat=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix='.' + path.name + '.', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8', newline='') as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
            os.fchmod(f.fileno(), stat.S_IMODE(old_stat.st_mode) if old_stat else 0o644)
            if old_stat is not None and os.geteuid() == 0:
                os.fchown(f.fileno(), old_stat.st_uid, old_stat.st_gid)
        os.replace(tmp, path)
    except Exception:
        try: os.unlink(tmp)
        except OSError: pass
        raise

def backup(path):
    if path.exists():
        stamp = datetime.now().strftime('%Y%m%d-%H%M%S')
        dst = path.with_name(f'{path.name}.bak.{stamp}.{os.getpid()}')
        shutil.copy2(path, dst)
        print(f'[INFO] Backup: {dst}')

# ----- Parse and safely rebuild [boot] command -----
conf_text, conf_stat = read_file(conf)
newline = '\r\n' if '\r\n' in conf_text else '\n'
lines = conf_text.splitlines()
headers = [(i, m.group(1).strip().lower()) for i, line in enumerate(lines) if (m := section_re.match(line))]
boots = [i for i, name in headers if name == 'boot']
if len(boots) > 1:
    raise SystemExit('[PARTIAL] Multiple [boot] sections; mount list was not changed and config was not rewritten.')

legacy_paths = []
if boots:
    bs = boots[0]
    be = next((i for i, _ in headers if i > bs), len(lines))
    cmd_matches = [(i, command_re.match(lines[i])) for i in range(bs + 1, be) if command_re.match(lines[i])]
    if len(cmd_matches) > 1:
        raise SystemExit('[PARTIAL] Multiple boot command keys; refusing ambiguous edit.')
    if cmd_matches:
        ci, cm = cmd_matches[0]
        collected = [lines[ci]]
        last = ci
        while collected[-1].rstrip().endswith('\\'):
            if last + 1 >= be:
                raise SystemExit('[PARTIAL] Unterminated boot command continuation; refusing edit.')
            last += 1
            collected.append(lines[last])
        raw = ' '.join(x.rstrip().removesuffix('\\').strip() for x in collected)
        value = command_re.match(raw).group(2).strip()
        if len(value) >= 2 and value[0] == value[-1] == '"':
            value = value[1:-1]
        # Only rewrite a plain && chain. Do not reinterpret compound shell syntax.
        if ';' in value or '||' in value:
            if '--mount' in value and '--vhd' in value:
                raise SystemExit('[PARTIAL] Existing boot command uses ; or || with a VHD mount; refusing ambiguous rewrite.')
        segments = [x.strip() for x in value.split('&&')]
        keep = []
        for segment in segments:
            if '--mount' in segment and '--vhd' in segment and 'wsl' in segment.lower():
                legacy_paths.extend(m.group(1) for m in path_re.finditer(segment))
                continue
            if segment:
                keep.append(segment)
        if helper not in value:
            keep.append(helper)
        rebuilt = ' && '.join(keep)
        lines[ci:last + 1] = [f'{cm.group(1)}"{rebuilt}"']
    else:
        lines.insert(bs + 1, f'command = "{helper}"')
else:
    if lines and lines[-1].strip(): lines.append('')
    lines.extend(['[boot]', f'command = "{helper}"'])

updated_conf = newline.join(lines) + (newline if conf_text.endswith(('\n', '\r')) or not conf_text else '')

# ----- Merge old per-VHDX entries and the newly created VHDX into list -----
def canonical_path(s):
    s = s.strip().replace('\\', '/')
    while s.startswith('//?/'):
        s = s[4:]
    return s

list_text, list_stat = read_file(mount_list)
list_newline = '\r\n' if '\r\n' in list_text else '\n'
list_lines = list_text.splitlines(keepends=True)

# Normalize existing path entries while preserving comments, blank lines,
# line endings, and the original entry order.
normalized_lines = []
for line in list_lines:
    body = line.rstrip('\r\n')
    ending = line[len(body):]
    if body.strip() and not body.lstrip().startswith('#'):
        body = canonical_path(body)
    normalized_lines.append(body + ending)

list_text = ''.join(normalized_lines)
list_lines = list_text.splitlines(keepends=True)
known = {
    norm(x.rstrip('\r\n').strip())
    for x in list_lines
    if x.strip() and not x.lstrip().startswith('#')
}

additions = []
for item in legacy_paths + new_vhdxs:
    item = canonical_path(item)
    if norm(item) not in known:
        additions.append(item)
        known.add(norm(item))

if not mount_list.exists() and not list_text:
    list_text = '# Windows VHDX paths; one absolute Windows path per line' + list_newline
if additions:
    if list_text and not list_text.endswith(('\n', '\r')):
        list_text += list_newline
    list_text += ''.join(x + list_newline for x in additions)
updated_list = list_text

print('===== /etc/wsl.conf [boot] preview =====')
print(updated_conf, end='')
print('===== /etc/wsl-vhd-mounts.list preview =====')
print(updated_list, end='')
print('[INFO] Legacy VHDX paths migrated from the previous boot command:', len(legacy_paths))
for index, item in enumerate(new_vhdxs, 1):
    print(f'[INFO] New VHDX path {index}:', item)

# Back up both files before the first write. If the second write fails,
# restore the first one from its backup so the pair does not diverge silently.
backup(conf)
backup(mount_list)
old_conf = conf_text if conf.exists() else None
old_list = list_text if mount_list.exists() else None
conf_changed = updated_conf != conf_text
list_changed = updated_list != (read_file(mount_list)[0] if mount_list.exists() else '')
try:
    if conf_changed:
        atomic_write(conf, updated_conf, conf_stat)
    if list_changed:
        atomic_write(mount_list, updated_list, list_stat)
except Exception as exc:
    if conf_changed:
        if old_conf is None:
            try: conf.unlink()
            except OSError: pass
        else:
            atomic_write(conf, old_conf, conf_stat)
    raise SystemExit(f'[PARTIAL] Registration/config update failed and rollback was attempted: {exc}')

if read_file(conf)[0] != updated_conf or read_file(mount_list)[0] != updated_list:
    raise SystemExit('[PARTIAL] Post-write verification failed; inspect backups and both files before retrying.')
print('[PASS] /etc/wsl.conf now invokes the shared VHDX mount helper.')
print('[PASS] VHDX mount list updated and verified.')
PY
    then
        echo >&2
        echo "[PARTIAL] VHDX 已建立或已指定，但 mount-list/boot 登錄未完成。" >&2
        printf '          %s\n' "${target_vhdxs[@]}" >&2
        echo "[PARTIAL] 請檢查 ${VHDX_MOUNT_LIST} 與 ${WSL_CONF_PATH}；不要重複建立 pool。" >&2
        return 2
    fi
}


if [[ "${1-}" == "--register-existing" ]]; then
    ensure_sudo || die "無法取得 sudo 權限"
    install_boot_helper || die "無法安裝共用 boot helper。"
    [[ -x "$VHDX_MOUNT_HELPER" ]] || die "找不到共用掛載 helper 或不可執行：$VHDX_MOUNT_HELPER"
    register_vhdx_boot_mount "$2"
    exit "$?"
fi

ensure_sudo || die "無法取得 sudo 權限"
install_boot_helper || die "無法安裝共用 boot helper。"
