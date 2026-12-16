#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# build-iso.sh - ISO build engine for BigLinux and BigCommunity
#
# Lives inside iso-profiles so the profiles and the code that interprets them
# (KERNEL placeholders, labels, overlays) always change together. It builds
# from the checkout it is part of: clone iso-profiles, run this script inside
# the build container, take the ISO from the output directory. The profile
# files are edited in place, so build from a disposable clone.
#
# Quickstart (as root, inside the build container):
#
#   bash build-iso/build-iso.sh kde
#
# Everything else has a sane default, declared in the inputs section below.
# Outside the container, use build-iso/build-local.sh instead. The variable
# table, the stage walkthrough and the troubleshooting notes are in
# build-iso/README.md; main() at the bottom is the order things happen in.
#
# bigcommunity support follows the previous generators (talesam/build-iso and
# gitrepo) but still needs a real community build to be validated.
#
# Single quotes are load-bearing here: a `$arch` in a pacman.conf Server line and
# a `$1` in a generated sed program are read by pacman and manjaro-tools, not by
# this shell, so shellcheck's "did you mean double quotes?" is wrong throughout.
# shellcheck disable=SC2016
set -euo pipefail

scriptDir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Written by one stage and read by a later one. Declared here because bash gives
# no other signal that main()'s stage order is load-bearing: move collect_output
# above run_build and the failure is an empty file name, not an error.
KERNEL_NAME=""    # set by resolve_kernel; read by configure_profile, run_build, collect_output
KERNEL_META=""    # set by resolve_kernel for big and big-lts; read by select_kernel_packages
ISO_BASENAME=""   # set by collect_output; read by main's closing message

msg() { printf '\n==> %s\n' "$*"; }
die() { printf 'build-iso.sh: error: %s\n' "$*" >&2; exit 1; }

# Assert that a pattern is NOT in a set of files.
#
# `! grep -q ...` cannot do this: POSIX says errexit is ignored for a pipeline
# starting with `!`, so a failed negative assertion is silently skipped and the
# build carries on. Written as an if/die, the failure actually stops the build.
assert_absent() {
    local pattern="$1"
    shift
    if grep -q "$pattern" "$@"; then
        die "unexpected '$pattern' still present in: $*"
    fi
}

# Assert that a pattern IS in a file, right after the sed that should have put
# it there. A bare `grep -q` does stop the build under errexit, but it stops it
# with exit code 1 and no message, an hour in; this names the pattern and the
# file that disagree.
assert_present() {
    local pattern="$1"
    shift
    grep -q "$pattern" "$@" || die "expected '$pattern' in: $*"
}

# `$arch` is pacman's variable, not ours: the format string stays single-quoted and
# the caller passes the URL without it.
# A repository whose Server is the full URL given (with pacman's $arch).
server_section() {
    local config_file="$1" name="$2" url="$3"
    printf '[%s]\nSigLevel = PackageRequired\nServer = %s\n\n' \
        "$name" "$url" >>"$config_file"
}

# A BigLinux or BigCommunity repository, written the way Arch and Manjaro write
# theirs: the same line for every section, `$repo` being the section name, so
# each repository is served at https://<host>/<section>/<arch>.
repo_section() {
    local config_file="$1" name="$2" host="$3"
    server_section "$config_file" "$name" "https://$host/\$repo/\$arch"
}

BIGLINUX_DEFAULT_HOST="packages.biglinux.com.br"

# [biglinux-priority] holds the BigLinux builds of packages Manjaro also has, and
# [biglinux-local] the packages built on this machine. pacman takes a package from
# the first section that has it, so both sit above Manjaro's [core], local first;
# appended after it, they would never win.
sections_above_core() {
    local config_file="$1" section
    section="$(mktemp)"
    # Optional: makepkg signs nothing unless asked. Every published repository
    # keeps PackageRequired.
    if [[ -n "${LOCAL_REPO:-}" ]]; then
        printf '[biglinux-local]\nSigLevel = Optional\nServer = file://%s\n\n' \
            "$LOCAL_REPO_STAGE" >>"$section"
    fi
    repo_section "$section" biglinux-priority "$BIGLINUX_REPO_HOST"
    if grep -q '^\[core\]' "$config_file"; then
        awk -v block="$section" '
            !done && /^\[core\]/ { while ((getline line < block) > 0) print line; done = 1 }
            { print }' "$config_file" >"$config_file.new"
        mv "$config_file.new" "$config_file"
    else
        cat "$section" >>"$config_file"
    fi
    rm -f "$section"
}

# The container reads this file; mkchroot replaces it in the chroots with the
# single BUILD_MIRROR Server. Writing BUILD_MIRROR here too gives the whole
# build one package source. `$repo` and `$arch` are pacman's variables.
write_build_mirrorlist() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    install -dm755 "$(dirname "$mirrorlist")"
    printf '## Written by build-iso.sh: the build mirror, so that the container\n## and the ISO chroots resolve packages from the same source.\nServer = %s/%s/$repo/$arch\n' \
        "$BUILD_MIRROR" "$MANJARO_BRANCH" >"$mirrorlist"
}

#--- inputs -------------------------------------------------------------------

# Every input, with its default. Reading these into globals is a function rather
# than top-level code so that `source build-iso.sh` has no effect and the tests
# can call the stages instead of matching this file's text.
read_inputs() {
    # First, as before, so that an unreadable checkout is reported ahead of a
    # missing edition.
    #
    # The profiles are this checkout unless PROFILES_ROOT points elsewhere -- the
    # engine still runs from here. That split exists for gitrepo, which builds
    # bigcommunity profiles before big-comm ships this directory of its own.
    PROFILES_ROOT="${PROFILES_ROOT:-$(cd "$scriptDir/.." && pwd)}"

    EDITION="${EDITION:-${1:-}}"
    [[ -n "$EDITION" ]] || die "no edition given (e.g.: bash build-iso/build-iso.sh kde)"

    # A selector; resolve_kernel turns it into linux612 or linux-big72.
    KERNEL="${KERNEL:-big-lts}"
    # The video driver: big is mesa-big, from the BigLinux repositories;
    # manjaro keeps the profile's Manjaro mesa.
    MESA="${MESA:-big}"
    # true: the ISO boots through big-secureboot-live's signed chain, which
    # starts only a kernel signed with the BigLinux key, so a Big one.
    SECUREBOOT="${SECUREBOOT:-false}"
    MANJARO_BRANCH="${MANJARO_BRANCH:-stable}"
    # testing is inserted above stable, not instead of it.
    BIGLINUX_BRANCH="${BIGLINUX_BRANCH:-stable}"
    BIGCOMMUNITY_BRANCH="${BIGCOMMUNITY_BRANCH:-stable}"
    # biglinux only: [community-testing] above the BigLinux repositories, in the
    # build and in the installed system. Testing alone, without community-stable
    # or community-extra -- community-keyring is published in testing for this.
    COMMUNITY_TESTING="${COMMUNITY_TESTING:-false}"
    # A directory of packages built on this machine, put above every repository.
    # The ISO name carries _LOCAL: what it holds was never published.
    LOCAL_REPO="${LOCAL_REPO:-}"
    RELEASE_TAG="${RELEASE_TAG:-$(date +%Y-%m-%d)}"
    WORK_PATH="${WORK_PATH:-$PROFILES_ROOT/output}"

    # mkchroot replaces the mirrorlist Include with this one Server, so it decides the
    # whole Manjaro package set. Unset, manjaro-tools picks mirror.easyname.at, which
    # lags behind stable.
    #
    # manjaro-tools appends `/$branch/$repo/$arch` to this value, so a trailing
    # slash produces `repo//stable/core/...`. Behind a CDN that empty path segment
    # is a cache key of its own, holding a copy of core.db nothing refreshes: the
    # build resolves package versions that were current weeks ago and then 404s
    # fetching them, an hour in. Normalised here so no caller can reintroduce it.
    BUILD_MIRROR="${BUILD_MIRROR:-https://mirrors.manjaro.org/repo}"
    while [[ "$BUILD_MIRROR" == */ ]]; do
        BUILD_MIRROR="${BUILD_MIRROR%/}"
    done

    # Overridable so a fork builds from its own repositories.
    BIGLINUX_REPO_HOST="${BIGLINUX_REPO_HOST:-$BIGLINUX_DEFAULT_HOST}"
    COMMUNITY_REPO_HOST="${COMMUNITY_REPO_HOST:-repo.communitybig.org}"

    # Days since the epoch, not seconds, despite the name.
    UNIX_TIMESTAMP="${UNIX_TIMESTAMP:-$(($(date +%s) / 86400))}"

    # Which distribution these profiles describe, detected from the layout.
    if [[ -z "${DISTRONAME:-}" ]]; then
        if [[ -d "$PROFILES_ROOT/bigcommunity" ]]; then
            DISTRONAME="bigcommunity"
        elif [[ -d "$PROFILES_ROOT/biglinux" ]]; then
            DISTRONAME="biglinux"
        else
            die "no biglinux/ or bigcommunity/ profile directory in $PROFILES_ROOT"
        fi
    fi

    PROFILE_PATH_EDITION="$PROFILES_ROOT/$DISTRONAME/$EDITION"
    # Live volume id; profile.conf label, kernels.cfg misolabel and manjaro-tools
    # iso_label must all carry this same value or the live medium will not mount.
    VOL_ID="${DISTRONAME^^}_LIVE_${EDITION^^}"

    # The branch as asked for. collect_output is its only reader: it is what
    # separates a DEVELOPMENT ISO from a TESTING one in the published name.
    case "$DISTRONAME" in
        biglinux) REQUESTED_BRANCH="$BIGLINUX_BRANCH" ;;
        bigcommunity) REQUESTED_BRANCH="$BIGCOMMUNITY_BRANCH" ;;
        *) die "unknown DISTRONAME: $DISTRONAME (biglinux or bigcommunity)" ;;
    esac

    # `development` is a name, not a repository set: BigLinux publishes no
    # development repository, so such a build installs from testing. Normalising
    # here means the repositories, the helper scripts, the compression level and
    # /etc/big-release all keep seeing the two branches they already handle.
    DISTRO_BRANCH="$REQUESTED_BRANCH"
    if [[ "$DISTRO_BRANCH" == "development" ]]; then
        DISTRO_BRANCH="testing"
    fi
    case "$DISTRONAME" in
        biglinux) BIGLINUX_BRANCH="$DISTRO_BRANCH" ;;
        bigcommunity) BIGCOMMUNITY_BRANCH="$DISTRO_BRANCH" ;;
    esac

    # The helper scripts read these. BIGLINUX_REPO_HOST is among them so that the
    # repositories the ISO ships follow the repositories it was built from.
    export MANJARO_BRANCH BIGLINUX_BRANCH BIGLINUX_REPO_HOST BIGLINUX_DEFAULT_HOST PROFILE_PATH_EDITION
}

