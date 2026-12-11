const std = @import("std");
const runner_mod = @import("runner.zig");

const Raw = struct {
    path: []const u8,
    type: []const u8,
    fstype: ?[]const u8 = null,
    label: ?[]const u8 = null,
    children: []Raw = &.{},
};

const Lsblk = struct {
    blockdevices: []Raw,
};

const mount_point = "/mnt/gram-verify-esp";
const root_mount_point = "/mnt/gram-verify-root";
// The composefs backend keeps UKIs one level below EFI/Linux so systemd-boot
// shows only the BLS entries in its menu. Gram must check that directory, not
// the parent, which holds only the `bootc` subdirectory.
const uki_dir = mount_point ++ "/EFI/Linux/bootc";
const loader_dir = mount_point ++ "/EFI/BOOT";
const composefs_karg = "composefs=";
const composefs_digest_karg = "composefs.digest=";
const composefs_images_dir = "/composefs/images";
const mismatch_prefix = "composefs digest mismatch: embedded=";
const uki_cmdline_prefix = "gram-verify: uki-cmdline=";
const max_section_bytes = 16 * 1024;

fn report(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    std.debug.print("{s}", .{line});
    const console = std.Io.Dir.openFileAbsolute(io, "/dev/console", .{ .mode = .write_only }) catch return;
    defer console.close(io);
    console.writeStreamingAll(io, line) catch return;
}

fn diag(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    report(io, "verify: " ++ fmt, args);
}

pub const ComposefsDigests = struct {
    /// Kernel cmdline from the signed UKI, carrying composefs=<digest>.
    embedded_cmdline: []const u8,
    /// Digest recomputed from the installed EROFS metadata (v1 by default).
    computed: []const u8,
    /// Second digest for EROFS v2; fixtures and v1-only callers leave it unset.
    computed_v2: ?[]const u8 = null,
};

/// Parse the `composefs=<digest>` kernel argument out of a cmdline string.
/// Works on a plain cmdline and on raw UKI bytes, where the argument lives in
/// the plain-text .cmdline section. The first non-empty value wins.
pub fn parseComposefsDigest(cmdline: []const u8) ?[]const u8 {
    var rest = cmdline;
    while (std.mem.indexOf(u8, rest, composefs_karg)) |at| {
        const tail = rest[at + composefs_karg.len ..];
        const end = std.mem.indexOfAny(u8, tail, " \t\r\n\x00") orelse tail.len;
        if (end != 0) return tail[0..end];
        rest = tail;
    }
    return null;
}

/// Strip a leading `?` marker or a `v1-sha512-12:` style digest label.
fn normalizedDigest(value: []const u8) []const u8 {
    const unmarked = std.mem.trimStart(u8, value, "?");
    if (std.mem.indexOfScalar(u8, unmarked, ':')) |colon| {
        const prefix = unmarked[0..colon];
        if (prefix.len != 0 and prefix[0] == 'v' and std.mem.indexOf(u8, prefix, "-sha512-") != null) {
            return unmarked[colon + 1 ..];
        }
    }
    return unmarked;
}

/// Raw UKI bytes can have binary junk before the argument, so search inside each token.
fn composefsValue(token: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, token, composefs_digest_karg)) |at| return token[at + composefs_digest_karg.len ..];
    if (std.mem.indexOf(u8, token, composefs_karg)) |at| return token[at + composefs_karg.len ..];
    return null;
}

/// Accept any embedded composefs value matching either computed digest. The
/// first embedded value is returned for the mismatch diagnostic.
fn composefsDigestMatches(cmdline: []const u8, v1: []const u8, v2: []const u8, first_value: ?*[]const u8) bool {
    var it = std.mem.tokenizeAny(u8, cmdline, " \t\r\n\x00");
    while (it.next()) |raw| {
        const value = composefsValue(raw) orelse continue;
        const embedded = normalizedDigest(value);
        if (first_value) |out| {
            if (out.*.len == 0) out.* = embedded;
        }
        if (std.mem.eql(u8, embedded, v1) or std.mem.eql(u8, embedded, v2)) return true;
    }
    return false;
}

