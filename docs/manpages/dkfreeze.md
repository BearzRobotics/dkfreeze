# NAME

dkfreeze - reset the system at every reboot (an OverlayFS layer over a read-only root)

# SYNOPSIS

    dkfreeze [--root DIR] [--dry-run] COMMAND [COMMAND-OPTIONS] [ARGUMENTS]

    dkfreeze enable [--profile NAME] [--upper tmpfs|device] [--size SIZE]
                    [--device DEV] [--keep] [--no-mounts]
    dkfreeze disable
    dkfreeze status [--json]
    dkfreeze profile [NAME]
    dkfreeze exclude DIR
    dkfreeze unexclude DIR
    dkfreeze changes [--json]
    dkfreeze discard
    dkfreeze maintenance [--upgrade] [--at HH:MM|none] [--timeout DUR]
                         [--unattended] [--reboot]
    dkfreeze update [NAME | custom "COMMAND"]
    dkfreeze mounts [on|off]
    dkfreeze finish
    dkfreeze commit
    dkfreeze help [COMMAND] | COMMAND --help | -h | --help | -V | --version | version

# DESCRIPTION

dkfreeze makes a computer start clean at every boot. It is meant for library, school and lab machines where visitors may install or break anything: at the next reboot the system is exactly as it was. Other names for the idea are "reset on reboot", "deep freeze", "immutable root" and "stateless kiosk". It works on any Linux with OverlayFS; nothing in it is specific to one distribution.

At boot, a hook in the initramfs mounts a writable layer (OverlayFS "upper", in RAM as a tmpfs, or on a disk partition) over the real root file system, which stays read-only underneath. Everything written afterwards, home directories included, goes to the layer and is gone at the next boot. Directories you exclude (by default /home and /var/log) are bind mounts of the real file system and are kept.

    kernel -> initramfs -> dkfreeze hook -> switch_root -> init
                              |
        1. real root  --move--> /run/dkfreeze/lower  (read-only)
        2. layer (tmpfs or partition, emptied) -> /run/dkfreeze/layer
        3. overlay(lower + layer/upper) mounted as the new /
        4. kept directories: bind of lower/DIR over the overlay

    What a program sees:        Where a write goes:
      /            overlay      layer, gone at the next boot
      /home        bind (kept)  the real disk, kept (protect profile)
      /var/log     bind (kept)  the real disk, kept

The dkfreeze program does not freeze anything itself. It writes the configuration (/etc/dkfreeze.toml) and a small state file that the hook reads (/etc/dkfreeze/state), and it reports what the current boot is doing. The hook must be installed into the initramfs, and the initramfs regenerated, before enable has any effect. No service manager is needed by the tool; only maintenance --upgrade needs the maintenance runner started at boot, and maintenance --at needs cron.

Every command is non-interactive (no prompts), works over SSH, and sends errors to standard error. Almost every setting takes effect at the next boot, not now.

Not a security boundary. Whoever is root on the running system can remount the real root writable (it is at /run/dkfreeze/lower), edit the state file or change the boot loader entry. dkfreeze undoes ordinary mess and accidents, not an attacker with root. Visitors must not have root; password-protect the boot loader and lock the firmware if that matters.

# CONVENTIONS

Bold represents literal commands, options and keywords. Italic or uppercase placeholders (DIR, NAME, SIZE) are values you supply. [item] is optional; a | b are alternatives.

Option placement: --root and --dry-run are accepted anywhere on the command line; --help (-h) and --version (-V) are accepted after the command (or alone). Every other option is accepted only after its own command; elsewhere it is a usage error ("unknown or misplaced option"). Options take their value as "--opt VALUE" or "--opt=VALUE". There is no "--" terminator; -h and -V are the only single-letter options.

The first argument that is not an option is the command. A directory for exclude always begins with /, so it can never be mistaken for an option.

# COMMANDS

