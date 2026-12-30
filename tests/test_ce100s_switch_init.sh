#!/bin/sh

set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/ce100s-switch-test.XXXXXX")
trap 'rm -rf -- "$test_dir"' EXIT HUP INT TERM

fake_bin="$script_dir/tests/fake-mdio"
state_dir="$test_dir/state"
bus_path="$test_dir/mdio-bus"
modules_file="$test_dir/modules"
mkdir -p "$state_dir" "$bus_path"
printf 'mdio_netlink 1 0 - Live 0x0\n' >"$modules_file"

export PATH="$fake_bin:$PATH"
export FAKE_MDIO_STATE="$state_dir"
export CE100S_MDIO_BUS=test-mdio
export CE100S_MDIO_BUS_PATH="$bus_path"
export CE100S_MODULES_FILE="$modules_file"
export CE100S_BUS_WAIT_SECONDS=0
export CE100S_LINK_WAIT_SECONDS=0
export CE100S_TOPOLOGY_WAIT_SECONDS=0

fake_sys_net="$test_dir/sys-class-net"
fake_proc_bonding="$test_dir/proc-net-bonding"
mkdir -p "$fake_sys_net/enp7s0f1"
export CE100S_SYS_CLASS_NET="$fake_sys_net"
export CE100S_PROC_NET_BONDING="$fake_proc_bonding"

setup_shared_topology()
{
    rm -rf "$fake_sys_net" "$fake_proc_bonding"
    mkdir -p "$fake_sys_net/enp7s0f0" "$fake_sys_net/enp7s0f1" \
        "$fake_sys_net/bond0/bonding" "$fake_sys_net/br0" \
        "$fake_proc_bonding"
    ln -s ../bond0 "$fake_sys_net/enp7s0f0/master"
    ln -s ../bond0 "$fake_sys_net/enp7s0f1/master"
    ln -s ../br0 "$fake_sys_net/bond0/master"
    printf 'active-backup 1\n' >"$fake_sys_net/bond0/bonding/mode"
    printf '0\n' >"$fake_sys_net/bond0/bonding/all_slaves_active"
    printf '1\n' >"$fake_sys_net/enp7s0f0/carrier"
    printf '1\n' >"$fake_sys_net/enp7s0f1/carrier"
    printf 'Currently Active Slave: enp7s0f0\n' \
        >"$fake_proc_bonding/bond0"
}

set_value()
{
    printf '%s\n' "$3" >"$state_dir/p${1}r${2}"
}

get_value()
{
    sed -n '1p' "$state_dir/p${1}r${2}"
}

reset_state()
{
    : >"$state_dir/writes"
    rm -f "$state_dir"/failed-*
    set_value 0 3 0x1901
    for port in 0 1 2 3 4 5 6 7 8 9 10; do
        if [ "$port" -lt 9 ]; then
            set_value "$port" 0 0x100f
        fi
        set_value "$port" 4 0x007f
        set_value "$port" 5 0x0000
        full_map=$((0x07ff & ~(1 << port)))
        set_value "$port" 6 "$(printf '0x%04x' "$full_map")"
    done
    set_value 9 0 0x0e09
    set_value 9 1 0x20ce
    set_value 10 0 0x230b
    set_value 10 1 0x0003
    unset FAKE_MDIO_NO_LINK
    unset FAKE_MDIO_FAIL_WRITE_ONCE
}

expect_failure()
{
    if "$@" >"$test_dir/stdout" 2>"$test_dir/stderr"; then
        printf 'expected failure but command succeeded: %s\n' "$*" >&2
        exit 1
    fi
}

reset_state
"$script_dir/ce100s_switch_init.sh" apply >"$test_dir/apply-port9.out"
test ! -s "$state_dir/writes"

reset_state
"$script_dir/ce100s_switch_init.sh" check >"$test_dir/check.out"
test ! -s "$state_dir/writes"

expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-check
test ! -s "$state_dir/writes"
expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-apply
test ! -s "$state_dir/writes"

CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-isolate-plan >"$test_dir/isolate-plan.out"
test ! -s "$state_dir/writes"

CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-isolate-apply >"$test_dir/isolate-apply.out"
test "$(get_value 7 4)" = 0x007c
test "$(get_value 10 4)" = 0x007c
test "$(get_value 7 6)" = 0x0400
test "$(get_value 9 6)" = 0x017f
test "$(get_value 10 6)" = 0x0080
: >"$state_dir/writes"
expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-activate
test ! -s "$state_dir/writes"

CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-apply >"$test_dir/apply.out"
test "$(get_value 10 0)" = 0x2309
test "$(get_value 10 1)" = 0x20ce
test "$(get_value 9 0)" = 0x0e09
test "$(get_value 9 1)" = 0x20ce

CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-check >"$test_dir/port10-check.out"
CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-isolate-activate >"$test_dir/isolate-activate.out"
test "$(get_value 7 4)" = 0x007f
test "$(get_value 10 4)" = 0x007f
CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-isolate-check >"$test_dir/isolate-check.out"

CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-isolate-deactivate >"$test_dir/isolate-deactivate.out"
test "$(get_value 7 4)" = 0x007c
test "$(get_value 10 4)" = 0x007c
CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-restore >"$test_dir/restore.out"
test "$(get_value 10 0)" = 0x230b
test "$(get_value 10 1)" = 0x0003
CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-isolate-restore >"$test_dir/isolate-restore.out"
test "$(get_value 7 4)" = 0x007f
test "$(get_value 10 4)" = 0x007f
test "$(get_value 7 6)" = 0x077f
test "$(get_value 9 6)" = 0x05ff
test "$(get_value 10 6)" = 0x03ff

reset_state
CE100S_PORT10_USER_PORT=7 "$script_dir/ce100s_switch_init.sh" \
    port10-isolate-apply >"$test_dir/isolate-apply-failure-case.out"
export FAKE_MDIO_NO_LINK=1
expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-apply
test "$(get_value 10 0)" = 0x230b
test "$(get_value 10 1)" = 0x0003
rg -q 'automatic rollback verified' "$test_dir/stderr"

reset_state
export FAKE_MDIO_FAIL_WRITE_ONCE=p5r6
expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-apply
test "$(get_value 7 4)" = 0x007f
test "$(get_value 10 4)" = 0x007f
test "$(get_value 5 6)" = 0x07df
test "$(get_value 9 6)" = 0x05ff
test "$(get_value 10 6)" = 0x03ff
rg -q 'isolation automatic rollback verified' "$test_dir/stderr"

reset_state
set_value 7 0 0x1e0f
expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-apply
test ! -s "$state_dir/writes"

reset_state
set_value 4 0 0x1e0f
CE100S_PORT10_USER_PORT=4 CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=1 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-apply \
    >"$test_dir/isolate-active-port-apply.out" 2>"$test_dir/isolate-active-port-apply.err"
test "$(get_value 4 4)" = 0x007c
test "$(get_value 10 4)" = 0x007c
test "$(get_value 4 6)" = 0x0400
test "$(get_value 9 6)" = 0x01ef
test "$(get_value 10 6)" = 0x0010
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-apply >"$test_dir/apply-active-port.out"
CE100S_PORT10_USER_PORT=4 CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=1 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-activate \
    >"$test_dir/isolate-active-port-activate.out" \
    2>"$test_dir/isolate-active-port-activate.err"
test "$(get_value 4 4)" = 0x007f
test "$(get_value 10 4)" = 0x007f
rg -q 'explicit active-port transfer enabled' \
    "$test_dir/isolate-active-port-apply.err"
rg -q 'explicit isolated-path activation enabled' \
    "$test_dir/isolate-active-port-activate.err"

reset_state
expect_failure env CE100S_PORT10_USER_PORT=7 \
    CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=yes \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-plan
test ! -s "$state_dir/writes"

reset_state
set_value 10 1 0x0043
expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-apply
test ! -s "$state_dir/writes"

reset_state
expect_failure env CE100S_SWITCH_PORTS='0 99' \
    "$script_dir/ce100s_switch_init.sh" apply
test ! -s "$state_dir/writes"

reset_state
: >"$modules_file"
expect_failure env CE100S_PORT10_USER_PORT=7 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-plan
test ! -s "$state_dir/writes"

reset_state
printf 'mdio_netlink 1 0 - Live 0x0\n' >"$modules_file"

# Cold full-mesh bootstrap must configure Port 10 only after disabling its
# forwarding state, then become write-free once the target is already live.
setup_shared_topology
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-bootstrap >"$test_dir/shared-bootstrap-cold.out"
test "$(get_value 10 0)" = 0x2309
test "$(get_value 10 1)" = 0x20ce
test "$(get_value 10 4)" = 0x007f
test "$(get_value 4 6)" = 0x07ef
test "$(get_value 9 6)" = 0x05ff
test "$(get_value 10 6)" = 0x03ff
: >"$state_dir/writes"
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-bootstrap >"$test_dir/shared-bootstrap-idempotent.out"
test ! -s "$state_dir/writes"

# Cold staging emulates volatile Port 10 reset while preserving full mesh and
# the Linux bond, and the same boot command must restore the target.
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-stage-cold >"$test_dir/shared-stage-cold.out"
test "$(get_value 10 0)" = 0x230b
test "$(get_value 10 1)" = 0x0003
test "$(get_value 10 4)" = 0x007f
test "$(get_value 9 0)" = 0x0e09
test "$(get_value 9 6)" = 0x05ff
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-bootstrap >"$test_dir/shared-bootstrap-after-stage.out"
test "$(get_value 10 0)" = 0x2309
test "$(get_value 10 1)" = 0x20ce
test "$(get_value 10 4)" = 0x007f

