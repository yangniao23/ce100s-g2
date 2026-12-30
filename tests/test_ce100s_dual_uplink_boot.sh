#!/bin/sh

set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/ce100s-dual-boot-test.XXXXXX")
trap 'rm -rf -- "$test_dir"' EXIT HUP INT TERM

export FAKE_DUAL_UPLINK_LOG="$test_dir/log"
export CE100S_SWITCH_COMMAND="$script_dir/tests/fake-dual-uplink/switch"
export CE100S_NM_COMMAND="$script_dir/tests/fake-dual-uplink/nm"

expect_log()
{
    expected=$1
    actual=$(sed -n '1,$p' "$FAKE_DUAL_UPLINK_LOG")
    if [ "$actual" != "$expected" ]; then
        printf 'unexpected command log:\n%s\n' "$actual" >&2
        return 1
    fi
}

: >"$FAKE_DUAL_UPLINK_LOG"
"$script_dir/ce100s_dual_uplink_boot.sh" start >"$test_dir/start.out"
expect_log 'switch:port10-shared-bootstrap
nm:check
switch:port10-shared-check'

: >"$FAKE_DUAL_UPLINK_LOG"
if FAKE_BOOTSTRAP_RC=1 "$script_dir/ce100s_dual_uplink_boot.sh" start \
     >"$test_dir/bootstrap-fail.out" 2>"$test_dir/bootstrap-fail.err"; then
    printf 'bootstrap failure unexpectedly succeeded\n' >&2
    exit 1
fi
expect_log 'switch:port10-shared-bootstrap'

: >"$FAKE_DUAL_UPLINK_LOG"
if FAKE_NM_CHECK_RC=1 "$script_dir/ce100s_dual_uplink_boot.sh" start \
     >"$test_dir/nm-fail.out" 2>"$test_dir/nm-fail.err"; then
    printf 'NM check failure unexpectedly succeeded\n' >&2
    exit 1
fi
expect_log 'switch:port10-shared-bootstrap
nm:check
switch:port10-shared-deactivate'
grep -q 'safe state verified' "$test_dir/nm-fail.err"

: >"$FAKE_DUAL_UPLINK_LOG"
if FAKE_SWITCH_CHECK_RC=1 "$script_dir/ce100s_dual_uplink_boot.sh" start \
     >"$test_dir/switch-fail.out" 2>"$test_dir/switch-fail.err"; then
    printf 'switch check failure unexpectedly succeeded\n' >&2
    exit 1
fi
expect_log 'switch:port10-shared-bootstrap
nm:check
switch:port10-shared-check
switch:port10-shared-deactivate'

: >"$FAKE_DUAL_UPLINK_LOG"
"$script_dir/ce100s_dual_uplink_boot.sh" check >"$test_dir/check.out"
expect_log 'nm:check
switch:port10-shared-check'

printf 'all ce100s_dual_uplink_boot tests passed\n'