enable [--profile NAME] [--upper tmpfs|device] [--size SIZE] [--device DEV] [--keep] [--no-mounts]
: Freeze at every boot, from the next one. It sets enabled = true in the configuration and keeps all other settings of an existing configuration; each option given changes only its own setting. Without a configuration the profile is protect, the layer is tmpfs and the size 50%. The command prints the profile, the list of directories kept and a reminder that upgrades need a maintenance boot.
: --profile NAME selects protect, lab or public and resets the kept list to its preset (see profile). --upper chooses tmpfs (RAM; the default) or device. --size SIZE caps the RAM layer: digits with an optional k, m or g (case is ignored: 1024k, 512m, 2G) or a percentage of RAM from 1% to 100% (50%); plain digits are bytes; 0 and fractions are refused. --device DEV names the partition used as the layer (LABEL=, UUID=, PARTUUID=, PARTLABEL= or /dev/...; no blanks, quotes, backslash, $, backtick or ".."); giving it without --upper switches the layer to device. dkfreeze never formats the partition: make it yourself (for example mkfs.ext4 -L dkfreeze /dev/sdb2). The partition is emptied at every boot. --keep keeps a device layer across boots (see discard); it is refused with a tmpfs layer. --no-mounts sets freeze_mounts = false (see mounts).
: Refused (exit 1, nothing written): an unknown profile, a bad size or device, upper = device without a device, --keep without a device layer.
: Usage: dkfreeze enable --profile public --upper device --device LABEL=dkfreeze

disable
: Stop freezing from the next boot. Also drops a pending one-shot (once=) and any waiting maintenance job. The configuration is kept, so enable restores the same settings. The current boot is not changed: a frozen boot stays frozen until it is rebooted.

status [--json]
: Show the settings and whether this boot is frozen. Plain text lines: boot (FROZEN, MAINTENANCE, unfrozen because of dkfreeze=off, NOT FROZEN because the hook failed - with the reason - or "not frozen (the hook did nothing)", which usually means the hook is missing from the initramfs), next boot, profile ("(edited)" when the kept list differs from the preset), layer, kept directories, fstab mounts, the recurring maintenance time and timeout. In a frozen boot it also lists the other file systems of fstab as frozen or PERSISTENT with the reason. --json prints the object described under OUTPUT.

profile [NAME]
: Without NAME, list the profiles; the current one is marked with *. With NAME, switch to it and reset the kept list (the exclusions) to its preset, discarding earlier exclude and unexclude edits. The profiles are presets, not modes:

| Profile | Kept across reboots | Use |
|---|---|---|
| protect | /home, /var/log | Default. System reset; users' files and logs stay. |
| lab | /var/log, /data | Users' homes are reset; a shared data directory stays. |
| public | nothing | Everything is reset. With no exclusion the real root stays read-only for the whole boot. A device layer is preferable (no RAM limit). |

exclude DIR
: Keep DIR across reboots: it becomes a bind mount of the same directory of the real file system, writable. DIR must be absolute, without "..", ".", blanks, control characters, quotes, backslashes or "//", and not "/", /proc, /sys, /dev, /run or below them (a trailing slash is removed; /runner and /var/run/x are fine). The list is kept in the configuration, shortest path first. If DIR is already kept, it says so. The directory should exist in the real root; the hook creates it at boot if it does not. If DIR is the mount point of a separate file system of fstab, that file system is left to fstab and is not frozen (see FSTAB FILE SYSTEMS).

unexclude DIR
: Freeze DIR again (remove it from the kept list). Says "was not kept" if it was not listed.

changes [--json]
: List what has been written since boot, from the layer: "A path" added, "M path" modified, "D path" deleted (a whiteout); a directory is listed only when it is new, with a trailing slash. Output is sorted by path and ends with "N change(s) since boot". /proc, /sys, /dev and /run are left out. Only in a frozen boot; otherwise it fails with "this boot is not frozen: there is no layer to list". Reading the layer needs root.

discard
: For a device layer with keep = true, clear the layer at the next boot (one-shot, once=discard). For a RAM layer, or a device layer that is cleared anyway, it says "Nothing to do" and writes nothing. To drop the changes of the current boot, reboot.

