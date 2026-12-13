#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# build-local.sh - build an ISO on your own machine
#
# Runs the engine (build-iso.sh) inside the official build container with
# podman or docker, so nothing is installed on your system. Your checkout is
# copied first and stays clean; the ISO lands in ./output.
#
#   ./build-iso/build-local.sh kde
#   ./build-iso/build-local.sh kde latest
#   ./build-iso/build-local.sh -m testing -b testing kde
#
# Usage: build-local.sh [options] <edition> [kernel]
#   kernel: big-lts (default, the long-term series) | big (the current series) |
#           big<series> (big73) | lts | latest | oldlts
#   -m <branch>   Manjaro branch: stable (default) | testing | unstable
#   -b <branch>   BigLinux branch: stable (default) | testing
#   -c <branch>   BigCommunity branch: stable (default) | testing
#   -t            add [community-testing] above the BigLinux repositories (biglinux)
#   -d <driver>   video driver: big (default, mesa-big) | manjaro (Manjaro's mesa)
#   -s            boot through the signed Secure Boot loader (the default for a
#                 Big kernel)
#   -u            boot through the unsigned GRUB of manjaro-tools instead
#   -l <dir>      packages built here (makepkg's output in DIR) above every
#                 repository; the ISO name carries _LOCAL, a test build only
#   -o <dir>      output directory (default: ./output)
#   -i <image>    container image (default depends on the distribution)
#
set -euo pipefail

scriptDir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
profilesRoot=$(cd "$scriptDir/.." && pwd)

die() { printf 'build-local.sh: error: %s\n' "$*" >&2; exit 1; }

# --help is the header comment above, uncommented. Read as "from line 2 to the
# first line that is not a comment", not as a hard-coded line range: editing
# the header would silently truncate the help text.
usage() {
    sed -n '2,/^[^#]/{ /^[^#]/d; s/^# \{0,1\}//p; }' "${BASH_SOURCE[0]}"
    exit "${1:-0}"
}

manjaroBranch=stable biglinuxBranch=stable communityBranch=stable communityTesting=false mesa=big unsigned=false
outputDir="$PWD/output" image="" localRepo="" localRequested=false
while getopts 'm:b:c:td:sul:o:i:h' opt; do
    case "$opt" in
        m) manjaroBranch=$OPTARG ;;
        b) biglinuxBranch=$OPTARG ;;
        c) communityBranch=$OPTARG ;;
        t) communityTesting=true ;;
        d) mesa=$OPTARG ;;
        s) unsigned=false ;;
        u) unsigned=true ;;
        l) localRepo=$OPTARG localRequested=true ;;
        o) outputDir=$OPTARG ;;
        i) image=$OPTARG ;;
        h) usage ;;
        *) usage 1 ;;
    esac
done
shift $((OPTIND - 1))
edition="${1:-}"
kernel="${2:-big-lts}"
# The signed loader starts only a Big kernel.
secureboot=false
if [[ $unsigned == false && $kernel == big* ]]; then
    secureboot=true
fi
[[ -n "$edition" ]] || usage 1

# Same detection the engine does, to pick the default container image.
#
# The registry is spelled out. A short name is resolved through podman's
# unqualified-search-registries, and a host without a containers-registries.conf
# has none: podman then refuses the name outright ("did not resolve to an alias")
# instead of trying Docker Hub. Docker would have assumed Docker Hub, so this
# failed on podman only.
if [[ -d "$profilesRoot/bigcommunity" ]]; then
    distroname=bigcommunity
    image="${image:-docker.io/talesam/community-build:latest}"
else
    distroname=biglinux
    image="${image:-docker.io/xivastudio/biglinux_build_package:latest}"
fi

# Docker first: its daemon runs as root. Rootless podman cannot mount devtmpfs
# in the chroots buildiso creates, so it is used only as root.
if command -v docker &>/dev/null; then
    engine=docker
elif command -v podman &>/dev/null; then
    ((EUID == 0)) || die "podman must run as root to build an ISO: use sudo, or install docker"
    engine=podman
else
    die "neither podman nor docker found"
fi

mkdir -p "$outputDir"
outputDir=$(cd "$outputDir" && pwd)

