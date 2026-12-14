// SPDX-License-Identifier: GPL-2.0-or-later
//! dkfreeze: reset the system at every reboot (overlay over a read-only root).
//! See docs/DKFREEZE-SPEC.md. This tool only writes the config and the state
//! file; the initramfs hook (initramfs/post-mount-hook) does the freezing.

const std = @import("std");
const build_options = @import("build_options");
const cfgmod = @import("config.zig");
const Config = cfgmod.Config;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const config = cfgmod;

const usage =
    \\dkfreeze - reset the system at every reboot (an overlay over a read-only root).
    \\
    \\USAGE:
    \\    dkfreeze [--root DIR] [--dry-run] COMMAND [COMMAND-OPTIONS] [ARGUMENTS]
    \\    dkfreeze help [COMMAND] | COMMAND --help | -h | --help | -V | --version | version
    \\
    \\The tool only writes /etc/dkfreeze.toml and /etc/dkfreeze/state and sets the mode of the
    \\NEXT boot. The freezing is done by a hook in the initramfs (see dkfreeze(1), INSTALLATION).
    \\Every command is non-interactive. Most changes apply from the next boot.
    \\
    \\COMMANDS (settings):
    \\    enable [--profile NAME] [--upper tmpfs|device] [--size SIZE] [--device DEV]
    \\           [--keep] [--no-mounts]
    \\                      Freeze at every boot, from the next one. Default profile: protect.
    \\                      --profile NAME  protect (keeps /home /var/log), lab (keeps /var/log
    \\                                      /data) or public (keeps nothing); resets the kept list
    \\                      --upper KIND    tmpfs (RAM, the default) or device (a partition)
    \\                      --size SIZE     cap of the RAM layer: 512m, 2g, 1024k or 50% (default 50%)
    \\                      --device DEV    LABEL=x, UUID=x, PARTUUID=x, PARTLABEL=x or /dev/...;
    \\                                      implies --upper device; the partition is cleared at
    \\                                      every boot (never formatted by dkfreeze)
    \\                      --keep          keep a device layer across boots (needs a device layer)
    \\                      --no-mounts     freeze only the root, not the other fstab file systems
    \\    disable           Stop freezing from the next boot; drops a pending one-shot.
    \\    profile [NAME]    Show the profiles (* = current), or switch to one and reset the kept
    \\                      list to its preset.
    \\    exclude DIR       Keep DIR across reboots (absolute, no .. blanks // ; not / /proc /sys
    \\                      /dev /run). A mount point of fstab left alone is excluded too.
    \\    unexclude DIR     Freeze DIR again.
    \\    mounts [on|off]   Show or set whether the other local fstab file systems are frozen
    \\                      (on, the default) or only the root (off).
    \\    update [NAME | custom "COMMAND"]
    \\                      Show or set what maintenance --upgrade runs. NAME: auto (first of
    \\                      apk, apt-get, dnf, pacman, xbps-install, zypper found), apk, apt, dnf,
    \\                      pacman, xbps, zypper, fenriros, or custom with a one-line command
    \\                      (no quotes inside, no backslashes, at most 512 bytes).
    \\
    \\COMMANDS (inspection):
    \\    status [--json]   The settings, and whether THIS boot is frozen, in maintenance or failed
    \\                      to freeze (with the reason).
    \\    changes [--json]  What has been written since boot (A added, M modified, D deleted).
    \\                      Only in a frozen boot; /proc /sys /dev /run are left out.
    \\
    \\COMMANDS (maintenance and recovery):
    \\    maintenance [--upgrade] [--at HH:MM|none] [--timeout DUR] [--unattended] [--reboot]
    \\                      Boot ONCE unfrozen with the root writable, so changes are permanent;
    \\                      the boot after is frozen again. Does not reboot unless --reboot.
    \\                      --upgrade     also run the update command in that boot (needs the
    \\                                    maintenance runner started at boot, see contrib/)
    \\                      --at HH:MM    RECURRING: every day at that time (24 h), via
    \\                                    /etc/cron.d/dkfreeze; none removes it
    \\                      --timeout DUR unattended boots reboot into the frozen system after
    \\                                    DUR (90m, 2h; 1 minute to 48 hours; default 2h)
    \\                      --unattended  this boot is scheduled (the timeout applies)
    \\                      --reboot      run reboot now
    \\    discard           Clear a kept device layer at the next boot (no-op for a RAM layer).
    \\    finish            Clear a finished maintenance job (the maintenance runner calls it).
    \\    commit            Not implemented (unsafe under a mounted overlay): use maintenance.
    \\    help [COMMAND]    Print this text, or the usage of one COMMAND, on standard output; exit 0.
    \\    version           Print the version on standard output; exit 0.
    \\
    \\GLOBAL OPTIONS (anywhere on the command line):
    \\    --root DIR        Work on the system under DIR instead of / (tests, image building).
    \\    --dry-run         Print the files that would be written; write nothing.
    \\    -h, --help        Same as help; after a command (dkfreeze enable --help) it shows that
    \\                      command's usage and does nothing else.
    \\    -V, --version     Same as the command version.
    \\  Command options (--profile, --json, ...) are valid only after their own command.
    \\
    \\EXAMPLES:
    \\    dkfreeze enable                       freeze with profile protect
    \\    dkfreeze enable --profile public      freeze, keep nothing
    \\    dkfreeze exclude /srv/books           also keep /srv/books
    \\    dkfreeze status --json                machine-readable state
    \\    dkfreeze maintenance --upgrade --reboot   upgrade now, then freeze again
    \\    dkfreeze --root /mnt/img --dry-run enable   preview on an image
    \\
    \\Kernel command line, one boot: dkfreeze=on|off|maintenance|discard, dkfreeze.mounts=on|off.
    \\Not a security boundary: whoever is root can undo it.
    \\Exit status: 0 success, 1 failure (reason on standard error), 2 usage error.
    \\Manual: man dkfreeze    Design: docs/DKFREEZE-SPEC.md
    \\
