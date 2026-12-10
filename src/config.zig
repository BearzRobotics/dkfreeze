// SPDX-License-Identifier: GPL-2.0-or-later
//! The configuration (/etc/dkfreeze.toml, a small subset of TOML: `key = value`
//! lines with strings, booleans and one-line arrays of strings, `#` comments)
//! and the state file the initramfs hook reads (/etc/dkfreeze/state, key=value,
//! readable by dash). No TOML library: the file is tiny and the dependency would
//! only be pulled in for it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const config_path = "/etc/dkfreeze.toml";
pub const state_path = "/etc/dkfreeze/state";
pub const cron_path = "/etc/cron.d/dkfreeze";

pub const Profile = struct { name: []const u8, summary: []const u8, persist: []const []const u8 };

/// Presets of the editable config. `protect` is the default of `enable`.
pub const profiles = [_]Profile{
    .{ .name = "protect", .summary = "system frozen; /home and /var/log survive reboots", .persist = &.{ "/home", "/var/log" } },
    .{ .name = "lab", .summary = "system frozen; /var/log and /data survive reboots", .persist = &.{ "/var/log", "/data" } },
    .{ .name = "public", .summary = "everything is cleared at every reboot", .persist = &.{} },
};

pub fn findProfile(name: []const u8) ?Profile {
    for (profiles) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

pub const Upper = enum { tmpfs, device };

/// What `maintenance --upgrade` runs in the maintenance boot. A name in the config's `update`; "auto" takes the first package manager found in
/// the system; "custom" runs `update_command`. These are data: the core knows no package manager. "fenriros" is FenrirOS's own (apk + dksysconf).
pub const UpdatePreset = struct { name: []const u8, program: []const u8, command: []const u8 };
pub const update_presets = [_]UpdatePreset{
    .{ .name = "apk", .program = "apk", .command = "apk update && apk upgrade" },
    .{ .name = "apt", .program = "apt-get", .command = "DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade" },
    .{ .name = "dnf", .program = "dnf", .command = "dnf -y upgrade" },
    .{ .name = "pacman", .program = "pacman", .command = "pacman -Syu --noconfirm" },
    .{ .name = "xbps", .program = "xbps-install", .command = "xbps-install -Syu" },
    .{ .name = "zypper", .program = "zypper", .command = "zypper --non-interactive update" },
    .{ .name = "fenriros", .program = "dksysconf", .command = "apk update && apk upgrade && dksysconf run --all" },
};

pub fn findUpdate(name: []const u8) ?UpdatePreset {
    for (update_presets) |u| if (std.mem.eql(u8, u.name, name)) return u;
    return null;
}

pub fn validateUpdateName(n: []const u8) bool {
    return std.mem.eql(u8, n, "auto") or std.mem.eql(u8, n, "custom") or findUpdate(n) != null;
}

/// A command line for `sh -c`: one line, no control characters.
pub fn validateCommand(c: []const u8) bool {
    if (c.len == 0 or c.len > 512) return false;
    for (c) |ch| if (ch < ' ' or ch == 0x7f or ch == '"' or ch == '\\') return false;
    return true;
}

pub const Config = struct {
    enabled: bool = false,
    profile: []const u8 = "protect",
    upper: Upper = .tmpfs,
    /// tmpfs size cap: digits with an optional k, m, g or %.
    size: []const u8 = "50%",
    /// LABEL=x, UUID=x, PARTUUID=x or /dev/...: the layer when upper = "device".
    device: []const u8 = "",
    /// device layer only: keep it across boots until a maintenance boot or `discard`.
    keep: bool = false,
    /// freeze the other local file systems of fstab too (the default); false: only the root
    freeze_mounts: bool = true,
    persist: []const []const u8 = profiles[0].persist,
    /// HH:MM: a daily unattended maintenance boot, or "" for none.
    maintenance_at: []const u8 = "",
    /// the update preset (see update_presets), "auto" or "custom"
    update: []const u8 = "auto",
    update_command: []const u8 = "",
    /// how long an UNATTENDED (scheduled) maintenance boot may last before it reboots into the frozen system: digits and m or h
    maintenance_timeout: []const u8 = "2h",
};

pub const Error = error{ Invalid, OutOfMemory };

/// The normal form of an excluded directory: absolute, no `..`, no `//`, no
/// blanks (the state file is read by dash), not / and not a pseudo file system.
pub fn validatePath(p: []const u8) error{Invalid}![]const u8 {
    var s = p;
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (s.len == 0 or s[0] != '/') return error.Invalid;
    for (s) |ch| if (ch <= ' ' or ch == 0x7f or ch == '\\' or ch == '"') return error.Invalid;
    if (std.mem.indexOf(u8, s, "//") != null) return error.Invalid;
    var it = std.mem.splitScalar(u8, s[1..], '/');
    var first = true;
    while (it.next()) |comp| {
        if (comp.len == 0 and s.len > 1) return error.Invalid;
        if (std.mem.eql(u8, comp, "..") or std.mem.eql(u8, comp, ".")) return error.Invalid;
        if (first) {
            for ([_][]const u8{ "proc", "sys", "dev", "run" }) |bad| if (std.mem.eql(u8, comp, bad)) return error.Invalid;
            first = false;
        }
    }
    if (s.len == 1) return error.Invalid; // "/"
    return s;
}

pub fn validateSize(s: []const u8) bool {
    if (s.len < 2) return false;
    const last = s[s.len - 1];
    const digits = if (std.mem.indexOfScalar(u8, "kKmMgG%", last) != null) s[0 .. s.len - 1] else s;
    if (digits.len == 0) return false;
    for (digits) |ch| if (ch < '0' or ch > '9') return false;
    const n = std.fmt.parseInt(u64, digits, 10) catch return false;
    if (n == 0) return false;
    return !(last == '%' and n > 100);
}

pub fn validateDevice(d: []const u8) bool {
    const prefixes = [_][]const u8{ "LABEL=", "UUID=", "PARTUUID=", "PARTLABEL=", "/dev/" };
    for (prefixes) |pre| {
        if (std.mem.startsWith(u8, d, pre) and d.len > pre.len) {
            for (d) |ch| if (ch <= ' ' or ch == 0x7f or ch == '"' or ch == '\\' or ch == '`' or ch == '$') return false;
            return !std.mem.containsAtLeast(u8, d, 1, "..");
        }
    }
    return false;
}

/// A duration for the maintenance timeout: digits and m or h (1 minute to 48 hours).
pub fn durationSeconds(d: []const u8) ?u32 {
    if (d.len < 2) return null;
    const unit = d[d.len - 1];
    const n = std.fmt.parseInt(u32, d[0 .. d.len - 1], 10) catch return null;
    const mins: u32 = switch (unit) {
        'm' => n,
        'h' => std.math.mul(u32, n, 60) catch return null,
        else => return null,
    };
    if (mins < 1 or mins > 48 * 60) return null;
    return mins * 60;
}

pub fn validateTime(t: []const u8) bool {
    if (t.len != 5 or t[2] != ':') return false;
    const h = std.fmt.parseInt(u8, t[0..2], 10) catch return false;
    const m = std.fmt.parseInt(u8, t[3..5], 10) catch return false;
    return h < 24 and m < 60;
}

fn parseString(v: []const u8) ?[]const u8 {
    if (v.len < 2 or v[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, v, 1, '"') orelse return null;
    const rest = std.mem.trim(u8, v[end + 1 ..], " \t");
    if (rest.len != 0 and rest[0] != '#') return null;
    return v[1..end];
}

/// Parse the config. On Error.Invalid, `diag` says why (with the line number).
pub fn parse(arena: Allocator, text: []const u8, diag: *[]const u8) Error!Config {
    var cfg: Config = .{};
    var persist_set = false;
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            diag.* = try std.fmt.allocPrint(arena, "line {d}: expected key = value", .{line_no});
            return error.Invalid;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, key, "enabled") or std.mem.eql(u8, key, "keep") or std.mem.eql(u8, key, "freeze_mounts")) {
            const b = blk: {
                const word = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, val, '#')) |h| val[0..h] else val, " \t");
                if (std.mem.eql(u8, word, "true")) break :blk true;
                if (std.mem.eql(u8, word, "false")) break :blk false;
                diag.* = try std.fmt.allocPrint(arena, "line {d}: {s} must be true or false", .{ line_no, key });
                return error.Invalid;
            };
            if (key[0] == 'e') cfg.enabled = b else if (key[0] == 'k') cfg.keep = b else cfg.freeze_mounts = b;
        } else if (std.mem.eql(u8, key, "persist")) {
            if (val.len < 2 or val[0] != '[') {
                diag.* = try std.fmt.allocPrint(arena, "line {d}: persist must be a list of strings", .{line_no});
                return error.Invalid;
            }
            const close = std.mem.lastIndexOfScalar(u8, val, ']') orelse {
                diag.* = try std.fmt.allocPrint(arena, "line {d}: persist must be on one line and end with ]", .{line_no});
                return error.Invalid;
            };
            var items: std.ArrayList([]const u8) = .empty;
            var parts = std.mem.splitScalar(u8, val[1..close], ',');
            while (parts.next()) |part| {
                const t = std.mem.trim(u8, part, " \t");
                if (t.len == 0) continue;
                const s = parseString(t) orelse {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: persist holds quoted strings", .{line_no});
                    return error.Invalid;
                };
                const norm = validatePath(s) catch {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: \"{s}\" is not an acceptable directory", .{ line_no, s });
                    return error.Invalid;
                };
                try items.append(arena, norm);
            }
            cfg.persist = items.items;
            persist_set = true;
        } else {
            const s = parseString(val) orelse {
                diag.* = try std.fmt.allocPrint(arena, "line {d}: {s} must be a quoted string", .{ line_no, key });
                return error.Invalid;
            };
            if (std.mem.eql(u8, key, "profile")) {
                if (findProfile(s) == null) {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: unknown profile \"{s}\"", .{ line_no, s });
                    return error.Invalid;
                }
                cfg.profile = s;
            } else if (std.mem.eql(u8, key, "upper")) {
                cfg.upper = std.meta.stringToEnum(Upper, s) orelse {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: upper is \"tmpfs\" or \"device\"", .{line_no});
                    return error.Invalid;
                };
            } else if (std.mem.eql(u8, key, "size")) {
                if (!validateSize(s)) {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: bad size \"{s}\" (like 512m, 2g, 50%)", .{ line_no, s });
                    return error.Invalid;
                }
                cfg.size = s;
            } else if (std.mem.eql(u8, key, "device")) {
                if (s.len != 0 and !validateDevice(s)) {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: bad device \"{s}\" (LABEL=, UUID=, PARTUUID=, PARTLABEL= or /dev/...)", .{ line_no, s });
                    return error.Invalid;
                }
                cfg.device = s;
            } else if (std.mem.eql(u8, key, "update")) {
                if (!validateUpdateName(s)) {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: unknown update \"{s}\" (auto, custom, apk, apt, dnf, pacman, xbps, zypper, fenriros)", .{ line_no, s });
                    return error.Invalid;
                }
                cfg.update = s;
            } else if (std.mem.eql(u8, key, "maintenance_timeout")) {
                if (durationSeconds(s) == null) {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: maintenance_timeout is like 90m or 2h (1 minute to 48 hours)", .{line_no});
                    return error.Invalid;
                }
                cfg.maintenance_timeout = s;
            } else if (std.mem.eql(u8, key, "update_command")) {
                if (s.len != 0 and !validateCommand(s)) {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: update_command must be one line without quotes or backslashes (put a longer one in a script)", .{line_no});
                    return error.Invalid;
                }
                cfg.update_command = s;
            } else if (std.mem.eql(u8, key, "maintenance_at")) {
                if (s.len != 0 and !validateTime(s)) {
                    diag.* = try std.fmt.allocPrint(arena, "line {d}: maintenance_at is HH:MM", .{line_no});
                    return error.Invalid;
                }
                cfg.maintenance_at = s;
            } else {
                diag.* = try std.fmt.allocPrint(arena, "line {d}: unknown key \"{s}\"", .{ line_no, key });
                return error.Invalid;
            }
        }
    }
    if (!persist_set) cfg.persist = (findProfile(cfg.profile) orelse profiles[0]).persist;
    return cfg;
}

