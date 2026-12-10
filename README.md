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
dkfreeze maintenance --at 03:30      # every day at 03:30
dkfreeze update apt                  # what --upgrade runs (auto, apk, apt, dnf, pacman, xbps, zypper, fenriros, custom "CMD")
dkfreeze disable
```

Kernel words for one boot: `dkfreeze=on|off|maintenance|discard`. `dkfreeze(1)` and `docs/DKFREEZE-SPEC.md` say the rest.

## Parts

- `src/`: the tool (Zig 0.17.1, static). `zig build`, `zig build test`.
- `initramfs/core/dkfreeze-hook.sh`: the overlay logic, POSIX sh. `initramfs/adapters/`: dkinitramfs (FenrirOS), dracut, initramfs-tools, mkinitcpio, generic ("call it from your init before switch_root").
- `contrib/`: the maintenance runner and examples for systemd, dinit, OpenRC, cron, boot loaders.
- `tests/hook.sh`: tests the core in a user+mount namespace, no VM and no root: `sh tests/hook.sh`.

## Status

0.1.0-rc.1. Tested: the tool's unit tests, the core hook in a namespace (tmpfs layer, exclusions, kernel words, one-shot, fallbacks). Written but not run: the dracut, initramfs-tools and mkinitcpio adapters, the dkinitramfs integration in a real boot, the
device layer, SELinux enforcing, scheduled maintenance. `commit` is not implemented on purpose. Details: the spec, section 15.

Licence: GPL-2.0-or-later.
