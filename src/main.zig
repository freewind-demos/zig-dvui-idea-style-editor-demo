// src/main.zig
// 桌面 GUI 应用主入口：串联 DVUI 窗口生命周期、全局物理快捷键拦截、工具栏、搜索替换条、大纲弹窗与快捷键录制面板（全量逐行中文注释）

const std = @import("std");
const dvui = @import("dvui");
const core = @import("editor_core");
const editor_state = @import("editor_state.zig");
const editor_widget = @import("editor_widget.zig");

const model = core.model;
const keymap = core.keymap;
const doc_ops = core.document_ops;

const CommandId = model.CommandId;
const EditorState = editor_state.EditorState;
const KeyBinding = model.KeyBinding;
const KeyModifier = model.KeyModifier;
const LanguageId = model.LanguageId;

// 引用子模块内的单元测试，确保 `zig build test` 覆盖全部模块
comptime {
    _ = @import("language_ts.zig");
    _ = editor_state;
}

/// DVUI 应用配置与生命周期钩子
pub const dvui_app: dvui.App = .{
    .config = .{
        .options = .{
            .size = .{ .w = 1280.0, .h = 820.0 },
            .min_size = .{ .w = 860.0, .h = 560.0 },
            .title = "IDEA 风格编辑器 (Zig + DVUI + Tree-sitter)",
        },
    },
    .frameFn = appFrame,
    .initFn = appInit,
    .deinitFn = appDeinit,
};

/// 交给 DVUI 托管标准 main、panic 与日志函数
pub const main = dvui.App.main;
pub const panic = dvui.App.panic;
pub const std_options: std.Options = .{
    .logFn = dvui.App.logFn,
};

/// 全局编辑器状态指针与 CJK 字体状态
var g_state: ?EditorState = null;
var g_has_cjk_font: bool = false;
var g_last_dark_mode: bool = false;

/// 所有可选语言顺序列表
const ALL_LANGUAGES = [_]LanguageId{
    .typescript,
    .zig,
    .python,
    .go,
    .json,
    .plain_text,
};

/// 可选“跳转时同时选中”修饰键列表
const SELECTION_MOD_OPTIONS = [_]?KeyModifier{
    .shift,
    .ctrl,
    .alt,
    .meta,
    null,
};

/// 尝试从 macOS 系统字体目录加载包含完整中文与 macOS 按键符号的 TTF 字体
fn tryLoadSystemCjkFont(win: *dvui.Window) bool {
    const candidates = [_][]const u8{
        "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
        "/Library/Fonts/Arial Unicode.ttf",
    };

    for (candidates) |path| {
        const file = std.Io.Dir.openFileAbsolute(dvui.io, path, .{}) catch continue;
        defer file.close(dvui.io);
        var buf: [512]u8 = undefined;
        var reader = file.reader(dvui.io, &buf);
        const bytes = reader.interface.allocRemaining(win.gpa, .limited(40_000_000)) catch continue;
        dvui.addFont("EditorCJK", bytes, win.gpa) catch {
            win.gpa.free(bytes);
            continue;
        };
        return true;
    }
    return false;
}

/// 按深浅色开关生成同步配置了中文字体与代码等宽字体的 DVUI 主题
fn applyEditorTheme(win: *dvui.Window, dark: bool) void {
    var theme = if (dark) dvui.Theme.builtin.adwaita_dark else dvui.Theme.builtin.adwaita_light;
    if (g_has_cjk_font) {
        theme.font_body = dvui.Font.find(.{ .family = "EditorCJK", .size = 13.0 });
        theme.font_heading = dvui.Font.find(.{ .family = "EditorCJK", .size = 13.5, .weight = .normal });
        theme.font_title = dvui.Font.find(.{ .family = "EditorCJK", .size = 15.0, .weight = .normal });
    }
    // 使用 DVUI 内置真正的等宽字体 Vera Sans Mono 作为代码主字体
    theme.font_mono = dvui.Font.find(.{ .family = "Vera Sans Mono", .size = 13.5 });
    win.themeSet(theme);
}

