# container-images

Stock images for container virtual machines that behave like a small VM:
the official Debian, Ubuntu, Alpine, Arch Linux, Rocky Linux and
AlmaLinux images with their own init system (systemd, or OpenRC on Alpine) and OpenSSH, ready to
run under the init of
[kernel-linux](https://github.com/ghostrack-io/kernel-linux) (interface
version 3, `init_system`). They are published on GHCR as
`ghcr.io/ghostrack-io/<name>:<version>`.

## The images

| Image | Name and tag | Init | Stop signal | Minimum memory | x86-64 level |
|---|---|---|---|---|---|
| Debian 13 | `debian:13` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 1 |
| Debian 12 | `debian:12` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 1 |
| Backup storage (Debian 13) | `backup-storage:13` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 1 |
| Ubuntu 26.04 | `ubuntu:26.04` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 1 |
| Ubuntu 24.04 | `ubuntu:24.04` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 1 |
| Ubuntu 22.04 | `ubuntu:22.04` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 1 |
| Alpine Linux (its current release) | `alpine:<release>` | busybox init running OpenRC | 12 (`SIGUSR2`) | 256 MiB | 1 |
| Alpine Linux edge | `alpine:edge` | busybox init running OpenRC | 12 (`SIGUSR2`) | 256 MiB | 1 |
| Rocky Linux 10 | `rockylinux:10` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 3 |
| Rocky Linux 9 | `rockylinux:9` | systemd | 37 (`SIGRTMIN+3`) | 512 MiB | 2 |
| AlmaLinux 10 | `almalinux:10` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 3 |
| AlmaLinux 9 | `almalinux:9` | systemd | 37 (`SIGRTMIN+3`) | 512 MiB | 2 |
| Arch Linux | `archlinux:rolling` | systemd | 37 (`SIGRTMIN+3`) | 256 MiB | 1 |

Stock images schedule filesystem trim daily with a randomized delay of up to
100 minutes. Systemd images use the standard `fstrim.timer` and catch up after
downtime. Alpine uses its root crontab to trim `/`. GhostRack starts eligible
systemd guests with `container=` so systemd runs the timer. Reclaiming space
on the host requires a root that passes discard through. An existing root
gets the schedule when it is updated or redeployed with a refreshed image.

Arch Linux is a rolling release, and Alpine Linux edge is Alpine's
development branch; CI rebuilds both weekly, with the other images.

