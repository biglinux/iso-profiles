# SPDX-License-Identifier: GPL-3.0-or-later
import re
import shutil
import subprocess
from pathlib import Path

import pytest
from conftest import SCRIPTS

PATCH = SCRIPTS / "miso-persistence.patch"
# The hook manjaro-tools installs, which buildiso patches.
UPSTREAM_HOOK = Path("/etc/initcpio/hooks/miso")
# The hook runs in the busybox ash mkinitcpio ships in the initramfs.
if Path("/usr/lib/initcpio/busybox").exists():
    SHELL = ["/usr/lib/initcpio/busybox", "ash"]
elif shutil.which("busybox"):
    SHELL = ["busybox", "ash"]
else:
    SHELL = ["bash"]


def _patched_function(name: str) -> str:
    """One function of the patched miso hook, read from the patch's new side."""
    new_side = [
        line[1:]
        for line in PATCH.read_text(encoding="utf-8").splitlines()
        if line[:1] in (" ", "+") and not line.startswith("+++")
    ]
    start = new_side.index(f"{name}() {{")
    end = new_side.index("}", start)
    return "\n".join(new_side[start : end + 1]) + "\n"


def _run_hook_function(root: Path, function: str, call: str, environment: str = "") -> subprocess.CompletedProcess:
    """Run a hook function with /run/miso under *root* and mount recorded, not done."""
    script = root / "hook.sh"
    script.write_text(
        "msg() { :; }\nsync() { :; }\n"
        'mount() { printf "%s\\n" "$*" >> "$MOUNT_LOG"; '
        '[[ -z "${FAIL_PERSISTENT_MOUNT:-}" || "$*" != *x-initrd.mount* ]]; }\n'
        + _patched_function(function).replace("/run/miso", str(root / "run"))
        + environment
        + call,
        encoding="utf-8",
    )
    return subprocess.run(
        [*SHELL, str(script)],
        capture_output=True,
        text=True,
        check=False,
        env={"PATH": "/usr/bin:/bin", "MOUNT_LOG": str(root / "mounts")},
    )


def test_home_seeding_per_user(tmp_path):
    # BigLinux and XivaStudio share one @home but have different live users;
    # a seed copy cut short by a power loss is redone on the next boot.
    home = tmp_path / "run" / "cowspace" / "@home"
    (home / "biglinux").mkdir(parents=True)
    (home / "biglinux" / "notes").write_text("kept", encoding="utf-8")
    (home / ".xivastudio.seed").mkdir()
    (home / ".xivastudio.seed" / "partial").write_text("", encoding="utf-8")
    image_home = tmp_path / "newroot" / "home"
    (image_home / "biglinux").mkdir(parents=True)
    (image_home / "biglinux" / ".bashrc").write_text("image", encoding="utf-8")
    (image_home / "xivastudio" / ".config").mkdir(parents=True)
    (image_home / "xivastudio" / ".config" / "plasmashellrc").write_text("skel", encoding="utf-8")

    result = _run_hook_function(tmp_path, "_mnt_persistent_home", f'_mnt_persistent_home "{tmp_path / "newroot"}"\n')

    assert result.returncode == 0, result.stderr
    assert sorted(path.name for path in home.iterdir()) == ["biglinux", "xivastudio"]
    assert sorted(path.name for path in (home / "biglinux").iterdir()) == ["notes"]
    assert (home / "xivastudio" / ".config" / "plasmashellrc").read_text(encoding="utf-8") == "skel"
    assert not (home / "xivastudio" / "partial").exists()
    assert (tmp_path / "mounts").read_text(encoding="utf-8").splitlines() == [f"--bind {home} {image_home}"]


def test_home_kept_when_copy_fails(tmp_path):
    # Out of space, or a filesystem without POSIX ownership: binding an @home
    # without the live user's home would leave the session with none.
    home = tmp_path / "run" / "cowspace" / "@home"
    unreadable = tmp_path / "newroot" / "home" / "biglinux" / ".config"
    unreadable.mkdir(parents=True)
    unreadable.chmod(0)
    try:
        result = _run_hook_function(tmp_path, "_mnt_persistent_home", f'_mnt_persistent_home "{tmp_path / "newroot"}"\n')
    finally:
        unreadable.chmod(0o755)

    assert result.returncode == 0, result.stderr
    assert not (home / "biglinux").exists()
    assert not (tmp_path / "mounts").exists()


