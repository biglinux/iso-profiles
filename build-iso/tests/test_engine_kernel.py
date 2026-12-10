# SPDX-License-Identifier: GPL-3.0-or-later
# The kernel selector.
#
# resolve_kernel turns a selector into the package the KERNEL placeholders are
# filled with. big is the BigLinux kernel: linux-big is a meta package in the
# BigLinux repositories whose version is the current series (1:7.2), and the
# ISO installs that series, linux-big72, with its linux-big72-* modules.

import io
import subprocess
import tarfile

import pytest
from conftest import SCRIPTS

ENGINE = SCRIPTS / "build-iso.sh"


def database(directory, section, *packages):
    """A pacman database: one <name>-<version>-<release>/desc per package."""
    with tarfile.open(directory / f"{section}.db", "w:gz") as archive:
        for package in packages:
            info = tarfile.TarInfo(f"{package}/desc")
            body = b"%NAME%\n"
            info.size = len(body)
            archive.addfile(info, io.BytesIO(body))


def resolve(kernel, databases, branch="stable", distroname="biglinux"):
    # The download is replaced by the fixture of the same section, if any.
    script = f"""
        source "{ENGINE}"
        msg() {{ :; }}
        fetch_biglinux_database() {{
            [[ -f "$DATABASES/$1.db" ]] || return 1
            cp "$DATABASES/$1.db" "$2"
        }}
        resolve_kernel
        printf '%s %s\\n' "$KERNEL_NAME" "$KERNEL_META"
    """
    return subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin",
            "KERNEL": kernel,
            "BIGLINUX_BRANCH": branch,
            "DISTRONAME": distroname,
            "DATABASES": str(databases),
        },
    )


@pytest.mark.parametrize("distroname", ["biglinux", "bigcommunity"])
def test_big_resolves_to_current_series(tmp_path, distroname):
    database(
        tmp_path,
        "biglinux-stable",
        "linux-big72-7.2.15-5",
        "linux-big-1:7.2-2",
        "linux-big-headers-1:7.2-2",
        "linux-big73-7.3.5-2",
    )

    proc = resolve("big", tmp_path, distroname=distroname)

    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.split() == ["-big72", "linux-big"]


def test_testing_series_overrides_stable(tmp_path):
    database(tmp_path, "biglinux-stable", "linux-big-1:7.2-2")
    database(tmp_path, "biglinux-testing", "linux-big-1:7.3-1")

    proc = resolve("big", tmp_path, branch="testing")

    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.split() == ["-big73", "linux-big"]


def test_testing_falls_back_to_stable(tmp_path):
    database(tmp_path, "biglinux-stable", "linux-big-1:7.2-2")
    database(tmp_path, "biglinux-testing", "linux-big73-7.3.6-1")

    proc = resolve("big", tmp_path, branch="testing")

    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.split() == ["-big72", "linux-big"]


def test_missing_linux_big_stops_build(tmp_path):
    database(tmp_path, "biglinux-stable", "linux-big72-7.2.15-5")

    proc = resolve("big", tmp_path)

    assert proc.returncode != 0
    assert "linux-big not found" in proc.stderr


def test_unreachable_repository_stops_build(tmp_path):
    proc = resolve("big", tmp_path)

    assert proc.returncode != 0
    assert "cannot download the biglinux-stable database" in proc.stderr


@pytest.mark.parametrize("branch,series", [("stable", "big72"), ("stable", "big73"), ("testing", "big74")])
def test_named_series_resolves(tmp_path, branch, series):
    database(tmp_path, "biglinux-stable", "linux-big-1:7.2-2", "linux-big72-7.2.15-5", "linux-big73-7.3.5-2")
    database(tmp_path, "biglinux-testing", "linux-big74-7.4.0-1")

    proc = resolve(series, tmp_path, branch=branch)

    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.strip() == f"-{series}"


def test_series_outside_branch_stops_build(tmp_path):
    # Only its modules are in stable: linux-big74 itself is still in testing.
    database(tmp_path, "biglinux-stable", "linux-big73-7.3.5-2", "linux-big74-headers-7.4.0-1")
    database(tmp_path, "biglinux-testing", "linux-big74-7.4.0-1")

    proc = resolve("big74", tmp_path)

    assert proc.returncode != 0
    assert "linux-big74 not found in the BigLinux stable repositories" in proc.stderr


@pytest.mark.parametrize("selector", ["bigger", "big7x", "bi"])
def test_unknown_selector_refused(tmp_path, selector):
    proc = resolve(selector, tmp_path)

    assert proc.returncode != 0
    assert "unsupported kernel selector" in proc.stderr


def test_big_lts_resolves_to_its_series(tmp_path):
    database(
        tmp_path,
        "biglinux-stable",
        "linux-big-1:7.4-1",
        "linux-big-lts-7.3-1",
        "linux-big-lts-headers-7.3-1",
        "linux-big73-7.3.8-1",
    )

    proc = resolve("big-lts", tmp_path)

    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.split() == ["-big73", "linux-big-lts"]


@pytest.mark.parametrize("built", [["7.3-1"], ["7.2-1", "7.3-1"], ["7.3-1", "7.10-1"]])
def test_big_lts_built_here_wins(tmp_path, built):
    database(tmp_path, "biglinux-stable", "linux-big-lts-7.2-1")
    local = tmp_path / "local"
    local.mkdir()
    for version in built:
        pkgdir = tmp_path / version
        pkgdir.mkdir()
        (pkgdir / ".PKGINFO").write_text(f"pkgname = linux-big-lts\npkgver = {version}\n", encoding="utf-8")
        subprocess.run(
            ["tar", "-cf", str(local / f"linux-big-lts-{version}-x86_64.pkg.tar"), "-C", str(pkgdir), ".PKGINFO"],
            check=True,
        )
    # The newest build wins whatever its file name sorts as.
    newest = "-big" + built[-1].split("-")[0].replace(".", "")
    script = f"""
        source "{ENGINE}"
        msg() {{ :; }}
        fetch_biglinux_database() {{ cp "$DATABASES/$1.db" "$2"; }}
        resolve_kernel
        printf '%s %s\\n' "$KERNEL_NAME" "$KERNEL_META"
    """
    proc = subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin",
            "KERNEL": "big-lts",
            "BIGLINUX_BRANCH": "stable",
            "DISTRONAME": "biglinux",
            "DATABASES": str(tmp_path),
            "LOCAL_REPO": str(local),
        },
    )

    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.split() == [newest, "linux-big-lts"]
