# SPDX-License-Identifier: GPL-3.0-or-later
# build-local.sh drives the engine inside a container. These tests replace the
# container engine with a stub, so they exercise the wrapper's own logic (where
# the working copy goes, what it passes to the engine) without a 4-hour build.

import os
import subprocess

import pytest

from conftest import SCRIPTS

# A stand-in for podman: records its arguments and the files of the profiles
# copy it was handed, then produces the ISO the wrapper expects to find, inside
# whatever directory was bind-mounted to /build/output.
FAKE_ENGINE = """#!/usr/bin/env bash
set -euo pipefail
# The exit trap's `rm -f` of a build container that has already ended.
[ "$1" = rm ] && exit 1
printf '%s\\n' "$@" > "$RECORD_FILE"
for argument in "$@"; do
    case "$argument" in
        *:/build/iso-profiles)
            (cd "${argument%%:/build/iso-profiles}" && find . -type f) > "$RECORD_FILE.files"
            (cd "${argument%%:/build/iso-profiles}" && find . -printf '%m %p\\n') > "$RECORD_FILE.modes" ;;
    esac
done
outputDir=
while [ $# -gt 0 ]; do
    if [ "$1" = "-v" ]; then
        case "$2" in
            *:/build/output) outputDir=${2%%:/build/output} ;;
        esac
    fi
    shift
done
test -n "$outputDir"
touch "$outputDir/fake.iso"
"""


def _make_checkout(root):
    """A minimal iso-profiles checkout: the wrapper plus one profile."""
    checkout = root / "iso-profiles"
    (checkout / "build-iso").mkdir(parents=True)
    (checkout / "biglinux" / "kde").mkdir(parents=True)
    script = checkout / "build-iso" / "build-local.sh"
    script.write_text((SCRIPTS / "build-local.sh").read_text(encoding="utf-8"), encoding="utf-8")
    script.chmod(0o755)
    return checkout


def _fake_podman(root):
    """Put the stub first on PATH; returns where it will record its arguments.

    The wrapper prefers docker, so the stub answers to both names: a real
    docker later on PATH must never be reached.
    """
    bin_dir = root / "bin"
    bin_dir.mkdir()
    for name in ("docker", "podman"):
        fake = bin_dir / name
        fake.write_text(FAKE_ENGINE, encoding="utf-8")
        fake.chmod(0o755)
    return bin_dir, root / "podman-args"


def _run(checkout, bin_dir, record_file, *args):
    environment = dict(os.environ)
    environment["PATH"] = f"{bin_dir}{os.pathsep}{environment['PATH']}"
    environment["RECORD_FILE"] = str(record_file)
    return subprocess.run(
        ["bash", "build-iso/build-local.sh", *args],
        cwd=checkout,
        env=environment,
        capture_output=True,
        text=True,
    )


def test_the_default_output_directory_inside_the_checkout_still_builds(exec_tmp_path):
    # The documented invocation is `./build-iso/build-local.sh kde` from the
    # checkout, which puts the output in ./output -- inside the checkout. The
    # working copy therefore cannot live under the output directory: cp refuses
    # to copy a directory into itself and the build aborted before starting.
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "kde")

    assert result.returncode == 0, result.stderr
    assert (checkout / "output" / "fake.iso").exists()

    # The engine must have been handed a copy, not the checkout itself: it edits
    # the profile files in place.
    arguments = record_file.read_text(encoding="utf-8").splitlines()
    mounts = [value for value in arguments if value.endswith(":/build/iso-profiles")]
    assert mounts, arguments
    source = mounts[0].removesuffix(":/build/iso-profiles")
    assert not source.startswith(f"{checkout}{os.sep}")
    assert source != str(checkout)

    # And the copy is cleaned up on exit.
    assert not os.path.exists(source)


def test_the_selectors_reach_the_engine_as_environment(exec_tmp_path):
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "-m", "testing", "-b", "testing", "kde", "latest")

    assert result.returncode == 0, result.stderr
    arguments = record_file.read_text(encoding="utf-8").splitlines()
    assert "EDITION=kde" in arguments
    assert "KERNEL=latest" in arguments
    assert "MANJARO_BRANCH=testing" in arguments
    assert "BIGLINUX_BRANCH=testing" in arguments
    assert "WORK_PATH=/build/output" in arguments


def test_the_image_carries_its_registry(exec_tmp_path):
    # podman resolves a short name through unqualified-search-registries, and a
    # host with no containers-registries.conf has none: it refused
    # "talesam/community-build:latest" outright rather than trying Docker Hub,
    # so a local build died before pulling anything. Docker assumes Docker Hub,
    # which is why this only ever failed under podman.
    checkout = _make_checkout(exec_tmp_path)
    (checkout / "bigcommunity" / "cinnamon").mkdir(parents=True)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "cinnamon")

    assert result.returncode == 0, result.stderr
    arguments = record_file.read_text(encoding="utf-8").splitlines()
    images = [value for value in arguments if "community-build" in value]
    assert images == ["docker.io/talesam/community-build:latest"]


def test_an_explicit_image_is_used_as_given(exec_tmp_path):
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "-i", "localhost/my-build:dev", "kde")

    assert result.returncode == 0, result.stderr
    assert "localhost/my-build:dev" in record_file.read_text(encoding="utf-8").splitlines()


def test_the_container_runs_as_root(exec_tmp_path):
    # Both build images declare USER builduser and the engine refuses to run as
    # anyone else ("must run as root"), so a local build failed at the first
    # check, after pulling several GB.
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "kde")

    assert result.returncode == 0, result.stderr
    arguments = record_file.read_text(encoding="utf-8").splitlines()
    assert "--user" in arguments
    assert arguments[arguments.index("--user") + 1] == "0:0"