;

/// The usage of one command, for `dkfreeze help COMMAND` and `dkfreeze COMMAND --help`.
fn commandHelp(cmd: Command) []const u8 {
    return switch (cmd) {
        .enable =>
        \\USAGE: dkfreeze enable [--profile NAME] [--upper tmpfs|device] [--size SIZE]
        \\                      [--device DEV] [--keep] [--no-mounts]
        \\Freeze at every boot, from the next one. Default profile: protect.
        \\    --profile NAME  protect (keeps /home /var/log), lab (keeps /var/log /data)
        \\                    or public (keeps nothing); resets the kept list
        \\    --upper KIND    tmpfs (RAM, the default) or device (a partition)
        \\    --size SIZE     cap of the RAM layer: 512m, 2g, 1024k or 50% (default 50%)
        \\    --device DEV    LABEL=x, UUID=x, PARTUUID=x, PARTLABEL=x or /dev/...;
        \\                    implies --upper device; cleared at every boot
        \\    --keep          keep a device layer across boots (needs a device layer)
        \\    --no-mounts     freeze only the root, not the other fstab file systems
        \\
        ,
        .disable =>
        \\USAGE: dkfreeze disable
        \\Stop freezing from the next boot; drops a pending one-shot and job.
        \\
        ,
        .status =>
        \\USAGE: dkfreeze status [--json]
        \\Show the settings and whether THIS boot is frozen, in maintenance or failed.
        \\
        ,
        .profile =>
        \\USAGE: dkfreeze profile [NAME]
        \\Show the profiles (* = current), or switch to NAME (protect, lab, public)
        \\and reset the kept list to its preset.
        \\
        ,
        .exclude =>
        \\USAGE: dkfreeze exclude DIR
        \\Keep DIR across reboots (absolute, no .. blanks // ; not / /proc /sys /dev /run).
        \\
        ,
        .unexclude =>
        \\USAGE: dkfreeze unexclude DIR
        \\Freeze DIR again.
        \\
        ,
        .changes =>
        \\USAGE: dkfreeze changes [--json]
        \\List what has been written since boot (A added, M modified, D deleted).
        \\Only in a frozen boot.
        \\
        ,
        .discard =>
        \\USAGE: dkfreeze discard
        \\Clear a kept device layer at the next boot (no-op for a RAM layer).
        \\
        ,
        .maintenance =>
        \\USAGE: dkfreeze maintenance [--upgrade] [--at HH:MM|none] [--timeout DUR]
        \\                          [--unattended] [--reboot]
        \\Boot ONCE unfrozen with the root writable; the boot after is frozen again.
        \\    --upgrade       also run the update command in that boot
        \\    --at HH:MM      RECURRING: every day at that time (24 h); none removes it
        \\    --timeout DUR   unattended boots reboot after DUR (90m, 2h; default 2h)
        \\    --unattended    this boot is scheduled (the timeout applies)
        \\    --reboot        run reboot now
        \\
        ,
        .finish =>
        \\USAGE: dkfreeze finish
        \\Clear a finished maintenance job (the maintenance runner calls it).
        \\
        ,
        .update =>
        \\USAGE: dkfreeze update [NAME | custom "COMMAND"]
        \\Show or set what maintenance --upgrade runs. NAME: auto, apk, apt, dnf, pacman,
        \\xbps, zypper, fenriros or custom. Exit 1 if auto finds no package manager.
        \\
        ,
        .mounts =>
        \\USAGE: dkfreeze mounts [on|off]
        \\Show or set whether the other local fstab file systems are frozen.
        \\
        ,
        .commit =>
        \\USAGE: dkfreeze commit
        \\Not implemented (unsafe under a mounted overlay): use maintenance. Exit 1.
        \\
        ,
        .help =>
        \\USAGE: dkfreeze help [COMMAND]
        \\Print the usage of dkfreeze, or of one COMMAND.
        \\
        ,
        .version =>
        \\USAGE: dkfreeze version
        \\Print the version.
        \\
        ,
    };
}

pub const Command = enum { enable, disable, status, profile, exclude, unexclude, changes, discard, maintenance, finish, update, mounts, commit, help, version };

pub const Parsed = struct {
    root: []const u8 = "/",
    dry_run: bool = false,
    command: Command = .help,
    /// The command whose usage `help` prints; null for the full text.
    topic: ?Command = null,
    profile: ?[]const u8 = null,
    upper: ?[]const u8 = null,
    size: ?[]const u8 = null,
    device: ?[]const u8 = null,
    keep: bool = false,
    mounts_arg: ?[]const u8 = null,
    dir: []const u8 = "",
    upgrade: bool = false,
    at: ?[]const u8 = null,
    reboot: bool = false,
    unattended: bool = false,
    timeout: ?[]const u8 = null,
    json: bool = false,
    upd_name: ?[]const u8 = null,
    upd_cmd: ?[]const u8 = null,
};

pub const ParseError = error{ Usage, OutOfMemory };

/// Reports a usage problem on `err` and returns error.Usage.
pub fn parseArgs(args: []const []const u8, err: *Io.Writer) (ParseError || Io.Writer.Error)!Parsed {
    var p: Parsed = .{};
    var have_cmd = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = if (std.mem.eql(u8, args[i], "-h")) "--help" else if (std.mem.eql(u8, args[i], "-V")) "--version" else args[i];
        if (std.mem.startsWith(u8, a, "--")) {
            var name = a[2..];
            var inline_val: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, name, '=')) |eq| {
                inline_val = name[eq + 1 ..];
                name = name[0..eq];
            }
            const takes = for ([_][]const u8{ "root", "profile", "upper", "size", "device", "at", "timeout" }) |n| {
                if (std.mem.eql(u8, name, n)) break true;
            } else false;
            var val: []const u8 = "";
            if (takes) {
                if (inline_val) |v| {
                    val = v;
                } else {
                    i += 1;
                    if (i >= args.len) {
                        try err.print("dkfreeze: --{s} needs a value\n", .{name});
                        return error.Usage;
                    }
                    val = args[i];
                }
            } else if (inline_val != null) {
                try err.print("dkfreeze: --{s} takes no value\n", .{name});
                return error.Usage;
            }
            const cmd = p.command;
            if (std.mem.eql(u8, name, "root")) {
                p.root = val;
            } else if (std.mem.eql(u8, name, "dry-run")) {
                p.dry_run = true;
            } else if (std.mem.eql(u8, name, "profile") and have_cmd and cmd == .enable) {
                p.profile = val;
            } else if (std.mem.eql(u8, name, "upper") and have_cmd and cmd == .enable) {
                p.upper = val;
            } else if (std.mem.eql(u8, name, "size") and have_cmd and cmd == .enable) {
                p.size = val;
            } else if (std.mem.eql(u8, name, "device") and have_cmd and cmd == .enable) {
                p.device = val;
            } else if (std.mem.eql(u8, name, "no-mounts") and have_cmd and cmd == .enable) {
                p.mounts_arg = "off";
            } else if (std.mem.eql(u8, name, "keep") and have_cmd and cmd == .enable) {
                p.keep = true;
            } else if (std.mem.eql(u8, name, "upgrade") and have_cmd and cmd == .maintenance) {
                p.upgrade = true;
            } else if (std.mem.eql(u8, name, "at") and have_cmd and cmd == .maintenance) {
                p.at = val;
            } else if (std.mem.eql(u8, name, "reboot") and have_cmd and cmd == .maintenance) {
                p.reboot = true;
            } else if (std.mem.eql(u8, name, "unattended") and have_cmd and cmd == .maintenance) {
                p.unattended = true;
            } else if (std.mem.eql(u8, name, "timeout") and have_cmd and cmd == .maintenance) {
                p.timeout = val;
            } else if (std.mem.eql(u8, name, "json") and have_cmd and (cmd == .status or cmd == .changes)) {
                p.json = true;
            } else if (std.mem.eql(u8, name, "help")) {
                if (have_cmd) {
                    p.topic = p.command;
                    p.command = .help;
                    return p;
                }
                p.command = .help;
                have_cmd = true;
            } else if (std.mem.eql(u8, name, "version")) {
                p.command = .version;
                have_cmd = true;
            } else {
                try err.print("dkfreeze: unknown or misplaced option --{s}\n", .{name});
                return error.Usage;
            }
            continue;
        }
        if (!have_cmd) {
            p.command = std.meta.stringToEnum(Command, a) orelse {
                try err.print("dkfreeze: unknown command {s}\n", .{a});
                return error.Usage;
            };
            have_cmd = true;
            continue;
        }
        switch (p.command) {
            .exclude, .unexclude => if (p.dir.len == 0) {
                p.dir = a;
            } else {
                try err.print("dkfreeze: {t} takes one directory\n", .{p.command});
                return error.Usage;
            },
            .mounts => if (p.mounts_arg == null) {
                p.mounts_arg = a;
            } else {
                try err.writeAll("dkfreeze: mounts takes on or off\n");
                return error.Usage;
            },
            .update => if (p.upd_name == null) {
                p.upd_name = a;
            } else if (p.upd_cmd == null) {
                p.upd_cmd = a;
            } else {
                try err.writeAll("dkfreeze: update takes a name, and for custom one command in quotes\n");
                return error.Usage;
            },
            .help => if (p.topic == null) {
                p.topic = std.meta.stringToEnum(Command, a) orelse {
                    try err.print("dkfreeze: no help for {s}: not a command (dkfreeze help)\n", .{a});
                    return error.Usage;
                };
            } else {
                try err.writeAll("dkfreeze: help takes one command\n");
                return error.Usage;
            },
            .profile => if (p.profile == null) {
                p.profile = a;
            } else {
                try err.writeAll("dkfreeze: profile takes one name\n");
                return error.Usage;
            },
            else => {
                try err.print("dkfreeze: {t} takes no argument ({s})\n", .{ p.command, a });
                return error.Usage;
            },
        }
    }
    if (!have_cmd) {
        try err.writeAll("dkfreeze: no command (dkfreeze help)\n");
        return error.Usage;
    }
    if ((p.command == .exclude or p.command == .unexclude) and p.dir.len == 0) {
        try err.print("dkfreeze: {t} needs a directory\n", .{p.command});
        return error.Usage;
    }
    return p;
}

