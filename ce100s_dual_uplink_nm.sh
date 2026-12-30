#!/bin/sh
#
# Build or remove the CE100S G2 shared-L2 active-backup topology:
#
#   br0 -> bond0 -> enp7s0f0 (primary), enp7s0f1 (backup)
#
# The management path enp5s0 is a hard invariant. This script never changes it.
# CPU port 10 must remain disabled at the switch while apply/rollback runs; use
# ce100s_switch_init.sh port10-shared-{prepare,activate,deactivate,restore}.

set -eu

mode=${1:-plan}
management_if=${CE100S_MANAGEMENT_IF:-enp5s0}
management_prefix=${CE100S_MANAGEMENT_PREFIX:-192.168.50.}
bridge_if=${CE100S_BRIDGE_IF:-br0}
bridge_address=${CE100S_BRIDGE_ADDRESS:-192.168.100.1/24}
bond_if=${CE100S_BOND_IF:-bond0}
port9_if=${CE100S_PORT9_IF:-enp7s0f0}
port10_if=${CE100S_PORT10_IF:-enp7s0f1}
original_port9_profile=${CE100S_ORIGINAL_PORT9_PROFILE:-br0-slave}
original_port10_profile=${CE100S_ORIGINAL_PORT10_PROFILE:-enp7s0f1}
bond_profile=${CE100S_BOND_PROFILE:-ce100s-bond0}
port9_profile=${CE100S_BOND_PORT9_PROFILE:-ce100s-bond-f0}
port10_profile=${CE100S_BOND_PORT10_PROFILE:-ce100s-bond-f1}
transaction_active=0

require_commands()
{
    for required_command in ip nmcli grep sed awk basename readlink; do
        if ! command -v "$required_command" >/dev/null 2>&1; then
            printf 'required command is missing: %s\n' "$required_command" >&2
            return 1
        fi
    done
}

profile_exists()
{
    nmcli -t -f NAME connection show | grep -Fxq "$1"
}

management_guard()
{
    if ! ip -4 -o address show dev "$management_if" | \
         awk -v prefix="$management_prefix" 'index($4, prefix) == 1 { found=1 } END { exit !found }'; then
        printf 'management address invariant failed on %s (expected %s0/24)\n' \
            "$management_if" "$management_prefix" >&2
        return 1
    fi
    if ! ip -4 route show default | \
         awk -v dev="$management_if" '$1 == "default" && $0 ~ (" dev " dev "([[:space:]]|$)") { found=1 } END { exit !found }'; then
        printf 'default route is not present through protected interface %s\n' \
            "$management_if" >&2
        return 1
    fi
    printf 'management invariant ok: %s address-prefix=%s default-route=yes\n' \
        "$management_if" "$management_prefix"
}

master_is()
{
    slave=$1
    expected_master=$2
    test -L "/sys/class/net/$slave/master" && \
        test "$(basename "$(readlink "/sys/class/net/$slave/master")")" = \
            "$expected_master"
}

wait_for_bond_slaves()
{
    wait_left=${1:-10}
    while :; do
        if [ -r "/proc/net/bonding/$bond_if" ] && \
           grep -A8 -F "Slave Interface: $port9_if" \
               "/proc/net/bonding/$bond_if" | grep -q '^MII Status: up$' && \
           grep -A8 -F "Slave Interface: $port10_if" \
               "/proc/net/bonding/$bond_if" | grep -q '^MII Status: up$'; then
            printf 'bond slaves reached MII-up: %s %s\n' "$port9_if" "$port10_if"
            return 0
        fi
        if [ "$wait_left" -eq 0 ]; then
            printf 'bond slaves did not both reach MII-up\n' >&2
            return 1
        fi
        sleep 1
        wait_left=$((wait_left - 1))
    done
}