# Everything that can be rejected before a single package is downloaded. The
# order is the order the failures were reported in before this was a function.
validate_inputs() {
    local mirror_url_pattern='^https?://[A-Za-z0-9._~-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~-]+)*/?$'

    [[ $EUID -eq 0 ]] || die "must run as root (inside the build container)"

    [[ $BUILD_MIRROR =~ $mirror_url_pattern ]] \
        || die "BUILD_MIRROR must be an http(s) URL without shell syntax: $BUILD_MIRROR"
    case "$MANJARO_BRANCH" in
        stable | testing | unstable) ;;
        *) die "unknown Manjaro branch: $MANJARO_BRANCH" ;;
    esac
    # The distribution's own branch reaches here already normalised, so only a
    # value read_inputs did not recognise can still be `development` -- and an
    # unknown one is unchanged either way, which is what these reject. Both are
    # checked, including the branch this build does not use: a typo in it is a
    # mistake worth reporting rather than ignoring.
    case "$BIGLINUX_BRANCH" in
        stable | testing | development) ;;
        *) die "unknown BigLinux branch: $BIGLINUX_BRANCH" ;;
    esac
    case "$BIGCOMMUNITY_BRANCH" in
        stable | testing | development) ;;
        *) die "unknown BigCommunity branch: $BIGCOMMUNITY_BRANCH" ;;
    esac
    case "$COMMUNITY_TESTING" in
        true | false) ;;
        *) die "COMMUNITY_TESTING must be true or false: $COMMUNITY_TESTING" ;;
    esac
    case "$MESA" in
        big | manjaro) ;;
        *) die "MESA must be big or manjaro: $MESA" ;;
    esac
    case "$SECUREBOOT" in
        true | false) ;;
        *) die "SECUREBOOT must be true or false: $SECUREBOOT" ;;
    esac
    [[ "$SECUREBOOT" == "false" || "$KERNEL" == big* ]] \
        || die "SECUREBOOT needs a Big kernel: the signed GRUB starts no other"
    if [[ -n "$LOCAL_REPO" ]]; then
        [[ "$LOCAL_REPO" == /* && -d "$LOCAL_REPO" ]] \
            || die "LOCAL_REPO must be an absolute directory: $LOCAL_REPO"
        # stage_local_repo empties the stage first.
        case "$(realpath -- "$LOCAL_REPO")/" in
            "$LOCAL_REPO_STAGE"/*) die "LOCAL_REPO must not lie in $LOCAL_REPO_STAGE: $LOCAL_REPO" ;;
        esac
        local_packages >/dev/null
    fi
    # A bigcommunity build already has the whole community set; its testing is
    # BIGCOMMUNITY_BRANCH=testing, and a second [community-testing] would be a
    # database pacman refuses to register.
    [[ "$COMMUNITY_TESTING" == "false" || "$DISTRONAME" == "biglinux" ]] \
        || die "COMMUNITY_TESTING is for biglinux builds; a bigcommunity build uses BIGCOMMUNITY_BRANCH=testing"
    [[ -d "$PROFILE_PATH_EDITION" ]] || die "profile not found: $PROFILE_PATH_EDITION"

    # Here rather than at move time: fail in a second, not after the build.
    mkdir -p "$WORK_PATH" || die "cannot create WORK_PATH: $WORK_PATH"
}

#--- kernel -------------------------------------------------------------------

# kernel.org lists longterm series newest first; $1 picks which one.
# Prints the version digits without the dot (6.12 -> 612).
kernel_org_longterm() {
    curl -fsS https://www.kernel.org/feeds/kdist.xml \
        | grep ": longterm" \
        | sed -n 's/.*<title>\(.*\): longterm<\/title>.*/\1/p' \
        | rev | cut -d "." -f2,3 | rev \
        | sed 's/\.//g' | sed -n "${1}p"
}

# Prints the version (with epoch) of a package in a pacman database file, where
# each package is a directory <name>-<version>-<release>.
database_package_version() {
    local database="$1" package="$2" listing
    listing=$(tar -tf "$database")
    awk -F/ -v pkg="$package" '
        {
            name = $1
            sub(/-[^-]*-[^-]*$/, "", name)
            if (name != pkg) next
            version = substr($1, length(pkg) + 2)
            sub(/-[^-]*$/, "", version)
            print version
            found = 1
            exit
        }
        END { exit !found }' <<<"$listing"
}

fetch_biglinux_database() {
    local section="$1" output="$2"
    curl -fsS -o "$output" "https://$BIGLINUX_REPO_HOST/$section/x86_64/$section.db"
}

# The version of a BigLinux package in the build's branch: a testing build
# sees [biglinux-testing] above [biglinux-stable], as its pacman.conf does.
biglinux_package_version() {
    local package="$1" database section status=1 file
    # Packages built here win over every repository in the build, so their
    # version is the one the ISO gets.
    if [[ -n "${LOCAL_REPO:-}" ]]; then
        local versions=()
        while IFS= read -r file; do
            # .PKGINFO comes first in a package, so --occurrence stops reading
            # there. pkgver = 7.3-1: the version without its release, as below.
            versions+=("$(tar --occurrence=1 -xOf "$file" .PKGINFO | awk -F' = ' -v want="$package" '
                $1 == "pkgname" { name = $2 }
                $1 == "pkgver" { version = $2; sub(/-[^-]*$/, "", version) }
                END { if (name == want) print version }')")
        done < <(local_packages)
        # The newest build, as the local repository stages it: epoch first,
        # then the version.
        local newest
        newest=$(printf '%s\n' "${versions[@]}" | awk -F: 'NF { print (NF > 1 ? $0 : "0:" $0) }' |
            sort -t: -k1,1n -k2,2V | tail -n 1)
        if [[ -n $newest ]]; then
            printf '%s\n' "${newest#0:}"
            return 0
        fi
    fi
    local sections=(biglinux-stable)
    if [[ "$BIGLINUX_BRANCH" == "testing" ]]; then
        sections=(biglinux-testing biglinux-stable)
    fi
    database=$(mktemp)
    for section in "${sections[@]}"; do
        fetch_biglinux_database "$section" "$database" || die "cannot download the $section database"
        if database_package_version "$database" "$package"; then
            status=0
            break
        fi
    done
    rm -f "$database"
    return "$status"
}

resolve_kernel() {
    msg "Resolving kernel selector: $KERNEL"
    case "$KERNEL" in
        oldlts) KERNEL_NAME=$(kernel_org_longterm 2) ;;
        lts) KERNEL_NAME=$(kernel_org_longterm 1) ;;
        latest)
            # linux-latest is a meta package; its kernelver names the real
            # Manjaro kernel package (kernelver=71 -> linux71).
            KERNEL_NAME=$(curl -fsS https://raw.githubusercontent.com/biglinux/linux-latest/stable/PKGBUILD \
                | awk -F= '/^kernelver=/{print $2}')
            ;;
        big)
            # linux-big is the meta package of the current series (1:7.3 ->
            # linux-big73), linux-big-lts below that of the long-term one. The
            # ISO installs the meta packages, so an installed system moves to
            # the next series of its kind by updating; the series names the
            # kernel manjaro-tools boots.
            local version
            if ! version=$(biglinux_package_version linux-big); then
                die "linux-big not found in the BigLinux $BIGLINUX_BRANCH repositories"
            fi
            version=${version#*:}
            KERNEL_NAME="-big${version//./}"
            KERNEL_META=linux-big
            ;;
        big-lts)
            local version
            if ! version=$(biglinux_package_version linux-big-lts); then
                die "linux-big-lts not found in the BigLinux $BIGLINUX_BRANCH repositories"
            fi
            version=${version#*:}
            KERNEL_NAME="-big${version//./}"
            KERNEL_META=linux-big-lts
            ;;
        big[0-9]*)
            # One series, named after its package: big73 -> linux-big73.
            [[ "$KERNEL" =~ ^big[0-9]+$ ]] || die "unsupported kernel selector: $KERNEL"
            if ! biglinux_package_version "linux-$KERNEL" >/dev/null; then
                die "linux-$KERNEL not found in the BigLinux $BIGLINUX_BRANCH repositories"
            fi
            KERNEL_NAME="-$KERNEL"
            ;;
        *) die "unsupported kernel selector: $KERNEL (use big-lts, big, big<series>, lts, latest or oldlts)" ;;
    esac
    [[ "$KERNEL_NAME" =~ ^[0-9][0-9][0-9]?$ || "$KERNEL_NAME" =~ ^-big[0-9]+$ ]] \
        || die "could not resolve '$KERNEL' to a kernel version (got: '$KERNEL_NAME')"
    msg "Kernel package: linux${KERNEL_NAME}"
}

