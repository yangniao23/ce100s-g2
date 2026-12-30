#!/bin/sh
#
# Restore the minimum volatile Marvell 88E6190 forwarding state required
# for untagged LAN traffic to reach the Linux CPU port.
#
# The default apply/check modes are deliberately limited to CPU port 9.
# Port 10 has separate guarded modes with preflight checks, reference-style
# force-link-down sequencing, readback verification, and automatic rollback.

set -eu

mdio_bus=${CE100S_MDIO_BUS:-ixgbe-mdio-0000:07:00.0}
mdio_bus_path=${CE100S_MDIO_BUS_PATH:-/sys/class/mdio_bus/$mdio_bus}
modules_file=${CE100S_MODULES_FILE:-/proc/modules}
switch_ports=${CE100S_SWITCH_PORTS:-"0 1 2 3 4 5 6 7 8 9"}
cpu_port=${CE100S_CPU_PORT:-9}
requested_mode=${1:-apply}
bus_wait_seconds=${CE100S_BUS_WAIT_SECONDS:-30}
link_wait_seconds=${CE100S_LINK_WAIT_SECONDS:-30}
topology_wait_seconds=${CE100S_TOPOLOGY_WAIT_SECONDS:-30}
allow_active_user_port=${CE100S_PORT10_ALLOW_ACTIVE_USER_PORT:-0}
sys_class_net=${CE100S_SYS_CLASS_NET:-/sys/class/net}
proc_net_bonding=${CE100S_PROC_NET_BONDING:-/proc/net/bonding}

case "$allow_active_user_port" in
    0|1)
        ;;
    *)
        printf 'CE100S_PORT10_ALLOW_ACTIVE_USER_PORT must be 0 or 1\n' >&2
        exit 2
        ;;
esac

flood_mask=0x000c
cpu_cmode_mask=0x000f
cpu_cmode_1000basex=0x0009
cpu_cmode_2500basex=0x000b
cpu_mac_mask=0x30cf
cpu_mac_1g_full=0x20ce
cpu_mac_unforced=0x0003
cpu_mac_link_mask=0x0030
cpu_mac_force_down=0x0010
cpu_link_bit=0x0800
cpu_link_mask=0x0f00
cpu_link_1g_full=0x0e00
port_state_mask=0x0003
port_state_disabled=0x0000
port_vlan_map_mask=0x07ff
port_fid_low_mask=0xf000
port_fid_upper_mask=0x00ff
port_fid_mask=0xf7ff

mode=$requested_mode
port10_action=0
port10_transaction_active=0
isolation_action=0
isolation_transaction_active=0
shared_action=0
shared_bootstrap_transaction_active=0

case "$requested_mode" in
    apply|check)
        if [ "$cpu_port" != 9 ]; then
            printf 'apply/check are limited to CPU port 9; use a port10-* mode\n' >&2
            exit 2
        fi
        ;;
    port10-apply)
        mode=apply
        port10_action=1
        cpu_port=10
        switch_ports=
        ;;
    port10-check)
        mode=check
        port10_action=1
        cpu_port=10
        switch_ports=
        ;;
    port10-restore)
        mode=restore
        port10_action=1
        cpu_port=10
        switch_ports=
        ;;
    port10-isolate-plan|port10-isolate-check|port10-isolate-apply|port10-isolate-activate|port10-isolate-deactivate|port10-isolate-restore)
        isolation_action=1
        cpu_port=10
        switch_ports=
        case "$requested_mode" in
            *-plan) mode=plan ;;
            *-check) mode=check ;;
            *-apply) mode=apply ;;
            *-activate) mode=activate ;;
            *-deactivate) mode=deactivate ;;
            *-restore) mode=restore ;;
        esac
        isolation_user_port=${CE100S_PORT10_USER_PORT:-}
        case "$isolation_user_port" in
            0|1|2|3|4|5|6|7|8)
                ;;
            *)
                printf 'CE100S_PORT10_USER_PORT must explicitly select port 0 through 8\n' >&2
                exit 2
                ;;
        esac
        ;;
    port10-shared-plan|port10-shared-check|port10-shared-bootstrap|port10-shared-stage-cold|port10-shared-prepare|port10-shared-activate|port10-shared-deactivate|port10-shared-restore)
        isolation_action=1
        shared_action=1
        cpu_port=10
        switch_ports=
        case "$requested_mode" in
            *-plan) mode=plan ;;
            *-check) mode=check ;;
            *-bootstrap) mode=bootstrap ;;
            *-stage-cold) mode=stage-cold ;;
            *-prepare) mode=prepare ;;
            *-activate) mode=activate ;;
            *-deactivate) mode=deactivate ;;
            *-restore) mode=restore ;;
        esac
        isolation_user_port=${CE100S_PORT10_USER_PORT:-}
        case "$isolation_user_port" in
            0|1|2|3|4|5|6|7|8)
                ;;
            *)
                printf 'CE100S_PORT10_USER_PORT must explicitly select port 0 through 8\n' >&2
                exit 2
                ;;
        esac
        ;;
    *)
        printf 'usage: %s [apply|check|port10-apply|port10-check|port10-restore|port10-isolate-{plan,check,apply,activate,deactivate,restore}|port10-shared-{plan,check,bootstrap,stage-cold,prepare,activate,deactivate,restore}]\n' \
            "$0" >&2
        exit 2
        ;;
esac

if [ "$port10_action" -eq 1 ]; then
    isolation_user_port=${CE100S_PORT10_USER_PORT:-}
    case "$isolation_user_port" in
        0|1|2|3|4|5|6|7|8)
            ;;
        *)
            printf 'CE100S_PORT10_USER_PORT must identify the prepared isolated port 0 through 8\n' >&2
            exit 2
            ;;
    esac
fi

for port_number in $switch_ports; do
    case "$port_number" in
        0|1|2|3|4|5|6|7|8|9|10)
            ;;
        *)
            printf 'unsupported switch port: %s (expected 0 through 10)\n' \
                "$port_number" >&2
            exit 2
            ;;
    esac
done

read_register()
{
    read_port=$1
    read_reg=$2
    read_label=$3
    read_value=$(mdio "$mdio_bus" phy "$read_port" raw "$read_reg")
    case "$read_value" in
        0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
            ;;
        *)
            printf 'port %s invalid %s readback: %s\n' \
                "$read_port" "$read_label" "$read_value" >&2
            return 1
            ;;
    esac
}