# The engine reads the directory and writes nothing to it.
localArguments=()
if [[ "$localRequested" == true ]]; then
    [[ -d "$localRepo" ]] || die "no such directory: '$localRepo'"
    localRepo=$(cd "$localRepo" && pwd)
    found=false
    for file in "$localRepo"/*.pkg.tar*; do
        if [[ -f "$file" && "$file" != *.sig ]]; then
            found=true
            break
        fi
    done
    [[ "$found" == true ]] || die "no package in $localRepo"
    localArguments=(-v "$localRepo:/build/local-repo:ro" -e LOCAL_REPO=/build/local-repo)
fi

# Work on a copy: the engine edits the profile files in place.
#
# The copy must land OUTSIDE the checkout. With the default output directory
# ($PWD/output, i.e. inside the checkout) a copy under it would be a copy of
# the checkout into itself, which cp refuses -- "cannot copy a directory into
# itself" -- aborting the documented `./build-iso/build-local.sh kde`.
#
# Next to the checkout rather than in /tmp: /tmp is RAM-backed on many systems
# and the profiles are large. If the parent is not writable (the checkout sits
# in a read-only mount), fall back to TMPDIR.
copyParent=$(cd "$profilesRoot/.." && pwd)
[[ -w "$copyParent" ]] || copyParent="${TMPDIR:-/tmp}"
tmpDir=$(mktemp -d "$copyParent/.build-iso-local.XXXXXX")
# The engine stages files into the copy as root, which this user cannot delete:
# the container's root removes what is left, an interrupted build included.
container=build-iso-local-$$
remove_copy() {
    # An interrupted client can leave the build running: it goes first. After a
    # normal end there is no such container, which rm reports as a failure.
    "$engine" rm -f "$container" &>/dev/null || true
    rm -rf "$tmpDir" 2>/dev/null && return
    "$engine" run --rm --user 0:0 -v "$tmpDir:/copy" "$image" rm -rf /copy/iso-profiles
    rm -rf "$tmpDir"
}
trap remove_copy EXIT
echo "==> Copying the checkout to $tmpDir (your clone stays clean)"
# Without the output directory: it holds every ISO built so far, gigabytes the
# engine never reads. The overlays are installed with the copy's modes, so it
# gets those of a checkout made under umask 022 whatever the caller's umask and
# the clone's: git records only the executable bit.
mkdir "$tmpDir/iso-profiles"
tar -C "$profilesRoot" --exclude=./output --exclude="./${outputDir#"$profilesRoot"/}" -cf - . |
    tar -C "$tmpDir/iso-profiles" -xf -
chmod -R go=u,go-w "$tmpDir/iso-profiles"

echo "==> Building $distroname/$edition (kernel=$kernel mesa=$mesa secureboot=$secureboot) with $engine using $image"
echo "==> The first build downloads a lot; expect 1-2 hours in total."
# --user 0:0 because both build images declare USER builduser, and the engine
# needs root: it patches manjaro-tools under /usr/lib and chroots into the
# images it builds. Without it the build stops at the engine's first check,
# after pulling the whole image. The GitHub workflow gets root from the
# container job, and gitrepo passes the same flag.
#
# The work and cache directories are anonymous volumes, as in gitrepo: buildiso
# stacks overlay mounts there, and the container's own overlay root cannot be
# an overlay upperdir. --rm removes the volumes with the container.
#
# --cpu-shares 2 is cgroup cpu.weight 1: the build keeps every idle core and
# yields them to whatever the person is using.
"$engine" run --rm --name "$container" --privileged --user 0:0 --cpu-shares 2 \
    --mount type=volume,destination=/var/lib/manjaro-tools/buildiso \
    --mount type=volume,destination=/var/cache/manjaro-tools/iso \
    -v "$tmpDir/iso-profiles:/build/iso-profiles" \
    -v "$outputDir:/build/output" \
    "${localArguments[@]}" \
    -e EDITION="$edition" \
    -e KERNEL="$kernel" \
    -e MANJARO_BRANCH="$manjaroBranch" \
    -e BIGLINUX_BRANCH="$biglinuxBranch" \
    -e BIGCOMMUNITY_BRANCH="$communityBranch" \
    -e COMMUNITY_TESTING="$communityTesting" \
    -e MESA="$mesa" \
    -e SECUREBOOT="$secureboot" \
    -e WORK_PATH=/build/output \
    "$image" \
    bash /build/iso-profiles/build-iso/build-iso.sh

echo "==> Done. ISO in $outputDir:"
ls -lh "$outputDir"/*.iso