/// True when the exclusions differ from the profile's preset.
pub fn edited(cfg: Config) bool {
    const p = findProfile(cfg.profile) orelse return true;
    if (p.persist.len != cfg.persist.len) return true;
    for (p.persist) |want| {
        var found = false;
        for (cfg.persist) |have| {
            if (std.mem.eql(u8, want, have)) found = true;
        }
        if (!found) return true;
    }
    return false;
}

pub fn render(arena: Allocator, cfg: Config) Allocator.Error![]u8 {
    var buf: std.Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    w.print(
        \\# dkfreeze configuration (man dkfreeze). Written by the dkfreeze command, which keeps
        \\# /etc/dkfreeze/state (what the initramfs reads) in step; edit with `dkfreeze`, not by hand.
        \\enabled = {s}
        \\profile = "{s}"
        \\upper = "{t}"
        \\size = "{s}"
        \\device = "{s}"
        \\keep = {s}
        \\freeze_mounts = {s}
        \\maintenance_at = "{s}"
        \\maintenance_timeout = "{s}"
        \\update = "{s}"
        \\update_command = "{s}"
        \\
    , .{ if (cfg.enabled) "true" else "false", cfg.profile, cfg.upper, cfg.size, cfg.device, if (cfg.keep) "true" else "false", if (cfg.freeze_mounts) "true" else "false", cfg.maintenance_at, cfg.maintenance_timeout, cfg.update, cfg.update_command }) catch return error.OutOfMemory;
    w.writeAll("persist = [") catch return error.OutOfMemory;
    for (cfg.persist, 0..) |p, i| w.print("{s}\"{s}\"", .{ if (i == 0) "" else ", ", p }) catch return error.OutOfMemory;
    w.writeAll("]\n") catch return error.OutOfMemory;
    return buf.written();
}