check_shared()
{
    check_failed=0
    management_guard || check_failed=1
    if ! ip -4 -o address show dev "$bridge_if" | \
         awk -v address="$bridge_address" '$4 == address { found=1 } END { exit !found }'; then
        printf '%s does not have %s\n' "$bridge_if" "$bridge_address" >&2
        check_failed=1
    fi
    master_is "$port9_if" "$bond_if" || {
        printf '%s is not a member of %s\n' "$port9_if" "$bond_if" >&2
        check_failed=1
    }
    master_is "$port10_if" "$bond_if" || {
        printf '%s is not a member of %s\n' "$port10_if" "$bond_if" >&2
        check_failed=1
    }
    master_is "$bond_if" "$bridge_if" || {
        printf '%s is not a member of %s\n' "$bond_if" "$bridge_if" >&2
        check_failed=1
    }
    if [ ! -r "/sys/class/net/$bond_if/bonding/mode" ] || \
       ! grep -q '^active-backup ' "/sys/class/net/$bond_if/bonding/mode"; then
        printf '%s mode is not active-backup\n' "$bond_if" >&2
        check_failed=1
    fi
    if [ ! -r "/sys/class/net/$bond_if/bonding/all_slaves_active" ] || \
       [ "$(sed -n '1p' "/sys/class/net/$bond_if/bonding/all_slaves_active" 2>/dev/null || :)" != 0 ]; then
        printf '%s all_slaves_active is not 0\n' "$bond_if" >&2
        check_failed=1
    fi
    if [ ! -r "/proc/net/bonding/$bond_if" ]; then
        printf '/proc/net/bonding/%s is missing\n' "$bond_if" >&2
        check_failed=1
    else
        for slave in "$port9_if" "$port10_if"; do
            if ! grep -A8 -F "Slave Interface: $slave" \
                 "/proc/net/bonding/$bond_if" | grep -q '^MII Status: up$'; then
                printf '%s is not MII-up in %s\n' "$slave" "$bond_if" >&2
                check_failed=1
            fi
        done
        sed -n '/^Bonding Mode:/p;/^Currently Active Slave:/p;/^MII Status:/p;/^Slave Interface:/p' \
            "/proc/net/bonding/$bond_if"
    fi
    return "$check_failed"
}

rollback_profiles()
{
    rollback_failed=0
    transaction_active=0
    trap - EXIT HUP INT TERM
    set +e

    for profile in "$port10_profile" "$port9_profile" "$bond_profile"; do
        if profile_exists "$profile"; then
            nmcli connection down "$profile" >/dev/null 2>&1 || :
        fi
    done
    for profile in "$port10_profile" "$port9_profile" "$bond_profile"; do
        if profile_exists "$profile"; then
            nmcli connection delete "$profile" >/dev/null || rollback_failed=1
        fi
    done
    for profile in "$original_port9_profile" "$original_port10_profile"; do
        if ! profile_exists "$profile"; then
            printf 'rollback profile is missing: %s\n' "$profile" >&2
            rollback_failed=1
        else
            nmcli connection modify "$profile" connection.autoconnect yes || \
                rollback_failed=1
        fi
    done
    nmcli connection up "$original_port9_profile" || rollback_failed=1
    nmcli connection up "$original_port10_profile" || rollback_failed=1
    management_guard || rollback_failed=1
    if ! master_is "$port9_if" "$bridge_if"; then
        printf 'rollback verification: %s is not a member of %s\n' \
            "$port9_if" "$bridge_if" >&2
        rollback_failed=1
    fi
    if [ -L "/sys/class/net/$port10_if/master" ]; then
        printf 'rollback verification: %s unexpectedly has a master\n' \
            "$port10_if" >&2
        rollback_failed=1
    fi
    if [ "$rollback_failed" -eq 0 ]; then
        printf 'NetworkManager rollback verified: %s -> %s; %s standalone\n' \
            "$bridge_if" "$port9_if" "$port10_if"
    fi
    return "$rollback_failed"
}

rollback_on_error()
{
    rollback_rc=$1
    trap - EXIT HUP INT TERM
    if [ "$rollback_rc" -eq 0 ] || [ "$transaction_active" -eq 0 ]; then
        return
    fi
    printf 'dual-uplink apply failed; restoring original NetworkManager profiles\n' >&2
    rollback_profiles || printf 'automatic NetworkManager rollback FAILED\n' >&2
    exit "$rollback_rc"
}

