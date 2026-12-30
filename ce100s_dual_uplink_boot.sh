#!/bin/sh
# Idempotent boot transaction for the CE100S G2 shared-L2 dual uplink.

set -eu

mode=${1:-start}
switch_command=${CE100S_SWITCH_COMMAND:-/usr/local/sbin/ce100s-switch-init}
nm_command=${CE100S_NM_COMMAND:-/usr/local/sbin/ce100s-dual-uplink-nm}
transaction_active=0

safe_on_error()
{
    operation_rc=$1
    trap - EXIT HUP INT TERM
    if [ "$operation_rc" -eq 0 ] || [ "$transaction_active" -eq 0 ]; then
        return
    fi

    set +e
    printf 'dual-uplink boot verification failed; disabling switch Port 10\n' >&2
    if "$switch_command" port10-shared-deactivate; then
        printf 'dual-uplink safe state verified: full-mesh with Port 10 disabled\n' >&2
    else
        printf 'dual-uplink safe-state transition FAILED\n' >&2
    fi
    exit "$operation_rc"
}

case "$mode" in
    start)
        "$switch_command" port10-shared-bootstrap
        transaction_active=1
        trap 'exit 130' HUP INT TERM
        trap 'safe_on_error $?' EXIT
        "$nm_command" check
        "$switch_command" port10-shared-check
        transaction_active=0
        trap - EXIT HUP INT TERM
        printf 'CE100S dual uplink boot transaction complete\n'
        ;;
    check)
        "$nm_command" check
        "$switch_command" port10-shared-check
        printf 'CE100S dual uplink boot check complete\n'
        ;;
    safe)
        "$switch_command" port10-shared-deactivate
        printf 'CE100S dual uplink safe state complete: Port 10 disabled\n'
        ;;
    *)
        printf 'usage: %s [start|check|safe]\n' "$0" >&2
        exit 2
        ;;
esac
