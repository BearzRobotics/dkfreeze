#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck disable=SC2154  # moddir is dracut's
# dracut module for dkfreeze. NOT TESTED (written from dracut's documentation). Copy this directory to /usr/lib/dracut/modules.d/90dkfreeze/ together
# with initramfs/core/dkfreeze-hook.sh (as dkfreeze-hook.sh) and dkfreeze-pre-pivot.sh, then: dracut --add dkfreeze --force
# (or add_dracutmodules+=" dkfreeze " in /etc/dracut.conf.d/dkfreeze.conf).

# not included by default: only when asked for
check() { return 255; }
depends() { echo base; return 0; }
installkernel() { instmods overlay; }
install() {
    inst_multiple mount umount mountpoint mkdir rm mv cat
    inst_multiple -o blkid sync
    inst_simple "$moddir/dkfreeze-hook.sh" /lib/dkfreeze/dkfreeze-hook.sh
    inst_hook pre-pivot 90 "$moddir/dkfreeze-pre-pivot.sh"
}