maintenance [--upgrade] [--at HH:MM|none] [--timeout DUR] [--unattended] [--reboot]
: Boot once unfrozen, with the root writable, so that changes (upgrades, new software) are permanent; the boot after that is frozen again. It sets a one-shot (once=maintenance) and increases the generation counter, which invalidates a kept device layer. It does not reboot by itself unless --reboot is given. It works in a frozen boot too: the state is written to the real root.
: --upgrade also runs the update command (see update) in the maintenance boot. That needs the maintenance runner (/usr/lib/dkfreeze/dkfreeze-maintenance-run) started at boot; see MAINTENANCE RUNNER. The command is resolved when you run maintenance, so with update = auto and no package manager found the command fails (exit 1) and no maintenance boot is scheduled (a --at cron job given in the same command has already been written).
: --at HH:MM (24-hour clock; leading zeros required) writes a RECURRING daily cron job, /etc/cron.d/dkfreeze, running "dkfreeze maintenance --upgrade --reboot --unattended" every day at that time. It is not a one-shot. --at none removes the file. The machine must be on and cron running at that time; a machine that is off skips the day. With --at alone the command only schedules and returns; add --upgrade or --reboot to also start a maintenance boot now.
: --timeout DUR is a number followed by m or h (90m, 2h), from 1 minute to 48 hours; it is stored as maintenance_timeout (default 2h). --unattended marks the boot as scheduled so the timeout applies: after DUR the runner reboots into the frozen system, unless a login session exists. A maintenance boot started by hand has no timer and is never rebooted by the runner.
: --reboot runs the reboot command at once. With --dry-run, or with --root other than /, it only prints "would reboot now".
: If the update fails the machine stays in the maintenance boot (permanent changes, not frozen) with a message on the console and in /var/log/dkfreeze-maintenance.log. See RECOVERY.
: Usage: dkfreeze maintenance --upgrade --reboot

update [NAME | custom "COMMAND"]
: Show or set what maintenance --upgrade runs, then print "update: NAME" and "runs: COMMAND". With update = auto and no package manager found it exits 1 after printing "update: auto" (the setting is saved). NAME is one of auto, apk, apt, dnf, pacman, xbps, zypper, fenriros or custom:

| Name | Command run (with sh -c) |
|---|---|
| auto | the first of apk, apt, dnf, pacman, xbps, zypper whose program is found under /usr/bin, /usr/sbin, /bin or /sbin |
| apk | apk update && apk upgrade |
| apt | DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade |
| dnf | dnf -y upgrade |
| pacman | pacman -Syu --noconfirm |
| xbps | xbps-install -Syu |
| zypper | zypper --non-interactive update |
| fenriros | apk update && apk upgrade && dksysconf run --all |
| custom | the one-line COMMAND you give (kept in update_command) |

: The detection order is the order of the table. fenriros is never guessed. A custom COMMAND must be one line of at most 512 bytes, without control characters, double quotes or backslashes; put anything longer in a script and name the script. A command is accepted only with custom. With no argument it only shows.

mounts [on|off]
: Show or set freeze_mounts. on (the default) freezes the other local file systems of fstab as well as the root (see FSTAB FILE SYSTEMS); off freezes only the root, and fstab file systems are mounted by init as on an unfrozen system, writable and persistent. enable --no-mounts is the same as mounts off. For one boot: dkfreeze.mounts=on or off on the kernel command line.

finish
: Clear a finished maintenance job (job, update, once and unattended). The maintenance runner calls it; you need it only to clear a job by hand.

commit
: Not implemented, on purpose: copying changes from the layer into the real root while the overlay is mounted on it is unsafe (the kernel documents this as undefined behaviour). It prints an explanation on standard error and exits 1. To keep a change, run maintenance, reboot, and make the change there.

help [COMMAND], -h, --help, version, -V, --version
: help prints the usage text and version prints "dkfreeze VERSION", both on standard output, exit 0, with no side effects. help COMMAND, COMMAND --help and COMMAND -h print the usage of that one command (dkfreeze enable --help prints the help of enable and does not enable anything); an unknown COMMAND, or a second operand, is a usage error (exit 2).

# OPTIONS

Global options

--root DIR
: Work on the system under DIR instead of /: every file read or written is under DIR (the configuration, state, cron job, /run/dkfreeze). For tests and image building. With a --root other than / the tool never remounts or reboots.