/// What the state file keeps besides the config: the one-shot, the job for the
/// maintenance boot, and the generation (bumped when the real root may change,
/// so a kept device layer is dropped).
pub const State = struct { gen: u32 = 0, once: []const u8 = "", job: []const u8 = "", update: []const u8 = "", unattended: bool = false, timeout: u32 = 0 };

pub fn parseState(text: []const u8) State {
    var st: State = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        const k = l[0..eq];
        const v = std.mem.trim(u8, l[eq + 1 ..], " \t\r");
        if (std.mem.eql(u8, k, "gen")) st.gen = std.fmt.parseInt(u32, v, 10) catch 0;
        if (std.mem.eql(u8, k, "once")) st.once = v;
        if (std.mem.eql(u8, k, "job")) st.job = v;
        if (std.mem.eql(u8, k, "update")) st.update = v;
        if (std.mem.eql(u8, k, "unattended")) st.unattended = std.mem.eql(u8, v, "yes");
        if (std.mem.eql(u8, k, "timeout")) st.timeout = std.fmt.parseInt(u32, v, 10) catch 0;
    }
    return st;
}

pub fn renderState(arena: Allocator, cfg: Config, st: State) Allocator.Error![]u8 {
    var buf: std.Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    w.print(
        \\# Written by dkfreeze from /etc/dkfreeze.toml; read by the initramfs hook (a shell). Use dkfreeze(1), not an editor.
        \\mode={s}
        \\profile={s}
        \\upper={t}
        \\size={s}
        \\device={s}
        \\keep={s}
        \\freeze_mounts={s}
        \\gen={d}
        \\
    , .{ if (cfg.enabled) "on" else "off", cfg.profile, cfg.upper, cfg.size, cfg.device, if (cfg.keep) "yes" else "no", if (cfg.freeze_mounts) "yes" else "no", st.gen }) catch return error.OutOfMemory;
    w.writeAll("persist=") catch return error.OutOfMemory;
    for (cfg.persist, 0..) |p, i| w.print("{s}{s}", .{ if (i == 0) "" else " ", p }) catch return error.OutOfMemory;
    w.writeAll("\n") catch return error.OutOfMemory;
    if (st.once.len != 0) w.print("once={s}\n", .{st.once}) catch return error.OutOfMemory;
    if (st.job.len != 0) w.print("job={s}\n", .{st.job}) catch return error.OutOfMemory;
    if (st.job.len != 0 and st.update.len != 0) w.print("update={s}\n", .{st.update}) catch return error.OutOfMemory;
    if (st.job.len != 0) w.print("unattended={s}\ntimeout={d}\n", .{ if (st.unattended) "yes" else "no", st.timeout }) catch return error.OutOfMemory;
    return buf.written();
}