#--- container preparation ----------------------------------------------------

prepare_host() {
    # Before the first download. This used to be `pacman-mirrors --fasttrack 5`,
    # which ranked five mirrors for the container while the chroots installed
    # from BUILD_MIRROR: two package sources in one build, so a database synced
    # from a mirror the CDN has not caught up with resolves versions the build
    # then fails to fetch. One source answers both.
    msg "Building from the mirror: $BUILD_MIRROR"
    write_build_mirrorlist

    msg "Updating the container and installing build tools"
    if [[ "$DISTRONAME" == "bigcommunity" ]] \
        && ! grep -q '^\[community-extra\]' /etc/pacman.conf; then
        # Community build tools live in this repository, and the container needs
        # them before the chroots exist -- hence /etc/pacman.conf, not the
        # manjaro-tools configuration the chroots use.
        repo_section /etc/pacman.conf community-extra "$COMMUNITY_REPO_HOST"
    fi
    pacman -Syu --noconfirm
    pacman -S --quiet --needed --noconfirm \
        archiso btrfs-progs calamares calamares-tools cdrkit \
        manjaro-tools-base-git manjaro-tools-iso-git \
        manjaro-tools-pkg-git manjaro-tools-yaml-git \
        mkinitcpio mktorrent patch squashfs-tools

    msg "Installing the pacman keyrings"
    rm -rf /tmp/biglinux-key
    git clone --depth 1 https://github.com/biglinux/biglinux-key.git /tmp/biglinux-key
    install -dm755 /etc/pacman.d/gnupg/
    install -m0644 /tmp/biglinux-key/usr/share/pacman/keyrings/* /etc/pacman.d/gnupg/
    rm -rf /tmp/biglinux-key
    if [[ "$DISTRONAME" == "bigcommunity" || "$COMMUNITY_TESTING" == "true" ]]; then
        rm -rf /tmp/community-keyring
        git clone --depth 1 https://github.com/big-comm/community-keyring.git /tmp/community-keyring
        install -m0644 /tmp/community-keyring/community.gpg /usr/share/pacman/keyrings/
        install -m0644 /tmp/community-keyring/community-trusted /usr/share/pacman/keyrings/
        install -m0644 /tmp/community-keyring/community-revoked /usr/share/pacman/keyrings/
        rm -rf /tmp/community-keyring
    fi
    pacman-key --init
    pacman-key --populate
    pacman -Sy --quiet --noconfirm

    # Old-style alpm hook triggers break current pacman inside the chroot.
    sed -i -e 's/File/Path/' /usr/share/libalpm/hooks/*hook* 2>/dev/null || true

    # Loop and optical device nodes needed by mksquashfs/xorriso. A container
    # image ships no device nodes, and every one of these may already exist
    # when the runner passes the host's /dev through -- hence `|| true`.
    # losetup takes the first free loop device, which on a host whose loop
    # devices are all busy is one created during the build: nodes go past the
    # ones the host has, with room for the few the build holds at once.
    mknod -m 660 /dev/sr0 b 11 0 2>/dev/null || true
    local host_loops
    host_loops=$(find /sys/class/block -maxdepth 1 -name 'loop[0-9]*' | wc -l)
    for i in $(seq 0 $((host_loops + 7))); do
        mknod -m 660 "/dev/loop$i" b 7 "$i" 2>/dev/null || true
    done
    mknod -m 660 /dev/loop-control c 10 237 2>/dev/null || true

    # manjaro-tools reads this file before applying its own defaults, so the
    # branding, mirror and compression need no patching of /usr/lib. Runtime
    # state of this disposable container, rewritten on every build.
    msg "Writing the manjaro-tools configuration"
    mkdir -p "$HOME/.config/manjaro-tools"
    cat >"$HOME/.config/manjaro-tools/manjaro-tools.conf" <<EOF
dist_name=$DISTRONAME
iso_name=$DISTRONAME
dist_branding=$DISTRONAME
build_mirror=$BUILD_MIRROR
iso_compression=zstd
EOF
    cat "$HOME/.config/manjaro-tools/manjaro-tools.conf"
    # Point buildiso at the profiles checkout.
    printf 'run_dir=%s\n' "$PROFILES_ROOT" >"$HOME/.config/manjaro-tools/iso-profiles.conf"

    # Git may reject a checkout mounted into this root-owned container when the
    # host runner owns it. Trust only the profile directory passed to this build;
    # buildiso uses Git there to validate the profiles.
    git config --global --add safe.directory "$PROFILES_ROOT"

    msg "Cleaning previous build state"
    rm -rf /var/lib/manjaro-tools/buildiso/* /var/cache/manjaro-tools/iso/* 2>/dev/null || true
    mkdir -p /var/cache/manjaro-tools/iso
    chmod 1777 /var/cache/manjaro-tools/iso
}

#--- build repositories -------------------------------------------------------

# The package files in LOCAL_REPO, one per line; their signatures are not packages.
# A symlink to a file outside it dangles in the container, which mounts only it.
local_packages() {
    local file found=false
    for file in "$LOCAL_REPO"/*.pkg.tar*; do
        [[ "$file" != *.sig ]] || continue
        if [[ -L "$file" && ! -e "$file" ]]; then
            die "LOCAL_REPO links to a package outside it: $file"
        fi
        [[ -f "$file" ]] || continue
        printf '%s\n' "$file"
        found=true
    done
    [[ "$found" == true ]] || die "LOCAL_REPO holds no package: $LOCAL_REPO"
}

# Where the build reads LOCAL_REPO from: a path a file:// URL needs no escaping for.
LOCAL_REPO_STAGE=/var/cache/biglinux-local

# A fresh database over copies, so LOCAL_REPO is never written to. The copies are
# renamed: a published package with the same file name, already in pacman's cache,
# would otherwise be taken for this one and fail its checksum.
stage_local_repo() {
    local file listing
    local -a packages
    listing=$(local_packages)
    mapfile -t packages <<<"$listing"
    rm -rf "$LOCAL_REPO_STAGE"
    mkdir -p "$LOCAL_REPO_STAGE"
    for file in "${packages[@]}"; do
        # Readable by pacman's unprivileged download user, whatever umask built it.
        install -m 0644 -- "$file" "$LOCAL_REPO_STAGE/local-${file##*/}"
    done
    # Two builds of one package in the directory: the newer one wins, whichever
    # name sorts first.
    repo-add -q --prevent-downgrade "$LOCAL_REPO_STAGE/biglinux-local.db.tar.gz" \
        "$LOCAL_REPO_STAGE"/local-*
}