write_masked()
{
    write_port=$1
    write_reg=$2
    write_mask=$3
    write_target=$4
    write_label=$5
    preserve_outside=$6

    read_register "$write_port" "$write_reg" "$write_label"
    write_old=$read_value
    write_new=$(printf '0x%04x' \
        "$(((write_old & ~write_mask) | (write_target & write_mask)))")

    if [ "$write_old" != "$write_new" ]; then
        mdio "$mdio_bus" phy "$write_port" raw "$write_reg" "$write_new"
    fi

    read_register "$write_port" "$write_reg" "$write_label"
    write_readback=$read_value
    if [ "$((write_readback & write_mask))" \
         -ne "$((write_target & write_mask))" ]; then
        printf 'port=%s %s masked verification failed: old=%s target=0x%04x actual=%s mask=0x%04x\n' \
            "$write_port" "$write_label" "$write_old" \
            "$((write_target & write_mask))" "$write_readback" "$write_mask" >&2
        return 1
    fi

    if [ "$preserve_outside" -eq 1 ] && \
       [ "$((write_readback & ~write_mask & 0xffff))" \
         -ne "$((write_old & ~write_mask & 0xffff))" ]; then
        printf 'port=%s %s changed outside mask: old=%s actual=%s mask=0x%04x\n' \
            "$write_port" "$write_label" "$write_old" \
            "$write_readback" "$write_mask" >&2
        return 1
    fi

    printf 'port=%s %s=%s -> %s mask=0x%04x\n' \
        "$write_port" "$write_label" "$write_old" "$write_readback" "$write_mask"
}

check_masked()
{
    check_port=$1
    check_reg=$2
    check_mask=$3
    check_target=$4
    check_label=$5

    read_register "$check_port" "$check_reg" "$check_label"
    if [ "$((read_value & check_mask))" \
         -ne "$((check_target & check_mask))" ]; then
        printf 'port=%s %s=%s expected-masked=0x%04x mask=0x%04x\n' \
            "$check_port" "$check_label" "$read_value" \
            "$((check_target & check_mask))" "$check_mask" >&2
        return 1
    fi
    printf 'port=%s %s=%s masked-value=0x%04x ok\n' \
        "$check_port" "$check_label" "$read_value" \
        "$((read_value & check_mask))"
}

full_mesh_map()
{
    map_port=$1
    map_value=$((port_vlan_map_mask & ~(1 << map_port)))
}

isolated_map()
{
    map_port=$1
    map_user=$2
    if [ "$map_port" -eq "$map_user" ]; then
        map_value=$((1 << 10))
    elif [ "$map_port" -eq 10 ]; then
        map_value=$((1 << map_user))
    else
        map_domain_a=$((0x03ff & ~(1 << map_user)))
        map_value=$((map_domain_a & ~(1 << map_port)))
    fi
}

read_port_fid_map()
{
    fid_map_port=$1
    read_register "$fid_map_port" 5 PortControl1
    fid_map_reg5=$read_value
    read_register "$fid_map_port" 6 PortVLANMap
    fid_map_reg6=$read_value
    fid_map_fid=$((((fid_map_reg6 & port_fid_low_mask) >> 12) | \
                   ((fid_map_reg5 & port_fid_upper_mask) << 4)))
    fid_map_map=$((fid_map_reg6 & port_vlan_map_mask))
}

save_isolation_snapshot()
{
    for snapshot_port in 0 1 2 3 4 5 6 7 8 9 10; do
        read_register "$snapshot_port" 5 PortControl1
        eval "isolation_saved_p${snapshot_port}_r5=\$read_value"
        read_register "$snapshot_port" 6 PortVLANMap
        eval "isolation_saved_p${snapshot_port}_r6=\$read_value"
    done
    read_register "$isolation_user_port" 4 PortControl
    isolation_saved_user_control=$read_value
    read_register 10 4 PortControl
    isolation_saved_p10_control=$read_value
}

get_isolation_saved()
{
    saved_port=$1
    saved_reg=$2
    eval "saved_value=\${isolation_saved_p${saved_port}_r${saved_reg}}"
}

verify_isolation_layout()
{
    expected_layout=$1
    verify_failed=0

    for verify_port in 0 1 2 3 4 5 6 7 8 9 10; do
        read_port_fid_map "$verify_port"
        if [ "$expected_layout" = isolated ]; then
            isolated_map "$verify_port" "$isolation_user_port"
            expected_map=$map_value
            expected_fid=0
        else
            full_mesh_map "$verify_port"
            expected_map=$map_value
            expected_fid=0
        fi

        if [ "$fid_map_map" -ne "$expected_map" ] || \
           [ "$fid_map_fid" -ne "$expected_fid" ]; then
            printf 'port=%s layout=%s map=0x%03x expected-map=0x%03x FID=%s expected-FID=%s\n' \
                "$verify_port" "$expected_layout" "$fid_map_map" \
                "$expected_map" "$fid_map_fid" "$expected_fid" >&2
            verify_failed=1
        else
            printf 'port=%s layout=%s map=0x%03x FID=%s ok\n' \
                "$verify_port" "$expected_layout" "$fid_map_map" \
                "$fid_map_fid"
        fi
    done
    return "$verify_failed"
}

check_port10_linux_unconfigured()
{
    if ! command -v ip >/dev/null 2>&1; then
        printf 'ip command is required for Port 10 Linux-side safety checks\n' >&2
        return 1
    fi
    if [ -L "$sys_class_net/enp7s0f1/master" ]; then
        printf 'enp7s0f1 has a master; refusing switch isolation change\n' >&2
        return 1
    fi
    if ip -o addr show dev enp7s0f1 | grep -q .; then
        printf 'enp7s0f1 has an IP address; refusing switch isolation change\n' >&2
        return 1
    fi
    if ip route show default dev enp7s0f1 | grep -q .; then
        printf 'enp7s0f1 has a default route; refusing switch isolation change\n' >&2
        return 1
    fi
}

check_shared_linux_topology()
{
    for shared_if in enp7s0f0 enp7s0f1; do
        if [ ! -L "$sys_class_net/$shared_if/master" ] || \
           [ "$(basename "$(readlink "$sys_class_net/$shared_if/master")")" != bond0 ]; then
            printf '%s is not enslaved to bond0; refusing Port 10 activation\n' \
                "$shared_if" >&2
            return 1
        fi
    done
    if [ ! -L "$sys_class_net/bond0/master" ] || \
       [ "$(basename "$(readlink "$sys_class_net/bond0/master")")" != br0 ]; then
        printf 'bond0 is not enslaved to br0; refusing Port 10 activation\n' >&2
        return 1
    fi
    if [ ! -r "$sys_class_net/bond0/bonding/mode" ] || \
       ! grep -q '^active-backup ' "$sys_class_net/bond0/bonding/mode"; then
        printf 'bond0 is not in active-backup mode\n' >&2
        return 1
    fi
    if [ ! -r "$sys_class_net/bond0/bonding/all_slaves_active" ] || \
       [ "$(sed -n '1p' "$sys_class_net/bond0/bonding/all_slaves_active")" != 0 ]; then
        printf 'bond0 all_slaves_active is not 0\n' >&2
        return 1
    fi
    if [ ! -r "$proc_net_bonding/bond0" ] || \
       ! grep -q '^Currently Active Slave: enp7s0f[01]$' \
           "$proc_net_bonding/bond0"; then
        printf 'bond0 has no active CE100S slave\n' >&2
        return 1
    fi
    printf 'Linux shared topology ok: br0 -> bond0(active-backup) -> enp7s0f0/enp7s0f1\n'
}

