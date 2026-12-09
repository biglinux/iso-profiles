# SPDX-License-Identifier: GPL-3.0-or-later
# The repository list the build installs from.
#
# append_build_repos is its single owner. It used to share the job with the
# profiles' own user-repos.conf, which manjaro-tools concatenates onto the very
# file this function writes -- so [biglinux-stable] was declared twice and pacman
# refused the second copy with `could not register 'biglinux-stable' database`
# in the middle of a four-hour build.
#
# Order is the whole point of the function: pacman serves a package from the
# earliest section that has it, so these tests assert the sequence, not just the
# presence, of each repository.

from pathlib import Path
import subprocess

import pytest
from conftest import SCRIPTS

ENGINE = SCRIPTS / "build-iso.sh"


def sections(tmp_path, **env):
    """Run append_build_repos over an empty file and list the sections it wrote."""
    config = tmp_path / "pacman.conf"
    config.touch()
    script = f'source "{ENGINE}"\nappend_build_repos "{config}"\n'
    proc = subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin",
            "DISTRONAME": "biglinux",
            "BIGLINUX_BRANCH": "stable",
            "BIGCOMMUNITY_BRANCH": "stable",
            "BIGLINUX_REPO_HOST": "packages.biglinux.com.br",
            "COMMUNITY_REPO_HOST": "repo.communitybig.org",
            **env,
        },
    )
    assert proc.returncode == 0, proc.stderr
    written = config.read_text(encoding="utf-8")
    return [line.strip("[]") for line in written.splitlines() if line.startswith("[")], written


def test_biglinux_stable_builds_from_priority_stable_and_extra(tmp_path):
    # priority holds the BigLinux builds of packages Manjaro also has, so it has
    # to outrank everything (it replaced update-stable). extra (AUR and
    # third-party packages) always answers, below stable.
    listed, _ = sections(tmp_path)
    assert listed == ["biglinux-priority", "biglinux-stable", "biglinux-extra"]


def test_priority_goes_above_manjaros_core(tmp_path):
    # Appended after Manjaro's repositories it would never win: pacman takes a
    # package from the first section that has it.
    config = tmp_path / "pacman.conf"
    config.write_text("[options]\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n\n"
                      "[extra]\nInclude = /etc/pacman.d/mirrorlist\n", encoding="utf-8")
    script = f'source "{ENGINE}"\nappend_build_repos "{config}"\n'
    subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True,
                   env={"PATH": "/usr/bin:/bin", "DISTRONAME": "biglinux", "BIGLINUX_BRANCH": "stable",
                        "BIGCOMMUNITY_BRANCH": "stable", "BIGLINUX_REPO_HOST": "packages.biglinux.com.br",
                        "COMMUNITY_REPO_HOST": "repo.communitybig.org"})
    listed = [line.strip("[]") for line in config.read_text(encoding="utf-8").splitlines() if line.startswith("[")]
    assert listed == ["options", "biglinux-priority", "core", "extra", "biglinux-stable", "biglinux-extra"]


def test_biglinux_testing_is_inserted_above_stable(tmp_path):
    # BigLinux branches are additive: testing wins where it has a package and
    # stable still answers for everything else.
    listed, _ = sections(tmp_path, BIGLINUX_BRANCH="testing")
    assert listed == ["biglinux-priority", "biglinux-testing", "biglinux-stable", "biglinux-extra"]


def test_bigcommunity_keeps_its_own_repositories_between_the_two(tmp_path):
    listed, _ = sections(tmp_path, DISTRONAME="bigcommunity", BIGCOMMUNITY_BRANCH="testing")
    assert listed == [
        "biglinux-priority",
        "community-testing",
        "community-stable",
        "community-extra",
        "biglinux-stable",
        "biglinux-extra",
    ]


def test_the_development_repository_outranks_everything(tmp_path):
    listed, _ = sections(tmp_path, UNSTABLE_REPO_MIRROR="repo.example.org/x", UNSTABLE_REPO_NAME="pr9")
    assert listed[0] == "bigiborg-pr9"


