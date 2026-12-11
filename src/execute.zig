const std = @import("std");
const plan_mod = @import("plan.zig");
const runner_mod = @import("runner.zig");
const signature_mod = @import("signature.zig");
const verify_mod = @import("verify.zig");

const state_mount = "/mnt/gram-state";
const esp_mount = "/mnt/gram-esp-credentials";
const esp_label = "EFI-SYSTEM";
const credentials_dir = esp_mount ++ "/loader/credentials";
const uki_dir = esp_mount ++ "/EFI/Linux/bootc";
const pcrpkey_file = "/run/gram-pcrpkey.pem";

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

fn collectParts(allocator: std.mem.Allocator, raw: Raw, list: *std.ArrayListUnmanaged(Raw)) !void {
    if (std.mem.eql(u8, raw.type, "part")) try list.append(allocator, raw);
    for (raw.children) |child| try collectParts(allocator, child, list);
}

pub fn writeFile(r: *runner_mod.Runner, path: []const u8, content: []const u8, mode: u32) !void {
    if (r.dry_run) return;
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(r.io, dir);
    }
    const file = try std.Io.Dir.createFileAbsolute(r.io, path, .{});
    defer file.close(r.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(r.io, &buffer);
    try writer.interface.writeAll(content);
    try writer.interface.flush();
    try file.setPermissions(r.io, .fromMode(mode));
}

fn findState(allocator: std.mem.Allocator, r: *runner_mod.Runner, expected: ?[]const u8) !?[]const u8 {
    const text = try r.output(&.{ "lsblk", "-J", "-o", "PATH,TYPE,FSTYPE,LABEL" });
    defer allocator.free(text);
    if (text.len == 0) return null;
    const parsed = try std.json.parseFromSlice(Lsblk, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    var parts: std.ArrayListUnmanaged(Raw) = .empty;
    defer parts.deinit(allocator);
    for (parsed.value.blockdevices) |raw| try collectParts(allocator, raw, &parts);
    for (parts.items) |part| {
        const label = part.label orelse continue;
        if (expected) |want| {
            if (std.mem.eql(u8, label, want)) return @as(?[]const u8, try allocator.dupe(u8, part.path));
        } else if (std.mem.endsWith(u8, label, "State")) {
            return @as(?[]const u8, try allocator.dupe(u8, part.path));
        }
    }
    return null;
}

fn writeToState(
    allocator: std.mem.Allocator,
    r: *runner_mod.Runner,
    rel_path: []const u8,
    content: []const u8,
    mode: u32,
    state_label: ?[]const u8,
    warning: []const u8,
) !void {
    if (r.dry_run) return;
    const dev = (try findState(allocator, r, state_label)) orelse {
        try r.record(try std.fmt.allocPrint(allocator, "warning: {s}\n", .{warning}));
        return;
    };
    defer allocator.free(dev);

    try std.Io.Dir.cwd().createDirPath(r.io, state_mount);
    defer std.Io.Dir.cwd().deleteDir(r.io, state_mount) catch {};
    try r.run(&.{ "mount", "-o", "rw", dev, state_mount });
    defer r.run(&.{ "umount", state_mount }) catch {};

    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ state_mount, rel_path });
    try writeFile(r, path, content, mode);
}

pub fn persistWifi(allocator: std.mem.Allocator, r: *runner_mod.Runner, p: plan_mod.PersistWifi) !void {
    const content = try std.fmt.allocPrint(allocator,
        \\[connection]
        \\id=gram-wifi
        \\type=wifi
        \\autoconnect=true
        \\
        \\[wifi]
        \\mode=infrastructure
        \\ssid={s}
        \\
        \\[wifi-security]
        \\key-mgmt=wpa-psk
        \\psk={s}
        \\
        \\[ipv4]
        \\method=auto
        \\
        \\[ipv6]
        \\method=auto
        \\
    , .{ p.ssid, p.psk });
    try writeToState(allocator, r, "etc/NetworkManager/system-connections/gram-wifi.nmconnection", content, 0o600, p.state_label, "no state partition found, WiFi profile not persisted");
}

