// SPDX-License-Identifier: GPL-2.0-or-later
//! Command tests: each runs the real command code against a scratch directory used as --root.

const std = @import("std");
const main = @import("main.zig");
const testing = std.testing;
const Io = std.Io;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    arena: std.heap.ArenaAllocator,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,

    fn init(f: *Fixture) !void {
        f.tmp = testing.tmpDir(.{});
        f.root = try f.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        f.arena = std.heap.ArenaAllocator.init(testing.allocator);
        f.out = .init(testing.allocator);
        f.err = .init(testing.allocator);
    }
    fn deinit(f: *Fixture) void {
        f.out.deinit();
        f.err.deinit();
        f.arena.deinit();
        testing.allocator.free(f.root);
        f.tmp.cleanup();
    }
    /// Runs `dkfreeze ARGS`; returns the exit status (2 for a usage error).
    fn cmd(f: *Fixture, args: []const []const u8) !u8 {
        f.out.clearRetainingCapacity();
        f.err.clearRetainingCapacity();
        var p = main.parseArgs(args, &f.err.writer) catch |e| switch (e) {
            error.Usage => return 2,
            else => return e,
        };
        p.root = f.root;
        var c: main.Ctx = .{ .arena = f.arena.allocator(), .io = testing.io, .root = f.root, .dry_run = p.dry_run, .out = &f.out.writer, .err = &f.err.writer, .live = false };
        return main.run(&c, p) catch |e| switch (e) {
            error.Failed => 1,
            else => e,
        };
    }
    fn read(f: *Fixture, rel: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(testing.io, rel, testing.allocator, .limited(1 << 16));
    }
    fn exists(f: *Fixture, rel: []const u8) bool {
        f.tmp.dir.access(testing.io, rel, .{}) catch return false;
        return true;
    }
    fn put(f: *Fixture, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try f.tmp.dir.createDirPath(testing.io, d);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = data });
    }
    fn has(f: *Fixture, comptime stream: enum { out, err }, needle: []const u8) bool {
        const text = if (stream == .out) f.out.written() else f.err.written();
        return std.mem.indexOf(u8, text, needle) != null;
    }
};

test "enable: default profile is protect; both files written" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"enable"}));
    const cfg = try f.read("etc/dkfreeze.toml");
    defer testing.allocator.free(cfg);
    try testing.expect(std.mem.indexOf(u8, cfg, "enabled = true") != null);
    try testing.expect(std.mem.indexOf(u8, cfg, "profile = \"protect\"") != null);
    try testing.expect(std.mem.indexOf(u8, cfg, "persist = [\"/home\", \"/var/log\"]") != null);
    const st = try f.read("etc/dkfreeze/state");
    defer testing.allocator.free(st);
    try testing.expect(std.mem.indexOf(u8, st, "\nmode=on\n") != null);
    try testing.expect(std.mem.indexOf(u8, st, "\npersist=/home /var/log\n") != null);
    try testing.expect(f.has(.out, "not a security boundary"));
    try testing.expect(!f.exists("etc/dkfreeze.toml.tmp"));
}

test "profiles: lab, public; unknown refused; no files on refusal" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--profile", "public" }));
    var st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\npersist=\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "profile", "lab" }));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\npersist=/var/log /data\n") != null);
    try testing.expect(std.mem.indexOf(u8, st, "\nmode=on\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "profile", "paranoid" }));
    try testing.expect(f.has(.err, "unknown profile"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"profile"}));
    try testing.expect(f.has(.out, "* lab"));
    var g: Fixture = undefined;
    try g.init();
    defer g.deinit();
    try testing.expectEqual(@as(u8, 1), try g.cmd(&.{ "enable", "--profile", "x" }));
    try testing.expect(!g.exists("etc/dkfreeze.toml") and !g.exists("etc/dkfreeze/state"));
}

test "exclude and unexclude, with validation" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"enable"}));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "exclude", "/srv/www/" }));
    try testing.expect(f.has(.out, "edited"));
    var st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\npersist=/home /srv/www /var/log\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "exclude", "/home" }));
    try testing.expect(f.has(.out, "already"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "unexclude", "/home" }));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\npersist=/srv/www /var/log\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "unexclude", "/nothere" }));
    for ([_][]const u8{ "/", "/proc", "/sys/x", "/dev", "/run/user", "relative", "/a/../b", "/a b" }) |bad| {
        try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "exclude", bad }));
    }
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{"exclude"}));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "exclude", "/a", "/b" }));
}

