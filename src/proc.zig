// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

//! Reads information about the current process from procfs: the paths of the /proc/self files the injector uses,
//! and the environment variables in /proc/self/environ, which are read without depending on libc.

const builtin = @import("builtin");
const std = @import("std");

const print = @import("print.zig");
const types = @import("types.zig");
const options = @import("config_generated.zig");

const testing = std.testing;

/// Paths of the procfs files the injector reads about the current process.
pub const proc_self_auxv_path = "/proc/self/auxv";
pub const proc_self_cmdline_path = "/proc/self/cmdline";
pub const proc_self_environ_path = "/proc/self/environ";
pub const proc_self_exe_path = "/proc/self/exe";
pub const proc_self_maps_path = "/proc/self/maps";

const otel_injector_log_level_env_var_name = options.log_level.env_name.?;
pub const otel_injector_disabled_env_var_name = options.disabled.env_name.?;

const max_getenv_entry_length = 8192;
const max_getenv_buffer_len = max_getenv_entry_length * 2;

pub const LogLevel = @import("config_option.zig").LogLevel;

/// Values read from /proc/self/environ before the configuration, needed early by every module (logging, disabling).
pub const ProcSelfEnvironValues = struct {
    log_level: LogLevel = options.log_level.default_value,
    pid: u32 = 0,
    otel_injector_disabled: bool = options.disabled.default_value,
};

var proc_self_environ_values: ProcSelfEnvironValues = .{};

pub fn resetProcSelfEnvironValues() void {
    proc_self_environ_values = .{};
}

pub fn getPid() u32 {
    return proc_self_environ_values.pid;
}

pub fn setPid(pid: u32) void {
    proc_self_environ_values.pid = pid;
}

pub fn getLogLevel() LogLevel {
    return proc_self_environ_values.log_level;
}

pub fn setLogLevel(log_level: LogLevel) void {
    proc_self_environ_values.log_level = log_level;
}

pub fn getOtelInjectorDisabled() bool {
    return proc_self_environ_values.otel_injector_disabled;
}

pub fn setOtelInjectorDisabled(otel_injector_disabled: bool) void {
    proc_self_environ_values.otel_injector_disabled = otel_injector_disabled;
}

/// Function type for reading environment variables, abstracting over reading from
/// /proc/self/environ (production) vs std.c.environ (tests).
pub const GetenvFn = *const fn (io: std.Io, allocator: std.mem.Allocator, name: []const u8) ?[]u8;

/// Looks up an environment variable by reading /proc/self/environ directly,
/// without depending on libc.
/// Returns an allocated copy of the value, or null if not found or on error.
/// Errors are treated the same as a missing variable: if /proc/self/environ is
/// unreadable, callers that rely on this function (e.g. for OTEL_INJECTOR_CONFIG_FILE)
/// will silently fall back to their defaults. This is intentional — initFromProcSelfEnviron
/// runs earlier and will have already surfaced any read failure at a higher log level.
/// The caller is responsible for freeing the returned slice.
pub fn getenv(io: std.Io, allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    return getenvFromFile(io, allocator, proc_self_environ_path, name) catch null;
}

fn getenvFromFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8, name: []const u8) !?[]u8 {
    var environ_file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer environ_file.close(io);
    var buf: [max_getenv_buffer_len]u8 = undefined;
    var reader = environ_file.readerStreaming(io, &buf);
    while (takeSentinelOrDiscardOverlyLongLine(&reader)) |environ_entry| {
        if (matchEntry(environ_entry, name)) |value| {
            return try allocator.dupe(u8, value);
        }
    } else |err| switch (err) {
        error.EndOfStream => {
            var last_buf: [max_getenv_entry_length]u8 = undefined;
            const chars = reader.interface.readSliceShort(&last_buf) catch return null;
            if (matchEntry(last_buf[0..chars], name)) |value| {
                return try allocator.dupe(u8, value);
            }
        },
        else => return err,
    }
    return null;
}

fn matchEntry(entry: []const u8, name: []const u8) ?[]const u8 {
    if (entry.len <= name.len) return null;
    if (!std.mem.startsWith(u8, entry, name)) return null;
    if (entry[name.len] != '=') return null;
    return entry[name.len + 1 ..];
}