/// Fail with both values when the digest embedded in the signed UKI differs
/// from the digest computed from the installed EROFS metadata. The recorded
/// detail lets the operator see why Gram refuses to report success.
pub fn checkComposefsDigest(r: *runner_mod.Runner, embedded: []const u8, computed: []const u8) !void {
    if (std.mem.eql(u8, embedded, computed)) return;
    diag(r.io, "composefs digest mismatch: embedded={s} computed={s}", .{ embedded, computed });
    const detail = try std.fmt.allocPrint(r.allocator, "{s}{s} computed={s}\n", .{
        mismatch_prefix, embedded, computed,
    });
    defer r.allocator.free(detail);
    try r.record(detail);
    return error.ComposefsDigestMismatch;
}

/// Parse the embedded cmdline and check any composefs digest against the
/// digests computed from the installed EROFS metadata.
pub fn verifyComposefs(r: *runner_mod.Runner, digests: ComposefsDigests) !void {
    const v1 = digests.computed;
    const v2 = digests.computed_v2 orelse v1;
    var embedded: []const u8 = "";
    if (composefsDigestMatches(digests.embedded_cmdline, v1, v2, &embedded)) return;
    if (embedded.len == 0) return error.ComposefsDigestMissing;
    diag(r.io, "composefs digest mismatch: embedded={s} computed={s} computed_v2={s}", .{ embedded, v1, v2 });
    const detail = try std.fmt.allocPrint(r.allocator, "{s}{s} computed={s} computed_v2={s}\n", .{
        mismatch_prefix, embedded, v1, v2,
    });
    defer r.allocator.free(detail);
    try r.record(detail);
    return error.ComposefsDigestMismatch;
}

fn hasEfiFile(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return false) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".efi") or std.mem.endsWith(u8, entry.name, ".EFI")) return true;
    }
    return false;
}

fn firstEfiName(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return null) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".efi") or std.mem.endsWith(u8, entry.name, ".EFI")) {
            return try allocator.dupe(u8, entry.name);
        }
    }
    return null;
}

const PeSection = struct {
    offset: u32,
    size: u32,
};

/// Look up an 8-byte PE section name in a section table. `table` starts at the
/// first 40-byte section header, after the PE signature and COFF header.
fn findSection(table: []const u8, count: u16, name: []const u8) ?PeSection {
    if (table.len < @as(usize, count) * 40) return null;
    var wanted: [8]u8 = .{0} ** 8;
    @memcpy(wanted[0..name.len], name);
    for (0..count) |i| {
        const entry = table[i * 40 ..][0..40];
        if (!std.mem.eql(u8, entry[0..8], &wanted)) continue;
        return .{
            .offset = std.mem.readInt(u32, entry[20..24], .little),
            .size = std.mem.readInt(u32, entry[16..20], .little),
        };
    }
    return null;
}