pub const Ctx = struct {
    arena: Allocator,
    io: Io,
    root: []const u8,
    dry_run: bool,
    out: *Io.Writer,
    err: *Io.Writer,
    /// true when the machine is running `root` as the live system, so remounting and rebooting make sense
    live: bool,

    fn host(c: *Ctx, rel: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(c.arena, "{s}{s}", .{ std.mem.trimEnd(u8, c.root, "/"), rel });
    }

    fn readAll(c: *Ctx, path: []const u8) ?[]u8 {
        return Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(1 << 16)) catch null;
    }

    /// The runtime facts the hook left in /run/dkfreeze: frozen, maintenance, off, failed, or none.
    fn runtimeMode(c: *Ctx) []const u8 {
        const p = c.host("/run/dkfreeze/mode") catch return "none";
        const t = c.readAll(p) orelse return "none";
        return std.mem.trim(u8, t, " \n\r\t");
    }

    fn frozenNow(c: *Ctx) bool {
        return std.mem.eql(u8, c.runtimeMode(), "frozen");
    }

    /// Where a file of the real root is written: in a frozen boot the overlay's
    /// view would be thrown away at the next boot, so the real root (which the
    /// hook left at /run/dkfreeze/lower) is written instead.
    fn persistent(c: *Ctx, rel: []const u8) Allocator.Error![]u8 {
        if (c.frozenNow()) return std.fmt.allocPrint(c.arena, "{s}/run/dkfreeze/lower{s}", .{ std.mem.trimEnd(u8, c.root, "/"), rel });
        return c.host(rel);
    }

    fn fail(c: *Ctx, comptime fmt: []const u8, args: anytype) error{Failed} {
        c.err.print("dkfreeze: " ++ fmt ++ "\n", args) catch {};
        return error.Failed;
    }
};

