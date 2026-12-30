#!/bin/sh
#
# Read-only CE100S G2 state collector.
# No interface, MDIO, MII, I2C, or GPIO writes are performed.

set -u

section()
{
    printf '\n[%s]\n' "$1"
}

run_if_present()
{
    command_name=$1
    shift
    if command -v "$command_name" >/dev/null 2>&1; then
        "$command_name" "$@"
    else
        printf 'not installed: %s\n' "$command_name"
    fi
}

section "timestamp"
date --iso-8601=seconds

section "kernel"
uname -a

section "links"
run_if_present ip -br link

section "addresses"
run_if_present ip -br addr

section "routes"
run_if_present ip route

section "bridge"
run_if_present bridge link

section "PCI Ethernet devices"
if command -v lspci >/dev/null 2>&1; then
    lspci -nnk | sed -n '/Ethernet controller/,+3p'
else
    printf 'not installed: lspci\n'
fi

for interface_name in enp5s0 enp6s0 enp7s0f0 enp7s0f1; do
    if [ -d "/sys/class/net/$interface_name" ]; then
        section "ethtool $interface_name"
        if command -v ethtool >/dev/null 2>&1; then
            ethtool "$interface_name" 2>&1
            ethtool -i "$interface_name" 2>&1
        else
            printf 'not installed: ethtool\n'
        fi
    fi
done

section "modules"
if command -v lsmod >/dev/null 2>&1; then
    lsmod | grep -E '^(igb|ixgbe|mdio_netlink|dsa|mv88e6xxx)[[:space:]]' || true
fi

section "MDIO buses"
if [ -d /sys/class/mdio_bus ]; then
    find /sys/class/mdio_bus -mindepth 1 -maxdepth 1 -printf '%f\n'
else
    printf 'no /sys/class/mdio_bus\n'
fi

if [ "$(id -u)" -ne 0 ]; then
    section "privileged reads skipped"
    printf 'Run with sudo to add switch, MII, and CPLD readbacks.\n'
    exit 0
fi

mdio_bus=ixgbe-mdio-0000:07:00.0
if command -v mdio >/dev/null 2>&1 &&
   [ -e "/sys/class/mdio_bus/$mdio_bus" ]; then
    section "Marvell switch direct reads"
    printf 'switch port0 reg3: '
    mdio "$mdio_bus" phy 0 raw 3 2>&1 || true
    port_number=0
    while [ "$port_number" -le 10 ]; do
        printf 'port=%02d reg0=' "$port_number"
        mdio "$mdio_bus" phy "$port_number" raw 0 2>&1 || true
        printf 'port=%02d reg4=' "$port_number"
        mdio "$mdio_bus" phy "$port_number" raw 4 2>&1 || true
        port_number=$((port_number + 1))
    done
fi

mii_read_command=${CE100S_MII_READ:-mii_read}
if command -v "$mii_read_command" >/dev/null 2>&1; then
    for interface_name in enp5s0 enp6s0; do
        if [ -d "/sys/class/net/$interface_name" ]; then
            section "MII $interface_name"
            for register_number in 0 1 2 3 4 5 9 10 16 17; do
                "$mii_read_command" "$interface_name" "$register_number" 2>&1 || true
            done
        fi
    done
else
    section "MII reads skipped"
    printf '%s not found; install it first or set CE100S_MII_READ.\n' \
        "$mii_read_command"
fi

if command -v i2cget >/dev/null 2>&1 &&
   [ -e /dev/i2c-1 ]; then
    section "Lanner CPLD SMBus word reads"
    for cpld_command in 0x01 0x02 0x03 0x04 0x05 0x06 0x0f 0x10 0x12 0x20 0x30; do
        printf 'command=%s value=' "$cpld_command"
        i2cget -y 1 0x37 "$cpld_command" w 2>&1 || true
    done
fi