/// Read one named section of a signed UKI. Only the PE headers and that one
/// section are read; the rest of the UKI is left untouched.
pub fn readUkiSection(allocator: std.mem.Allocator, io: std.Io, path: []const u8, section_name: []const u8) ![]u8 {
    if (section_name.len == 0 or section_name.len > 8) return error.InvalidSectionName;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var dos: [64]u8 = undefined;
    if (try file.readPositionalAll(io, &dos, 0) != dos.len) return error.InvalidUki;
    if (dos[0] != 'M' or dos[1] != 'Z') return error.InvalidUki;
    const pe_at = std.mem.readInt(u32, dos[0x3c..][0..4], .little);

    var pe: [24]u8 = undefined;
    if (try file.readPositionalAll(io, &pe, pe_at) != pe.len) return error.InvalidUki;
    if (!std.mem.eql(u8, pe[0..4], "PE\x00\x00")) return error.InvalidUki;
    const count = std.mem.readInt(u16, pe[6..8], .little);
    if (count == 0 or count > 96) return error.InvalidUki;

    const table_len = @as(usize, count) * 40;
    const table = try allocator.alloc(u8, table_len);
    defer allocator.free(table);
    if (try file.readPositionalAll(io, table, @as(u64, pe_at) + 24) != table_len) return error.InvalidUki;
    const section = findSection(table, count, section_name) orelse return error.MissingUkiSection;
    if (section.size == 0 or section.size > max_section_bytes) return error.InvalidUki;

    const raw = try allocator.alloc(u8, section.size);
    defer allocator.free(raw);
    if (try file.readPositionalAll(io, raw, section.offset) != raw.len) return error.InvalidUki;
    const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
    const text = std.mem.trim(u8, raw[0..end], " \t\r\n");
    if (text.len == 0) return error.MissingUkiSection;
    return allocator.dupe(u8, text);
}

fn readUkiCmdline(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    return readUkiSection(allocator, io, path, ".cmdline") catch |err| switch (err) {
        error.MissingUkiSection => error.MissingUkiCmdline,
        else => err,
    };
}

/// Best-effort diagnostic only. The .efi presence check above is authoritative,
/// so an unreadable .cmdline section loses a log line, not a verified install.
fn reportUkiCmdline(allocator: std.mem.Allocator, io: std.Io, path: []const u8) void {
    const cmdline = readUkiCmdline(allocator, io, path) catch |err| {
        diag(io, "warning: cannot read signed UKI cmdline: {s}; UKI presence already verified", .{@errorName(err)});
        return;
    };
    defer allocator.free(cmdline);
    // A stable prefix lets the CI install log prove which cmdline the
    // installer accepted from the signed UKI before the target reboots.
    report(io, uki_cmdline_prefix ++ "{s}", .{cmdline});
}

const Layout = struct {
    esp: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

fn collectParts(allocator: std.mem.Allocator, raw: Raw, list: *std.ArrayListUnmanaged(Raw)) !void {
    if (std.mem.eql(u8, raw.type, "part")) try list.append(allocator, raw);
    for (raw.children) |child| try collectParts(allocator, child, list);
}

// lsblk prints partitions as direct entries on some util-linux versions and as
// children of the disk on others. Both shapes must describe the installed disk.
fn onDisk(path: []const u8, disk: []const u8) bool {
    if (!std.mem.startsWith(u8, path, disk)) return false;
    if (path.len == disk.len) return false;
    const next = path[disk.len];
    return std.ascii.isDigit(next) or next == 'p';
}

fn scanLayout(parts: []const Raw, disk: []const u8) Layout {
    var layout: Layout = .{};
    for (parts) |part| {
        if (!std.mem.eql(u8, part.type, "part")) continue;
        if (!onDisk(part.path, disk)) continue;
        const fs = part.fstype orelse "";
        if (layout.esp == null and std.mem.eql(u8, fs, "vfat")) layout.esp = part.path;
        if (layout.root == null and (std.mem.eql(u8, fs, "btrfs") or std.mem.eql(u8, fs, "xfs") or std.mem.eql(u8, fs, "ext4"))) layout.root = part.path;
    }
    return layout;
}

fn shown(value: ?[]const u8) []const u8 {
    return value orelse "none";
}

/// Check that an embedded composefs digest names an EROFS image under the
/// installed root, which the caller mounts read-only. A token must be exactly
/// 128 hex characters before it can become a path component.
fn verifyComposefsImages(allocator: std.mem.Allocator, io: std.Io, cmdline: []const u8, root: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, cmdline, " \t\r\n\x00");
    var first_digest: ?[]const u8 = null;
    while (it.next()) |raw| {
        const value = composefsValue(raw) orelse continue;
        const digest = normalizedDigest(value);
        if (digest.len != 128) continue;
        var hex = true;
        for (digest) |c| {
            if (!std.ascii.isHex(c)) {
                hex = false;
                break;
            }
        }
        if (!hex) continue;
        if (first_digest == null) first_digest = digest;
        const path = try std.fmt.allocPrint(allocator, "{s}{s}/{s}", .{ root, composefs_images_dir, digest });
        defer allocator.free(path);
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
        file.close(io);
        diag(io, "composefs image present: {s}", .{path});
        return;
    }
    if (first_digest) |digest| {
        diag(io, "no composefs EROFS image at {s}{s}/{s}", .{ root, composefs_images_dir, digest });
    } else {
        diag(io, "no 128-hex composefs digest in signed UKI cmdline", .{});
    }
    return error.ComposefsImageMissing;
}