--dry-run
: Print the files that would be written ("would write PATH:" followed by the content) and write nothing. It applies to the commands that write: enable, disable, profile NAME, exclude, unexclude, discard (when it would act), maintenance, update NAME, mounts on|off, finish. The closing message of disable says "would disable dkfreeze from the next boot"; the other commands still word their closing message as if done, but nothing was done.

-h, --help, -V, --version
: As the commands help and version; after a command, --help shows that command's usage.

Command options

Valid only after their own command: --profile, --upper, --size, --device, --keep, --no-mounts (enable); --upgrade, --at, --timeout, --unattended, --reboot (maintenance); --json (status, changes). They are described with their commands. An option that takes a value and has none ("dkfreeze: --size needs a value") or a flag given a value ("--keep takes no value") is a usage error.

Precedence for one boot: kernel command line word, then the one-shot (once=) in the state file, then the mode in the state file; see KERNEL COMMAND LINE.

# OPERANDS

DIR
: For exclude and unexclude: exactly one directory, as described under exclude. Zero or more than one is a usage error.

NAME
: For profile: one of protect, lab, public. For update: auto, custom, apk, apt, dnf, pacman, xbps, zypper or fenriros. Commands that take no operand reject extras ("status takes no argument (extra)").

# INPUT

The tool reads /etc/dkfreeze.toml and /etc/dkfreeze/state (at most 64 KiB each), and in a frozen boot /run/dkfreeze/mode, info, why, mounts and the layer. A missing configuration means the defaults; a missing state file means no one-shot. A malformed configuration is an error that names the file and line: a typo must not silently disable the freeze. Nothing is read from standard input.

# OUTPUT

Standard output carries the result of the command: confirmations and listings, the help and version text, and JSON. Standard error carries diagnostics, each prefixed "dkfreeze: ". Messages are English text meant for people; the only stable machine formats are the JSON objects of status and changes.

status --json prints one object on one line, schema 1. Fields are only ever added; do not rely on their order.

| Field | Type | Meaning |
|---|---|---|
| schema | number | Always 1. |
| boot | string | frozen, maintenance, off, failed or none (hook did nothing). |
| why | string | Reason when boot is failed, otherwise empty. |
| enabled | boolean | Freezing is configured. |
| next_boot | string | frozen, unfrozen or maintenance. |
| once | string | Pending one-shot (maintenance, discard) or empty. |
| job | string | Pending maintenance job (upgrade) or empty. |
| profile | string | protect, lab or public. |
| edited | boolean | Kept list differs from the profile's preset. |
| upper | string | tmpfs or device. |
| size | string | RAM layer cap. |
| device | string | Layer device, or empty. |
| keep | boolean | Device layer kept across boots. |
| persist | array of string | Kept directories. |
| freeze_mounts | boolean | Other fstab file systems are frozen. |
| maintenance_at | string | HH:MM of the recurring job, or empty. |
| update | string | Update preset name. |
| mounts | array of object | Frozen boot only: mount, fstype, state (frozen or persistent), detail. Empty otherwise. |
| unfrozen_mounts | array of string | Mount points whose state is not frozen. |
| maintenance_timeout | string | Timeout of unattended maintenance boots. |

changes --json prints {"schema":1,"changes":[{"type":"A","path":"/x"},...],"count":N}, with type A, M or D. Strings are escaped as JSON. Errors never produce JSON: standard output is empty and the exit status is 1.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success. This includes commands that find nothing to do ("Nothing to do", "was not kept") and help and version. |
| 1 | Failure: refused value, update auto with no package manager found (the setting is saved, the reason is on standard error), unreadable or invalid configuration, cannot write, not a frozen boot (changes), commit. The reason is on standard error. |
| 2 | Usage error: unknown command or option, misplaced option, missing or extra operand. |

A command that fails before writing leaves the files unchanged. Files are written by rename, so a configuration or state file is either the old or the new version.

# ENVIRONMENT

The program reads no environment variables. The maintenance runner honours DKFREEZE_NO_REBOOT=1: when set (any non-empty value), the runner does not reboot after the job, so you can look at the system first.

# FILES

/etc/dkfreeze.toml
: The configuration, written by the tool (a subset of TOML). Mode and ownership are those of the file system default; keep it root-owned.

