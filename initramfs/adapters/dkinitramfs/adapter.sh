# SPDX-License-Identifier: GPL-2.0-or-later
# dkfreeze adapter for FenrirOS's dkinitramfs. The packaging recipe makes /usr/lib/dkinitramfs/hooks/post-mount.d/60-dkfreeze by putting
# initramfs/core/dkfreeze-hook.sh in front of this file; /init sources it after the root is on /newroot ($dev is /init's root device).
# shellcheck shell=dash disable=SC2154,SC2034
dkf_rootdev=${dev:-}
dkfreeze_hook /newroot