pub fn verify(allocator: std.mem.Allocator, r: *runner_mod.Runner, disk: []const u8, require_uki: bool, check_composefs: bool) !void {
    return verifyWithComposefs(allocator, r, disk, require_uki, check_composefs, null);
}

/// Presence checks plus an optional composefs digest check. Production plans
/// set `check_composefs`; pure tests can pass precomputed digests instead.
/// Profiles without a UKI keep the presence-only checks.
pub fn verifyWithComposefs(
    allocator: std.mem.Allocator,
    r: *runner_mod.Runner,
    disk: []const u8,
    require_uki: bool,
    check_composefs: bool,
    composefs: ?ComposefsDigests,
) !void {
    if (r.dry_run) return;
    diag(r.io, "entry disk={s} require_uki={}", .{ disk, require_uki });
    // Query all block devices, as execute.findState does. Passing a device to
    // lsblk can yield no rows after bootc unmounts the target filesystems.
    const text = r.output(&.{ "lsblk", "-J", "-o", "PATH,TYPE,FSTYPE,LABEL" }) catch |err| {
        diag(r.io, "lsblk failed: {s}", .{@errorName(err)});
        return err;
    };
    defer allocator.free(text);
    diag(r.io, "lsblk bytes={d}", .{text.len});
    if (text.len == 0) {
        diag(r.io, "lsblk returned no data", .{});
        return error.InstalledLayoutMissing;
    }
    const parsed = std.json.parseFromSlice(Lsblk, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        diag(r.io, "lsblk JSON parse failed: {s}", .{@errorName(err)});
        return err;
    };
    defer parsed.deinit();

    var parts: std.ArrayListUnmanaged(Raw) = .empty;
    defer parts.deinit(allocator);
    for (parsed.value.blockdevices) |raw| try collectParts(allocator, raw, &parts);
    diag(r.io, "parsed devices={d} partitions={d}", .{ parsed.value.blockdevices.len, parts.items.len });

    const layout = scanLayout(parts.items, disk);
    diag(r.io, "layout esp={s} root={s}", .{ shown(layout.esp), shown(layout.root) });
    if (layout.esp == null) {
        diag(r.io, "no vfat ESP partition on {s}", .{disk});
        return error.InstalledLayoutMissing;
    }
    if (layout.root == null) {
        diag(r.io, "no btrfs/xfs/ext4 root partition on {s}", .{disk});
        return error.InstalledLayoutMissing;
    }

    try std.Io.Dir.cwd().createDirPath(r.io, mount_point);
    defer std.Io.Dir.cwd().deleteDir(r.io, mount_point) catch {};
    r.run(&.{ "mount", "-o", "ro", layout.esp.?, mount_point }) catch |err| {
        diag(r.io, "cannot mount ESP {s} at {s}: {s}", .{ layout.esp.?, mount_point, @errorName(err) });
        return err;
    };
    defer r.run(&.{ "umount", mount_point }) catch {};

    if (require_uki and !hasEfiFile(r.io, uki_dir)) {
        diag(r.io, "no .efi UKI in {s}", .{uki_dir});
        return error.MissingUki;
    }
    if (!hasEfiFile(r.io, loader_dir)) {
        diag(r.io, "no .efi systemd-boot loader in {s}", .{loader_dir});
        return error.MissingBootLoader;
    }

    if (require_uki) {
        const uki_name = (try firstEfiName(allocator, r.io, uki_dir)) orelse return error.MissingUki;
        defer allocator.free(uki_name);
        const uki_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ uki_dir, uki_name });
        defer allocator.free(uki_path);
        reportUkiCmdline(allocator, r.io, uki_path);
        if (composefs) |digests| {
            try verifyComposefs(r, digests);
        } else if (check_composefs) {
            try std.Io.Dir.cwd().createDirPath(r.io, root_mount_point);
            defer std.Io.Dir.cwd().deleteDir(r.io, root_mount_point) catch {};
            r.run(&.{ "mount", "-o", "ro", layout.root.?, root_mount_point }) catch |err| {
                diag(r.io, "cannot mount root {s} at {s}: {s}", .{ layout.root.?, root_mount_point, @errorName(err) });
                return err;
            };
            defer r.run(&.{ "umount", root_mount_point }) catch {};
            var from_raw = false;
            const cmdline = readUkiCmdline(allocator, r.io, uki_path) catch |err| blk: {
                if (err != error.MissingUkiCmdline) return err;
                diag(r.io, "signed UKI cmdline absent; trying raw UKI", .{});
                from_raw = true;
                break :blk std.Io.Dir.cwd().readFileAlloc(r.io, uki_path, allocator, .unlimited) catch |raw_err| {
                    diag(r.io, "cannot read raw UKI for composefs check: {s}", .{@errorName(raw_err)});
                    return raw_err;
                };
            };
            defer allocator.free(cmdline);
            diag(r.io, "composefs cmdline source: {s}", .{if (from_raw) "raw UKI" else "PE .cmdline section"});
            try verifyComposefsImages(allocator, r.io, cmdline, root_mount_point);
        }
    }
    diag(r.io, "checks passed", .{});
}