wait_for_shared_linux_topology()
{
    wait_left=$1
    while ! check_shared_linux_topology >/dev/null 2>&1; do
        if [ "$wait_left" -eq 0 ]; then
            check_shared_linux_topology
            return 1
        fi
        sleep 1
        wait_left=$((wait_left - 1))
    done
    check_shared_linux_topology
}

wait_for_linux_carrier()
{
    carrier_if=$1
    wait_left=$2
    while :; do
        if [ -r "$sys_class_net/$carrier_if/carrier" ] && \
           [ "$(sed -n '1p' "$sys_class_net/$carrier_if/carrier")" = 1 ]; then
            printf 'Linux interface=%s carrier=up\n' "$carrier_if"
            return 0
        fi
        if [ "$wait_left" -eq 0 ]; then
            printf 'Linux interface=%s did not reach carrier-up\n' \
                "$carrier_if" >&2
            return 1
        fi
        sleep 1
        wait_left=$((wait_left - 1))
    done
}

wait_for_link_down()
{
    wait_port=$1
    wait_left=$2

    while :; do
        read_register "$wait_port" 0 Status
        if [ "$((read_value & cpu_link_bit))" -eq 0 ]; then
            printf 'CPU port=%s Status=%s link=down\n' "$wait_port" "$read_value"
            return 0
        fi
        if [ "$wait_left" -eq 0 ]; then
            printf 'CPU port=%s did not reach link-down: Status=%s\n' \
                "$wait_port" "$read_value" >&2
            return 1
        fi
        sleep 1
        wait_left=$((wait_left - 1))
    done
}

wait_for_1g_full_link()
{
    wait_port=$1
    wait_left=$2

    while :; do
        read_register "$wait_port" 0 Status
        if [ "$((read_value & cpu_link_mask))" \
             -eq "$((cpu_link_1g_full))" ]; then
            printf 'CPU port=%s Status=%s link=up speed=1G duplex=full\n' \
                "$wait_port" "$read_value"
            return 0
        fi
        if [ "$wait_left" -eq 0 ]; then
            printf 'CPU port=%s did not reach 1G/full/link-up: Status=%s\n' \
                "$wait_port" "$read_value" >&2
            return 1
        fi
        sleep 1
        wait_left=$((wait_left - 1))
    done
}

verify_port9_unchanged()
{
    read_register 9 0 Status
    verify_p9_status=$read_value
    read_register 9 1 MACControl
    verify_p9_mac=$read_value
    read_register 9 4 PortControl
    verify_p9_control=$read_value

    if [ "$verify_p9_status" != "$port9_status_before" ] || \
       [ "$verify_p9_mac" != "$port9_mac_before" ] || \
       [ "$verify_p9_control" != "$port9_control_before" ]; then
        printf 'CPU port 9 invariant failed: before=%s/%s/%s after=%s/%s/%s\n' \
            "$port9_status_before" "$port9_mac_before" "$port9_control_before" \
            "$verify_p9_status" "$verify_p9_mac" "$verify_p9_control" >&2
        return 1
    fi
    printf 'CPU port 9 unchanged: Status=%s MACControl=%s PortControl=%s\n' \
        "$verify_p9_status" "$verify_p9_mac" "$verify_p9_control"
}

rollback_port10_on_error()
{
    rollback_rc=$1

    trap - EXIT HUP INT TERM
    if [ "$rollback_rc" -eq 0 ] || \
       [ "$port10_transaction_active" -eq 0 ]; then
        return
    fi

    set +e
    rollback_failed=0
    printf 'CPU port 10 operation failed; restoring pre-operation masked values\n' >&2
    write_masked 10 1 "$cpu_mac_link_mask" "$cpu_mac_force_down" \
        MACControl-link 1 || rollback_failed=1
    wait_for_link_down 10 5 || rollback_failed=1
    write_masked 10 1 "$cpu_mac_mask" "$port10_saved_mac" \
        MACControl 1 || rollback_failed=1
    write_masked 10 0 "$cpu_cmode_mask" "$port10_saved_cmode" \
        Status-CMode 0 || rollback_failed=1
    write_masked 10 1 "$cpu_mac_link_mask" "$port10_saved_link" \
        MACControl-link 1 || rollback_failed=1

    read_register 10 0 Status || rollback_failed=1
    rollback_status=$read_value
    read_register 10 1 MACControl || rollback_failed=1
    rollback_mac=$read_value
    if [ "$rollback_failed" -eq 0 ] && \
       [ "$((rollback_status & cpu_cmode_mask))" -eq "$port10_saved_cmode" ] && \
       [ "$((rollback_mac & cpu_mac_mask))" -eq "$port10_saved_mac" ] && \
       [ "$((rollback_mac & cpu_mac_link_mask))" -eq "$port10_saved_link" ]; then
        printf 'CPU port 10 automatic rollback verified: Status=%s MACControl=%s\n' \
            "$rollback_status" "$rollback_mac" >&2
    else
        printf 'CPU port 10 automatic rollback verification FAILED\n' >&2
    fi
    exit "$rollback_rc"
}

rollback_shared_bootstrap_on_error()
{
    rollback_rc=$1

    trap - EXIT HUP INT TERM
    if [ "$rollback_rc" -eq 0 ] || \
       [ "$shared_bootstrap_transaction_active" -eq 0 ]; then
        return
    fi

    set +e
    rollback_failed=0
    printf 'Port 10 shared bootstrap failed; restoring pre-bootstrap L1 and state\n' >&2
    write_masked 10 4 "$port_state_mask" "$port_state_disabled" \
        PortControl-state 1 || rollback_failed=1
    write_masked 10 1 "$cpu_mac_link_mask" "$cpu_mac_force_down" \
        MACControl-link 1 || rollback_failed=1
    wait_for_link_down 10 5 || rollback_failed=1
    write_masked 10 1 "$cpu_mac_mask" "$shared_bootstrap_saved_mac" \
        MACControl 1 || rollback_failed=1
    write_masked 10 0 "$cpu_cmode_mask" "$shared_bootstrap_saved_cmode" \
        Status-CMode 0 || rollback_failed=1
    write_masked 10 1 "$cpu_mac_link_mask" "$shared_bootstrap_saved_link" \
        MACControl-link 1 || rollback_failed=1
    write_masked 10 4 "$port_state_mask" "$shared_bootstrap_saved_control" \
        PortControl-state 1 || rollback_failed=1

    read_register 10 0 Status || rollback_failed=1
    rollback_status=$read_value
    read_register 10 1 MACControl || rollback_failed=1
    rollback_mac=$read_value
    read_register 10 4 PortControl || rollback_failed=1
    rollback_control=$read_value
    if [ "$rollback_failed" -eq 0 ] && \
       [ "$((rollback_status & cpu_cmode_mask))" \
         -eq "$shared_bootstrap_saved_cmode" ] && \
       [ "$((rollback_mac & cpu_mac_mask))" \
         -eq "$shared_bootstrap_saved_mac" ] && \
       [ "$((rollback_mac & cpu_mac_link_mask))" \
         -eq "$shared_bootstrap_saved_link" ] && \
       [ "$((rollback_control & port_state_mask))" \
         -eq "$((shared_bootstrap_saved_control & port_state_mask))" ]; then
        printf 'Port 10 shared bootstrap automatic rollback verified: Status=%s MACControl=%s PortControl=%s\n' \
            "$rollback_status" "$rollback_mac" "$rollback_control" >&2
    else
        printf 'Port 10 shared bootstrap automatic rollback verification FAILED\n' >&2
    fi
    exit "$rollback_rc"
}