const RunError = error{ Failed, OutOfMemory, WriteFailed };

fn loadConfig(c: *Ctx) RunError!Config {
    const path = try c.persistent(cfgmod.config_path);
    const text = c.readAll(path) orelse return .{};
    var diag: []const u8 = "";
    return cfgmod.parse(c.arena, text, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return c.fail("{s}: {s}", .{ path, diag }),
    };
}

fn loadState(c: *Ctx) RunError!cfgmod.State {
    const path = try c.persistent(cfgmod.state_path);
    const text = c.readAll(path) orelse return .{};
    return cfgmod.parseState(text);
}

/// Replace `path` with `data` in one rename.
fn writeAtomic(c: *Ctx, path: []const u8, data: []const u8) RunError!void {
    if (std.fs.path.dirname(path)) |d| Io.Dir.cwd().createDirPath(c.io, d) catch return c.fail("cannot make {s}", .{d});
    const tmp = try std.fmt.allocPrint(c.arena, "{s}.tmp", .{path});
    Io.Dir.cwd().writeFile(c.io, .{ .sub_path = tmp, .data = data }) catch return c.fail("cannot write {s}", .{tmp});
    const tz = try c.arena.dupeSentinel(u8, tmp, 0);
    const pz = try c.arena.dupeSentinel(u8, path, 0);
    if (linux.errno(linux.rename(tz, pz)) != .SUCCESS) return c.fail("cannot rename {s} to {s}", .{ tmp, path });
}

fn remount(c: *Ctx, read_only: bool) bool {
    const ro: u32 = if (read_only) linux.MS.RDONLY else 0;
    const flags: u32 = linux.MS.REMOUNT | ro;
    return linux.errno(linux.mount(null, "/run/dkfreeze/lower", null, flags, 0)) == .SUCCESS or !c.live;
}

/// Write the config and the state file (both of the real root). In a frozen boot the real root is read-only
/// unless exclusions need it writable: it is remounted writable for these two writes only.
fn save(c: *Ctx, cfg: Config, st: cfgmod.State) RunError!void {
    const cpath = try c.persistent(cfgmod.config_path);
    const spath = try c.persistent(cfgmod.state_path);
    const ctext = try cfgmod.render(c.arena, cfg);
    const stext = try cfgmod.renderState(c.arena, cfg, st);
    if (c.dry_run) {
        try c.out.print("would write {s}:\n{s}would write {s}:\n{s}", .{ cpath, ctext, spath, stext });
        return;
    }
    const frozen = c.frozenNow();
    const was_ro = frozen and (readInfoPersist(c).len == 0);
    if (frozen and was_ro and !remount(c, false)) return c.fail("cannot make the real root writable for the change", .{});
    defer if (frozen and was_ro) {
        _ = remount(c, true);
    };
    try writeAtomic(c, cpath, ctext);
    try writeAtomic(c, spath, stext);
}

fn readInfoPersist(c: *Ctx) []const u8 {
    const p = c.host("/run/dkfreeze/info") catch return "";
    const t = c.readAll(p) orelse return "";
    var lines = std.mem.splitScalar(u8, t, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "persist=")) return l["persist=".len..];
    return "";
}

fn note(c: *Ctx) !void {
    if (c.frozenNow()) try c.out.writeAll("This boot is frozen: the change was written to the real root and applies from the next boot.\n");
}

fn cmdEnable(c: *Ctx, p: Parsed) RunError!void {
    var cfg = try loadConfig(c);
    if (p.profile) |name| {
        const pr = cfgmod.findProfile(name) orelse return c.fail("unknown profile {s} (protect, lab, public)", .{name});
        cfg.profile = pr.name;
        cfg.persist = pr.persist;
    }
    if (p.upper) |u| cfg.upper = std.meta.stringToEnum(cfgmod.Upper, u) orelse return c.fail("--upper is tmpfs or device", .{});
    if (p.size) |s| {
        if (!cfgmod.validateSize(s)) return c.fail("bad size {s} (like 512m, 2g, 50%)", .{s});
        cfg.size = s;
    }
    if (p.device) |d| {
        if (!cfgmod.validateDevice(d)) return c.fail("bad device {s} (LABEL=, UUID=, PARTUUID=, PARTLABEL= or /dev/...)", .{d});
        cfg.device = d;
        if (p.upper == null) cfg.upper = .device;
    }
    if (p.keep) cfg.keep = true;
    if (p.mounts_arg) |m| cfg.freeze_mounts = std.mem.eql(u8, m, "on");
    if (cfg.upper == .device and cfg.device.len == 0) return c.fail("upper = device needs --device (a partition made for it: mkfs.ext4 -L dkfreeze /dev/...)", .{});
    if (cfg.keep and cfg.upper != .device) return c.fail("--keep needs a device layer", .{});
    cfg.enabled = true;
    const st = try loadState(c);
    try save(c, cfg, st);
    try c.out.print("dkfreeze enabled, profile {s}{s}: from the next boot, every change is gone at the following reboot.\n", .{ cfg.profile, if (cfgmod.edited(cfg)) " (edited)" else "" });
    try c.out.writeAll("Kept across reboots: ");
    try printList(c, cfg.persist);
    try c.out.writeAll("Upgrades: only in a maintenance boot (dkfreeze maintenance --upgrade). This is not a security boundary.\n");
    try note(c);
}