fn tempEspPath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir, suffix: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, suffix });
}

test "bootc composefs UKI is under EFI/Linux/bootc, not directly in EFI/Linux" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    try tmp.dir.createDirPath(io, "EFI/Linux/bootc");
    try tmp.dir.writeFile(io, .{ .sub_path = "EFI/Linux/bootc/4f2a.efi", .data = "signed uki" });
    try tmp.dir.createDirPath(io, "EFI/BOOT");
    try tmp.dir.writeFile(io, .{ .sub_path = "EFI/BOOT/BOOTX64.EFI", .data = "loader" });

    const efi_linux = try tempEspPath(allocator, &tmp, "EFI/Linux");
    defer allocator.free(efi_linux);
    const uki = try tempEspPath(allocator, &tmp, "EFI/Linux/bootc");
    defer allocator.free(uki);
    const loader = try tempEspPath(allocator, &tmp, "EFI/BOOT");
    defer allocator.free(loader);

    try std.testing.expect(!hasEfiFile(io, efi_linux));
    try std.testing.expect(hasEfiFile(io, uki));
    try std.testing.expect(hasEfiFile(io, loader));
}

test "an empty bootc directory still fails both EFI checks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    try tmp.dir.createDirPath(io, "EFI/Linux/bootc");
    try tmp.dir.writeFile(io, .{ .sub_path = "EFI/Linux/bootc/notes.txt", .data = "not a UKI" });
    try tmp.dir.createDirPath(io, "EFI/BOOT");
    try tmp.dir.writeFile(io, .{ .sub_path = "EFI/BOOT/loader.conf", .data = "not a loader" });

    const uki = try tempEspPath(allocator, &tmp, "EFI/Linux/bootc");
    defer allocator.free(uki);
    const loader = try tempEspPath(allocator, &tmp, "EFI/BOOT");
    defer allocator.free(loader);

    try std.testing.expect(!hasEfiFile(io, uki));
    try std.testing.expect(!hasEfiFile(io, loader));
}