test "disable, status, dry run" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--dry-run" }));
    try testing.expect(f.has(.out, "would write"));
    try testing.expect(!f.exists("etc/dkfreeze.toml") and !f.exists("etc/dkfreeze/state"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"enable"}));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"status"}));
    try testing.expect(f.has(.out, "next boot:   frozen") and f.has(.out, "not frozen (the hook did nothing)"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"disable"}));
    const st = try f.read("etc/dkfreeze/state");
    defer testing.allocator.free(st);
    try testing.expect(std.mem.indexOf(u8, st, "\nmode=off\n") != null);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"status"}));
    try testing.expect(f.has(.out, "next boot:   not frozen"));
}

test "layer options are validated" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "enable", "--size", "lots" }));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "enable", "--upper", "device" }));
    try testing.expect(f.has(.err, "needs --device"));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "enable", "--device", "sdb" }));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "enable", "--keep" }));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--profile", "public", "--device", "LABEL=dkfreeze", "--keep" }));
    const st = try f.read("etc/dkfreeze/state");
    defer testing.allocator.free(st);
    try testing.expect(std.mem.indexOf(u8, st, "\nupper=device\n") != null and std.mem.indexOf(u8, st, "\ndevice=LABEL=dkfreeze\n") != null and std.mem.indexOf(u8, st, "\nkeep=yes\n") != null);
    // discard schedules a one-shot for a kept layer; a RAM layer is a no-op
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"discard"}));
    const st2 = try f.read("etc/dkfreeze/state");
    defer testing.allocator.free(st2);
    try testing.expect(std.mem.indexOf(u8, st2, "\nonce=discard\n") != null);
    var g: Fixture = undefined;
    try g.init();
    defer g.deinit();
    try testing.expectEqual(@as(u8, 0), try g.cmd(&.{ "enable", "--size", "256m" }));
    try testing.expectEqual(@as(u8, 0), try g.cmd(&.{"discard"}));
    try testing.expect(g.has(.out, "no-op") or g.has(.out, "Nothing to do"));
    const st3 = try g.read("etc/dkfreeze/state");
    defer testing.allocator.free(st3);
    try testing.expect(std.mem.indexOf(u8, st3, "once=") == null and std.mem.indexOf(u8, st3, "\nsize=256m\n") != null);
}

test "maintenance: one-shot, job, generation, schedule" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"enable"}));
    // nothing to detect in an empty root: the upgrade is refused and nothing is scheduled
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "maintenance", "--upgrade" }));
    try testing.expect(f.has(.err, "no package manager"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "update", "custom", "my-updater --all" }));
    try testing.expect(f.has(.out, "runs: my-updater --all"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--upgrade" }));
    var st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nonce=maintenance\n") != null and std.mem.indexOf(u8, st, "\njob=upgrade\n") != null and std.mem.indexOf(u8, st, "\ngen=1\n") != null);
    try testing.expect(std.mem.indexOf(u8, st, "\nupdate=my-updater --all\n") != null);
    testing.allocator.free(st);
    try testing.expect(f.has(.out, "frozen again"));
    // the one-shot survives other commands, the generation is kept
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "exclude", "/data" }));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nonce=maintenance\n") != null and std.mem.indexOf(u8, st, "\ngen=1\n") != null);
    testing.allocator.free(st);
    // disable drops a pending one-shot and job
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"disable"}));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "once=") == null and std.mem.indexOf(u8, st, "job=") == null);
    testing.allocator.free(st);
    // a daily schedule writes a cron file; none removes it; a bad time is refused
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--at", "03:30" }));
    const cron = try f.read("etc/cron.d/dkfreeze");
    try testing.expect(std.mem.indexOf(u8, cron, "30 3 * * * root dkfreeze maintenance --upgrade --reboot --unattended\n") != null);
    testing.allocator.free(cron);
    var st2 = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st2, "once=") == null);
    testing.allocator.free(st2);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--at", "none" }));
    try testing.expect(!f.exists("etc/cron.d/dkfreeze"));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "maintenance", "--at", "25:00" }));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "maintenance", "--at" }));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "enable", "--upgrade" }));
    st2 = try f.read("etc/dkfreeze/state");
    testing.allocator.free(st2);
}

test "a frozen boot writes the real root, not the overlay" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("run/dkfreeze/mode", "frozen\n");
    try f.put("run/dkfreeze/info", "persist=\n");
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "update", "apt" }));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--upgrade" }));
    try testing.expect(f.exists("run/dkfreeze/lower/etc/dkfreeze/state"));
    try testing.expect(!f.exists("etc/dkfreeze/state"));
    try testing.expect(f.has(.out, "This boot is frozen"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"status"}));
    try testing.expect(f.has(.out, "FROZEN") and f.has(.out, "maintenance (one-shot)"));
}