def test_community_testing_is_off_unless_asked_for(exec_tmp_path):
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "kde")
    assert result.returncode == 0, result.stderr
    assert "COMMUNITY_TESTING=false" in record_file.read_text(encoding="utf-8").splitlines()

    result = _run(checkout, bin_dir, record_file, "-t", "kde")
    assert result.returncode == 0, result.stderr
    assert "COMMUNITY_TESTING=true" in record_file.read_text(encoding="utf-8").splitlines()


def test_buildiso_works_on_volumes(exec_tmp_path):
    # buildiso stacks overlay mounts in its work directory, and the container's
    # overlay root cannot be an upperdir: the build died at the desktop image.
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "kde")

    assert result.returncode == 0, result.stderr
    arguments = record_file.read_text(encoding="utf-8").splitlines()
    mounts = [arguments[i + 1] for i, a in enumerate(arguments) if a == "--mount"]
    assert mounts == [
        "type=volume,destination=/var/lib/manjaro-tools/buildiso",
        "type=volume,destination=/var/cache/manjaro-tools/iso",
    ]


def test_the_copy_leaves_out_built_isos(exec_tmp_path):
    checkout = _make_checkout(exec_tmp_path)
    (checkout / "output").mkdir()
    (checkout / "output" / "old.iso").write_bytes(b"iso")
    (checkout / "biglinux" / "kde" / "profile.conf").write_text("x", encoding="utf-8")
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "kde")

    assert result.returncode == 0, result.stderr
    copied = (exec_tmp_path / "podman-args.files").read_text(encoding="utf-8").splitlines()
    assert "./biglinux/kde/profile.conf" in copied
    assert not [path for path in copied if path.startswith("./output/")]


def test_local_packages_reach_the_engine_read_only(exec_tmp_path):
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)
    local = exec_tmp_path / "packages"
    local.mkdir()
    (local / "pamac-12.1.0-176-x86_64.pkg.tar.zst").write_bytes(b"pkg")

    result = _run(checkout, bin_dir, record_file, "-l", str(local), "kde")

    assert result.returncode == 0, result.stderr
    arguments = record_file.read_text(encoding="utf-8").splitlines()
    assert "LOCAL_REPO=/build/local-repo" in arguments
    assert f"{local}:/build/local-repo:ro" in arguments


@pytest.mark.parametrize("make_directory", [True, False])
def test_a_local_directory_without_packages_is_refused_before_the_build(exec_tmp_path, make_directory):
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)
    local = exec_tmp_path / "packages"
    if make_directory:
        local.mkdir()

    result = _run(checkout, bin_dir, record_file, "-l", str(local), "kde")

    assert result.returncode != 0
    assert not record_file.exists()


def test_an_empty_local_directory_argument_is_refused(exec_tmp_path):
    # `-l "$PKGDEST"` with the variable unset must not become a plain build.
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, "-l", "", "kde")

    assert result.returncode != 0
    assert not record_file.exists()


@pytest.mark.parametrize(
    ("args", "kernel", "secureboot"),
    [
        (["kde"], "big-lts", "true"),
        (["kde", "big73"], "big73", "true"),
        (["-u", "kde"], "big-lts", "false"),
        (["-s", "kde"], "big-lts", "true"),
        # The signed loader starts only a Big kernel.
        (["kde", "lts"], "lts", "false"),
    ],
)
def test_big_kernels_boot_signed_by_default(exec_tmp_path, args, kernel, secureboot):
    checkout = _make_checkout(exec_tmp_path)
    bin_dir, record_file = _fake_podman(exec_tmp_path)

    result = _run(checkout, bin_dir, record_file, *args)

    assert result.returncode == 0, result.stderr
    arguments = record_file.read_text(encoding="utf-8").splitlines()
    assert f"KERNEL={kernel}" in arguments
    assert f"SECUREBOOT={secureboot}" in arguments


def test_the_copy_carries_the_modes_of_a_022_checkout(exec_tmp_path):
    # A clone or a build shell under umask 077 left the overlays 0600 in the
    # ISO, and pacman then failed for every account but root.
    checkout = _make_checkout(exec_tmp_path)
    overlay = checkout / "biglinux" / "kde" / "root-overlay" / "etc"
    overlay.mkdir(parents=True)
    (overlay / "mirrorcdn").write_text("x", encoding="utf-8")
    (overlay / "mirrorcdn").chmod(0o600)
    overlay.chmod(0o700)
    (checkout / "biglinux" / "kde" / "root-overlay").chmod(0o700)
    bin_dir, record_file = _fake_podman(exec_tmp_path)
    environment = dict(os.environ)
    environment["PATH"] = f"{bin_dir}{os.pathsep}{environment['PATH']}"
    environment["RECORD_FILE"] = str(record_file)

    result = subprocess.run(
        ["bash", "-c", "umask 077 && exec bash build-iso/build-local.sh kde"],
        cwd=checkout,
        env=environment,
        capture_output=True,
        text=True,
    )

    assert result.returncode == 0, result.stderr
    modes = dict(
        reversed(line.split(" ", 1))
        for line in (exec_tmp_path / "podman-args.modes").read_text(encoding="utf-8").splitlines()
    )
    assert modes["./biglinux/kde/root-overlay/etc/mirrorcdn"] == "644"
    assert modes["./biglinux/kde/root-overlay/etc"] == "755"
    assert modes["./build-iso/build-local.sh"] == "755"