/// 应用启动初始化：载入字体、配置主题并构建 EditorState
pub fn appInit(win: *dvui.Window) !void {
    g_has_cjk_font = tryLoadSystemCjkFont(win);
    const prefer_dark = (win.backend.preferredColorScheme() orelse .light) == .dark;
    g_last_dark_mode = prefer_dark;
    applyEditorTheme(win, prefer_dark);

    g_state = try EditorState.init(win.gpa);
    g_state.?.dark_mode = prefer_dark;
}

/// 应用退出清理：释放状态机与 Tree-sitter 内存
pub fn appDeinit(win: *dvui.Window) void {
    _ = win;
    if (g_state) |*s| {
        s.deinit();
        g_state = null;
    }
}

/// 单帧主渲染与事件分发入口
pub fn appFrame() !dvui.App.Result {
    const state = &(g_state orelse return .ok);

    // 同步深浅色主题切换
    if (g_last_dark_mode != state.dark_mode) {
        g_last_dark_mode = state.dark_mode;
        applyEditorTheme(dvui.currentWindow(), state.dark_mode);
    }

    // 1. 优先执行全局物理快捷键拦截（捕获快捷键录制、Esc 优先级与 33 条 IDEA 快捷键）
    var suppress_text_input = false;
    for (dvui.events()) |*e| {
        if (e.handled) continue;
        switch (e.evt) {
            .key => |ke| {
                if (ke.action == .up) continue;
                const key_code = editor_widget.dvuiKeyToKeyCode(ke.code) orelse continue;
                const mods = editor_widget.dvuiModToSet(ke.mod);
                if (try state.handleGlobalKeyDown(.{ .code = key_code, .modifiers = mods })) {
                    e.handle(@src(), dvui.currentWindow().data());
                    suppress_text_input = true;
                }
            },
            .text => {
                // 若正在录制快捷键或本帧刚消费过快捷键，阻止字符误输入到焦点框
                if (state.recording_command != null or suppress_text_input) {
                    e.handled = true;
                }
            },
            else => {},
        }
    }

    // 2. 整体垂直工作区外壳
    var shell = dvui.box(@src(), .{}, .{
        .expand = .both,
        .padding = dvui.Rect.all(10.0),
        .style = .window,
        .background = true,
    });
    defer shell.deinit();

    // 顶部状态与动作条
    try renderTopBar(state);

    // 按需显示内嵌跳转到行输入条或查找替换条
    if (state.active_overlay == .goto_line) {
        try renderGotoLineBar(state);
    } else if (state.active_overlay == .find or state.active_overlay == .replace) {
        try renderSearchBar(state);
    }

    // 主工作区：左侧自研代码编辑器 + 右侧紧凑快捷键面板
    {
        var workspace = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .both,
            .margin = .{ .y = 8.0 },
        });
        defer workspace.deinit();

        {
            var left_pane = dvui.box(@src(), .{}, .{
                .expand = .both,
                .margin = .{ .w = 10.0 },
            });
            defer left_pane.deinit();
            try editor_widget.renderEditorSurface(state, g_has_cjk_font, suppress_text_input);
        }

        try renderKeymapSidebar(state);
    }

    // 悬浮文件大纲弹窗
    if (state.active_overlay == .outline) {
        try renderOutlineModal(state);
    }

    return .ok;
}