/// Initializes a few selected configuration settings (injector disabled, log level) based on environment variables
/// (OTEL_INJECTOR_DISABLED, OTEL_INJECTOR_LOG_LEVEL), by reading /proc/self/environ directly. This runs before
/// libc detection, config file reading, and allow/deny filtering — all of which depend on these settings or must
/// complete before libc is accessed. Reading /proc/self/environ directly avoids any dependency on libc at this stage.
pub fn initFromProcSelfEnviron(io: std.Io) !void {
    try initFromEnvironFile(io, proc_self_environ_path);
}

fn initFromEnvironFile(io: std.Io, self_environ_path: []const u8) !void {
    setPid(switch (builtin.target.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        // Note: the injector does not support any OS besides Linux, this case is only here to support running Zig unit
        // tests directly on Darwin.
        .macos => @intCast(std.c.getpid()),
        else => {
            error.OsNotSupported;
        },
    });

    const allocator = std.heap.page_allocator;

    const log_level_value = getenvFromFile(io, allocator, self_environ_path, otel_injector_log_level_env_var_name) catch |err| switch (err) {
        // AccessDenied happens when the host process has dropped privileges before the injector runs
        // (e.g. a package postinst script that switches to a service user before starting a daemon).
        // Both errors mean the same thing here: we cannot read /proc/self/environ, so we fall back to defaults.
        error.ReadFailed, error.AccessDenied => {
            print.printWarn("Failed to read {s}", .{self_environ_path});
            return;
        },
        else => return err,
    };
    defer if (log_level_value) |v| allocator.free(v);

    const disabled_value = getenvFromFile(io, allocator, self_environ_path, otel_injector_disabled_env_var_name) catch |err| switch (err) {
        error.ReadFailed, error.AccessDenied => null,
        else => return err,
    };
    defer if (disabled_value) |v| allocator.free(v);

    if (disabled_value) |v| {
        setOtelInjectorDisabled(options.disabled.parseEnvironmentScalar(v));
    }

    if (log_level_value) |log_level| {
        const parsed = options.log_level.parseEnvironmentScalar(log_level) catch blk: {
            print.printError("unknown value for OTEL_INJECTOR_LOG_LEVEL: \"{s}\" -- valid log levels are \"debug\", \"info\", \"warn\", \"error\", \"none\".", .{log_level});
            break :blk getLogLevel();
        };
        setLogLevel(parsed);
    }
    print.printDebug("log level: {}", .{getLogLevel()});
}

fn takeSentinelOrDiscardOverlyLongLine(reader: *std.Io.File.Reader) ![:0]u8 {
    if (reader.interface.takeSentinel(0)) |slice| {
        return slice;
    } else |err| switch (err) {
        error.StreamTooLong => {
            // Ignore lines that are too long for the buffer; advance the the read positon to the next delimiter to
            // avoid stream corruption.
            _ = try reader.interface.discardDelimiterInclusive(0);
            return @constCast("");
        },
        else => |leftover_err| return leftover_err,
    }
}

test "initFromEnvironFile: empty /proc/self/environ" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/empty" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    // verify that the default log level is set
    try testing.expectEqual(.Error, getLogLevel());
    try testing.expectEqual(false, getOtelInjectorDisabled());
}

test "initFromEnvironFile: nothing is not set" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-nothing-set" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    // verify that the default log level is set
    try testing.expectEqual(.Error, getLogLevel());
    try testing.expectEqual(false, getOtelInjectorDisabled());
}

test "initFromEnvironFile: OTEL_INJECTOR_LOG_LEVEL=debug" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-log-level-debug" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(.Debug, getLogLevel());
}

test "initFromEnvironFile: OTEL_INJECTOR_LOG_LEVEL=info" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-log-level-info" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(.Info, getLogLevel());
}

test "initFromEnvironFile: OTEL_INJECTOR_LOG_LEVEL=warn" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-log-level-warn" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(.Warn, getLogLevel());
}

