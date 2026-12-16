#!/usr/bin/env bash
# Self-tests for wsl.conf parser, pool detail, destroy workflow, and cleanup.

if [[ -n "${_LIB_SELFTEST_CONF_DESTROY_LOADED-}" ]]; then
    return 0
fi
_LIB_SELFTEST_CONF_DESTROY_LOADED=1

run_parser_self_tests() {
    local tmpdir target output failures=0 total=0
    target='D:/Wsl/disk/wsl-pve.vhdx'
    tmpdir="$(mktemp -d)" || {
        printf '[FAIL] Unable to create temporary test directory.\n' >&2
        return 1
    }
    trap 'rm -rf "$tmpdir"' RETURN

    run_case() {
        local name="$1" command="$2" expected="$3" detail="$4"
        local config="$tmpdir/case-$((total + 1)).conf"
        total=$((total + 1))
        printf '[boot]\ncommand = %s\n' "$command" > "$config"
        output="$(WSL_CONF_TEST_FILE="$config" show_wsl_conf_preview "$target" 2>&1)"
        if printf '%s\n' "$output" | grep -Fq -- "$expected" &&
           { [[ -z "$detail" ]] || printf '%s\n' "$output" | grep -Fq -- "$detail"; }; then
            printf '[PASS] %s\n' "$name"
        else
            printf '[FAIL] %s\n' "$name"
            printf '       Expected: %s\n' "$expected"
            [[ -z "$detail" ]] || printf '       Also expected: %s\n' "$detail"
            printf '%s\n' "$output" | sed 's/^/       /'
            failures=$((failures + 1))
        fi
    }

    section "V6 parser self-test (temporary files only)"
    info "Real /etc/wsl.conf will not be read or modified."
    info "Windows, SCSI and ZFS discovery are skipped."

    run_case \
        'A: target mount command in the middle must be BLOCKED' \
        '/usr/local/bin/fix-pve-hosts.sh && powershell.exe -Command "wsl -d pve --mount --vhd D:/Wsl/disk/wsl-pve.vhdx --bare" && /usr/local/bin/another-script.sh' \
        '[BLOCKED] Matching command is not a trailing command-chain suffix.' \
        'Parser safety          : SUPPORTED'

    run_case \
        'B: mixed &&, || and ; chain must be BLOCKED' \
        'command-A && powershell.exe -Command "wsl -d pve --mount --vhd D:/Wsl/disk/wsl-pve.vhdx --bare" || command-B; command-C' \
        '[BLOCKED] Matching command is not a trailing command-chain suffix.' \
        'Parser safety          : SUPPORTED'

    run_case \
        'C: compound PowerShell command must NOT be removed' \
        'powershell.exe -Command "Write-Output '\''before'\''; wsl -d pve --mount --vhd D:/Wsl/disk/wsl-pve.vhdx --bare"' \
        'Matched mount commands : 0' \
        '[NONE] No exact '\''--vhd <target-path>'\'' mount command matched'

    run_case \
        'D: target path outside the --vhd argument must NOT match' \
        'powershell.exe -Command "Write-Output D:/Wsl/disk/wsl-pve.vhdx; wsl -d pve --mount --vhd D:/Wsl/disk/other.vhdx --bare"' \
        'Matched mount commands : 0' \
        '[NONE] No exact '\''--vhd <target-path>'\'' mount command matched'

    # Apply-mode tests use temporary files only.
    local apply_conf apply_before apply_output apply_rc
    apply_conf="$tmpdir/apply-safe.conf"
    cat > "$apply_conf" <<'CONF'
[boot]
command = /usr/local/bin/fix-pve-hosts.sh && powershell.exe -Command "wsl -d pve --mount --vhd D:/Wsl/disk/wsl-pve.vhdx --bare"

[network]
hostAddressLoopback = true
CONF
    total=$((total + 1))
    apply_rc=0
    apply_output="$(WSL_CONF_TEST_FILE="$apply_conf" show_wsl_conf_preview "$target" --apply 2>&1)" || apply_rc=$?
    if [[ "$apply_rc" -eq 0 ]] &&
       grep -Fq '/usr/local/bin/fix-pve-hosts.sh' "$apply_conf" &&
       ! grep -Fqi -- '--vhd D:/Wsl/disk/wsl-pve.vhdx' "$apply_conf" &&
       grep -Fq 'hostAddressLoopback = true' "$apply_conf" &&
       printf '%s\n' "$apply_output" | grep -Fq '[PASS] /etc/wsl.conf updated atomically.' &&
       compgen -G "$apply_conf.bak.*" >/dev/null; then
        printf '[PASS] E: apply removes only the exact trailing target command and preserves other settings\n'
    else
        printf '[FAIL] E: safe apply/preserve test (rc=%s)\n' "$apply_rc"
        printf '%s\n' "$apply_output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    apply_conf="$tmpdir/apply-blocked.conf"
    cat > "$apply_conf" <<'CONF'
[boot]
command = /usr/local/bin/fix-pve-hosts.sh && powershell.exe -Command "wsl -d pve --mount --vhd D:/Wsl/disk/wsl-pve.vhdx --bare" && /usr/local/bin/after.sh
CONF
    apply_before="$(cat "$apply_conf")"
    total=$((total + 1))
    apply_rc=0
    apply_output="$(WSL_CONF_TEST_FILE="$apply_conf" show_wsl_conf_preview "$target" --apply 2>&1)" || apply_rc=$?
    if [[ "$apply_rc" -eq 3 && "$(cat "$apply_conf")" == "$apply_before" ]]; then
        printf '[PASS] F: unsafe middle command is blocked and config remains unchanged\n'
    else
        printf '[FAIL] F: blocked apply did not preserve config (rc=%s)\n' "$apply_rc"
        printf '%s\n' "$apply_output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    printf '\nSelf-test summary: %d total, %d failed\n' "$total" "$failures"
    if ((failures == 0)); then
        printf '[PASS] All parser self-tests passed.\n'
        return 0
    fi
    printf '[FAIL] Parser self-tests need attention.\n'
    return 1
}