/etc/dkfreeze/state
: What the initramfs hook reads: key=value lines (mode, profile, upper, size, device, keep, freeze_mounts, gen, persist, and while pending once, job, update, unattended, timeout). Do not edit by hand.

/etc/cron.d/dkfreeze
: The recurring maintenance job written by maintenance --at.

/var/log/dkfreeze-maintenance.log
: Output and exit status of each maintenance job (written by the runner).

/run/dkfreeze/
: Facts of the current boot, written by the hook: mode, info, why, mounts, lower (the real root), layer (the writable layer, with upper/ and work/).

/usr/lib/dkfreeze/dkfreeze-hook.sh, /usr/lib/dkfreeze/dkfreeze-maintenance-run
: The portable hook (installed by an adapter into the initramfs) and the maintenance runner, where the package installs them.

In a frozen boot the tool writes the configuration, state file and cron job to the real root (/run/dkfreeze/lower), because the overlay's copy would be lost at reboot. If the real root is mounted read-only (profile public) it is remounted writable for the write and read-only again afterwards.

# CONFIGURATION

dkfreeze.toml is a subset of TOML: key = value lines, strings in double quotes, true or false, persist as a one-line array of strings, # comments. The tool rewrites the whole file on every change (comments are not kept) and keeps the state file in step, so change settings with the commands, not by hand. Unknown keys, bad values and wrong types are errors that name the line. There is no search path, merging or reload: one file, read by each command; the hook reads only the state file.

    enabled = true
    profile = "protect"
    upper = "tmpfs"
    size = "50%"
    device = ""
    keep = false
    freeze_mounts = true
    maintenance_at = ""
    maintenance_timeout = "2h"
    update = "auto"
    update_command = ""
    persist = ["/home", "/var/log"]

| Key | Type | Default | Description |
|---|---|---|---|
| enabled | boolean | false | Freeze at every boot. |
| profile | string | "protect" | protect, lab or public: the preset persist started from. |
| upper | string | "tmpfs" | tmpfs or device. |
| size | string | "50%" | RAM layer cap: digits with k, m, g or %. |
| device | string | "" | Layer partition when upper = "device". |
| keep | boolean | false | Keep a device layer across boots. |
| freeze_mounts | boolean | true | Also freeze the other fstab file systems. |
| maintenance_at | string | "" | HH:MM of the recurring maintenance boot. |
| maintenance_timeout | string | "2h" | Limit of an unattended maintenance boot, 1m to 48h. |
| update | string | "auto" | auto, custom, apk, apt, dnf, pacman, xbps, zypper, fenriros. |
| update_command | string | "" | Command for update = "custom". |
| persist | array | profile's preset | Directories kept across reboots. If absent, the profile's preset is used. |

Migration: the format has schema version 1 and no version key; keys are only ever added.

# MAINTENANCE RUNNER

