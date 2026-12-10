# Contributing

How a change here is built and tested before it is published. The README
explains the editions and the profile layout; [openqa/README.md](openqa/README.md)
explains what the release gate checks.

## Pick the smallest test that covers the change

| The change touches | Test it by |
|---|---|
| an application package only | installing the package in a running VM, see [Try a package in an existing ISO](#try-a-package-in-an-existing-iso) |
| the live session, the installer, boot, or a profile here | building an ISO and running the gate |

A build and a gate plan take hours together. Build an ISO when the ISO itself
changes, not to try one application.

## Build an ISO

An edit under `sources/` reaches a build only after the bot regenerates
`biglinux/` (see the README): push, wait for its commit, update your checkout,
then build.

```bash
./build-iso/build-local.sh -b testing kde
```

By default it builds with `linux-big-lts` and boots through the signed Secure
Boot loader; `-u` builds the unsigned loader instead.

The build runs in a container; nothing is installed on the host. The ISO and
its package list (`<iso>.pkgs`) land in `./output`. `-h` lists the kernel,
branch, driver and output options.

A package that changes the live session, the installer or boot can be tried in
an ISO before it is published: build it with makepkg and pass its directory
with `-l`. Those packages win over every repository in the build, and the ISO
name carries `_LOCAL`, since what it holds was never published. The installed
system's pacman.conf does not list them. `/opt/mhwd` is still filled from the
repositories. The kernel selectors read the packages built here first: a
`linux-big`, `linux-big-lts` or `linux-big<series>` in the directory decides
the series. A release candidate is always built from published packages.

## Run the gate

The gate is every plan in `openqa/release-gate.yaml` marked `gate: true`:
`bios`, `uefi` and four application shards (the table in
[openqa/README.md](openqa/README.md) says what each runs). One plan is run
like this:

```bash
iso=output/<name>.iso
results=/path/to/results
openqa/production/run-plan.sh --plan uefi --iso "$PWD/$iso" --results "$results" \
    --password-file /path/to/password --build "local-$(date +%F)" \
    --commit "$(git rev-parse HEAD)" --iso-sha256 "$(sha256sum "$iso" | cut -d' ' -f1)" \
    --uefi-code /usr/share/edk2/x64/OVMF_CODE.4m.fd \
    --uefi-vars /usr/share/edk2/x64/OVMF_VARS.4m.fd --timeout 9000
```

- A UEFI plan needs `--uefi-code` and `--uefi-vars`; both are mounted
  read-only.
- `--password-file` holds the test user's password; it never goes in argv.
- `--timeout` defaults to 7200 seconds, under the 150 minutes CI allows the
  `bios` and `uefi` plans. `--image` picks another container image than
  `openqa/openqa-image.txt`.
- isotovideo refuses to start when the guest disk would leave less than both
  50 GiB and a fifth of the results filesystem free, so 90 GiB free always
  suffices for the default 40 GiB disk.
- The exit status is the verdict: 0 when every module ended ok or softfail.
  A passing `uefi` run says nothing about the BIOS plan or the application
  shards.

Results land in the results directory:

| Path | Holds |
|---|---|
| `testresults/result-<module>.json` | each module's `result` |
| `testresults/installed-application-smoke.json` | the installed applications the policy selects, each with `status` and `error`; written only when that module runs |
| `report/` | the run's report |
| `autoinst-log.txt`, `virtio_console.log`, `video.ogv`, `ulogs/` | logs and video, for diagnosis |
| `raid/hd0` | the installed guest disk |

```bash
for f in "$results"/testresults/result-*.json; do
    printf '%s %s\n' "$(basename "$f" .json)" "$(jq -r .result "$f")"
done
```

A VM made from `raid/hd0` (a qcow2 overlay with it as backing file) depends on
that results directory: delete the VM's overlay before the directory, and give
a new gate run a new results directory.

## Try a package in an existing ISO

A package published after the ISO was built is tried in that ISO without
building a new one. Boot a domain of the system libvirt from an ISO of the
same branch the package was published to (a testing package needs a testing
ISO), with a qemu-guest-agent channel, then:

```bash
openqa/production/live-update-smoke.sh DOMAIN PACKAGE...
```

It refuses a guest that did not boot from live media, waits for the guest
agent and the network, populates the live session's pacman keyring, installs
the named packages (package names, not groups) from the ISO's repositories and
prints their versions before and after. Check that the version after is the
one you published, then launch the programs in the live session.

Only the named packages are updated. A program that then fails to start may
need a library newer than the ISO's: confirm with `pacman -Syu` or a new ISO
before blaming the package.

A package built locally, before publication, is tried the same way: copy it
into the guest and install it with `pacman -U`.