run_pool_detail_mock_tests() {
    local output rc
    local calls=0 zdb_called=0
    local total=0 failures=0

    section "Pool detail stale-state mock tests (no real ZFS operations)"

    # Case 1: pool is already absent when the detail action starts.
    total=$((total + 1))
    rc=0
    output="$(
        {
        zpool() {
            if [[ "$*" == "list -H -o name" ]]; then return 0; fi
            printf 'UNEXPECTED_ZPOOL_CALL=%s\n' "$*"
            return 1
        }
        sudo() { printf 'UNEXPECTED_ZDB_CALL\n'; return 1; }
        show_pool_storage_snapshot mockpool
        } 2>&1
    )" || rc=$?
    rc=${rc:-0}
    if [[ "$rc" -ne 0 ]] &&
       printf '%s\n' "$output" | grep -Fq "Pool 'mockpool' 已不存在" &&
       ! printf '%s\n' "$output" | grep -Fq 'ZFS status -P:' &&
       ! printf '%s\n' "$output" | grep -Fq 'UNEXPECTED_ZDB_CALL'; then
        printf '[PASS] A: already-destroyed pool is rejected before status/zdb queries\n'
    else
        printf '[FAIL] A: stale pool was not safely rejected (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    # Case 2: pool is listed but status fails; never fall through to zdb.
    total=$((total + 1))
    rc=0
    output="$(
        {
        zpool() {
            case "$*" in
                'list -H -o name') printf 'mockpool\n'; return 0 ;;
                'status -P mockpool') return 1 ;;
                *) return 1 ;;
            esac
        }
        sudo() { printf 'UNEXPECTED_ZDB_CALL\n'; return 1; }
        show_pool_storage_snapshot mockpool
        } 2>&1
    )" || rc=$?
    if [[ "$rc" -ne 0 ]] &&
       printf '%s\n' "$output" | grep -Fq "Pool 'mockpool' 仍列於 zpool list" &&
       ! printf '%s\n' "$output" | grep -Fq 'UNEXPECTED_ZDB_CALL'; then
        printf '[PASS] B: zpool status failure prevents zdb invocation\n'
    else
        printf '[FAIL] B: status failure incorrectly continued or was misclassified (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    printf '\nPool detail mock summary: %d total, %d failed\n' "$total" "$failures"
    ((failures == 0))
}