maintenance --upgrade only records a job. A small script, dkfreeze-maintenance-run (contrib/dkfreeze-maintenance-run in the source, /usr/lib/dkfreeze/ when installed), must be started once the system is up, by your init system (examples for systemd, dinit, OpenRC and cron are in contrib/examples/). It does nothing unless the boot is a maintenance boot with a pending upgrade job.

    dkfreeze maintenance --upgrade --reboot
       |  writes once=maintenance, job=upgrade, update=CMD
       v
    reboot -> hook sees once=maintenance: NO overlay, root writable
       |
       v
    runner: sh -c CMD >> /var/log/dkfreeze-maintenance.log
       |-- success -> dkfreeze finish -> reboot -> frozen again
       `-- failure -> dkfreeze finish; message on console and wall;
                      STAYS in the maintenance boot (not frozen)
    unattended only: a watchdog started before CMD reboots into the
    frozen system after maintenance_timeout, unless somebody is logged in.

Set DKFREEZE_NO_REBOOT=1 in the runner's environment to look at the system before the final reboot. The log is on the real root and survives.

# KERNEL COMMAND LINE

A word on the kernel command line overrides the state file for one boot only. This is the interface to every boot loader.

dkfreeze=on
: Freeze although the state says off.

dkfreeze=off
: Do not freeze.

dkfreeze=maintenance
: Boot unfrozen with the root writable; changes are permanent.

dkfreeze=discard
: Frozen; a device layer is cleared even if keep is set.

dkfreeze.mounts=on, dkfreeze.mounts=off
: Override freeze_mounts.

Any other value is ignored with a warning. Precedence: kernel word, then the one-shot in the state file (once=), then mode. With no state file and no word the hook does nothing. Do not leave a permanent boot entry with dkfreeze=maintenance reachable by visitors: it undoes the freeze.

# FSTAB FILE SYSTEMS

With freeze_mounts on, the hook also freezes the separate local file systems listed in the real root's /etc/fstab (a /home, /data or /srv partition) when their type can be an overlay lower layer (ext2, ext3, ext4, xfs, btrfs, f2fs), they are not noauto, and the initramfs can find the device (/dev/..., UUID=, LABEL=, PARTUUID=, PARTLABEL=). Each is mounted read-only and overlaid; the boot's copy of fstab has those lines commented out so that init does not mount the real device on top. The real fstab on disk is never touched.

    fstab entry                    state in a frozen boot
    -----------------------------  ------------------------------
    ext4 /data (not excluded)      frozen (overlay in the layer)
    ext4 /home (/home excluded)    PERSISTENT (left to fstab)
    vfat /boot/efi                 PERSISTENT (EFI, never frozen)
    nfs, cifs, LUKS not yet open   PERSISTENT (not local/visible)

Naming a mount point with exclude, or setting mounts off, leaves a file system alone. A failure to freeze one file system never fails the boot; status lists it as PERSISTENT with the reason.

# EXAMPLES

Basic use: freeze, keeping /home and /var/log (effective from the next boot)

    dkfreeze enable
    dkfreeze status

Kiosk that keeps nothing, with the layer on a spare partition (prepare the partition first; this erases it)

    mkfs.ext4 -L dkfreeze /dev/sdb2
    dkfreeze enable --profile public --device LABEL=dkfreeze

Keep one more directory, or freeze it again

    dkfreeze exclude /srv/books
    dkfreeze unexclude /srv/books

Install updates by hand, permanently

    dkfreeze maintenance --reboot
    # after the reboot: change the system, then
    reboot

Upgrade automatically now, then freeze again

    dkfreeze update apt
    dkfreeze maintenance --upgrade --reboot

Nightly upgrade at 03:30, giving up after 90 minutes

    dkfreeze maintenance --at 03:30 --timeout 90m
    dkfreeze maintenance --at none        # stop the nightly job

Scripts

    dkfreeze status --json | grep -q '"boot":"frozen"' && echo frozen
    dkfreeze changes --json > /var/tmp/changes.json   # frozen boot, as root

Preview on an image without writing

    dkfreeze --root /mnt/image --dry-run enable --profile lab

# DIAGNOSTICS

All messages are on standard error, prefixed "dkfreeze: ".

unknown command X, unknown or misplaced option --X, no command (dkfreeze help)
: Usage error, exit 2. Check spelling; remember command options only after their command.

/etc/dkfreeze.toml: line N: unknown key "K" (or other line N messages)
: The configuration is invalid, exit 1, every command that reads it fails. Fix the line with an editor (it is plain text), or remove the file to return to the defaults, then run the command again.

unknown profile X (protect, lab, public); bad size X; bad device X; --upper is tmpfs or device
: A refused value, exit 1; nothing was written.

upper = device needs --device (a partition made for it: mkfs.ext4 -L dkfreeze /dev/...)
: Give --device, or use --upper tmpfs.

--keep needs a device layer
: --keep only applies to a device layer.

X: not an acceptable directory (absolute, no .., no blanks, not / /proc /sys /dev /run)
: Fix the path given to exclude or unexclude.

this boot is not frozen: there is no layer to list
: changes only works in a frozen boot.

no package manager found (...): dkfreeze update custom "COMMAND"
: update = auto found none (exit 1; for the update command the setting is saved); choose a preset or a custom command.

cannot make the real root writable for the change
: In a frozen boot the remount of /run/dkfreeze/lower failed. Run as root; check that the real root is not mounted by something else.

cannot write PATH, cannot rename A to B, cannot make DIR
: A file could not be written (read-only file system, permissions, full disk). The old file is intact. Run as root.

commit is not implemented
: See commit.

# RECOVERY

Machine not frozen although enabled. Run dkfreeze status. "not frozen (the hook did nothing)" with "next boot: frozen" means the hook is not in the initramfs: install the adapter for your initramfs generator (initramfs/adapters/ in the source) and regenerate the initramfs. "NOT FROZEN: the hook failed" prints the reason (bad tmpfs size, missing layer device, unmountable layer); fix the setting and reboot. A failed hook never stops the boot: the system starts unfrozen.

Locked out of changes (read-only root). Run dkfreeze maintenance --reboot, or add dkfreeze=maintenance to the kernel command line for one boot.

Update failed in a maintenance boot. The machine stays in the maintenance boot, not frozen; read /var/log/dkfreeze-maintenance.log, fix the cause, run dkfreeze finish if the job is still listed, then reboot to freeze again. An unattended boot reboots by itself after the timeout unless somebody is logged in.

Layer full ("No space left on device"). Writes fail but the system keeps running; dkfreeze changes shows what filled it. Reboot to clear it, or use a larger --size or a device layer.

Wrong exclusion list. dkfreeze profile NAME resets it to the preset.

Boot loader without the tool. Add dkfreeze=off to the kernel line for one boot to bypass the freeze.

    dkfreeze status: boot line says FROZEN?  yes -> done
      |no
      +-- "NOT FROZEN: the hook failed" -> read why, fix, reboot
      +-- "not frozen (the hook did nothing)" -> hook missing from
      |       the initramfs: install adapter, regenerate, reboot
      `-- "unfrozen (dkfreeze=off ...)" -> remove the kernel word