fn printList(c: *Ctx, items: []const []const u8) !void {
    if (items.len == 0) return c.out.writeAll("nothing\n");
    for (items, 0..) |it, i| try c.out.print("{s}{s}", .{ if (i == 0) "" else ", ", it });
    try c.out.writeAll("\n");
}

fn cmdDisable(c: *Ctx) RunError!void {
    var cfg = try loadConfig(c);
    cfg.enabled = false;
    var st = try loadState(c);
    st.once = "";
    st.job = "";
    try save(c, cfg, st);
    try c.out.writeAll(if (c.dry_run) "would disable dkfreeze from the next boot (dry run: nothing written).\n" else "dkfreeze disabled from the next boot.\n");
    try note(c);
}

fn cmdProfile(c: *Ctx, p: Parsed) RunError!void {
    var cfg = try loadConfig(c);
    const name = p.profile orelse {
        for (cfgmod.profiles) |pr| try c.out.print("{s} {s:<8} {s}\n", .{ if (std.mem.eql(u8, pr.name, cfg.profile)) "*" else " ", pr.name, pr.summary });
        return;
    };
    const pr = cfgmod.findProfile(name) orelse return c.fail("unknown profile {s} (protect, lab, public)", .{name});
    cfg.profile = pr.name;
    cfg.persist = pr.persist;
    try save(c, cfg, try loadState(c));
    try c.out.print("profile {s}: {s}\nKept across reboots: ", .{ pr.name, pr.summary });
    try printList(c, cfg.persist);
    try note(c);
}

fn cmdExclude(c: *Ctx, p: Parsed, add: bool) RunError!void {
    const dir = cfgmod.validatePath(p.dir) catch return c.fail("{s}: not an acceptable directory (absolute, no .., no blanks, not / /proc /sys /dev /run)", .{p.dir});
    var cfg = try loadConfig(c);
    var list: std.ArrayList([]const u8) = .empty;
    var present = false;
    for (cfg.persist) |e| {
        if (std.mem.eql(u8, e, dir)) {
            present = true;
            if (!add) continue;
        }
        try list.append(c.arena, e);
    }
    if (add and present) {
        try c.out.print("{s} is already kept\n", .{dir});
        return;
    }
    if (!add and !present) {
        try c.out.print("{s} was not kept\n", .{dir});
        return;
    }
    if (add) {
        try list.append(c.arena, dir);
        // the hook binds the shorter path first
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return a.len < b.len or (a.len == b.len and std.mem.lessThan(u8, a, b));
            }
        }.lt);
    }
    cfg.persist = list.items;
    try save(c, cfg, try loadState(c));
    try c.out.print("{s} is {s} kept across reboots{s}\n", .{ dir, if (add) "now" else "no longer", if (cfgmod.edited(cfg)) " (the profile is now edited)" else "" });
    if (add) try c.out.writeAll("The directory must exist in the real root; the next boot creates it if it does not.\n");
    try note(c);
}

const MountLine = struct { state: []const u8, mount: []const u8, fstype: []const u8, detail: []const u8 };

/// The fstab file systems the hook sorted in a frozen boot: /run/dkfreeze/mounts ("frozen|persistent MOUNTPOINT FSTYPE detail").
fn mountLines(c: *Ctx) RunError![]const MountLine {
    var found: std.ArrayList(MountLine) = .empty;
    const txt = c.readAll(try c.host("/run/dkfreeze/mounts")) orelse return found.items;
    var lines = std.mem.splitScalar(u8, txt, '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ' ');
        const state = f.next() orelse continue;
        const mount = f.next() orelse continue;
        const fstype = f.next() orelse continue;
        try found.append(c.arena, .{ .state = state, .mount = mount, .fstype = fstype, .detail = f.rest() });
    }
    return found.items;
}