# Also written into the profile's own pacman.conf, so the order lives here only.
append_community_repos() {
    local config_file="$1"
    if [[ "$BIGCOMMUNITY_BRANCH" == "testing" ]]; then
        repo_section "$config_file" community-testing "$COMMUNITY_REPO_HOST"
    fi
    repo_section "$config_file" community-stable "$COMMUNITY_REPO_HOST"
    repo_section "$config_file" community-extra "$COMMUNITY_REPO_HOST"
}

# A BigCommunity system installs BigLinux packages, so the installed system
# needs these as much as the build does -- see configure_profile. Testing is
# conditional; stable and extra (AUR and third-party packages) always answer, in
# that order, below everything else.
append_biglinux_repos() {
    local config_file="$1" repo
    local -a repos=(stable extra)
    [[ "$BIGLINUX_BRANCH" == "testing" ]] && repos=(testing stable extra)
    for repo in "${repos[@]}"; do
        repo_section "$config_file" "biglinux-$repo" "$BIGLINUX_REPO_HOST"
    done
}

# The repositories the *installed* system resolves packages from, in the same
# order the build uses. Separate from append_build_repos because the build also
# needs the development mirror and [biglinux-priority], which the profile's own
# pacman.conf already ships above Manjaro's repositories.
append_installed_repos() {
    local config_file="$1"
    append_community_repos "$config_file"
    append_biglinux_repos "$config_file"
}

# Appended highest priority first: pacman prefers the earliest section that has
# the package, so this order is why testing wins and stable still answers.
append_build_repos() {
    local config_file="$1"
    # The BigLinux builds of packages Manjaro also has (it replaced the old
    # update-stable). Both distributions build with it, above Manjaro's [core]
    # so it wins; until it was here, biglinux got it from the profile's
    # user-repos.conf instead -- see configure_build_repos for why that had to
    # stop.
    sections_above_core "$config_file"
    if [[ "$DISTRONAME" == "bigcommunity" ]]; then
        append_community_repos "$config_file"
    elif [[ "${COMMUNITY_TESTING:-false}" == "true" ]]; then
        repo_section "$config_file" community-testing "$COMMUNITY_REPO_HOST"
    fi
    append_biglinux_repos "$config_file"
}

configure_build_repos() {
    msg "Adding $DISTRONAME repositories to the build pacman configuration"
    local conf
    if [[ -n "$LOCAL_REPO" ]]; then
        stage_local_repo
    fi
    for conf in /usr/share/manjaro-tools/pacman-default.conf \
        /usr/share/manjaro-tools/pacman-multilib.conf; do
        append_build_repos "$conf"
        assert_present '^\[biglinux-stable\]' "$conf"
        assert_present '^\[biglinux-extra\]' "$conf"
        assert_present '^\[biglinux-priority\]' "$conf"
        # manjaro-tools ships this commented out; a chroot pulls hundreds of packages.
        sed -i -e '/ParallelDownloads/s/#//' \
            -e '/ParallelDownloads/s/ParallelDownloads =.*/ParallelDownloads = 10/' "$conf"
    done

    # manjaro-tools hands pacman `cat pacman-<arch>.conf user-repos.conf`, so a
    # repository the profile names as well as this function does is registered
    # twice: `could not register 'biglinux-stable' database`, mid-build, with the
    # profile's copy silently dropped. append_build_repos is the one owner of the
    # build's repository list, and the profiles are a disposable clone, so the
    # file goes rather than the two being kept in step forever.
    rm -f "$PROFILE_PATH_EDITION/user-repos.conf"

    # Development builds trade compression for speed; releases keep the
    # manjaro-tools default (level 20). Block size 1024K for both.
    if [[ "$DISTRO_BRANCH" != "stable" ]]; then
        sed -i 's/-Xcompression-level [0-9]\+/-Xcompression-level 7/g' /usr/lib/manjaro-tools/util-iso.sh
        assert_present 'Xcompression-level 7' /usr/lib/manjaro-tools/util-iso.sh
    fi
    sed -i 's/256K/1024K/g' /usr/lib/manjaro-tools/util-iso.sh
}

#--- Secure Boot --------------------------------------------------------------

# big-secureboot-live (biglinux/big-kernel) holds the ISO's signed EFI chain:
# shim, MokManager, the BigLinux GRUB and its certificate. Only the build host installs it.
SECUREBOOT_LIVE=/usr/share/big-secureboot-live

install_secureboot_loader() {
    msg "Installing the ISO's Secure Boot loader (big-secureboot-live)"
    pacman --config /usr/share/manjaro-tools/pacman-default.conf \
        -Sy --needed --noconfirm big-secureboot-live
    local file
    for file in BOOTX64.EFI mmx64.efi grubx64.efi big-secureboot.der; do
        [[ -f "$SECUREBOOT_LIVE/$file" ]] || die "big-secureboot-live installed no $SECUREBOOT_LIVE/$file"
    done
}

# manjaro-tools' prepare_grub builds an unsigned bootx64.efi twice, in the ISO's
# /efi/boot and in efi.img, the partition the firmware reads. Both become the
# loader above, and efi.img grows from 4M to hold it (shim, MokManager and a
# GRUB that carries its fonts). On a first start with Secure Boot on, the user
# picks the certificate in MokManager, which lists volumes by label: efi.img is
# labelled BIGLINUX and has the certificate at its root, as the ISO does.
use_secureboot_loader() {
    local boot="$1"
    assert_present 'grub-mkimage .*-o ${efi}/${img} ' "$boot"
    assert_present 'grub-mkimage .*-o ${mnt}/efi/boot/${img} ' "$boot"
    assert_present 'local size=4M ' "$boot"
    assert_present 'mkfs\.fat -n MISO_EFI ' "$boot"
    sed -i \
        -e 's|grub-mkimage .*-o \(${efi}\)/${img} .*|copy_secureboot_loader \1 ${img}|' \
        -e 's|grub-mkimage .*-o \(${mnt}/efi/boot\)/${img} .*|copy_secureboot_loader \1 ${img}|' \
        -e 's|local size=4M |local size=16M |' \
        -e 's|mkfs\.fat -n MISO_EFI |mkfs.fat -n BIGLINUX |' "$boot"
    # Unquoted heredoc: SECUREBOOT_LIVE is written in, the arguments are not.
    cat >>"$boot" <<LOADER

# Added by BigLinux build-iso.sh
copy_secureboot_loader() {
    install -m644 "$SECUREBOOT_LIVE/BOOTX64.EFI" "\$1/\$2"
    install -m644 "$SECUREBOOT_LIVE/mmx64.efi" "$SECUREBOOT_LIVE/grubx64.efi" "\$1/"
    install -m644 "$SECUREBOOT_LIVE/big-secureboot.der" "\$1/../../BIGLINUX-SECURE-BOOT-KEY.der"
}
LOADER
    assert_absent 'grub-mkimage .*-o ${efi}/' "$boot"
    assert_absent 'grub-mkimage .*-o ${mnt}/efi/' "$boot"
    assert_present 'copy_secureboot_loader ${efi} ${img}' "$boot"
    assert_present 'copy_secureboot_loader ${mnt}/efi/boot ${img}' "$boot"
    assert_present 'local size=16M ' "$boot"
    assert_present 'mkfs\.fat -n BIGLINUX ' "$boot"
}