/// 渲染顶部状态指示与快捷功能工具栏
fn renderTopBar(state: *EditorState) !void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = .{ .x = 4.0, .y = 2.0 },
    });
    defer bar.deinit();

    const primary = state.primarySelection();
    const lc = doc_ops.lineAndColumn(state.text, primary.active);
    const caps = state.language.capabilities();
    const ast_type = state.analyzer.currentNodeType(primary);

    // 行列坐标指示
    dvui.label(@src(), "Ln {d}, Col {d}", .{ lc.line + 1, lc.column + 1 }, .{
        .gravity_y = 0.5,
        .margin = .{ .w = 8.0 },
    });

    // 多光标计数徽章
    const multi_bg = if (state.selections.len > 1) dvui.themeGet().highlight.fill else dvui.themeGet().control.fill;
    const multi_fg = if (state.selections.len > 1) dvui.themeGet().highlight.text else dvui.themeGet().control.text;
    dvui.label(@src(), "光标 {d}", .{state.selections.len}, .{
        .gravity_y = 0.5,
        .background = true,
        .color_fill = if (multi_bg) |c| .{ .color = c } else null,
        .color_text = if (multi_fg) |c| .{ .color = c } else null,
        .corners = .all(5.0),
        .padding = .{ .x = 7.0, .y = 2.0 },
        .margin = .{ .w = 8.0 },
    });

    // 当前 AST 节点类型或文本区间提示
    dvui.label(@src(), "{s}: {s}", .{
        if (caps.ast) "AST" else "区间",
        ast_type,
    }, .{
        .gravity_y = 0.5,
        .font = dvui.Font.theme(.mono).withSize(12.0),
        .margin = .{ .w = 10.0 },
    });

    // 最近一次执行命令反馈
    dvui.label(@src(), "{s}", .{state.actionTitle()}, .{
        .gravity_y = 0.5,
        .color_text = .{ .color = dvui.themeGet().text.opacity(0.68) },
    });

    // 右侧弹性占位
    _ = dvui.spacer(@src(), .{ .expand = .horizontal });

    // 语言切换下拉框
    const lang_labels: [ALL_LANGUAGES.len][]const u8 = comptime blk: {
        var arr: [ALL_LANGUAGES.len][]const u8 = undefined;
        for (ALL_LANGUAGES, 0..) |l, idx| arr[idx] = l.label();
        break :blk arr;
    };
    var lang_choice: usize = @intFromEnum(state.language);
    if (dvui.dropdown(@src(), &lang_labels, .{ .choice = &lang_choice }, .{}, .{
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 150.0 },
        .margin = .{ .w = 6.0 },
    })) {
        try state.changeLanguage(ALL_LANGUAGES[lang_choice]);
    }

    // 仅在当前语言支持大纲能力时显示“大纲”按钮
    if (caps.outline) {
        if (dvui.button(@src(), "大纲", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 4.0 } })) {
            try state.executeCommand(.show_outline, true, false);
        }
    }

    if (dvui.button(@src(), "查找", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 4.0 } })) {
        try state.executeCommand(.open_find, true, false);
    }

    if (dvui.button(@src(), "替换", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 4.0 } })) {
        try state.executeCommand(.open_replace, true, false);
    }

    if (dvui.button(@src(), "重置", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 4.0 } })) {
        try state.resetSample();
    }

    if (dvui.button(@src(), if (state.dark_mode) "浅色" else "深色", .{}, .{ .gravity_y = 0.5 })) {
        state.dark_mode = !state.dark_mode;
    }
}

/// 渲染内嵌跳转到指定行输入条
fn renderGotoLineBar(state: *EditorState) !void {
    var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .style = .control,
        .corners = .all(7.0),
        .border = dvui.Rect.all(1.0),
        .padding = dvui.Rect.all(6.0),
        .margin = .{ .y = 6.0 },
    });
    defer box.deinit();

    const last_tick = dvui.dataGetPtrDefault(null, box.data().id, "goto_tick", u64, 0);

    dvui.label(@src(), "行:列", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 6.0 } });

    var te: dvui.TextEntryWidget = undefined;
    te.init(@src(), .{ .placeholder = "如 18 或 18:5" }, .{
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 160.0 },
        .margin = .{ .w = 8.0 },
    });
    defer te.deinit();

    if (last_tick.* != state.overlay_focus_tick) {
        last_tick.* = state.overlay_focus_tick;
        te.textSet(state.gotoQuery(), true);
        dvui.focusWidget(te.data().id, null, null);
    }

    te.processEvents();
    te.draw();

    const cur = te.getText();
    const copy_len = @min(cur.len, state.goto_buf.len);
    @memcpy(state.goto_buf[0..copy_len], cur[0..copy_len]);
    state.goto_len = copy_len;

    dvui.label(@src(), "共 {d} 行", .{@max(1, state.line_bounds.len)}, .{
        .gravity_y = 0.5,
        .margin = .{ .w = 8.0 },
    });

    if (dvui.button(@src(), "跳转", .{}, .{ .gravity_y = 0.5 }) or te.enter_pressed) {
        try state.submitGotoLine();
    }

    _ = dvui.spacer(@src(), .{ .expand = .horizontal });

    if (dvui.button(@src(), "✕", .{}, .{ .gravity_y = 0.5 })) {
        state.closeOverlay();
    }
}

