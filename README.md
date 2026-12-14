# dkfreeze

Reset on reboot: an OverlayFS layer over a read-only root, in RAM or on a partition, cleared at every boot. Visitors may install or break anything; after a reboot it is as it was, `/home` included unless you keep it.
Made for library and lab computers. It works on any Linux with overlayfs: the core is distribution-independent (FenrirOS's integration is in `packaging/fenriros/`).

**It is not a security boundary.** Root on the running machine can undo it (the real root is at `/run/dkfreeze/lower`). It protects against mess, not against an attacker with root.

```
dkfreeze enable                      # profile "protect": keeps /home and /var/log; frozen from the next boot
dkfreeze enable --profile public     # keeps nothing
dkfreeze exclude /srv/books          # keep one more directory
dkfreeze status [--json]             # is THIS boot frozen? what is configured?
dkfreeze changes [--json]            # what has been written since boot
dkfreeze maintenance --upgrade       # next boot: unfrozen, runs the update command; the boot after is frozen again
dkfreeze maintenance --at 03:30      # RECURRING: every day at 03:30 (not one-shot); a failed update stays in maintenance, an unattended boot reboots after maintenance_timeout (2h)
dkfreeze update apt                  # what --upgrade runs (auto, apk, apt, dnf, pacman, xbps, zypper, fenriros, custom "CMD")
dkfreeze disable
```

Separate file systems from fstab (a /home or /data partition) are frozen too; `exclude` their mount point to keep one. `dkfreeze mounts off` (or `enable --no-mounts`) freezes only the root. Not frozen: the EFI partition, network and not-yet-unlocked file systems (`status` says which).

Kernel words for one boot: `dkfreeze=on|off|maintenance|discard`. `dkfreeze --help` lists every command; `man dkfreeze` (source: `docs/manpages/dkfreeze.md`) is the full reference; `docs/DKFREEZE-SPEC.md` is the design. `dkfreeze help COMMAND` (or `COMMAND --help`) shows one command; `-h` and `-V` work as `--help` and `--version`.

## Parts

- `src/`: the tool (Zig 0.17.1, static). `zig build`, `zig build test`.
- `initramfs/core/dkfreeze-hook.sh`: the overlay logic, POSIX sh. `initramfs/adapters/`: dkinitramfs (FenrirOS), dracut, initramfs-tools, mkinitcpio, generic ("call it from your init before switch_root").
- `contrib/`: the maintenance runner and examples for systemd, dinit, OpenRC, cron, boot loaders.
- `docs/manpages/dkfreeze.md`: the manual (template format, rendered by dkman). `dkfreeze.1` is generated from it: `python3 tools/md2man.py docs/manpages/dkfreeze.md VERSION DATE > dkfreeze.1`.
- `tests/hook.sh` (core hook, 47 checks) and `tests/runner.sh` (maintenance runner, 10 checks): user+mount namespace, no VM, no root: `sh tests/hook.sh`.

## Status

0.1.0-rc.3. Tested: the tool's unit tests, the core hook in a namespace (tmpfs layer, exclusions, kernel words, one-shot, fallbacks). Written but not run: the dracut, initramfs-tools and mkinitcpio adapters, the dkinitramfs integration in a real boot, the
device layer, the read-only mount of real separate partitions, SELinux enforcing, scheduled maintenance. `commit` is not implemented on purpose. Details: the spec, section 15.

Licence: GPL-2.0-or-later.
