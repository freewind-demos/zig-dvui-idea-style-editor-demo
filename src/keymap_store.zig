// src/keymap_store.zig
// 快捷键配置仓库级持久化模块：定位当前仓库根目录下的 keymap.json 并实现 JSON 读写与回退（全量逐行中文注释）

const std = @import("std");
const model = @import("model.zig");
const keymap = @import("keymap.zig");

const CommandId = model.CommandId;
const KeyBinding = model.KeyBinding;
const KeyCode = model.KeyCode;
const KeyModifier = model.KeyModifier;
const KeymapConfig = keymap.KeymapConfig;
const ModifierSet = model.ModifierSet;

/// 配置文件名常量（统一放在当前仓库根目录下）
pub const KEYMAP_FILE_NAME = "keymap.json";

/// 判断指定目录下是否存在 build.zig 文件（用于识别仓库根目录）
fn dirHasBuildZig(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) bool {
    // 拼接 `<dir_path>/build.zig`
    const probe = std.Io.Dir.path.join(allocator, &.{ dir_path, "build.zig" }) catch return false;
    defer allocator.free(probe);
    // 检查绝对路径是否可访问
    std.Io.Dir.accessAbsolute(io, probe, .{}) catch return false;
    return true;
}

/// 从给定起始目录向上逐级查找包含 build.zig 的仓库根目录
fn findRepoRootUpward(allocator: std.mem.Allocator, io: std.Io, start_dir: []const u8) ?[]u8 {
    // 最多向上查找 8 层目录
    var cur: []const u8 = start_dir;
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        if (dirHasBuildZig(allocator, io, cur)) {
            return allocator.dupe(u8, cur) catch null;
        }
        const parent = std.Io.Dir.path.dirname(cur) orelse break;
        if (parent.len == 0 or std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return null;
}

/// 解析仓库根目录下的 keymap.json 绝对路径：
/// 依次检查可执行文件所在目录向上追溯、当前工作目录向上追溯、编译期 @src().file 所在仓库根，最后回落工作目录
pub fn resolveRepoKeymapPath(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    // 1. 从可执行文件所在目录向上查找（兼容从任意 cwd 启动 ./zig-out/bin/...）
    if (std.process.executableDirPathAlloc(io, allocator)) |exe_dir| {
        defer allocator.free(exe_dir);
        if (findRepoRootUpward(allocator, io, exe_dir)) |root| {
            defer allocator.free(root);
            return std.Io.Dir.path.join(allocator, &.{ root, KEYMAP_FILE_NAME });
        }
    } else |_| {}

    // 2. 从当前工作目录向上查找（兼容在仓库或子目录中通过 zig build run / zig test 启动）
    if (std.process.currentPathAlloc(io, allocator)) |cwd_path| {
        defer allocator.free(cwd_path);
        if (findRepoRootUpward(allocator, io, cwd_path)) |root| {
            defer allocator.free(root);
            return std.Io.Dir.path.join(allocator, &.{ root, KEYMAP_FILE_NAME });
        }
    } else |_| {}

    // 3. 尝试通过编译期 @src().file（src/keymap_store.zig -> 仓库根）向上追溯
    const src_file = @src().file;
    if (std.Io.Dir.path.isAbsolute(src_file)) {
        if (std.Io.Dir.path.dirname(src_file)) |src_dir| {
            if (findRepoRootUpward(allocator, io, src_dir)) |root| {
                defer allocator.free(root);
                return std.Io.Dir.path.join(allocator, &.{ root, KEYMAP_FILE_NAME });
            }
        }
    }

    // 4. 兜底回落当前工作目录下的 keymap.json
    if (std.process.currentPathAlloc(io, allocator)) |cwd_path| {
        defer allocator.free(cwd_path);
        return std.Io.Dir.path.join(allocator, &.{ cwd_path, KEYMAP_FILE_NAME });
    } else |_| {}

    return allocator.dupe(u8, KEYMAP_FILE_NAME);
}

/// 将 ModifierSet 序列化为 JSON 数组片段写入缓冲区
fn appendModifiersJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), mods: ModifierSet) !void {
    try out.append(allocator, '[');
    var first = true;
    const order = [_]KeyModifier{ .ctrl, .alt, .shift, .meta };
    for (order) |m| {
        if (mods.has(m)) {
            if (!first) try out.appendSlice(allocator, ", ");
            first = false;
            try out.append(allocator, '"');
            try out.appendSlice(allocator, @tagName(m));
            try out.append(allocator, '"');
        }
    }
    try out.append(allocator, ']');
}