rollback_isolation_on_error()
{
    rollback_rc=$1

    trap - EXIT HUP INT TERM
    if [ "$rollback_rc" -eq 0 ] || \
       [ "$isolation_transaction_active" -eq 0 ]; then
        return
    fi

    set +e
    rollback_failed=0
    printf 'Port 10 isolation operation failed; restoring all saved VLAN maps\n' >&2
    write_masked "$isolation_user_port" 4 "$port_state_mask" \
        "$port_state_disabled" PortControl-state 1 || rollback_failed=1
    write_masked 10 4 "$port_state_mask" "$port_state_disabled" \
        PortControl-state 1 || rollback_failed=1

    for rollback_port in 0 1 2 3 4 5 6 7 8 9 10; do
        get_isolation_saved "$rollback_port" 6
        write_masked "$rollback_port" 6 "$port_vlan_map_mask" \
            "$saved_value" PortVLANMap 1 || rollback_failed=1
    done

    write_masked "$isolation_user_port" 4 "$port_state_mask" \
        "$isolation_saved_user_control" PortControl-state 1 || rollback_failed=1
    write_masked 10 4 "$port_state_mask" "$isolation_saved_p10_control" \
        PortControl-state 1 || rollback_failed=1

    for rollback_port in 0 1 2 3 4 5 6 7 8 9 10; do
        read_register "$rollback_port" 5 PortControl1 || rollback_failed=1
        rollback_reg5=$read_value
        read_register "$rollback_port" 6 PortVLANMap || rollback_failed=1
        rollback_reg6=$read_value
        get_isolation_saved "$rollback_port" 5
        rollback_saved_reg5=$saved_value
        get_isolation_saved "$rollback_port" 6
        rollback_saved_reg6=$saved_value
        if [ "$((rollback_reg5 & port_fid_upper_mask))" \
             -ne "$((rollback_saved_reg5 & port_fid_upper_mask))" ] || \
           [ "$((rollback_reg6 & port_fid_low_mask))" \
             -ne "$((rollback_saved_reg6 & port_fid_low_mask))" ] || \
           [ "$((rollback_reg6 & port_vlan_map_mask))" \
             -ne "$((rollback_saved_reg6 & port_vlan_map_mask))" ]; then
            rollback_failed=1
        fi
    done

    if [ "$rollback_failed" -eq 0 ]; then
        printf 'Port 10 isolation automatic rollback verified\n' >&2
    else
        printf 'Port 10 isolation automatic rollback verification FAILED\n' >&2
    fi
    exit "$rollback_rc"
}

if ! command -v mdio >/dev/null 2>&1; then
    printf 'mdio command is not installed\n' >&2
    exit 1
fi

if ! grep -q '^mdio_netlink ' "$modules_file" 2>/dev/null; then
    if [ "$mode" = check ] || [ "$mode" = plan ]; then
        printf 'mdio_netlink is not loaded; refusing modprobe in read-only check mode\n' >&2
        exit 1
    fi
    modprobe mdio_netlink
fi

while [ ! -e "$mdio_bus_path" ] && [ "$bus_wait_seconds" -gt 0 ]; do
    sleep 1
    bus_wait_seconds=$((bus_wait_seconds - 1))
done
if [ ! -e "$mdio_bus_path" ]; then
    printf 'MDIO bus did not appear: %s\n' "$mdio_bus" >&2
    exit 1
fi

read_register 0 3 SwitchID
switch_id=$read_value
if [ "$((switch_id & 0xfff0))" -ne "$((0x1900))" ]; then
    printf 'unexpected switch ID: %s (expected Marvell 88E6190)\n' \
        "$switch_id" >&2
    exit 1
fi