test "changes lists the layer of a frozen boot, without pseudo directories" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{"changes"}));
    try f.put("run/dkfreeze/mode", "frozen\n");
    try f.put("run/dkfreeze/lower/etc/passwd", "root\n");
    try f.put("run/dkfreeze/layer/upper/etc/passwd", "root\nvisitor\n");
    try f.put("run/dkfreeze/layer/upper/home/v/new.txt", "x");
    try f.put("run/dkfreeze/layer/upper/proc/ignored", "x");
    try f.put("run/dkfreeze/layer/upper/dev/ignored", "x");
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"changes"}));
    try testing.expect(f.has(.out, "M /etc/passwd\n"));
    try testing.expect(f.has(.out, "A /home/v/new.txt\n"));
    try testing.expect(f.has(.out, "A /home/\n"));
    try testing.expect(!f.has(.out, "ignored"));
    try testing.expect(f.has(.out, "4 change(s)"));
}

test "commit is refused; arguments are checked" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{"commit"}));
    try testing.expect(f.has(.err, "not implemented"));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{}));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{"frobnicate"}));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "status", "extra" }));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "status", "--bogus" }));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{"--root"}));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"help"}));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"--version"}));
    try testing.expect(f.has(.out, "dkfreeze 0.1.0"));
}

test "a broken config is reported, not overwritten" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("etc/dkfreeze.toml", "persist = [\"/proc\"]\n");
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{"enable"}));
    try testing.expect(f.has(.err, "line 1"));
    const t = try f.read("etc/dkfreeze.toml");
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("persist = [\"/proc\"]\n", t);
}

test "maintenance timeout and unattended flag" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "update", "custom", "x" }));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--upgrade", "--unattended", "--timeout", "90m" }));
    var st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nunattended=yes\ntimeout=5400\n") != null);
    testing.allocator.free(st);
    const cfg = try f.read("etc/dkfreeze.toml");
    try testing.expect(std.mem.indexOf(u8, cfg, "maintenance_timeout = \"90m\"") != null);
    testing.allocator.free(cfg);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--upgrade" }));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nunattended=no\ntimeout=5400\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "maintenance", "--timeout", "forever" }));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "enable", "--unattended" }));
}

test "status shows frozen and persistent mounts of a frozen boot" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("run/dkfreeze/mode", "frozen\n");
    try f.put("run/dkfreeze/mounts", "frozen /data ext4 /dev/sdb1\npersistent /boot/efi vfat not a type overlayfs can use as a lower layer\n");
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"status"}));
    try testing.expect(f.has(.out, "frozen     /data (ext4)") and f.has(.out, "PERSISTENT /boot/efi (vfat)"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "status", "--json" }));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, f.out.written(), .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectEqual(@as(usize, 2), o.get("mounts").?.array.items.len);
    try testing.expectEqualStrings("persistent", o.get("mounts").?.array.items[1].object.get("state").?.string);
    try testing.expectEqualStrings("/boot/efi", o.get("unfrozen_mounts").?.array.items[0].string);
    try testing.expectEqualStrings("2h", o.get("maintenance_timeout").?.string);
}

test "update: presets, auto-detection, done" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "update", "fenriros" }));
    try testing.expect(f.has(.out, "apk update && apk upgrade && dksysconf run --all"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "update", "pacman" }));
    try testing.expect(f.has(.out, "pacman -Syu --noconfirm"));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "update", "yum" }));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "update", "apt", "x" }));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "update", "custom", "bad \"quote\"" }));
    // auto finds what the root has
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "update", "auto" }));
    try testing.expect(f.has(.err, "no package manager"));
    try f.put("usr/bin/dnf", "");
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"update"}));
    try testing.expect(f.has(.out, "runs: dnf -y upgrade"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--profile", "public" }));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--upgrade" }));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"finish"}));
    const st = try f.read("etc/dkfreeze/state");
    defer testing.allocator.free(st);
    try testing.expect(std.mem.indexOf(u8, st, "once=") == null and std.mem.indexOf(u8, st, "job=") == null and std.mem.indexOf(u8, st, "update=") == null and std.mem.indexOf(u8, st, "\ngen=1\n") != null);
}

