#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck disable=SC2319,SC2034,SC1091,SC2013,SC2043,SC2030,SC2031  # test script: $? after a condition is intended; the hook reads rwmode and dev as /init sets them
# Tests initramfs/core/dkfreeze-hook.sh (the portable core; adapters only call it) without a VM: an unprivileged user+mount namespace (unshare -rm), a tmpfs scratch root chrooted into, plain mounts.
# The "real root" is a directory bind-mounted on /newroot (read-only, as /init leaves it). The device layer needs a block device and is NOT covered here.
# Usage: tests/hook.sh   (no root needed)
if [ -z "$DKF_INNER" ]; then
    HERE=$(cd "$(dirname "$0")/.." && pwd)
    export DKF_INNER=1 DKF_SRC="$HERE" DKF_SELF="$0"
    nice -n 10 unshare -rmpf --propagation private sh "$0"
    rc=$?
    rmdir /tmp/dkf-test.* 2> /dev/null   # the scratch directories, empty once their namespace is gone
    exit "$rc"
fi
if [ "$DKF_INNER" = 1 ]; then
    # phase 1: build the scratch root and enter it
    S=$(mktemp -d /tmp/dkf-test.XXXXXX) || exit 1
    mount -t tmpfs t "$S" || exit 1
    mkdir -p "$S/proc" "$S/dev" "$S/tmp" "$S/run" "$S/newroot" "$S/usr" "$S/t"
    for d in usr; do mount --rbind "/$d" "$S/$d" || exit 1; done
    for l in bin sbin lib lib64; do [ -e "/$l" ] && ln -s "usr/$l" "$S/$l"; done
    mount -t proc p "$S/proc" || exit 1
    mount --bind /dev/null "$S/dev/null" 2> /dev/null || { touch "$S/dev/null"; mount --bind /dev/null "$S/dev/null"; }
    cp "$DKF_SRC/initramfs/core/dkfreeze-hook.sh" "$S/t/hook"; cat "$DKF_SRC/initramfs/core/dkfreeze-hook.sh" "$DKF_SRC/initramfs/adapters/dkinitramfs/adapter.sh" > "$S/t/hook60"; cp "$DKF_SELF" "$S/t/test.sh"
    export DKF_INNER=2
    exec chroot "$S" /bin/sh /t/test.sh
fi

fails=0 n=0
ok() { n=$((n + 1)); if [ "$1" = 0 ]; then echo "ok $n - $2"; else echo "FAIL $n - $2"; fails=$((fails + 1)); fi; }
isfrozen() { [ "$(cat /run/dkfreeze/mode 2> /dev/null)" = frozen ]; }
mode() { cat /run/dkfreeze/mode 2> /dev/null; }
say() { echo "init: $*"; }