if [ "$isolation_action" -eq 1 ]; then
    read_register 9 0 Status
    port9_status_before=$read_value
    read_register 9 1 MACControl
    port9_mac_before=$read_value
    read_register 9 4 PortControl
    port9_control_before=$read_value
    if [ "$port9_status_before" != 0x0e09 ] || \
       [ "$port9_mac_before" != 0x20ce ] || \
       [ "$port9_control_before" != 0x007f ]; then
        printf 'CPU port 9 preflight mismatch: Status=%s MACControl=%s PortControl=%s\n' \
            "$port9_status_before" "$port9_mac_before" \
            "$port9_control_before" >&2
        exit 1
    fi

    read_register 10 0 Status
    isolation_p10_status=$read_value
    read_register 10 1 MACControl
    isolation_p10_mac=$read_value
    read_register 10 4 PortControl
    isolation_p10_control=$read_value
    read_register "$isolation_user_port" 0 Status
    isolation_user_status=$read_value
    read_register "$isolation_user_port" 4 PortControl
    isolation_user_control=$read_value
    if [ "$((isolation_p10_control & ~port_state_mask & 0xffff))" \
         -ne "$((0x007c))" ] || \
       [ "$((isolation_user_control & ~port_state_mask & 0xffff))" \
         -ne "$((0x007c))" ]; then
        printf 'isolation PortControl preflight mismatch: user=%s p10=%s\n' \
            "$isolation_user_control" "$isolation_p10_control" >&2
        exit 1
    fi

    if [ "$shared_action" -eq 1 ]; then
        if [ "$mode" = bootstrap ]; then
            verify_isolation_layout full-mesh
            wait_for_shared_linux_topology "$topology_wait_seconds"
            if [ "$((isolation_user_control & port_state_mask))" -ne 3 ]; then
                printf 'shared bootstrap requires external port %s forwarding\n' \
                    "$isolation_user_port" >&2
                exit 1
            fi

            shared_bootstrap_cmode=$((isolation_p10_status & cpu_cmode_mask))
            shared_bootstrap_mac=$((isolation_p10_mac & cpu_mac_mask))
            shared_bootstrap_link=$((isolation_p10_mac & cpu_mac_link_mask))
            if [ "$shared_bootstrap_cmode" -ne "$((cpu_cmode_1000basex))" ] && \
               [ "$shared_bootstrap_cmode" -ne "$((cpu_cmode_2500basex))" ]; then
                printf 'CPU port 10 unexpected bootstrap CMode=0x%x; refusing write\n' \
                    "$shared_bootstrap_cmode" >&2
                exit 1
            fi
            if [ "$shared_bootstrap_mac" -ne "$((cpu_mac_1g_full))" ] && \
               [ "$shared_bootstrap_mac" -ne "$((cpu_mac_unforced))" ]; then
                printf 'CPU port 10 unexpected bootstrap MAC value=0x%x; refusing write\n' \
                    "$shared_bootstrap_mac" >&2
                exit 1
            fi
            case "$shared_bootstrap_link" in
                0|16)
                    ;;
                *)
                    printf 'CPU port 10 unexpected bootstrap force-link field=0x%x; refusing write\n' \
                        "$shared_bootstrap_link" >&2
                    exit 1
                    ;;
            esac

            if [ "$shared_bootstrap_cmode" -eq "$((cpu_cmode_1000basex))" ] && \
               [ "$shared_bootstrap_mac" -eq "$((cpu_mac_1g_full))" ] && \
               [ "$shared_bootstrap_link" -eq 0 ] && \
               [ "$((isolation_p10_status & cpu_link_mask))" \
                 -eq "$((cpu_link_1g_full))" ] && \
               [ "$((isolation_p10_control & port_state_mask))" -eq 3 ]; then
                wait_for_linux_carrier enp7s0f1 "$link_wait_seconds"
                verify_port9_unchanged
                printf 'Port 10 shared bootstrap already complete; no write required\n'
                exit 0
            fi

            if { [ "$shared_bootstrap_cmode" \
                   -ne "$((cpu_cmode_1000basex))" ] || \
                 [ "$shared_bootstrap_mac" -ne "$((cpu_mac_1g_full))" ]; } && \
               [ "$((isolation_p10_status & cpu_link_bit))" -ne 0 ]; then
                printf 'CPU port 10 is link-up with non-target bootstrap L1 values; refusing write\n' >&2
                exit 1
            fi

            shared_bootstrap_saved_cmode=$shared_bootstrap_cmode
            shared_bootstrap_saved_mac=$shared_bootstrap_mac
            shared_bootstrap_saved_link=$shared_bootstrap_link
            shared_bootstrap_saved_control=$isolation_p10_control
            shared_bootstrap_transaction_active=1
            trap 'exit 130' HUP INT TERM
            trap 'rollback_shared_bootstrap_on_error $?' EXIT

            write_masked 10 4 "$port_state_mask" "$port_state_disabled" \
                PortControl-state 1
            write_masked 10 1 "$cpu_mac_link_mask" "$cpu_mac_force_down" \
                MACControl-link 1
            wait_for_link_down 10 5
            write_masked 10 1 "$cpu_mac_mask" "$cpu_mac_1g_full" \
                MACControl 1
            write_masked 10 0 "$cpu_cmode_mask" "$cpu_cmode_1000basex" \
                Status-CMode 0
            write_masked 10 1 "$cpu_mac_link_mask" 0 MACControl-link 1
            wait_for_1g_full_link 10 "$link_wait_seconds"
            wait_for_linux_carrier enp7s0f1 "$link_wait_seconds"
            write_masked 10 4 "$port_state_mask" 3 PortControl-state 1
            verify_isolation_layout full-mesh
            verify_port9_unchanged

            shared_bootstrap_transaction_active=0
            trap - EXIT HUP INT TERM
            printf 'Port 10 shared bootstrap complete: full-mesh, 1G/full, forwarding\n'
            exit 0
        fi

        if [ "$((isolation_p10_status & cpu_link_mask))" \
             -ne "$((cpu_link_1g_full))" ] || \
           [ "$((isolation_p10_mac & cpu_mac_mask))" \
             -ne "$((cpu_mac_1g_full))" ]; then
            printf 'CPU port 10 is not 1G/full in shared-L2 preflight: Status=%s MACControl=%s\n' \
                "$isolation_p10_status" "$isolation_p10_mac" >&2
            exit 1
        fi

        if [ "$mode" = plan ]; then
            printf 'Port 10 shared-L2 plan: external-port=%s all ports FID=0/full-mesh; Port 10 remains disabled until Linux bond validation\n' \
                "$isolation_user_port"
            for plan_port in 0 1 2 3 4 5 6 7 8 9 10; do
                read_port_fid_map "$plan_port"
                full_mesh_map "$plan_port"
                printf 'port=%s current-map=0x%03x current-FID=%s target-map=0x%03x target-FID=0\n' \
                    "$plan_port" "$fid_map_map" "$fid_map_fid" "$map_value"
            done
            printf 'activation-guard=br0->bond0(active-backup,all_slaves_active=0)->enp7s0f0+enp7s0f1\n'
            exit 0
        fi

        if [ "$mode" = check ]; then
            check_failed=0
            verify_isolation_layout full-mesh || check_failed=1
            wait_for_1g_full_link 10 0 || check_failed=1
            if [ "$((isolation_p10_control & port_state_mask))" -ne 3 ] || \
               [ "$((isolation_user_control & port_state_mask))" -ne 3 ]; then
                printf 'shared path is not forwarding: external=%s p10=%s\n' \
                    "$isolation_user_control" "$isolation_p10_control" >&2
                check_failed=1
            fi
            check_shared_linux_topology || check_failed=1
            verify_port9_unchanged || check_failed=1
            exit "$check_failed"
        fi

        case "$mode" in
            stage-cold)
                verify_isolation_layout full-mesh
                check_shared_linux_topology
                if [ "$((isolation_user_control & port_state_mask))" -ne 3 ] || \
                   [ "$((isolation_p10_control & port_state_mask))" -ne 3 ]; then
                    printf 'cold staging requires external port and Port 10 forwarding\n' >&2
                    exit 1
                fi
                shared_bootstrap_saved_cmode=$((isolation_p10_status & cpu_cmode_mask))
                shared_bootstrap_saved_mac=$((isolation_p10_mac & cpu_mac_mask))
                shared_bootstrap_saved_link=$((isolation_p10_mac & cpu_mac_link_mask))
                shared_bootstrap_saved_control=$isolation_p10_control
                shared_bootstrap_transaction_active=1
                trap 'exit 130' HUP INT TERM
                trap 'rollback_shared_bootstrap_on_error $?' EXIT

                write_masked 10 4 "$port_state_mask" "$port_state_disabled" \
                    PortControl-state 1
                write_masked 10 1 "$cpu_mac_link_mask" "$cpu_mac_force_down" \
                    MACControl-link 1
                wait_for_link_down 10 5
                write_masked 10 1 "$cpu_mac_mask" "$cpu_mac_unforced" \
                    MACControl 1
                write_masked 10 0 "$cpu_cmode_mask" "$cpu_cmode_2500basex" \
                    Status-CMode 0
                write_masked 10 1 "$cpu_mac_link_mask" 0 MACControl-link 1
                wait_for_link_down 10 5
                write_masked 10 4 "$port_state_mask" 3 PortControl-state 1
                verify_isolation_layout full-mesh
                verify_port9_unchanged

                shared_bootstrap_transaction_active=0
                trap - EXIT HUP INT TERM
                printf 'Port 10 shared cold staging complete: full-mesh, cold L1, forwarding\n'
                exit 0
                ;;
            prepare)
                check_port10_linux_unconfigured
                verify_isolation_layout isolated
                if [ "$((isolation_p10_control & port_state_mask))" -ne 3 ] || \
                   [ "$((isolation_user_control & port_state_mask))" -ne 3 ]; then
                    printf 'shared prepare requires forwarding isolated external port and Port 10\n' >&2
                    exit 1
                fi
                save_isolation_snapshot
                isolation_transaction_active=1
                trap 'exit 130' HUP INT TERM
                trap 'rollback_isolation_on_error $?' EXIT
                write_masked "$isolation_user_port" 4 "$port_state_mask" \
                    "$port_state_disabled" PortControl-state 1
                write_masked 10 4 "$port_state_mask" \
                    "$port_state_disabled" PortControl-state 1
                for isolation_port in 0 1 2 3 4 5 6 7 8 9 10; do
                    full_mesh_map "$isolation_port"
                    write_masked "$isolation_port" 6 "$port_vlan_map_mask" \
                        "$map_value" PortVLANMap 1
                done
                write_masked "$isolation_user_port" 4 "$port_state_mask" 3 \
                    PortControl-state 1
                verify_isolation_layout full-mesh
                read_register "$isolation_user_port" 4 PortControl
                test "$((read_value & port_state_mask))" -eq 3
                read_register 10 4 PortControl
                test "$((read_value & port_state_mask))" -eq 0
                shared_target_layout=full-mesh-p10-disabled
                ;;
            activate)
                verify_isolation_layout full-mesh
                check_shared_linux_topology
                if [ "$((isolation_user_control & port_state_mask))" -ne 3 ] || \
                   [ "$((isolation_p10_control & port_state_mask))" -ne 0 ]; then
                    printf 'shared activation requires external port forwarding and Port 10 disabled\n' >&2
                    exit 1
                fi
                save_isolation_snapshot
                isolation_transaction_active=1
                trap 'exit 130' HUP INT TERM
                trap 'rollback_isolation_on_error $?' EXIT
                write_masked 10 4 "$port_state_mask" 3 PortControl-state 1
                verify_isolation_layout full-mesh
                shared_target_layout=full-mesh-forwarding
                ;;
            deactivate)
                verify_isolation_layout full-mesh
                if [ "$((isolation_user_control & port_state_mask))" -ne 3 ]; then
                    printf 'shared deactivation requires external port forwarding\n' >&2
                    exit 1
                fi
                save_isolation_snapshot
                isolation_transaction_active=1
                trap 'exit 130' HUP INT TERM
                trap 'rollback_isolation_on_error $?' EXIT
                write_masked 10 4 "$port_state_mask" \
                    "$port_state_disabled" PortControl-state 1
                verify_isolation_layout full-mesh
                shared_target_layout=full-mesh-p10-disabled
                ;;
            restore)
                check_port10_linux_unconfigured
                verify_isolation_layout full-mesh
                if [ "$((isolation_user_control & port_state_mask))" -ne 3 ] || \
                   [ "$((isolation_p10_control & port_state_mask))" -ne 0 ]; then
                    printf 'isolated-layout restore requires external port forwarding and Port 10 disabled\n' >&2
                    exit 1
                fi
                save_isolation_snapshot
                isolation_transaction_active=1
                trap 'exit 130' HUP INT TERM
                trap 'rollback_isolation_on_error $?' EXIT
                write_masked "$isolation_user_port" 4 "$port_state_mask" \
                    "$port_state_disabled" PortControl-state 1
                for isolation_port in 0 1 2 3 4 5 6 7 8 9 10; do
                    isolated_map "$isolation_port" "$isolation_user_port"
                    write_masked "$isolation_port" 6 "$port_vlan_map_mask" \
                        "$map_value" PortVLANMap 1
                done
                write_masked 10 4 "$port_state_mask" 3 PortControl-state 1
                write_masked "$isolation_user_port" 4 "$port_state_mask" 3 \
                    PortControl-state 1
                verify_isolation_layout isolated
                shared_target_layout=isolated-forwarding
                ;;
        esac

        verify_port9_unchanged
        isolation_transaction_active=0
        trap - EXIT HUP INT TERM
        printf 'Port 10 shared-L2 %s complete: external-port=%s layout=%s\n' \
            "$requested_mode" "$isolation_user_port" "$shared_target_layout"
        exit 0
    fi

    if [ "$mode" = plan ]; then
        printf 'Port 10 isolation plan: user-port=%s domain-A=external-except-user+CPU9 domain-B=user+CPU10\n' \
            "$isolation_user_port"
        for plan_port in 0 1 2 3 4 5 6 7 8 9 10; do
            read_port_fid_map "$plan_port"
            isolated_map "$plan_port" "$isolation_user_port"
            plan_map=$map_value
            plan_fid=0
            printf 'port=%s current-map=0x%03x current-FID=%s target-map=0x%03x target-FID=%s\n' \
                "$plan_port" "$fid_map_map" "$fid_map_fid" \
                "$plan_map" "$plan_fid"
        done
        exit 0
    fi

    if [ "$mode" = check ]; then
        check_failed=0
        verify_isolation_layout isolated || check_failed=1
        wait_for_1g_full_link 10 0 || check_failed=1
        if [ "$((isolation_p10_control & port_state_mask))" -ne 3 ] || \
           [ "$((isolation_user_control & port_state_mask))" -ne 3 ]; then
            printf 'isolated path is not forwarding: user=%s p10=%s\n' \
                "$isolation_user_control" "$isolation_p10_control" >&2
            check_failed=1
        fi
        verify_port9_unchanged || check_failed=1
        exit "$check_failed"
    fi

    check_port10_linux_unconfigured

    case "$mode" in
        apply)
            verify_isolation_layout full-mesh
            if [ "$((isolation_p10_status & cpu_link_bit))" -ne 0 ]; then
                printf 'CPU port 10 is already link-up before isolation; refusing write\n' >&2
                exit 1
            fi
            if [ "$((isolation_user_status & cpu_link_bit))" -ne 0 ]; then
                if [ "$allow_active_user_port" -ne 1 ]; then
                    printf 'selected external port %s is link-up; refusing to remove an active Port 9 path\n' \
                        "$isolation_user_port" >&2
                    exit 1
                fi
                printf 'selected external port %s is link-up; explicit active-port transfer enabled\n' \
                    "$isolation_user_port" >&2
            fi
            if [ "$((isolation_p10_control & port_state_mask))" -ne 3 ] || \
               [ "$((isolation_user_control & port_state_mask))" -ne 3 ]; then
                printf 'prepare requires initial forwarding state on user and Port 10\n' >&2
                exit 1
            fi

            save_isolation_snapshot
            isolation_transaction_active=1
            trap 'exit 130' HUP INT TERM
            trap 'rollback_isolation_on_error $?' EXIT
            write_masked "$isolation_user_port" 4 "$port_state_mask" \
                "$port_state_disabled" PortControl-state 1
            write_masked 10 4 "$port_state_mask" "$port_state_disabled" \
                PortControl-state 1
            for isolation_port in 0 1 2 3 4 5 6 7 8 9 10; do
                isolated_map "$isolation_port" "$isolation_user_port"
                write_masked "$isolation_port" 6 "$port_vlan_map_mask" \
                    "$map_value" PortVLANMap 1
            done
            verify_isolation_layout isolated
            read_register "$isolation_user_port" 4 PortControl
            test "$((read_value & port_state_mask))" -eq 0
            read_register 10 4 PortControl
            test "$((read_value & port_state_mask))" -eq 0
            isolation_target_layout=isolated-disabled
            ;;
        activate)
            verify_isolation_layout isolated
            if [ "$((isolation_p10_status & cpu_link_mask))" \
                 -ne "$((cpu_link_1g_full))" ] || \
               [ "$((isolation_p10_mac & cpu_mac_mask))" \
                 -ne "$((cpu_mac_1g_full))" ]; then
                printf 'CPU port 10 is not 1G/full; refusing activation\n' >&2
                exit 1
            fi
            if [ "$((isolation_user_status & cpu_link_bit))" -ne 0 ]; then
                if [ "$allow_active_user_port" -ne 1 ]; then
                    printf 'selected external port %s became link-up before activation; refusing write\n' \
                        "$isolation_user_port" >&2
                    exit 1
                fi
                printf 'selected external port %s is link-up; explicit isolated-path activation enabled\n' \
                    "$isolation_user_port" >&2
            fi
            if [ "$((isolation_p10_control & port_state_mask))" -ne 0 ] || \
               [ "$((isolation_user_control & port_state_mask))" -ne 0 ]; then
                printf 'activation requires user and Port 10 disabled\n' >&2
                exit 1
            fi
            save_isolation_snapshot
            isolation_transaction_active=1
            trap 'exit 130' HUP INT TERM
            trap 'rollback_isolation_on_error $?' EXIT
            write_masked 10 4 "$port_state_mask" 3 PortControl-state 1
            write_masked "$isolation_user_port" 4 "$port_state_mask" 3 \
                PortControl-state 1
            verify_isolation_layout isolated
            isolation_target_layout=isolated-forwarding
            ;;
        deactivate)
            verify_isolation_layout isolated
            save_isolation_snapshot
            isolation_transaction_active=1
            trap 'exit 130' HUP INT TERM
            trap 'rollback_isolation_on_error $?' EXIT
            write_masked "$isolation_user_port" 4 "$port_state_mask" \
                "$port_state_disabled" PortControl-state 1
            write_masked 10 4 "$port_state_mask" "$port_state_disabled" \
                PortControl-state 1
            verify_isolation_layout isolated
            isolation_target_layout=isolated-disabled
            ;;
        restore)
            verify_isolation_layout isolated
            if [ "$((isolation_p10_status & cpu_link_bit))" -ne 0 ]; then
                printf 'CPU port 10 is link-up; run port10-restore before restoring full mesh\n' >&2
                exit 1
            fi
            if [ "$((isolation_p10_control & port_state_mask))" -ne 0 ] || \
               [ "$((isolation_user_control & port_state_mask))" -ne 0 ]; then
                printf 'full-mesh restore requires user and Port 10 disabled\n' >&2
                exit 1
            fi
            save_isolation_snapshot
            isolation_transaction_active=1
            trap 'exit 130' HUP INT TERM
            trap 'rollback_isolation_on_error $?' EXIT
            for isolation_port in 0 1 2 3 4 5 6 7 8 9 10; do
                full_mesh_map "$isolation_port"
                write_masked "$isolation_port" 6 "$port_vlan_map_mask" \
                    "$map_value" PortVLANMap 1
            done
            write_masked 10 4 "$port_state_mask" 3 PortControl-state 1
            write_masked "$isolation_user_port" 4 "$port_state_mask" 3 \
                PortControl-state 1
            verify_isolation_layout full-mesh
            isolation_target_layout=full-mesh
            ;;
    esac

    verify_port9_unchanged

    isolation_transaction_active=0
    trap - EXIT HUP INT TERM
    printf 'Port 10 isolation %s complete: user-port=%s layout=%s\n' \
        "$requested_mode" "$isolation_user_port" "$isolation_target_layout"
    exit 0
