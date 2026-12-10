# SPDX-License-Identifier: GPL-3.0-or-later
# The KERNEL placeholders in the package lists: a line that starts with one
# names the kernel here; one behind a repository prefix (">nonfree_x86_64
# KERNEL-nvidia") is filled later by manjaro-tools.
#
# The Big kernels are built without an nvidia-470xx module, so an ISO with one
# of them drops the 470xx lines; any other kernel keeps them.

import subprocess

from conftest import SCRIPTS

ENGINE = SCRIPTS / "build-iso.sh"

MHWD = """>multilib lib32-nvidia-470xx-utils
>nonfree_x86_64 KERNEL-nvidia
>nonfree_x86_64 KERNEL-nvidia-470xx
>nonfree_x86_64 nvidia-470xx-utils
>nonfree_x86_64 libxnvctrl-470xx
KERNEL-headers
"""


def select(tmp_path, kernel_name):
    edition = tmp_path / "kde"
    edition.mkdir()
    (edition / "Packages-Mhwd").write_text(MHWD, encoding="utf-8")
    proc = subprocess.run(
        ["bash", "-c", f'source "{ENGINE}"\nmsg() {{ :; }}\nKERNEL_NAME={kernel_name}\nselect_kernel_packages\n'],
        check=False,
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin", "PROFILE_PATH_EDITION": str(edition)},
    )
    assert proc.returncode == 0, proc.stderr
    return (edition / "Packages-Mhwd").read_text(encoding="utf-8").splitlines()


def test_big_kernel_drops_nvidia_470xx(tmp_path):
    assert select(tmp_path, "-big72") == [">nonfree_x86_64 KERNEL-nvidia", "linux-big72-headers"]


def test_other_kernels_keep_nvidia_470xx(tmp_path):
    assert select(tmp_path, "618") == [
        ">multilib lib32-nvidia-470xx-utils",
        ">nonfree_x86_64 KERNEL-nvidia",
        ">nonfree_x86_64 KERNEL-nvidia-470xx",
        ">nonfree_x86_64 nvidia-470xx-utils",
        ">nonfree_x86_64 libxnvctrl-470xx",
        "linux618-headers",
    ]


def test_big_lts_installs_the_meta_packages(tmp_path):
    edition = tmp_path / "kde"
    edition.mkdir()
    (edition / "Packages-Root").write_text("KERNEL\nKERNEL-headers\n", encoding="utf-8")
    (edition / "Packages-Mhwd").write_text("KERNEL-broadcom-wl\n", encoding="utf-8")
    script = f'source "{ENGINE}"\nmsg() {{ :; }}\nKERNEL_NAME=-big73\nKERNEL_META=linux-big-lts\nselect_kernel_packages\n'
    proc = subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin", "PROFILE_PATH_EDITION": str(edition)},
    )

    assert proc.returncode == 0, proc.stderr
    assert (edition / "Packages-Root").read_text(encoding="utf-8").splitlines() == [
        "linux-big-lts",
        "linux-big73",
        "linux-big-lts-headers",
        "linux-big73-headers",
    ]
    # The driver step installs a module for the series it finds installed.
    assert (edition / "Packages-Mhwd").read_text(encoding="utf-8").splitlines() == ["linux-big73-broadcom-wl"]
