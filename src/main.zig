const std = @import("std");
const builtin = @import("builtin");
const defines = @import("defines");
const aro = @import("aro");
const fip = @import("fip");
const clap = @import("clap");

const protocol = @import("protocol.zig");
const parser = @import("parser.zig");
const toml = @import("toml.zig");

pub const MODULE_NAME = "fip-c";

pub export var LOG_LEVEL: fip.LogLevel = if (builtin.optimize == .debug) .debug else .warn;

/// One flat config per extern dependency (`flint/ext/<dep>.toml`)
pub const ModuleConfig = struct {
    headers: [][]u8 = undefined,
    build: ?[][]u8 = null,
    include: ?[][]u8 = null,
    flags: ?[][]u8 = null,
    artifacts: ?[][]u8 = null,
};

/// c_symbol_t
pub const CSymbol = struct {
    source_file_path: [512]u8 = @splat(0),
    line_number: u32,
    sig: fip.Signature = std.mem.zeroes(fip.Signature),

    pub fn get_name(self: *const CSymbol) ?[]const u8 {
        return switch (self.sig.tag) {
            .unknown => null,
            .alias => blk: {
                const name: [:0]const u8 = &self.sig.u.alias.name;
                const len = std.mem.findScalarPos(u8, name, 0, '\x00').?;
                break :blk if (len == 0) null else name[0..len];
            },
            .@"fn" => blk: {
                const name: [:0]const u8 = &self.sig.u.@"fn".name;
                const len = std.mem.findScalarPos(u8, name, 0, '\x00').?;
                break :blk if (len == 0) null else name[0..len];
            },
            .data => blk: {
                const name: [:0]const u8 = &self.sig.u.data.name;
                const len = std.mem.findScalarPos(u8, name, 0, '\x00').?;
                break :blk if (len == 0) null else name[0..len];
            },
            .@"enum" => blk: {
                const name: [:0]const u8 = &self.sig.u.@"enum".name;
                const len = std.mem.findScalarPos(u8, name, 0, '\x00').?;
                break :blk if (len == 0) null else name[0..len];
            },
            .@"opaque" => blk: {
                const name: [:0]const u8 = &self.sig.u.@"opaque".name;
                const len = std.mem.findScalarPos(u8, name, 0, '\x00').?;
                break :blk if (len == 0) null else name[0..len];
            },
        };
    }

    pub fn set_name(self: *CSymbol, name: []const u8) void {
        const write_len = @min(name.len, fip.NAME_SIZE);
        switch (self.sig.tag) {
            .unknown => {},
            .alias => @memcpy(self.sig.u.alias.name[0..write_len], name[0..write_len]),
            .@"fn" => @memcpy(self.sig.u.@"fn".name[0..write_len], name[0..write_len]),
            .data => @memcpy(self.sig.u.data.name[0..write_len], name[0..write_len]),
            .@"enum" => @memcpy(self.sig.u.@"enum".name[0..write_len], name[0..write_len]),
            .@"opaque" => @memcpy(self.sig.u.@"opaque".name[0..write_len], name[0..write_len]),
        }
    }
};

/// The ID of this interop module
pub var ID: u32 = 0;
/// The root directory of the extern dependency; this process' working directory
pub var DEPENDENCY_ROOT: []const u8 = "";
/// Absolute path to `flint/ext/<dep>.toml`
pub var CONFIG_PATH: []const u8 = "";

/// The single flat config of this dependency
pub var config: ModuleConfig = .{};
/// All signatures parsed from the configured headers
pub var symbols: []CSymbol = &.{};
/// Whether parsing any header failed
pub var parse_errored: bool = false;

const parsers = .{
    .slave_id = clap.parsers.int(u32, 10),
    .dependency_root = clap.parsers.string,
    .config_path = clap.parsers.string,
};
const params = clap.parseParamsComptime(
    \\-h, --help        Display this help and exit
    \\-v, --version     Display the version information and exit
    \\<slave_id>        [required] The ID of this slave
    \\<dependency_root> [required] The root directory of the extern dependency
    \\<config_path>     [required] Absolute path to 'flint/ext/<dep>.toml'
);

