# SPDX-License-Identifier: GPL-3.0-or-later
# The live menu's two start entries take the Easy Anti-Cheat options that
# big-secureboot-live's GRUB sets in big_secureboot_cmdline under Secure Boot.
# An unset GRUB variable expands to nothing, so a renamed or dropped reference
# boots without the options and without an error.

from pathlib import Path

import pytest

REPOSITORY = Path(__file__).resolve().parents[2]
KERNELS = sorted(REPOSITORY.glob("sources/**/usr/share/grub/cfg/kernels.cfg"))
VARIABLE = "${big_secureboot_cmdline}"


@pytest.mark.parametrize(
    "config", KERNELS, ids=lambda path: str(path.relative_to(REPOSITORY))
)
def test_only_start_entries_take_options(config):
    linux = [
        line.strip()
        for line in config.read_text(encoding="utf-8").splitlines()
        if line.strip().startswith("linux ")
    ]
    assert all(line.endswith(" " + VARIABLE) for line in linux[:2]), linux[:2]
    assert not [line for line in linux[2:] if "big_secureboot_cmdline" in line]