[`images.toml`](images.toml) lists them with their bases, the official
images on Docker Hub, pinned by digest. Each image's command is
`/sbin/init`, run as the container's init system; its `STOPSIGNAL` is the
signal on which that init shuts down cleanly (the kernel delivers no other
to it). Labels: `org.opencontainers.image.source`, `.title`, `.version`,
`.revision`, `io.ghostrack.init-system` (`systemd` or `openrc`),
`io.ghostrack.ssh-user` (`root`, or the backup storage image's user),
`io.ghostrack.minimum-memory-bytes` and `io.ghostrack.x86-64-level`.

An instance of an image needs at least its minimum memory: below it the
package manager is killed for memory (dnf on EL 9 needs more than
256 MiB without swap). Its host's CPU needs the image's x86-64
microarchitecture level: 1 is the baseline, 2 is x86-64-v2 (SSE4.2,
POPCNT), 3 is x86-64-v3 (AVX2, BMI2, FMA, MOVBE). Rocky Linux 10 and
AlmaLinux 10 are built for x86-64-v3, and their init dies at once on a
CPU without it (a pre-Haswell one, for instance).

What each image holds: the init system (with D-Bus on systemd), the
OpenSSH server, `iproute2`, `ping`, CA certificates, `curl`, `less`, a
small `vi`, `procps`, `sudo`, cron and the time zone data, and the
distribution's package manager set up for its usual mirrors. The base's
packages are upgraded when an image is built, so it holds its
distribution's updates of that day. Alpine also holds `logrotate`,
which runs its packages' rules in `/etc/logrotate.d` daily. There is no
kernel, boot loader, firmware, NetworkManager or cloud-init: the
platform's init configures `eth0`, the host name, `/etc/hosts` and
`/etc/resolv.conf` before the image's init starts, and nothing in the
image changes them. For a container machine the systemd images mask the
gettys (the console is the machine's log), `systemd-networkd`,
`systemd-resolved`, `systemd-timesyncd` (the guest clock is the host's
`kvm-clock`), `systemd-firstboot`, udev (`/sys` is read-only),
`systemd-remount-fs` and `networking.service`
([`common/masked-units`](common/masked-units)); Rocky and Alma leave
`dnf-makecache.timer` off (dnf refreshes its metadata itself when it is
run, and the hourly refresh takes about 190 MiB); Alpine runs no getty
and no `networking` service.

SSH: root logs in with the keys the platform writes to
`/root/.ssh/authorized_keys`, never with a password
(`PermitRootLogin prohibit-password`, `PasswordAuthentication no`,
`KbdInteractiveAuthentication no`). sshd starts at boot.

Per instance: an image holds no SSH host keys and an empty
`/etc/machine-id`. Each instance makes its own host keys at its first
boot, before sshd starts (`ghostrack-ssh-host-keys.service` on Debian and
Ubuntu, `sshd-keygen@.service` on Rocky and Alma, `sshdgenkeys.service` on
Arch, sshd's OpenRC service on Alpine), and systemd makes its machine ID;
both are kept on the instance's disk from then on. An Arch image holds no
pacman keyring either: `ghostrack-pacman-init.service` makes the instance's
own at its first boot, before sshd starts (`pacman-key --init` and
`--populate archlinux`, then a stamp in the keyring directory, which the
unit's condition reads: a first boot that stopped half way is made again),
so no two instances share its private master key.

Systemd images leave `/run/lock` empty at build time. Its runtime
directories are created by tmpfiles after early mounts, so the platform's
`/run` seeding does not trigger a nonempty mountpoint warning. Structure
and boot checks guard against shipping build-time lock state.

### Backup storage

`backup-storage` is a variant of the Debian image, on the same base and by
the same Containerfile (`VARIANT`, `images/debian/backup-storage/`), for
the platform's rental template of that name. It is not offered as a stock
image on its own (`template_only`).

- **The login.** The platform's keys go to the user `ghostrack-backup`
  (UID and GID 1000), which has SFTP only, in a chroot at `/srv/backup`.
  It starts in `/ghostrack` and can write only there. There is no shell,
  command, terminal or forwarding for it, and root has no key.
- **Failed logins.** They do not block the address they come from
  (`PerSourcePenalties no`), as a host that brings backups can share its
  address with other guests.
- **The host key.** sshd has one, the Ed25519 key in
  `/var/lib/ghostrack-backup`. `ghostrack-backup-host-key.service` puts it
  there at the first boot: the key `/etc/ssh` holds, which the platform can
  write at creation or the instance has made, otherwise a new one.
- **What to keep.** A redeploy that keeps `/srv/backup` and
  `/var/lib/ghostrack-backup` keeps the files and the host key.

## Building and testing

```sh
scripts/build.sh [NAME[:VERSION]...]       # tags Linux images with Podman and prepares the FreeBSD archive
tests/structure.sh [NAME[:VERSION]...]     # checks the built images without booting them
tests/boot.sh --kernel DIR [NAME[:VERSION]...]
tests/arch-stale-base.sh                   # Arch Linux from an old base
python3 -I tests/builders_release.py       # the builder images' release script
python3 -I tests/image_fields.py           # the optional fields of images.toml
tests/builders-kernel.sh                   # the builder kernel's signature checks
```

A bare name selects every version of it. With no names, build and structure
checks cover every image and the Linux boot fixture covers the Linux images.

`tests/structure.sh` checks that a Linux image holds no host key, machine ID,
random seed, pacman keyring or password hash, that the SSH policy is in force
(`sshd -T`, after `ssh-keygen -A` in a throwaway container), the masked
units, the services enabled at boot, the init at `/sbin/init`, the
packages above, that its C library and init need the x86-64 level
`images.toml` gives (their `x86 ISA needed` notes, read with `readelf`),
and the image's labels, command and stop signal. Of the backup storage
image it also checks the SFTP login and its limits, over the loopback of
the container, that the login still works after failed ones from the same
address, and that the host key is kept.

`tests/boot.sh` boots each Linux image as a container machine under QEMU with
KVM, with a kernel-linux release's `bzImage` and `initramfs.cpio.zst` in
`DIR` (kernel-linux's `scripts/build.sh` makes them, or
`builders/kernel.sh` fetches the platform's current release, below). Its
QEMU harness, `scripts/boot-lib.sh`, is the builder bake's too. The root disk is the
image's files on ext4 (`mkfs.ext4 -d`; the init's unpack mode, which the
platform uses, is kernel-linux's to test). Each image boots three
instances, all at the image's minimum memory: two from fresh disks, the
second on QEMU's oldest CPU model of the image's x86-64 level (`kvm64`,
`Nehalem`, `Haswell-noTSX` without PCID), then the first again. Each must reach
`running` with no failed unit (OpenRC: every service of its runlevels
started), accept a throwaway key for root over SSH, run cron and
`crontab`, keep the platform's address, route and name server, and end
with a `poweroff` report when powered off from inside; the two instances
must have different host keys, machine IDs and (Arch) pacman keyrings,
and the first must keep its own across its two boots; the Arch image's
second disk starts with a pacman keyring that a first boot left half made,
and the instance makes it again (the test needs `debugfs`). The last boot
also reaches the package
mirrors (`apt-get update`, `dnf makecache`, `apk update`, `pacman -Sy`), finds no
reports how many package updates are pending (a count, not a failure:
mirrors publish at any hour), and starts the service of every active systemd timer, each of which must
succeed with the system still `running`. It reports each image's boot
time to `running`, `MemAvailable` at its minimum memory and its
gzip-compressed size. The backup storage image's disks get a login for root
for these checks. Its first instance is given a host key, which must stay
after `/etc/ssh` has lost it, and its own user must have SFTP in
`/ghostrack` only. CI boots this image too. The script needs podman,
`qemu-system-x86_64`, `/dev/kvm`, `mkfs.ext4`, `ssh` and network access.

`tests/arch-stale-base.sh` builds the Arch Linux image from the official
base of 2025-09-07 and runs `tests/structure.sh` on it. The build's upgrade
must trust the packagers who have signed packages since, whose keys the
base's keyring lacks (a pinned base is up to a month old when CI rebuilds
it). It downloads about a gigabyte and is not part of CI.

### FreeBSD candidate image

Check builds prepare the pinned FreeBSD 15.2 amd64 `notoolchain` OCI
archive, verify its manifest and add the GhostRack login profile as a
separate OCI layer. The structure check verifies the pinned stock manifest,
the original userland layer and the login profile without extracting the root. The check job uploads
`image-freebsd-15-2` with `image.tar` and the
[FreeBSD source notice](FREEBSD-SOURCE.md). The ordinary release publishes
the identical OCI manifest by digest and dated tag, and includes the notice
when it lists FreeBSD. The platform uses this candidate for its private
FreeBSD canary. Customer stock catalog publication remains closed.

The local build and structure check use Skopeo, curl and Python 3.11 or later.

```sh
export FREEBSD_ARTIFACT_DIR="$PWD/out/freebsd-check"
scripts/build.sh freebsd:15.2
tests/structure.sh freebsd:15.2
```

Set `FREEBSD_SOURCE_ARCHIVE` to a downloaded copy of the official archive
to reuse it. The build checks the same pinned checksum for either input.
Boot testing requires the FreeBSD appliance.

## Publishing

[CI](.github/workflows/ci.yml) builds and checks the stock images on pull
requests and pushes. On `main` (a push, a
weekly scheduled run, which rebuilds the images with their distributions'
updates whether or not a base moved, or a run started by hand) it then
pushes the tested images to `ghcr.io/ghostrack-io/<name>:<version>` and
`:<version>-<YYYYMMDD>-<n>`, and writes `images.json` as a workflow
artifact and as the asset of a release `images-<YYYYMMDD>-<n>`, with the
same `n`: one more than the day's highest release. The release waits for
the [builder images](#builder-images) and is created as a draft so it can
attach `builder-images.json` and `nixos-lock.json` when available. Dated tags
named by a published release are immutable. Tags created before a failed
release can be reused in the next run.

A failed ordinary build carries its image forward from the latest release,
using the same digest and the new dated tag. Its entry records
`carried_from`. An ordinary image with no prior release is left out.
The stock refresh runner boots released images before admission.

The hosted NixOS leg builds the public flake and runs the KVM floor proof
and the stock boot fixture with the signed platform kernel. On `main`,
`NIXOS_RELEASE=true` includes this leg in the release. A fresh passing
build and push supply the NixOS digest and its matching lock proof. If the
leg or proof fails, the refresh runner keeps the NixOS digest already in
stock.

Each entry of `images.json` has the image's `name`, `version`,
`display_name`, `reference`, `digest`, `tag` (the dated tag, such as
`13-20261019-1`), `init`, `stop_signal`, `ssh_user`,
`minimum_memory_bytes` and `x86_64_level`, and where they apply
`os_family` and `template_only` (an image that only a rental template
offers). The `reference` is
`ghcr.io/ghostrack-io/<name>@sha256:<hex>`, repository and digest
without a tag, which names one image for good. An image whose sshd takes
SSH key types that only some images take, as the tests read them from its
`sshd -T`, names them in `extra_ssh_key_types` (`ssh-mldsa44-ed25519`).

A monthly [workflow](.github/workflows/update-bases.yml) runs
`scripts/update-bases.sh`, which moves each base to the digest its tag
names now (and a released Alpine to its current release; Alpine edge keeps its tag), and opens a pull request
when one moved.

For the maintainer:

- A package GHCR creates on a workflow's first push may start private.
  Set each package (`debian`, `backup-storage`, `ubuntu`, `alpine`, `archlinux`, `rockylinux`,
  `almalinux`) public once, in its package settings; the images are meant
  to be pulled without credentials.
- GitHub turns a public repository's scheduled workflows off after 60
  days without activity in it; turn them on again in the Actions tab.
- The base-update workflow needs "Allow GitHub Actions to create and
  approve pull requests" in the repository's Actions settings. A pull
  request it opens does not start CI by itself (GitHub runs no workflow
  for the workflow token's events): close and reopen it, or push to its
  branch, to run the checks.

## Builder images

The native builder images, which the platform's builders boot for
renters' builds, are stock images of a release with build tools, Nix and
the platform's `ghostd` added: `builders/Containerfile` runs
`builders/install.sh` and the platform's installer on the stock image,
as one more layer above the stock layers, which stay byte for byte the
stock image's. There is one image per slug of the platform's lineup
(`debian-13`, `rocky-9`, …). Each bake boots its image twice under QEMU
with KVM, from fresh disks, at 2496 MiB on the oldest CPU of the stock
image's x86-64 level (`kvm64` or `Nehalem`; a level-3 image cannot be
baked). It runs `builders/native-smoke.sh` in the first guest, checks
that the second holds nothing of the first, and (Rocky) installs an RPM
built in the first on the unchanged stock image.

CI reads the platform's inputs once per run: the lineup
(`/v1/apps/builders/images/slugs`), the installer
(`/v1/apps/builders/images/scripts/renter-oci-install`) and the current
kernel (`builders/kernel.sh`: the release channel's manifest, its
signature checked with `builders/release-public-key.pem`, which must be
the key `/v1/releases` serves). Then one leg per slug bakes on this run's
`images.json`. The legs that passed are pushed to
`ghcr.io/ghostrack-io/custom-builder`, tagged `sha256-<hex>` and named by
digest, and listed in the release's `builder-images.json`, with the stock
release and the SHA-256 of its `images.json`. A slug whose leg failed is
left out and named in the release notes; the platform keeps that slug's
current image. On a pull request the legs bake on the latest release's
`images.json` and publish nothing.

To bake locally (podman, skopeo, `qemu-system-x86_64`, `qemu-img`,
`mkfs.ext4`, jq, python3 and a usable `/dev/kvm`, as a user other than
root):

```sh
builders/kernel.sh fetch kernel-download
builders/kernel.sh verify kernel-download/manifest.json kernel-download/kernel.tar.gz \
    builders/release-public-key.pem https://apps.ghostrack.io/kernel/releases/ kernel-download
curl -fsS -o slugs.json https://api.ghostrack.io/v1/apps/builders/images/slugs
curl -fsS -o install.sh https://api.ghostrack.io/v1/apps/builders/images/scripts/renter-oci-install
curl -fsSL -o images.json https://github.com/ghostrack-io/container-images/releases/download/TAG/images.json
builders/bake.sh native kernel-download/kernel install.sh slugs.json TAG images.json [SLUG...]
python3 -I builders/release.py verify --slugs slugs.json native SLUG
```

The bake's scratch, a few GB, is under `TMPDIR`. It is removed when every
slug passed, and kept for its logs otherwise.

When CI cannot publish them, the maintainer can: bake locally on the
release's `images.json`, then, under their own `skopeo login ghcr.io`,

```sh
expected=(--native-dir native --slugs slugs.json --expected-stock-release TAG
    --expected-stock-sha256 "$(sha256sum < images.json | cut -d' ' -f1)"
    --expected-kernel-identity "$(python3 -I builders/release.py kernel-identity kernel-download/kernel)")
python3 -I builders/release.py publish "${expected[@]}"
python3 -I builders/release.py write "${expected[@]}" --output builder-images.json
```

and import the file into the platform with
`ghost-admin builders images import`.

For the maintainer:

- The `custom-builder` package needs to grant this repository's workflows
  write access once (its package settings, Manage Actions access).
- When the platform's release key rotates, `builders/release-public-key.pem`
  changes with it in a commit. Until then the builder legs fail, and the
  stock images are released without builder images.
- A release is published once. Re-running a failed builder leg after it
  reruns the release job, which refuses the existing tag, and a leg's
  bake is kept for a day only. So a leg that failed costs that release
  its slug's builder image; a new run by hand on `main` bakes it again,
  with a new stock release.

## Amp orb images

[`amp-orbs/`](amp-orbs) builds the two images of the platform's Amp orbs
app: `ghcr.io/ghostrack-io/ghostrack-amp-orb`, which an orb runs, and
`ghcr.io/ghostrack-io/ghostrack-amp-coordinator`, which runs the users'
`amp orb provider` processes. Both run `ghostrack-amp-runtime`
(`amp-orbs/runtime`), which fetches its work from the platform with the
instance's identity, and the Amp CLI release pinned in
`amp-orbs/image/amp-pin.env`, downloaded and checked against its SHA-256.

`amp-orbs/test.sh` builds and checks both images on Linux amd64 with
Docker. The [Amp orb images workflow](.github/workflows/amp-orbs.yml)
runs it, and on `main` publishes both images, tagged
`<commit>-<run>-<attempt>`. Its weekly run builds with Amp's current
release. The run's summary lists the digest references the platform's
settings take.

An orb keeps the log of `amp orb bootstrap` at
`/home/user/.cache/amp/logs/bootstrap.log`, begun afresh at each start,
and the previous start's at `bootstrap.log.1`. When the bootstrap exits,
the orb's output says so with its exit status.

The coordinator runs sshd for an operator's login as root, when the
platform has written root's authorized keys and the Ed25519 host key at
creation. It takes keys only and starts before the Amp CLI install, so a
login works while the install fails. There is no SFTP server: use
`scp -O`.

For the maintainer: both packages need to grant this repository's
workflows write access once (their package settings, Manage Actions
access).

## Licence

The images contain the distributions' own software under its own licences.
Everything else in this repository is licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))
- MIT license ([LICENSE-MIT](LICENSE-MIT))

at your option.
