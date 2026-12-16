# SPDX-License-Identifier: GPL-3.0-or-later
# The ISO's EFI loader is big-secureboot-live's signed chain, not an unsigned
# GRUB: with Secure Boot on, the firmware refuses the bootx64.efi that
# manjaro-tools builds, and the ISO never starts.
#
# use_secureboot_loader rewrites manjaro-tools' prepare_grub. The tests run it
# over upstream's text and then run the copy it adds, so no container, root or
# real package is needed.

import subprocess

import pytest
from conftest import SCRIPTS

ENGINE = SCRIPTS / "build-iso.sh"

# manjaro-tools-iso-git 0.15.13.r82.gdc6ba13, util-iso-boot.sh.
UPSTREAM = r"""
prepare_grub(){
    local platform=i386-pc img='core.img' grub=$2/boot/grub efi=$2/efi/boot \
        data_live=$1/usr/share/grub lib=usr/lib/grub prefix=/boot/grub data=/usr/share/grub \
        path="${work_dir}/rootfs"

    prepare_dir ${grub}/${platform}

    cp ${data_live}/cfg/*.cfg ${grub}

    cp ${path}/${lib}/${platform}/* ${grub}/${platform}

    msg2 "Building %s ..." "${img}"

    grub-mkimage -d ${grub}/${platform} -o ${grub}/${platform}/${img} -O ${platform} -p ${prefix} biosdisk iso9660

    cat ${grub}/${platform}/cdboot.img ${grub}/${platform}/${img} > ${grub}/${platform}/eltorito.img

    case ${target_arch} in
        'i686')
            platform=i386-efi
            img=bootia32.efi
        ;;
        'x86_64')
            platform=x86_64-efi
            img=bootx64.efi
        ;;
    esac

    prepare_dir ${efi}
    prepare_dir ${grub}/${platform}

    cp ${path}/${lib}/${platform}/* ${grub}/${platform}

    msg2 "Building %s ..." "${img}"

    grub-mkimage -d ${grub}/${platform} -o ${efi}/${img} -O ${platform} -p ${prefix} iso9660

    prepare_dir ${grub}/themes
    cp -r ${data_live}/themes/${iso_name}-live ${grub}/themes/
    cp ${data}/unicode.pf2 ${grub}
    cp -r ${data_live}/{locales,tz} ${grub}

    msg2 "Set menu_show_once=1 in '${grub}/grubenv'"
    grub-editenv ${grub}/grubenv set menu_show_once=1

    local size=4M mnt="${mnt_dir}/efiboot" efi_img="$2/efi.img"
    msg2 "Creating fat image of %s ..." "${size}"
    truncate -s ${size} "${efi_img}"
    mkfs.fat -n MISO_EFI "${efi_img}" &>/dev/null
    prepare_dir "${mnt}"
    mount_img "${efi_img}" "${mnt}"
    prepare_dir ${mnt}/efi/boot
    msg2 "Building %s ..." "${img}"
    grub-mkimage -d ${grub}/${platform} -o ${mnt}/efi/boot/${img} -O ${platform} -p ${prefix} iso9660
    umount_img "${mnt}"
}
"""

LOADER = ("BOOTX64.EFI", "mmx64.efi", "grubx64.efi", "big-secureboot.der")


def run(script, env=None):
    return subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin", **(env or {})},
    )


def patch(tmp_path, text=UPSTREAM):
    """use_secureboot_loader over a stub util-iso-boot.sh, with a fake package."""
    boot = tmp_path / "util-iso-boot.sh"
    boot.write_text(text, encoding="utf-8")
    live = tmp_path / "big-secureboot-live"
    live.mkdir()
    for name in LOADER:
        (live / name).write_text(f"{name}\n", encoding="utf-8")
    proc = run(
        f'source "{ENGINE}"\nmsg() {{ :; }}\nSECUREBOOT_LIVE="{live}"\n'
        f'use_secureboot_loader "{boot}"'
    )
    return proc, boot


def test_efi_images_use_signed_loader(tmp_path):
    proc, boot = patch(tmp_path)
    assert proc.returncode == 0, proc.stderr
    text = boot.read_text(encoding="utf-8")
    assert "-O ${platform} -p ${prefix} iso9660\n" not in text
    assert "copy_secureboot_loader ${efi} ${img}" in text
    assert "copy_secureboot_loader ${mnt}/efi/boot ${img}" in text
    assert "local size=16M " in text
    assert "mkfs.fat -n BIGLINUX " in text
    # The BIOS image is untouched.
    assert "-p ${prefix} biosdisk iso9660" in text


def test_shim_is_firmware_fallback_loader(tmp_path):
    proc, boot = patch(tmp_path)
    assert proc.returncode == 0, proc.stderr
    target = tmp_path / "root" / "efi" / "boot"
    target.mkdir(parents=True)
    copied = run(f'source "{boot}"\ncopy_secureboot_loader "{target}" bootx64.efi')
    assert copied.returncode == 0, copied.stderr
    found = {p.name: p.read_text(encoding="utf-8") for p in target.iterdir()}
    assert found == {
        "bootx64.efi": "BOOTX64.EFI\n",
        "mmx64.efi": "mmx64.efi\n",
        "grubx64.efi": "grubx64.efi\n",
    }
    key = tmp_path / "root" / "BIGLINUX-SECURE-BOOT-KEY.der"
    assert key.read_text(encoding="utf-8") == "big-secureboot.der\n"


@pytest.mark.parametrize(
    ("old", "new"),
    [
        ("-o ${mnt}/efi/boot/${img}", "-o ${mnt}/EFI/BOOT/${img}"),
        ("-n MISO_EFI", "-n MISO_ESP"),
    ],
)
def test_changed_upstream_stops_build(tmp_path, old, new):
    proc, _ = patch(tmp_path, UPSTREAM.replace(old, new))
    assert proc.returncode != 0
    assert "expected" in proc.stderr


def test_missing_loader_file_stops_build(tmp_path):
    live = tmp_path / "live"
    live.mkdir()
    proc = run(
        f'source "{ENGINE}"\nmsg() {{ :; }}\npacman() {{ :; }}\n'
        f'SECUREBOOT_LIVE="{live}"\ninstall_secureboot_loader'
    )
    assert proc.returncode != 0
    assert "big-secureboot-live installed no" in proc.stderr
