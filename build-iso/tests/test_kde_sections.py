# SPDX-License-Identifier: GPL-3.0-or-later
"""Upstream section changes must fail before modifying the generated profile."""

import subprocess

import pytest
from conftest import SCRIPTS

SCRIPT = SCRIPTS.parent / "sources/editions/kde/special-commands.sh"
SECTIONS = {
    "## Printing": "cups\n",
    "## Graphics": "libva-intel-driver\nmesa-utils\n",
    "## Misc": "vulkan-tools\n",
}
BASE = "# BigLinux desktop\nplasma-desktop\n"
PROFILE = 'displaymanager="sddm"\n' "disable_systemd_live=('systemd-userdbd' 'mirrors-live')\n"
MHWD = (
    "KERNEL-bbswitch\n>multilib lib32-primus\nprimus\nbumblebee\n"
    "xf86-video-intel\nxf86-video-sisusb\nxf86-video-voodoo\nxf86-video-dummy\n"
    ">nonfree_x86_64 KERNEL-nvidia-open\nnvidia-prime\nxf86-video-amdgpu\n"
    "xf86-video-ati\nxf86-video-fbdev\nxf86-video-nouveau\nxf86-video-vesa\n"
    "libxvmc\nxf86-input-vmmouse\n"
)
LIVE = "calamares\nbiglinux-livecd>=26.10.19-0000\nmemtest86+\n"


def run_sections(tmp_path, source):
    upstream = tmp_path / "manjaro-iso-profiles/manjaro/kde/Packages-Desktop"
    upstream.parent.mkdir(parents=True)
    upstream.write_text(source, encoding="utf-8")
    generated = tmp_path / "biglinux/kde/Packages-Desktop"
    generated.parent.mkdir(parents=True)
    generated.write_text(BASE, encoding="utf-8")
    # The rest of a generated edition the script also edits.
    (generated.parent / "profile.conf").write_text(PROFILE, encoding="utf-8")
    (generated.parent / "Packages-Mhwd").write_text(MHWD, encoding="utf-8")
    (generated.parent / "Packages-Live").write_text(LIVE, encoding="utf-8")
    # The common overlays' SDDM files, which KDE drops.
    pam = generated.parent / "root-overlay/etc/pam.d/sddm"
    pam.parent.mkdir(parents=True)
    pam.write_text("#%PAM-1.0\n", encoding="utf-8")
    for overlay in ("root", "live"):
        settings = generated.parent / f"{overlay}-overlay/etc/sddm.conf.d/kde_settings.conf"
        settings.parent.mkdir(parents=True)
        settings.write_text("common\n", encoding="utf-8")
        (settings.parent.parent / "sddm.conf").write_text("common\n", encoding="utf-8")
    own = tmp_path / "sources/editions/kde/overlays/live/etc/plasmalogin.conf"
    own.parent.mkdir(parents=True)
    own.write_text("kde live\n", encoding="utf-8")
    proc = subprocess.run(
        ["bash", str(SCRIPT)], cwd=tmp_path, env={"PATH": "/usr/bin:/bin"},
        capture_output=True, text=True, check=False,
    )
    return proc, generated


def upstream_text(sections):
    return "".join(f"{header}\n{packages}\n" for header, packages in sections.items())


@pytest.mark.parametrize("final_newline", [False, True])
def test_all_sections_are_copied(tmp_path, final_newline):
    source = upstream_text(SECTIONS)
    if not final_newline:
        source = source.rstrip("\n")
    proc, generated = run_sections(tmp_path, source)
    assert proc.returncode == 0, proc.stderr
    expected = BASE + upstream_text(SECTIONS)
    assert generated.read_text(encoding="utf-8").rstrip("\n") == expected.rstrip("\n")


@pytest.mark.parametrize("header,problem", [
    (header, problem)
    for header in SECTIONS
    for problem in ["missing", "empty", "comments-only"]
    if header != "## Misc" or problem == "missing"
])
def test_invalid_sections_fail_without_partial_output(tmp_path, header, problem):
    sections = SECTIONS.copy()
    if problem == "missing":
        del sections[header]
    elif problem == "empty":
        sections[header] = ""
    else:
        sections[header] = "# no packages here\n   # another comment\n"
    proc, generated = run_sections(tmp_path, upstream_text(sections))
    assert proc.returncode != 0
    assert header in proc.stderr
    assert "Packages-Desktop" in proc.stderr
    assert generated.read_text(encoding="utf-8") == BASE