fi

if [ "$port10_action" -eq 1 ]; then
    read_register 9 0 Status
    port9_status_before=$read_value
    read_register 9 1 MACControl
    port9_mac_before=$read_value
    read_register 9 4 PortControl
    port9_control_before=$read_value
    if [ "$port9_status_before" != 0x0e09 ] || \
       [ "$port9_mac_before" != 0x20ce ] || \
       [ "$port9_control_before" != 0x007f ]; then
        printf 'CPU port 9 preflight mismatch: Status=%s MACControl=%s PortControl=%s\n' \
            "$port9_status_before" "$port9_mac_before" \
            "$port9_control_before" >&2
        exit 1
    fi

    read_register 10 0 Status
    port10_status_before=$read_value
    read_register 10 1 MACControl
    port10_mac_before=$read_value
    read_register 10 4 PortControl
    port10_control_before=$read_value
    read_register "$isolation_user_port" 4 PortControl
    port10_user_control_before=$read_value
    if [ "$((port10_control_before & ~port_state_mask & 0xffff))" \
         -ne "$((0x007c))" ] || \
       [ "$((port10_user_control_before & ~port_state_mask & 0xffff))" \
         -ne "$((0x007c))" ]; then
        printf 'Port 10 isolated control preflight mismatch: user=%s p10=%s\n' \
            "$port10_user_control_before" "$port10_control_before" >&2
        exit 1
    fi
    verify_isolation_layout isolated

    port10_cmode_before=$((port10_status_before & cpu_cmode_mask))
    port10_mac_masked_before=$((port10_mac_before & cpu_mac_mask))
    port10_link_control_before=$((port10_mac_before & cpu_mac_link_mask))

    if [ "$mode" = check ]; then
        check_failed=0
        check_masked 10 0 "$cpu_cmode_mask" "$cpu_cmode_1000basex" \
            Status-CMode || check_failed=1
        check_masked 10 1 "$cpu_mac_mask" "$cpu_mac_1g_full" \
            MACControl || check_failed=1
        wait_for_1g_full_link 10 "$link_wait_seconds" || check_failed=1
        verify_port9_unchanged || check_failed=1
        exit "$check_failed"
    fi

    check_port10_linux_unconfigured

    if [ "$port10_cmode_before" -ne "$((cpu_cmode_1000basex))" ] && \
       [ "$port10_cmode_before" -ne "$((cpu_cmode_2500basex))" ]; then
        printf 'CPU port 10 unexpected CMode=0x%x; refusing write\n' \
            "$port10_cmode_before" >&2
        exit 1
    fi
    if [ "$port10_mac_masked_before" -ne "$((cpu_mac_1g_full))" ] && \
       [ "$port10_mac_masked_before" -ne "$((cpu_mac_unforced))" ]; then
        printf 'CPU port 10 unexpected MAC Control masked value=0x%x; refusing write\n' \
            "$port10_mac_masked_before" >&2
        exit 1
    fi
    case "$port10_link_control_before" in
        0|16)
            ;;
        *)
            printf 'CPU port 10 unexpected force-link field=0x%x; refusing write\n' \
                "$port10_link_control_before" >&2
            exit 1
            ;;
    esac

    if [ "$mode" = apply ]; then
        port10_target_cmode=$cpu_cmode_1000basex
        port10_target_mac=$cpu_mac_1g_full
        if [ "$((port10_control_before & port_state_mask))" -ne 0 ] || \
           [ "$((port10_user_control_before & port_state_mask))" -ne 0 ]; then
            printf 'Port 10 L1 apply requires prepared isolation with user and Port 10 disabled\n' >&2
            exit 1
        fi
        if { [ "$port10_cmode_before" -ne "$((cpu_cmode_1000basex))" ] || \
             [ "$port10_mac_masked_before" -ne "$((cpu_mac_1g_full))" ]; } && \
           [ "$((port10_status_before & cpu_link_bit))" -ne 0 ]; then
            printf 'CPU port 10 is link-up before reconfiguration; refusing write\n' >&2
            exit 1
        fi
    else
        port10_target_cmode=$cpu_cmode_2500basex
        port10_target_mac=$cpu_mac_unforced
        if [ "$((port10_control_before & port_state_mask))" -ne 0 ] || \
           [ "$((port10_user_control_before & port_state_mask))" -ne 0 ]; then
            printf 'Port 10 L1 restore requires deactivated isolation\n' >&2
            exit 1
        fi
    fi

    port10_saved_cmode=$port10_cmode_before
    port10_saved_mac=$port10_mac_masked_before
    port10_saved_link=$port10_link_control_before
    port10_transaction_active=1
    trap 'exit 130' HUP INT TERM
    trap 'rollback_port10_on_error $?' EXIT

    # Upstream mv88e6xxx_port_setup_mac() forces link down before changing
    # speed/duplex/pause or interface mode, then restores the link state.
    write_masked 10 1 "$cpu_mac_link_mask" "$cpu_mac_force_down" \
        MACControl-link 1
    wait_for_link_down 10 5
    write_masked 10 1 "$cpu_mac_mask" "$port10_target_mac" \
        MACControl 1
    write_masked 10 0 "$cpu_cmode_mask" "$port10_target_cmode" \
        Status-CMode 0
    write_masked 10 1 "$cpu_mac_link_mask" 0 MACControl-link 1

    if [ "$mode" = apply ]; then
        wait_for_1g_full_link 10 "$link_wait_seconds"
    else
        wait_for_link_down 10 5
    fi

    read_register 10 4 PortControl
    if [ "$read_value" != "$port10_control_before" ]; then
        printf 'CPU port 10 PortControl changed unexpectedly: before=%s after=%s\n' \
            "$port10_control_before" "$read_value" >&2
        exit 1
    fi
    verify_port9_unchanged

    port10_transaction_active=0
    trap - EXIT HUP INT TERM
    printf 'CPU port 10 %s complete; PortControl remained %s\n' \
        "$requested_mode" "$port10_control_before"
    exit 0
