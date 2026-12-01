const std = @import("std");
const aro = @import("aro");
const fip = @import("fip");

const main = @import("main.zig");
const parser = @import("parser.zig");

pub fn run(io: std.Io, allocator: std.mem.Allocator, compilation: *aro.Compilation) !u8 {
    defer fip.print(main.ID, .info, "ending...");
    defer parser.free_symbols(allocator, main.symbols);

    const setup_ok = try parseHeaders(io, allocator, compilation);
    sendConnect(setup_ok);
    if (!setup_ok) {
        return 1;
    }

    // Main loop - wait for messages from master
    return blk: while (true) {
        if (!fip.slave.recieve_message()) {
            fip.print(main.ID, .@"error", "Master died, shutting down...");
            break :blk 1;
        }

        var message: fip.Message = .{};
        message.decode();
        defer message.free();
        message.print(main.ID);

        switch (message.tag) {
            .unknown => fip.print(main.ID, .warn, "Received unknown message"),
            .connect_request => @panic("Slave received 'connect_request' message"),
            .bindings_request => handleBindingsRequest(),
            .bindings_response => @panic("Slave received 'bindings_response' message"),
            .build_request => handleBuildRequest(allocator, &message),
            .build_response => @panic("Slave received 'build_response' message"),
            .kill => {
                fip.print(main.ID, .info, "Received Kill Command, shutting down...");
                break :blk 0;
            },
        }
    } else unreachable;
}

pub fn sendConnect(setup_ok: bool) void {
    var msg: fip.Message = .{
        .tag = .connect_request,
        .u = .{
            .connect_request = .{
                .setup_ok = setup_ok,
                .version = .{
                    .major = fip.MAJOR,
                    .minor = fip.MINOR,
                    .patch = fip.PATCH,
                },
                .module_name = @splat(0),
            },
        },
    };
    @memcpy(msg.u.connect_request.module_name[0..main.MODULE_NAME.len], main.MODULE_NAME);
    fip.print(main.ID, .info, "Sending connect request to master...");
    fip.slave.send_message(&msg, main.ID);
}

fn astLogPath(allocator: std.mem.Allocator, config_path: []const u8) ![]u8 {
    // `config_path` is `<project>/flint/ext/<dep>.toml`, so the log dir is `<project>/flint/<dep>.log`
    const ext_dir = std.fs.path.dirname(config_path) orelse ".";
    const flint_dir = std.fs.path.dirname(ext_dir) orelse ".";
    const filename = try std.fmt.allocPrint(allocator, "slave_{d}.ast", .{main.ID});
    defer allocator.free(filename);
    return std.fs.path.join(allocator, &.{ flint_dir, fip.LOG_DIR_NAME, filename });
}

