# vzbeam

![vzbeam and OpenBSD](./images/openbsd.png)

Clean, disposable **macOS and OpenBSD** VMs on Apple Silicon for testing, CI, and
sandboxing. Restore macOS from an IPSW or install OpenBSD interactively from a local ISO,
clone a guest instantly (copy-on-write), run it GUI or headless, SSH in, then tear it down —
all on Apple's **Virtualization.framework**, with no third-party runtime and no paid Apple
Developer account.

vzbeam is split into two pieces:

- a **minimal Swift sidecar** (`vz`) — the only component that links Virtualization.framework;
- an **Elixir CLI engine** — all orchestration: filesystem, config, lifecycle, SSH, lease parsing.

## Commands

The full CLI, backed by the Swift `vz` sidecar:

- `ls [--json]` / `ip` / `images` — inspect bundles, IPs, restore images (cached `local` + Apple-offered
  `remote`, straight from Apple's IPSW catalog — no third-party services). `ls --json` is
  [output for programs](#output-for-programs).
- `fetch <spec>` — download + cache a restore image
- `new <name> --image <spec>` (macOS restore) · `new <name> --iso PATH` (interactive OpenBSD
  install) · `new <name> --config FILE` (macOS restore + [unattended setup](#first-macos-boot-one-time-per-base))
  · `new <name> <base>` (CoW clone) · `rm` — `new` accepts `--cpu N`, `--mem-gb M`,
  `--disk-gb G` (a clone's disk can only grow past its base)
- `provision <name> --config FILE` — set up a restored macOS bundle, or resume a failed setup
- `set <name> [--cpu N] [--mem-gb M] [--disk-gb G]` — resize a stopped VM (the disk only grows)

Disk-sizing caveat: growing an *existing* macOS VM (`set --disk-gb`, or a clone's
`--disk-gb`) cannot extend the guest's root volume — macOS keeps the SIP-protected recoveryOS
partition right behind it, so the added space is only usable as a new APFS volume inside the
guest. For a full-size root volume, pass `--disk-gb` on a fresh `new --image` restore, where the
installer partitions the whole disk — or, for disposable VMs, see the experimental host-side
procedure in [docs/disk-grow.md](docs/disk-grow.md). OpenBSD growth leaves unallocated guest
space to partition and grow with guest-side tools.
- `run <name> [--gui|--headless] [--share <tag>=/host/path] [--iso [PATH]]` · `stop` · `kill` ·
  `ssh <name> [-- cmd]` — `--iso` is OpenBSD recovery; see
  [OpenBSD guests](docs/openbsd.md) and [Sharing a host folder](#sharing-a-host-folder)
- `mix vz.build` — compile + ad-hoc-sign the Swift sidecar into `$VZBEAM_HOME/bin/vz`
- `MIX_ENV=prod mix release` — package the CLI + the signed sidecar into one self-contained binary (Burrito; no Erlang/Elixir/Swift on the target — see *Packaging* below)

An image `<spec>` (for `fetch` and `new --image`) is one of:

- `latest` — Apple's latest supported restore image
- a **local path** to an `.ipsw`
- an **`https://` URL** to an `.ipsw` — downloaded (with a progress bar) and cached; re-fetching the
  same URL is a no-op
- a **build id** from `vzbeam images` (e.g. `26A5368g`, case-insensitive) — reused when cached, or
  resolved through Apple's IPSW catalog and downloaded when Apple still offers it

All four resolve to the macOS IPSW cache, keyed by build, so the disk is never duplicated.
OpenBSD uses a separate content-addressed ISO cache under `$VZBEAM_HOME/cache/iso`; `new --iso`
retains the local installer by SHA256 digest, while `run --iso PATH` is a one-shot attachment and
is not cached.

## Output for programs

Use `vzbeam ls --json` and the exit code of `vzbeam run`. Do not parse the table or the messages.

```sh
vzbeam ls --json
```

```json
{
  "hostMacOSVMs": {
    "running": 1,
    "unknownReason": null
  },
  "vms": [
    {
      "name": "dev",
      "status": "running",
      "base": "base",
      "guestOS": "macos",
      "osVersion": "27.2.0",
      "ip": "192.168.64.7",
      "cpuCount": 8,
      "memoryBytes": 17179869184
    }
  ]
}
```

| Field | Type | Meaning, and when it is null |
| --- | --- | --- |
| `hostMacOSVMs.running` | integer or null | Running macOS VMs on the whole Mac. Null if vzbeam cannot count them. |
| `hostMacOSVMs.unknownReason` | string or null | Why `running` is null. Null when `running` is a number. |
| `vms` | array | One object for each bundle of this vzbeam home. Empty if the home does not exist. |
| `name` | string | The bundle name. Never null. |
| `status` | string | `running` or `stopped`. Never null. |
| `base` | string or null | The bundle it was cloned from. Null if it is not a clone. |
| `guestOS` | string or null | `macos` or `openbsd`. Null if `config.json` cannot be used. |
| `osVersion` | string or null | The guest OS version, with no build number. Null if unknown. |
| `ip` | string or null | The last DHCP lease, so a stopped VM can have one. Null if there is no lease. |
| `cpuCount` | integer or null | Null if unknown. |
| `memoryBytes` | integer or null | Null if unknown. |

A field is also null if `config.json` has no value of the right type for it. If `config.json`
cannot be used, every field except `name` and `status` is null. If the home exists but cannot be
listed, `ls --json` prints no JSON and exits 1.

Do not set `VZBEAM_INSTALL_DIR` for a program that reads the JSON. The release binary then prints two
lines about the install path before it.

The commands have these exit codes:

| Exit code | Meaning | Commands |
| --- | --- | --- |
| 0 | Success. For `run`, the VM is up. | all |
| 1 | Every other failure. | all |
| 2 | The usage is wrong. | all |
| 69 | The limit on running macOS VMs is reached, and nothing was started. Stop one and retry. | `run` |
| 75 | Busy. Another vzbeam command held the host lock for 10 seconds. Run the same command again. | `run`, `provision`, `new` |

`provision` and `new --config` exit 1 when the limit stops their boot.

`new` exits 1, not 75, in two cases where a rerun would not work:

- A restore or install finished, but the bundle could not be saved. The message says what to do.
- `new --config` found the lock busy after the restore. The bundle exists, so resume with
  `vzbeam provision`.

Some commands pass another program's status on. A code such as 69 or 75 then comes from that
program and says nothing about vzbeam:

- `ssh` exits with the status of `ssh`, which is the status of the remote command.
- `provision` and `new --config` exit with the status of a setup script that failed.

The fields and the codes 69 and 75 stay. New fields may come, so ignore the fields you do not know.

The count has limits:

- macOS allows two running macOS VMs on a Mac. The count includes the VMs of other apps and other
  vzbeam homes.
- The count sees only VMs that use Virtualization.framework.
- The count is null on a macOS other than 27, when the VM of another user runs, and when `ps` or
  `lsof` fails. It can also be null for a moment while a VM stops, so ask again.
- The count is a snapshot. Only `run` decides whether a VM can start.

## Build, test, run

Requires Elixir `~> 1.17` and a compatible Erlang/OTP (e.g. `mise use erlang elixir`, asdf, or
`brew install elixir`). The Swift sidecar needs the macOS 27 SDK to build (Xcode or Command Line
Tools 27).

```sh
mix deps.get
mix test                 # the validation suite
mix escript.build        # builds ./vzbeam
mix vz.build             # builds + ad-hoc-signs the Swift sidecar -> $VZBEAM_HOME/bin/vz
./vzbeam ls
./vzbeam ip <name>
```

`mix vz.build` requires the Swift toolchain (Command Line Tools) and runs per machine; it re-signs the
sidecar with the `com.apple.security.virtualization` entitlement on every build. Storage lives under
`$VZBEAM_HOME` (default `~/.local/share/vzbeam`) — relocate it (e.g. to an external SSD) with that one
env var.

## Packaging a single-file binary (Burrito)

Produce one self-contained `vzbeam` for Apple-Silicon macOS (≥ 13) — no Elixir/Erlang/Swift
needed on the target. The ad-hoc-signed `vz` sidecar rides inside the binary's payload.

Requires the Swift toolchain plus Zig 0.16.0, `xz`, and `7z` — provisioned by `mise install` from
`mise.toml`, with the exact resolved versions captured in `mise.lock` — on the **build** Mac:

```sh
MIX_ENV=prod mix release         # -> ./burrito_out/vzbeam_macos_silicon  (carries the signed vz)
scp ./burrito_out/vzbeam_macos_silicon user@mac:/usr/local/bin/vzbeam
```

`scp`/`rsync`/`tar`/`git` **normally** add no `com.apple.quarantine` xattr, so the ad-hoc-signed
binary runs as-is. Verify on the target before first run:

```sh
xattr ./vzbeam | grep -q com.apple.quarantine && echo "quarantined — clear it (below)" || echo "not quarantined"
```

If it IS quarantined (browser/AirDrop download), clear it once — on macOS 26 a quarantined binary
**hangs** at launch (Gatekeeper blocks it before the payload unpacks) rather than printing an error:

```sh
xattr -dr com.apple.quarantine ./vzbeam
```

`VZBEAM_DEBUG=1 vzbeam <cmd>` prints which `vz` sidecar was selected. A release always uses the
sidecar it bundles unless `$VZBEAM_VZ` points elsewhere; a `mix vz.build` install in
`$VZBEAM_HOME/bin/vz` is only used by dev builds, which bundle none.

## Install a prebuilt `vzbeam` via mise

Rather than build, install a released binary straight from GitHub Releases with mise. Both
routes below install the same `vzbeam` asset, quarantine-free, so the ad-hoc-signed binary runs
as-is. Apple-Silicon macOS only.

### packslip (0.3.2 and later)

Each release from 0.3.2 on carries a signed [packslip](https://packslip.dev) manifest,
`packslip.sigstore.json`. With mise 2026.9.2 or newer:

```sh
mise use -g packslip:github.com/djgoku/vzbeam        # or @0.3.2 for a specific release
```

mise checks the manifest's signature against this repository's GitHub Actions identity, then
the download's digest and size, before installing (see mise's
[packslip backend](https://mise.jdx.dev/dev-tools/backends/packslip.html)). `latest` honours
mise's `minimum_release_age` (24 hours by default), so a new release can take a day to become
`latest`; an exact version such as `@0.3.2` installs as soon as it is published. Each release's
binary also carries GitHub build provenance: `gh attestation verify vzbeam --repo djgoku/vzbeam`.

### aqua (every release)

Point mise at this repo's single-file aqua registry (`registry.yaml` at the repo root, so the
plain repo URL works):

```sh
MISE_AQUA_REGISTRIES=https://github.com/djgoku/vzbeam \
  mise install aqua:djgoku/vzbeam@latest        # or @0.3.1 for a specific release
```

mise verifies the download against the GitHub asset digest and installs it under its data dir
(`mise which aqua:djgoku/vzbeam` prints the path; `mise use aqua:djgoku/vzbeam@latest` adds it
to a project).

Release candidates (`X.Y.Z-rc.N`) are GitHub prereleases: neither route picks one for `latest`,
but either installs it by exact version.

## OpenBSD quick start

Use an official OpenBSD 7.9+ ARM64 ISO that you have verified against OpenBSD's signed release
manifest. Installation is local-only and interactive:

```sh
vzbeam new obsd --iso /path/install79.iso   # create admin, enable sshd; at the end: (S)hell, halt -p
vzbeam run obsd --gui                       # first normal boot; no ISO is attached
vzbeam run obsd --iso                       # cached installer ISO for one recovery run
vzbeam run obsd --iso /path/alternate.iso   # one-shot recovery media, not cached
```

Both recovery forms require macOS 15 or newer, imply `--gui`, reject `--headless`, attach the ISO
read-only, and leave it detached on the next normal run. Interactive installation and normal boot
retain the macOS 13 minimum. The OpenBSD `--share` path is not supported. See
[docs/openbsd.md](docs/openbsd.md) for SSH key setup, the narrow `doas` shutdown rule, disk
growth, media verification, and the physical-hardware validation boundary.

## First macOS boot (one-time per base)

A freshly restored macOS is unconfigured. On a **macOS 27 or newer host and guest**, vzbeam can
do the whole first boot from a config file, with no clicks:

```sh
vzbeam new base --config examples/macos-dev/base.json   # restore, set up, shut down
vzbeam new dev base                                     # clone it
vzbeam run dev
vzbeam ssh dev -- mise --version
```

`new --config` first asks macOS whether it will accept the account. It then restores the image, boots
it, creates the user in place of Setup Assistant, turns on Remote Login, installs vzbeam's SSH key,
grants the user passwordless sudo, runs the setup script and shuts the guest down. If a step after the restore fails, the bundle is kept and
`vzbeam provision base --config FILE` resumes; it is safe to rerun. macOS takes the account only on
the first boot after a restore, so do not `run` a restored base by hand before it is provisioned.
`provision` also works on a base from `new --image`, before its first boot; the user that logs in is
then stored as the bundle's SSH user.

A setup script keeps running in the guest if you interrupt vzbeam (Ctrl-C) or the SSH connection
drops. A rerun refuses to start a second copy: wait and rerun, or `vzbeam kill base` first.

The file, here [examples/macos-dev/base.json](examples/macos-dev/base.json):

```json
{
  "image": "latest", "cpu": 8, "memGb": 16, "diskGb": 100,
  "user": {"name": "admin", "fullName": "Admin", "password": "admin", "autoLogin": true},
  "setup": "setup.sh"
}
```

- `image` (any `<spec>` above) and `user.password` are required. Unknown keys are errors. `--cpu`,
  `--mem-gb`, `--disk-gb` and `--image` on the command line override the file.
- macOS has its own rules for the account (for example, a password of four characters or more, and no
  reserved names such as `guest` or `daemon`). `new --config` reports them before it restores.
- `setup` is optional: a script, relative to the config file, that runs in the guest as the user
  with no stdin. Write it so that it is safe to run again. The
  [example](examples/macos-dev/setup.sh) disables sleep and installs the Command Line Tools and
  [mise](https://mise.jdx.dev).
- The copy of the script in the guest (`~/.vzbeam-setup`) is removed after success, so it is not in
  the base or its clones. After a failure it stays for you to inspect. What the script itself writes
  stays.

**Use this for disposable guests only.** The password is plain text in the config file, and the
guest user gets passwordless sudo.

### Manual setup (macOS 26 and older)

The **first** `run` must be `--gui` to complete macOS Setup Assistant:

```sh
vzbeam run base --gui     # a window opens (it has a Dock icon). In the guest:
                          #   - create the user `admin`
                          #   - System Settings ▸ General ▸ Sharing ▸ enable Remote Login
```

Then install the baked SSH key, and — so `vzbeam stop` can shut the guest down gracefully — grant
`admin` passwordless `shutdown`:

```sh
vzbeam ip base                                                  # note the IP
ssh-copy-id -i "${VZBEAM_HOME:-$HOME/.local/share/vzbeam}/keys/id_ed25519.pub" admin@<ip>
# in the guest (stop runs `sudo -n shutdown -h now` over SSH):
echo 'admin ALL=(root) NOPASSWD: /sbin/shutdown -h now' | sudo tee /etc/sudoers.d/vzbeam-shutdown
```

This persists on the base and is inherited by every CoW clone — paid once. (`vzbeam kill` force-stops a
guest and needs none of this.)

## Sharing a host folder

`run --share <tag>=/host/path` exposes one host directory to the guest over VirtioFS. **`<tag>` is a
name you choose, not a keyword** — it is the handle the guest mounts by, and the host path is never
visible inside the guest. Pick something short (≤ 36 bytes, no `=`); the guest mounts it by tag:

```sh
# host
vzbeam run dev --share apps=/Volumes/Extreme-SSD/vzbeam/apps

# guest
mkdir -p apps
mount_virtiofs apps apps          # mount_virtiofs <tag> <mount-point>
```

Mounting by host path (`mount_virtiofs /Volumes/Extreme-SSD/vzbeam/apps apps`) fails with
`fs_tag ... not found` — the guest only ever knows the tag.

Three limits worth knowing:

- **Per-run, not persisted.** The share is not recorded in the bundle, so `--share` must be passed on
  every `run`; a VM booted without it has no share at all.
- **The guest mount is not persistent.** `mount_virtiofs` does not survive a guest reboot — re-run it
  (or wire it into a guest launchd job) each time.
- **VirtioFS has no `fsync` barrier, and the BEAM has no fallback.** Plain `fsync(2)` works on the
  share, but `fcntl(F_BARRIERFSYNC)` — which is how Darwin implements Erlang's `file:sync/1` —
  returns `ENOTTY`, and OTP surfaces that errno verbatim instead of retrying with `fsync(2)` the way
  SQLite does. Measured on an `AppleVirtIOFS` mount: Python's `os.fsync()` → ok, Erlang's
  `file:sync/1` → `{error,enotty}`. It bites `mix deps.get` whenever `HEX_HOME` points inside the
  shared tree: resolution and the downloads finish, then Hex's registry-cache write
  (`:ets.tab2file(…, sync: true)`) dies with `{:file_error, '…/.mise-hex/cache.ets', :enotty}`. Keep
  Hex/Mix homes and build output on the guest's own disk; use the share for source and transfer.

## A note on validation

`mix test` validates CLI parsing, manifests, caching, lifecycle policy, sidecar arguments, and
cleanup. The signed native `vzcheck` additionally asks Virtualization.framework to validate the
macOS and generic-EFI configurations without starting a guest. Its OpenBSD coverage includes the
generic EFI platform and variable store, VirtIO block and network devices, graphics/input,
read-only recovery-media attachment, and delayed USB disk hot-plug configuration.

Those checks do **not** validate an actual install or boot. A virtualized development Mac cannot
exercise the guest lifecycle, so the physical **Apple Silicon** gate separately covers macOS
restore/boot/share and OpenBSD interactive install, normal boot, networking/SSH, graceful stop,
clone, disk growth, and cached plus one-shot recovery. A green non-booting suite means the engine
and framework configurations are sound; it is not evidence that a particular ISO booted or that
EFI selected its recovery media. Hardware results live in `docs/superpowers/results/`.

## Docs

- OpenBSD install, recovery, and operation: [docs/openbsd.md](docs/openbsd.md)
- Design spec: `docs/superpowers/specs/2026-06-21-vzbeam-design.md`
- OpenBSD design spec: `docs/superpowers/specs/2026-09-21-openbsd-iso-support-design.md`
- Implementation plans: `docs/superpowers/plans/`
