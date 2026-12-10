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

# undo whatever dkf_freeze did, so that the plain root is on /newroot again
dkf_undo() {
    for dkf_m in $dkf_bound; do umount "$dkf_root$dkf_m" 2> /dev/null; done
    mountpoint -q "$dkf_root" && [ -d /run/dkfreeze/lower/etc ] && umount "$dkf_root" 2> /dev/null
    umount /run/dkfreeze/layer 2> /dev/null
    if mountpoint -q /run/dkfreeze/lower; then
        [ -n "$dkf_was_ro" ] && mount -o remount,ro /run/dkfreeze/lower 2> /dev/null
        mkdir -p "$dkf_root"
        mount --move /run/dkfreeze/lower "$dkf_root" 2> /dev/null
    fi
    dkf_bound=''
}

dkf_freeze() {
    dkf_bound=''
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
    # exclusions are bind mounts of directories of the real root: it must be writable, and the directories must exist in it
    dkf_ex=''
    for dkf_d in $dkf_persist; do
        dkf_path_ok "$dkf_d" || { dkf_warn "exclusion $dkf_d ignored (not an acceptable path)"; continue; }
        dkf_ex="$dkf_ex $dkf_d"
    done
    # the real root moves out of the way; the overlay takes its place
    mount --move "$dkf_root" /run/dkfreeze/lower || { dkf_why="cannot move the root aside"; return 1; }
    if [ -n "$dkf_ex" ]; then
        mount -o remount,rw /run/dkfreeze/lower || { dkf_why="cannot make the root writable for the exclusions"; return 1; }
        for dkf_d in $dkf_ex; do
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
    for dkf_d in $dkf_ex; do
        [ -d "/run/dkfreeze/lower$dkf_d" ] && [ ! -L "/run/dkfreeze/lower$dkf_d" ] || continue
        [ -d "$dkf_root$dkf_d" ] || { dkf_warn "$dkf_d is not a directory in the root: ignored"; continue; }
        if mount --bind "/run/dkfreeze/lower$dkf_d" "$dkf_root$dkf_d"; then dkf_bound="$dkf_d $dkf_bound"; else dkf_warn "cannot keep $dkf_d"; fi
    done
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
    dkf_mode=off dkf_upper=tmpfs dkf_size=50% dkf_device='' dkf_keep=no dkf_persist='' dkf_once='' dkf_gen=0 dkf_clear=0 dkf_profile=''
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
            esac
        done < "$dkf_state"
    fi
    dkf_arg=''
    for dkf_a in $(cat /proc/cmdline); do case $dkf_a in dkfreeze=*) dkf_arg=${dkf_a#dkfreeze=} ;; esac; done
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
    if dkf_freeze; then
        {
            echo "upper=$dkf_upper"
            echo "size=$dkf_size"
            echo "device=$dkf_device"
            echo "keep=$dkf_keep"
            echo "persist=$dkf_persist"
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