fn parseHeaders(io: std.Io, allocator: std.mem.Allocator, compilation: *aro.Compilation) !bool {
    const log_path = try astLogPath(allocator, main.CONFIG_PATH);
    defer allocator.free(log_path);
    if (std.fs.path.dirname(log_path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }

    const ast_file = try std.Io.Dir.cwd().createFile(io, log_path, .{});
    defer ast_file.close(io);
    var ast_file_writer = ast_file.writer(io, &.{});
    const ast_file_stream = &ast_file_writer.interface;

    const builtin_macros = try compilation.generateBuiltinMacros(.include_system_defines);
    for (main.config.headers) |header| {
        const header_len: c_int = @intCast(header.len);
        fip.print(main.ID, .debug, "parsing header '%.*s'...", header_len, header.ptr);
        try ast_file_stream.print("==== BEGIN OF FILE '{s}' ====\n", .{header});
        parser.parse_file(allocator, ast_file_stream, compilation, builtin_macros, header, &main.symbols) catch |err| {
            fip.print(main.ID, .@"error", "Parsing header '%.*s' failed: %s", header_len, header.ptr, @errorName(err).ptr);
            main.parse_errored = true;
            break;
        };
        try ast_file_stream.print("===== END OF FILE '{s}' =====\n", .{header});
    }
    return !main.parse_errored;
}

fn handleBindingsRequest() void {
    fip.print(main.ID, .info, "Bindings request received, sending %u signatures", @as(c_uint, @intCast(main.symbols.len)));
    for (main.symbols) |*symbol| {
        if (symbol.get_name() == null) {
            continue;
        }
        var response: fip.Message = .{
            .tag = .bindings_response,
            .u = .{
                .bindings_response = .{
                    .is_empty = false,
                    .sig = symbol.sig,
                },
            },
        };
        // Do not call `response.free()`: the signature shares memory owned by `main.symbols`.
        fip.slave.send_message(&response, main.ID);
    }
    var end: fip.Message = .{
        .tag = .bindings_response,
        .u = .{ .bindings_response = .{ .is_empty = true, .sig = .{} } },
    };
    fip.slave.send_message(&end, main.ID);
}

fn writeString(data: []u8, offset: *usize, str: []const u8) bool {
    if (offset.* + @sizeOf(u16) + str.len > data.len) {
        return false;
    }
    const len: u16 = @intCast(str.len);
    @memcpy(data[offset.*..][0..@sizeOf(u16)], std.mem.asBytes(&len));
    offset.* += @sizeOf(u16);
    @memcpy(data[offset.*..][0..str.len], str);
    offset.* += str.len;
    return true;
}

fn handleBuildRequest(allocator: std.mem.Allocator, message: *const fip.Message) void {
    // The target fields are intentionally not used yet, matching the previous behaviour.
    _ = &message.u.build_request.target;

    var response: fip.Message = .{
        .tag = .build_response,
        .u = .{ .build_response = .{} },
    };
    const build_res: *fip.Message.BuildResponse = &response.u.build_response;

    var offset: usize = 0;
    if (main.config.flags) |flags| {
        build_res.flag_count = @intCast(flags.len);
        for (flags) |flag| {
            if (!writeString(&build_res.data, &offset, flag)) {
                fip.print(main.ID, .@"error", "Build response data overflow");
                build_res.flag_count = 0;
                build_res.artifact_count = 0;
                build_res.data_len = 0;
                fip.slave.send_message(&response, main.ID);
                return;
            }
        }
    }

    if (main.config.build) |build| {
        if (build.len > 0) {
            var command_size: usize = 0;
            for (build) |cmd| {
                command_size += cmd.len + 1;
            }
            const command = allocator.alloc(u8, command_size) catch @panic("OOM");
            defer allocator.free(command);
            var idx: usize = 0;
            for (build) |cmd| {
                @memcpy(command[idx..(idx + cmd.len)], cmd);
                idx += cmd.len;
                command[idx] = ' ';
                idx += 1;
            }
            command[command_size - 1] = '\x00';
            fip.print(main.ID, .info, "Executing: %s", command.ptr);

            var compile_output: [*c]const u8 = null;
            const exit_code: c_int = fip.execute_and_capture(&compile_output, command.ptr);
            if (compile_output) |output| {
                if (output[0] != '\x00') {
                    fip.print(main.ID, .info, "%s", output);
                }
                std.c.free(@ptrCast(@constCast(output)));
            }
            if (exit_code != 0) {
                fip.print(main.ID, .@"error", "Build failed with exit code %d", exit_code);
                build_res.flag_count = 0;
                build_res.artifact_count = 0;
                build_res.data_len = 0;
                fip.slave.send_message(&response, main.ID);
                return;
            }
        }
    }

    if (main.config.artifacts) |artifacts| {
        build_res.artifact_count = @intCast(artifacts.len);
        for (artifacts) |artifact| {
            const object_path = std.Io.Dir.path.resolve(allocator, &.{ main.DEPENDENCY_ROOT, artifact }) catch {
                fip.print(main.ID, .@"error", "Failed to resolve object path");
                build_res.flag_count = 0;
                build_res.artifact_count = 0;
                build_res.data_len = 0;
                fip.slave.send_message(&response, main.ID);
                return;
            };
            defer allocator.free(object_path);

            if (!writeString(&build_res.data, &offset, object_path)) {
                fip.print(main.ID, .@"error", "Build response data overflow");
                build_res.flag_count = 0;
                build_res.artifact_count = 0;
                build_res.data_len = 0;
                fip.slave.send_message(&response, main.ID);
                return;
            }
        }
    }

    build_res.data_len = offset;
    build_res.ok = true;
    fip.slave.send_message(&response, main.ID);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