pub fn main(init: std.process.Init) !u8 {
    var stdout_writer = std.Io.File.stdout().writer(init.io, &.{});
    const stdout = &stdout_writer.interface;
    var stderr_writer = std.Io.File.stderr().writer(init.io, &.{});
    const stderr = &stderr_writer.interface;

    var iter = try init.minimal.args.iterateAllocator(init.gpa);
    defer iter.deinit();

    _ = iter.next();

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &params, parsers, &iter, .{
        .diagnostic = &diag,
        .allocator = init.gpa,
    }) catch {
        std.log.err("Invalid command line arguments", .{});
        try printHelp(stderr);
        return 1;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        try printHelp(stdout);
        return 0;
    }
    if (res.args.version != 0) {
        try stdout.print("{s} v{s} ({s}, {s})", .{ MODULE_NAME, defines.version, defines.hash, defines.date });
        if (builtin.optimize == .debug) {
            try stdout.print(" [debug]", .{});
        }
        try stdout.print("\n └─ Flint Interop Protocol v{d}.{d}.{d}\n", .{ fip.MAJOR, fip.MINOR, fip.PATCH });
        try stdout.flush();
        return 0;
    }

    ID = res.positionals[0] orelse {
        std.log.err("Missing required argument <slave_id>", .{});
        try printHelp(stderr);
        return 1;
    };
    DEPENDENCY_ROOT = res.positionals[1] orelse {
        std.log.err("Missing required argument <dependency_root>", .{});
        try printHelp(stderr);
        return 1;
    };
    CONFIG_PATH = res.positionals[2] orelse {
        std.log.err("Missing required argument <config_path>", .{});
        try printHelp(stderr);
        return 1;
    };

    // FIP derives the log path from `config_path` and redirects stderr to it, so initialize before any other logging happens.
    if (!fip.slave.init(ID, CONFIG_PATH.ptr)) {
        std.log.err("Failed to initialize slave", .{});
        return 1;
    }
    defer fip.slave.cleanup(ID);
    fip.print(ID, .info, "Successfully initialized slave communication");

    const config_ok = toml.parse(init.gpa) catch false;
    defer toml.freeConfig(init.gpa);
    const config_path_len: c_int = @intCast(CONFIG_PATH.len);
    if (!config_ok) {
        fip.print(ID, .@"error", "Failed to parse dependency config '%.*s'", config_path_len, CONFIG_PATH.ptr);
        protocol.sendConnect(false);
        return 1;
    }
    fip.print(ID, .info, "Parsed dependency config '%.*s' successfully", config_path_len, CONFIG_PATH.ptr);

    const cache_env_var = if (builtin.target.os.tag == .windows) "LOCALAPPDATA" else "XDG_CACHE_HOME";
    const cache_env_path: []const u8 = init.environ_map.get(cache_env_var) orelse {
        std.log.err("Failed to get environment variable '{s}'", .{cache_env_var});
        return 1;
    };
    const cache_path: []const u8 =
        if (builtin.target.os.tag == .windows)
            try std.Io.Dir.path.resolve(init.gpa, &.{ cache_env_path, "Flint", "Cache", MODULE_NAME })
        else
            try std.Io.Dir.path.resolve(init.gpa, &.{ cache_env_path, "flint", MODULE_NAME });
    defer init.gpa.free(cache_path);

    const aro_include_path: []const u8 = try std.Io.Dir.path.resolve(init.gpa, &.{ cache_path, "include" });
    defer init.gpa.free(aro_include_path);

    const aro_include_dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, aro_include_path, .{});
    defer aro_include_dir.close(init.io);
    for (defines.aro_files.names, defines.aro_files.contents) |name, content| {
        aro_include_dir.writeFile(init.io, .{
            .sub_path = name,
            .data = content,
            .flags = .{
                .truncate = false,
                .exclusive = true,
            },
        }) catch |err| {
            if (err != error.PathAlreadyExists) {
                return err;
            }
        };
    }

    var diagnostics: aro.Diagnostics = .{
        .output = .{
            .to_writer = .{
                .writer = stderr,
                .mode = .escape_codes,
            },
        },
    };
    defer diagnostics.deinit();

    var environ_map = try init.minimal.environ.createMap(init.gpa);
    defer environ_map.deinit();

    var compilation = try aro.Compilation.init(.{
        .gpa = init.gpa,
        .arena = init.arena.allocator(),
        .io = init.io,
        .diagnostics = &diagnostics,
        .environ_map = &environ_map,
    });
    defer compilation.deinit();

    var driver: aro.Driver = .{
        .comp = &compilation,
        .diagnostics = &diagnostics,
        .resource_dir = cache_path,
    };
    defer driver.deinit();

    var toolchain: aro.Toolchain = .{ .driver = &driver };
    defer toolchain.deinit();
    try toolchain.discover();
    try toolchain.defineSystemIncludes();

    // Nix compilers recieve their system include dirs through NIX_CFLAGS_COMPILE
    // aro does not read that variable, so translate its include-dir flags into aro search paths here
    if (init.environ_map.get("NIX_CFLAGS_COMPILE")) |cflags| {
        var tokens = std.mem.tokenizeAny(u8, cflags, " \t\r\n");
        blk: while (tokens.next()) |token| {
            var kind: aro.Compilation.Include.Kind = undefined;
            var dir: ?[]const u8 = null;

            if (std.mem.eql(u8, token, "-isystem")) {
                kind = .system;
                dir = tokens.next();
            } else if (std.mem.startsWith(u8, token, "-isystem=")) {
                kind = .system;
                dir = token["-isystem=".len..];
            } else if (std.mem.eql(u8, token, "-I")) {
                kind = .normal;
                dir = tokens.next();
            } else if (std.mem.startsWith(u8, token, "-I")) {
                kind = .normal;
                dir = token[2..];
            } else {
                continue;
            }

            const include_dir: []const u8 = dir orelse
                continue;
            if (include_dir.len == 0) {
                continue;
            }
            for (driver.includes.items) |existing| {
                if (std.mem.eql(u8, existing.path, include_dir)) {
                    continue :blk;
                }
            }
            fip.print(ID, .debug, "Adding include dir from NIX_CFLAGS_COMPILE: %.*s", @as(c_int, @intCast(include_dir.len)), include_dir.ptr);
            try driver.includes.append(init.gpa, .{
                .kind = kind,
                .path = include_dir,
            });
        }
    }

    // Explicit include directories from the dependency config are used in addition to the automatically discovered target sysroot includes
    if (config.include) |include| {
        for (include) |include_dir| {
            try driver.includes.append(init.gpa, .{ .kind = .normal, .path = include_dir });
        }
    }
    try compilation.initSearchPath(driver.includes.items, false);

    if (builtin.os.tag == .windows) {
        windows_crt.disable_crlf_translations();
    }

    return protocol.run(init.io, init.gpa, &compilation);
}