test "json output of status and changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--profile", "lab" }));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "status", "--json" }));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, f.out.written(), .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectEqual(@as(i64, 1), o.get("schema").?.integer);
    try testing.expectEqualStrings("none", o.get("boot").?.string);
    try testing.expectEqualStrings("frozen", o.get("next_boot").?.string);
    try testing.expectEqualStrings("lab", o.get("profile").?.string);
    try testing.expect(o.get("enabled").?.bool);
    try testing.expectEqual(@as(usize, 2), o.get("persist").?.array.items.len);
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "enable", "--json" }));
    // changes, with a path that needs escaping
    try f.put("run/dkfreeze/mode", "frozen\n");
    try f.put("run/dkfreeze/layer/upper/home/q\"x/new", "x");
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "changes", "--json" }));
    const c2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, f.out.written(), .{});
    defer c2.deinit();
    try testing.expectEqual(@as(i64, 3), c2.value.object.get("count").?.integer);
    try testing.expectEqualStrings("/home/q\"x/new", c2.value.object.get("changes").?.array.items[2].object.get("path").?.string);
    // not frozen: an error, nothing on stdout
    try f.put("run/dkfreeze/mode", "off\n");
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "changes", "--json" }));
    try testing.expectEqual(@as(usize, 0), f.out.written().len);
}

test "freeze_mounts: the global opt-out" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"mounts"}));
    try testing.expect(f.has(.out, "freeze_mounts: on"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "mounts", "off" }));
    try testing.expect(f.has(.out, "only the root is frozen"));
    var st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nfreeze_mounts=no\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "status", "--json" }));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, f.out.written(), .{});
    defer parsed.deinit();
    try testing.expect(!parsed.value.object.get("freeze_mounts").?.bool);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"status"}));
    try testing.expect(f.has(.out, "NOT frozen (freeze_mounts is off"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "mounts", "on" }));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nfreeze_mounts=yes\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "mounts", "maybe", "x" }));
    try testing.expectEqual(@as(u8, 1), try f.cmd(&.{ "mounts", "maybe" }));
    // enable --no-mounts, and enable keeps the setting made earlier
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--no-mounts" }));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nfreeze_mounts=no\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--profile", "lab" }));
    st = try f.read("etc/dkfreeze/state");
    try testing.expect(std.mem.indexOf(u8, st, "\nfreeze_mounts=no\n") != null);
    testing.allocator.free(st);
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "status", "--no-mounts" }));
}

test "help names every command and global option" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"--help"}));
    inline for (comptime std.meta.fieldNames(main.Command)) |name| {
        try testing.expect(f.has(.out, name));
    }
    for ([_][]const u8{ "--root", "--dry-run", "-h", "-V", "--profile", "--upper", "--size", "--device", "--keep", "--no-mounts", "--json", "--upgrade", "--at", "--timeout", "--unattended", "--reboot", "EXAMPLES", "Exit status" }) |w| {
        try testing.expect(f.has(.out, w));
    }
}

test "short options and per-command help" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"-V"}));
    try testing.expect(f.has(.out, "dkfreeze 0.1.0"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"-h"}));
    try testing.expect(f.has(.out, "COMMANDS (settings)"));
    inline for (comptime std.meta.fieldNames(main.Command)) |name| {
        for ([_][]const u8{ "--help", "-h" }) |flag| {
            try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ name, flag }));
            try testing.expect(f.has(.out, "USAGE: dkfreeze " ++ name));
            try testing.expect(!f.has(.out, "COMMANDS (settings)"));
            try testing.expectEqual(@as(usize, 0), f.err.written().len);
        }
        try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "help", name }));
        try testing.expect(f.has(.out, "USAGE: dkfreeze " ++ name));
    }
    // help is free of side effects, even with options that would otherwise write
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "enable", "--profile", "lab", "--help" }));
    try testing.expect(!f.exists("etc/dkfreeze.toml"));
    try testing.expect(f.has(.out, "--no-mounts"));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "help", "nonsense" }));
    try testing.expect(f.has(.err, "not a command"));
    try testing.expectEqual(@as(u8, 2), try f.cmd(&.{ "help", "enable", "status" }));
}

test "status names the job; maintenance wording; dry-run disable" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "update", "custom", "my-updater" }));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "maintenance", "--upgrade" }));
    try testing.expect(f.has(.out, "maintenance boot (changes are permanent), which runs the update command; the boot"));
    try testing.expect(!f.has(.out, "running:"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"status"}));
    try testing.expect(f.has(.out, "maintenance (one-shot), then the job upgrade\n"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{ "--dry-run", "disable" }));
    try testing.expect(f.has(.out, "would disable"));
    try testing.expect(!f.has(.out, "dkfreeze disabled"));
    try testing.expectEqual(@as(u8, 0), try f.cmd(&.{"disable"}));
    try testing.expect(f.has(.out, "dkfreeze disabled from the next boot."));
}
