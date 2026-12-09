#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Installs packages from the ISO's own repositories into a running live VM and
# prints their versions before and after, so a package published after the
# ISO was built is tried in that ISO without building a new one.
#
# DOMAIN is a running domain of the system libvirt (qemu:///system) booted
# from the live ISO, with a qemu-guest-agent channel. Commands run as root
# through guest-exec. A guest that did not boot from live media is refused:
# the changes would persist on its disk.
#
# The live session's pacman keyring stays empty while big-keyring-livecd.service
# is not enabled there, so it is initialized and populated first. pacman -Sy
# installs only the named packages: a program that fails to start afterwards
# may need a library newer than the ISO's, so confirm a failure with
# pacman -Syu or a new ISO before blaming the package.
set -euo pipefail

usage() {
    echo 'Usage: live-update-smoke.sh DOMAIN PACKAGE...' >&2
    exit 2
}
fail() {
    echo "live-update-smoke.sh: $*" >&2
    exit 1
}
(($# >= 2)) || usage
domain=$1
shift
for package in "$@"; do
    [[ $package =~ ^[a-z0-9@_+][a-z0-9@._+-]*$ ]] || {
        echo "live-update-smoke.sh: not a package name: $package" >&2
        exit 2
    }
done
for tool in virsh jq base64; do
    command -v "$tool" >/dev/null || fail "$tool is missing"
done
connect=(--connect qemu:///system)
state=$(LC_ALL=C virsh "${connect[@]}" domstate --domain "$domain") || exit 1
[[ $state == running ]] || fail "$domain is $state, not running"

agent() {
    virsh "${connect[@]}" qemu-agent-command --domain "$domain" --cmd "$1"
}

# Runs one shell command in the guest; prints its output and returns its
# status, or 125 when the agent could not run or follow it. The install can
# take long on a slow mirror, so the bound is generous.
guest() {
    local reply pid status deadline=$((SECONDS + 1800))
    if ! reply=$(agent "$(jq -nc --arg script "$1" \
        '{execute: "guest-exec", arguments: {path: "/bin/sh", arg: ["-c", $script], "capture-output": true}}')") ||
        ! pid=$(jq -er '.return.pid' <<<"$reply"); then
        echo "live-update-smoke.sh: the guest agent of $domain did not start the command" >&2
        return 125
    fi
    while :; do
        status=$(agent "$(jq -nc --argjson pid "$pid" '{execute: "guest-exec-status", arguments: {pid: $pid}}')") || {
            echo "live-update-smoke.sh: lost the guest agent of $domain while guest PID $pid ran" >&2
            return 125
        }
        [[ $(jq -r '.return.exited' <<<"$status") == true ]] && break
        ((SECONDS < deadline)) || {
            echo "live-update-smoke.sh: guest PID $pid in $domain still runs after 30 minutes; it was left running" >&2
            return 125
        }
        sleep 0.5
    done
    jq -r '.return["out-data"] // "", .return["err-data"] // ""' <<<"$status" | base64 -d
    local code signal
    code=$(jq -r '.return.exitcode // empty' <<<"$status")
    [[ -n $code ]] && return "$code"
    signal=$(jq -r '.return.signal // "unknown"' <<<"$status")
    echo "live-update-smoke.sh: guest PID $pid in $domain ended by signal $signal" >&2
    return 125
}

# Retries the command after it every 3 seconds for up to $1 seconds.
wait_for() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        ((SECONDS < deadline)) || return 1
        sleep 3
    done
}

wait_for 300 agent '{"execute":"guest-ping"}' >/dev/null 2>&1 || fail "no guest agent in $domain after 300 s"
status=0
boot=$(guest 'grep -q "misobasedir=" /proc/cmdline && cat /proc/sys/kernel/random/boot_id') || status=$?
((status != 125)) || exit 1
((status == 0)) || fail "$domain did not boot from live media; nothing was changed"
[[ $boot =~ ^[0-9a-f-]{36}$ ]] || fail "$domain gave no boot id"
wait_for 300 guest 'ip -4 route show default | grep -q .' >/dev/null || fail "$domain has no network after 300 s"

printf -v packages ' %q' "$@"
# Each guest step runs only in the boot checked above, since the guest can
# restart into its disk while this waits, and logs to its own file.
step="[ \"\$(cat /proc/sys/kernel/random/boot_id)\" = $boot ] || { echo 'the guest restarted after the live media check' >&2; exit 1; };"
step+=" log=\$(mktemp) || exit 1; trap 'rm -f \"\$log\"' EXIT;"
guest "$step { pacman-key --init && pacman-key --populate; } >\"\$log\" 2>&1 || { cat \"\$log\"; exit 1; }"
echo "before:"
guest "for p in$packages; do pacman -Q -- \"\$p\" 2>/dev/null || echo \"\$p not installed\"; done"
guest "$step pacman -Sy --noconfirm --$packages >\"\$log\" 2>&1 || { cat \"\$log\"; exit 1; }"
echo "after:"
guest "pacman -Q --$packages"