@pytest.mark.parametrize("misc", ["", "# no miscellaneous packages\n"])
def test_misc_may_be_empty_as_in_the_current_upstream_profile(tmp_path, misc):
    sections = SECTIONS.copy()
    sections["## Printing"] = ">extra manjaro-printer\n>extra gtk3-print-backends\n"
    sections["## Misc"] = misc
    proc, generated = run_sections(tmp_path, upstream_text(sections))
    assert proc.returncode == 0, proc.stderr
    expected = BASE + upstream_text(sections)
    assert generated.read_text(encoding="utf-8").rstrip("\n") == expected.rstrip("\n")


def test_a_commented_reference_is_not_a_section_header(tmp_path):
    source = upstream_text(SECTIONS).replace("## Printing\n", "# renamed ## Printing\n")
    proc, generated = run_sections(tmp_path, source)
    assert proc.returncode != 0
    assert generated.read_text(encoding="utf-8") == BASE


def test_whitespace_only_lines_end_a_section(tmp_path):
    source = upstream_text(SECTIONS).replace("\n\n", "\n \t\n")
    proc, generated = run_sections(tmp_path, source)
    assert proc.returncode == 0, proc.stderr
    lines = generated.read_text(encoding="utf-8").splitlines()
    for header, packages in SECTIONS.items():
        assert lines.count(header) == 1
        for package in packages.splitlines():
            assert lines.count(package) == 1


def test_kde_installs_drivers_without_mhwd(tmp_path):
    """big-driver-manager-cli replaces mhwd on KDE: mhwd-live stays off and
    the offline repository drops what only mhwd's old configurations used,
    the Xorg video drivers among them. xf86-input-vmmouse stays because
    big-driver-manager-cli installs it on VMware guests. XivaStudio keeps
    mhwd, which is why this is not in sources/common."""
    sections = {header: "pkg" for header in SECTIONS}
    proc, generated = run_sections(tmp_path, upstream_text(sections))
    assert proc.returncode == 0, proc.stderr
    profile = (generated.parent / "profile.conf").read_text(encoding="utf-8").splitlines()
    assert profile[1].startswith("disable_systemd_live=('mhwd-live' 'systemd-userdbd'")
    mhwd = (generated.parent / "Packages-Mhwd").read_text(encoding="utf-8").split("\n")
    assert [line for line in mhwd if line] == [
        ">nonfree_x86_64 KERNEL-nvidia-open",
        "nvidia-prime",
        "xf86-input-vmmouse",
    ]


def test_kde_keeps_wayland_only_changes(tmp_path):
    """KDE logs in with Plasma Login, which needs no X server: the common SDDM
    files go, the live session takes KDE's own autologin, and the Wayland-only
    live session needs a newer biglinux-livecd. XivaStudio keeps SDDM, which is
    why this is not in sources/common."""
    sections = {header: "pkg" for header in SECTIONS}
    proc, generated = run_sections(tmp_path, upstream_text(sections))
    assert proc.returncode == 0, proc.stderr
    live = (generated.parent / "Packages-Live").read_text(encoding="utf-8").splitlines()
    assert live == ["calamares", "biglinux-livecd>=26.11.30-2013", "memtest86+"]
    profile = (generated.parent / "profile.conf").read_text(encoding="utf-8").splitlines()
    assert profile[0] == 'displaymanager="plasmalogin"'
    assert not (generated.parent / "root-overlay/etc/pam.d").exists()
    for overlay in ("root", "live"):
        etc = generated.parent / f"{overlay}-overlay/etc"
        assert sorted(path.name for path in etc.iterdir() if "sddm" in path.name) == []
    plasmalogin = generated.parent / "live-overlay/etc/plasmalogin.conf"
    assert plasmalogin.read_text(encoding="utf-8") == "kde live\n"


def test_libva_mesa_driver_is_dropped(tmp_path):
    """Mesa ships the VA-API driver; the old names only resolve through provides."""
    sections = SECTIONS.copy()
    sections["## Graphics"] = (
        ">multilib lib32-libva-intel-driver\n>multilib lib32-libva-mesa-driver\n"
        "libva-intel-driver\nlibva-mesa-driver\n"
    )
    proc, generated = run_sections(tmp_path, upstream_text(sections))
    assert proc.returncode == 0, proc.stderr
    lines = generated.read_text(encoding="utf-8").splitlines()
    assert ">multilib lib32-libva-intel-driver" in lines
    assert "libva-intel-driver" in lines
    assert not [line for line in lines if "libva-mesa-driver" in line]