test "installed Mjolnir disk layout classifies the vfat ESP and ext4 root" {
    const text =
        \\{"blockdevices":[
        \\{"path":"/dev/vda","type":"disk","fstype":null,"label":null},
        \\{"path":"/dev/vda1","type":"part","fstype":null,"label":null},
        \\{"path":"/dev/vda2","type":"part","fstype":"vfat","label":"EFI-SYSTEM"},
        \\{"path":"/dev/vda3","type":"part","fstype":"ext4","label":"root"}
        \\]}
    ;
    const parsed = try std.json.parseFromSlice(Lsblk, std.testing.allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    const layout = scanLayout(parsed.value.blockdevices, "/dev/vda");
    try std.testing.expectEqualStrings("/dev/vda2", layout.esp.?);
    try std.testing.expectEqualStrings("/dev/vda3", layout.root.?);
}

test "nested lsblk children are found and scoped to the selected disk" {
    const text =
        \\{"blockdevices":[
        \\{"path":"/dev/vda","type":"disk","fstype":null,"label":null,"children":[
        \\{"path":"/dev/vda1","type":"part","fstype":null,"label":null},
        \\{"path":"/dev/vda2","type":"part","fstype":"vfat","label":"EFI-SYSTEM"},
        \\{"path":"/dev/vda3","type":"part","fstype":"ext4","label":"root"}
        \\]},
        \\{"path":"/dev/vdb","type":"disk","fstype":null,"label":null,"children":[
        \\{"path":"/dev/vdb1","type":"part","fstype":"vfat","label":"SCRATCH-ESP"}
        \\]}
        \\]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parsed = try std.json.parseFromSlice(Lsblk, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    var parts: std.ArrayListUnmanaged(Raw) = .empty;
    defer parts.deinit(allocator);
    for (parsed.value.blockdevices) |raw| try collectParts(allocator, raw, &parts);
    try std.testing.expectEqual(@as(usize, 4), parts.items.len);
    const layout = scanLayout(parts.items, "/dev/vda");
    try std.testing.expectEqualStrings("/dev/vda2", layout.esp.?);
    try std.testing.expectEqualStrings("/dev/vda3", layout.root.?);
}

test "parse composefs digest from a cmdline" {
    const cmdline = "console=ttyS0 composefs=abc123def456 quiet systemd.volatile=yes";
    try std.testing.expectEqualStrings("abc123def456", parseComposefsDigest(cmdline).?);
    try std.testing.expect(parseComposefsDigest("console=ttyS0 quiet") == null);
}

test "mismatched composefs digest fails with both values" {
    const embedded_cmdline =
        "console=ttyS0 composefs=1111111111111111111111111111111111111111111111111111111111111111 quiet";
    const computed = "2222222222222222222222222222222222222222222222222222222222222222";

    var r = runner_mod.Runner.init(std.testing.allocator, std.testing.io, false);
    defer r.deinit();

    try std.testing.expectError(error.ComposefsDigestMismatch, verifyComposefs(&r, .{
        .embedded_cmdline = embedded_cmdline,
        .computed = computed,
    }));
    try std.testing.expect(std.mem.indexOf(u8, r.log.items, "1111111111111111111111111111111111111111111111111111111111111111") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.log.items, computed) != null);
    try std.testing.expectError(error.ComposefsDigestMissing, verifyComposefs(&r, .{
        .embedded_cmdline = "console=ttyS0 quiet",
        .computed = computed,
    }));
}

test "matching composefs digest passes verification" {
    const digest = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const embedded_cmdline = std.fmt.comptimePrint("console=ttyS0 composefs={s} quiet", .{digest});

    var r = runner_mod.Runner.init(std.testing.allocator, std.testing.io, false);
    defer r.deinit();

    try verifyComposefs(&r, .{ .embedded_cmdline = embedded_cmdline, .computed = digest });
    try std.testing.expectEqual(@as(usize, 0), r.log.items.len);
}

fn checkFixtureDigests(cmdline: []const u8, v1: []const u8, v2: []const u8) !void {
    var r = runner_mod.Runner.init(std.testing.allocator, std.testing.io, false);
    defer r.deinit();
    try verifyComposefs(&r, .{ .embedded_cmdline = cmdline, .computed = v1, .computed_v2 = v2 });
}

test "composefs matcher accepts bare v1 and v2 digests" {
    const v1 = "a" ** 128;
    const v2 = "b" ** 128;
    try checkFixtureDigests(std.fmt.comptimePrint("console=ttyS0 composefs={s} quiet", .{v1}), v1, v2);
    try checkFixtureDigests(std.fmt.comptimePrint("console=ttyS0 composefs={s} quiet", .{v2}), v1, v2);
    try std.testing.expectError(error.ComposefsDigestMissing, checkFixtureDigests("console=ttyS0 quiet", v1, v2));
}

test "composefs matcher accepts labelled and ?-marked digests" {
    const v1 = "a" ** 128;
    const v2 = "b" ** 128;
    try checkFixtureDigests(std.fmt.comptimePrint("composefs.digest=v1-sha512-12:{s}", .{v1}), v1, v2);
    try checkFixtureDigests(std.fmt.comptimePrint("?composefs={s}", .{v2}), v1, v2);
    try checkFixtureDigests(std.fmt.comptimePrint("composefs=?{s}", .{v2}), v1, v2);
}

test "composefs matcher rejects a mismatched value" {
    const v1 = "a" ** 128;
    const v2 = "b" ** 128;
    try std.testing.expectError(
        error.ComposefsDigestMismatch,
        checkFixtureDigests(std.fmt.comptimePrint("composefs={s}", .{"c" ** 128}), v1, v2),
    );
}

test "embedded composefs digest needs a matching EROFS image" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const digest = "a" ** 128;
    const image = std.fmt.comptimePrint("composefs/images/{s}", .{digest});
    try tmp.dir.createDirPath(io, "composefs/images");
    try tmp.dir.writeFile(io, .{ .sub_path = image, .data = "erofs" });
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer allocator.free(root);

    const cmdline = std.fmt.comptimePrint("console=ttyS0 composefs.digest=v1-sha512-12:{s} quiet", .{digest});
    try verifyComposefsImages(allocator, io, cmdline, root);

    try std.testing.expectError(
        error.ComposefsImageMissing,
        verifyComposefsImages(allocator, io, std.fmt.comptimePrint("composefs={s}", .{"b" ** 128}), root),
    );
    // A 128-character token with a path separator is never a path component.
    try std.testing.expectError(
        error.ComposefsImageMissing,
        verifyComposefsImages(allocator, io, std.fmt.comptimePrint("composefs={s}", .{"a" ** 125 ++ "/.."}), root),
    );
}

test "raw UKI bytes with junk before the composefs argument are accepted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const digest = "a" ** 128;
    const image = std.fmt.comptimePrint("composefs/images/{s}", .{digest});
    try tmp.dir.createDirPath(io, "composefs/images");
    try tmp.dir.writeFile(io, .{ .sub_path = image, .data = "erofs" });
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer allocator.free(root);

    try verifyComposefsImages(allocator, io, "\x7fELF\x02\x01\x01\x00\x00\x99\x03composefs=" ++ digest ++ "\x00junk\x00", root);
    try verifyComposefsImages(allocator, io, "\x01\x02composefs.digest=v1-sha512-12:" ++ digest ++ "\x00", root);
    try checkFixtureDigests("\x99\x03composefs=" ++ digest ++ "\x00", digest, digest);
    try std.testing.expectError(
        error.ComposefsImageMissing,
        verifyComposefsImages(allocator, io, "\x99\x03composefs=" ++ "a" ** 127 ++ "\x00", root),
    );
}

