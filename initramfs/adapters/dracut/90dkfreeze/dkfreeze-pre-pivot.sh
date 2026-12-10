#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# dracut pre-pivot hook: the root is on $NEWROOT (/sysroot). With systemd in the initramfs this runs from dracut-pre-pivot.service, before
# initrd-switch-root; whether systemd then carries the overlay over unchanged is NOT TESTED.
# shellcheck shell=sh disable=SC1091
. /lib/dkfreeze/dkfreeze-hook.sh
dkfreeze_hook "${NEWROOT:-/sysroot}"