test "initFromEnvironFile: OTEL_INJECTOR_LOG_LEVEL=error" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-log-level-error" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(.Error, getLogLevel());
}

test "initFromEnvironFile: OTEL_INJECTOR_LOG_LEVEL=none" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-log-level-none" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(.None, getLogLevel());
}

test "initFromEnvironFile: OTEL_INJECTOR_LOG_LEVEL is an arbitrary string" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-log-level-arbitrary-string" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(.Error, getLogLevel());
}

test "initFromEnvironFile: OTEL_INJECTOR_DISABLED=true" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-injector-disabled-true" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(true, getOtelInjectorDisabled());
}

test "initFromEnvironFile: OTEL_INJECTOR_DISABLED=false" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-injector-disabled-false" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(false, getOtelInjectorDisabled());
}

test "initFromEnvironFile: OTEL_INJECTOR_DISABLED=1" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-injector-disabled-1" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(true, getOtelInjectorDisabled());
}

test "initFromEnvironFile: OTEL_INJECTOR_DISABLED is an arbitrary string" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/environ-injector-disabled-arbitrary-string" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(false, getOtelInjectorDisabled());
}

test "initFromEnvironFile: both OTEL_INJECTOR_LOG_LEVEL and OTEL_INJECTOR_DISABLED are set" {
    defer resetProcSelfEnvironValues();

    const environ_files = [_][]const u8{
        "unit-test-assets/proc-self-environ/environ-log-level-then-disabled",
        "unit-test-assets/proc-self-environ/environ-disabled-then-log-level",
    };

    for (environ_files) |environ_file| {
        const allocator = testing.allocator;
        const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(cwd_path);
        const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, environ_file });
        defer allocator.free(absolute_path_to_environ_file);
        try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
        try testing.expectEqual(true, getOtelInjectorDisabled());
        try testing.expectEqual(true, getOtelInjectorDisabled());
        resetProcSelfEnvironValues();
    }
}

test "initFromEnvironFile: unreadable environ file falls back to defaults" {
    // Skip when running as root: chmod 0 does not prevent root from reading the file,
    // so we cannot exercise the AccessDenied path.
    if (builtin.target.os.tag == .linux and std.os.linux.geteuid() == 0) return;
    if (builtin.target.os.tag == .macos and std.c.geteuid() == 0) return;

    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    {
        const f = try tmp_dir.dir.createFile(testing.io, "environ-restricted", .{});
        try f.writeStreamingAll(testing.io, "OTEL_INJECTOR_LOG_LEVEL=debug\x00OTEL_INJECTOR_DISABLED=true\x00");
        f.close(testing.io);
    }
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "environ-restricted", allocator);
    defer allocator.free(path);
    // Make the file unreadable to trigger AccessDenied when opening it.
    try std.Io.Dir.cwd().setFilePermissions(testing.io, path, @fromBackingInt(@intCast(0o000)), .{});
    // Restore permissions on the way out so tmpDir cleanup succeeds.
    defer std.Io.Dir.cwd().setFilePermissions(testing.io, path, @fromBackingInt(@intCast(0o600)), .{}) catch {};

    // Must return without an error so the caller does not log at Error level.
    try initFromEnvironFile(testing.io, path);
    // Defaults must be used since the file was unreadable.
    try testing.expectEqual(.Error, getLogLevel());
    try testing.expectEqual(false, getOtelInjectorDisabled());
}

test "initFromEnvironFile: overly long environment variable" {
    defer resetProcSelfEnvironValues();
    const allocator = testing.allocator;
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    const absolute_path_to_environ_file = try std.fs.path.resolve(allocator, &.{ cwd_path, "unit-test-assets/proc-self-environ/overly-long-env-var" });
    defer allocator.free(absolute_path_to_environ_file);
    try initFromEnvironFile(testing.io, absolute_path_to_environ_file);
    try testing.expectEqual(.None, getLogLevel());
    try testing.expectEqual(true, getOtelInjectorDisabled());
}

