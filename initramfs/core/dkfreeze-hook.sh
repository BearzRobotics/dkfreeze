# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=dash disable=SC2013  # the kernel words are read as words
# dkfreeze core: the overlay-over-a-read-only-root logic, portable POSIX sh (dash, busybox ash, bash). Defines functions only; an adapter for the
# initramfs system in use sources it and calls `dkfreeze_hook ROOT` after the real root is mounted on ROOT and before the switch to it
# (docs/DKFREEZE-SPEC.md, "Portability"). Nothing here knows apk, dinit or any distribution.
#
# Needs: mount (with --bind and --move; util-linux or busybox), umount, mountpoint, mkdir, rm, mv, cat, a kernel with overlayfs. Only for a
# device layer: blkid. Optional: `sync -f` (coreutils) and mountpoint -q.
# Reads ROOT/etc/dkfreeze/state (key=value) and the kernel word dkfreeze=on|off|maintenance|discard, which wins for this one boot.
# No state file and no kernel word: does nothing, quietly (installed, nothing enabled).
# NEVER stops the boot: any failure is undone, the plain root is booted as it was mounted and /run/dkfreeze/mode says "failed".
# Leaves in /run/dkfreeze (a tmpfs every initramfs system carries over to the real system; see the spec for what each one does with it):
# mode (frozen|maintenance|off|failed), info (key=value for the dkfreeze tool), why, lower (the real root; read-only unless an exclusion or a
# maintenance boot needs it writable), layer (the writable layer's file system).
# Variables the adapter may set before the call: dkf_rootdev (the device of the root, so that it is refused as a layer).

dkf_log() { echo "dkfreeze: $*"; }
dkf_warn() { echo "dkfreeze: warning: $*"; }