pub fn persistMachineId(allocator: std.mem.Allocator, r: *runner_mod.Runner, p: plan_mod.PersistMachineId) !void {
    const content = try std.fmt.allocPrint(allocator, "{s}\n", .{p.machine_id});
    try writeToState(allocator, r, "etc/machine-id", content, 0o444, p.state_label, "no state partition found, machine ID not persisted");
}

fn findEsp(allocator: std.mem.Allocator, r: *runner_mod.Runner, disk: []const u8) !?[]const u8 {
    const text = try r.output(&.{ "lsblk", "-J", "-o", "PATH,TYPE,FSTYPE,LABEL" });
    defer allocator.free(text);
    if (text.len == 0) return null;
    const parsed = try std.json.parseFromSlice(Lsblk, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    var parts: std.ArrayListUnmanaged(Raw) = .empty;
    defer parts.deinit(allocator);
    for (parsed.value.blockdevices) |raw| try collectParts(allocator, raw, &parts);
    for (parts.items) |part| {
        const label = part.label orelse continue;
        if (part.path.len <= disk.len or !std.mem.startsWith(u8, part.path, disk)) continue;
        const next = part.path[disk.len];
        if (!std.ascii.isDigit(next) and next != 'p') continue;
        if (std.mem.eql(u8, label, esp_label)) return try allocator.dupe(u8, part.path);
    }
    return null;
}

fn firstUkiName(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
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

fn encryptArgv(allocator: std.mem.Allocator, name: []const u8, plaintext: []const u8, destination: []const u8) ![]const []const u8 {
    return allocator.dupe([]const u8, &.{
        "systemd-creds",
        "encrypt",
        try std.fmt.allocPrint(allocator, "--name={s}", .{name}),
        "--with-key=tpm2",
        try std.fmt.allocPrint(allocator, "--tpm2-public-key={s}", .{pcrpkey_file}),
        plaintext,
        destination,
    });
}

/// Stage the supplied credentials as TPM2-sealed systemd-stub companion
/// credentials on the installed ESP. Plaintext lives only in /run and is
/// deleted after each encryption. Neither the values nor their plaintext paths
/// are used as log text.
pub fn stageCredentials(allocator: std.mem.Allocator, r: *runner_mod.Runner, p: plan_mod.StageCredentials) !void {
    if (r.dry_run) {
        for (p.values) |value| {
            const plaintext = try std.fmt.allocPrint(allocator, "/run/gram-credential-{s}.plaintext", .{value.name});
            const destination = try std.fmt.allocPrint(allocator, "{s}/{s}.cred", .{ credentials_dir, value.name });
            try r.run(try encryptArgv(allocator, value.name, plaintext, destination));
        }
        return;
    }

    const esp = (try findEsp(allocator, r, p.disk)) orelse return error.EspNotFound;
    defer allocator.free(esp);

    try std.Io.Dir.cwd().createDirPath(r.io, esp_mount);
    defer std.Io.Dir.cwd().deleteDir(r.io, esp_mount) catch {};
    try r.run(&.{ "mount", "-o", "rw", esp, esp_mount });
    defer r.run(&.{ "umount", esp_mount }) catch {};

    try std.Io.Dir.cwd().createDirPath(r.io, credentials_dir);
    const uki_name = (try firstUkiName(allocator, r.io, uki_dir)) orelse return error.MissingUki;
    defer allocator.free(uki_name);
    const uki_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ uki_dir, uki_name });
    const pcrpkey = try verify_mod.readUkiSection(allocator, r.io, uki_path, ".pcrpkey");
    defer allocator.free(pcrpkey);
    try writeFile(r, pcrpkey_file, pcrpkey, 0o600);
    defer std.Io.Dir.cwd().deleteFile(r.io, pcrpkey_file) catch {};

    for (p.values) |value| {
        const plaintext = try std.fmt.allocPrint(allocator, "/run/gram-credential-{s}.plaintext", .{value.name});
        const destination = try std.fmt.allocPrint(allocator, "{s}/{s}.cred", .{ credentials_dir, value.name });
        {
            defer std.Io.Dir.cwd().deleteFile(r.io, plaintext) catch {};
            try writeFile(r, plaintext, value.value, 0o600);
            try r.run(try encryptArgv(allocator, value.name, plaintext, destination));
        }
    }
}

