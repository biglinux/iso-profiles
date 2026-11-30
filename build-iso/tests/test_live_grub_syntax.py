# SPDX-License-Identifier: GPL-3.0-or-later
# The live GRUB configuration parses as GRUB script.
#
# GRUB stops at a syntax error and its menu then waits for a key: a "||" in
# grub.cfg, which GRUB script does not have, left the ISO waiting at its menu.

import shutil
import subprocess
from pathlib import Path

import pytest

REPOSITORY = Path(__file__).resolve().parents[2]
CONFIGS = sorted(REPOSITORY.glob("sources/**/usr/share/grub/cfg/*.cfg")) + sorted(
    REPOSITORY.glob("biglinux/kde/live-overlay/usr/share/grub/cfg/*.cfg")
)


@pytest.mark.skipif(shutil.which("grub-script-check") is None, reason="grub-script-check is not installed")
@pytest.mark.parametrize("config", CONFIGS, ids=lambda path: str(path.relative_to(REPOSITORY)))
def test_live_grub_config_parses(config):
    result = subprocess.run(["grub-script-check", str(config)], check=False, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