/// 渲染内嵌查找与替换栏
fn renderSearchBar(state: *EditorState) !void {
    var outer = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .background = true,
        .style = .control,
        .corners = .all(7.0),
        .border = dvui.Rect.all(1.0),
        .padding = dvui.Rect.all(6.0),
        .margin = .{ .y = 6.0 },
    });
    defer outer.deinit();

    const last_tick = dvui.dataGetPtrDefault(null, outer.data().id, "find_tick", u64, 0);

    // 第一行：查找输入框 + 匹配计数 + 上一条/下一条 + 替换模式切换
    {
        var row1 = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row1.deinit();

        var te_find: dvui.TextEntryWidget = undefined;
        te_find.init(@src(), .{ .placeholder = "查找..." }, .{
            .gravity_y = 0.5,
            .min_size_content = .{ .w = 220.0 },
            .margin = .{ .w = 6.0 },
        });
        defer te_find.deinit();

        if (last_tick.* != state.overlay_focus_tick) {
            last_tick.* = state.overlay_focus_tick;
            te_find.textSet(state.findQuery(), true);
            dvui.focusWidget(te_find.data().id, null, null);
        }

        // 检查是否在输入框上按下了 Shift+Enter（上一个匹配）
        var shift_enter = false;
        for (dvui.events()) |*e| {
            if (!dvui.eventMatchSimple(e, te_find.data())) continue;
            if (e.evt == .key and e.evt.key.action == .down and
                (e.evt.key.code == .enter or e.evt.key.code == .kp_enter) and e.evt.key.mod.shift())
            {
                shift_enter = true;
            }
        }

        te_find.processEvents();
        te_find.draw();

        if (te_find.text_changed) {
            const q = te_find.getText();
            const n = @min(q.len, state.find_buf.len);
            @memcpy(state.find_buf[0..n], q[0..n]);
            state.find_len = n;
            state.refreshSearchMatches(true);
        }

        if (te_find.enter_pressed) {
            state.stepSearchMatch(!shift_enter);
        }

        // 匹配计数展示
        if (state.findQuery().len == 0) {
            dvui.label(@src(), "0 / 0", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 6.0 } });
        } else if (state.search_matches.len == 0) {
            dvui.label(@src(), "无匹配", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 6.0 } });
        } else {
            const idx_display = (state.active_search_idx orelse 0) + 1;
            dvui.label(@src(), "{d} / {d}", .{ idx_display, state.search_matches.len }, .{
                .gravity_y = 0.5,
                .margin = .{ .w = 6.0 },
            });
        }

        if (dvui.button(@src(), "↑", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 4.0 } })) {
            state.stepSearchMatch(false);
        }
        if (dvui.button(@src(), "↓", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 6.0 } })) {
            state.stepSearchMatch(true);
        }
        if (dvui.button(@src(), if (state.active_overlay == .replace) "收起替换" else "替换", .{}, .{
            .gravity_y = 0.5,
        })) {
            state.active_overlay = if (state.active_overlay == .replace) .find else .replace;
        }

        _ = dvui.spacer(@src(), .{ .expand = .horizontal });

        if (dvui.button(@src(), "✕", .{}, .{ .gravity_y = 0.5 })) {
            state.closeOverlay();
        }
    }

    // 第二行：替换输入框与替换/全部替换按钮
    if (state.active_overlay == .replace) {
        var row2 = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .margin = .{ .y = 6.0 },
        });
        defer row2.deinit();

        var te_rep: dvui.TextEntryWidget = undefined;
        te_rep.init(@src(), .{ .placeholder = "替换为..." }, .{
            .gravity_y = 0.5,
            .min_size_content = .{ .w = 220.0 },
            .margin = .{ .w = 6.0 },
        });
        defer te_rep.deinit();

        te_rep.processEvents();
        te_rep.draw();

        if (te_rep.text_changed) {
            const rq = te_rep.getText();
            const n = @min(rq.len, state.replace_buf.len);
            @memcpy(state.replace_buf[0..n], rq[0..n]);
            state.replace_len = n;
        }

        if (dvui.button(@src(), "替换", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 4.0 } }) or te_rep.enter_pressed) {
            try state.replaceCurrentMatch();
        }
        if (dvui.button(@src(), "全部替换", .{}, .{ .gravity_y = 0.5 })) {
            try state.replaceAllMatches();
        }
    }
}