def test_local_packages_go_above_priority_and_core(tmp_path):
    # pacman takes a package from the first section that has it: below
    # [biglinux-priority] the local build of a package priority also has lost.
    config = tmp_path / "pacman.conf"
    config.write_text("[options]\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n", encoding="utf-8")
    script = f'source "{ENGINE}"\nappend_build_repos "{config}"\n'
    subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True,
                   env={"PATH": "/usr/bin:/bin", "DISTRONAME": "biglinux", "BIGLINUX_BRANCH": "stable",
                        "BIGCOMMUNITY_BRANCH": "stable", "BIGLINUX_REPO_HOST": "packages.biglinux.com.br",
                        "COMMUNITY_REPO_HOST": "repo.communitybig.org", "LOCAL_REPO": "/build/local-repo"})
    written = config.read_text(encoding="utf-8")
    listed = [line.strip("[]") for line in written.splitlines() if line.startswith("[")]
    assert listed[:4] == ["options", "biglinux-local", "biglinux-priority", "core"]
    # makepkg signs nothing, so only this section trusts unsigned packages.
    assert "[biglinux-local]\nSigLevel = Optional\nServer = file:///var/cache/biglinux-local\n" in written
    assert written.count("SigLevel = Optional") == 1


def test_no_repository_is_declared_twice(tmp_path):
    # The defect this file exists for: a name appearing in two sections is a
    # database pacman declines to register, and the build carries on without it.
    listed, _ = sections(tmp_path, DISTRONAME="bigcommunity", BIGLINUX_BRANCH="testing",
                         BIGCOMMUNITY_BRANCH="testing")
    assert len(listed) == len(set(listed))


@pytest.mark.parametrize("host_var,host", [
    ("BIGLINUX_REPO_HOST", "mirror.example.org"),
    ("COMMUNITY_REPO_HOST", "community.example.org"),
])
def test_a_fork_builds_from_its_own_host(tmp_path, host_var, host):
    # So an ISO built from a fork's repositories also updates from them.
    _, written = sections(tmp_path, DISTRONAME="bigcommunity", **{host_var: host})
    assert f"https://{host}/" in written


def test_the_arch_variable_reaches_pacman_unexpanded(tmp_path):
    # `$arch` is pacman's own variable; expanded here every Server line would
    # point at a directory that does not exist.
    _, written = sections(tmp_path)
    assert written.count("/$arch") == 3


# The repository list the *installed* system gets.
#
# These cover the half append_build_repos does not: the pacman.conf copied into
# the ISO. The profile stopped shipping [biglinux-stable] on the understanding
# that the engine wrote it, but only the build configuration ever received it,
# so every community ISO installed without the repository its BigLinux packages
# update from -- for five months, silently, because nothing asserted it.


def installed_sections(tmp_path, **env):
    """Run append_installed_repos and list the sections it wrote."""
    config = tmp_path / "installed-pacman.conf"
    config.touch()
    script = f'source "{ENGINE}"\nappend_installed_repos "{config}"\n'
    proc = subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin",
            "DISTRONAME": "bigcommunity",
            "BIGLINUX_BRANCH": "stable",
            "BIGCOMMUNITY_BRANCH": "stable",
            "BIGLINUX_REPO_HOST": "packages.biglinux.com.br",
            "COMMUNITY_REPO_HOST": "repo.communitybig.org",
            **env,
        },
    )
    assert proc.returncode == 0, proc.stderr
    written = config.read_text(encoding="utf-8")
    return [line.strip("[]") for line in written.splitlines() if line.startswith("[")], written


def test_the_installed_system_always_gets_both_stable_repositories(tmp_path):
    # Every community ISO installs BigLinux packages, so a system without
    # biglinux-stable cannot update the packages it was installed with.
    listed, _ = installed_sections(tmp_path)
    assert listed == ["community-stable", "community-extra", "biglinux-stable", "biglinux-extra"]