fn jsonStr(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...31, 127 => try w.print("\\u{x:0>4}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn jsonList(w: *Io.Writer, items: []const []const u8) !void {
    try w.writeByte('[');
    for (items, 0..) |it, i| {
        if (i != 0) try w.writeByte(',');
        try jsonStr(w, it);
    }
    try w.writeByte(']');
}

fn trimmedFile(c: *Ctx, rel: []const u8) RunError![]const u8 {
    return std.mem.trim(u8, c.readAll(try c.host(rel)) orelse "", " \n\r\t");
}

/// Machine-readable status; the schema is in the manual page (`schema` is 1; fields are only ever added).
fn statusJson(c: *Ctx, cfg: Config, st: cfgmod.State, mode: []const u8) RunError!void {
    const w = c.out;
    try w.writeAll("{\"schema\":1,\"boot\":");
    try jsonStr(w, mode);
    try w.writeAll(",\"why\":");
    try jsonStr(w, if (std.mem.eql(u8, mode, "failed")) try trimmedFile(c, "/run/dkfreeze/why") else "");
    try w.print(",\"enabled\":{s},\"next_boot\":", .{if (cfg.enabled) "true" else "false"});
    try jsonStr(w, if (std.mem.eql(u8, st.once, "maintenance")) "maintenance" else if (cfg.enabled) "frozen" else "unfrozen");
    try w.writeAll(",\"once\":");
    try jsonStr(w, st.once);
    try w.writeAll(",\"job\":");
    try jsonStr(w, st.job);
    try w.writeAll(",\"profile\":");
    try jsonStr(w, cfg.profile);
    try w.print(",\"edited\":{s},\"upper\":\"{t}\",\"size\":", .{ if (cfgmod.edited(cfg)) "true" else "false", cfg.upper });
    try jsonStr(w, cfg.size);
    try w.writeAll(",\"device\":");
    try jsonStr(w, cfg.device);
    try w.print(",\"keep\":{s},\"persist\":", .{if (cfg.keep) "true" else "false"});
    try jsonList(w, cfg.persist);
    try w.print(",\"freeze_mounts\":{s},\"maintenance_at\":", .{if (cfg.freeze_mounts) "true" else "false"});
    try jsonStr(w, cfg.maintenance_at);
    try w.writeAll(",\"update\":");
    try jsonStr(w, cfg.update);
    try w.writeAll(",\"mounts\":[");
    const ml = if (std.mem.eql(u8, mode, "frozen")) try mountLines(c) else &[_]MountLine{};
    for (ml, 0..) |m, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"mount\":");
        try jsonStr(w, m.mount);
        try w.writeAll(",\"fstype\":");
        try jsonStr(w, m.fstype);
        try w.writeAll(",\"state\":");
        try jsonStr(w, m.state);
        try w.writeAll(",\"detail\":");
        try jsonStr(w, m.detail);
        try w.writeByte('}');
    }
    // unfrozen_mounts: kept from the first schema-1 release: the mount points that are not frozen
    try w.writeAll("],\"unfrozen_mounts\":[");
    var first = true;
    for (ml) |m| {
        if (std.mem.eql(u8, m.state, "frozen")) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try jsonStr(w, m.mount);
    }
    try w.writeAll("],\"maintenance_timeout\":");
    try jsonStr(w, cfg.maintenance_timeout);
    try w.writeAll("}\n");
}

fn cmdStatus(c: *Ctx, p: Parsed) RunError!void {
    const cfg = try loadConfig(c);
    const st = try loadState(c);
    const mode = c.runtimeMode();
    if (p.json) return statusJson(c, cfg, st, mode);
    try c.out.print("boot:        {s}\n", .{if (std.mem.eql(u8, mode, "frozen")) "FROZEN (changes vanish at reboot)" else if (std.mem.eql(u8, mode, "maintenance")) "MAINTENANCE (changes are permanent)" else if (std.mem.eql(u8, mode, "off")) "unfrozen (dkfreeze=off on the kernel line)" else if (std.mem.eql(u8, mode, "failed")) "NOT FROZEN: the hook failed (see below)" else "not frozen (the hook did nothing)"});
    if (std.mem.eql(u8, mode, "failed")) try c.out.print("  why:       {s}\n", .{try trimmedFile(c, "/run/dkfreeze/why")});
    try c.out.print("next boot:   {s}", .{if (st.once.len != 0) "" else if (cfg.enabled) "frozen\n" else "not frozen\n"});
    if (st.once.len != 0) if (st.job.len != 0) try c.out.print("{s} (one-shot), then the job {s}\n", .{ st.once, st.job }) else try c.out.print("{s} (one-shot)\n", .{st.once});
    if (st.job.len != 0 and st.once.len == 0) try c.out.print("             job waiting: {s}\n", .{st.job});
    try c.out.print("profile:     {s}{s}\n", .{ cfg.profile, if (cfgmod.edited(cfg)) " (edited)" else "" });
    try c.out.print("layer:       {t}", .{cfg.upper});
    if (cfg.upper == .tmpfs) try c.out.print(", at most {s} of RAM\n", .{cfg.size}) else try c.out.print(", {s}{s}\n", .{ cfg.device, if (cfg.keep) " (kept across boots)" else " (cleared every boot)" });
    try c.out.writeAll("kept:        ");
    try printList(c, cfg.persist);
    try c.out.print("fstab mounts: {s}\n", .{if (cfg.freeze_mounts) "frozen too (except excluded mount points)" else "NOT frozen (freeze_mounts is off: only the root)"});
    if (cfg.maintenance_at.len != 0) try c.out.print("maintenance: RECURRING, every day at {s} (upgrade, then freeze again); timeout {s}\n", .{ cfg.maintenance_at, cfg.maintenance_timeout });
    if (std.mem.eql(u8, mode, "frozen")) {
        const ml = try mountLines(c);
        if (ml.len != 0) try c.out.writeAll("other file systems of fstab:\n");
        for (ml) |m| try c.out.print("  {s:<10} {s} ({s}){s}{s}\n", .{ if (std.mem.eql(u8, m.state, "frozen")) "frozen" else "PERSISTENT", m.mount, m.fstype, if (m.detail.len != 0) ": " else "", m.detail });
    }
}

const pseudo = [_][]const u8{ "proc", "sys", "dev", "run" };

