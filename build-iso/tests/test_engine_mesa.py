# SPDX-License-Identifier: GPL-3.0-or-later
# The video driver.
#
# MESA=big (the default) installs mesa-big and lib32-mesa-big from the BigLinux
# repositories. They provide and conflict with Manjaro's mesa and the drivers
# split out of it, so a profile line naming one of those would make pacman
# install both and refuse the transaction.

import subprocess

from conftest import SCRIPTS

ENGINE = SCRIPTS / "build-iso.sh"

ROOT = """base
vulkan-intel
vulkan-radeon
vulkan-nouveau
vulkan-swrast
vulkan-tools
vulkan-mesa-layers
mesa-utils
"""
DESKTOP = "libva-mesa-driver\nmesa-demos\nvulkan-swrast # software\n"
MHWD = """>multilib lib32-vulkan-intel
>multilib lib32-vulkan-radeon
vulkan-icd-loader
vulkan-virtio
>nonfree_x86_64 KERNEL-nvidia
"""


def swap(tmp_path, **env):
    edition = tmp_path / "kde"
    edition.mkdir()
    for name, text in (("Packages-Root", ROOT), ("Packages-Desktop", DESKTOP), ("Packages-Mhwd", MHWD)):
        (edition / name).write_text(text, encoding="utf-8")
    proc = subprocess.run(
        ["bash", "-c", f'source "{ENGINE}"\nmsg() {{ :; }}\nswap_mesa\n'],
        check=False,
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin", "PROFILE_PATH_EDITION": str(edition), "KERNEL": "big", **env},
    )
    assert proc.returncode == 0, proc.stderr
    return {path.name: path.read_text(encoding="utf-8") for path in edition.iterdir()}


def packages(text):
    return [line for line in text.splitlines() if line]


def test_mesa_big_replaces_manjaro_drivers(tmp_path):
    lists = swap(tmp_path, MESA="big")

    assert packages(lists["Packages-Root"]) == ["base", "vulkan-tools", "mesa-utils", "mesa-big", "lib32-mesa-big"]
    assert packages(lists["Packages-Desktop"]) == ["mesa-demos"]
    assert packages(lists["Packages-Mhwd"]) == ["vulkan-icd-loader", ">nonfree_x86_64 KERNEL-nvidia"]


def test_manjaro_mesa_keeps_profile(tmp_path):
    lists = swap(tmp_path, MESA="manjaro")

    assert lists == {"Packages-Root": ROOT, "Packages-Desktop": DESKTOP, "Packages-Mhwd": MHWD}


def test_tkg_swap_wins_where_it_applies(tmp_path):
    lists = packages(swap(tmp_path, MESA="big", MESA_TKG="true", KERNEL="latest")["Packages-Root"])

    assert "mesa-tkg-stable" in lists
    assert "mesa-big" not in lists


def test_mesa_big_where_tkg_does_not_apply(tmp_path):
    lists = packages(swap(tmp_path, MESA="big", MESA_TKG="true", KERNEL="big")["Packages-Root"])

    assert "mesa-big" in lists
    assert "mesa-tkg-stable" not in lists
