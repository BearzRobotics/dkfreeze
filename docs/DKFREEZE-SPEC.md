# dkfreeze: reset on reboot (design)

Status: design plus a first implementation (0.1.0-rc.1). Sections say what was TESTED (run, with the result), what is only WRITTEN, and what is UNKNOWN.

dkfreeze puts a writable layer over a read-only root with OverlayFS, in RAM (tmpfs) or on a disk/partition that is cleared at every boot. Everything a user or a program changes
disappears at the next boot, /home included, unless the directory is excluded. Prior art: Ubuntu's overlayroot, Faronics Deep Freeze. The use case: library and lab computers where visitors may
install anything.

**It is not a security boundary.** Whoever is root on a running frozen system can remount the real root writable (it is at `/run/dkfreeze/lower`), edit the state file, or change the boot loader
entry. Visitors must not have root, the boot loader needs a password and the firmware a lock, if that matters. dkfreeze undoes accidents and ordinary mess, not an attacker with root. The manual page and the
README say the same.

Decisions made by the user: (1) `dkfreeze enable` without options uses the profile `protect` (keeps `/home` and `/var/log`); (2) `lab` keeps `/var/log` and a data directory (`/data`), `public` keeps nothing; profiles
are presets of the editable config, `exclude DIR` is the per-directory override; (3) an OPTIONAL package, in no default image, nothing enabled by default; (4) not a security boundary (above).

## 1. Parts

| Part | Where | Depends on |
|---|---|---|
| the tool `dkfreeze` | `src/` (Zig, static) | only the kernel and a file system; writes files, sets the next boot's mode |
| the core hook | `initramfs/core/dkfreeze-hook.sh` (POSIX sh) | `mount` (--bind, --move), `umount`, `mountpoint`, `mkdir`, `rm`, `mv`, `cat`; `blkid` for a device layer |
| an adapter per initramfs system | `initramfs/adapters/` | that system |
| the maintenance runner | `contrib/dkfreeze-maintenance-run` | the update command; examples for systemd, dinit, OpenRC, cron in `contrib/examples/` |
| FenrirOS integration | `packaging/fenriros/` | apk, dksysconf, dkinitramfs, dinit |

Nothing outside `packaging/fenriros/` knows apk, dinit, dksysconf, dkinitramfs or FenrirOS paths (the update presets in `src/config.zig` are data, a table of package-manager commands).

## 2. Files and formats

### 2.1 `/etc/dkfreeze.toml` (the config; the tool reads and writes it)

A subset of TOML so that no TOML library is needed (dksysconf and dkpkgs use toml-zig v0.3.0 for far larger inputs; this file is ten keys). `key = value` lines; strings in double quotes, `true`/`false`, one-line
arrays of strings, `#` comments. Unknown keys and bad values are errors that name the line: a typo must not silently disable the freeze. The tool rewrites the whole file (comments are not kept).

```
enabled = true            # freeze at every boot
profile = "protect"       # protect | lab | public (a preset: it sets `persist`)
upper = "tmpfs"           # tmpfs | device
size = "50%"              # tmpfs cap: digits with k m g or %
device = ""               # LABEL=x, UUID=x, PARTUUID=x, PARTLABEL=x or /dev/..., when upper = "device"
keep = false              # device layer only: keep it across boots (see 4.2)
maintenance_at = ""       # HH:MM, daily unattended maintenance boot (see 10.3)
update = "auto"           # auto | custom | apk | apt | dnf | pacman | xbps | zypper | fenriros
update_command = ""       # for update = "custom"
persist = ["/home", "/var/log"]
```

Profiles are not stored as separate state: `profile` names the preset the `persist` list started from; `status` says "(edited)" when `persist` differs from the preset.

### 2.2 `/etc/dkfreeze/state` (what the initramfs reads)

Written by the tool on every change, from the config. Plain `key=value` lines readable with `while IFS== read -r k v` in dash; no quoting, no spaces in paths (the tool refuses them).

```
mode=on|off          persist=/home /var/log      once=maintenance|discard (optional)
profile=protect      upper=tmpfs|device          job=upgrade (optional)
size=50%             device=LABEL=x              update=COMMAND LINE (with job)
keep=yes|no          gen=N
```