teardown() {
    # every mount under /newroot and /run/dkfreeze, the deepest first, then the fake command line
    for m in $(while read -r _ _ _ _ mp _; do case $mp in /newroot* | /sysroot* | /run/dkfreeze*) echo "$mp" ;; esac; done < /proc/self/mountinfo | sort -r); do umount "$m" 2> /dev/null; done
    umount /proc/cmdline 2> /dev/null
    rm -rf /run/dkfreeze
}
# the real root where the hook leaves it: under /run/dkfreeze/lower when frozen, else still on /newroot
lw() { if mountpoint -q /run/dkfreeze/lower; then echo /run/dkfreeze/lower; else echo /newroot; fi; }
# realroot: a real file system (its own ramfs: a tmpfs cannot be remounted read-only in a user namespace), filled, then read-only, as /init leaves the root
realroot() { # STATE-LINES...
    mount -t ramfs -o mode=0755 realroot /newroot || exit 1
    mkdir -p /newroot/etc/dkfreeze /newroot/home/u /newroot/var/log /newroot/usr/d1 /newroot/sbin /newroot/data /newroot/srv /newroot/boot/efi /newroot/mnt/x
    [ -n "$FSTAB" ] && printf '%s\n' "$FSTAB" > /newroot/etc/fstab
    echo hello > /newroot/usr/file; echo visitor > /newroot/home/u/doc; echo log1 > /newroot/var/log/l; : > /newroot/sbin/init
    if [ $# -gt 0 ]; then for l in "$@"; do echo "$l"; done > /newroot/etc/dkfreeze/state; fi
    mount -o remount,ro /newroot
}
# setup CMDLINE-WORDS [STATE-LINES...]: a fresh real root on /newroot, a fake kernel command line
setup() {
    teardown
    words=$1; shift
    echo "root=/dev/x ro $words" > /t/cmdline
    mount --bind /t/cmdline /proc/cmdline
    realroot "$@"
}
# reboot: everything the hook mounted goes, the same real root (not refilled: it is the disk) is mounted again
reboot() {
    umount /newroot/home 2> /dev/null; umount /newroot/var/log 2> /dev/null; umount /newroot
    umount /run/dkfreeze/layer; mount --move /run/dkfreeze/lower /newroot; mount -o remount,ro /newroot; rm -rf /run/dkfreeze
}
runhook() { ( . /t/hook; dkfreeze_hook "${ROOT:-/newroot}" ) > /t/hook.out 2>&1; }

# 1. nothing enabled, nothing asked: silent, root untouched
setup ''
runhook; [ ! -e /run/dkfreeze ] && [ ! -s /t/hook.out ] && [ "$(cat /newroot/usr/file)" = hello ]; ok $? "no state file and no kernel word: nothing happens, nothing printed"

# 2. state mode=off
setup '' mode=off
runhook; [ ! -e /run/dkfreeze ]; ok $? "mode=off: nothing happens"

# 3. frozen, tmpfs, one exclusion
setup '' mode=on upper=tmpfs size=16m 'persist=/home'
runhook; isfrozen; ok $? "mode=on: frozen ($(cat /t/hook.out))"
grep -q ' - overlay ' /proc/self/mountinfo; ok $? "/newroot is an overlay"
[ "$(cat /newroot/usr/file)" = hello ]; ok $? "the real root's files are visible"
echo new > /newroot/usr/created; [ -e /run/dkfreeze/layer/upper/usr/created ] && [ ! -e "$(lw)"/usr/created ]; ok $? "a new file lands in the RAM layer, not in the real root"
rm /newroot/usr/file; [ ! -e /newroot/usr/file ] && [ -e "$(lw)"/usr/file ]; ok $? "deleting a real-root file is a whiteout; the real root keeps it"
# redirect_dir=on is refused in a user namespace (user.overlay xattrs): the hook then mounts without it, and a rename of a real-root directory is EXDEV
if grep -q '^redirect_dir=on' /run/dkfreeze/info; then
    mv /newroot/usr/d1 /newroot/usr/d2 2> /dev/null; [ -d /newroot/usr/d2 ] && [ ! -e /newroot/usr/d1 ]; ok $? "renaming a real-root directory works (redirect_dir=on)"
else
    mv /newroot/usr/d1 /newroot/usr/d2 2> /dev/null; echo "ok - (redirect_dir=on not testable here: the namespace refused it and the hook fell back to a plain overlay; mv of a real-root directory then copies: $([ -d /newroot/usr/d2 ] && echo worked || echo FAILED))"
fi
echo more > /newroot/home/u/doc2; [ -e "$(lw)"/home/u/doc2 ]; ok $? "the excluded /home writes through to the real root"
echo l2 >> /newroot/var/log/l; ! grep -q l2 "$(lw)"/var/log/l; ok $? "/var/log is not excluded here: it is frozen"
( echo x > /run/dkfreeze/lower/usr/w ) 2> /dev/null; [ -e "$(lw)"/usr/w ]; ok $? "the real root is writable (an exclusion needs it)"
reboot
runhook; isfrozen && [ ! -e /newroot/usr/created ] && [ -e /newroot/usr/file ] && [ -d /newroot/usr/d1 ] && [ -e /newroot/home/u/doc2 ]; ok $? "after a reboot: the changes are gone, the excluded /home keeps doc2"

# 4. public: no exclusions, the real root stays read-only
setup '' mode=on size=16m persist=
runhook; isfrozen; ok $? "no exclusions: frozen"
( echo x > /run/dkfreeze/lower/usr/w ) 2> /dev/null; [ ! -e "$(lw)"/usr/w ]; ok $? "no exclusions: the real root stays read-only underneath"

# 5. kernel word off wins over the state
setup 'dkfreeze=off' mode=on size=16m
runhook; [ "$(mode)" = off ] && ! grep -q ' - overlay ' /proc/self/mountinfo; ok $? "dkfreeze=off: boots the plain root, mode says off"

# 6. kernel word on wins over a state that says off
setup 'dkfreeze=on' mode=off size=16m
runhook; isfrozen; ok $? "dkfreeze=on: frozen although the state says off"

# 7. maintenance by kernel word: no overlay, root writable
setup 'dkfreeze=maintenance' mode=on size=16m
runhook; echo m > /newroot/usr/m; [ "$(mode)" = maintenance ] && [ -e "$(lw)"/usr/m ] && ! grep -q ' - overlay ' /proc/self/mountinfo; ok $? "dkfreeze=maintenance: writes are permanent"

# 8. one-shot maintenance in the state file is used up by one boot
setup '' mode=on size=16m once=maintenance gen=3
runhook; [ "$(mode)" = maintenance ]; ok $? "once=maintenance: this boot is a maintenance boot"
! grep -q '^once=' "$(lw)"/etc/dkfreeze/state && grep -q '^mode=on' "$(lw)"/etc/dkfreeze/state && grep -q '^gen=3' "$(lw)"/etc/dkfreeze/state; ok $? "the one-shot is removed from the state file, the rest kept"
mount -o remount,ro /newroot; rm -rf /run/dkfreeze
runhook; isfrozen; ok $? "the next boot is frozen again"

# 9. failures fall back to the plain root, read-only, with a warning, and never stop
setup '' mode=on size=bogus
runhook; [ "$(mode)" = failed ] && [ -e /newroot/etc/dkfreeze/state ] && [ "$(cat /newroot/usr/file)" = hello ] && ! grep -q ' - overlay ' /proc/self/mountinfo && grep -q 'NOT FROZEN' /t/hook.out; ok $? "a tmpfs that will not mount: plain root back on /newroot, warned ($(cat /run/dkfreeze/why))"
( echo x > /newroot/usr/w ) 2> /dev/null; [ ! -e "$(lw)"/usr/w ]; ok $? "the fallback root is read-only"
! mountpoint -q /run/dkfreeze/lower && ! mountpoint -q /run/dkfreeze/layer; ok $? "the fallback leaves no mounts behind"
setup '' mode=on upper=device device=LABEL=no-such-label
runhook; [ "$(mode)" = failed ] && grep -q 'not there' /run/dkfreeze/why && [ -e /newroot/usr/file ]; ok $? "a missing layer device: fallback ($(cat /run/dkfreeze/why))"
setup '' mode=on upper=floppy
runhook; [ "$(mode)" = failed ]; ok $? "an unknown upper kind: fallback"
setup '' mode=sideways
runhook; [ "$(mode)" = failed ] && [ -e /newroot/usr/file ]; ok $? "an unknown mode: boots unfrozen, says failed"
setup 'dkfreeze=bogus' mode=off
runhook; [ ! -e /run/dkfreeze ] && grep -q 'unknown kernel word' /t/hook.out; ok $? "an unknown kernel word is ignored with a warning"

# 10. bad exclusions are ignored, good ones kept
setup '' mode=on size=16m 'persist=/proc /home /../etc /var/log/../x'
runhook; isfrozen && mountpoint -q /newroot/home && ! mountpoint -q /newroot/proc; ok $? "unacceptable exclusions are ignored, /home kept"

# 11. another root path (dracut uses /sysroot, initramfs-tools /root, mkinitcpio /new_root): the core takes it as an argument
setup '' mode=on size=16m persist=/home
mkdir -p /sysroot; mount --move /newroot /sysroot
ROOT=/sysroot runhook; echo y > /sysroot/usr/created2; isfrozen && [ ! -e /run/dkfreeze/lower/usr/created2 ] && [ -e /run/dkfreeze/layer/upper/usr/created2 ] && mountpoint -q /sysroot/home; ok $? "root at /sysroot: frozen there ($(cat /t/hook.out))"
umount /sysroot/home; umount /sysroot; umount /run/dkfreeze/layer; umount /run/dkfreeze/lower; rm -rf /run/dkfreeze
mkdir -p /sysroot; mount -t ramfs r /sysroot; mkdir -p /sysroot/etc/dkfreeze; echo mode=on > /sysroot/etc/dkfreeze/state; mount -o remount,ro /sysroot
ROOT=/sysroot runhook; [ "$(mode)" = failed ] || isfrozen; ok $? "a root without the usual directories still ends frozen or cleanly failed ($(mode))"
( echo z > /sysroot/zz ) 2> /dev/null; ok 0 "(info) a no-persist root is read-only underneath: $([ -e /run/dkfreeze/lower/zz ] && echo NO || echo yes)"

# 12. separate file systems from fstab are frozen too, unless excluded. The disks are fake: a wrapper around mount turns /dev/fakeN into a bind of /t/disk/fakeN
# (a block device cannot be mounted in a user namespace), so the read-only mounting of the lower is NOT exercised here, only the layering, exclusions and fstab handling
mkdir -p /t/bin /t/disk
cat > /t/bin/mount << 'WRAP'
#!/bin/sh
case "$*" in *remount,rw*/run/dkfreeze/m/*) eval "last=\${$#}"; exec /usr/bin/mount -o remount,bind,rw "$last" ;; esac
for a in "$@"; do case $a in /dev/fake*) eval "last=\${$#}"; mkdir -p "/t/disk${a#/dev}"; exec /usr/bin/mount --bind "/t/disk${a#/dev}" "$last" ;; esac; done
exec /usr/bin/mount "$@"
WRAP
cat > /t/bin/blkid << 'WRAP'
#!/bin/sh
case "$*" in *LABEL=data*) echo /dev/fake1 ;; *) exit 2 ;; esac
WRAP
chmod +x /t/bin/mount /t/bin/blkid
runhook_fake() { ( PATH=/t/bin:$PATH; . /t/hook; dkfreeze_hook "${ROOT:-/newroot}" ) > /t/hook.out 2>&1; }
FS_BASE='UUID=aaaa / ext4 defaults 0 1
LABEL=data /data ext4 defaults 0 2
/dev/fake2 /srv ext4 defaults 0 2
/dev/nodev /mnt/x ext4 noauto 0 0
LABEL=efi /boot/efi vfat defaults 0 2'
rm -rf /t/disk/*; mkdir -p /t/disk/fake1 /t/disk/fake2; echo d1 > /t/disk/fake1/d1; echo s1 > /t/disk/fake2/s1
FSTAB=$FS_BASE setup '' mode=on size=16m persist=/home
runhook_fake; isfrozen; ok $? "separate mounts: frozen ($(tr '\n' ' ' < /t/hook.out))"
[ "$(cat /newroot/data/d1)" = d1 ] && [ "$(cat /newroot/srv/s1)" = s1 ]; ok $? "the separate file systems' files are visible through their overlays"
echo n > /newroot/data/new; echo n > /newroot/srv/new; [ ! -e /t/disk/fake1/new ] && [ ! -e /t/disk/fake2/new ] && [ -e /run/dkfreeze/layer/m/1/upper/new ]; ok $? "writes to a separate file system land in the layer, not on its disk"
rm /newroot/data/d1; [ ! -e /newroot/data/d1 ] && [ -e /t/disk/fake1/d1 ]; ok $? "deleting a file of a separate file system is a whiteout"
grep -q '^frozen /data ext4' /run/dkfreeze/mounts && grep -q '^frozen /srv ext4' /run/dkfreeze/mounts && grep -q '^persistent /boot/efi vfat' /run/dkfreeze/mounts && ! grep -q '/mnt/x' /run/dkfreeze/mounts; ok $? "the mounts file says frozen: /data /srv; persistent: the vfat ESP; noauto is not listed"
grep -q '^# dkfreeze: frozen.*LABEL=data /data' /newroot/etc/fstab && grep -q '^# dkfreeze: frozen.*/dev/fake2 /srv' /newroot/etc/fstab && grep -q '^LABEL=efi /boot/efi' /newroot/etc/fstab && grep -q '^UUID=aaaa / ' /newroot/etc/fstab && ! grep -q dkfreeze /run/dkfreeze/lower/etc/fstab; ok $? "this boot's fstab has the frozen entries commented out; the real fstab is untouched"
echo h > /newroot/home/u/doc3; [ -e /run/dkfreeze/lower/home/u/doc3 ]; ok $? "the root's own exclusion still works next to separate mounts"
# an exclusion inside a frozen separate file system
FSTAB=$FS_BASE setup '' mode=on size=16m 'persist=/data/keep'
runhook_fake; mkdir -p /newroot/data/keep; echo k > /newroot/data/keep/k; echo o > /newroot/data/other; [ -e /t/disk/fake1/keep/k ] && [ ! -e /t/disk/fake1/other ]; ok $? "an excluded directory inside a separate file system is kept on that disk, the rest of it is frozen"
# the separate mount point itself excluded: persistent, left to fstab
FSTAB=$FS_BASE setup '' mode=on size=16m 'persist=/data'
runhook_fake; grep -q '^persistent /data ext4 excluded' /run/dkfreeze/mounts && ! grep -q '^# dkfreeze.*LABEL=data' /newroot/etc/fstab && isfrozen && grep -q '^frozen /srv' /run/dkfreeze/mounts; ok $? "excluding a mount point leaves that file system to fstab (persistent), the others stay frozen"
# one that cannot be mounted does not stop the rest
FSTAB='UUID=aaaa / ext4 defaults 0 1
LABEL=missing /data ext4 defaults 0 2
/dev/fake2 /srv ext4 defaults 0 2' setup '' mode=on size=16m persist=
runhook_fake; isfrozen && grep -q '^persistent /data ext4 the device' /run/dkfreeze/mounts && grep -q '^frozen /srv' /run/dkfreeze/mounts; ok $? "a device that is not there in the initramfs: that mount stays persistent, the boot is frozen ($(grep persistent /run/dkfreeze/mounts))"
# a failing overlay after separate mounts were made: all undone
FSTAB=$FS_BASE setup '' mode=on upper=tmpfs size=16m persist=
( PATH=/t/bin:$PATH; . /t/hook; dkf_root=/newroot; dkf_was_ro=1; dkf_state=/newroot/etc/dkfreeze/state; dkf_ex_raw=''; dkf_upper=tmpfs dkf_size=16m dkf_keep=no dkf_clear=0 dkf_gen=0 dkf_persist=''; dkf_freeze && dkf_undo; echo "mounts left: $(grep -c ' - overlay \| /run/dkfreeze/' /proc/self/mountinfo)" ) > /t/hook.out 2>&1
grep -q "mounts left: 0" /t/hook.out && [ -e /newroot/usr/file ] && [ -d /newroot/data ]; ok $? "dkf_undo after a full freeze with separate mounts leaves nothing mounted ($(tail -1 /t/hook.out))"

# 12b. the global opt-out: freeze_mounts=no (state) or dkfreeze.mounts=off (kernel word): only the root is frozen, fstab file systems are left alone
FSTAB=$FS_BASE setup '' mode=on size=16m persist=/home freeze_mounts=no
runhook_fake; isfrozen && [ ! -s /run/dkfreeze/mounts ] && ! grep -q ' /newroot/data ' /proc/self/mountinfo && ! grep -q ' /newroot/srv ' /proc/self/mountinfo && ! grep -q dkfreeze /newroot/etc/fstab && grep -q '^freeze_mounts=no' /run/dkfreeze/info; ok $? "freeze_mounts=no: only the root is frozen; no overlay on fstab file systems, fstab untouched"
[ ! -d /run/dkfreeze/m ] || [ -z "$(ls /run/dkfreeze/m)" ]; ok $? "freeze_mounts=no: no separate file system was mounted by the hook"
echo r > /newroot/usr/created3; [ -e /run/dkfreeze/layer/upper/usr/created3 ]; ok $? "freeze_mounts=no: the root is still frozen"
FSTAB=$FS_BASE setup 'dkfreeze.mounts=off' mode=on size=16m persist=
runhook_fake; isfrozen && [ ! -s /run/dkfreeze/mounts ] && ! grep -q ' /newroot/data ' /proc/self/mountinfo; ok $? "the kernel word dkfreeze.mounts=off does the same for one boot"
FSTAB=$FS_BASE setup 'dkfreeze.mounts=on' mode=on size=16m persist= freeze_mounts=no
runhook_fake; grep -q '^frozen /data' /run/dkfreeze/mounts; ok $? "dkfreeze.mounts=on overrides freeze_mounts=no for one boot"

# 13. the dkinitramfs hook as the recipe builds it (core + adapter, sourced by /init with its variable $dev set)
setup '' mode=on size=16m persist=/home
( dev=/dev/vda1; . /t/hook60 ) > /t/hook.out 2>&1; isfrozen && mountpoint -q /newroot/home; ok $? "dkinitramfs hook (core + adapter) freezes /newroot"

teardown
echo "$n checks, $fails failed"
[ "$fails" -eq 0 ]