/// Lists the RAM layer of this boot: A added, M modified, D deleted (a whiteout); directories only when new.
fn cmdChanges(c: *Ctx, p: Parsed) RunError!void {
    if (!c.frozenNow()) return c.fail("this boot is not frozen: there is no layer to list", .{});
    const upper = try c.host("/run/dkfreeze/layer/upper");
    const lower = try c.host("/run/dkfreeze/lower");
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(c.arena, "");
    var lines: std.ArrayList([]const u8) = .empty;
    while (stack.pop()) |rel| {
        const dpath = try std.fmt.allocPrint(c.arena, "{s}{s}", .{ upper, rel });
        var dir = Io.Dir.cwd().openDir(c.io, dpath, .{ .iterate = true }) catch continue;
        defer dir.close(c.io);
        var it = dir.iterate();
        while (it.next(c.io) catch null) |e| {
            if (rel.len == 0) {
                const skip = for (pseudo) |ps| {
                    if (std.mem.eql(u8, e.name, ps)) break true;
                } else false;
                if (skip) continue;
            }
            const child = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ rel, e.name });
            const lpath = try std.fmt.allocPrint(c.arena, "{s}{s}", .{ lower, child });
            const in_lower = if (Io.Dir.cwd().statFile(c.io, lpath, .{ .follow_symlinks = false })) |_| true else |_| false;
            if (e.kind == .directory) {
                if (!in_lower) try lines.append(c.arena, try std.fmt.allocPrint(c.arena, "A {s}/", .{child}));
                try stack.append(c.arena, child);
                continue;
            }
            // a whiteout is a character device 0:0
            const is_white = e.kind == .character_device and isWhiteout(try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ dpath, e.name }));
            const tag: u8 = if (is_white) 'D' else if (in_lower) 'M' else 'A';
            try lines.append(c.arena, try std.fmt.allocPrint(c.arena, "{c} {s}", .{ tag, child }));
        }
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a[2..], b[2..]);
        }
    }.lt);
    if (p.json) {
        try c.out.writeAll("{\"schema\":1,\"changes\":[");
        for (lines.items, 0..) |l, i| {
            if (i != 0) try c.out.writeByte(',');
            try c.out.print("{{\"type\":\"{c}\",\"path\":", .{l[0]});
            try jsonStr(c.out, l[2..]);
            try c.out.writeByte('}');
        }
        try c.out.print("],\"count\":{d}}}\n", .{lines.items.len});
        return;
    }
    for (lines.items) |l| try c.out.print("{s}\n", .{l});
    try c.out.print("{d} change(s) since boot\n", .{lines.items.len});
}

fn isWhiteout(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var sx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, @ptrCast(&buf), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &sx);
    return linux.errno(rc) == .SUCCESS and sx.mode & linux.S.IFMT == linux.S.IFCHR and sx.rdev_major == 0 and sx.rdev_minor == 0;
}

fn cmdDiscard(c: *Ctx) RunError!void {
    const cfg = try loadConfig(c);
    if (cfg.upper == .tmpfs) {
        try c.out.writeAll("Nothing to do: the layer is in RAM and starts empty at every boot. To drop the changes of THIS boot, reboot.\n");
        return;
    }
    if (!cfg.keep) {
        try c.out.writeAll("Nothing to do: the device layer is cleared at every boot (keep = false).\n");
        return;
    }
    var st = try loadState(c);
    st.once = "discard";
    try save(c, cfg, st);
    try c.out.writeAll("The kept layer is cleared at the next boot.\n");
    try note(c);
}

/// The first package manager found under the root, for update = "auto".
fn detectUpdate(c: *Ctx) ?cfgmod.UpdatePreset {
    for (cfgmod.update_presets) |u| {
        if (std.mem.eql(u8, u.name, "fenriros")) continue; // a named choice, never guessed
        for ([_][]const u8{ "/usr/bin/", "/usr/sbin/", "/bin/", "/sbin/" }) |dir| {
            const path = std.fmt.allocPrint(c.arena, "{s}{s}{s}", .{ std.mem.trimEnd(u8, c.root, "/"), dir, u.program }) catch return null;
            Io.Dir.cwd().access(c.io, path, .{}) catch continue;
            return u;
        }
    }
    return null;
}

/// The command line for the maintenance job, or null with the reason printed.
fn resolveUpdate(c: *Ctx, cfg: Config) RunError![]const u8 {
    if (std.mem.eql(u8, cfg.update, "custom")) {
        if (cfg.update_command.len == 0) return c.fail("update = custom needs update_command (dkfreeze update custom \"COMMAND\")", .{});
        return cfg.update_command;
    }
    if (cfgmod.findUpdate(cfg.update)) |u| return u.command;
    const u = detectUpdate(c) orelse return c.fail("no package manager found (looked for apk, apt-get, dnf, pacman, xbps-install, zypper): dkfreeze update custom \"COMMAND\"", .{});
    return u.command;
}

fn cmdUpdate(c: *Ctx, p: Parsed) RunError!void {
    var cfg = try loadConfig(c);
    if (p.upd_name) |n| {
        if (!cfgmod.validateUpdateName(n)) return c.fail("unknown update {s} (auto, custom, apk, apt, dnf, pacman, xbps, zypper, fenriros)", .{n});
        if (p.upd_cmd) |cmd| {
            if (!std.mem.eql(u8, n, "custom")) return c.fail("a command goes with custom only", .{});
            if (!cfgmod.validateCommand(cmd)) return c.fail("the command must be one line without quotes or backslashes (put a longer one in a script and name the script)", .{});
            cfg.update_command = cmd;
        }
        cfg.update = n;
        try save(c, cfg, try loadState(c));
    }
    try c.out.print("update: {s}\n", .{cfg.update});
    const cmd = try resolveUpdate(c, cfg);
    try c.out.print("runs: {s}\n", .{cmd});
    if (p.upd_name != null) try note(c);
}

fn cmdMounts(c: *Ctx, p: Parsed) RunError!void {
    var cfg = try loadConfig(c);
    if (p.mounts_arg) |m| {
        if (!std.mem.eql(u8, m, "on") and !std.mem.eql(u8, m, "off")) return c.fail("mounts takes on or off", .{});
        cfg.freeze_mounts = std.mem.eql(u8, m, "on");
        try save(c, cfg, try loadState(c));
    }
    try c.out.print("freeze_mounts: {s} ({s})\n", .{ if (cfg.freeze_mounts) "on" else "off", if (cfg.freeze_mounts) "the other local file systems of fstab are frozen too, except excluded mount points" else "only the root is frozen; fstab file systems are left alone, writable and persistent" });
    if (p.mounts_arg != null) try note(c);
}