/// 渲染右侧紧凑快捷键速览与就地实时录制面板
fn renderKeymapSidebar(state: *EditorState) !void {
    var panel = dvui.box(@src(), .{}, .{
        .expand = .vertical,
        .min_size_content = .{ .w = 315.0 },
        .max_size_content = .width(315.0),
        .background = true,
        .style = .content,
        .border = dvui.Rect.all(1.0),
        .corners = .all(8.0),
        .padding = dvui.Rect.all(8.0),
    });
    defer panel.deinit();

    const caps = state.language.capabilities();

    // 面板顶部：通用控制 + 清空全部 / 恢复默认
    {
        var hdr = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .margin = .{ .h = 6.0 },
        });
        defer hdr.deinit();

        dvui.label(@src(), "通用控制", .{}, .{
            .gravity_y = 0.5,
            .font = dvui.Font.theme(.heading),
        });
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });

        if (dvui.button(@src(), "清空全部", .{}, .{ .gravity_y = 0.5, .margin = .{ .w = 4.0 } })) {
            state.recording_command = null;
            state.keymap_cfg = keymap.KeymapConfig.initEmpty();
            state.editor_focused = true;
            state.editor_focus_tick +%= 1;
        }
        if (dvui.button(@src(), "恢复默认", .{}, .{ .gravity_y = 0.5 })) {
            state.recording_command = null;
            state.keymap_cfg = keymap.KeymapConfig.initDefault();
            state.editor_focused = true;
            state.editor_focus_tick +%= 1;
        }
    }

    // 跳转时同时选中修饰键下拉配置
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .margin = .{ .h = 4.0 },
        });
        defer row.deinit();

        dvui.label(@src(), "跳转时同时选中", .{}, .{ .gravity_y = 0.5 });
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });

        const mod_labels = [_][]const u8{ "⇧ Shift", "⌃ Control", "⌥ Option", "⌘ Command", "无（关闭）" };
        var sel_idx: usize = 4;
        for (SELECTION_MOD_OPTIONS, 0..) |opt, idx| {
            if (opt == state.keymap_cfg.selection_modifier) {
                sel_idx = idx;
                break;
            }
        }
        if (dvui.dropdown(@src(), &mod_labels, .{ .choice = &sel_idx }, .{}, .{
            .min_size_content = .{ .w = 108.0 },
        })) {
            state.keymap_cfg.selection_modifier = SELECTION_MOD_OPTIONS[sel_idx];
            state.editor_focused = true;
            state.editor_focus_tick +%= 1;
        }
    }

    // 取消选区/多光标预设下拉配置
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .margin = .{ .h = 8.0 },
        });
        defer row.deinit();

        if (dvui.button(@src(), "取消选区/多光标", .{}, .{ .gravity_y = 0.5 })) {
            try state.executeCommand(.collapse_to_single_cursor, true, false);
        }
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });

        const cancel_labels: [keymap.CANCEL_KEY_PRESETS.len][]const u8 = comptime blk: {
            var arr: [keymap.CANCEL_KEY_PRESETS.len][]const u8 = undefined;
            for (keymap.CANCEL_KEY_PRESETS, 0..) |p, idx| arr[idx] = p.label;
            break :blk arr;
        };
        const cur_cancel = state.keymap_cfg.get(.collapse_to_single_cursor);
        var cancel_idx: usize = keymap.CANCEL_KEY_PRESETS.len - 1;
        for (keymap.CANCEL_KEY_PRESETS, 0..) |preset, idx| {
            if (preset.binding == null and cur_cancel == null) {
                cancel_idx = idx;
                break;
            }
            if (preset.binding != null and cur_cancel != null and KeyBinding.eql(preset.binding.?, cur_cancel.?)) {
                cancel_idx = idx;
                break;
            }
        }
        if (dvui.dropdown(@src(), &cancel_labels, .{ .choice = &cancel_idx }, .{}, .{
            .min_size_content = .{ .w = 108.0 },
        })) {
            state.keymap_cfg.set(.collapse_to_single_cursor, keymap.CANCEL_KEY_PRESETS[cancel_idx].binding);
            state.editor_focused = true;
            state.editor_focus_tick +%= 1;
        }
    }

    // 可滚动命令分组清单（按当前语言能力自动裁剪不可用命令）
    var scroll = dvui.scrollArea(@src(), .{}, .{
        .expand = .both,
        .background = false,
    });
    defer scroll.deinit();

    for (keymap.COMMAND_GROUP_ORDER) |group| {
        // 先检查该分组下是否有在当前语言启用的命令
        var has_any = false;
        for (keymap.COMMAND_SPECS) |spec| {
            if (spec.group == group and keymap.isCommandEnabled(spec.id, caps)) {
                has_any = true;
                break;
            }
        }
        if (!has_any) continue;

        dvui.label(@src(), "{s}", .{group.title(caps.ast)}, .{
            .id_extra = @intFromEnum(group),
            .font = dvui.Font.theme(.heading).withSize(12.0),
            .color_text = .{ .color = dvui.themeGet().text.opacity(0.65) },
            .margin = .{ .y = 6.0, .h = 2.0 },
        });

        for (keymap.COMMAND_SPECS) |spec| {
            if (spec.group != group) continue;
            if (!keymap.isCommandEnabled(spec.id, caps)) continue;

            const id_extra = @intFromEnum(spec.id);
            const is_recording = (state.recording_command != null and state.recording_command.? == spec.id);
            var conflict_buf: [8]CommandId = undefined;
            const conflicts = keymap.findConflicts(&state.keymap_cfg, spec.id, caps, &conflict_buf);

            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = id_extra,
                .expand = .horizontal,
                .margin = .{ .h = 2.0 },
            });
            defer row.deinit();

            // 左侧命令标题按钮：直接点击触发该命令
            const cmd_title = keymap.commandDisplayTitle(spec.id, caps);
            if (dvui.button(@src(), cmd_title, .{}, .{
                .id_extra = id_extra,
                .gravity_y = 0.5,
                .padding = .{ .x = 6.0, .y = 3.0 },
            })) {
                try state.executeCommand(spec.id, true, false);
            }

            _ = dvui.spacer(@src(), .{ .expand = .horizontal });

            // 冲突标记（与其它同级可用命令撞键时亮橙色警告）
            if (conflicts.len > 0) {
                dvui.label(@src(), "⚠", .{}, .{
                    .id_extra = id_extra,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = dvui.Color.fromHex("f59e0b") },
                    .margin = .{ .w = 4.0 },
                });
            }

            // 右侧快捷键徽章：点击进入实时录制态，录制时可取消或点 ✕ 清空
            if (is_recording) {
                if (dvui.button(@src(), "请按键...", .{}, .{
                    .id_extra = id_extra,
                    .gravity_y = 0.5,
                    .style = .highlight,
                    .padding = .{ .x = 6.0, .y = 3.0 },
                    .margin = .{ .w = 3.0 },
                })) {
                    state.recording_command = null;
                }
                if (dvui.button(@src(), "✕", .{}, .{
                    .id_extra = id_extra,
                    .gravity_y = 0.5,
                    .padding = .{ .x = 5.0, .y = 3.0 },
                })) {
                    state.recording_command = null;
                    state.keymap_cfg.set(spec.id, null);
                }
            } else {
                var kb_buf: [32]u8 = undefined;
                const kb_text: []const u8 = if (state.keymap_cfg.get(spec.id)) |b|
                    b.formatBuf(&kb_buf)
                else
                    "-";
                if (dvui.button(@src(), kb_text, .{}, .{
                    .id_extra = id_extra,
                    .gravity_y = 0.5,
                    .padding = .{ .x = 7.0, .y = 3.0 },
                })) {
                    state.recording_command = spec.id;
                }
            }
        }
    }
}