test "PE section lookup matches names exactly and uses raw offsets" {
    var table: [40]u8 = [_]u8{0} ** 40;
    @memcpy(table[0..8], ".cmdlinX");
    std.mem.writeInt(u32, table[16..20], 0x80, .little);
    std.mem.writeInt(u32, table[20..24], 0x1000, .little);
    try std.testing.expect(findSection(&table, 1, ".cmdline") == null);

    @memcpy(table[0..8], ".cmdline");
    const section = findSection(&table, 1, ".cmdline").?;
    try std.testing.expectEqual(@as(u32, 0x1000), section.offset);
    try std.testing.expectEqual(@as(u32, 0x80), section.size);
    @memcpy(table[0..8], ".pcrpkey");
    try std.testing.expect(findSection(&table, 1, ".pcrpkey").?.offset == 0x1000);
}

test "signed UKI sections supply both the cmdline and the PCR public key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var image: [0x1200]u8 = [_]u8{0} ** 0x1200;
    image[0] = 'M';
    image[1] = 'Z';
    std.mem.writeInt(u32, image[0x3c..][0..4], 0x80, .little);
    @memcpy(image[0x80..0x84], "PE\x00\x00");
    std.mem.writeInt(u16, image[0x86..0x88], 2, .little);

    const table = image[0x98..0xe8];
    @memcpy(table[0..8], ".cmdline");
    std.mem.writeInt(u32, table[16..20], 0x20, .little);
    std.mem.writeInt(u32, table[20..24], 0x1000, .little);
    @memcpy(table[40..48], ".pcrpkey");
    std.mem.writeInt(u32, table[56..60], 0x80, .little);
    std.mem.writeInt(u32, table[60..64], 0x1100, .little);

    const cmd = "console=ttyS0 composefs=abc123";
    @memcpy(image[0x1000 .. 0x1000 + cmd.len], cmd);
    image[0x1000 + cmd.len] = 0;
    const pem = "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----";
    @memcpy(image[0x1100 .. 0x1100 + pem.len], pem);
    image[0x1100 + pem.len] = 0;

    try tmp.dir.writeFile(io, .{ .sub_path = "uki.efi", .data = &image });
    const path = try tempEspPath(allocator, &tmp, "uki.efi");
    defer allocator.free(path);

    const cmdline = try readUkiCmdline(allocator, io, path);
    defer allocator.free(cmdline);
    try std.testing.expectEqualStrings(cmd, cmdline);
    try std.testing.expectEqualStrings("abc123", parseComposefsDigest(cmdline).?);

    const public_key = try readUkiSection(allocator, io, path, ".pcrpkey");
    defer allocator.free(public_key);
    try std.testing.expectEqualStrings(pem, public_key);
    try std.testing.expectError(error.MissingUkiSection, readUkiSection(allocator, io, path, ".osrel"));
    try std.testing.expectError(error.InvalidSectionName, readUkiSection(allocator, io, path, ".pcrpkey-extra"));
}

test "a UKI without a .cmdline section does not fail verification" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var image: [0x1000]u8 = [_]u8{0} ** 0x1000;
    image[0] = 'M';
    image[1] = 'Z';
    std.mem.writeInt(u32, image[0x3c..][0..4], 0x80, .little);
    @memcpy(image[0x80..0x84], "PE\x00\x00");
    std.mem.writeInt(u16, image[0x86..0x88], 1, .little);

    const table = image[0x98..0xc0];
    @memcpy(table[0..5], ".text");

    try tmp.dir.writeFile(io, .{ .sub_path = "uki.efi", .data = &image });
    const path = try tempEspPath(allocator, &tmp, "uki.efi");
    defer allocator.free(path);

    try std.testing.expectError(error.MissingUkiCmdline, readUkiCmdline(allocator, io, path));
    // The verification step is best-effort: no error escapes to the installer.
    reportUkiCmdline(allocator, io, path);
}
