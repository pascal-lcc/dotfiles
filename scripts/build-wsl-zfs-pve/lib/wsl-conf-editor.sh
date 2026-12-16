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
# /etc/wsl.conf [boot] mount command preview and safe editor.

if [[ -n "${_LIB_WSL_CONF_EDITOR_LOADED-}" ]]; then
    return 0
fi
_LIB_WSL_CONF_EDITOR_LOADED=1

show_wsl_conf_preview() {
    local selected_vhdx="${1-}"
    local mode="${2-}"
    local conf="${WSL_CONF_TEST_FILE:-/etc/wsl.conf}"

    section "/etc/wsl.conf: strict mount-argument and shell-chain safety"
    info "/etc/wsl.conf is supplemental metadata only; it is not the VHDX inventory or mapping source."
    if [[ "$mode" == "--apply" ]]; then
        info "將只移除安全解析確認的目標 --vhd 命令；其他設定保持不變。"
    else
        info "目前為唯讀預覽；不會修改設定檔。"
    fi

    if [[ -z "$selected_vhdx" ]]; then
        warn "沒有唯一的目標 VHDX，無法安全比對 boot command。"
        return 0
    fi

    if [[ ! -f "$conf" ]]; then
        warn "$conf 不存在；沒有可預覽的 boot command。"
        return 0
    fi

    local perl_program
    perl_program=$(cat <<'PERL'
use strict;
use warnings;

my ($file, $target_vhdx) = @ARGV;

open my $fh, '<', $file or die "Cannot open $file: $!";
local $/;
my $content = <$fh>;
close $fh;

# Extract only the [boot] section. Other sections remain out of scope.
my $boot = '';
my $boot_start = -1;
if ($content =~ /^\[boot\][ \t]*\r?\n(.*?)(?=^\[|\z)/ms) {
    $boot = $1;
    $boot_start = $-[1];
} else {
    print "[INFO] [boot] section not found; no boot command to remove.\n";
    exit 0;
}

# Read the boot command value and remove shell line continuations.
if ($boot !~ /^\s*command\s*=\s*(["\x27]?)(.*?)\1\s*$/sm) {
    print "[INFO] [boot] command not found; no boot command to remove.\n";
    exit 0;
}

my $raw_command = $2;
my $command_start = $-[2];
my $command_end = $+[2];
my $command = $raw_command;
$command =~ s/\\\r?\n/ /g;

print "=== Original command content ===\n$command\n";

# Split shell command chains only outside quotes. Keep the original operator
# so the preview does not silently turn '&&' into another shell operation.
my (@commands, @operators);
my ($current, $quote) = ('', '');
my $parse_safe = 1;
my @parse_reasons;
for (my $i = 0; $i < length($command); ) {
    my $ch = substr($command, $i, 1);

    if ($ch eq '\\' && $quote ne "'") {
        if ($i + 1 >= length($command)) {
            $parse_safe = 0;
            push @parse_reasons, 'Trailing escape character';
            $current .= $ch;
            $i++;
            next;
        }
        my $next = substr($command, $i + 1, 1);
        $current .= $ch . $next;
        $i += 2;
        next;
    }

    if ($ch eq '"' || $ch eq "'") {
        if ($quote eq '') {
            $quote = $ch;
        } elsif ($quote eq $ch) {
            $quote = '';
        }
        $current .= $ch;
        $i++;
        next;
    }

    if ($quote eq '') {
        my $two = substr($command, $i, 2);
        if ($two eq '&&' || $two eq '||') {
            $current =~ s/^\s+|\s+$//g;
            if (!length $current) {
                $parse_safe = 0;
                push @parse_reasons, 'Empty command before chain operator';
            }
            push @commands, $current;
            push @operators, $two;
            $current = '';
            $i += 2;
            next;
        }
        if ($ch eq ';') {
            $current =~ s/^\s+|\s+$//g;
            if (!length $current) {
                $parse_safe = 0;
                push @parse_reasons, 'Empty command before semicolon';
            }
            push @commands, $current;
            push @operators, ';';
            $current = '';
            $i++;
            next;
        }
        # These shell constructs are outside the deliberately small grammar
        # supported by this preview parser. Detect, then refuse reconstruction.
        if ($ch eq '|' || $ch eq '(' || $ch eq ')' || $ch eq '<' || $ch eq '>' || $ch eq '&') {
            $parse_safe = 0;
            push @parse_reasons, "Unsupported shell syntax: $ch";
        }
    }

    $current .= $ch;
    $i++;
}
if ($quote ne '') {
    $parse_safe = 0;
    push @parse_reasons, 'Unclosed quote';
}
# Command substitution remains active inside double quotes in POSIX shells;
# do not claim that a simple quote-aware split can safely preserve it.
if ($command =~ /`|\$\(/) {
    $parse_safe = 0;
    push @parse_reasons, 'Command substitution detected';
}
$current =~ s/^\s+|\s+$//g;
if (length $current) {
    push @commands, $current;
} elsif (@operators) {
    $parse_safe = 0;
    push @parse_reasons, 'Trailing shell chain operator';
}

print "\n=== Parsed commands ===\n";
for my $i (0 .. $#commands) {
    print "\nCommand " . ($i + 1) . ":\n$commands[$i]\n";
}

# Normalize Windows paths for case-insensitive exact-path comparison.
sub normalize_path {
    my ($value) = @_;
    $value = lc($value // '');
    $value =~ s/^\\\\\?\\//;
    $value =~ tr{\\}{/};
    $value =~ s{/+}{/}g;
    $value =~ s{/$}{} unless $value =~ m{^[a-z]:/$};
    return $value;
}

# Extract the argument immediately following --vhd. Do not match a path that
# merely appears elsewhere in the command. Quoted and unquoted arguments are
# supported; --vhd=PATH is intentionally not accepted by this conservative parser.
sub vhd_argument {
    my ($cmd) = @_;
    if ($cmd =~ /(?:^|\s)--vhd\s+(?:"([^"]+)"|'([^']+)'|([^\s;&|]+))/i) {
        return defined $1 ? $1 : defined $2 ? $2 : $3;
    }
    return undef;
}

my $target_norm = normalize_path($target_vhdx);
my (@remove, @keep, @remove_indices);
my $match_count = 0;

for my $idx (0 .. $#commands) {
    my $cmd = $commands[$idx];
    my $candidate = $cmd;

    # Accept either a direct WSL invocation, or the known PowerShell wrapper
    # form where -Command contains exactly one WSL invocation. A compound
    # PowerShell script must never be removed as though it were only a mount.
    if ($cmd =~ /^\s*[^\s]*powershell(?:\.exe)?\s+.*?\-Command\s+"(wsl(?:\.exe)?\s+[^"`]*)"\s*$/i) {
        $candidate = $1;
    } elsif ($cmd =~ /powershell(?:\.exe)?/i) {
        $candidate = '';
    }

    my $has_wsl = ($candidate =~ /^\s*wsl(?:\.exe)?(?=$|\s)/i) ? 1 : 0;
    my $has_mount = ($candidate =~ /(?:^|\s)--mount(?:\s|$)/i) ? 1 : 0;
    my $arg = vhd_argument($candidate);
    my $arg_norm = defined $arg ? normalize_path($arg) : '';

    if ($has_wsl && $has_mount && length($target_norm) &&
        length($arg_norm) && $arg_norm eq $target_norm) {
        push @remove, $cmd;
        push @remove_indices, $idx;
        $match_count++;
    } else {
        push @keep, $cmd;
    }
}

print "\n=== Planned removal (preview only) ===\n";
if (@remove) {
    for my $i (0 .. $#remove) {
        print "Remove command " . ($i + 1) . ":\n$remove[$i]\n";
    }
} else {
    print "[NONE] No exact '--vhd <target-path>' mount command matched the selected VHDX.\n";
}

print "\n=== Commands to preserve ===\n";
if (@keep) {
    my %removed_index = map { $_ => 1 } @remove_indices;
    my $n = 0;
    for my $idx (0 .. $#commands) {
        next if $removed_index{$idx};
        print "Keep command " . (++$n) . ":\n$commands[$idx]\n";
    }
} else {
    print "[EMPTY] No other boot commands remain.\n";
}

print "\n=== Rebuilt command preview ===\n";
my $rebuild_safe = $parse_safe ? 1 : 0;
if (@remove && $rebuild_safe) {
    # Removing only a trailing suffix leaves the surviving command chain and
    # its original operators unchanged. Removing a leading/middle command can
    # alter && / || control flow, so refuse to synthesize a replacement.
    my $first_removed = $remove_indices[0];
    for my $idx ($first_removed .. $#commands) {
        my $is_removed = 0;
        for my $removed_idx (@remove_indices) {
            if ($idx == $removed_idx) { $is_removed = 1; last; }
        }
        if (!$is_removed) { $rebuild_safe = 0; last; }
    }
}

if (!@remove) {
    print "[UNCHANGED] No matching command; original command remains unchanged.\n";
} elsif (!$rebuild_safe) {
    if (!$parse_safe) {
        print "[BLOCKED] Command syntax is outside the supported conservative parser grammar.\n";
        for my $reason (@parse_reasons) {
            print "[BLOCKED] $reason\n";
        }
    } else {
        print "[BLOCKED] Matching command is not a trailing command-chain suffix.\n";
        print "[BLOCKED] Automatic rebuild refused to avoid changing shell operator semantics.\n";
    }
    print "[BLOCKED] Manual review is required before any future configuration edit.\n";
} elsif (@keep) {
    # Since only a trailing suffix is removed, all retained operators are the
    # original operators between the retained adjacent commands.
    for my $i (0 .. $#keep) {
        print $keep[$i];
        print " " . $operators[$i] . " \\
    " if $i < $#keep;
    }
    print "\n";
} else {
    print "[EMPTY] All boot commands matched the selected VHDX; command value would be removed.\n";
}

print "\n=== Summary ===\n";
print "Matched mount commands : $match_count\n";
print "Commands preserved     : " . scalar(@keep) . "\n";
print "Commands removed       : " . scalar(@remove) . "\n";
print "Parser safety          : " . ($parse_safe ? 'SUPPORTED' : 'BLOCKED') . "\n";

if ($match_count > 0) {
    require POSIX;
    my $stamp = POSIX::strftime("%Y%m%d-%H%M%S", localtime);
    my $backup = "$file.bak.$stamp";
    print "\n=== Backup / recovery plan (not executed) ===\n";
    print "Planned backup path : $backup\n";
    print "Planned restore     : sudo cp -a '$backup' '$file'\n";
    print "Write strategy      : create temporary file, validate, then atomic replace\n";
} else {
    print "\n=== Backup / recovery plan ===\n";
    print "[NONE] No matching command; no configuration edit or backup is planned.\n";
}

if (($ENV{WSL_CONF_APPLY} // '0') eq '1') {
    if (!@remove) {
        print "[UNCHANGED] No exact target mount command; /etc/wsl.conf was not modified.\n";
        exit 0;
    }
    if (!$rebuild_safe) {
        print "[BLOCKED] Unsafe command structure; /etc/wsl.conf was not modified.\n";
        exit 3;
    }

    my $rebuilt = '';
    for my $i (0 .. $#keep) {
        $rebuilt .= $keep[$i];
        $rebuilt .= " " . $operators[$i] . " \\
    " if $i < $#keep;
    }

    my $new_content = $content;
    substr($new_content, $boot_start + $command_start,
           $command_end - $command_start) = $rebuilt;

    require File::Basename;
    require File::Copy;
    require File::Temp;
    require POSIX;
    my @st = stat($file);
    die "Cannot stat $file: $!" unless @st;
    my $stamp = POSIX::strftime("%Y%m%d-%H%M%S", localtime);
    my $backup = "$file.bak.$stamp.$$";
    File::Copy::copy($file, $backup) or die "Backup failed ($backup): $!";
    chmod($st[2] & 07777, $backup) or die "Cannot preserve backup mode: $!";
    chown($st[4], $st[5], $backup) or die "Cannot preserve backup owner: $!";

    my $dir = File::Basename::dirname($file);
    my ($tmpfh, $tmpfile) = File::Temp::tempfile('.wsl.conf.tmp.XXXXXX', DIR => $dir, UNLINK => 0);
    binmode($tmpfh);
    print {$tmpfh} $new_content or die "Cannot write temporary config: $!";
    close($tmpfh) or die "Cannot close temporary config: $!";
    chmod($st[2] & 07777, $tmpfile) or die "Cannot preserve temp mode: $!";
    chown($st[4], $st[5], $tmpfile) or die "Cannot preserve temp owner: $!";
    rename($tmpfile, $file) or do { unlink($tmpfile); die "Atomic replace failed: $!"; };

    print "[PASS] /etc/wsl.conf updated atomically.\n";
    print "[INFO] Backup: $backup\n";
    print "[INFO] Removed exact target --vhd command(s): $match_count\n";
    print "[INFO] Preserved other boot command(s): " . scalar(@keep) . "\n";
} else {
    print "[INFO] This is a read-only preview; /etc/wsl.conf was not changed.\n";
}
PERL
)
    local apply_env=0
    [[ "$mode" == "--apply" ]] && apply_env=1
    if ((apply_env)) && [[ "$conf" == "/etc/wsl.conf" ]]; then
        printf '%s\n' "$perl_program" | sudo env WSL_CONF_APPLY=1 perl -0777 - "$conf" "$selected_vhdx"
    else
        printf '%s\n' "$perl_program" | env WSL_CONF_APPLY="$apply_env" perl -0777 - "$conf" "$selected_vhdx"
    fi
}