const testing = std.testing;

test "paths: accepted and refused" {
    try testing.expectEqualStrings("/home", try validatePath("/home"));
    try testing.expectEqualStrings("/var/log", try validatePath("/var/log/"));
    for ([_][]const u8{ "", "/", "//", "home", "/proc", "/proc/1", "/sys", "/dev/shm", "/run", "/run/user", "/a/../b", "/..", "/a/.", "/a//b", "/a b", "/a\tb", "/a\"b", "/a\\b" }) |bad| {
        try testing.expectError(error.Invalid, validatePath(bad));
    }
    try testing.expectEqualStrings("/runner", try validatePath("/runner"));
    try testing.expectEqualStrings("/var/run/x", try validatePath("/var/run/x"));
}

test "sizes, devices, times" {
    for ([_][]const u8{ "50%", "100%", "512m", "2G", "1024k", "4096" }) |s| try testing.expect(validateSize(s));
    for ([_][]const u8{ "", "%", "0", "0%", "101%", "m", "1x", "-5m", "5 m", "1.5g" }) |s| try testing.expect(!validateSize(s));
    for ([_][]const u8{ "LABEL=dkfreeze", "UUID=1234-ABCD", "/dev/sdb2", "PARTLABEL=x" }) |d| try testing.expect(validateDevice(d));
    for ([_][]const u8{ "", "sdb", "LABEL=", "/dev/", "/dev/../etc", "LABEL=a b", "LABEL=$x", "/dev/sd\"b" }) |d| try testing.expect(!validateDevice(d));
    try testing.expect(validateTime("03:30") and validateTime("23:59") and validateTime("00:00"));
    for ([_][]const u8{ "", "3:30", "24:00", "12:60", "12-30", "ab:cd" }) |t| try testing.expect(!validateTime(t));
}