# SECURITY CONSIDERATIONS

dkfreeze is not a security boundary (see DESCRIPTION). It must run as root to change anything; reading status needs no privilege where /etc and /run/dkfreeze are world-readable. The update command is run with sh -c as root in the maintenance boot, so update_command and the state file must be writable only by root. The tool validates paths and commands to keep the state file safe for the shell that reads it. A maintenance boot entry reachable by visitors undoes the freeze. The real root is briefly writable when the tool writes in a frozen boot.

# CONCURRENCY AND ATOMICITY

Files are replaced by rename, so a crash leaves either version. There is no locking: two simultaneous dkfreeze commands can overwrite each other's change; run one at a time. In a frozen boot the tool writes under the overlay's lower directory, which the kernel formally leaves undefined; the new files are read after the next boot.

# COMPATIBILITY

Linux with OverlayFS and a POSIX sh with mount --bind and --move in the initramfs. The tool is one static executable built with Zig 0.17.1 or later. Adapters: dkinitramfs (FenrirOS), dracut, initramfs-tools, mkinitcpio and generic; only the generic and dkinitramfs paths of the hook are tested in a namespace, the others are written but not run. Not frozen: the EFI partition, network file systems, and encrypted file systems the initramfs cannot open. Stable: the commands, the kernel words, the configuration keys and JSON schema 1 (only additions). Experimental: message wording.

# LIMITATIONS

The setting takes effect at the next boot. commit is not implemented. Only one configuration file and no per-user settings. Device layers, SELinux enforcing, scheduled maintenance and the non-FenrirOS adapters are untested on real systems (docs/DKFREEZE-SPEC.md, section 15).

# CAVEATS

A frozen machine loses everything written outside the kept directories at the next boot, including files a user saved in /tmp or in a home that is not kept. A RAM layer shares memory with programs. maintenance makes every change permanent, including mistakes. disable and enable do not change the running boot.

# SEE ALSO

overlayfs documentation in the kernel (filesystems/overlayfs), fstab(5), cron(8), dracut(8), mkinitcpio(8), initramfs-tools(7), docs/DKFREEZE-SPEC.md, contrib/examples/bootloaders.md.

# COPYRIGHT

SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY

Source code and releases: https://github.com/BearzRobotics/dkfreeze

# VERSION

This manual describes dkfreeze 0.1.0-rc.3.