# A bootstrap L1 write failure restores cold CMode/MAC and forwarding state.
reset_state
setup_shared_topology
export FAKE_MDIO_FAIL_WRITE_ONCE=p10r0
expect_failure env CE100S_PORT10_USER_PORT=4 \
    "$script_dir/ce100s_switch_init.sh" port10-shared-bootstrap
test "$(get_value 10 0)" = 0x230b
test "$(get_value 10 1)" = 0x0003
test "$(get_value 10 4)" = 0x007f
test "$(get_value 9 0)" = 0x0e09
test "$(get_value 9 1)" = 0x20ce
rg -q 'shared bootstrap automatic rollback verified' "$test_dir/stderr"

# Convert the proven port-4/Port-10 isolated layout to shared full mesh while
# Port 10 is disabled, validate the Linux bond guard, activate, and restore.
reset_state
rm -rf "$fake_sys_net" "$fake_proc_bonding"
mkdir -p "$fake_sys_net/enp7s0f1"
set_value 4 0 0x1e0f
CE100S_PORT10_USER_PORT=4 CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=1 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-apply \
    >"$test_dir/shared-setup-isolate.out" 2>"$test_dir/shared-setup-isolate.err"
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-apply >"$test_dir/shared-setup-l1.out"
CE100S_PORT10_USER_PORT=4 CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=1 \
    "$script_dir/ce100s_switch_init.sh" port10-isolate-activate \
    >"$test_dir/shared-setup-activate.out" 2>"$test_dir/shared-setup-activate.err"
: >"$state_dir/writes"
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-plan >"$test_dir/shared-plan.out"
test ! -s "$state_dir/writes"
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-prepare >"$test_dir/shared-prepare.out"
test "$(get_value 4 4)" = 0x007f
test "$(get_value 10 4)" = 0x007c
test "$(get_value 4 6)" = 0x07ef
test "$(get_value 9 6)" = 0x05ff
test "$(get_value 10 6)" = 0x03ff

setup_shared_topology
CE100S_PORT10_USER_PORT=4 CE100S_SYS_CLASS_NET="$fake_sys_net" \
    CE100S_PROC_NET_BONDING="$fake_proc_bonding" \
    "$script_dir/ce100s_switch_init.sh" port10-shared-activate \
    >"$test_dir/shared-activate.out"
test "$(get_value 10 4)" = 0x007f
CE100S_PORT10_USER_PORT=4 CE100S_SYS_CLASS_NET="$fake_sys_net" \
    CE100S_PROC_NET_BONDING="$fake_proc_bonding" \
    "$script_dir/ce100s_switch_init.sh" port10-shared-check \
    >"$test_dir/shared-check.out"
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-deactivate >"$test_dir/shared-deactivate.out"
test "$(get_value 10 4)" = 0x007c
rm -rf "$fake_sys_net" "$fake_proc_bonding"
mkdir -p "$fake_sys_net/enp7s0f1"
CE100S_PORT10_USER_PORT=4 CE100S_SYS_CLASS_NET="$fake_sys_net" \
    "$script_dir/ce100s_switch_init.sh" port10-shared-restore \
    >"$test_dir/shared-restore.out"
test "$(get_value 4 4)" = 0x007f
test "$(get_value 10 4)" = 0x007f
test "$(get_value 4 6)" = 0x0400
test "$(get_value 9 6)" = 0x01ef
test "$(get_value 10 6)" = 0x0010

# A failed full-mesh transition must restore every VLAN map and both states.
CE100S_PORT10_USER_PORT=4 "$script_dir/ce100s_switch_init.sh" \
    port10-shared-prepare >"$test_dir/shared-prepare-for-failure.out"
CE100S_PORT10_USER_PORT=4 CE100S_SYS_CLASS_NET="$fake_sys_net" \
    "$script_dir/ce100s_switch_init.sh" port10-shared-restore \
    >"$test_dir/shared-restore-for-failure.out"
export FAKE_MDIO_FAIL_WRITE_ONCE=p5r6
expect_failure env CE100S_PORT10_USER_PORT=4 CE100S_SYS_CLASS_NET="$fake_sys_net" \
    "$script_dir/ce100s_switch_init.sh" port10-shared-prepare
test "$(get_value 4 4)" = 0x007f
test "$(get_value 10 4)" = 0x007f
test "$(get_value 4 6)" = 0x0400
test "$(get_value 9 6)" = 0x01ef
test "$(get_value 10 6)" = 0x0010
rg -q 'automatic rollback verified' "$test_dir/stderr"

printf 'all ce100s_switch_init tests passed\n'
