# SPDX-License-Identifier: GPL-3.0-or-later
# basestrap installs every chroot with one pacman transaction; a download the
# server cuts fails it before anything is installed. retry_interrupted_downloads
# makes basestrap run the transaction again for that failure only. The tests
# patch a stub carrying basestrap's install block and run it with a fake pacman.

import re
import subprocess
from pathlib import Path

import pytest

from conftest import SCRIPTS

ENGINE = SCRIPTS / "build-iso.sh"

# The install block as manjaro-tools-base-git 0.15.13 ships it in basestrap.
BASESTRAP = """\
#!/bin/bash
die() { printf 'die: %s\\n' "$1"; exit 1; }
warning() { printf 'warning: %s\\n' "$1"; }
msg2() { :; }
newroot=/new/root
pacman_args=(base --noconfirm)

msg2 'Installing packages to %s' "$newroot"
if ! pacman -r "$newroot" -Sy "${pacman_args[@]}"; then
    die 'Failed to install packages to new root'
fi
echo installed
"""

# pacman 7.1's output after an HTTP/2 stream reset; the final error varies,
# the per-file line does not.
DOWNLOAD_ERROR = (
    "error: failed retrieving file 'linux-big73-7.3.8-2-x86_64.pkg.tar.zst' from"
    " packages.biglinux.com.br : HTTP/2 stream 3 reset by server (error 0x1 PROTOCOL_ERROR)\n"
    "error: failed to commit transaction (download library error)"
)
SKIPPED_MIRROR_ERROR = (
    "error: failed retrieving file 'qt6-webengine-6.140.0-1-x86_64.pkg.tar.zst' from"
    " mirrors.manjaro.org : HTTP/2 stream 13 reset by server (error 0x1 PROTOCOL_ERROR)\n"
    "warning: too many errors from mirrors.manjaro.org, skipping for the remainder"
    " of this transaction\n"
    "warning: failed to retrieve some files\n"
    "error: failed to commit transaction (unexpected error)"
)
CONFLICT_ERROR = "error: failed to commit transaction (conflicting files)"


def patch(tmp_path, text=BASESTRAP):
    basestrap = tmp_path / "basestrap"
    basestrap.write_text(text, encoding="utf-8")
    proc = subprocess.run(
        ["bash", "-c", f'source "{ENGINE}"\nretry_interrupted_downloads "{basestrap}"'],
        check=False,
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin"},
    )
    return proc, basestrap


def run_basestrap(directory, basestrap, failures):
    """Run basestrap with a pacman that prints each of *failures* once, then succeeds."""
    bin_dir = directory / "bin"
    bin_dir.mkdir()
    calls = directory / "calls"
    script = ["#!/bin/bash", f'echo "$*" >>"{calls}"', f'n=$(wc -l <"{calls}")']
    for number, error in enumerate(failures, start=1):
        message = directory / f"error-{number}"
        message.write_text(error + "\n", encoding="utf-8")
        script.append(f'if (( n == {number} )); then cat "{message}" >&2; exit 1; fi')
    script.append("exit 0")
    pacman = bin_dir / "pacman"
    pacman.write_text("\n".join(script) + "\n", encoding="utf-8")
    pacman.chmod(0o755)
    proc = subprocess.run(
        ["bash", str(basestrap)],
        check=False,
        capture_output=True,
        text=True,
        env={"PATH": f"{bin_dir}:/usr/bin:/bin"},
    )
    lines = calls.read_text(encoding="utf-8").splitlines() if calls.exists() else []
    return proc, lines


@pytest.mark.parametrize(
    ("failures", "installed", "attempts"),
    [
        ([], True, 1),
        ([DOWNLOAD_ERROR], True, 2),
        ([DOWNLOAD_ERROR] * 4, True, 5),
        ([DOWNLOAD_ERROR] * 5, False, 5),
        ([CONFLICT_ERROR], False, 1),
        ([DOWNLOAD_ERROR, CONFLICT_ERROR], False, 2),
        ([SKIPPED_MIRROR_ERROR], True, 2),
    ],
)
def test_only_an_interrupted_download_is_retried(
    exec_tmp_path, failures, installed, attempts
):
    proc, basestrap = patch(exec_tmp_path)
    assert proc.returncode == 0, proc.stderr

    run, calls = run_basestrap(exec_tmp_path, basestrap, failures)

    assert ("installed" in run.stdout) is installed, run.stdout + run.stderr
    assert (run.returncode == 0) is installed
    assert calls == ["--color=never -r /new/root -Sy base --noconfirm"] * attempts
    for error in failures[:attempts]:
        assert error in run.stderr


def test_a_changed_install_call_fails_the_build(tmp_path):
    changed = BASESTRAP.replace("-Sy", "-S")
    proc, basestrap = patch(tmp_path, changed)

    assert proc.returncode != 0
    assert "expected pacman call" in proc.stderr
    assert basestrap.read_text(encoding="utf-8") == changed


def test_the_patch_runs_during_the_build():
    source = ENGINE.read_text(encoding="utf-8")

    assert re.search(
        r"^\s+retry_interrupted_downloads /usr/bin/basestrap$", source, re.MULTILINE
    )


def test_the_real_basestrap_is_patched(tmp_path):
    # The check the stub cannot make: the installed basestrap still carries the
    # install block this engine replaces.
    installed = Path("/usr/bin/basestrap")
    if not installed.is_file():
        pytest.skip("manjaro-tools-base is not installed on this host")

    proc, basestrap = patch(tmp_path, installed.read_text(encoding="utf-8"))

    assert proc.returncode == 0, proc.stderr
    syntax = subprocess.run(
        ["bash", "-n", str(basestrap)], check=False, capture_output=True, text=True
    )
    assert syntax.returncode == 0, syntax.stderr