/// 将当前快捷键配置序列化为格式化 JSON 并写入目标路径
pub fn saveConfigToPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    config: *const KeymapConfig,
) !void {
    // 拼接格式化后的 JSON 文本
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try out.appendSlice(allocator, "{\n  \"selectionModifier\": ");
    if (config.selection_modifier) |sm| {
        try out.append(allocator, '"');
        try out.appendSlice(allocator, @tagName(sm));
        try out.append(allocator, '"');
    } else {
        try out.appendSlice(allocator, "null");
    }
    try out.appendSlice(allocator, ",\n  \"bindings\": {\n");

    var first_entry = true;
    for (keymap.COMMAND_SPECS) |spec| {
        const binding = config.get(spec.id) orelse continue;
        if (!first_entry) {
            try out.appendSlice(allocator, ",\n");
        }
        first_entry = false;
        try out.appendSlice(allocator, "    \"");
        try out.appendSlice(allocator, @tagName(spec.id));
        try out.appendSlice(allocator, "\": { \"code\": \"");
        try out.appendSlice(allocator, @tagName(binding.code));
        try out.appendSlice(allocator, "\", \"modifiers\": ");
        try appendModifiersJson(allocator, &out, binding.modifiers);
        try out.appendSlice(allocator, " }");
    }

    if (!first_entry) {
        try out.append(allocator, '\n');
    }
    try out.appendSlice(allocator, "  }\n}\n");

    // 写入文件（支持绝对路径与相对路径）
    const file = if (std.Io.Dir.path.isAbsolute(path))
        try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true })
    else
        try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);

    try file.writeStreamingAll(io, out.items);
}

/// 解析单个修饰键字符串列表为 ModifierSet
fn parseModifiersArray(arr: std.json.Array) ModifierSet {
    var mods = ModifierSet{};
    for (arr.items) |item| {
        if (item != .string) continue;
        const s = item.string;
        if (std.mem.eql(u8, s, "ctrl")) mods.ctrl = true;
        if (std.mem.eql(u8, s, "alt")) mods.alt = true;
        if (std.mem.eql(u8, s, "shift")) mods.shift = true;
        if (std.mem.eql(u8, s, "meta")) mods.meta = true;
    }
    return mods;
}