run_destroy_mock_tests() {
    local tmpdir failures=0 total=0
    tmpdir="$(mktemp -d)" || return 1

    run_destroy_case() {
        local name="$1" safety_rc="$2" confirmation="$3"
        local destroy_rc="$4" list_mode="$5" expected_rc="$6" expect_destroy="$7"
        local marker="$tmpdir/destroy-called-$((total + 1))"
        local output actual_rc=0
        total=$((total + 1))
        output="$(
            declare -A POOL_STATUS=() POOL_VHDX_PATH=() POOL_GUID=()
            declare -A POOL_VDEV_COUNT=() POOL_VERIFIED_COUNT=() VHDX_PAGE83=()
            POOL_STATUS[mockpool]=VERIFIED
            POOL_VHDX_PATH[mockpool]="/mock/mock.vhdx"
            POOL_GUID[mockpool]="12345"
            POOL_VDEV_COUNT[mockpool]=1
            POOL_VERIFIED_COUNT[mockpool]=1
            VHDX_PAGE83["/mock/mock.vhdx"]="0123456789abcdef0123456789abcdef"
            MOCK_SAFETY_RC="$safety_rc"
            MOCK_CONFIRM="$confirmation"
            MOCK_DESTROY_RC="$destroy_rc"
            MOCK_LIST_MODE="$list_mode"
            MOCK_DESTROY_MARKER="$marker"

            pre_destroy_safety_check() { return "$MOCK_SAFETY_RC"; }
            post_destroy_cleanup() { printf '[MOCK] post-destroy cleanup\n'; return 2; }
            read() { confirmation="$MOCK_CONFIRM"; return 0; }
            sudo() { : > "$MOCK_DESTROY_MARKER"; return "$MOCK_DESTROY_RC"; }
            zpool() {
                if [[ "$MOCK_LIST_MODE" == "error" ]]; then
                    printf 'mock zpool list error\n' >&2
                    return 1
                fi
                if [[ "$MOCK_LIST_MODE" == "present" ]]; then
                    printf 'mockpool\n'
                fi
                return 0
            }
            execute_pool_destroy mockpool
        )" || actual_rc=$?

        if [[ "$actual_rc" -ne "$expected_rc" ]]; then
            printf '[FAIL] %s (expected rc=%s, got rc=%s)\n' "$name" "$expected_rc" "$actual_rc"
            printf '%s\n' "$output" | sed 's/^/       /'
            failures=$((failures + 1))
        elif [[ "$expect_destroy" == "yes" && ! -f "$marker" ]]; then
            printf '[FAIL] %s (expected mock destroy call, but none occurred)\n' "$name"
            failures=$((failures + 1))
        elif [[ "$expect_destroy" == "no" && -f "$marker" ]]; then
            printf '[FAIL] %s (mock destroy was unexpectedly called)\n' "$name"
            failures=$((failures + 1))
        else
            printf '[PASS] %s\n' "$name"
        fi
    }

    section "Destroy workflow mock self-test (no real ZFS operations)"
    run_destroy_case 'E: safety check failure blocks destroy' 1 'y' 0 absent 1 no
    run_destroy_case 'F: user declines yes/no confirmation' 0 'n' 0 absent 1 no
    run_destroy_case 'G: destroy success + pool absent enters post-destroy cleanup'  0 'y' 0 absent 2 yes
    run_destroy_case 'H: destroy failure + pool still present reports failure' 0 'y' 1 present 1 yes
    run_destroy_case 'I: nonzero destroy + pool absent reports partial' 0 'y' 1 absent 2 yes
    run_destroy_case 'J: post-destroy list failure reports partial' 0 'y' 0 error 2 yes

    # Empty/unresolved VHDX mapping must fail closed without indexing an
    # associative array with an empty key (Bash: "bad array subscript").
    local empty_path_output empty_path_rc=0 empty_path_marker="$tmpdir/destroy-called-empty-path"
    total=$((total + 1))
    empty_path_output="$(
        declare -A POOL_STATUS=() POOL_VHDX_PATH=() POOL_GUID=()
        declare -A POOL_VDEV_COUNT=() POOL_VERIFIED_COUNT=() VHDX_PAGE83=()
        POOL_STATUS[mockpool]=VERIFIED
        POOL_VHDX_PATH[mockpool]=""
        POOL_GUID[mockpool]="12345"
        POOL_VDEV_COUNT[mockpool]=1
        POOL_VERIFIED_COUNT[mockpool]=1
        MOCK_DESTROY_MARKER="$empty_path_marker"
        pre_destroy_safety_check() { return 0; }
        sudo() { : > "$MOCK_DESTROY_MARKER"; return 0; }
        execute_pool_destroy mockpool 2>&1
    )" || empty_path_rc=$?
    if [[ "$empty_path_rc" -eq 1 && ! -f "$empty_path_marker" &&
          "$empty_path_output" != *"bad array subscript"* ]]; then
        printf '[PASS] P: missing VHDX mapping is rejected cleanly without an empty associative-array subscript\n'
    else
        printf '[FAIL] P: missing VHDX mapping did not fail closed cleanly (rc=%s)\n' "$empty_path_rc"
        printf '%s\n' "$empty_path_output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    # Explicitly prove that a successful first safety pass followed by a
    # failed second pass (after yes/no confirmation) never reaches sudo destroy.
    local second_marker="$tmpdir/destroy-called-second-check"
    local second_output second_rc=0
    total=$((total + 1))
    second_output="$(
        declare -A POOL_STATUS=() POOL_VHDX_PATH=() POOL_GUID=()
        declare -A POOL_VDEV_COUNT=() POOL_VERIFIED_COUNT=() VHDX_PAGE83=()
        POOL_STATUS[mockpool]=VERIFIED
        POOL_VHDX_PATH[mockpool]="/mock/mock.vhdx"
        POOL_GUID[mockpool]="12345"
        POOL_VDEV_COUNT[mockpool]=1
        POOL_VERIFIED_COUNT[mockpool]=1
        VHDX_PAGE83["/mock/mock.vhdx"]="0123456789abcdef0123456789abcdef"
        MOCK_SAFETY_CALLS=0
        MOCK_DESTROY_MARKER="$second_marker"
        pre_destroy_safety_check() {
            MOCK_SAFETY_CALLS=$((MOCK_SAFETY_CALLS + 1))
            [[ "$MOCK_SAFETY_CALLS" -eq 1 ]]
        }
        post_destroy_cleanup() { return 0; }
        read() { confirmation='y'; return 0; }
        sudo() { : > "$MOCK_DESTROY_MARKER"; return 0; }
        zpool() { printf 'mockpool\n'; return 0; }
        execute_pool_destroy mockpool
    )" || second_rc=$?
    if [[ "$second_rc" -eq 1 && ! -f "$second_marker" ]]; then
        printf '[PASS] O: first safety check passes but second fails; destroy is never called\n'
    else
        printf '[FAIL] O: second-check failure did not safely block destroy (rc=%s marker=%s)\n' \
            "$second_rc" "$( [[ -f "$second_marker" ]] && printf present || printf absent )"
        printf '%s\n' "$second_output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    section "Hyper-V event evidence policy tests"
    local hv_test_rc hv_match_key
    declare -A HV_ATTACHMENT_STATE HV_ATTACHMENT_PATH
    HV_ATTACHMENT_CONTROLLER=(); HV_ATTACHMENT_STATE=(); HV_ATTACHMENT_PATH=()
    total=$((total + 1))
    hv_test_rc=0
    classify_hv_attachment_evidence 'D:\Wsl\disk\wsl-pve.vhdx' 1 >/dev/null || hv_test_rc=$?
    if [[ "$hv_test_rc" -eq 2 ]]; then
        printf '[PASS] K: Hyper-V query failure is inconclusive, not a blocker\n'
    else
        printf '[FAIL] K: Hyper-V query failure classification (got %s)\n' "$hv_test_rc"
        failures=$((failures + 1))
    fi
    total=$((total + 1))
    HV_ATTACHMENT_STATE['0:9']='ADD'
    HV_ATTACHMENT_PATH['0:9']='\\?\D:\Wsl\disk\wsl-pve.vhdx'
    hv_test_rc=0
    hv_match_key="$(classify_hv_attachment_evidence 'D:\Wsl\disk\wsl-pve.vhdx' 0)" || hv_test_rc=$?
    if [[ "$hv_test_rc" -eq 0 && "$hv_match_key" == '0:9' ]]; then
        printf '[PASS] L: matching ADD on a new attachment key is accepted\n'
    else
        printf '[FAIL] L: new attachment key classification (rc=%s key=%s)\n' "$hv_test_rc" "$hv_match_key"
        failures=$((failures + 1))
    fi
    HV_ATTACHMENT_STATE=(); HV_ATTACHMENT_PATH=()
    total=$((total + 1))
    HV_ATTACHMENT_STATE['0:9']='REMOVE'
    HV_ATTACHMENT_PATH['0:9']='D:\Wsl\disk\wsl-pve.vhdx'
    hv_test_rc=0
    classify_hv_attachment_evidence 'D:\Wsl\disk\wsl-pve.vhdx' 0 >/dev/null || hv_test_rc=$?
    if [[ "$hv_test_rc" -eq 1 ]]; then
        printf '[PASS] M: explicit target REMOVE without ADD is blocked\n'
    else
        printf '[FAIL] M: explicit REMOVE classification (got %s)\n' "$hv_test_rc"
        failures=$((failures + 1))
    fi
    HV_ATTACHMENT_STATE=(); HV_ATTACHMENT_PATH=()
    total=$((total + 1))
    HV_ATTACHMENT_STATE['0:3']='ADD'
    HV_ATTACHMENT_PATH['0:3']='D:\Wsl\disk\another.vhdx'
    hv_test_rc=0
    classify_hv_attachment_evidence 'D:\Wsl\disk\wsl-pve.vhdx' 0 >/dev/null || hv_test_rc=$?
    if [[ "$hv_test_rc" -eq 2 ]]; then
        printf '[PASS] N: no matching event is inconclusive, not a blocker\n'
    else
        printf '[FAIL] N: missing target event classification (got %s)\n' "$hv_test_rc"
        failures=$((failures + 1))
    fi
    HV_ATTACHMENT_CONTROLLER=(); HV_ATTACHMENT_STATE=(); HV_ATTACHMENT_PATH=()

    rm -rf "$tmpdir"
    printf '\nDestroy mock summary: %d total, %d failed\n' "$total" "$failures"
    if ((failures == 0)); then
        printf '[PASS] All destroy workflow mock tests passed.\n'
        return 0
    fi
    printf '[FAIL] Destroy workflow mock tests need attention.\n'
    return 1
}

