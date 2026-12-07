// src/editor_state.zig
// 编辑器统一状态容器：串联文档编辑、Tree-sitter 分析、可逆多光标栈、撤销/重做、查找替换、大纲与快捷键录制（全量逐行中文注释）

const std = @import("std");
const core = @import("editor_core");
const lang_ts = @import("language_ts.zig");

const model = core.model;
const keymap = core.keymap;
const keymap_store = core.keymap_store;
const doc_ops = core.document_ops;
const samples = core.samples;

const ActiveOverlay = model.ActiveOverlay;
const ColumnCaretAnchor = model.ColumnCaretAnchor;
const CommandId = model.CommandId;
const KeyBinding = model.KeyBinding;
const KeyEventInput = model.KeyEventInput;
const KeymapConfig = keymap.KeymapConfig;
const LanguageAnalyzer = lang_ts.LanguageAnalyzer;
const LanguageId = model.LanguageId;
const SelectionRange = model.SelectionRange;
const TextRange = model.TextRange;
const UndoSnapshot = model.UndoSnapshot;

/// 撤销历史最大步数
const MAX_HISTORY_SIZE: usize = 200;

/// 暂存栈清理策略枚举
pub const KeepStack = enum {
    none,
    column,
    selection,
    bracket,
    occurrence,
};

