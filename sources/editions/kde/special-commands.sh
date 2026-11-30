#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Runs from the repository root. The workflow invokes this with bash, so it
# does not inherit the step's -e: without this line a failed sed is invisible
# and a half-built profile gets committed.
set -euo pipefail

# Graft three sections of Manjaro's own KDE Packages-Desktop onto ours.
#
# Packages-Desktop is the one list with no Manjaro base: the workflow writes
# Desktop-add over it instead of appending to upstream. These three sections
# are the parts we do want from upstream, all but the libva-mesa-driver names
# dropped below -- this is where the printing stack and the Intel VA-API
# drivers come from, so look here before concluding a package is missing from
# Desktop-add.
#
# Sections run from an exact header down to the first blank line (including
# whitespace-only lines). Validate every section before appending any of them:
# a renamed header must not silently produce an incomplete desktop profile.
upstreamDesktop=manjaro-iso-profiles/manjaro/kde/Packages-Desktop
generatedDesktop=biglinux/kde/Packages-Desktop

sections=(
    "## Printing"
    "## Graphics"
    "## Misc"
)
sectionContents=()
for section in "${sections[@]}"; do
    content=$(sed -n "/^${section}[[:space:]]*$/,/^[[:space:]]*$/p" "$upstreamDesktop")
    if [[ -z "$content" ]]; then
        printf 'ERROR: missing section "%s" in %s\n' "$section" "$upstreamDesktop" >&2
        exit 1
    fi
    # Upstream legitimately leaves Misc empty. The other sections must still
    # carry package entries, not just a header and comments.
    if [[ "$section" != "## Misc" ]] && ! grep -q '^[[:space:]]*[^#[:space:]]' <<< "$content"; then
        printf 'ERROR: no packages in section "%s" in %s\n' "$section" "$upstreamDesktop" >&2
        exit 1
    fi
    sectionContents+=("$content")
done
# Command substitution strips trailing newlines; restore the section separator.
printf '%s\n\n' "${sectionContents[@]}" >> "$generatedDesktop"

# Mesa ships the VA-API driver: libva-mesa-driver and its lib32 name resolve
# only through Mesa's provides.
sed -i -E '/^(>multilib )?(lib32-)?libva-mesa-driver$/d' "$generatedDesktop"

# BigLinux KDE installs its drivers with big-driver-manager-cli (live session
# and installer), not mhwd. XivaStudio keeps mhwd for now, so this lives here
# and not in sources/common: mhwd-live stays off in the live session, and the
# offline repository drops what only mhwd's old configurations used. The Xorg
# video drivers go too: nothing runs an Xorg session on Plasma 6.8.
sed -i "s/^disable_systemd_live=('/disable_systemd_live=('mhwd-live' '/" biglinux/kde/profile.conf
grep -q "^disable_systemd_live=('mhwd-live'" biglinux/kde/profile.conf
grep -vE '(^|[[:space:]])(KERNEL-bbswitch|bumblebee|primus|lib32-primus|libxvmc|xf86-video-(amdgpu|ati|dummy|fbdev|intel|nouveau|sisusb|vesa|voodoo))$' \
    biglinux/kde/Packages-Mhwd > biglinux/kde/Packages-Mhwd.new
mv biglinux/kde/Packages-Mhwd.new biglinux/kde/Packages-Mhwd

# BigLinux KDE boots Plasma on Wayland only and logs in with Plasma Login,
# which needs no X server: SDDM depends on xorg-server. Its boot menu replaces
# the common one, and the common SDDM files go. XivaStudio keeps the common
# files.
# kept: whole copies, so the shipped KDE files read as they are instead of as
# sed edits of the common ones; a fix to grub.cfg in sources/common must be
# made in editions/kde/overlays as well.
cp -r sources/editions/kde/overlays/live/. biglinux/kde/live-overlay/
rm -r biglinux/kde/root-overlay/etc/sddm.conf biglinux/kde/root-overlay/etc/sddm.conf.d \
    biglinux/kde/live-overlay/etc/sddm.conf biglinux/kde/live-overlay/etc/sddm.conf.d
rm biglinux/kde/root-overlay/etc/pam.d/sddm
rmdir biglinux/kde/root-overlay/etc/pam.d
sed -i 's/^displaymanager="sddm"$/displaymanager="plasmalogin"/' biglinux/kde/profile.conf
grep -qx 'displaymanager="plasmalogin"' biglinux/kde/profile.conf
# The live session needs the biglinux-livecd that starts it from Plasma Login
# and has the installer enable Plasma Login; the installer-only entry, the one
# that starts it in kwin_wayland; and the text-mode and media-check entries,
# the one that keeps systemd.unit and checksum off the installed kernel line.
sed -i 's/^biglinux-livecd>=.*/biglinux-livecd>=26.11.30-2013/' biglinux/kde/Packages-Live
grep -qx 'biglinux-livecd>=26.11.30-2013' biglinux/kde/Packages-Live