require_commands

case "$mode" in
    plan)
        management_guard
        printf 'target: %s -> %s(active-backup,miimon=100,primary=%s,all_slaves_active=0) -> %s + %s\n' \
            "$bridge_if" "$bond_if" "$port9_if" "$port9_if" "$port10_if"
        printf 'preserved profiles: %s, %s; new profiles: %s, %s, %s\n' \
            "$original_port9_profile" "$original_port10_profile" \
            "$bond_profile" "$port9_profile" "$port10_profile"
        ;;
    apply)
        management_guard
        for profile in "$original_port9_profile" "$original_port10_profile"; do
            profile_exists "$profile" || {
                printf 'required original profile is missing: %s\n' "$profile" >&2
                exit 1
            }
        done
        for profile in "$bond_profile" "$port9_profile" "$port10_profile"; do
            if profile_exists "$profile"; then
                printf 'new profile already exists; run check or rollback first: %s\n' \
                    "$profile" >&2
                exit 1
            fi
        done
        if ! master_is "$port9_if" "$bridge_if"; then
            printf '%s is not initially attached directly to %s\n' \
                "$port9_if" "$bridge_if" >&2
            exit 1
        fi
        if [ -L "/sys/class/net/$port10_if/master" ]; then
            printf '%s initially has a master; refusing topology change\n' \
                "$port10_if" >&2
            exit 1
        fi

        transaction_active=1
        trap 'exit 130' HUP INT TERM
        trap 'rollback_on_error $?' EXIT

        nmcli connection add type bond con-name "$bond_profile" ifname "$bond_if" \
            bond.options "mode=active-backup,miimon=100,primary=$port9_if,primary_reselect=failure,all_slaves_active=0" \
            controller "$bridge_if" port-type bridge \
            ipv4.method disabled ipv6.method ignore \
            connection.autoconnect no
        nmcli connection add type ethernet con-name "$port9_profile" \
            ifname "$port9_if" controller "$bond_if" port-type bond \
            ipv4.method disabled ipv6.method ignore \
            connection.autoconnect no
        nmcli connection add type ethernet con-name "$port10_profile" \
            ifname "$port10_if" controller "$bond_if" port-type bond \
            ipv4.method disabled ipv6.method ignore \
            connection.autoconnect no

        nmcli connection modify "$original_port9_profile" connection.autoconnect no
        nmcli connection modify "$original_port10_profile" connection.autoconnect no
        nmcli connection up "$bond_profile"
        nmcli connection down "$original_port9_profile"
        nmcli connection up "$port9_profile"
        nmcli connection down "$original_port10_profile" >/dev/null 2>&1 || :
        nmcli connection up "$port10_profile"
        for profile in "$bond_profile" "$port9_profile" "$port10_profile"; do
            nmcli connection modify "$profile" connection.autoconnect yes
        done

        wait_for_bond_slaves 10
        check_shared
        transaction_active=0
        trap - EXIT HUP INT TERM
        printf 'NetworkManager dual-uplink apply complete; switch Port 10 is still expected to be disabled\n'
        ;;
    check)
        check_shared
        ;;
    prefer-f0)
        check_shared
        ip link set dev "$bond_if" type bond active_slave "$port9_if"
        grep -q "^Currently Active Slave: $port9_if$" "/proc/net/bonding/$bond_if"
        management_guard
        ;;
    prefer-f1)
        check_shared
        ip link set dev "$bond_if" type bond active_slave "$port10_if"
        grep -q "^Currently Active Slave: $port10_if$" "/proc/net/bonding/$bond_if"
        management_guard
        ;;
    rollback)
        management_guard
        rollback_profiles
        ;;
    *)
        printf 'usage: %s [plan|apply|check|prefer-f0|prefer-f1|rollback]\n' "$0" >&2
        exit 2
        ;;
esac