#--- manjaro-tools patches ----------------------------------------------------

# Image cleanups run on rootfs, desktopfs and livefs. Unlike upstream's
# cleanups, /usr/share/man is kept: BigLinux ships man pages.
add_image_cleanups() {
    local image="$1" iso="$2"

    assert_present '^configure_live_image(){' "$image"
    sed -i '/^configure_live_image(){$/a\    mkiso_build_iso_cleanups "$1"' "$image"

    cat >>"$image" <<'CLEANUPS'

# Added by BigLinux build-iso.sh
mkiso_build_iso_cleanups() {
    local cpath="$1"

    # Post-install removal, the other half of what a *-remove file means.
    #
    # Filtering the package lists only stops a package that the profile asks
    # for by name. Most of what these files name arrives as a dependency:
    # Packages-Root lists `vi`, the only provider is ex-vi-compat, and it
    # depends on vim -- so gnome and cinnamon shipped vim no matter what their
    # Desktop-remove said. pacman -Rdd is what removes it, after the install,
    # ignoring the dependency that pulled it in. Same as the previous
    # generator (talesam/build-iso), which is where this was lost.
    #
    # A missing package is normal, not an error: a list names packages a
    # profile may or may not pull in.
    local remove_dir="$cpath/var/lib/packages-remove"
    if [[ -d "$remove_dir" ]]; then
        local remove_file package installed
        # By exact name: pacman -Qi also answers for a package that provides
        # the name, such as game-devices-udev for nintendo-udev, which must stay.
        if ! installed=$(chroot "$cpath" pacman -Qq); then
            echo "[CLEANUP] could not list the installed packages"
            return 1
        fi
        for remove_file in "$remove_dir"/*-remove; do
            [[ -f "$remove_file" ]] || continue
            echo "[CLEANUP] applying $(basename "$remove_file")"
            while read -r package _; do
                [[ -n "$package" && "$package" != \#* ]] || continue
                if grep -Fxq -- "$package" <<< "$installed"; then
                    echo "[CLEANUP] removing $package"
                    chroot "$cpath" pacman -Rdd --noconfirm "$package" &> /dev/null ||
                        echo "[CLEANUP] could not remove $package"
                fi
            done < "$remove_file"
        done
        # The lists are build instructions; they must not reach the ISO.
        rm -rf "$remove_dir"
    fi

    rm -rf "$cpath/usr/share/doc"/* 2> /dev/null

    # The chroot leaves an empty /etc/localtime behind as a bind mount point;
    # systemd then warns that it is not a link to a time zone. A missing one
    # is worse: systemd-firstboot stops the boot on the console to ask for a
    # zone. The image runs on UTC until the setup wizard sets the zone.
    if [[ -f "$cpath/etc/localtime" && ! -L "$cpath/etc/localtime" && ! -s "$cpath/etc/localtime" ]]; then
        ln -sf ../usr/share/zoneinfo/UTC "$cpath/etc/localtime"
    fi

    local libreoffice_path="$cpath/usr/lib/libreoffice/share/config"
    if [[ -d "$libreoffice_path" ]]; then
        rm -f "$libreoffice_path"/images_{karasa_jaga,elementary,sukapura}* 2> /dev/null
        rm -f "$libreoffice_path"/images_{colibre,sifr_dark,sifr,breeze_dark,breeze}_svg.zip 2> /dev/null
    fi

    local wallpapers_path="$cpath/usr/share/wallpapers"
    if [[ -d "$wallpapers_path" ]]; then
        rm -rf "$wallpapers_path"/{Altai,BytheWater,Cascade,ColdRipple,DarkestHour,EveningGlow,Flow,FlyingKonqui,IceCold,Kokkini,Next,Opal,Patak,SafeLanding,summer_1am,Autumn,Canopee,Cluster,ColorfulCups,Elarun,FallenLeaf,Fluent,Grey,Kite,MilkyWay,OneStandsOut,PastelHills,Path,Shell,Volna}
    fi
    return 0
}
CLEANUPS

    # Also run on rootfs and desktopfs, not only on the live image.
    sed -i '/^make_image_root()/,/^}$/{/reset_pac_conf.*\${path}/i\        mkiso_build_iso_cleanups "${path}"
}' "$iso"
    sed -i '/^make_image_desktop()/,/^}$/{/reset_pac_conf.*\${path}/i\        mkiso_build_iso_cleanups "${path}"
}' "$iso"
    assert_present 'mkiso_build_iso_cleanups "$1"' "$image"
    assert_present 'mkiso_build_iso_cleanups' "$iso"
}

# Keep the distribution's own DISTRIB_RELEASE and DISTRIB_CODENAME.
#
# manjaro-tools' configure_lsb_release rewrites those two lines in the chroot
# with ${dist_release} and ${dist_codename}, which default to the *build
# host's* /etc/lsb-release (util.sh: get_release, get_codename). So a
# BigCommunity ISO built on a Manjaro host shipped Manjaro's release and
# codename -- `26.1.1 / Bian-May` in place of the `1.7.0 / Powerful` that
# community-release installs -- and comm-release displayed them to the user.
# The previous generator (talesam/build-iso) guarded against this; the guard
# was lost in the move to this script.
#
# Upstream's version is kept under another name and still used when no
# installed package owns /etc/lsb-release: there is no distribution identity
# to preserve then, and manjaro-tools' value is as good as any.
keep_release_identity() {
    local image="$1"

    # manjaro-tools renamed this function from configure_lsb_release to
    # configure_lsb (5c97abe). Wrapping a name that is no longer there aborted
    # the build the first time a container picked up the newer package, so the
    # name is discovered rather than assumed -- and both keep working, because
    # which one a build gets depends on the container image, not on this script.
    local upstream=""
    local candidate
    for candidate in configure_lsb configure_lsb_release; do
        if grep -q "^${candidate}(){" "$image"; then
            upstream="$candidate"
            break
        fi
    done
    [[ -n "$upstream" ]] \
        || die "no configure_lsb or configure_lsb_release to wrap in: $image"
    msg "Preserving the distribution release identity through ${upstream}"

    sed -i "s/^${upstream}(){/mkiso_upstream_${upstream}(){/" "$image"

    # Unquoted heredoc: the function name is interpolated, so every runtime
    # expansion below has to be escaped to survive into the file.
    cat >>"$image" <<LSB

# Added by BigLinux build-iso.sh
${upstream}() {
    if grep -qxF 'etc/lsb-release' "\$1/var/lib/pacman/local/"*/files 2> /dev/null; then
        msg2 "Configuring lsb-release: kept, an installed package owns it"
        return 0
    fi
    mkiso_upstream_${upstream} "\$@"
}
LSB
    assert_present "^${upstream}() {" "$image"
    assert_present "^mkiso_upstream_${upstream}(){" "$image"
}

