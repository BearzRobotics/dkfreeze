# SPDX-License-Identifier: GPL-2.0-or-later
# Any other initramfs: put initramfs/core/dkfreeze-hook.sh into the image (say /lib/dkfreeze/dkfreeze-hook.sh) with mount, umount, mountpoint,
# mkdir, rm, mv, cat (blkid for a device layer) and the overlay module, then call this from your init AFTER the real root is mounted on $ROOT and
# BEFORE switch_root / pivot_root / exec run-init. Nothing else changes: /run must be a tmpfs the switch carries over (util-linux and busybox
# switch_root do; a plain pivot_root needs a `mount --move /run "$ROOT/run"` of yours). TESTED: this mode is what tests/hook.sh runs.
# shellcheck shell=dash disable=SC1091
ROOT=${ROOT:-/newroot}
. /lib/dkfreeze/dkfreeze-hook.sh
dkfreeze_hook "$ROOT"      # always returns 0; look at /run/dkfreeze/mode (frozen|maintenance|off|failed) and /run/dkfreeze/why if you want to say something