def test_the_installed_system_keeps_stable_when_community_is_testing(tmp_path):
    listed, _ = installed_sections(tmp_path, BIGCOMMUNITY_BRANCH="testing")
    assert listed == ["community-testing", "community-stable", "community-extra", "biglinux-stable", "biglinux-extra"]


def test_the_installed_system_keeps_stable_when_biglinux_is_testing(tmp_path):
    listed, _ = installed_sections(tmp_path, BIGLINUX_BRANCH="testing")
    assert listed == ["community-stable", "community-extra", "biglinux-testing", "biglinux-stable", "biglinux-extra"]


def test_the_installed_system_orders_both_testing_branches_above_stable(tmp_path):
    listed, _ = installed_sections(tmp_path, BIGLINUX_BRANCH="testing", BIGCOMMUNITY_BRANCH="testing")
    assert listed == [
        "community-testing",
        "community-stable",
        "community-extra",
        "biglinux-testing",
        "biglinux-stable",
        "biglinux-extra",
    ]


def test_the_installed_system_matches_the_order_the_build_uses(tmp_path):
    # Resolving a package differently after install than during the build is how
    # an ISO ships one version and updates to another on first boot.
    installed, _ = installed_sections(tmp_path, BIGCOMMUNITY_BRANCH="testing")
    build, _written = sections(tmp_path, DISTRONAME="bigcommunity", BIGCOMMUNITY_BRANCH="testing")
    assert installed == [name for name in build if name != "biglinux-priority"]


def test_the_installed_biglinux_repositories_use_the_repo_line(tmp_path):
    # The way Arch and Manjaro write theirs: the same line for every section,
    # pacman turning $repo into the section name.
    _listed, written = installed_sections(tmp_path)
    line = "Server = https://packages.biglinux.com.br/$repo/$arch"
    assert f"[biglinux-stable]\nSigLevel = PackageRequired\n{line}" in written
    assert f"[biglinux-extra]\nSigLevel = PackageRequired\n{line}" in written
    assert "Include" not in written.split("[biglinux-stable]")[1]


def test_a_fork_installs_with_its_own_host(tmp_path):
    _listed, written = installed_sections(tmp_path, BIGLINUX_REPO_HOST="repo.myfork.org")
    assert "[biglinux-stable]\nSigLevel = PackageRequired\nServer = https://repo.myfork.org/$repo/$arch" in written


def test_the_installed_system_declares_no_repository_twice(tmp_path):
    listed, _ = installed_sections(tmp_path, BIGLINUX_BRANCH="testing", BIGCOMMUNITY_BRANCH="testing")
    assert len(listed) == len(set(listed))


# The installed pacman.conf and set-biglinux-branch.sh, in the order the build
# runs them.
#
# These two were never exercised together. set-biglinux-branch.sh inserts
# [biglinux-testing] immediately above [biglinux-stable] and exits 1 when that
# section is missing, so once the profile stopped shipping it, every testing
# build aborted -- while stable builds passed, because the script is a no-op
# there. One ordering covers both.


def profile_with_symlinked_pacman_conf(tmp_path):
    """Build the layout the community profiles use: overlays symlink to shared."""
    profiles = tmp_path / "profiles"
    edition = profiles / "bigcommunity" / "gnome"
    shared = profiles / "shared"
    shared.mkdir(parents=True)
    (shared / "pacman.conf").write_text("[options]\nHoldPkg = pacman glibc\n", encoding="utf-8")
    for overlay in ("root", "live"):
        etc = edition / f"{overlay}-overlay" / "etc"
        etc.mkdir(parents=True)
        (etc / "pacman.conf").symlink_to(Path("../../../../shared/pacman.conf"))
    return profiles, edition