# Rerun basestrap's install when a download is cut. The failed transaction
# installed nothing, and pacman resumes the partial files from the cache, so a
# rerun fetches only the rest; any other failure still stops the build.
# pacman's stderr goes to a file, not a pipe: a daemon a scriptlet starts
# would hold a pipe open.
retry_interrupted_downloads() {
    local basestrap="$1"
    local install='if ! pacman -r "$newroot" -Sy "${pacman_args[@]}"; then
    die '\''Failed to install packages to new root'\''
fi'
    local retrying
    retrying=$(
        cat <<'RETRY'
# Added by BigLinux build-iso.sh
max_attempts=5
pacman_errors=$(mktemp)
for ((attempt = 1; ; attempt++)); do
    LC_ALL=C pacman --color=never -r "$newroot" -Sy "${pacman_args[@]}" 2>"$pacman_errors"
    status=$?
    cat "$pacman_errors" >&2
    if (( status == 0 )); then
        break
    fi
    if (( attempt == max_attempts )) || ! grep -q '^error: failed retrieving file' "$pacman_errors"; then
        rm -f "$pacman_errors"
        die 'Failed to install packages to new root'
    fi
    warning 'A download was interrupted; installing again (attempt %s of %s)' "$((attempt + 1))" "$max_attempts"
done
rm -f "$pacman_errors"
RETRY
    )
    local script
    script=$(<"$basestrap")
    if [[ $script != *"$install"* ]]; then
        die "basestrap no longer installs with the expected pacman call: $basestrap"
    fi
    printf '%s\n' "${script/"$install"/"$retrying"}" >"$basestrap"
    assert_present '^max_attempts=' "$basestrap"
}

patch_manjaro_tools() {
    local iso=/usr/lib/manjaro-tools/util-iso.sh
    local image=/usr/lib/manjaro-tools/util-iso-image.sh

    msg "Pointing buildiso at the $EDITION profile"
    # Candidates for removal: with run_dir set, `buildiso -p` should resolve
    # the profile by itself. Kept until a validation build confirms it.
    sed -i "s|profile=.*|profile=\"$EDITION\"|" "$iso"
    sed -i "s|profile_dir=.*|profile_dir=\"$PROFILE_PATH_EDITION\"|" "$iso"

    # The profile decides the kernel; manjaro-tools' own check reads a digit
    # out of the package name and would reject linux-big72.
    sed -i '/\${iso_kernel}/s/^/#/' "$iso"

    # Live volume label; must match the misolabel set in configure_profile.
    # manjaro-tools computes its own label from branding+profile, so this one
    # line is replaced rather than configured.
    sed -i "s/iso_label=.*/iso_label=${VOL_ID}/" "$iso"
    assert_present "iso_label=${VOL_ID}" "$iso"

    # The menu's memory test on UEFI: manjaro-tools copies only the BIOS
    # binary, and the live image's memtest86+-efi carries the EFI one.
    local boot=/usr/lib/manjaro-tools/util-iso-boot.sh
    assert_present 'cp [$]1/boot/memtest86+/memtest.bin [$]2/memtest$' "$boot"
    sed -i '/cp $1\/boot\/memtest86+\/memtest.bin $2\/memtest$/a\    cp $1/boot/memtest86+/memtest86x64.efi $2/memtest-efi' "$boot"
    assert_present 'memtest86x64.efi [$]2/memtest-efi' "$boot"

    # Live initrd: plymouth draws on the firmware framebuffer (simpledrm), and
    # the GPU drivers load from the root image. GRUB reads the initrd through
    # the firmware, slowly on USB sticks: kms and miso_kms add every DRM driver
    # and their firmware (nouveau alone brings 108 MB), and the PXE hooks every
    # network driver, for boot modes the menu does not offer.
    # zstd -19 is 2 MB larger than xz -9 and unpacks eight times faster.
    sed -i -e 's/^HOOKS=.*/HOOKS=(base udev miso_shutdown miso miso_loop_mnt modconf block filesystems keyboard keymap plymouth)/' \
        -e 's/^COMPRESSION=.*/COMPRESSION="zstd"\nCOMPRESSION_OPTIONS=(-19)/' \
        /usr/share/manjaro-tools/mkinitcpio.conf
    assert_present 'keymap plymouth)' /usr/share/manjaro-tools/mkinitcpio.conf
    assert_present 'COMPRESSION_OPTIONS=(-19)' /usr/share/manjaro-tools/mkinitcpio.conf

    add_image_cleanups "$image" "$iso"
    keep_release_identity "$image"
    retry_interrupted_downloads /usr/bin/basestrap

    # manjaro-live-setup must produce a usable live home (see the script).
    bash "$scriptDir/patch-live-setup.sh"

    # Persistent live sessions, on Ventoy or on a labelled partition. buildiso
    # copies this hook into the initramfs (prepare_initcpio).
    patch --batch --fuzz=0 --no-backup-if-mismatch /etc/initcpio/hooks/miso "$scriptDir/miso-persistence.patch"
    assert_present '_mnt_persistent' /etc/initcpio/hooks/miso
}

#--- profile configuration ----------------------------------------------------

# Drop the packages an edition opts out of.
#
# A profile may ship Root-remove, Live-remove, Mhwd-remove or Desktop-remove:
# one package name per line. This is how an edition drops a package from a list
# it does not own -- the bigcommunity editions share Packages-{Root,Live,Mhwd}
# through symlinks into shared/, and Packages-Desktop can be assembled from
# another edition's.
#
# Two steps, because a package can arrive two ways:
#
#   1. Here, out of the matching Packages-* file, so it is never asked for.
#   2. In the chroot, after the install, by mkiso_build_iso_cleanups -- which
#      is the step that catches a package pulled in as a dependency, and the
#      only reason `vim` ever leaves the image.
#
# The lists travel to step 2 inside the overlay of the image that installs
# their packages, the way the previous generator (talesam/build-iso) carried
# them: each image's cleanup applies what it finds and deletes it, and the next
# image is built on top of the cleaned one. Both halves were lost when the build
# moved into this engine; only the first one is visible in a profile, so
# restoring it alone still shipped vim.
apply_profile_removals() {
    local remove_file target list overlay

    for remove_file in Root-remove Live-remove Mhwd-remove Desktop-remove; do
        list="$PROFILE_PATH_EDITION/$remove_file"
        [[ -f "$list" ]] || continue

        # Every list is staged, including one whose Packages-* file does not
        # exist: what it names may still be installed as a dependency.
        case $remove_file in
            Desktop-remove) overlay=desktop-overlay ;;
            Live-remove) overlay=live-overlay ;;
            *) overlay=root-overlay ;;
        esac
        msg "Staging $remove_file for post-install removal"
        install -Dm644 "$list" "$PROFILE_PATH_EDITION/$overlay/var/lib/packages-remove/$remove_file"

        target="$PROFILE_PATH_EDITION/Packages-${remove_file%-remove}"
        if [[ ! -f "$target" ]]; then
            msg "$remove_file: no $(basename "$target") to edit, skipping"
            continue
        fi

        # The shared lists are symlinks into shared/. Editing through the link
        # would remove the package from every edition that shares the file, so
        # the edition gets its own copy first.
        if [[ -L "$target" ]]; then
            cp --remove-destination "$(readlink -f "$target")" "$target"
        fi

        msg "Applying $remove_file to $(basename "$target")"
        # Matching the first field, not the whole line, so that a package
        # carrying a manjaro-tools modifier (`vim >extra`) goes too. Comments
        # and blank lines in the removal list are ignored, and the comparison
        # is between strings, so a `+` in a package name is a `+`.
        #
        # awk also reports what it did. A package the list does not carry is
        # the normal case, not an error: it is either a dependency, which only
        # the post-install step can remove, or a line nobody needs any more.
        # -v, not a trailing assignment: BEGIN runs before argument
        # assignments, and an empty `out` there is a fatal awk error.
        # Match the input file, not record counters: with a zero-byte
        # removal list, NR==FNR also holds throughout the package file and
        # would silently replace it with an empty list.
        awk -v out="$target.new" 'BEGIN { printf "" > out }
             FILENAME == ARGV[1] {
                 sub(/#.*/, "")
                 gsub(/^[ \t]+|[ \t]+$/, "")
                 if ($0 != "") drop[$0] = 1
                 next
             }
             ($1 in drop) { hit[$1] = 1; next }
             { print > out }
             END {
                 for (package in drop)
                     if (!(package in hit))
                         printf "    %s: not in the list, left to the post-install removal\n", package > "/dev/stderr"
             }' "$list" "$target"
        mv "$target.new" "$target"
    done
}