The initramfs hook never parses TOML and never needs the tool. `once` is a one-shot: the hook uses it for that boot and removes the line (it remounts the real root read-write for that one rewrite, then
back). `gen` counts maintenance boots scheduled: a kept device layer built against an older `gen` is dropped, because the real root may have changed under it (4.2). `job` and `update` belong to the maintenance runner
(10.2); the hook ignores them.

### 2.3 Kernel words (win over the state for ONE boot)

`dkfreeze=on` (freeze although the state says off), `dkfreeze=off` (do not), `dkfreeze=maintenance` (boot unfrozen, root writable, changes permanent), `dkfreeze=discard` (frozen, a device layer is cleared even if `keep`). Unknown
values are ignored with a warning. The kernel hands `KEY=value` words to init as environment variables too; harmless. Precedence: kernel word, then `once` in the state, then `mode`. No state file and no word: the hook says nothing and does nothing.

### 2.4 Runtime files `/run/dkfreeze/`

`mode` (frozen, maintenance, off, failed), `info` (the settings the hook used), `why` (the reason after `failed`), `lower` (the real root), `layer` (the writable layer's file system, with `upper/` and `work/`). `/run` is a tmpfs
every initramfs system carries across the switch (checked in section 13).

### 2.5 JSON output

`dkfreeze status --json` and `dkfreeze changes --json` print one JSON object on stdout, schema version 1 (`"schema":1`; fields are only ever added). `status`: `boot` (frozen|maintenance|off|failed|none), `why`, `enabled`,
`next_boot` (frozen|unfrozen|maintenance), `once`, `job`, `profile`, `edited`, `upper`, `size`, `device`, `keep`, `persist` (array), `maintenance_at`, `update`, `unfrozen_mounts` (array of "MOUNTPOINT (fstype)": separate writable disk
file systems a frozen root does NOT freeze). `changes`: `changes` (array of `{"type":"A|M|D","path":...}`) and `count`. Errors go to stderr as text with exit status 1 and nothing on stdout. TESTED (unit tests parse the output with std.json).

## 3. Profiles

| profile | `persist` | meaning |
|---|---|---|
| `protect` (default) | `/home`, `/var/log` | the system is reset; users' files and the logs stay |
| `lab` | `/var/log`, `/data` | users' homes are reset; a data directory (`/data`) stays |
| `public` | nothing | everything is reset; with `upper = "device"` preferred (no RAM limit on what visitors write) |

`dkfreeze profile NAME` resets `persist` to the preset; `exclude`/`unexclude` edit it. An unknown profile is refused (exit 1, nothing written).

## 4. The writable layer ("upper")

### 4.1 tmpfs
`mount -t tmpfs -o size=CAP,mode=0755,nosuid,nodev` at `/run/dkfreeze/layer`; `upper/` and `work/` inside. Default cap 50% of RAM (tmpfs only uses what is written). RAM is shared with programs: a visitor who fills the layer gets ENOSPC
(see 12), not a crash of the kernel. The layer is empty at every boot by construction: `discard` is a no-op (the tool says so).

### 4.2 device
`upper = "device"`, `device = LABEL=...`: a partition made for it (`mkfs.ext4 -L dkfreeze`; the tool does not format anything). The hook mounts it at `/run/dkfreeze/layer` and **clears it at every boot** by removing `upper/`
and `work/` (a removal, not an mkfs: it needs no mkfs tool in the initramfs; mkfs per boot is a possible later option). A device layer is preferred for `public`: it has no RAM limit. `keep = true` keeps the layer across boots (a "thawed
for a while" mode); it is dropped when the state's `gen` differs from the one stored in the layer (`.dkfreeze-gen`) or on `discard`. The layer device must not be the root device (refused). The layer's file system must support what
overlayfs needs of an upper: xattrs, d_type (ext4, xfs with ftype=1, btrfs, tmpfs). **UNTESTED**: the device path needs a block device; tests/hook.sh runs in a user namespace, where none can be mounted. Only its refusals (missing device) are tested.

## 5. Exclusions (persistent directories)

An excluded directory is a **bind mount of the same directory of the REAL root** over the overlay: `mount --bind /run/dkfreeze/lower/home /newroot/home`. They come from the real root, not from a separate partition, because that is the only
place that always exists on a stock install with one disk; a separate persistent partition would mean a second device to configure and a second fstab. If an administrator wants a separate partition for `/home` or `/data`, it
is simply mounted from fstab as usual and **is not frozen** (see below).

Consequences, all deliberate:
- The real root must be writable for exclusions, so with a non-empty `persist` it is remounted read-write (`mount -o remount,rw`) before the overlay is mounted. With an empty `persist` (the `public` profile) it stays read-only for the whole boot: the strongest state, and the reason `public` is the safest preset.
- A directory that does not exist in the real root is created there. A symbolic link is ignored with a warning (not followed).
- Paths are validated (tool and hook, independently): absolute, no `..`, no `//`, no blanks or control characters, not `/`, not `/proc /sys /dev /run` or below.
- **Other file systems are not frozen.** A separate `/home`, `/var` or `/boot` partition mounted from fstab after the overlay is writable and persistent. `dkfreeze status` (frozen boot) lists them as `unfrozen_mounts`. Freezing them too
  (an overlay per fstab entry) is NOT designed yet; for a lab, either keep it on the root file system or exclude it consciously.
- Kernel updates in `/boot` and the loader's files are outside the root file system on most installs: they are never frozen (good: that is where maintenance writes).
- Nested exclusions (`/var` and `/var/log`) are bound shortest first and are harmless.

## 6. Special file systems

`/proc`, `/sys`, `/dev`, `/run` are not part of the root file system and are not touched: the initramfs mounts them, the switch moves them, the overlay hides nothing of them. `/tmp` is on the overlay (frozen) unless the
system mounts a tmpfs there itself (then the system's own mount wins). `/var/lib/dkfreeze` is NOT an exclusion: in a frozen boot it is part of the RAM layer; the tool keeps nothing there. The maintenance runner's log
(`/var/log/dkfreeze-maintenance.log`) lives in a maintenance boot, where everything is permanent, so it survives. `/run/dkfreeze` belongs to the hook.

## 7. The real root stays reachable

The hook moves the real root mount (`mount --move ROOT /run/dkfreeze/lower`) and mounts the overlay where it was. `/run/dkfreeze/lower` is what the tool writes to in a frozen boot (the config, the state file: a change to
them must outlive the boot, so the overlay's view cannot be used): it remounts `lower` read-write for those two files and read-only again if it was (only when `persist` is empty), then writes with a rename. That is a small
window in which the real root is writable; it is a documented consequence of "no service manager, the tool is the interface". Writing under a mounted overlay's lower directory is formally undefined; the files the tool writes
(`/etc/dkfreeze.toml`, `/etc/dkfreeze/state`, `/etc/cron.d/dkfreeze`) are not read through the overlay afterwards by anything that matters in that boot (**assumed**; if a stale view shows, it is only the view until the next boot).

## 8. `commit`

Decision: **not implemented now.** `dkfreeze commit` answers with an error (exit 1) that points to maintenance. Why:
1. After a maintenance boot everything written is already permanent; the only case `commit` serves is "I made a change in a frozen boot and want to keep it".
2. That means copying paths from `upper/` into `lower/` while the overlay is mounted on top of `lower/`. The kernel documentation says that changing the lower layers of a mounted overlay gives undefined behaviour (stale
   dentries, EIO/ESTALE, with `index`/`metacopy` worse). Doing it right means remounting `lower` read-write, copying with ownership, modes, xattrs (including `security.selinux`) and handling whiteouts
   (character device 0:0: delete in `lower`) and opaque directories (`trusted.overlay.opaque`: replace the directory), redirects (`trusted.overlay.redirect`), and then rebooting at once. Every step is a way to corrupt the system
   without a visible error, on a machine whose whole point is that it is disposable.
3. The safe equivalent exists: `dkfreeze maintenance`, reboot, make the change.
If it is ever implemented: only listed paths (`commit PATH...`), refuse when `trusted.overlay.redirect` or `metacopy` is present, require `--reboot`, run in a maintenance-like window. Open question 3.

## 9. SELinux, xattrs, redirect_dir

FenrirOS's kernel (config read): `CONFIG_OVERLAY_FS=y` (built in, so no module to load), `OVERLAY_FS_REDIRECT_DIR` not set (default off), `OVERLAY_FS_INDEX`, `METACOPY`, `XINO_AUTO` not set, `REDIRECT_ALWAYS_FOLLOW=y`.
- With `redirect_dir` off, renaming a directory that exists in the lower layer returns EXDEV; `mv` falls back to copy and delete, programs that call `rename()` alone fail. The hook asks for `redirect_dir=on` explicitly. **KNOWN**: on the test machine (Ubuntu kernel 7.0, user namespace) that mount option is
  refused, and the hook falls back to a plain overlay (tested; renaming then works through the copy fallback of `mv`). **ASSUMED, untested**: a real (initramfs, non-userns) mount accepts `redirect_dir=on` on the FenrirOS kernel; the hook is written to cope with either.
- SELinux labels are `security.selinux` xattrs. tmpfs supports `security.*` xattrs (known). Overlayfs copies xattrs on copy-up (known). **UNKNOWN, must be tested in a VM under enforcing**: whether the shipped policy
  (Red Hat's `selinux-policy-targeted`) labels `overlay` as an xattr file system, and what label a file created through the overlay gets (the overlay creates the upper file with the creator's credentials, and the kernel
  overrides them for some steps). If it is wrong the symptom is `unlabeled_t` files and AVC denials. The hook runs in the same place as dkinitramfs's `50-selinux` (it is named `60-dkfreeze` so that the policy is loaded before the overlay is mounted); on other initramfs systems the order against a policy load is the adapter's job.
  Other distributions with SELinux (Fedora, RHEL) ship overlay-aware policies: assumed to work, untested.
- The whiteout character devices and `trusted.overlay.*` xattrs need CAP_SYS_ADMIN in the initial namespace; only root mounts here, so that holds. (In the user-namespace test, `user.overlay.*` is used instead.)

## 10. Upgrades and maintenance

### 10.1 Principle
An upgrade changes the real root, so it runs only in a **maintenance boot**: `dkfreeze=maintenance` (kernel word) or `once=maintenance` (the state). In a maintenance boot the hook does not mount an overlay; it makes the root writable
and says so. Everything written is permanent. The next boot is frozen again because `mode` still says `on` (the one-shot was consumed).

### 10.2 `dkfreeze maintenance [--upgrade] [--at HH:MM|none] [--reboot]`
- Sets `once=maintenance` (and bumps `gen`); with `--upgrade` also `job=upgrade` and `update=COMMAND`. It does not reboot unless `--reboot` is given. It works in a frozen boot (writes the real root, 7).
- `update` in the config chooses the command: `auto` (the first of apk, apt-get, dnf, pacman, xbps-install, zypper found in the system), a named preset (`apk`, `apt`, `dnf`, `pacman`, `xbps`, `zypper`, or `fenriros` = `apk update && apk upgrade && dksysconf run --all`),
  or `custom` with `update_command`. `dkfreeze update NAME`, or `dkfreeze update custom "COMMAND"`, sets it and shows what it will run. With no package manager found and no custom command, `maintenance --upgrade` is refused (nothing scheduled).
  Preset commands are data, TESTED only as strings; no package manager was run.
- Running the job needs something started after boot: `contrib/dkfreeze-maintenance-run`. It does nothing unless `/run/dkfreeze/mode` says `maintenance` and `job=upgrade`; it runs the command with `sh -c`, logs to `/var/log/dkfreeze-maintenance.log`, calls `dkfreeze finish` (clears
  job, update and once) and reboots (`DKFREEZE_NO_REBOOT=1` to look first). The tool itself needs no service manager; the runner is a required piece only for `--upgrade`, and a person doing the upgrade by hand needs none. Examples
  (systemd unit, dinit service, OpenRC script; NOT TESTED) are in `contrib/examples/`; FenrirOS's dinit service is in `packaging/fenriros/`.
- A failed update still ends: the log has the status, `finish` runs, the reboot freezes again. (Open question 5: stay in maintenance after a failure?)

### 10.3 Scheduled unattended maintenance
`--at HH:MM` writes `/etc/cron.d/dkfreeze`: `M H * * * root dkfreeze maintenance --upgrade --reboot` (with a PATH line), and `maintenance_at` in the config; `--at none` removes it. Any cron daemon that reads `/etc/cron.d` works; a
systemd timer example is in `contrib/examples/`. The machine must be on and cron running at that time; a machine that is off just skips the day. Written in a frozen boot it goes to the real root (7) and takes effect from the next boot. NOT TESTED beyond the file's text. Open question 4: the brief said "[--at TIME] (one-shot)"; it is implemented as a recurring daily schedule, because a one-shot-at-a-time needs `at(1)`, which not every system has.

## 11. Boot loader integration

The interface is the kernel command line; **no boot loader support is required**. `dkfreeze maintenance` works through the state file with every loader. A maintenance **boot entry is optional**, for a person at the keyboard:
`contrib/examples/bootloaders.md` lists GRUB (`grub-reboot` with `GRUB_DEFAULT=saved`), systemd-boot (`bootctl set-oneshot`), dklilo (a labelled entry; dklilo has no one-shot) and the generic menu edit, each marked untested. The FenrirOS
tools were read, not modified: `dklilo.conf` entries are `image =` blocks with `label` and `append` (dklilo(5)); `gen-systemd-boot` writes Boot Loader Specification entries from `/boot/vmlinuz-*`; the installer
supports dklilo, GRUB and systemd-boot. To get a standing maintenance entry automatically, those generators would need a hook that adds `dkfreeze=maintenance`: a request, not done. A permanent maintenance entry reachable by visitors undoes the freeze: password-protect the loader or do not add it.

## 12. Failure modes

| situation | what happens |
|---|---|
| overlay does not mount, tmpfs cannot be mounted, layer device missing or unmountable, bad state | everything the hook did is undone (binds, overlay, layer, the root moved back), the root stays as it was mounted, `/run/dkfreeze/mode` = `failed`, `why` has the reason, one warning line on the console; **the boot continues**. TESTED (tests/hook.sh: bad tmpfs size, missing device, unknown upper, unknown mode). `status` shows the reason. |
| the one-shot cannot be cleared | a warning; the next boot repeats the maintenance boot (fails open to unfrozen; the tool's `status` shows it) |
| layer full (tmpfs cap or device) | writes fail with ENOSPC; the system keeps running; nothing the hook can repair; reboot clears it. `changes` shows what filled it. A watchdog service is not designed. |
| a failing `/init` retry (the root is mounted again after an earlier pass) | the hook drops what an earlier pass left first (idempotent) |
| real root cannot be made writable (for exclusions or the one-shot) | `failed` with the reason; plain root |
| hook script missing from the image | the system boots unfrozen and silently: `status` says "not frozen (the hook did nothing)" while `next boot: frozen`. Run the initramfs generator after `enable` (the FenrirOS package's post-install should do it). |
| the root's fstab entry asks for `remount,rw` of `/` with ext4 options | **UNKNOWN**: remounting an overlay with the lower fs's options may be refused by mount(8); must be tested in a VM (in the first boot test: look for a failed `remount` message) |
| power loss | the real root is mounted read-write only with exclusions or in maintenance; then it is as safe as any ext4 root. With none, nothing on disk changed. |

## 13. Portability

The core assumes the Linux kernel with overlayfs and a POSIX sh with `mount --bind/--move`. Nothing else.
- **Core and adapters.** `initramfs/core/dkfreeze-hook.sh` defines functions only; an adapter sources it and calls `dkfreeze_hook ROOT` after the real root is on ROOT and before the switch. It sets nothing but the optional `dkf_rootdev`. Adapters:
  `dkinitramfs` (FenrirOS: the core and the adapter are concatenated into one post-mount hook by the recipe; written, the hook logic is TESTED, the dkinitramfs integration was not run), `dracut` (module `90dkfreeze`, pre-pivot hook; **written, not tested**),
  `initramfs-tools` (a build hook and an init-bottom script; **written, not tested**), `mkinitcpio` (install and late hook; **written, not tested**), `generic` ("call this from your init before switch_root"; **TESTED**: it is exactly what `tests/hook.sh` does, with roots at `/newroot` and `/sysroot`).
  All of them are shellcheck-clean (`-s dash`; the two build-time scripts for dracut and mkinitcpio with `-s bash`). Where each puts ROOT: dracut `$NEWROOT` (/sysroot), initramfs-tools `$rootmnt` (/root), mkinitcpio `/new_root`, dkinitramfs `/newroot`.
  What each system needs to carry `/run` across: util-linux and busybox `switch_root`, dracut, initramfs-tools (`run-init` after it moves /run) and mkinitcpio's `switch_root` all move `/run`; a hand-made pivot_root init must `mount --move /run`. Under systemd in the initramfs (dracut, mkinitcpio's systemd hook) the units move /run and `/sysroot`
  submounts at switch: assumed, untested.
- **Busybox.** `mount --bind` and `--move`, `mountpoint -q`, `rm -rf` exist in busybox; `sync -f` does not (ignored). Only exercised with util-linux and dash here.
- **musl or glibc.** The tool is one static executable; no libc feature is used beyond what Zig's std does; `build.zig` links libc and makes a static build on musl targets (as dkpkgs and dksysconf do). For a glibc distribution, build for the native target (dynamic) or `-Dtarget=x86_64-linux-musl`. Only the host build was run.
- **Init system.** None is needed by the tool or the hook. Only `--upgrade` needs the runner started at boot (examples for systemd, dinit, OpenRC, cron/timer), and `--at` needs cron or a timer.
- **Package manager.** Not assumed; see 10.2. **Packaging.** `build.zig` has no distribution assumptions; FenrirOS's recipe, hook assembly, default config and dinit service are in `packaging/fenriros/`.
- **File system types.** The lower can be any file system overlayfs accepts as a lower layer (ext4, xfs with ftype=1, btrfs, f2fs...). ZFS as lower (FenrirOS supports ZFS roots) **UNKNOWN**: depends on the OpenZFS version; must be tested before claiming it. Not usable as an upper. A root already on overlayfs (live ISOs) or squashfs works as a lower;
  a live medium is already frozen by design (live-initramfs) and needs no dkfreeze.
- **SELinux** differs by distribution policy: section 9. **Distribution tests:** none of them were run; the target systems are not on this machine.

## 14. Front ends (a graphical tool, scripts, SSH)

The CLI is the only interface; no GUI code exists. Every command is non-interactive (no prompts, ever), works over SSH, prints errors to stderr, and has stable exit codes: 0 ok, 1 failure (message on stderr), 2 usage error. `status --json` and `changes --json` are for scripts and for a future DKDE front end.
What a front end needs:

| command | needs root | takes effect |
|---|---|---|
| `status --json` | no (reads the config world-readable, `/run/dkfreeze` world-readable) | now |
| `changes --json` | root if the layer is not world-readable (it is root's directory tree: yes, run as root) | now |
| `enable`, `disable`, `profile`, `exclude`, `unexclude`, `update` | yes | **next boot** |
| `maintenance`, `discard` | yes | **next boot** (`--reboot` reboots at once) |

A graphical tool must say that freeze and thaw take effect at the **next boot**, and offer a reboot button (which would call `maintenance --reboot` or the system's reboot). The expected route: a polkit-authorised helper runs `dkfreeze` as root with fixed argument lists; the GUI
never writes the files itself. Because the config is parsed strictly, a front end can show the tool's stderr as is. `--root DIR` and `--dry-run` exist for tests, not for front ends.

## 15. Tested, written, unknown

TESTED (run): `zig build test` (config parser, validators, state file, every command with a scratch `--root`, JSON parsed back with std.json); `tests/hook.sh` (31 checks, user+mount namespace, tmpfs and ramfs, no VM): no-op without state, frozen with tmpfs layer, file creation and deletion
(whiteout) not reaching the real root, an excluded directory writing through and surviving a simulated reboot, empty `persist` leaves the real root read-only, kernel words `off`, `on`, `maintenance`, one-shot consumed, failures falling back (bad size, missing device, unknown kind, unknown mode, unknown word), bad exclusions ignored, root at `/sysroot`, redirect_dir refusal handled, the dkinitramfs hook as the recipe assembles it (core + adapter).
WRITTEN, NOT RUN: the dkinitramfs integration, the dracut, initramfs-tools and mkinitcpio adapters, the systemd/dinit/OpenRC examples, the maintenance runner (shellcheck only), `maintenance --upgrade`'s real package-manager commands, `--reboot`, remounting in a real frozen boot, bootloader recipes.
UNKNOWN: SELinux labels on overlay (enforcing), redirect_dir=on in a real mount, ZFS lower, the `remount,rw /` question of 12, device-layer behaviour, systemd-initrd behaviour.

## 16. Open questions for the user

1. Separate fstab file systems (`/home` partition) are not frozen. Freeze them too (a second overlay per entry) or only document it?
2. Device layer: clear by removal (now) or `mkfs` at every boot (needs mkfs in the initramfs, cleaner and faster for big layers)?
3. `commit`: leave unimplemented (now), or implement `commit PATH...` with the restrictions of section 8?
4. `--at TIME`: daily recurring (now) or really one-shot?
5. A failed maintenance update: reboot into the frozen system (now) or stay in maintenance and keep the log on screen?
6. A real standing maintenance entry in dklilo/GRUB/systemd-boot generators: ask those tools to add it?