fn note(r: *runner_mod.Runner, text: []const u8) !void {
    try r.record(text);
    try r.record("\n");
}

pub fn wipePartitions(allocator: std.mem.Allocator, r: *runner_mod.Runner, disk: []const u8) !void {
    if (r.dry_run) return;
    const text = try r.output(&.{ "lsblk", "-J", "-o", "PATH,TYPE", disk });
    defer allocator.free(text);
    if (text.len == 0) return;
    const parsed = try std.json.parseFromSlice(Lsblk, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    var parts: std.ArrayListUnmanaged(Raw) = .empty;
    defer parts.deinit(allocator);
    for (parsed.value.blockdevices) |raw| try collectParts(allocator, raw, &parts);
    for (parts.items) |part| {
        try r.run(&.{ "wipefs", "--all", "--force", part.path });
    }
}

fn traceLabel(r: *runner_mod.Runner, print: *const fn ([]const u8) void, buf: []u8, phase: []const u8, label: []const u8) !void {
    const line = std.fmt.bufPrint(buf, "{s} {s}", .{ phase, label }) catch return;
    try note(r, line);
    print(line);
}

pub fn execute(allocator: std.mem.Allocator, r: *runner_mod.Runner, actions: []plan_mod.Action, print: *const fn ([]const u8) void) !void {
    var trace_buf: [256]u8 = undefined;
    for (actions) |action| {
        switch (action) {
            .command => |cmd| {
                if (cmd.trace) try traceLabel(r, print, &trace_buf, "begin", cmd.label);
                try note(r, cmd.label);
                print(cmd.label);
                const outcome = if (cmd.stdin) |input|
                    r.runStdin(input, cmd.argv)
                else
                    r.run(cmd.argv);
                outcome catch |err| {
                    if (cmd.trace) try traceLabel(r, print, &trace_buf, "end", cmd.label);
                    if (!cmd.allow_fail) return err;
                    print("step failed, continuing");
                    continue;
                };
                if (cmd.trace) try traceLabel(r, print, &trace_buf, "end", cmd.label);
            },
            .write_file => |wf| {
                try note(r, wf.label);
                print(wf.label);
                try writeFile(r, wf.path, wf.content, wf.mode);
            },
            .persist_wifi => |pw| {
                try note(r, pw.label);
                print(pw.label);
                try persistWifi(allocator, r, pw);
            },
            .persist_machine_id => |pm| {
                try note(r, pm.label);
                print(pm.label);
                try persistMachineId(allocator, r, pm);
            },
            .stage_credentials => |sc| {
                try note(r, sc.label);
                print(sc.label);
                for (sc.values) |value| {
                    try r.record(try std.fmt.allocPrint(allocator, "mjolnir credential: {s}\n", .{value.name}));
                }
                try stageCredentials(allocator, r, sc);
            },
            .verify_signature => |sig| {
                try note(r, "verify image signature");
                print("verify image signature");
                try signature_mod.verify(allocator, r, sig);
            },
            .wipe_partitions => |wp| {
                try note(r, wp.label);
                print(wp.label);
                try wipePartitions(allocator, r, wp.disk);
            },
            .verify => |v| {
                try note(r, v.label);
                print(v.label);
                try verify_mod.verify(allocator, r, v.disk, v.require_uki, v.check_composefs);
            },
        }
    }
}

pub fn printStdout(line: []const u8) void {
    std.debug.print("{s}\n", .{line});
    const io = std.Options.debug_io;
    const console = std.Io.Dir.openFileAbsolute(io, "/dev/console", .{ .mode = .write_only }) catch return;
    defer console.close(io);
    console.writeStreamingAll(io, line) catch return;
    console.writeStreamingAll(io, "\n") catch return;
}