fn printHelp(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: fip-c <slave_id> <dependency_root> <config_path>
        \\
    );
    try clap.help(writer, clap.Help, &params, .{
        .indent = 2,
        .spacing_between_parameters = 0,
        .description_indent = 4,
        .description_on_new_line = false,
        .max_width = 100,
    });
    try writer.writeAll(
        \\
        \\The 'fip-c' slave is only allowed to be executed by a master program as it communicates via stdin/stdout with
        \\the master. You should not execute this program manually, as it is essentially useless without a running master.
        \\
    );
    try writer.flush();
}

const windows_crt = if (builtin.os.tag == .windows) struct {
    pub extern "c" fn _fileno(stream: *anyopaque) c_int;
    pub extern "c" fn _setmode(fd: c_int, mode: c_int) c_int;

    pub const _O_BINARY: c_int = 0x8000;

    // The CRT exports these as FILE*
    pub extern "c" var stdin: *anyopaque;
    pub extern "c" var stdout: *anyopaque;

    // Disable CRLF <-> LF translations so FIP messages are sent as raw bytes.
    // Must be done before any FIP stdio I/O happens.
    pub fn disable_crlf_translations() void {
        _setmode(_fileno(stdout), _O_BINARY);
        _setmode(_fileno(stdin), _O_BINARY);
    }
} else struct {};

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