@pytest.mark.parametrize(
    ("fail_persistent", "upper_dirs", "cow_device_after", "layer_named"),
    [
        ("", ["cowspace/@sys/uuid/x86_64/upper"], "/dev/disk/by-label/vtoycow", True),
        ("1", ["cowspace/@sys/uuid/x86_64/upper", "overlay_root/upper"], "", False),
    ],
)
def test_system_layer_falls_back_to_ram(tmp_path, fail_persistent, upper_dirs, cow_device_after, layer_named):
    # A read-only filesystem, or one that cannot hold an overlay upper layer,
    # must leave a booting system in RAM instead of no root at all.
    (tmp_path / "newroot").mkdir()
    environment = (
        "cow_device=/dev/disk/by-label/vtoycow\ncow_directory=@sys/uuid/x86_64\n"
        f"FAIL_PERSISTENT_MOUNT={fail_persistent}\n"
    )
    call = f'_mnt_overlayfs /lower "{tmp_path / "newroot"}" /\nprintf "%s" "${{cow_device:-}}" > "{tmp_path / "cow_device"}"\n'

    result = _run_hook_function(tmp_path, "_mnt_overlayfs", call, environment)

    assert result.returncode == 0, result.stderr
    mounts = (tmp_path / "mounts").read_text(encoding="utf-8").splitlines()
    run = tmp_path / "run"
    assert [re.search(r"upperdir=([^,]+)", mount)[1] for mount in mounts] == [str(run / d) for d in upper_dirs]
    assert (tmp_path / "cow_device").read_text(encoding="utf-8") == cow_device_after
    # The live session reads this file as "the system layer is persistent".
    assert (run / "cow_directory").exists() == layer_named


@pytest.mark.skipif(not UPSTREAM_HOOK.exists(), reason="manjaro-tools-iso-git is not installed")
@pytest.mark.parametrize(
    ("cow_label", "cowspace_mount"),
    [
        ("", "-t tmpfs -o size=256M,mode=0755 cowspace {run}/cowspace"),
        ("cow_label=vtoycow\n", "-o defaults {labels}/vtoycow {run}/cowspace"),
    ],
)
def test_persistence_only_when_asked(tmp_path, cow_label, cowspace_mount):
    # A filesystem labelled vtoycow is attached in both cases: only cow_label,
    # which Ventoy passes when its menu selects a backend, turns persistence on.
    hook = tmp_path / "miso"
    subprocess.run(
        ["patch", "--batch", "--fuzz=0", "--silent", "-o", str(hook), str(UPSTREAM_HOOK), str(PATCH)],
        check=True,
    )
    run = tmp_path / "run"
    labels = tmp_path / "by-label"
    labels.mkdir()
    (labels / "BIGLINUXLIVE").touch()
    (labels / "vtoycow").touch()
    (tmp_path / "newroot").mkdir()
    (run / "miso").mkdir(parents=True)
    script = tmp_path / "boot.sh"
    script.write_text(
        "msg() { :; }\nsync() { :; }\nmountpoint() { return 0; }\npoll_device() { return 0; }\n"
        "blkid() { echo 2026-10-03-12-00-00-00; }\n"
        'mount() { printf "%s\\n" "$*" >> "$MOUNT_LOG"; }\n'
        + hook.read_text(encoding="utf-8")
        .replace("/run/miso", str(run))
        .replace("/dev/disk/by-label", str(labels))
        + f"arch=x86_64\nmisolabel=BIGLINUXLIVE\n{cow_label}"
        + f'run_hook\nmiso_mount_handler "{tmp_path / "newroot"}"\n',
        encoding="utf-8",
    )

    result = subprocess.run(
        [*SHELL, str(script)],
        capture_output=True,
        text=True,
        check=False,
        env={"PATH": "/usr/bin:/bin", "MOUNT_LOG": str(tmp_path / "mounts")},
    )

    assert result.returncode == 0, result.stderr
    mounts = (tmp_path / "mounts").read_text(encoding="utf-8").splitlines()
    cowspace = [mount for mount in mounts if mount.endswith(f"{run}/cowspace")]
    assert cowspace == [cowspace_mount.format(run=run, labels=labels)]