# COMMUNITY_TESTING's half in the installed system: [community-testing] in the
# pacman.conf the biglinux profile ships, immediately above the first BigLinux
# section -- [biglinux-testing] when set-biglinux-branch.sh has added it, else
# [biglinux-stable] -- which is the same order append_build_repos uses. The
# keyring comes with it, or the installed system could not verify the
# repository it was just given.
add_community_testing_to_profile() {
    local overlay conf patched=0
    for overlay in root live; do
        conf="$PROFILE_PATH_EDITION/$overlay-overlay/etc/pacman.conf"
        [[ -f "$conf" ]] || continue
        if grep -q '^\[community-testing\]' "$conf"; then
            msg "$overlay-overlay pacman.conf already has [community-testing]"
            patched=$((patched + 1))
            continue
        fi
        assert_present '^\[biglinux-\(testing\|stable\)\]' "$conf"
        awk -v host="$COMMUNITY_REPO_HOST" '
            !done && /^\[biglinux-(testing|stable)\]/ {
                printf "[community-testing]\nSigLevel = PackageRequired\nServer = https://%s/testing/$arch\n\n", host
                done = 1
            }
            { print }' "$conf" >"$conf.new"
        mv "$conf.new" "$conf"
        msg "$overlay-overlay pacman.conf: [community-testing] above the BigLinux repositories"
        patched=$((patched + 1))
    done
    [[ $patched -gt 0 ]] || die "no pacman.conf under $PROFILE_PATH_EDITION to add [community-testing] to"

    printf '\ncommunity-keyring\n' >>"$PROFILE_PATH_EDITION/Packages-Root"

    # The live session does not populate its keyring: big-keyring-livecd (or
    # biglinux-livecd-key, its former name, which XivaStudio still lists)
    # copies a prebuilt pubring.gpg/trustdb.gpg over it, with no local master
    # key to sign anything added later, and that prebuilt keyring does not
    # carry the community key -- so every community-testing package failed its
    # signature check in the live session. community-livecd-key ships the same
    # files with the BigLinux, Manjaro, Arch and community keys all trusted.
    # A swap, not an addition: both packages install the same files.
    local live_list="$PROFILE_PATH_EDITION/Packages-Live"
    if [[ -f "$live_list" ]]; then
        if [[ -L "$live_list" ]]; then
            cp --remove-destination "$(readlink -f "$live_list")" "$live_list"
        fi
        local biglinux_key='^(big-keyring-livecd|biglinux-livecd-key)\b'
        if grep -qE "$biglinux_key" "$live_list"; then
            sed -i -E "s/$biglinux_key/community-livecd-key/" "$live_list"
        else
            printf '\ncommunity-livecd-key\n' >>"$live_list"
        fi
        if grep -qE "$biglinux_key" "$live_list"; then
            die "Packages-Live still lists the BigLinux live keyring next to community-livecd-key"
        fi
        assert_present '^community-livecd-key\b' "$live_list"
        msg "Packages-Live: community-livecd-key in place of the BigLinux live keyring"
    fi
}

# Replaces the profile's Manjaro mesa, after the package lists are assembled.
swap_mesa() {
    # Off by default; the TKG mesa swap of the old latest ISOs. The local
    # generator (gitrepo / Build ISO GUI) never does this, so it stays behind a
    # flag that only a pipeline sets. Only the latest kernel ever shipped it,
    # and that is decided here rather than by each caller. Where it applies it
    # takes the place of MESA.
    local mesa_tkg=false
    if [[ "${MESA_TKG:-false}" == "true" ]]; then
        if [[ "$KERNEL" == "latest" ]]; then
            mesa_tkg=true
        else
            msg "MESA_TKG ignored: no TKG mesa build for kernel selector $KERNEL"
        fi
    fi

    # Either mesa replaces the stock one: adding the packages is not enough, the
    # stock mesa consumers have to go or pacman hits a conflict in the chroot.
    # mesa-big and lib32-mesa-big provide and conflict with Manjaro's mesa and
    # every driver split out of it, so each profile line naming one goes.
    if [[ "$mesa_tkg" == "true" ]]; then
        msg "Swapping mesa for the TKG builds"
        printf '\nmesa-tkg-stable\nlib32-mesa-tkg-stable\n' >>"$PROFILE_PATH_EDITION/Packages-Root"
        sed -i '/libva-mesa/d' "$PROFILE_PATH_EDITION/Packages-Desktop" \
            "$PROFILE_PATH_EDITION/Packages-Mhwd"
        sed -i '/vulkan-swrast/d' "$PROFILE_PATH_EDITION/Packages-Desktop"
    elif [[ "$MESA" == "big" ]]; then
        msg "Swapping mesa for mesa-big"
        sed -i -E '/^(>[[:alnum:]_]+[[:space:]]+)?(lib32-)?(mesa|mesa-libgl|libva-mesa-driver|vulkan-(intel|radeon|nouveau|virtio|swrast|mesa-layers|mesa-implicit-layers))[[:space:]]*(#.*)?$/d' \
            "$PROFILE_PATH_EDITION"/Packages-*
        printf '\nmesa-big\nlib32-mesa-big\n' >>"$PROFILE_PATH_EDITION/Packages-Root"
    fi
}

configure_profile() {
    # The installed system of a community ISO gets its repositories from the
    # shared pacman.conf, when the profile layout ships one.
    #
    # Both families belong here. The profile stopped shipping [biglinux-stable]
    # on the understanding that this engine wrote it, but only the build
    # configuration ever got it -- so every community ISO since then installed
    # without the repository its BigLinux packages are updated from. The
    # assertions below are why that cannot happen again quietly.
    #
    # This runs before set-biglinux-branch.sh, which inserts [biglinux-testing]
    # immediately above [biglinux-stable] and fails when that section is absent.
    # Writing the repositories first gives that script the anchor it looks for;
    # on a testing build it then finds its own section already in place and says
    # so instead of inserting a second copy.
    if [[ "$DISTRONAME" == "bigcommunity" && -f "$PROFILES_ROOT/shared/pacman.conf" ]]; then
        msg "Adding community and BigLinux repositories to shared/pacman.conf"
        append_installed_repos "$PROFILES_ROOT/shared/pacman.conf"
        assert_present '^\[community-stable\]' "$PROFILES_ROOT/shared/pacman.conf"
        assert_present '^\[community-extra\]' "$PROFILES_ROOT/shared/pacman.conf"
        assert_present '^\[biglinux-stable\]' "$PROFILES_ROOT/shared/pacman.conf"
        assert_present '^\[biglinux-extra\]' "$PROFILES_ROOT/shared/pacman.conf"
    fi

    # Ship the branch actually being built (see each script's header).
    if [[ "$DISTRONAME" == "biglinux" ]]; then
        bash "$scriptDir/set-manjaro-branch.sh"
    fi
    bash "$scriptDir/set-biglinux-branch.sh"
    # After it, so the anchor is [biglinux-testing] on a testing build.
    if [[ "$COMMUNITY_TESTING" == "true" ]]; then
        add_community_testing_to_profile
    fi

    swap_mesa

    # The installer enables big-secureboot where the firmware has Secure Boot
    # on, without a network (biglinux-livecd's secureboot-install), and
    # removes it elsewhere.
    if [[ "$SECUREBOOT" == "true" ]]; then
        printf '\nbig-secureboot\n' >>"$PROFILE_PATH_EDITION/Packages-Root"
    fi

    # After the package lists have been assembled (the mesa swap above appends to
    # Packages-Root) and before the kernel placeholders are filled.
    apply_profile_removals

    msg "Setting live media ids (misobasedir=$DISTRONAME misolabel=$VOL_ID)"
    find "$PROFILES_ROOT/$DISTRONAME" -name "kernels.cfg" -exec sed -i \
        -e "s/misobasedir=[^ ]*/misobasedir=${DISTRONAME}/g" \
        -e "s/misolabel=[^ ]*/misolabel=${VOL_ID}/g" {} +
    # No biglinux profile ships a grub-fix.sh, so this pass currently matches
    # nothing. It stays for the bigcommunity profiles, which are not in this
    # checkout and are still awaiting a validation build; drop it once one has
    # confirmed they carry no such file either. The pattern requires the two
    # settings adjacent, which is how grub-fix.sh wrote them and why this is a
    # separate expression rather than the two above.
    find "$PROFILES_ROOT/$DISTRONAME" -name "grub-fix.sh" -exec sed -i \
        "s|misobasedir=[^ ]* misolabel=[^ ]*|misobasedir=${DISTRONAME} misolabel=${VOL_ID}|g" {} +

    find "$PROFILES_ROOT/$DISTRONAME" -name "variable.cfg" -exec sed -i \
        "s#grub_theme=/boot/grub/themes/[^/]*/theme.txt#grub_theme=/boot/grub/themes/${DISTRONAME}-live/theme.txt#g" {} +
    find "$PROFILES_ROOT/$DISTRONAME" -name "grub.cfg" -exec sed -i \
        "s#theme=(\$root)/boot/grub/themes/[^/]*/theme.txt#theme=(\$root)/boot/grub/themes/${DISTRONAME}-live/theme.txt#g" {} +

    sed -i "s/label=.*/label=${VOL_ID}/" "$PROFILE_PATH_EDITION/profile.conf"
    assert_present "label=${VOL_ID}" "$PROFILE_PATH_EDITION/profile.conf"

    select_kernel_packages

    msg "Writing /etc/big-release"
    local release_file="$PROFILE_PATH_EDITION/root-overlay/etc/big-release"
    mkdir -p "$(dirname "$release_file")"
    {
        echo "BUILD_RELEASE=$RELEASE_TAG"
        echo "BUILD_BRANCH=$DISTRO_BRANCH"
        echo "EDITION=$EDITION"
        echo "UNIX_TIMESTAMP=$UNIX_TIMESTAMP"
    } >>"$release_file"
}