/// 从目标 JSON 文件路径读取快捷键配置；若文件不存在或损坏则返回默认配置
pub fn loadConfigFromPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) KeymapConfig {
    // 尝试打开配置文件，不存在时直接返回出厂默认配置
    const file = (if (std.Io.Dir.path.isAbsolute(path))
        std.Io.Dir.openFileAbsolute(io, path, .{})
    else
        std.Io.Dir.cwd().openFile(io, path, .{})) catch {
        return KeymapConfig.initDefault();
    };
    defer file.close(io);

    // 限制单文件读取上限为 256KB
    var read_buf: [512]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    const bytes = reader.interface.allocRemaining(allocator, .limited(256 * 1024)) catch {
        return KeymapConfig.initDefault();
    };
    defer allocator.free(bytes);

    // 解析 JSON 文档树
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch {
        return KeymapConfig.initDefault();
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return KeymapConfig.initDefault();
    }
    const root_obj = parsed.value.object;

    // 基于默认配置起步；若包含 bindings 对象则以空表承载持久化结果（保留已清空条目）
    var cfg = KeymapConfig.initDefault();

    if (root_obj.get("selectionModifier")) |sm_val| {
        switch (sm_val) {
            .null => cfg.selection_modifier = null,
            .string => |s| {
                cfg.selection_modifier = std.meta.stringToEnum(KeyModifier, s) orelse cfg.selection_modifier;
            },
            else => {},
        }
    }

    if (root_obj.get("bindings")) |bindings_val| {
        if (bindings_val == .object) {
            cfg.bindings = [_]?KeyBinding{null} ** keymap.COMMAND_COUNT;
            var it = bindings_val.object.iterator();
            while (it.next()) |entry| {
                const cmd_id = std.meta.stringToEnum(CommandId, entry.key_ptr.*) orelse continue;
                const val = entry.value_ptr.*;
                if (val == .null) {
                    cfg.set(cmd_id, null);
                    continue;
                }
                if (val != .object) continue;
                const code_val = val.object.get("code") orelse continue;
                if (code_val != .string) continue;
                const key_code = std.meta.stringToEnum(KeyCode, code_val.string) orelse continue;

                var mods = ModifierSet{};
                if (val.object.get("modifiers")) |mods_val| {
                    if (mods_val == .array) {
                        mods = parseModifiersArray(mods_val.array);
                    }
                }
                cfg.set(cmd_id, .{ .code = key_code, .modifiers = mods });
            }
        }
    }

    return cfg;
}

// MARK: - 快捷键持久化单元测试

test "resolveRepoKeymapPath locates keymap.json next to build.zig" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const path = try resolveRepoKeymapPath(gpa, io);
    defer gpa.free(path);

    // 路径必须以 /keymap.json 结尾，且同级目录存在 build.zig
    try std.testing.expect(std.mem.endsWith(u8, path, KEYMAP_FILE_NAME));
    if (std.Io.Dir.path.dirname(path)) |dir| {
        try std.testing.expect(dirHasBuildZig(gpa, io, dir));
    }
}

test "saveConfigToPath and loadConfigFromPath roundtrip custom, cleared and empty bindings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 构造临时目录下的绝对测试路径
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const test_path = try std.Io.Dir.path.join(gpa, &.{ dir_buf[0..dir_len], KEYMAP_FILE_NAME });
    defer gpa.free(test_path);

    // 文件尚不存在时应回落出厂默认配置
    const missing = loadConfigFromPath(gpa, io, test_path);
    try std.testing.expectEqual(@as(?KeyModifier, .shift), missing.selection_modifier);
    try std.testing.expect(missing.get(.duplicate_line) != null);

    // 修改一条快捷键、清空一条快捷键并切换 selectionModifier 后保存并重读
    var cfg = KeymapConfig.initDefault();
    cfg.selection_modifier = .alt;
    cfg.set(.duplicate_line, .{ .code = .k, .modifiers = .{ .ctrl = true, .meta = true } });
    cfg.set(.delete_line, null);
    try saveConfigToPath(gpa, io, test_path, &cfg);

    const loaded = loadConfigFromPath(gpa, io, test_path);
    try std.testing.expectEqual(@as(?KeyModifier, .alt), loaded.selection_modifier);
    try std.testing.expect(loaded.get(.delete_line) == null);
    const dup = loaded.get(.duplicate_line).?;
    try std.testing.expectEqual(KeyCode.k, dup.code);
    try std.testing.expect(dup.modifiers.ctrl and dup.modifiers.meta and !dup.modifiers.shift);

    // 清空全部快捷键后持久化重读仍保持全空
    const empty_cfg = KeymapConfig.initEmpty();
    try saveConfigToPath(gpa, io, test_path, &empty_cfg);
    const loaded_empty = loadConfigFromPath(gpa, io, test_path);
    try std.testing.expect(loaded_empty.selection_modifier == null);
    try std.testing.expect(loaded_empty.get(.open_find) == null);
    try std.testing.expect(loaded_empty.get(.collapse_to_single_cursor) == null);
}
