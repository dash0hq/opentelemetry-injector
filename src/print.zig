// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

const std = @import("std");

const proc = @import("proc.zig");
const types = @import("types.zig");

const log_prefix = "[otel-injector] ";

pub inline fn getLogLevel() proc.LogLevel {
    return proc.getLogLevel();
}

pub inline fn isDebug() bool {
    return getLogLevel() == .Debug;
}

pub fn printDebug(comptime fmt: []const u8, args: anytype) void {
    if (getLogLevel() == .Debug) {
        _printMessage(fmt, args);
    }
}

pub fn printInfo(comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(getLogLevel()) <= @backingInt(proc.LogLevel.Info)) {
        _printMessage(fmt, args);
    }
}

pub fn printWarn(comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(getLogLevel()) <= @backingInt(proc.LogLevel.Warn)) {
        _printMessage(fmt, args);
    }
}

pub fn printError(comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(getLogLevel()) <= @backingInt(proc.LogLevel.Error)) {
        _printMessage(fmt, args);
    }
}

/// Prints the message regardless of the log level, for panics that are about to abort the process.
pub fn printPanic(msg: []const u8) void {
    _printMessage("panic: {s}", .{msg});
}

fn _printMessage(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(log_prefix ++ "[{d:>7}] " ++ fmt ++ "\n", .{proc.getPid()} ++ args);
}