select_kernel_packages() {
    msg "Selecting kernel linux${KERNEL_NAME} in the package lists"
    local pkg_file
    for pkg_file in "$PROFILE_PATH_EDITION"/Packages-*; do
        # Drop any kernel the profile hardcodes, then fill the KERNEL
        # placeholders (KERNEL, KERNEL-headers, KERNEL-nvidia, ...).
        sed -i '/^linux[0-9]/d; /^linux-latest/d' "$pkg_file"
        # The Big kernels have no nvidia-470xx module: its lines would name a
        # package no repository has, and its tools a driver that cannot load.
        if [[ $KERNEL_NAME == -big* ]]; then
            sed -i '/470xx/d' "$pkg_file"
        fi
        # The driver step installs a module for the series it finds installed,
        # so its own repository holds series packages, never meta packages.
        if [[ -n $KERNEL_META && ${pkg_file##*/} != Packages-Mhwd ]]; then
            # The series is listed too, so the installed system has it
            # explicitly installed from the start and keeps it when the meta
            # package moves on.
            sed -i -e "s/^KERNEL$/${KERNEL_META}\nlinux${KERNEL_NAME}/" \
                -e "s/^KERNEL-headers$/${KERNEL_META}-headers\nlinux${KERNEL_NAME}-headers/" \
                -e "s/^KERNEL\b/${KERNEL_META}/" "$pkg_file"
        else
            sed -i "s/^KERNEL\b/linux${KERNEL_NAME}/" "$pkg_file"
        fi
    done
    # Every placeholder must be gone: a leftover literal "KERNEL" line makes
    # pacman fail deep inside the chroot, an hour into the build.
    assert_absent '^KERNEL' "$PROFILE_PATH_EDITION"/Packages-*
}

#--- build and output ---------------------------------------------------------

run_build() {
    command -v buildiso &>/dev/null || die "buildiso not found (manjaro-tools-iso)"
    msg "buildiso -p $EDITION -b $MANJARO_BRANCH -k linux${KERNEL_NAME}"
    # No -f: with it manjaro-tools sets extra=true and installs every
    # `>extra` line of the profile's Packages-* files.
    LC_ALL=C buildiso -p "$EDITION" -b "$MANJARO_BRANCH" -k "linux${KERNEL_NAME}"
}

collect_output() {
    local product flavour tier iso_path pkgs_path kernel_suffix
    # This is the published name, and this is the only place that decides it:
    # every publisher -- the GitLab pipeline, the GitHub workflow, the Build ISO
    # GUI -- ships the file under the name written here. A second opinion
    # downstream is how an ISO built from Manjaro unstable once got published,
    # with a torrent, under the release name.
    #
    # kde carries no flavour segment because it is the default edition, and
    # xivastudio is its own product rather than a BigLinux flavour. Anything
    # else has its edition inserted as a segment.
    case "$EDITION" in
        kde) product="$DISTRONAME"; flavour="" ;;
        xivastudio) product="xivastudio"; flavour="" ;;
        *) product="$DISTRONAME"; flavour="_${EDITION}" ;;
    esac

    # Both branches vote, and Manjaro's is asked first: a non-stable Manjaro
    # makes the build a development one whatever our own branch says.
    case "$MANJARO_BRANCH/$REQUESTED_BRANCH" in
        unstable/*) tier="_DEVELOPMENT${flavour}_ManUnstable" ;;
        testing/*) tier="_DEVELOPMENT${flavour}_ManTesting" ;;
        stable/development) tier="_DEVELOPMENT${flavour}" ;;
        stable/testing) tier="_TESTING${flavour}" ;;
        stable/stable) tier="${flavour}" ;;
        # Unreachable: the branch values are validated above. Kept so a new
        # branch name cannot silently produce a nameless tier.
        *) die "no ISO tier for $MANJARO_BRANCH/$REQUESTED_BRANCH" ;;
    esac
    if [[ -n "${LOCAL_REPO:-}" ]]; then
        tier="_LOCAL${tier}"
    fi

    iso_path=$(find /var/cache/manjaro-tools/iso -type f -name '*.iso' | head -n1)
    pkgs_path=$(find /var/cache/manjaro-tools/iso -type f -name '*-pkgs.txt' | head -n1)
    [[ -n "$iso_path" ]] || die "buildiso finished but produced no ISO"

    # The kernel id is always the last _-separated token of the ISO name:
    # k612, k71 or big72.
    if [[ "$KERNEL_NAME" == -big* ]]; then
        kernel_suffix="${KERNEL_NAME#-}"
    else
        kernel_suffix="k${KERNEL_NAME}"
    fi
    # RELEASE_TAG may carry a time (the GUI sends %Y-%m-%d_%H-%M); the name
    # keeps the date alone, while /etc/big-release records it in full.
    ISO_BASENAME="${product}${tier}_${RELEASE_TAG%%_*}_${kernel_suffix}.iso"

    msg "Moving ISO to $WORK_PATH/$ISO_BASENAME"
    mv -f "$iso_path" "$WORK_PATH/$ISO_BASENAME"
    if [[ -n "$pkgs_path" ]]; then
        mv -f "$pkgs_path" "$WORK_PATH/$ISO_BASENAME.pkgs"
    fi
}

#--- main ---------------------------------------------------------------------

main() {
    read_inputs "$@"
    validate_inputs

    local start=$SECONDS
    msg "Building $DISTRONAME/$EDITION (kernel=$KERNEL manjaro=$MANJARO_BRANCH ${DISTRONAME}=$DISTRO_BRANCH community-testing=$COMMUNITY_TESTING mesa=$MESA secureboot=$SECUREBOOT)"
    resolve_kernel
    prepare_host
    configure_build_repos
    patch_manjaro_tools
    if [[ "$SECUREBOOT" == "true" ]]; then
        install_secureboot_loader
        use_secureboot_loader /usr/lib/manjaro-tools/util-iso-boot.sh
    fi
    configure_profile
    run_build
    collect_output
    msg "Finished in $(((SECONDS - start) / 60)) min: $WORK_PATH/$ISO_BASENAME"
}

# Only when run, not when sourced, so the tests can source this file and call a
# single stage with fixtures instead of matching the source text.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