def configure_profile_repositories(tmp_path, **env):
    """Run the repository half of configure_profile, in build order."""
    profiles, edition = profile_with_symlinked_pacman_conf(tmp_path)
    shared = profiles / "shared" / "pacman.conf"
    script = (
        f'source "{ENGINE}"\n'
        f'append_installed_repos "{shared}"\n'
        f'assert_present \'^\\[biglinux-stable\\]\' "{shared}"\n'
        f'bash "{SCRIPTS}/set-biglinux-branch.sh"\n'
    )
    proc = subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin",
            "DISTRONAME": "bigcommunity",
            "BIGLINUX_BRANCH": "stable",
            "BIGCOMMUNITY_BRANCH": "stable",
            "BIGLINUX_REPO_HOST": "packages.biglinux.com.br",
            "COMMUNITY_REPO_HOST": "repo.communitybig.org",
            "PROFILE_PATH_EDITION": str(edition),
            **env,
        },
    )
    written = shared.read_text(encoding="utf-8")
    # [options] is the header the fixture starts from, not a repository.
    listed = [
        line.strip("[]")
        for line in written.splitlines()
        if line.startswith("[") and line.strip("[]") != "options"
    ]
    return proc, listed, written


def test_a_testing_build_no_longer_aborts_for_a_missing_anchor(tmp_path):
    # The reported failure: "no [biglinux-stable] section to insert above".
    proc, listed, _ = configure_profile_repositories(tmp_path, BIGLINUX_BRANCH="testing")
    assert proc.returncode == 0, proc.stderr
    assert "no [biglinux-stable] section to insert above" not in proc.stderr
    assert "biglinux-testing" in listed


def test_the_branch_script_does_not_add_a_second_testing_section(tmp_path):
    # Both write [biglinux-testing]; declaring it twice is a database pacman
    # refuses to register.
    _proc, listed, _ = configure_profile_repositories(tmp_path, BIGLINUX_BRANCH="testing")
    assert listed.count("biglinux-testing") == 1
    assert listed.count("biglinux-stable") == 1


def test_testing_still_outranks_stable_after_both_run(tmp_path):
    _proc, listed, _ = configure_profile_repositories(tmp_path, BIGLINUX_BRANCH="testing")
    assert listed.index("biglinux-testing") < listed.index("biglinux-stable")


def test_a_stable_build_keeps_working(tmp_path):
    proc, listed, _ = configure_profile_repositories(tmp_path)
    assert proc.returncode == 0, proc.stderr
    assert "biglinux-testing" not in listed
    assert listed == ["community-stable", "community-extra", "biglinux-stable", "biglinux-extra"]


def test_both_testing_branches_together(tmp_path):
    proc, listed, _ = configure_profile_repositories(
        tmp_path, BIGLINUX_BRANCH="testing", BIGCOMMUNITY_BRANCH="testing"
    )
    assert proc.returncode == 0, proc.stderr
    assert listed == [
        "community-testing",
        "community-stable",
        "community-extra",
        "biglinux-testing",
        "biglinux-stable",
        "biglinux-extra",
    ]


def test_the_live_overlay_sees_the_same_repositories(tmp_path):
    # The overlays are symlinks to shared/pacman.conf, which is why writing it
    # once is enough -- if that ever changes, this fails.
    profiles, edition = profile_with_symlinked_pacman_conf(tmp_path)
    shared = profiles / "shared" / "pacman.conf"
    subprocess.run(
        ["bash", "-c", f'source "{ENGINE}"\nappend_installed_repos "{shared}"\n'],
        check=True,
        capture_output=True,
        env={
            "PATH": "/usr/bin:/bin",
            "DISTRONAME": "bigcommunity",
            "BIGLINUX_BRANCH": "stable",
            "BIGCOMMUNITY_BRANCH": "stable",
            "BIGLINUX_REPO_HOST": "packages.biglinux.com.br",
            "COMMUNITY_REPO_HOST": "repo.communitybig.org",
        },
    )
    for overlay in ("root", "live"):
        conf = edition / f"{overlay}-overlay" / "etc" / "pacman.conf"
        assert "[biglinux-stable]" in conf.read_text(encoding="utf-8")
