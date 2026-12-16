# Using BigLinux with Secure Boot

With Secure Boot on, the first start from the USB stick asks you to add the BigLinux key to your computer. You do it once per computer, it takes about a minute, and Secure Boot stays on.

This applies to images with a `linux-big` kernel, which are the ones signed for Secure Boot.

## Before you start

- Write the BigLinux image to a USB stick and know which key opens your computer's boot menu.
- On the blue screens, use the arrow keys to choose and `Enter` to confirm. The mouse does not work there.
- Only add the key from an image you downloaded from an official BigLinux source: your computer will trust what it signs.

## Step by step

**1. Start the computer from the USB stick.** The error `Verification failed: (0x1A) Security Violation` is expected. Press `Enter` on `OK`.

![Verification failed message with the OK button](docs/secure-boot/01-verification-failed.png)

**2. Press any key, quickly.** You have about 10 seconds before the countdown ends.

![Press any key to perform MOK management, with a countdown in the lower left corner](docs/secure-boot/02-press-any-key.png)

**3. Choose `Enroll key from disk`.**

![Menu with Enroll key from disk selected](docs/secure-boot/03-enroll-key-from-disk.png)

**4. Choose `BIGLINUX`.** The long lines starting with `PciRoot` are other disks of your computer.

![List of disks with BIGLINUX selected](docs/secure-boot/04-choose-biglinux.png)

**5. Choose `BIGLINUX-SECURE-BOOT-KEY.der`.**

![File list with BIGLINUX-SECURE-BOOT-KEY.der selected](docs/secure-boot/05-choose-key-file.png)

**6. Choose `Continue`.**

![Enroll MOK screen with Continue selected](docs/secure-boot/06-continue.png)

**7. Choose `Yes`.**

![Enroll the keys question with Yes selected](docs/secure-boot/07-yes.png)

**8. Choose `Reboot`.** If the computer does not start from the USB stick by itself, open the boot menu again.

![Menu with Reboot selected](docs/secure-boot/08-reboot.png)

**9. Done.** The BigLinux menu appears and shows `Secure Boot: on`.

![BigLinux live menu showing UEFI and Secure Boot on](docs/secure-boot/09-live-menu.png)

## After installing

If Secure Boot was on during the installation, the installer sets it up and reuses the key you already added.

If you installed with Secure Boot off and want to turn it on:

1. Make sure you have a `linux-big` kernel, because other kernels are not signed. If you do not, install one with `sudo pacman -S linux-big` and use it.
2. Install the package: `sudo pacman -S big-secureboot`. If the output says Secure Boot was not set up, fix what it names and run `sudo big-secureboot enable`.
3. Restart. On the blue screen press a key, then choose `Enroll MOK`, `Continue` and `Yes`. Type the password `big` and choose `Reboot`. If you missed the blue screen, run `sudo big-secureboot enable` and restart.
4. Turn Secure Boot on in your computer's firmware (UEFI) setup.

Run `sudo big-secureboot status` to check the result: `BigLinux key enrolled` and `Secure Boot on` must show `[ok]`. The other lines under `Easy Anti-Cheat requirements` matter only for games that use it.

## Troubleshooting

| What happens | What to do |
| --- | --- |
| The countdown ended while starting from the USB stick | Restart from the USB stick and try again. |
| The firmware shows its own security warning and no blue screen appears | In the firmware setup, allow the "Microsoft 3rd Party UEFI CA" certificate, if your computer has this option. If that does not help, the image is not signed for Secure Boot: download a current one or turn Secure Boot off. |
| There is no `BIGLINUX` entry, only `MISO_EFI` | Your image is older. Choose `MISO_EFI`, `efi/`, `boot/`, then `big-secureboot.der`. |
| You prefer not to add a key | Turn Secure Boot off in the firmware setup. |