test "config round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: []const u8 = "";
    const cfg: Config = .{ .enabled = true, .profile = "lab", .upper = .device, .size = "1g", .device = "LABEL=dkf", .keep = true, .persist = &.{ "/var/log", "/data", "/srv/x" }, .maintenance_at = "03:30" };
    const text = try render(a, cfg);
    const back = try parse(a, text, &diag);
    try testing.expect(back.enabled and back.keep and back.upper == .device);
    try testing.expectEqualStrings("lab", back.profile);
    try testing.expectEqualStrings("LABEL=dkf", back.device);
    try testing.expectEqualStrings("03:30", back.maintenance_at);
    try testing.expectEqual(@as(usize, 3), back.persist.len);
    try testing.expectEqualStrings("/srv/x", back.persist[2]);
    try testing.expect(edited(back));
    try testing.expect(!edited(.{ .profile = "protect" }));
}

test "config errors name the line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: []const u8 = "";
    const bad = [_]struct { text: []const u8, want: []const u8 }{
        .{ .text = "enabled = yes\n", .want = "line 1" },
        .{ .text = "# c\nprofile = \"nope\"\n", .want = "line 2: unknown profile" },
        .{ .text = "persist = [\"/proc\"]\n", .want = "not an acceptable" },
        .{ .text = "persist = [\"/a/../b\"]\n", .want = "not an acceptable" },
        .{ .text = "persist = [\"rel\"]\n", .want = "not an acceptable" },
        .{ .text = "persist = \"/home\"\n", .want = "list of strings" },
        .{ .text = "size = \"lots\"\n", .want = "bad size" },
        .{ .text = "upper = \"ram\"\n", .want = "tmpfs" },
        .{ .text = "colour = \"red\"\n", .want = "unknown key" },
        .{ .text = "garbage\n", .want = "expected key" },
        .{ .text = "device = \"sdb\"\n", .want = "bad device" },
        .{ .text = "maintenance_at = \"25:00\"\n", .want = "HH:MM" },
    };
    for (bad) |b| {
        try testing.expectError(error.Invalid, parse(a, b.text, &diag));
        try testing.expect(std.mem.indexOf(u8, diag, b.want) != null);
    }
    // comments and an absent persist take the profile's preset
    const ok = try parse(a, "# hi\nprofile = \"public\"  # none\nenabled = true # on\n", &diag);
    try testing.expect(ok.enabled and ok.persist.len == 0);
}