run_cleanup_mock_tests() {
    local tmpdir failures=0 total=0 fake_wsl call_log output rc
    tmpdir="$(mktemp -d)" || return 1
    fake_wsl="$tmpdir/wsl.exe"
    call_log="$tmpdir/wsl-call.log"
    cat > "$fake_wsl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$WSL_CALL_LOG"
exit "${MOCK_WSL_RC:-0}"
MOCK
    chmod +x "$fake_wsl"

    section "Post-destroy cleanup mock tests (temporary files only)"
    total=$((total + 1))
    rm -f "$call_log"
    rc=0
    output="$(WSL_EXE="$fake_wsl" WSL_CALL_LOG="$call_log" detach_vhdx_from_wsl 'D:\Wsl\disk\mock.vhdx' 2>&1)" || rc=$?
    if [[ "$rc" -eq 0 && -f "$call_log" ]] &&
       [[ "$(sed -n '1p' "$call_log")" == '--unmount' ]] &&
       [[ "$(sed -n '2p' "$call_log")" == 'D:\Wsl\disk\mock.vhdx' ]]; then
        printf '[PASS] G: detach passes only --unmount and exact target VHDX path\n'
    else
        printf '[FAIL] G: detach argument verification (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rm -f "$call_log"
    rc=0
    output="$(WSL_EXE="$fake_wsl" WSL_CALL_LOG="$call_log" detach_vhdx_from_wsl '/tmp/not-a-windows-path.vhdx' 2>&1)" || rc=$?
    if [[ "$rc" -ne 0 && ! -e "$call_log" ]]; then
        printf '[PASS] H: invalid target path is rejected before wsl.exe is called\n'
    else
        printf '[FAIL] H: invalid path was not rejected\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rm -f "$call_log"
    rc=0
    output="$(read() { return 1; }; WSL_EXE="$fake_wsl" WSL_CALL_LOG="$call_log" MOCK_WSL_RC=5 detach_vhdx_from_wsl 'D:\Wsl\disk\mock.vhdx' 2>&1)" || rc=$?
    if [[ "$rc" -ne 0 && -f "$call_log" ]]; then
        printf '[PASS] I: non-zero wsl.exe result is reported as detach failure\n'
    else
        printf '[FAIL] I: detach failure was not propagated\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    output="$(
        detach_vhdx_from_wsl() { printf 'MOCK_DETACH_FAIL\n'; return 1; }
        remove_vhdx_from_mount_list() { printf 'MOCK_LIST_ATTEMPTED\n'; return 0; }
        post_destroy_cleanup 'D:\Wsl\disk\mock.vhdx'
    )" || rc=$?
    if [[ "$rc" -eq 2 ]] &&
       printf '%s\n' "$output" | grep -Fq 'MOCK_DETACH_FAIL' &&
       printf '%s\n' "$output" | grep -Fq 'MOCK_LIST_ATTEMPTED' &&
       printf '%s\n' "$output" | grep -Fq '[PARTIAL]'; then
        printf '[PASS] J: mount-list cleanup is still attempted if detach fails; result is PARTIAL\n'
    else
        printf '[FAIL] J: detach failure sequencing (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    output="$(
        detach_vhdx_from_wsl() { printf 'MOCK_DETACH_OK\n'; return 0; }
        remove_vhdx_from_mount_list() { printf 'MOCK_LIST_OK\n'; return 0; }
        post_destroy_cleanup 'D:\Wsl\disk\mock.vhdx'
    )" || rc=$?
    if [[ "$rc" -eq 0 ]] &&
       printf '%s\n' "$output" | grep -Fq 'MOCK_DETACH_OK' &&
       printf '%s\n' "$output" | grep -Fq 'MOCK_LIST_OK' &&
       printf '%s\n' "$output" | grep -Fq '[PASS]'; then
        printf '[PASS] K: both cleanup stages succeeding reports full completion\n'
    else
        printf '[FAIL] K: full cleanup success result (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    output="$(
        detach_vhdx_from_wsl() { return 1; }
        remove_vhdx_from_mount_list() { return 0; }
        delete_vhdx_file() { printf 'MOCK_DELETE_SHOULD_NOT_RUN\n'; return 0; }
        post_destroy_cleanup 'D:\Wsl\disk\mock.vhdx' 1 '0123456789abcdef0123456789abcdef'
    )" || rc=$?
    if [[ "$rc" -eq 2 ]] && ! printf '%s\n' "$output" | grep -Fq 'MOCK_DELETE_SHOULD_NOT_RUN'; then
        printf '[PASS] M: requested VHDX deletion is blocked when detach fails\n'
    else
        printf '[FAIL] M: VHDX deletion was not safely gated (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    output="$(
        detach_vhdx_from_wsl() { return 0; }
        remove_vhdx_from_mount_list() { return 0; }
        delete_vhdx_file() {
            printf 'MOCK_DELETE path=%s page83=%s\n' "$1" "$2"
            return 0
        }
        post_destroy_cleanup 'D:\Wsl\disk\mock.vhdx' 1 '0123456789abcdef0123456789abcdef'
    )" || rc=$?
    if [[ "$rc" -eq 0 ]] &&
       printf '%s\n' "$output" | grep -Fq 'MOCK_DELETE path=D:\Wsl\disk\mock.vhdx page83=0123456789abcdef0123456789abcdef' &&
       printf '%s\n' "$output" | grep -Fq 'VHDX 刪除均完成'; then
        printf '[PASS] N: VHDX deletion runs only after both cleanup stages succeed\n'
    else
        printf '[FAIL] N: VHDX delete success path (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    output="$(
        detach_vhdx_from_wsl() { return 0; }
        remove_vhdx_from_mount_list() { return 0; }
        delete_vhdx_file() { return 1; }
        post_destroy_cleanup 'D:\Wsl\disk\mock.vhdx' 1 '0123456789abcdef0123456789abcdef'
    )" || rc=$?
    if [[ "$rc" -eq 2 ]] && printf '%s\n' "$output" | grep -Fq '[PARTIAL]'; then
        printf '[PASS] O: VHDX deletion failure is reported as PARTIAL\n'
    else
        printf '[FAIL] O: VHDX deletion failure classification (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    output="$(
        read() { local var="${@: -1}"; printf -v "$var" '%s' y; return 0; }
        run_wsl_unmount_elevated() { printf 'MOCK_ELEVATED_PATH=%s\n' "$1"; return 0; }
        WSL_EXE="$fake_wsl" WSL_CALL_LOG="$call_log" MOCK_WSL_RC=5 detach_vhdx_from_wsl 'D:\Wsl\disk\mock.vhdx'
    )" || rc=$?
    if [[ "$rc" -eq 0 ]] &&
       printf '%s\n' "$output" | grep -Fq 'MOCK_ELEVATED_PATH=D:\Wsl\disk\mock.vhdx'; then
        printf '[PASS] L: failed normal detach can retry through the UAC elevation path\n'
    else
        printf '[FAIL] L: UAC retry path (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    rm -rf "$tmpdir"
    printf '\nCleanup mock summary: %d total, %d failed\n' "$total" "$failures"
    ((failures == 0))
}
