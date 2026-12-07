// src/keymap.zig
// 编辑器快捷键映射表（SSOT）、物理键码匹配引擎、跳转选中叠加逻辑与冲突检测（全量逐行中文注释）

const std = @import("std");
const model = @import("model.zig");

const CommandGroup = model.CommandGroup;
const CommandId = model.CommandId;
const CommandSpec = model.CommandSpec;
const KeyBinding = model.KeyBinding;
const KeyCode = model.KeyCode;
const KeyEventInput = model.KeyEventInput;
const KeyModifier = model.KeyModifier;
const LanguageCapabilities = model.LanguageCapabilities;
const MatchedCommand = model.MatchedCommand;
const ModifierSet = model.ModifierSet;

/// 右侧快捷键边栏的分组渲染顺序
pub const COMMAND_GROUP_ORDER = [_]CommandGroup{
    .navigation,
    .line_edit,
    .multi_cursor,
    .ast_and_bracket,
    .search_replace,
};

/// 构造默认快捷键条目的辅助函数
fn kb(code: KeyCode, modifiers: ModifierSet) KeyBinding {
    // 直接组装按键码与修饰键位掩码
    return .{ .code = code, .modifiers = modifiers };
}

/// 全部 33 条对齐 IDEA 行为规范的命令定义（与 keyshorts/spec 完全一致）
pub const COMMAND_SPECS = [_]CommandSpec{
    // 通用控制
    .{
        .id = .collapse_to_single_cursor,
        .group = .general,
        .title = "取消选区/多光标",
        .default_mac_binding = kb(.escape, .{}),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    // 光标与词导航
    .{
        .id = .move_to_line_start,
        .group = .navigation,
        .title = "跳到行首",
        .default_mac_binding = kb(.left, .{ .meta = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .move_to_line_end,
        .group = .navigation,
        .title = "跳到行尾",
        .default_mac_binding = kb(.right, .{ .meta = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .move_to_file_start,
        .group = .navigation,
        .title = "跳到文件头",
        .default_mac_binding = kb(.up, .{ .meta = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .move_to_file_end,
        .group = .navigation,
        .title = "跳到文件尾",
        .default_mac_binding = kb(.down, .{ .meta = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .move_word_left,
        .group = .navigation,
        .title = "前跳一个词",
        .default_mac_binding = kb(.left, .{ .alt = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .move_word_right,
        .group = .navigation,
        .title = "后跳一个词",
        .default_mac_binding = kb(.right, .{ .alt = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .goto_line,
        .group = .navigation,
        .title = "跳转到指定行",
        .default_mac_binding = kb(.g, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = false,
    },
    // 行编辑
    .{
        .id = .delete_line,
        .group = .line_edit,
        .title = "删除当前行",
        .default_mac_binding = kb(.y, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .duplicate_line,
        .group = .line_edit,
        .title = "复制行到下方",
        .default_mac_binding = kb(.d, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .split_line,
        .group = .line_edit,
        .title = "折成两行但光标不变",
        .default_mac_binding = kb(.enter, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .join_lines,
        .group = .line_edit,
        .title = "合并相邻两行",
        .default_mac_binding = kb(.j, .{ .shift = true, .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .insert_line_below,
        .group = .line_edit,
        .title = "下方插入新行",
        .default_mac_binding = kb(.enter, .{ .shift = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .insert_line_above,
        .group = .line_edit,
        .title = "上方插入新行",
        .default_mac_binding = kb(.enter, .{ .shift = true, .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .move_line_up,
        .group = .line_edit,
        .title = "向上移动行",
        .default_mac_binding = kb(.up, .{ .alt = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .move_line_down,
        .group = .line_edit,
        .title = "向下移动行",
        .default_mac_binding = kb(.down, .{ .alt = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .toggle_line_comment,
        .group = .line_edit,
        .title = "注释/取消注释",
        .default_mac_binding = kb(.slash, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
        .required_feature = .comment,
    },
    .{
        .id = .format_code,
        .group = .line_edit,
        .title = "格式化代码",
        .default_mac_binding = kb(.l, .{ .alt = true, .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
        .required_feature = .format,
    },
    // 多光标
    .{
        .id = .clone_caret_below,
        .group = .multi_cursor,
        .title = "向下增/收列光标",
        .default_mac_binding = kb(.down, .{ .ctrl = true, .shift = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .clone_caret_above,
        .group = .multi_cursor,
        .title = "向上增/收列光标",
        .default_mac_binding = kb(.up, .{ .ctrl = true, .shift = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .select_next_occurrence,
        .group = .multi_cursor,
        .title = "选中下一个匹配",
        .default_mac_binding = kb(.g, .{ .ctrl = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .unselect_occurrence,
        .group = .multi_cursor,
        .title = "回退上一个匹配",
        .default_mac_binding = kb(.g, .{ .ctrl = true, .shift = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .select_all_occurrences,
        .group = .multi_cursor,
        .title = "选中全部匹配",
        .default_mac_binding = kb(.g, .{ .ctrl = true, .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    // AST 与括号
    .{
        .id = .expand_selection,
        .group = .ast_and_bracket,
        .title = "AST 扩大选区",
        .plain_title = "扩大选区",
        .default_mac_binding = kb(.e, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .shrink_selection,
        .group = .ast_and_bracket,
        .title = "AST 缩小选区",
        .plain_title = "缩小选区",
        .default_mac_binding = kb(.e, .{ .shift = true, .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .jump_to_enclosing_open_bracket,
        .group = .ast_and_bracket,
        .title = "跳到外层左括号",
        .default_mac_binding = kb(.left_bracket, .{ .meta = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .jump_to_inner_bracket,
        .group = .ast_and_bracket,
        .title = "内收左括号",
        .default_mac_binding = kb(.left_bracket, .{ .shift = true, .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
    },
    .{
        .id = .jump_to_matching_bracket,
        .group = .ast_and_bracket,
        .title = "跳到匹配括号",
        .default_mac_binding = kb(.right_bracket, .{ .meta = true }),
        .supports_shift_selection = true,
        .requires_editor_focus = true,
    },
    .{
        .id = .show_outline,
        .group = .ast_and_bracket,
        .title = "显示大纲",
        .default_mac_binding = kb(.f12, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = false,
        .required_feature = .outline,
    },
    .{
        .id = .prev_outline_item,
        .group = .ast_and_bracket,
        .title = "上一个大纲字段",
        .default_mac_binding = kb(.up, .{ .ctrl = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
        .required_feature = .outline,
    },
    .{
        .id = .next_outline_item,
        .group = .ast_and_bracket,
        .title = "下一个大纲字段",
        .default_mac_binding = kb(.down, .{ .ctrl = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = true,
        .required_feature = .outline,
    },
    // 查找与替换
    .{
        .id = .open_find,
        .group = .search_replace,
        .title = "查找",
        .default_mac_binding = kb(.f, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = false,
    },
    .{
        .id = .open_replace,
        .group = .search_replace,
        .title = "替换",
        .default_mac_binding = kb(.r, .{ .meta = true }),
        .supports_shift_selection = false,
        .requires_editor_focus = false,
    },
};

/// 命令总数常量（应为 33）
pub const COMMAND_COUNT: usize = COMMAND_SPECS.len;

/// 全局取消键预设选项
pub const CancelKeyPreset = struct {
    // 展示文案
    label: []const u8,
    // 对应的物理快捷键绑定（null 表示关闭取消键）
    binding: ?KeyBinding,
};

/// 取消键下拉预设列表
pub const CANCEL_KEY_PRESETS = [_]CancelKeyPreset{
    .{ .label = "⎋ Esc", .binding = kb(.escape, .{}) },
    .{ .label = "⌃⎋", .binding = kb(.escape, .{ .ctrl = true }) },
    .{ .label = "⌥⎋", .binding = kb(.escape, .{ .alt = true }) },
    .{ .label = "⇧⎋", .binding = kb(.escape, .{ .shift = true }) },
    .{ .label = "无（关闭）", .binding = null },
};

/// 运行时可自定义快捷键配置表
pub const KeymapConfig = struct {
    // 按 CommandId 下标存储的物理键位（null 表示已清空未绑定）
    bindings: [COMMAND_COUNT]?KeyBinding,
    // 跳转时同时选中控制符（默认为 Shift，null 表示关闭）
    selection_modifier: ?KeyModifier = .shift,

    /// 创建出厂默认 macOS IDEA 快捷键配置
    pub fn initDefault() KeymapConfig {
        // 初始化全空数组并填充每条命令的默认键位
        var cfg = KeymapConfig{
            .bindings = [_]?KeyBinding{null} ** COMMAND_COUNT,
            .selection_modifier = .shift,
        };
        for (COMMAND_SPECS) |spec| {
            cfg.bindings[@intFromEnum(spec.id)] = spec.default_mac_binding;
        }
        return cfg;
    }

    /// 创建清空全部快捷键的配置（用于验证清空后所有自定义快捷键彻底失效）
    pub fn initEmpty() KeymapConfig {
        // 全部快捷键和跳转选中修饰键均置空
        return .{
            .bindings = [_]?KeyBinding{null} ** COMMAND_COUNT,
            .selection_modifier = null,
        };
    }

    /// 读取指定命令的当前键位绑定
    pub fn get(self: *const KeymapConfig, id: CommandId) ?KeyBinding {
        // 直接以枚举序数索引数组
        return self.bindings[@intFromEnum(id)];
    }

    /// 设置指定命令的新键位绑定
    pub fn set(self: *KeymapConfig, id: CommandId, binding: ?KeyBinding) void {
        // 覆盖对应槽位
        self.bindings[@intFromEnum(id)] = binding;
    }
};

/// 根据命令枚举查询静态规格描述
pub fn specFor(id: CommandId) CommandSpec {
    // 由于 COMMAND_SPECS 与 CommandId 序数一一对应，可先快速校验再回退扫描
    const idx = @intFromEnum(id);
    if (idx < COMMAND_SPECS.len and COMMAND_SPECS[idx].id == id) {
        return COMMAND_SPECS[idx];
    }
    for (COMMAND_SPECS) |spec| {
        if (spec.id == id) return spec;
    }
    unreachable;
}

/// 根据当前语言能力返回命令显示的中文标题
pub fn commandDisplayTitle(id: CommandId, caps: LanguageCapabilities) []const u8 {
    // 获取静态命令描述
    const spec = specFor(id);
    // 若无 AST 能力且存在纯文本替代标题则返回替代标题
    if (!caps.ast) {
        if (spec.plain_title) |pt| return pt;
    }
    return spec.title;
}

/// 判断命令在给定语言能力集合下是否启用
pub fn isCommandEnabled(id: CommandId, caps: LanguageCapabilities) bool {
    // 读取命令依赖的语言特性
    const spec = specFor(id);
    // 未声明特性依赖则始终可用
    const req = spec.required_feature orelse return true;
    // 校验当前语言是否满足对应能力
    return caps.supports(req);
}

/// 判断输入事件是否精确匹配指定绑定
pub fn matchesExact(binding: KeyBinding, input: KeyEventInput) bool {
    // 物理键码和修饰键集合都完全相等才命中
    return binding.code == input.code and binding.modifiers.eql(input.modifiers);
}

/// 剥离“跳转选中控制符”后判断是否命中光标跳转命令
pub fn matchesWithSelectionModifier(
    binding: KeyBinding,
    input: KeyEventInput,
    sel_mod: KeyModifier,
) bool {
    // 物理键码必须一致
    if (binding.code != input.code) return false;
    // 若绑定自身已经占用该修饰键，则不参与剥离以免掩盖精确绑定
    if (binding.modifiers.has(sel_mod)) return false;
    // 输入事件必须实际按下了该修饰键
    if (!input.modifiers.has(sel_mod)) return false;
    // 剥离跳转选中控制符后其余修饰键必须完全一致
    return binding.modifiers.eql(input.modifiers.without(sel_mod));
}

/// 在当前配置与语言能力裁剪下匹配物理键盘输入事件
pub fn matchCommand(
    config: *const KeymapConfig,
    input: KeyEventInput,
    caps: LanguageCapabilities,
) ?MatchedCommand {
    // 第一轮：优先进行精确匹配（保证 ⇧⌘[ 先命中“内收左括号”，而非拆成 ⌘[ + Shift）
    for (COMMAND_SPECS) |spec| {
        if (!isCommandEnabled(spec.id, caps)) continue;
        const binding = config.get(spec.id) orelse continue;
        if (matchesExact(binding, input)) {
            return .{ .command_id = spec.id, .extend_selection = false };
        }
    }

    // 第二轮：若启用了跳转选中控制符，则剥离它并匹配支持扩选的跳转命令
    if (config.selection_modifier) |sel_mod| {
        for (COMMAND_SPECS) |spec| {
            if (!spec.supports_shift_selection) continue;
            if (!isCommandEnabled(spec.id, caps)) continue;
            const binding = config.get(spec.id) orelse continue;
            if (matchesWithSelectionModifier(binding, input, sel_mod)) {
                return .{ .command_id = spec.id, .extend_selection = true };
            }
        }
    }

    return null;
}

/// 检测指定命令在当前启用命令集合中是否存在按键冲突（返回冲突数量并填充输出缓冲区）
pub fn findConflicts(
    config: *const KeymapConfig,
    target_id: CommandId,
    caps: LanguageCapabilities,
    out_buf: []CommandId,
) []CommandId {
    // 当前语言下未启用的命令不报冲突
    if (!isCommandEnabled(target_id, caps)) return out_buf[0..0];
    // 未绑定快捷键的命令不存在冲突
    const target_binding = config.get(target_id) orelse return out_buf[0..0];

    // 遍历其余已启用命令，收集键位完全相同的条目
    var count: usize = 0;
    for (COMMAND_SPECS) |spec| {
        if (spec.id == target_id) continue;
        if (!isCommandEnabled(spec.id, caps)) continue;
        const other = config.get(spec.id) orelse continue;
        if (KeyBinding.eql(target_binding, other)) {
            if (count < out_buf.len) {
                out_buf[count] = spec.id;
                count += 1;
            }
        }
    }
    return out_buf[0..count];
}

// MARK: - 单元测试

test "exact match takes priority over shift selection strip" {
    const cfg = KeymapConfig.initDefault();
    const caps = model.LanguageId.typescript.capabilities();

    // ⇧⌘[ 应精确命中 jump_to_inner_bracket 而非 jump_to_enclosing_open_bracket + extend
    const inner = matchCommand(&cfg, .{
        .code = .left_bracket,
        .modifiers = .{ .shift = true, .meta = true },
    }, caps);
    try std.testing.expect(inner != null);
    try std.testing.expectEqual(CommandId.jump_to_inner_bracket, inner.?.command_id);
    try std.testing.expect(!inner.?.extend_selection);

    // ⇧⌘] 应剥离 Shift 命中 jump_to_matching_bracket + extend_selection = true
    const match_ext = matchCommand(&cfg, .{
        .code = .right_bracket,
        .modifiers = .{ .shift = true, .meta = true },
    }, caps);
    try std.testing.expect(match_ext != null);
    try std.testing.expectEqual(CommandId.jump_to_matching_bracket, match_ext.?.command_id);
    try std.testing.expect(match_ext.?.extend_selection);
}

test "plain text disables comment outline and format commands" {
    const cfg = KeymapConfig.initDefault();
    const plain_caps = model.LanguageId.plain_text.capabilities();

    // 纯文本模式下 Cmd+/、Cmd+F12、Alt+Cmd+L 均应放行（返回 null）
    try std.testing.expect(matchCommand(&cfg, .{ .code = .slash, .modifiers = .{ .meta = true } }, plain_caps) == null);
    try std.testing.expect(matchCommand(&cfg, .{ .code = .f12, .modifiers = .{ .meta = true } }, plain_caps) == null);
    try std.testing.expect(matchCommand(&cfg, .{ .code = .l, .modifiers = .{ .alt = true, .meta = true } }, plain_caps) == null);
    // 而行操作如 Cmd+D 仍然有效
    const dup = matchCommand(&cfg, .{ .code = .d, .modifiers = .{ .meta = true } }, plain_caps);
    try std.testing.expect(dup != null);
    try std.testing.expectEqual(CommandId.duplicate_line, dup.?.command_id);
}

test "conflict detection identifies duplicate bindings" {
    var cfg = KeymapConfig.initDefault();
    const caps = model.LanguageId.typescript.capabilities();
    var buf: [8]CommandId = undefined;

    // 出厂默认下无冲突
    try std.testing.expectEqual(@as(usize, 0), findConflicts(&cfg, .duplicate_line, caps, &buf).len);

    // 把 delete_line 改成和 duplicate_line 一样的 Cmd+D 后应检出冲突
    cfg.set(.delete_line, kb(.d, .{ .meta = true }));
    const conflicts = findConflicts(&cfg, .duplicate_line, caps, &buf);
    try std.testing.expectEqual(@as(usize, 1), conflicts.len);
    try std.testing.expectEqual(CommandId.delete_line, conflicts[0]);
}