test "freeze_mounts: default, parse, render, state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: []const u8 = "";
    try testing.expect((Config{}).freeze_mounts);
    const off = try parse(a, "freeze_mounts = false\n", &diag);
    try testing.expect(!off.freeze_mounts);
    try testing.expect((try parse(a, "freeze_mounts = true # default\n", &diag)).freeze_mounts);
    try testing.expectError(error.Invalid, parse(a, "freeze_mounts = \"no\"\n", &diag));
    const back = try parse(a, try render(a, off), &diag);
    try testing.expect(!back.freeze_mounts);
    try testing.expect(std.mem.indexOf(u8, try renderState(a, off, .{}), "\nfreeze_mounts=no\n") != null);
    try testing.expect(std.mem.indexOf(u8, try renderState(a, .{}, .{}), "\nfreeze_mounts=yes\n") != null);
}

test "durations" {
    try testing.expectEqual(@as(?u32, 7200), durationSeconds("2h"));
    try testing.expectEqual(@as(?u32, 5400), durationSeconds("90m"));
    try testing.expectEqual(@as(?u32, 172800), durationSeconds("48h"));
    for ([_][]const u8{ "", "h", "0m", "49h", "2", "2d", "-1h", "1.5h", "99999999999h" }) |d| try testing.expectEqual(@as(?u32, null), durationSeconds(d));
}

test "update presets and commands" {
    try testing.expect(validateUpdateName("auto") and validateUpdateName("custom") and validateUpdateName("apt") and validateUpdateName("fenriros"));
    try testing.expect(!validateUpdateName("yum") and !validateUpdateName(""));
    try testing.expect(validateCommand("my-updater --all && reboot-check"));
    try testing.expect(!validateCommand("") and !validateCommand("a\nb") and !validateCommand("echo \"x\"") and !validateCommand("a\\b"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: []const u8 = "";
    const c = try parse(arena.allocator(), "update = \"custom\"\nupdate_command = \"my-updater --all\"\n", &diag);
    try testing.expectEqualStrings("my-updater --all", c.update_command);
    try testing.expectError(error.Invalid, parse(arena.allocator(), "update = \"yum\"\n", &diag));
}

test "state file: written for dash, read back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try renderState(a, .{ .enabled = true, .persist = &.{ "/home", "/var/log" } }, .{ .gen = 4, .once = "maintenance", .job = "upgrade" });
    try testing.expect(std.mem.indexOf(u8, text, "\nmode=on\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\npersist=/home /var/log\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nonce=maintenance\n") != null);
    const st = parseState(text);
    try testing.expectEqual(@as(u32, 4), st.gen);
    try testing.expectEqualStrings("maintenance", st.once);
    try testing.expectEqualStrings("upgrade", st.job);
    const off = try renderState(a, .{}, .{});
    try testing.expect(std.mem.indexOf(u8, off, "\nmode=off\n") != null and std.mem.indexOf(u8, off, "once=") == null);
}