fn cmdDone(c: *Ctx) RunError!void {
    const cfg = try loadConfig(c);
    var st = try loadState(c);
    st.job = "";
    st.update = "";
    st.once = "";
    st.unattended = false;
    try save(c, cfg, st);
    try c.out.writeAll("maintenance job cleared\n");
}

fn cmdMaintenance(c: *Ctx, p: Parsed) RunError!void {
    var cfg = try loadConfig(c);
    if (p.timeout) |t| {
        if (cfgmod.durationSeconds(t) == null) return c.fail("--timeout is like 90m or 2h (1 minute to 48 hours)", .{});
        cfg.maintenance_timeout = t;
    }
    if (p.at) |t| {
        if (std.mem.eql(u8, t, "none")) {
            cfg.maintenance_at = "";
        } else {
            if (!cfgmod.validateTime(t)) return c.fail("--at takes HH:MM (24 hours) or none", .{});
            cfg.maintenance_at = t;
        }
        const cron = try c.persistent(cfgmod.cron_path);
        if (c.dry_run) {
            try c.out.print("would {s} {s}\n", .{ if (cfg.maintenance_at.len == 0) "remove" else "write", cron });
        } else if (cfg.maintenance_at.len == 0) {
            Io.Dir.cwd().deleteFile(c.io, cron) catch {};
        } else {
            const text = try std.fmt.allocPrint(c.arena, "# written by dkfreeze: the unattended maintenance boot\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n{d} {d} * * * root dkfreeze maintenance --upgrade --reboot --unattended\n", .{
                std.fmt.parseInt(u8, cfg.maintenance_at[3..5], 10) catch 0,
                std.fmt.parseInt(u8, cfg.maintenance_at[0..2], 10) catch 0,
            });
            try writeAtomic(c, cron, text);
        }
        try save(c, cfg, try loadState(c));
        if (cfg.maintenance_at.len == 0) try c.out.writeAll("No scheduled maintenance.\n") else try c.out.print("Every day at {s}: reboot into a maintenance boot, upgrade, freeze again. The machine must be on and cron running.\n", .{cfg.maintenance_at});
        if (!p.upgrade and !p.reboot) return;
    }
    if (!cfg.enabled) try c.out.writeAll("(dkfreeze is not enabled: the boot is unfrozen anyway; the one-shot does no harm.)\n");
    var st = try loadState(c);
    st.once = "maintenance";
    st.job = if (p.upgrade) "upgrade" else "";
    st.update = if (p.upgrade) try resolveUpdate(c, cfg) else "";
    st.unattended = p.unattended;
    st.timeout = cfgmod.durationSeconds(cfg.maintenance_timeout) orelse 7200;
    st.gen += 1;
    try save(c, cfg, st);
    try c.out.print("The next boot is a maintenance boot (changes are permanent){s}; the boot after it is frozen again.\n", .{if (p.upgrade) ", which runs the update command" else ""});
    if (p.upgrade) try c.out.print("  {s}\n  (needs the maintenance runner started at boot: contrib/; if the update fails the machine STAYS in the maintenance boot{s})\n", .{ st.update, if (p.unattended) ", and an unattended boot reboots into the frozen system after the timeout" else "" });
    try note(c);
    if (p.reboot) {
        if (c.dry_run or !c.live) {
            try c.out.writeAll("would reboot now\n");
        } else {
            try c.out.flush();
            var child = std.process.spawn(c.io, .{ .argv = &.{"reboot"} }) catch return c.fail("cannot run reboot", .{});
            _ = child.wait(c.io) catch {};
        }
    } else try c.out.writeAll("Reboot when ready (it does not reboot by itself without --reboot).\n");
}

pub fn run(c: *Ctx, p: Parsed) RunError!u8 {
    switch (p.command) {
        .help => try c.out.writeAll(if (p.topic) |t| commandHelp(t) else usage),
        .version => try c.out.print("dkfreeze {s}\n", .{build_options.version}),
        .enable => try cmdEnable(c, p),
        .disable => try cmdDisable(c),
        .status => try cmdStatus(c, p),
        .profile => try cmdProfile(c, p),
        .exclude => try cmdExclude(c, p, true),
        .unexclude => try cmdExclude(c, p, false),
        .changes => try cmdChanges(c, p),
        .discard => try cmdDiscard(c),
        .maintenance => try cmdMaintenance(c, p),
        .update => try cmdUpdate(c, p),
        .finish => try cmdDone(c),
        .mounts => try cmdMounts(c, p),
        .commit => {
            try c.err.writeAll(
                \\dkfreeze: commit is not implemented. Copying changes from the RAM layer into the real root while the overlay is mounted is not
                \\safe (docs/DKFREEZE-SPEC.md, "commit"). To keep a change: dkfreeze maintenance, reboot, make the change there.
                \\
            );
            return 1;
        },
    }
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out_w = Io.File.stdout().writer(io, &out_buf);
    var err_w = Io.File.stderr().writer(io, &err_buf);
    const out = &out_w.interface;
    const err = &err_w.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    const all_args = try init.minimal.args.toSlice(arena);
    const args = all_args[@min(1, all_args.len)..];
    const p = parseArgs(args, err) catch |e| switch (e) {
        error.Usage => return 2,
        else => return e,
    };
    var c: Ctx = .{ .arena = arena, .io = io, .root = p.root, .dry_run = p.dry_run, .out = out, .err = err, .live = std.mem.eql(u8, p.root, "/") };
    return run(&c, p) catch |e| switch (e) {
        error.Failed => 1,
        else => e,
    };
}

test {
    _ = @import("config.zig");
    _ = @import("tests.zig");
}