test "OTEL_INJECTOR_DISABLED: correctly identifies true and false values" {
    const true_values = [_][]const u8{ "true", "True", "TRUE", "t", "T", "1" };
    const false_values = [_][]const u8{ "false", "False", "FALSE", "f", "F", "0", "", "random", "yes", "no", "ON", " true ", "\t1\n" };

    for (true_values) |value| {
        try testing.expect(options.disabled.parseEnvironmentScalar(value));
    }

    for (false_values) |value| {
        try testing.expect(!options.disabled.parseEnvironmentScalar(value));
    }
}

fn resolveTestAssetPath(allocator: std.mem.Allocator, relative_path: []const u8) ![]u8 {
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    return std.fs.path.resolve(allocator, &.{ cwd_path, relative_path });
}

test "getenvFromFile: variable found at start of file" {
    const allocator = testing.allocator;
    const path = try resolveTestAssetPath(allocator, "unit-test-assets/proc-self-environ/environ-log-level-debug");
    defer allocator.free(path);
    const value = try getenvFromFile(testing.io, allocator, path, "ENV_VAR_1");
    defer if (value) |v| allocator.free(v);
    try testing.expectEqualStrings("value_1", value.?);
}

test "getenvFromFile: variable found in middle of file" {
    const allocator = testing.allocator;
    const path = try resolveTestAssetPath(allocator, "unit-test-assets/proc-self-environ/environ-log-level-debug");
    defer allocator.free(path);
    const value = try getenvFromFile(testing.io, allocator, path, "OTEL_INJECTOR_LOG_LEVEL");
    defer if (value) |v| allocator.free(v);
    try testing.expectEqualStrings("debug", value.?);
}

test "getenvFromFile: variable found at end of file" {
    const allocator = testing.allocator;
    const path = try resolveTestAssetPath(allocator, "unit-test-assets/proc-self-environ/environ-log-level-debug");
    defer allocator.free(path);
    const value = try getenvFromFile(testing.io, allocator, path, "ENV_VAR_2");
    defer if (value) |v| allocator.free(v);
    try testing.expectEqualStrings("value_2", value.?);
}

test "getenvFromFile: variable not found returns null" {
    const allocator = testing.allocator;
    const path = try resolveTestAssetPath(allocator, "unit-test-assets/proc-self-environ/environ-log-level-debug");
    defer allocator.free(path);
    const value = try getenvFromFile(testing.io, allocator, path, "DOES_NOT_EXIST");
    try testing.expectEqual(null, value);
}

test "getenvFromFile: prefix of variable name does not match" {
    const allocator = testing.allocator;
    const path = try resolveTestAssetPath(allocator, "unit-test-assets/proc-self-environ/environ-log-level-debug");
    defer allocator.free(path);
    // "ENV_VAR" is a prefix of "ENV_VAR_1" and "ENV_VAR_2" but should not match either
    const value = try getenvFromFile(testing.io, allocator, path, "ENV_VAR");
    try testing.expectEqual(null, value);
}

test "getenvFromFile: overlong entry is skipped, subsequent entries still found" {
    const allocator = testing.allocator;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    {
        const f = try tmp_dir.dir.createFile(testing.io, "environ", .{});
        defer f.close(testing.io);
        // Write an entry strictly longer than max_getenv_entry_length to trigger StreamTooLong
        try f.writeStreamingAll(testing.io, "OVERLONG_VAR=");
        const chunk: [64]u8 = @splat('x');
        var written: usize = 0;
        while (written <= max_getenv_entry_length) {
            const n = @min(chunk.len, max_getenv_entry_length + 1 - written);
            try f.writeStreamingAll(testing.io, chunk[0..n]);
            written += n;
        }
        try f.writeStreamingAll(testing.io, &[1]u8{0}); // null terminator
        try f.writeStreamingAll(testing.io, "TARGET_VAR=found_after_overlong");
        try f.writeStreamingAll(testing.io, &[1]u8{0});
    }
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "environ", allocator);
    defer allocator.free(path);

    const value = try getenvFromFile(testing.io, allocator, path, "TARGET_VAR");
    defer if (value) |v| allocator.free(v);
    try testing.expectEqualStrings("found_after_overlong", value.?);
}