/// 渲染无搜索框的文件大纲悬浮弹窗（支持键盘 ↑/↓/Enter/Esc 导航与点击跳转）
fn renderOutlineModal(state: *EditorState) !void {
    const items = state.analyzer.outline_items;
    var fw = dvui.floatingWindow(@src(), .{
        .modal = true,
        .resize = .none,
    }, .{
        .min_size_content = .{ .w = 430.0, .h = 380.0 },
        .max_size_content = .{ .w = 460.0, .h = 460.0 },
    });
    defer fw.deinit();

    // 处理大纲弹窗内上下选择、回车跳转与 Esc 关闭
    for (dvui.events()) |*e| {
        if (e.handled) continue;
        if (e.evt == .key and (e.evt.key.action == .down or e.evt.key.action == .repeat)) {
            switch (e.evt.key.code) {
                .escape => {
                    e.handle(@src(), fw.data());
                    state.closeOverlay();
                    return;
                },
                .down => {
                    e.handle(@src(), fw.data());
                    if (items.len > 0) {
                        state.outline_active_idx = (state.outline_active_idx + 1) % items.len;
                    }
                },
                .up => {
                    e.handle(@src(), fw.data());
                    if (items.len > 0) {
                        state.outline_active_idx = (state.outline_active_idx + items.len - 1) % items.len;
                    }
                },
                .enter, .kp_enter => {
                    e.handle(@src(), fw.data());
                    if (state.outline_active_idx < items.len) {
                        try state.selectOutlineItem(state.outline_active_idx);
                    }
                    return;
                },
                else => {},
            }
        }
    }

    var kb_buf: [32]u8 = undefined;
    const sc_label: []const u8 = if (state.keymap_cfg.get(.show_outline)) |b|
        b.formatBuf(&kb_buf)
    else
        "";

    var open_flag = true;
    var hdr_buf: [128]u8 = undefined;
    const hdr_title = std.fmt.bufPrint(&hdr_buf, "文件大纲 - {s} {s}", .{ state.language.fileName(), sc_label }) catch "文件大纲";
    fw.dragAreaSet(dvui.windowHeader(hdr_title, "", &open_flag));
    if (!open_flag) {
        state.closeOverlay();
        return;
    }

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = false });
    defer scroll.deinit();

    if (items.len == 0) {
        dvui.label(@src(), "当前文档暂无大纲符号", .{}, .{ .padding = dvui.Rect.all(14.0) });
        return;
    }

    for (items, 0..) |item, idx| {
        const is_active = (idx == state.outline_active_idx);
        var line_buf: [192]u8 = undefined;
        const row_label = std.fmt.bufPrint(&line_buf, "[{s}] {s}   :{d}", .{
            item.kind.badge(),
            item.name,
            item.line,
        }) catch item.name;

        if (dvui.button(@src(), row_label, .{}, .{
            .id_extra = idx,
            .expand = .horizontal,
            .style = if (is_active) .highlight else .control,
            .margin = .{ .x = @as(f32, @floatFromInt(item.depth)) * 16.0, .h = 2.0 },
            .padding = .{ .x = 8.0, .y = 5.0 },
        })) {
            try state.selectOutlineItem(idx);
            return;
        }
    }
}