# DIR is acceptable as an exclusion: absolute, no "..", not / or a pseudo file system
dkf_path_ok() {
    case $1 in
        / | /proc | /proc/* | /sys | /sys/* | /dev | /dev/* | /run | /run/*) return 1 ;;
        /*/../* | */.. | /../* | *'//'*) return 1 ;;
        /*) return 0 ;;
    esac
    return 1
}

# the state file without its once= line, written to the real root; the root is made writable for it and put back as /init mounted it
dkf_consume_once() {
    dkf_c_ok=''
    mount -o remount,rw "$dkf_root" 2> /dev/null || return 1
    if { while IFS= read -r dkf_l; do case $dkf_l in once=*) ;; *) echo "$dkf_l" ;; esac; done < "$dkf_state" > "$dkf_state.tmp" && mv "$dkf_state.tmp" "$dkf_state"; } 2> /dev/null; then dkf_c_ok=1; fi
    sync -f "$dkf_state" 2> /dev/null   # this file system only: a global sync can take minutes on a busy disk
    [ -n "$dkf_was_ro" ] && mount -o remount,ro "$dkf_root" 2> /dev/null
    [ -n "$dkf_c_ok" ]
}

# undo whatever dkf_freeze did, so that the plain root is on the root directory again (several passes: nested mounts must go child first)
dkf_undo() {
    for _ in 1 2 3 4; do
        for dkf_m in $dkf_bound $dkf_ovl; do umount "$dkf_m" 2> /dev/null; done
    done
    for _ in 1 2 3 4; do
        [ -f /run/dkfreeze/lowers ] && while read -r dkf_m; do umount "$dkf_m" 2> /dev/null; done < /run/dkfreeze/lowers
    done
    mountpoint -q "$dkf_root" && [ -d /run/dkfreeze/lower/etc ] && umount "$dkf_root" 2> /dev/null
    umount /run/dkfreeze/layer 2> /dev/null
    if mountpoint -q /run/dkfreeze/lower; then
        [ -n "$dkf_was_ro" ] && mount -o remount,ro /run/dkfreeze/lower 2> /dev/null
        mkdir -p "$dkf_root"
        mount --move /run/dkfreeze/lower "$dkf_root" 2> /dev/null
    fi
    dkf_bound='' dkf_ovl=''
    rm -f /run/dkfreeze/lowers /run/dkfreeze/mounts /run/dkfreeze/cand /run/dkfreeze/frozen /run/dkfreeze/pers
}

# fstab entries of the real root, sorted into: candidates to freeze (/run/dkfreeze/cand: "N MOUNTPOINT DEVICE FSTYPE SUBVOLOPT"), persistent (/run/dkfreeze/pers:
# "MOUNTPOINT", and /run/dkfreeze/mounts: "persistent MOUNTPOINT FSTYPE reason"). Needs $dkf_ex (the exclusions).
dkf_scan_fstab() {
    : > /run/dkfreeze/cand; : > /run/dkfreeze/pers; : > /run/dkfreeze/mounts
    [ -f "$dkf_root/etc/fstab" ] || return 0
    dkf_n=0
    set -f
    while IFS= read -r dkf_l; do
        # shellcheck disable=SC2086  # the fields of the line
        set -- $dkf_l
        [ $# -ge 3 ] || continue
        case $1 in '#'*) continue ;; esac
        dkf_sp=$1 dkf_mp=$2 dkf_ft=$3 dkf_op=${4:-defaults}
        case $dkf_mp in / | /proc | /proc/* | /sys | /sys/* | /dev | /dev/* | /run | /run/* | none | swap) continue ;; esac
        case $dkf_ft in swap | tmpfs | proc | sysfs | devpts | devtmpfs | cgroup* | efivarfs | securityfs | debugfs | mqueue | hugetlbfs | overlay) continue ;; esac
        case ",$dkf_op," in *,noauto,*) continue ;; esac
        dkf_x=''
        for dkf_d in $dkf_ex; do [ "$dkf_d" = "$dkf_mp" ] && dkf_x=1; done
        if [ -n "$dkf_x" ]; then
            echo "$dkf_mp" >> /run/dkfreeze/pers; echo "persistent $dkf_mp $dkf_ft excluded" >> /run/dkfreeze/mounts; continue
        fi
        case $dkf_ft in
            ext2 | ext3 | ext4 | xfs | btrfs | f2fs) ;;
            *) echo "$dkf_mp" >> /run/dkfreeze/pers; echo "persistent $dkf_mp $dkf_ft not a type overlayfs can use as a lower layer, or a network file system" >> /run/dkfreeze/mounts; continue ;;
        esac
        case $dkf_sp in
            /dev/*) dkf_dv=$dkf_sp ;;
            UUID=* | LABEL=* | PARTUUID=* | PARTLABEL=*) dkf_dv=$(blkid -c /dev/null -l -o device -t "$dkf_sp" 2> /dev/null) || dkf_dv='' ;;
            *) dkf_dv='' ;;
        esac
        if [ -z "$dkf_dv" ] || [ ! -d "$dkf_root$dkf_mp" ]; then
            echo "$dkf_mp" >> /run/dkfreeze/pers; echo "persistent $dkf_mp $dkf_ft the device or the mount point is not there in the initramfs" >> /run/dkfreeze/mounts; continue
        fi
        dkf_sub=''
        if [ "$dkf_ft" = btrfs ]; then
            for dkf_o in $(echo "$dkf_op" | tr ',' ' '); do case $dkf_o in subvol=* | subvolid=*) dkf_sub=,$dkf_o ;; esac; done
        fi
        dkf_n=$((dkf_n + 1))
        echo "$dkf_n $dkf_mp $dkf_dv $dkf_ft $dkf_sub" >> /run/dkfreeze/cand
    done < "$dkf_root/etc/fstab"
    set +f
}

# an exclusion's owner: the frozen separate mount with the longest mount point above it ("N MOUNTPOINT"), or nothing (the root); a directory
# inside a persistent mount is left to fstab (return 1)
dkf_owner() { # DIR cand|frozen (the candidates, or those that were frozen)
    dkf_ow='' dkf_ow_mp=''
    while read -r dkf_pm; do case $1 in "$dkf_pm" | "$dkf_pm"/*) return 1 ;; esac; done < /run/dkfreeze/pers
    while read -r dkf_fn dkf_fp _; do
        case $1 in "$dkf_fp"/*) [ "${#dkf_fp}" -gt "${#dkf_ow_mp}" ] && { dkf_ow=$dkf_fn; dkf_ow_mp=$dkf_fp; } ;; esac
    done < "/run/dkfreeze/$2"
    return 0
}

# the candidates become overlays over read-only mounts of their own file systems; the ones that cannot are persistent
dkf_freeze_mounts() {
    : > /run/dkfreeze/frozen; : > /run/dkfreeze/lowers
    while read -r dkf_fn dkf_fp dkf_dv dkf_ft dkf_sub; do
        dkf_lo=/run/dkfreeze/m/$dkf_fn
        mkdir -p "$dkf_lo" "/run/dkfreeze/layer/m/$dkf_fn/upper" "/run/dkfreeze/layer/m/$dkf_fn/work"
        if ! mount -t "$dkf_ft" -o "ro$dkf_sub" "$dkf_dv" "$dkf_lo" 2> /dev/null; then
            echo "$dkf_fp" >> /run/dkfreeze/pers; echo "persistent $dkf_fp $dkf_ft cannot mount $dkf_dv in the initramfs (fsck needed? encrypted?)" >> /run/dkfreeze/mounts; continue
        fi
        echo "$dkf_lo" >> /run/dkfreeze/lowers
        dkf_need=''
        for dkf_d in $dkf_ex; do case $dkf_d in "$dkf_fp"/*) dkf_need=1 ;; esac; done
        if [ -n "$dkf_need" ]; then
            if mount -o remount,rw "$dkf_lo" 2> /dev/null; then
                for dkf_d in $dkf_ex; do case $dkf_d in "$dkf_fp"/*) mkdir -p "$dkf_lo${dkf_d#"$dkf_fp"}" 2> /dev/null ;; esac; done
            else
                umount "$dkf_lo" 2> /dev/null; echo "$dkf_fp" >> /run/dkfreeze/pers; echo "persistent $dkf_fp $dkf_ft cannot make $dkf_dv writable for its exclusions" >> /run/dkfreeze/mounts; continue
            fi
        fi
        if mount -t overlay overlay -o "lowerdir=$dkf_lo,upperdir=/run/dkfreeze/layer/m/$dkf_fn/upper,workdir=/run/dkfreeze/layer/m/$dkf_fn/work" "$dkf_root$dkf_fp" 2> /dev/null; then
            dkf_ovl="$dkf_root$dkf_fp $dkf_ovl"
            echo "$dkf_fn $dkf_fp $dkf_dv" >> /run/dkfreeze/frozen
            echo "frozen $dkf_fp $dkf_ft $dkf_dv" >> /run/dkfreeze/mounts
        else
            umount "$dkf_lo" 2> /dev/null; echo "$dkf_fp" >> /run/dkfreeze/pers; echo "persistent $dkf_fp $dkf_ft the overlay on it does not mount" >> /run/dkfreeze/mounts
        fi
    done < /run/dkfreeze/cand
}

dkf_freeze() {
    dkf_bound='' dkf_ovl=''
    # a retry by /init (it umounted the overlay and mounted the root again): drop what an earlier pass left
    umount /run/dkfreeze/layer 2> /dev/null
    mountpoint -q /run/dkfreeze/lower && umount /run/dkfreeze/lower 2> /dev/null
    mkdir -p /run/dkfreeze/lower /run/dkfreeze/layer || return 1
    # the upper layer
    case $dkf_upper in
        tmpfs)
            mount -t tmpfs -o "size=$dkf_size,mode=0755,nosuid,nodev" dkfreeze /run/dkfreeze/layer || { dkf_why="cannot mount the tmpfs layer (size=$dkf_size)"; return 1; }
            ;;
        device)
            [ -n "$dkf_device" ] || { dkf_why="upper=device without device="; return 1; }
            case $dkf_device in /dev/*) dkf_dev=$dkf_device ;; *) dkf_dev=$(blkid -c /dev/null -l -o device -t "$dkf_device") || dkf_dev='' ;; esac
            [ -n "$dkf_dev" ] && [ -b "$dkf_dev" ] || { dkf_why="the layer device $dkf_device is not there"; return 1; }
            [ "$dkf_dev" != "${dkf_rootdev:-}" ] || { dkf_why="the layer device is the root device"; return 1; }
            dkf_fs=$(blkid -c /dev/null -o value -s TYPE "$dkf_dev") || dkf_fs=''
            [ -n "$dkf_fs" ] || { dkf_why="$dkf_dev has no file system (make one: mkfs.ext4 -L LABEL)"; return 1; }
            mount -t "$dkf_fs" -o rw,nosuid,nodev "$dkf_dev" /run/dkfreeze/layer || { dkf_why="cannot mount $dkf_dev"; return 1; }
            # cleared every boot, unless the state says keep=yes and the real root has not changed since (gen=)
            if [ "$dkf_keep" != yes ] || [ "$dkf_clear" = 1 ] || [ "$(cat /run/dkfreeze/layer/.dkfreeze-gen 2> /dev/null)" != "$dkf_gen" ]; then
                rm -rf /run/dkfreeze/layer/upper /run/dkfreeze/layer/work 2> /dev/null
                [ ! -e /run/dkfreeze/layer/upper ] || { dkf_why="cannot clear the layer on $dkf_dev"; return 1; }
                echo "$dkf_gen" > /run/dkfreeze/layer/.dkfreeze-gen || { dkf_why="cannot write to the layer on $dkf_dev"; return 1; }
            fi
            ;;
        *) dkf_why="unknown upper=$dkf_upper"; return 1 ;;
    esac
    mkdir -p /run/dkfreeze/layer/upper /run/dkfreeze/layer/work || { dkf_why="cannot make the layer's directories"; return 1; }
    # exclusions are bind mounts of directories of the real root (or of the separate file system that holds them): that lower must be writable
    dkf_ex=''
    for dkf_d in $dkf_ex_raw; do
        dkf_path_ok "$dkf_d" || { dkf_warn "exclusion $dkf_d ignored (not an acceptable path)"; continue; }
        dkf_ex="$dkf_ex $dkf_d"
    done
    if [ "$dkf_fm" = no ]; then : > /run/dkfreeze/cand; : > /run/dkfreeze/pers; : > /run/dkfreeze/mounts; else dkf_scan_fstab; fi
    # the real root moves out of the way; the overlay takes its place
    mount --move "$dkf_root" /run/dkfreeze/lower || { dkf_why="cannot move the root aside"; return 1; }
    # exclusions that live on the root itself: it is made writable and the directories are made BEFORE the overlay is mounted over it
    dkf_rootrw=''
    for dkf_d in $dkf_ex; do dkf_owner "$dkf_d" cand || continue; [ -z "$dkf_ow" ] && dkf_rootrw=1; done
    if [ -n "$dkf_rootrw" ]; then
        mount -o remount,rw /run/dkfreeze/lower || { dkf_why="cannot make the root writable for the exclusions"; return 1; }
        for dkf_d in $dkf_ex; do
            dkf_owner "$dkf_d" cand || continue
            [ -z "$dkf_ow" ] || continue
            if [ -L "/run/dkfreeze/lower$dkf_d" ]; then dkf_warn "exclusion $dkf_d is a symbolic link in the real root: ignored"; continue; fi
            mkdir -p "/run/dkfreeze/lower$dkf_d" 2> /dev/null || dkf_warn "cannot make $dkf_d in the real root"
        done
    fi
    mkdir -p "$dkf_root"
    # redirect_dir=on: renaming a directory of the real root must work (the kernel's default here is off, which answers EXDEV). A kernel or a namespace
    # that refuses the option (user.overlay xattrs, as in the tests) gets the plain mount: the tools then copy instead of rename.
    dkf_redirect=on
    mount -t overlay overlay -o "lowerdir=/run/dkfreeze/lower,upperdir=/run/dkfreeze/layer/upper,workdir=/run/dkfreeze/layer/work,redirect_dir=on" "$dkf_root" 2> /dev/null ||
        { dkf_redirect=off; mount -t overlay overlay -o "lowerdir=/run/dkfreeze/lower,upperdir=/run/dkfreeze/layer/upper,workdir=/run/dkfreeze/layer/work" "$dkf_root" ||
            { dkf_why="the overlay does not mount (see dmesg)"; return 1; }; }
    # the separate file systems of fstab, frozen too (dkf_ovl lists their overlays, for undoing)
    dkf_ovl=''
    : > /run/dkfreeze/frozen; : > /run/dkfreeze/lowers
    [ "$dkf_fm" = no ] || dkf_freeze_mounts
    for dkf_d in $dkf_ex; do
        dkf_owner "$dkf_d" frozen || continue
        if [ -n "$dkf_ow" ]; then dkf_base=/run/dkfreeze/m/$dkf_ow${dkf_d#"$dkf_ow_mp"}; else dkf_base=/run/dkfreeze/lower$dkf_d; fi
        [ -d "$dkf_base" ] && [ ! -L "$dkf_base" ] || continue
        [ -d "$dkf_root$dkf_d" ] || { dkf_warn "$dkf_d is not a directory in the root: ignored"; continue; }
        if mount --bind "$dkf_base" "$dkf_root$dkf_d"; then dkf_bound="$dkf_root$dkf_d $dkf_bound"; else dkf_warn "cannot keep $dkf_d"; fi
    done
    # init would mount the frozen file systems from fstab on top of the overlays: they are commented out in this boot's copy of /etc/fstab (in the layer, gone at reboot)
    if [ -s /run/dkfreeze/frozen ]; then
        set -f
        while IFS= read -r dkf_l; do
            # shellcheck disable=SC2086  # the fields of the line
            set -- $dkf_l
            dkf_c=''
            if [ $# -ge 3 ]; then case $1 in '#'*) ;; *) while read -r _ dkf_fp _; do [ "$2" = "$dkf_fp" ] && dkf_c=1; done < /run/dkfreeze/frozen ;; esac; fi
            if [ -n "$dkf_c" ]; then echo "# dkfreeze: frozen by the overlay in this boot: $dkf_l"; else echo "$dkf_l"; fi
        done < /run/dkfreeze/lower/etc/fstab > "$dkf_root/etc/fstab"
        set +f
    fi
    return 0
}

# is the file system mounted on DIR read-only? (the first of its mount options in /proc/self/mountinfo)
dkf_mounted_ro() {
    while read -r _ _ _ _ dkf_mp dkf_mo _; do
        [ "$dkf_mp" = "$1" ] && case $dkf_mo in ro | ro,*) return 0 ;; esac
    done < /proc/self/mountinfo
    return 1
}

dkfreeze_hook() {
    dkf_root=${1:?dkfreeze_hook ROOT}
    dkf_was_ro=''
    dkf_mounted_ro "$dkf_root" && dkf_was_ro=1
    dkf_state=$dkf_root/etc/dkfreeze/state
    dkf_mode=off dkf_upper=tmpfs dkf_size=50% dkf_device='' dkf_keep=no dkf_persist='' dkf_once='' dkf_gen=0 dkf_clear=0 dkf_profile='' dkf_fm=yes
    if [ -f "$dkf_state" ]; then
        while IFS='=' read -r dkf_k dkf_v; do
            case $dkf_k in
                mode) dkf_mode=$dkf_v ;;
                profile) dkf_profile=$dkf_v ;;
                upper) dkf_upper=$dkf_v ;;
                size) dkf_size=$dkf_v ;;
                device) dkf_device=$dkf_v ;;
                keep) dkf_keep=$dkf_v ;;
                persist) dkf_persist=$dkf_v ;;
                once) dkf_once=$dkf_v ;;
                gen) dkf_gen=$dkf_v ;;
                freeze_mounts) dkf_fm=$dkf_v ;;
            esac
        done < "$dkf_state"
    fi
    dkf_arg=''
    for dkf_a in $(cat /proc/cmdline); do
        case $dkf_a in
            dkfreeze=*) dkf_arg=${dkf_a#dkfreeze=} ;;
            dkfreeze.mounts=on) dkf_fm=yes ;;
            dkfreeze.mounts=off) dkf_fm=no ;;
        esac
    done
    case $dkf_arg in '' | on | off | maintenance | discard) ;; *) dkf_warn "unknown kernel word dkfreeze=$dkf_arg: ignored"; dkf_arg='' ;; esac

    # a one-shot is used up by the boot it is for, and only when the kernel word did not decide
    if [ -n "$dkf_once" ] && [ -z "$dkf_arg" ]; then
        case $dkf_once in maintenance) dkf_arg=maintenance ;; discard) dkf_arg=discard ;; *) dkf_warn "unknown once=$dkf_once: ignored" ;; esac
        dkf_consume_once || dkf_warn "cannot clear once=$dkf_once from $dkf_state"
    fi
    [ -n "$dkf_arg" ] && [ "$dkf_arg" != discard ] && dkf_mode=$dkf_arg
    [ "$dkf_arg" = discard ] && { dkf_mode=on; dkf_clear=1; }
    [ -n "$dkf_arg" ] || [ "$dkf_mode" != off ] || return 0   # nothing enabled, nothing asked: say nothing

    mkdir -p /run/dkfreeze
    case $dkf_mode in
        off) echo off > /run/dkfreeze/mode; dkf_log "off for this boot (kernel word)"; return 0 ;;
        maintenance)
            mount -o remount,rw "$dkf_root" 2> /dev/null || dkf_warn "cannot make the root writable"
            echo maintenance > /run/dkfreeze/mode
            dkf_log "MAINTENANCE boot: changes are permanent"
            return 0
            ;;
        on) ;;
        *) dkf_warn "unknown mode=$dkf_mode in $dkf_state: booting unfrozen"; echo failed > /run/dkfreeze/mode; return 0 ;;
    esac

    dkf_why=''
    dkf_ex_raw=$dkf_persist
    if dkf_freeze; then
        {
            echo "upper=$dkf_upper"
            echo "size=$dkf_size"
            echo "device=$dkf_device"
            echo "keep=$dkf_keep"
            echo "persist=$dkf_persist"
            echo "freeze_mounts=$dkf_fm"
            echo "profile=$dkf_profile"
            echo "gen=$dkf_gen"
            echo "redirect_dir=$dkf_redirect"
        } > /run/dkfreeze/info
        echo frozen > /run/dkfreeze/mode
        dkf_log "frozen ($dkf_upper layer; kept: ${dkf_persist:-nothing}); changes vanish at the next boot"
    else
        dkf_undo
        echo failed > /run/dkfreeze/mode
        echo "$dkf_why" > /run/dkfreeze/why
        dkf_warn "NOT FROZEN: $dkf_why. Booting the plain root, as it was mounted."
    fi
    return 0
}