/// 编辑器运行时全量状态
pub const EditorState = struct {
    // 通用内存分配器
    allocator: std.mem.Allocator,
    // 当前语言模式
    language: LanguageId,
    // Tree-sitter 分析器
    analyzer: LanguageAnalyzer,
    // 当前文档全部 UTF-8 字节内容
    text: []u8,
    // 当前归一化的多光标/多选区列表
    selections: []SelectionRange,
    // 编辑器画布是否拥有焦点
    editor_focused: bool = true,
    // 顶部栏显示最近一次触发的动作描述缓冲
    action_buf: [128]u8 = undefined,
    action_len: usize = 0,
    // 撤销与重做快照栈
    undo_stack: std.ArrayList(UndoSnapshot) = .empty,
    redo_stack: std.ArrayList(UndoSnapshot) = .empty,
    // 最近一次单字符输入时间戳（纳秒），用于合并连续输入快照
    last_typing_ms: i64 = 0,
    // 四套可逆导航栈
    column_anchor: ?ColumnCaretAnchor = null,
    selection_history: std.ArrayList(SelectionRange) = .empty,
    bracket_history: std.ArrayList(SelectionRange) = .empty,
    occurrence_history: std.ArrayList([]SelectionRange) = .empty,
    // 浮层与输入条状态
    active_overlay: ActiveOverlay = .none,
    find_buf: [256]u8 = undefined,
    find_len: usize = 0,
    replace_buf: [256]u8 = undefined,
    replace_len: usize = 0,
    search_matches: []TextRange = &.{},
    active_search_idx: ?usize = null,
    goto_buf: [64]u8 = undefined,
    goto_len: usize = 0,
    outline_active_idx: usize = 0,
    // 浮层输入框聚焦请求标志（每递增一次通知 UI 聚焦并全选对应输入框）
    overlay_focus_tick: u64 = 0,
    editor_focus_tick: u64 = 1,
    // 快捷键映射配置、仓库级持久化句柄与当前正在录制的命令
    keymap_cfg: KeymapConfig,
    io: ?std.Io = null,
    keymap_path: ?[]u8 = null,
    recording_command: ?CommandId = null,
    // 派生渲染缓存：行边界、同词高亮与匹配括号框
    line_bounds: []TextRange = &.{},
    occurrence_ranges: []TextRange = &.{},
    bracket_highlights: [2]TextRange = undefined,
    bracket_highlight_count: usize = 0,
    // 视图光标微调脉冲（每次编辑或跳转递增，用于通知编辑器重置闪烁相位并滚入视野）
    caret_epoch: u64 = 0,
    // 深浅色主题偏好（默认浅色，可随时切换）
    dark_mode: bool = false,

    /// 初始化纯内存编辑器状态（供无需文件持久化的单元测试使用）
    pub fn init(allocator: std.mem.Allocator) !EditorState {
        return initWithKeymapPath(allocator, null, null);
    }

    /// 初始化带仓库根目录 keymap.json 自动加载与持久化的编辑器状态（供桌面 GUI 使用）
    pub fn initPersistent(allocator: std.mem.Allocator, io: std.Io) !EditorState {
        const resolved_path = try keymap_store.resolveRepoKeymapPath(allocator, io);
        defer allocator.free(resolved_path);
        return initWithKeymapPath(allocator, io, resolved_path);
    }

    /// 初始化编辑器状态：可选指定 Io 与 keymap.json 路径，加载已保存的快捷键配置
    pub fn initWithKeymapPath(allocator: std.mem.Allocator, io_opt: ?std.Io, keymap_path_opt: ?[]const u8) !EditorState {
        const init_lang = LanguageId.typescript;
        const init_text = try allocator.dupe(u8, samples.sampleForLanguage(init_lang));
        errdefer allocator.free(init_text);

        var init_sels = try allocator.alloc(SelectionRange, 1);
        init_sels[0] = SelectionRange.collapsed(0);
        errdefer allocator.free(init_sels);

        var owned_path: ?[]u8 = null;
        errdefer if (owned_path) |p| allocator.free(p);
        var loaded_cfg = KeymapConfig.initDefault();
        if (keymap_path_opt) |kp| {
            owned_path = try allocator.dupe(u8, kp);
            if (io_opt) |io| {
                loaded_cfg = keymap_store.loadConfigFromPath(allocator, io, kp);
            }
        }

        var state = EditorState{
            .allocator = allocator,
            .language = init_lang,
            .analyzer = LanguageAnalyzer.init(allocator, init_lang),
            .text = init_text,
            .selections = init_sels,
            .keymap_cfg = loaded_cfg,
            .io = io_opt,
            .keymap_path = owned_path,
        };
        state.setActionTitle("就绪");
        state.recomputeDerived();
        return state;
    }

    /// 将当前快捷键配置持久化写入仓库根目录 keymap.json（无持久化配置时跳过）
    pub fn saveKeymap(self: *EditorState) void {
        const io = self.io orelse return;
        const path = self.keymap_path orelse return;
        keymap_store.saveConfigToPath(self.allocator, io, path, &self.keymap_cfg) catch |err| {
            std.log.err("Failed to save keymap to {s}: {any}", .{ path, err });
        };
    }

    /// 更新单条命令的快捷键绑定并立即持久化
    pub fn updateCommandBinding(self: *EditorState, id: CommandId, binding: ?KeyBinding) void {
        self.keymap_cfg.set(id, binding);
        self.saveKeymap();
    }

    /// 更新“跳转时同时选中”修饰键并立即持久化
    pub fn setSelectionModifier(self: *EditorState, mod: ?model.KeyModifier) void {
        self.keymap_cfg.selection_modifier = mod;
        self.saveKeymap();
    }

    /// 清空全部快捷键并持久化
    pub fn clearAllKeymaps(self: *EditorState) void {
        self.recording_command = null;
        self.keymap_cfg = KeymapConfig.initEmpty();
        self.saveKeymap();
    }

    /// 恢复出厂默认快捷键并持久化
    pub fn resetDefaultKeymaps(self: *EditorState) void {
        self.recording_command = null;
        self.keymap_cfg = KeymapConfig.initDefault();
        self.saveKeymap();
    }

    /// 释放所有内部分配的缓冲、历史栈与 Tree-sitter 资源
    pub fn deinit(self: *EditorState) void {
        self.clearHistoryStacks();
        self.resetTransientStacks(.none);
        self.selection_history.deinit(self.allocator);
        self.bracket_history.deinit(self.allocator);
        self.occurrence_history.deinit(self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);

        if (self.keymap_path) |kp| self.allocator.free(kp);
        if (self.search_matches.len > 0) self.allocator.free(self.search_matches);
        if (self.line_bounds.len > 0) self.allocator.free(self.line_bounds);
        if (self.occurrence_ranges.len > 0) self.allocator.free(self.occurrence_ranges);
        self.allocator.free(self.selections);
        self.allocator.free(self.text);
        self.analyzer.deinit();
    }

    /// 获取最近操作标题切片
    pub fn actionTitle(self: *const EditorState) []const u8 {
        return self.action_buf[0..self.action_len];
    }

    /// 设置最近操作标题
    pub fn setActionTitle(self: *EditorState, title: []const u8) void {
        const n = @min(title.len, self.action_buf.len);
        @memcpy(self.action_buf[0..n], title[0..n]);
        self.action_len = n;
    }

    /// 获取查找框与替换框文本切片
    pub fn findQuery(self: *const EditorState) []const u8 {
        return self.find_buf[0..self.find_len];
    }

    pub fn replaceQuery(self: *const EditorState) []const u8 {
        return self.replace_buf[0..self.replace_len];
    }

    pub fn gotoQuery(self: *const EditorState) []const u8 {
        return self.goto_buf[0..self.goto_len];
    }

    /// 清空撤销与重做栈
    fn clearHistoryStacks(self: *EditorState) void {
        for (self.undo_stack.items) |snap| {
            self.allocator.free(snap.text);
            self.allocator.free(snap.selections);
        }
        self.undo_stack.clearRetainingCapacity();

        for (self.redo_stack.items) |snap| {
            self.allocator.free(snap.text);
            self.allocator.free(snap.selections);
        }
        self.redo_stack.clearRetainingCapacity();
    }

    /// 按需保留某一个可逆导航栈，清空其余暂存栈
    pub fn resetTransientStacks(self: *EditorState, keep: KeepStack) void {
        if (keep != .column) {
            self.column_anchor = null;
        }
        if (keep != .selection) {
            self.selection_history.clearRetainingCapacity();
        }
        if (keep != .bracket) {
            self.bracket_history.clearRetainingCapacity();
        }
        if (keep != .occurrence) {
            for (self.occurrence_history.items) |sels| {
                self.allocator.free(sels);
            }
            self.occurrence_history.clearRetainingCapacity();
        }
    }

    /// 重新计算行边界、Tree-sitter 语法树、同词高亮、匹配括号及搜索结果
    pub fn recomputeDerived(self: *EditorState) void {
        self.analyzer.parse(self.text);

        if (self.line_bounds.len > 0) self.allocator.free(self.line_bounds);
        self.line_bounds = doc_ops.computeLineBounds(self.allocator, self.text) catch &.{};

        if (self.occurrence_ranges.len > 0) self.allocator.free(self.occurrence_ranges);
        const primary = self.primarySelection();
        self.occurrence_ranges = doc_ops.occurrenceRanges(self.allocator, primary, self.text) catch &.{};

        self.bracket_highlight_count = 0;
        if (doc_ops.findMatchingBracket(primary.active, self.text, self.analyzer.non_code_ranges)) |info| {
            self.bracket_highlights[0] = .{ .start = info.open_offset, .end = info.open_offset + 1 };
            self.bracket_highlights[1] = .{ .start = info.close_offset, .end = info.close_offset + 1 };
            self.bracket_highlight_count = 2;
        }

        if (self.active_overlay == .find or self.active_overlay == .replace) {
            self.refreshSearchMatches(false);
        }
        self.caret_epoch +%= 1;
    }

    /// 获取主光标/选区（始终保证存在）
    pub fn primarySelection(self: *const EditorState) SelectionRange {
        return if (self.selections.len > 0) self.selections[0] else SelectionRange.collapsed(0);
    }

    /// 接管新文本与选区并压入撤销快照（支持连续单字符输入时间窗合并）
    pub fn commitEdit(self: *EditorState, next_text: []u8, next_sels: []SelectionRange, group_typing: bool, now_ms: i64) !void {
        const should_merge = group_typing and
            self.undo_stack.items.len > 0 and
            (now_ms - self.last_typing_ms) < 350;

        if (!should_merge) {
            const snap_text = try self.allocator.dupe(u8, self.text);
            errdefer self.allocator.free(snap_text);
            const snap_sels = try self.allocator.dupe(SelectionRange, self.selections);
            errdefer self.allocator.free(snap_sels);

            if (self.undo_stack.items.len >= MAX_HISTORY_SIZE) {
                const oldest = self.undo_stack.orderedRemove(0);
                self.allocator.free(oldest.text);
                self.allocator.free(oldest.selections);
            }
            try self.undo_stack.append(self.allocator, .{ .text = snap_text, .selections = snap_sels });
        }

        self.last_typing_ms = if (group_typing) now_ms else 0;
        for (self.redo_stack.items) |snap| {
            self.allocator.free(snap.text);
            self.allocator.free(snap.selections);
        }
        self.redo_stack.clearRetainingCapacity();

        self.resetTransientStacks(.none);
        self.allocator.free(self.text);
        self.allocator.free(self.selections);
        self.text = next_text;
        self.selections = next_sels;
        self.recomputeDerived();
    }

    /// 仅替换选区列表（不改变文本内容）
    pub fn applySelections(self: *EditorState, next_sels: []SelectionRange, keep: KeepStack) void {
        self.resetTransientStacks(keep);
        self.allocator.free(self.selections);
        self.selections = next_sels;
        self.recomputeDerived();
    }

    /// 撤销（Cmd+Z）
    pub fn undo(self: *EditorState) !void {
        if (self.undo_stack.items.len == 0) return;
        const prev = self.undo_stack.pop().?;

        const redo_text = try self.allocator.dupe(u8, self.text);
        errdefer self.allocator.free(redo_text);
        const redo_sels = try self.allocator.dupe(SelectionRange, self.selections);
        errdefer self.allocator.free(redo_sels);
        try self.redo_stack.append(self.allocator, .{ .text = redo_text, .selections = redo_sels });

        self.resetTransientStacks(.none);
        self.allocator.free(self.text);
        self.allocator.free(self.selections);
        self.text = prev.text;
        self.selections = prev.selections;
        self.setActionTitle("撤销");
        self.recomputeDerived();
    }

    /// 重做（Shift+Cmd+Z）
    pub fn redo(self: *EditorState) !void {
        if (self.redo_stack.items.len == 0) return;
        const next = self.redo_stack.pop().?;

        const undo_text = try self.allocator.dupe(u8, self.text);
        errdefer self.allocator.free(undo_text);
        const undo_sels = try self.allocator.dupe(SelectionRange, self.selections);
        errdefer self.allocator.free(undo_sels);
        try self.undo_stack.append(self.allocator, .{ .text = undo_text, .selections = undo_sels });

        self.resetTransientStacks(.none);
        self.allocator.free(self.text);
        self.allocator.free(self.selections);
        self.text = next.text;
        self.selections = next.selections;
        self.setActionTitle("重做");
        self.recomputeDerived();
    }

    /// 切换语言模式并载入对应示例
    pub fn changeLanguage(self: *EditorState, next_lang: LanguageId) !void {
        self.clearHistoryStacks();
        self.resetTransientStacks(.none);
        self.active_overlay = .none;
        self.language = next_lang;
        self.analyzer.setLanguage(next_lang);

        const next_text = try self.allocator.dupe(u8, samples.sampleForLanguage(next_lang));
        errdefer self.allocator.free(next_text);
        var next_sels = try self.allocator.alloc(SelectionRange, 1);
        next_sels[0] = SelectionRange.collapsed(0);

        self.allocator.free(self.text);
        self.allocator.free(self.selections);
        self.text = next_text;
        self.selections = next_sels;
        self.editor_focused = true;
        self.editor_focus_tick +%= 1;

        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "切换语言: {s}", .{next_lang.label()}) catch "切换语言";
        self.setActionTitle(msg);
        self.recomputeDerived();
    }

    /// 重置当前语言的初始示例源码
    pub fn resetSample(self: *EditorState) !void {
        const next_text = try self.allocator.dupe(u8, samples.sampleForLanguage(self.language));
        errdefer self.allocator.free(next_text);
        var next_sels = try self.allocator.alloc(SelectionRange, 1);
        next_sels[0] = SelectionRange.collapsed(0);
        try self.commitEdit(next_text, next_sels, false, 0);
        self.active_overlay = .none;
        self.editor_focused = true;
        self.editor_focus_tick +%= 1;
        self.setActionTitle("已重置示例");
    }

    /// 刷新搜索匹配项列表（可选是否跳至首个匹配）
    pub fn refreshSearchMatches(self: *EditorState, jump_to_first: bool) void {
        if (self.keymap_path) |kp| self.allocator.free(kp);
        if (self.search_matches.len > 0) self.allocator.free(self.search_matches);
        self.search_matches = doc_ops.searchRanges(self.allocator, self.findQuery(), self.text) catch &.{};
        if (self.search_matches.len == 0) {
            self.active_search_idx = null;
            return;
        }
        if (jump_to_first) {
            self.active_search_idx = 0;
            const first = self.search_matches[0];
            if (self.allocator.alloc(SelectionRange, 1)) |sels| {
                sels[0] = .{ .anchor = first.start, .active = first.end };
                self.applySelections(sels, .none);
            } else |_| {}
        } else if (self.active_search_idx) |idx| {
            if (idx >= self.search_matches.len) {
                self.active_search_idx = self.search_matches.len - 1;
            }
        } else {
            self.active_search_idx = 0;
        }
    }

    /// 跳到下一条或上一条搜索结果
    pub fn stepSearchMatch(self: *EditorState, forward: bool) void {
        if (self.search_matches.len == 0) return;
        const count = self.search_matches.len;
        const next_idx: usize = if (forward) blk: {
            break :blk if (self.active_search_idx) |cur| (cur + 1) % count else 0;
        } else blk: {
            break :blk if (self.active_search_idx) |cur| (cur + count - 1) % count else count - 1;
        };
        self.active_search_idx = next_idx;
        const m = self.search_matches[next_idx];
        if (self.allocator.alloc(SelectionRange, 1)) |sels| {
            sels[0] = .{ .anchor = m.start, .active = m.end };
            self.applySelections(sels, .none);
        } else |_| {}
    }

    /// 替换当前高亮的搜索匹配项
    pub fn replaceCurrentMatch(self: *EditorState) !void {
        const idx = self.active_search_idx orelse return;
        if (idx >= self.search_matches.len) return;
        const target = self.search_matches[idx];
        const rep = self.replaceQuery();

        const next_text = try std.mem.concat(self.allocator, u8, &.{
            self.text[0..target.start],
            rep,
            self.text[target.end..],
        });
        errdefer self.allocator.free(next_text);

        const next_sels = try self.allocator.alloc(SelectionRange, 1);
        next_sels[0] = SelectionRange.collapsed(target.start + rep.len);
        try self.commitEdit(next_text, next_sels, false, 0);
        self.setActionTitle("替换当前项");
        self.refreshSearchMatches(false);
        if (self.active_search_idx) |next_i| {
            if (next_i < self.search_matches.len) {
                const m = self.search_matches[next_i];
                if (self.allocator.alloc(SelectionRange, 1)) |sel_m| {
                    sel_m[0] = .{ .anchor = m.start, .active = m.end };
                    self.applySelections(sel_m, .none);
                } else |_| {}
            }
        }
    }

    /// 全部替换所有搜索匹配项
    pub fn replaceAllMatches(self: *EditorState) !void {
        const query = self.findQuery();
        if (query.len == 0 or self.search_matches.len == 0) return;
        const rep = self.replaceQuery();

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var pos: usize = 0;
        for (self.search_matches) |m| {
            try out.appendSlice(self.allocator, self.text[pos..m.start]);
            try out.appendSlice(self.allocator, rep);
            pos = m.end;
        }
        try out.appendSlice(self.allocator, self.text[pos..]);

        const next_text = try out.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(next_text);
        const next_sels = try self.allocator.alloc(SelectionRange, 1);
        next_sels[0] = SelectionRange.collapsed(0);
        try self.commitEdit(next_text, next_sels, false, 0);
        self.active_search_idx = null;
        self.setActionTitle("全部替换");
        self.refreshSearchMatches(false);
    }

    /// 打开查找或替换栏，若选中单行文本则自动带入查询框
    fn openSearchOverlay(self: *EditorState, replace_mode: bool) void {
        self.active_overlay = if (replace_mode) .replace else .find;
        self.overlay_focus_tick +%= 1;

        const ord = self.primarySelection().toOrdered(self.text.len);
        if (ord.end > ord.start) {
            const sel_slice = self.text[ord.start..ord.end];
            if (std.mem.indexOfScalar(u8, sel_slice, '\n') == null and sel_slice.len <= self.find_buf.len) {
                @memcpy(self.find_buf[0..sel_slice.len], sel_slice);
                self.find_len = sel_slice.len;
            }
        }
        self.refreshSearchMatches(false);
    }

    /// 打开跳转到行输入条并预填当前 行:列
    fn openGotoLineOverlay(self: *EditorState) void {
        self.active_overlay = .goto_line;
        self.overlay_focus_tick +%= 1;
        const lc = doc_ops.lineAndColumn(self.text, self.primarySelection().active);
        const formatted = std.fmt.bufPrint(&self.goto_buf, "{d}:{d}", .{ lc.line + 1, lc.column + 1 }) catch "1:1";
        self.goto_len = formatted.len;
    }

    /// 解析 "18" 或 "18:5" 并跳转到对应行列
    pub fn submitGotoLine(self: *EditorState) !void {
        const trimmed = std.mem.trim(u8, self.gotoQuery(), " \t\r\n");
        if (trimmed.len == 0) return;

        var line_num: usize = 1;
        var col_num: ?usize = null;
        if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon_idx| {
            line_num = std.fmt.parseInt(usize, trimmed[0..colon_idx], 10) catch return;
            col_num = std.fmt.parseInt(usize, trimmed[colon_idx + 1 ..], 10) catch return;
        } else {
            line_num = std.fmt.parseInt(usize, trimmed, 10) catch return;
        }

        const next_sels = try doc_ops.gotoLine(self.allocator, self.text, @max(1, line_num), col_num);
        self.applySelections(next_sels, .none);
        self.active_overlay = .none;
        self.editor_focused = true;
        self.editor_focus_tick +%= 1;

        const actual_line = @min(@max(1, line_num), @max(1, self.line_bounds.len));
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "跳转到第 {d} 行", .{actual_line}) catch "跳转到指定行";
        self.setActionTitle(msg);
    }

    /// 关闭所有浮层并把焦点交还编辑器
    pub fn closeOverlay(self: *EditorState) void {
        if (self.active_overlay == .none) return;
        self.active_overlay = .none;
        self.editor_focused = true;
        self.editor_focus_tick +%= 1;
    }

    /// 选中并跳转到大纲中的指定索引条目
    pub fn selectOutlineItem(self: *EditorState, index: usize) !void {
        if (index >= self.analyzer.outline_items.len) return;
        const item = self.analyzer.outline_items[index];
        const next_sels = try self.allocator.alloc(SelectionRange, 1);
        next_sels[0] = SelectionRange.collapsed(item.offset);
        self.applySelections(next_sels, .none);
        self.active_overlay = .none;
        self.editor_focused = true;
        self.editor_focus_tick +%= 1;

        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "跳转到 {s} (L{d})", .{ item.name, item.line }) catch "跳转到符号";
        self.setActionTitle(msg);
    }

    /// 统一执行 33 条 IDEA 风格命令中的任意一条
    pub fn executeCommand(self: *EditorState, cmd_id: CommandId, from_sidebar: bool, extend: bool) !void {
        const caps = self.language.capabilities();
        if (!keymap.isCommandEnabled(cmd_id, caps)) return;

        const base_title = keymap.commandDisplayTitle(cmd_id, caps);
        if (extend) {
            var msg_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "{s}（选中）", .{base_title}) catch base_title;
            self.setActionTitle(msg);
        } else {
            self.setActionTitle(base_title);
        }

        const primary = self.primarySelection();
        switch (cmd_id) {
            .open_find => {
                self.openSearchOverlay(false);
                return;
            },
            .open_replace => {
                self.openSearchOverlay(true);
                return;
            },
            .goto_line => {
                self.openGotoLineOverlay();
                return;
            },
            .show_outline => {
                if (self.active_overlay == .outline) {
                    self.closeOverlay();
                } else {
                    self.active_overlay = .outline;
                    self.outline_active_idx = self.nearestOutlineIndex(primary.active);
                }
                return;
            },
            .prev_outline_item => {
                const items = self.analyzer.outline_items;
                var i = items.len;
                while (i > 0) {
                    i -= 1;
                    if (items[i].offset < primary.active) {
                        const next_sels = try self.allocator.alloc(SelectionRange, 1);
                        next_sels[0] = if (extend) .{ .anchor = primary.anchor, .active = items[i].offset } else SelectionRange.collapsed(items[i].offset);
                        self.applySelections(next_sels, .none);
                        break;
                    }
                }
            },
            .next_outline_item => {
                for (self.analyzer.outline_items) |item| {
                    if (item.offset > primary.active) {
                        const next_sels = try self.allocator.alloc(SelectionRange, 1);
                        next_sels[0] = if (extend) .{ .anchor = primary.anchor, .active = item.offset } else SelectionRange.collapsed(item.offset);
                        self.applySelections(next_sels, .none);
                        break;
                    }
                }
            },
            .collapse_to_single_cursor => {
                if (self.active_overlay != .none) {
                    self.closeOverlay();
                    return;
                }
                const next_sels = try self.allocator.alloc(SelectionRange, 1);
                next_sels[0] = SelectionRange.collapsed(primary.active);
                self.applySelections(next_sels, .none);
            },
            .move_to_line_start => {
                const next_sels = try doc_ops.moveToLineStart(self.allocator, self.text, self.selections, extend);
                self.applySelections(next_sels, .none);
            },
            .move_to_line_end => {
                const next_sels = try doc_ops.moveToLineEnd(self.allocator, self.text, self.selections, extend);
                self.applySelections(next_sels, .none);
            },
            .move_to_file_start => {
                const next_sels = try doc_ops.moveToFileStart(self.allocator, self.text, self.selections, extend);
                self.applySelections(next_sels, .none);
            },
            .move_to_file_end => {
                const next_sels = try doc_ops.moveToFileEnd(self.allocator, self.text, self.selections, extend);
                self.applySelections(next_sels, .none);
            },
            .move_word_left => {
                const next_sels = try doc_ops.moveWordLeft(self.allocator, self.text, self.selections, extend);
                self.applySelections(next_sels, .none);
            },
            .move_word_right => {
                const next_sels = try doc_ops.moveWordRight(self.allocator, self.text, self.selections, extend);
                self.applySelections(next_sels, .none);
            },
            .delete_line => {
                const res = try doc_ops.deleteLines(self.allocator, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .duplicate_line => {
                const res = try doc_ops.duplicateLines(self.allocator, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .split_line => {
                const res = try doc_ops.splitLines(self.allocator, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .join_lines => {
                const res = try doc_ops.joinLines(self.allocator, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .insert_line_below => {
                const res = try doc_ops.insertLineBelow(self.allocator, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .insert_line_above => {
                const res = try doc_ops.insertLineAbove(self.allocator, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .move_line_up => {
                const res = try doc_ops.moveLines(self.allocator, .up, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .move_line_down => {
                const res = try doc_ops.moveLines(self.allocator, .down, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .toggle_line_comment => {
                const res = try doc_ops.toggleLineComments(self.allocator, self.text, self.selections, self.language.commentPrefix());
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .format_code => {
                const res = try self.analyzer.formatDocument(self.allocator, self.text, self.selections);
                try self.commitEdit(res.text, res.selections, false, 0);
            },
            .clone_caret_below, .clone_caret_above => {
                const res = try doc_ops.updateColumnCarets(
                    self.allocator,
                    if (cmd_id == .clone_caret_below) .down else .up,
                    self.text,
                    self.selections,
                    self.column_anchor,
                );
                self.column_anchor = res.next_anchor;
                self.applySelections(res.selections, .column);
            },
            .select_next_occurrence => {
                const next_sels = try doc_ops.selectNextOccurrence(self.allocator, self.text, self.selections);
                const changed = next_sels.len != self.selections.len or blk: {
                    for (next_sels, 0..) |s, i| {
                        if (s.anchor != self.selections[i].anchor or s.active != self.selections[i].active) break :blk true;
                    }
                    break :blk false;
                };
                if (changed) {
                    const snapshot = try self.allocator.dupe(SelectionRange, self.selections);
                    errdefer self.allocator.free(snapshot);
                    try self.occurrence_history.append(self.allocator, snapshot);
                    self.applySelections(next_sels, .occurrence);
                } else {
                    self.allocator.free(next_sels);
                }
            },
            .unselect_occurrence => {
                if (self.occurrence_history.items.len > 0) {
                    const prev = self.occurrence_history.pop().?;
                    self.applySelections(prev, .occurrence);
                } else if (self.selections.len > 1) {
                    const trimmed = try self.allocator.dupe(SelectionRange, self.selections[0 .. self.selections.len - 1]);
                    self.applySelections(trimmed, .occurrence);
                } else if (!primary.isCollapsed()) {
                    const collapsed_sel = try self.allocator.alloc(SelectionRange, 1);
                    collapsed_sel[0] = SelectionRange.collapsed(primary.active);
                    self.applySelections(collapsed_sel, .occurrence);
                }
            },
            .select_all_occurrences => {
                const next_sels = try doc_ops.selectAllOccurrences(self.allocator, self.text, self.selections);
                self.applySelections(next_sels, .none);
            },
            .expand_selection => {
                const expanded = try self.analyzer.expandedRange(self.text, primary);
                if (expanded.anchor != primary.anchor or expanded.active != primary.active) {
                    try self.selection_history.append(self.allocator, primary);
                    const next_sels = try self.allocator.alloc(SelectionRange, 1);
                    next_sels[0] = expanded;
                    self.applySelections(next_sels, .selection);
                }
            },
            .shrink_selection => {
                if (self.selection_history.items.len > 0) {
                    const prev = self.selection_history.pop().?;
                    const next_sels = try self.allocator.alloc(SelectionRange, 1);
                    next_sels[0] = prev;
                    self.applySelections(next_sels, .selection);
                }
            },
            .jump_to_enclosing_open_bracket => {
                if (doc_ops.findEnclosingOpenBracket(primary.active, self.text, self.analyzer.non_code_ranges)) |open_off| {
                    if (open_off != primary.active) {
                        try self.bracket_history.append(self.allocator, primary);
                        const next_sels = try self.allocator.alloc(SelectionRange, 1);
                        next_sels[0] = if (extend) .{ .anchor = primary.anchor, .active = open_off } else SelectionRange.collapsed(open_off);
                        self.applySelections(next_sels, .bracket);
                    }
                }
            },
            .jump_to_inner_bracket => {
                if (self.bracket_history.items.len > 0) {
                    const prev = self.bracket_history.pop().?;
                    const next_sels = try self.allocator.alloc(SelectionRange, 1);
                    next_sels[0] = prev;
                    self.applySelections(next_sels, .bracket);
                }
            },
            .jump_to_matching_bracket => {
                if (doc_ops.findMatchingBracket(primary.active, self.text, self.analyzer.non_code_ranges)) |info| {
                    const next_sels = try self.allocator.alloc(SelectionRange, 1);
                    next_sels[0] = if (extend) .{ .anchor = primary.anchor, .active = info.target_offset } else SelectionRange.collapsed(info.target_offset);
                    self.applySelections(next_sels, .none);
                }
            },
        }

        if (from_sidebar) {
            self.editor_focused = true;
            self.editor_focus_tick +%= 1;
        }
    }

    /// 查找距离给定偏移最近的前置大纲索引
    fn nearestOutlineIndex(self: *const EditorState, offset: usize) usize {
        const items = self.analyzer.outline_items;
        if (items.len == 0) return 0;
        var best: usize = 0;
        for (items, 0..) |item, i| {
            if (item.offset <= offset) best = i else break;
        }
        return best;
    }

    /// 处理全局物理按键分发（含快捷键录制、Esc 优先级、大纲弹窗与命令触发）
    /// 返回 true 表示本次按键已被拦截消费，不应再作为常规编辑键处理
    pub fn handleGlobalKeyDown(self: *EditorState, input: KeyEventInput) !bool {
        // 1. 若处于单个快捷键录制模式，立即捕获按键或按 Esc 取消
        if (self.recording_command) |rec_cmd| {
            if (input.code == .escape and input.modifiers.isEmpty()) {
                self.recording_command = null;
            } else {
                self.updateCommandBinding(rec_cmd, .{ .code = input.code, .modifiers = input.modifiers });
                self.recording_command = null;
            }
            return true;
        }

        // 2. 当浮层打开时，无修饰 Escape 优先关闭浮层
        if (self.active_overlay != .none and input.code == .escape and input.modifiers.isEmpty()) {
            self.closeOverlay();
            self.setActionTitle("关闭浮层");
            return true;
        }

        // 3. 在当前语言能力裁剪下匹配命令
        const caps = self.language.capabilities();
        const matched = keymap.matchCommand(&self.keymap_cfg, input, caps) orelse return false;

        // 4. 大纲弹窗开启时允许再次触发 show_outline 切换关闭，其余导航留给大纲窗口自己处理
        if (self.active_overlay == .outline) {
            if (matched.command_id == .show_outline) {
                self.closeOverlay();
                return true;
            }
            return false;
        }

        // 5. 面板级命令在任意焦点下均可触发
        switch (matched.command_id) {
            .open_find, .open_replace, .goto_line, .show_outline => {
                try self.executeCommand(matched.command_id, false, false);
                return true;
            },
            .collapse_to_single_cursor => {
                const has_sel = blk: {
                    for (self.selections) |s| {
                        if (!s.isCollapsed()) break :blk true;
                    }
                    break :blk false;
                };
                if (self.active_overlay == .none and !has_sel and self.selections.len <= 1) {
                    return false;
                }
                try self.executeCommand(.collapse_to_single_cursor, false, false);
                return true;
            },
            else => {},
        }

        // 6. 编辑与光标命令仅在编辑器聚焦时触发
        if (!self.editor_focused) return false;
        try self.executeCommand(matched.command_id, false, matched.extend_selection);
        return true;
    }
};

// MARK: - 状态机闭环单元测试

test "editor state handles reversible stacks and language capability pruning" {
    const gpa = std.testing.allocator;
    var state = try EditorState.init(gpa);
    defer state.deinit();

    // 默认 TypeScript 下 AST 扩大选区再缩小选区可准确回退
    const fn_pos = std.mem.indexOf(u8, state.text, "cleanTitle").?;
    const init_sel = try gpa.alloc(SelectionRange, 1);
    init_sel[0] = SelectionRange.collapsed(fn_pos + 2);
    state.applySelections(init_sel, .none);

    const handled_expand = try state.handleGlobalKeyDown(.{ .code = .e, .modifiers = .{ .meta = true } });
    try std.testing.expect(handled_expand);
    try std.testing.expect(state.primarySelection().toOrdered(state.text.len).len() > 0);
    try std.testing.expectEqual(@as(usize, 1), state.selection_history.items.len);

    const handled_shrink = try state.handleGlobalKeyDown(.{ .code = .e, .modifiers = .{ .shift = true, .meta = true } });
    try std.testing.expect(handled_shrink);
    try std.testing.expectEqual(fn_pos + 2, state.primarySelection().active);

    // 切换到纯文本后 Cmd+/、Cmd+F12、Alt+Cmd+L 自动放行（返回 false）
    try state.changeLanguage(.plain_text);
    try std.testing.expect(!try state.handleGlobalKeyDown(.{ .code = .slash, .modifiers = .{ .meta = true } }));
    try std.testing.expect(!try state.handleGlobalKeyDown(.{ .code = .f12, .modifiers = .{ .meta = true } }));
    try std.testing.expect(!try state.handleGlobalKeyDown(.{ .code = .l, .modifiers = .{ .alt = true, .meta = true } }));

    // 快捷键录制：进入录制态后按下 Ctrl+Alt+K 应保存为新绑定并清除冲突
    state.recording_command = .duplicate_line;
    try std.testing.expect(try state.handleGlobalKeyDown(.{ .code = .k, .modifiers = .{ .ctrl = true, .alt = true } }));
    try std.testing.expect(state.recording_command == null);
    const bound = state.keymap_cfg.get(.duplicate_line).?;
    try std.testing.expectEqual(model.KeyCode.k, bound.code);
    try std.testing.expect(bound.modifiers.ctrl and bound.modifiers.alt);
}

test "editor state persists custom and cleared keymaps to repo keymap.json path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const kp_path = try std.Io.Dir.path.join(gpa, &.{ dir_buf[0..dir_len], keymap_store.KEYMAP_FILE_NAME });
    defer gpa.free(kp_path);

    {
        var state = try EditorState.initWithKeymapPath(gpa, io, kp_path);
        defer state.deinit();

        // 录制新快捷键后应自动写入 keymap.json
        state.recording_command = .duplicate_line;
        try std.testing.expect(try state.handleGlobalKeyDown(.{ .code = .k, .modifiers = .{ .ctrl = true, .meta = true } }));
        state.updateCommandBinding(.delete_line, null);
        state.setSelectionModifier(.alt);
    }

    // 重建新实例后应自动恢复持久化的快捷键配置
    var reloaded = try EditorState.initWithKeymapPath(gpa, io, kp_path);
    defer reloaded.deinit();
    try std.testing.expectEqual(@as(?model.KeyModifier, .alt), reloaded.keymap_cfg.selection_modifier);
    try std.testing.expect(reloaded.keymap_cfg.get(.delete_line) == null);
    const dup = reloaded.keymap_cfg.get(.duplicate_line).?;
    try std.testing.expectEqual(model.KeyCode.k, dup.code);
    try std.testing.expect(dup.modifiers.ctrl and dup.modifiers.meta);
}

test "line cut pushes undo snapshot that restores text and multicursor" {
    const gpa = std.testing.allocator;
    var state = try EditorState.init(gpa);
    defer state.deinit();

    // 准备三行文本与两个折叠光标作为剪切前状态
    const base_text = try gpa.dupe(u8, "one\ntwo\nthree");
    const base_sels = try gpa.alloc(SelectionRange, 2);
    base_sels[0] = SelectionRange.collapsed(1);
    base_sels[1] = SelectionRange.collapsed(10);
    try state.commitEdit(base_text, base_sels, false, 0);

    // 无选区剪切：删掉两个光标所在的整行（第 1 行与第 3 行）
    const cut = try doc_ops.deleteLines(gpa, state.text, state.selections);
    try state.commitEdit(cut.text, cut.selections, false, 0);
    try std.testing.expectEqualStrings("two", state.text);

    // Cmd+Z 撤销后文本与多光标数量都应恢复
    try state.undo();
    try std.testing.expectEqualStrings("one\ntwo\nthree", state.text);
    try std.testing.expectEqual(@as(usize, 2), state.selections.len);
    try std.testing.expectEqual(@as(usize, 1), state.selections[0].active);
    try std.testing.expectEqual(@as(usize, 10), state.selections[1].active);
}