fi

# Default CPU port 9 service path. Refuse to modify its MAC/CMode while the
# established link is up; normal idempotent apply remains non-disruptive.
read_register 9 0 Status
cpu_status_before=$read_value
read_register 9 1 MACControl
cpu_mac_before=$read_value
cpu_status_target=$(printf '0x%04x' \
    "$(((cpu_status_before & ~cpu_cmode_mask) | cpu_cmode_1000basex))")
cpu_mac_target=$(printf '0x%04x' \
    "$(((cpu_mac_before & ~cpu_mac_mask) | cpu_mac_1g_full))")

check_failed=0
if [ "$mode" = check ]; then
    check_masked 9 0 "$cpu_cmode_mask" "$cpu_cmode_1000basex" \
        Status-CMode || check_failed=1
    check_masked 9 1 "$cpu_mac_mask" "$cpu_mac_1g_full" \
        MACControl || check_failed=1
else
    if { [ "$cpu_status_before" != "$cpu_status_target" ] || \
         [ "$cpu_mac_before" != "$cpu_mac_target" ]; } && \
       [ "$((cpu_status_before & cpu_link_bit))" -ne 0 ]; then
        printf 'CPU port 9 is link-up with unexpected MAC/CMode; refusing live modification\n' >&2
        exit 1
    fi
    write_masked 9 1 "$cpu_mac_mask" "$cpu_mac_1g_full" MACControl 1
    write_masked 9 0 "$cpu_cmode_mask" "$cpu_cmode_1000basex" Status-CMode 0
fi

wait_for_1g_full_link 9 "$link_wait_seconds" || check_failed=1

for port_number in $switch_ports; do
    read_register "$port_number" 4 PortControl
    port_control_old=$read_value
    port_control_new=$(printf '0x%04x' "$((port_control_old | flood_mask))")
    if [ "$mode" = check ]; then
        if [ "$port_control_old" != "$port_control_new" ]; then
            printf 'port=%s PortControl=%s missing-mask=0x000c\n' \
                "$port_number" "$port_control_old" >&2
            check_failed=1
        else
            printf 'port=%s PortControl=%s ok\n' \
                "$port_number" "$port_control_old"
        fi
    else
        write_masked "$port_number" 4 "$flood_mask" "$flood_mask" \
            PortControl 1
    fi
done

exit "$check_failed"
