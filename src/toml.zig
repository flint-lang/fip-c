const std = @import("std");
const builtin = @import("builtin");
const fip = @import("fip");
const toml = @import("toml");

const main = @import("main.zig");

pub fn parse(allocator: std.mem.Allocator) !bool {
    const toml_file: toml.toml_result_t = toml.toml_parse_file_ex(main.CONFIG_PATH.ptr);
    defer toml.toml_free(toml_file);
    if (!toml_file.ok) {
        fip.print(main.ID, .@"error", "Failed to parse config: %.*s", @as(c_int, @intCast(toml_file.errmsg.len)), @as([*c]const u8, &toml_file.errmsg));
        return false;
    }
    if (toml_file.toptab.type != toml.TOML_TABLE) {
        fip.print(main.ID, .@"error", "Config root is not a table");
        return false;
    }
    const root = toml_file.toptab;

    main.config.headers = (try getStringArray(allocator, toml.toml_get(root, "headers"), "headers")) orelse {
        fip.print(main.ID, .@"error", "Missing or invalid 'headers' in config");
        return false;
    };
    if (main.config.headers.len == 0) {
        fip.print(main.ID, .@"error", "The 'headers' field in the config is not allowed to be empty'");
        return false;
    }
    main.config.build = try getStringArray(allocator, toml.toml_get(root, "build"), "build");
    main.config.include = try getStringArray(allocator, toml.toml_get(root, "include"), "include");
    main.config.flags = try getStringArray(allocator, toml.toml_get(root, "flags"), "flags");
    main.config.artifacts = try getStringArray(allocator, toml.toml_get(root, "artifacts"), "artifacts");
    return true;
}

pub fn freeConfig(allocator: std.mem.Allocator) void {
    std.debug.assert(main.config.headers.len > 0);
    freeStringArray(allocator, main.config.headers);
    if (main.config.build) |build| {
        freeStringArray(allocator, build);
    }
    if (main.config.include) |include| {
        freeStringArray(allocator, include);
    }
    if (main.config.flags) |flags| {
        freeStringArray(allocator, flags);
    }
    if (main.config.artifacts) |artifacts| {
        freeStringArray(allocator, artifacts);
    }
    main.config = .{};
}

fn getStringArray(allocator: std.mem.Allocator, datum: toml.toml_datum_t, name: []const u8) !?[][]u8 {
    if (datum.type != toml.TOML_ARRAY) {
        return null;
    }
    const count: usize = if (datum.u.arr.size < 0) 0 else @intCast(datum.u.arr.size);
    const list = try allocator.alloc([]u8, count);
    errdefer allocator.free(list);
    const elems: [*c]toml.toml_datum_t = datum.u.arr.elem;
    for (elems[0..count], 0..) |*elem, i| {
        if (elem.type != toml.TOML_STRING) {
            fip.print(main.ID, .@"error", "Non-string entry in '%.*s'", @as(c_int, @intCast(name.len)), name.ptr);
            return error.InvalidConfig;
        }
        const len: usize = @intCast(elem.u.str.len);
        list[i] = try allocator.alloc(u8, len);
        @memcpy(list[i], elem.u.str.ptr[0..len]);
    }
    return list;
}

fn freeStringArray(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |item| {
        allocator.free(item);
    }
    allocator.free(list);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
