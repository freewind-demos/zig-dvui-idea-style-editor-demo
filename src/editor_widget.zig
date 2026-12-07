// src/editor_widget.zig
// 自研 DVUI 多光标代码编辑器画布组件：行号槽、多图层高亮、Tree-sitter 语法着色、ASCII/CJK 双字体混排与鼠标/键盘交互（全量逐行中文注释）

const std = @import("std");
const dvui = @import("dvui");
const core = @import("editor_core");
const editor_state = @import("editor_state.zig");

const model = core.model;
const doc_ops = core.document_ops;

const Color = dvui.Color;
const EditorState = editor_state.EditorState;
const HighlightSpan = model.HighlightSpan;
const Point = dvui.Point;
const Rect = dvui.Rect;
const SelectionRange = model.SelectionRange;
const SyntaxCategory = model.SyntaxCategory;
const TextRange = model.TextRange;

/// 编辑器排版常量（逻辑像素）
const GUTTER_WIDTH: f32 = 54.0;
const PAD_X: f32 = 12.0;
const PAD_Y: f32 = 10.0;
const LINE_HEIGHT: f32 = 21.0;
const CODE_FONT_SIZE: f32 = 13.5;

/// 编辑器配色集合（根据深浅色主题自动切换）
const EditorPalette = struct {
    bg: Color,
    gutter_bg: Color,
    gutter_border: Color,
    gutter_text: Color,
    gutter_active_text: Color,
    text_default: Color,
    active_line: Color,
    selection: Color,
    occurrence: Color,
    search: Color,
    search_active: Color,
    bracket_fill: Color,
    bracket_border: Color,
    caret_primary: Color,
    caret_secondary: Color,
    tok_comment: Color,
    tok_string: Color,
    tok_keyword: Color,
    tok_type: Color,
    tok_function: Color,
    tok_number: Color,
    tok_property: Color,
    tok_operator: Color,

    fn forTheme(dark: bool) EditorPalette {
        if (dark) {
            return .{
                .bg = Color.fromHex("1e2127"),
                .gutter_bg = Color.fromHex("1a1d23"),
                .gutter_border = .{ .r = 255, .g = 255, .b = 255, .a = 28 },
                .gutter_text = Color.fromHex("687080"),
                .gutter_active_text = Color.fromHex("c8d0de"),
                .text_default = Color.fromHex("e6e9ef"),
                .active_line = .{ .r = 255, .g = 255, .b = 255, .a = 13 },
                .selection = .{ .r = 76, .g = 141, .b = 255, .a = 72 },
                .occurrence = .{ .r = 245, .g = 196, .b = 0, .a = 52 },
                .search = .{ .r = 255, .g = 159, .b = 10, .a = 68 },
                .search_active = .{ .r = 255, .g = 159, .b = 10, .a = 140 },
                .bracket_fill = .{ .r = 45, .g = 212, .b = 191, .a = 56 },
                .bracket_border = .{ .r = 45, .g = 212, .b = 191, .a = 150 },
                .caret_primary = Color.fromHex("60a5fa"),
                .caret_secondary = Color.fromHex("93c5fd"),
                .tok_comment = Color.fromHex("7d8594"),
                .tok_string = Color.fromHex("7ec699"),
                .tok_keyword = Color.fromHex("f472b6"),
                .tok_type = Color.fromHex("4fd1c5"),
                .tok_function = Color.fromHex("7aa2f7"),
                .tok_number = Color.fromHex("f59e0b"),
                .tok_property = Color.fromHex("b794f4"),
                .tok_operator = Color.fromHex("9aa5b5"),
            };
        }
        return .{
            .bg = Color.fromHex("ffffff"),
            .gutter_bg = Color.fromHex("f7f8fa"),
            .gutter_border = .{ .r = 0, .g = 0, .b = 0, .a = 26 },
            .gutter_text = Color.fromHex("949aa6"),
            .gutter_active_text = Color.fromHex("1c1e21"),
            .text_default = Color.fromHex("1c1e21"),
            .active_line = .{ .r = 11, .g = 102, .b = 255, .a = 14 },
            .selection = .{ .r = 11, .g = 102, .b = 255, .a = 50 },
            .occurrence = .{ .r = 245, .g = 196, .b = 0, .a = 64 },
            .search = .{ .r = 255, .g = 149, .b = 0, .a = 68 },
            .search_active = .{ .r = 255, .g = 130, .b = 0, .a = 145 },
            .bracket_fill = .{ .r = 20, .g = 184, .b = 166, .a = 68 },
            .bracket_border = .{ .r = 13, .g = 148, .b = 136, .a = 160 },
            .caret_primary = Color.fromHex("0b66ff"),
            .caret_secondary = Color.fromHex("3b82f6"),
            .tok_comment = Color.fromHex("7b828e"),
            .tok_string = Color.fromHex("c93b3b"),
            .tok_keyword = Color.fromHex("af1d6f"),
            .tok_type = Color.fromHex("0d7d76"),
            .tok_function = Color.fromHex("0958d9"),
            .tok_number = Color.fromHex("c45d00"),
            .tok_property = Color.fromHex("4a43b8"),
            .tok_operator = Color.fromHex("545b64"),
        };
    }

    fn tokenColor(self: *const EditorPalette, cat: SyntaxCategory) Color {
        return switch (cat) {
            .comment => self.tok_comment,
            .string => self.tok_string,
            .keyword => self.tok_keyword,
            .type_name => self.tok_type,
            .function_name => self.tok_function,
            .number => self.tok_number,
            .property => self.tok_property,
            .operator => self.tok_operator,
        };
    }
};

/// 获取代码等宽字体（ASCII 段）与中文兜底字体（非 ASCII 段）
const CodeFonts = struct {
    mono: dvui.Font,
    cjk: dvui.Font,

    fn resolve(has_cjk_font: bool) CodeFonts {
        const mono = dvui.Font.theme(.mono).withSize(CODE_FONT_SIZE);
        const cjk = if (has_cjk_font)
            dvui.Font.find(.{ .family = "EditorCJK", .size = CODE_FONT_SIZE })
        else
            mono;
        return .{ .mono = mono, .cjk = cjk };
    }
};

/// 将一段单行文本拆分成连续的 ASCII 与非 ASCII 片段测量总宽度，保证与绘制路径 100% 像素对齐
fn measureMixedWidth(fonts: CodeFonts, slice: []const u8) f32 {
    if (slice.len == 0) return 0;
    var width: f32 = 0;
    var i: usize = 0;
    while (i < slice.len) {
        const is_ascii = slice[i] < 0x80;
        var end = i;
        while (end < slice.len and (slice[end] < 0x80) == is_ascii) {
            end += 1;
        }
        const f = if (is_ascii) fonts.mono else fonts.cjk;
        width += f.textSize(slice[i..end]).w;
        i = end;
    }
    return width;
}

/// 根据逻辑像素 X 坐标在同一行切片内二分/顺序命中最近的 UTF-8 字符边界字节偏移
fn findOffsetInLineAtX(fonts: CodeFonts, line_slice: []const u8, rel_x: f32) usize {
    if (rel_x <= 0 or line_slice.len == 0) return 0;
    var acc_w: f32 = 0;
    var i: usize = 0;
    while (i < line_slice.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(line_slice[i]) catch 1;
        const next_i = @min(line_slice.len, i + seq_len);
        const ch_slice = line_slice[i..next_i];
        const f = if (ch_slice[0] < 0x80) fonts.mono else fonts.cjk;
        const char_w = f.textSize(ch_slice).w;
        if (rel_x < acc_w + char_w * 0.5) {
            return i;
        }
        acc_w += char_w;
        i = next_i;
    }
    return line_slice.len;
}

/// 绘制混合 ASCII / CJK 文本片段并返回实际绘制后的右边界 X 坐标（自然逻辑像素）
fn drawMixedRun(
    fonts: CodeFonts,
    slice: []const u8,
    origin_rs: dvui.RectScale,
    start_x: f32,
    y: f32,
    color: Color,
) f32 {
    var x = start_x;
    var i: usize = 0;
    while (i < slice.len) {
        const is_ascii = slice[i] < 0x80;
        var end = i;
        while (end < slice.len and (slice[end] < 0x80) == is_ascii) {
            end += 1;
        }
        const part = slice[i..end];
        const f = if (is_ascii) fonts.mono else fonts.cjk;
        const sz = f.textSize(part);
        const phys_p = origin_rs.pointToPhysical(.{ .x = x, .y = y });
        dvui.renderText(.{
            .font = f,
            .text = part,
            .rs = origin_rs,
            .p = phys_p,
            .color = color,
        }) catch {};
        x += sz.w;
        i = end;
    }
    return x;
}

/// 在指定行绘制单个连续区间高亮矩形（按行内起止字节裁剪）
fn drawLineRangeHighlight(
    fonts: CodeFonts,
    text: []const u8,
    bound: TextRange,
    line_idx: usize,
    range: TextRange,
    origin_rs: dvui.RectScale,
    fill_color: Color,
    border_color: ?Color,
) void {
    if (range.end <= bound.start or range.start >= bound.end) return;
    const local_start = if (range.start > bound.start) range.start - bound.start else 0;
    const local_end = @min(bound.len(), range.end - bound.start);
    if (local_end <= local_start) return;

    const line_slice = text[bound.start..bound.end];
    const x0 = GUTTER_WIDTH + PAD_X + measureMixedWidth(fonts, line_slice[0..local_start]);
    const x1 = GUTTER_WIDTH + PAD_X + measureMixedWidth(fonts, line_slice[0..local_end]);
    const y0 = PAD_Y + @as(f32, @floatFromInt(line_idx)) * LINE_HEIGHT;
    const phys = origin_rs.rectToPhysical(.{ .x = x0, .y = y0, .w = @max(4.0, x1 - x0), .h = LINE_HEIGHT });
    phys.fill(.all(2.0), .{ .color = .{ .color = fill_color } });
    if (border_color) |bc| {
        phys.stroke(.all(2.0), .{ .thickness = 1.0, .color = .{ .color = bc } });
    }
}

/// 将 dvui 按键事件映射到核心引擎的物理按键码
pub fn dvuiKeyToKeyCode(code: dvui.enums.Key) ?model.KeyCode {
    return switch (code) {
        .a => .a,
        .b => .b,
        .c => .c,
        .d => .d,
        .e => .e,
        .f => .f,
        .g => .g,
        .h => .h,
        .i => .i,
        .j => .j,
        .k => .k,
        .l => .l,
        .m => .m,
        .n => .n,
        .o => .o,
        .p => .p,
        .q => .q,
        .r => .r,
        .s => .s,
        .t => .t,
        .u => .u,
        .v => .v,
        .w => .w,
        .x => .x,
        .y => .y,
        .z => .z,
        .zero => .digit_0,
        .one => .digit_1,
        .two => .digit_2,
        .three => .digit_3,
        .four => .digit_4,
        .five => .digit_5,
        .six => .digit_6,
        .seven => .digit_7,
        .eight => .digit_8,
        .nine => .digit_9,
        .f1 => .f1,
        .f2 => .f2,
        .f3 => .f3,
        .f4 => .f4,
        .f5 => .f5,
        .f6 => .f6,
        .f7 => .f7,
        .f8 => .f8,
        .f9 => .f9,
        .f10 => .f10,
        .f11 => .f11,
        .f12 => .f12,
        .escape => .escape,
        .enter, .kp_enter => .enter,
        .tab => .tab,
        .space => .space,
        .backspace => .backspace,
        .delete => .delete,
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
        .home => .home,
        .end => .end,
        .page_up => .page_up,
        .page_down => .page_down,
        .left_bracket => .left_bracket,
        .right_bracket => .right_bracket,
        .slash => .slash,
        .backslash => .backslash,
        .semicolon => .semicolon,
        .apostrophe => .apostrophe,
        .comma => .comma,
        .period => .period,
        .minus => .minus,
        .equal => .equal,
        .grave => .grave,
        else => null,
    };
}

/// 将 dvui 修饰键状态转换为核心引擎 ModifierSet
pub fn dvuiModToSet(mod: dvui.enums.Mod) model.ModifierSet {
    return .{
        .ctrl = mod.control(),
        .alt = mod.alt(),
        .shift = mod.shift(),
        .meta = mod.command(),
    };
}

/// 提取多选区文本拼接为系统剪贴板文本（若全为折叠光标则返回所在行内容）
fn copySelectionsToClipboard(allocator: std.mem.Allocator, state: *const EditorState) void {
    var has_non_empty = false;
    for (state.selections) |sel| {
        if (!sel.isCollapsed()) {
            has_non_empty = true;
            break;
        }
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    if (has_non_empty) {
        for (state.selections, 0..) |sel, idx| {
            const ord = sel.toOrdered(state.text.len);
            if (idx > 0) buf.append(allocator, '\n') catch return;
            buf.appendSlice(allocator, state.text[ord.start..ord.end]) catch return;
        }
    } else if (state.line_bounds.len > 0) {
        const lc = doc_ops.lineAndColumn(state.text, state.primarySelection().active);
        const b = state.line_bounds[lc.line];
        buf.appendSlice(allocator, state.text[b.start..b.end]) catch return;
        buf.append(allocator, '\n') catch return;
    }

    dvui.clipboardTextSet(buf.items);
}

/// 渲染并驱动多光标 IDEA 风格代码编辑器主画布
pub fn renderEditorSurface(
    state: *EditorState,
    has_cjk_font: bool,
    suppress_text_input: bool,
) !void {
    const palette = EditorPalette.forTheme(state.dark_mode);
    const fonts = CodeFonts.resolve(has_cjk_font);

    // 外层框架容器：承担边框、圆角与背景底色
    var frame = dvui.box(@src(), .{}, .{
        .expand = .both,
        .background = true,
        .color_fill = .{ .color = palette.bg },
        .border = Rect.all(1.0),
        .corners = .all(8.0),
        .color_border = .{ .color = if (state.editor_focused) dvui.themeGet().focus else palette.gutter_border },
    });
    defer frame.deinit();

    // 持久化滚动状态与拖拽、双击状态
    const scroll_info = dvui.dataGetPtrDefault(null, frame.data().id, "scroll_info", dvui.ScrollInfo, .{
        .vertical = .given,
        .horizontal = .given,
    });
    const last_focus_tick = dvui.dataGetPtrDefault(null, frame.data().id, "last_focus_tick", u64, 0);
    const last_caret_epoch = dvui.dataGetPtrDefault(null, frame.data().id, "last_caret_epoch", u64, 0);
    const drag_anchor = dvui.dataGetPtrDefault(null, frame.data().id, "drag_anchor", ?usize, null);
    const drag_multi = dvui.dataGetPtrDefault(null, frame.data().id, "drag_multi", bool, false);
    const last_click_ns = dvui.dataGetPtrDefault(null, frame.data().id, "last_click_ns", i128, 0);
    const last_click_off = dvui.dataGetPtrDefault(null, frame.data().id, "last_click_off", usize, 0);
    const click_streak = dvui.dataGetPtrDefault(null, frame.data().id, "click_streak", u8, 0);

    // 预计算文档内容占用的虚拟画布宽高
    var max_line_w: f32 = 420.0;
    for (state.line_bounds) |b| {
        const w = measureMixedWidth(fonts, state.text[b.start..b.end]);
        if (w > max_line_w) max_line_w = w;
    }
    const content_w = GUTTER_WIDTH + PAD_X * 2.0 + max_line_w + 48.0;
    const content_h = PAD_Y * 2.0 + @as(f32, @floatFromInt(@max(1, state.line_bounds.len))) * LINE_HEIGHT + 24.0;
    scroll_info.virtual_size = .{ .w = content_w, .h = content_h };

    // 主光标变动时自动把主光标滚入可视视口内
    if (last_caret_epoch.* != state.caret_epoch) {
        last_caret_epoch.* = state.caret_epoch;
        const primary = state.primarySelection();
        const plc = doc_ops.lineAndColumn(state.text, primary.active);
        const pb = if (plc.line < state.line_bounds.len) state.line_bounds[plc.line] else TextRange{ .start = 0, .end = 0 };
        const p_byte_col = doc_ops.utf8ByteOffsetForCol(state.text[pb.start..pb.end], plc.column);
        const caret_x = GUTTER_WIDTH + PAD_X + measureMixedWidth(fonts, state.text[pb.start .. pb.start + p_byte_col]);
        const caret_y = PAD_Y + @as(f32, @floatFromInt(plc.line)) * LINE_HEIGHT;

        if (scroll_info.viewport.h > 0) {
            if (caret_y < scroll_info.viewport.y + PAD_Y) {
                scroll_info.viewport.y = @max(0.0, caret_y - PAD_Y);
            } else if (caret_y + LINE_HEIGHT > scroll_info.viewport.y + scroll_info.viewport.h - PAD_Y) {
                scroll_info.viewport.y = @max(0.0, caret_y + LINE_HEIGHT - scroll_info.viewport.h + PAD_Y);
            }
        }
        if (scroll_info.viewport.w > 0) {
            if (caret_x < scroll_info.viewport.x + GUTTER_WIDTH + PAD_X) {
                scroll_info.viewport.x = @max(0.0, caret_x - GUTTER_WIDTH - PAD_X);
            } else if (caret_x > scroll_info.viewport.x + scroll_info.viewport.w - 28.0) {
                scroll_info.viewport.x = @max(0.0, caret_x - scroll_info.viewport.w + 36.0);
            }
        }
    }

    var scroll_area = dvui.scrollArea(@src(), .{ .scroll_info = scroll_info }, .{
        .expand = .both,
        .background = false,
    });
    defer scroll_area.deinit();

    // 画布实体区域：铺满至少当前视口或文档虚拟尺寸
    const canvas_w = @max(content_w, scroll_info.viewport.w);
    const canvas_h = @max(content_h, scroll_info.viewport.h);
    var canvas = dvui.box(@src(), .{}, .{
        .min_size_content = .{ .w = canvas_w, .h = canvas_h },
        .background = false,
    });
    defer canvas.deinit();

    const canvas_id = canvas.data().id;
    const origin_rs = canvas.data().rectScale();
    const visible_clip = dvui.clipGet();

    // 处理外部主动请求聚焦编辑器
    if (last_focus_tick.* != state.editor_focus_tick) {
        last_focus_tick.* = state.editor_focus_tick;
        if (state.active_overlay == .none) {
            dvui.focusWidget(canvas_id, null, null);
        }
    }

    state.editor_focused = (dvui.focusedWidgetId() == canvas_id) and (state.active_overlay == .none);
    if (state.editor_focused) {
        // 告知窗口系统当前需要接收文本输入与中文输入法事件
        dvui.wantTextInput(origin_rs.r.toNatural());
    }

    // 处理画布上的鼠标点击、拖选、Alt+多光标与常规键盘编辑事件
    for (dvui.events()) |*e| {
        if (!dvui.eventMatchSimple(e, canvas.data())) continue;
        switch (e.evt) {
            .mouse => |me| {
                const local_pt = origin_rs.pointFromPhysical(me.p);
                const rel_x = local_pt.x - GUTTER_WIDTH - PAD_X;
                const rel_y = local_pt.y - PAD_Y;
                const line_idx: usize = if (state.line_bounds.len == 0 or rel_y <= 0)
                    0
                else
                    @min(@as(usize, @intFromFloat(@floor(rel_y / LINE_HEIGHT))), state.line_bounds.len - 1);
                const bound = if (state.line_bounds.len > 0) state.line_bounds[line_idx] else TextRange{ .start = 0, .end = 0 };
                const clicked_off = bound.start + findOffsetInLineAtX(fonts, state.text[bound.start..bound.end], rel_x);

                switch (me.action) {
                    .focus => {
                        e.handle(@src(), canvas.data());
                        dvui.focusWidget(canvas_id, null, e.num);
                        state.editor_focused = true;
                    },
                    .press => {
                        if (me.button == .left) {
                            e.handle(@src(), canvas.data());
                            dvui.focusWidget(canvas_id, null, e.num);
                            dvui.captureMouse(canvas.data(), e.num);
                            state.editor_focused = true;

                            const now_ns = dvui.frameTimeNS();
                            if ((now_ns - last_click_ns.*) < 360_000_000 and @max(clicked_off, last_click_off.*) - @min(clicked_off, last_click_off.*) <= 2) {
                                click_streak.* = @min(3, click_streak.* + 1);
                            } else {
                                click_streak.* = 1;
                            }
                            last_click_ns.* = now_ns;
                            last_click_off.* = clicked_off;

                            if (click_streak.* == 2) {
                                if (doc_ops.wordRangeAt(state.text, clicked_off)) |w| {
                                    const s = try state.allocator.alloc(SelectionRange, 1);
                                    s[0] = .{ .anchor = w.start, .active = w.end };
                                    state.applySelections(s, .none);
                                    drag_anchor.* = null;
                                    continue;
                                }
                            } else if (click_streak.* >= 3) {
                                const end_off = if (bound.end < state.text.len) bound.end + 1 else bound.end;
                                const s = try state.allocator.alloc(SelectionRange, 1);
                                s[0] = .{ .anchor = bound.start, .active = end_off };
                                state.applySelections(s, .none);
                                drag_anchor.* = null;
                                continue;
                            }

                            if (me.mod.alt()) {
                                // Alt + 单击：追加或移除独立光标
                                var existing_idx: ?usize = null;
                                for (state.selections, 0..) |sel, idx| {
                                    if (sel.isCollapsed() and sel.active == clicked_off) {
                                        existing_idx = idx;
                                        break;
                                    }
                                }
                                if (existing_idx != null and state.selections.len > 1) {
                                    var next = try state.allocator.alloc(SelectionRange, state.selections.len - 1);
                                    var p: usize = 0;
                                    for (state.selections, 0..) |sel, idx| {
                                        if (idx != existing_idx.?) {
                                            next[p] = sel;
                                            p += 1;
                                        }
                                    }
                                    state.applySelections(next, .none);
                                    drag_anchor.* = null;
                                } else {
                                    var next = try state.allocator.alloc(SelectionRange, state.selections.len + 1);
                                    @memcpy(next[0..state.selections.len], state.selections);
                                    next[state.selections.len] = SelectionRange.collapsed(clicked_off);
                                    const norm = try doc_ops.normalizeSelections(state.allocator, next, state.text.len, state.text);
                                    state.allocator.free(next);
                                    state.applySelections(norm, .none);
                                    drag_anchor.* = clicked_off;
                                    drag_multi.* = true;
                                }
                            } else if (me.mod.shift()) {
                                const anchor = state.primarySelection().anchor;
                                const s = try state.allocator.alloc(SelectionRange, 1);
                                s[0] = .{ .anchor = anchor, .active = clicked_off };
                                state.applySelections(s, .none);
                                drag_anchor.* = anchor;
                                drag_multi.* = false;
                            } else {
                                const s = try state.allocator.alloc(SelectionRange, 1);
                                s[0] = SelectionRange.collapsed(clicked_off);
                                state.applySelections(s, .none);
                                drag_anchor.* = clicked_off;
                                drag_multi.* = false;
                            }
                        }
                    },
                    .motion => {
                        if (drag_anchor.*) |anchor| {
                            e.handle(@src(), canvas.data());
                            if (drag_multi.*) {
                                var next = try state.allocator.alloc(SelectionRange, state.selections.len);
                                @memcpy(next, state.selections);
                                // 更新最末一个或匹配该 anchor 的拖拽端
                                next[next.len - 1] = .{ .anchor = anchor, .active = clicked_off };
                                const norm = try doc_ops.normalizeSelections(state.allocator, next, state.text.len, state.text);
                                state.allocator.free(next);
                                state.applySelections(norm, .none);
                            } else {
                                const s = try state.allocator.alloc(SelectionRange, 1);
                                s[0] = .{ .anchor = anchor, .active = clicked_off };
                                state.applySelections(s, .none);
                            }
                        }
                    },
                    .release => {
                        if (me.button == .left) {
                            e.handle(@src(), canvas.data());
                            dvui.captureMouse(null, e.num);
                            drag_anchor.* = null;
                            drag_multi.* = false;
                        }
                    },
                    .position => {
                        if (local_pt.x >= GUTTER_WIDTH) {
                            dvui.cursorSet(.ibeam);
                        }
                    },
                    else => {},
                }
            },
            .key => |ke| {
                if (ke.action == .up or !state.editor_focused) continue;
                const has_cmd_or_ctrl = ke.mod.command() or ke.mod.control();
                const now_ms: i64 = @intCast(@divTrunc(dvui.frameTimeNS(), 1_000_000));

                // 撤销 / 重做
                if (has_cmd_or_ctrl and !ke.mod.alt() and ke.code == .z) {
                    e.handle(@src(), canvas.data());
                    if (ke.mod.shift()) try state.redo() else try state.undo();
                    continue;
                }
                // 全选 Cmd+A
                if (has_cmd_or_ctrl and !ke.mod.alt() and !ke.mod.shift() and ke.code == .a) {
                    e.handle(@src(), canvas.data());
                    const s = try state.allocator.alloc(SelectionRange, 1);
                    s[0] = .{ .anchor = 0, .active = state.text.len };
                    state.applySelections(s, .none);
                    continue;
                }
                // 复制 Cmd+C
                if (has_cmd_or_ctrl and !ke.mod.alt() and !ke.mod.shift() and ke.code == .c) {
                    e.handle(@src(), canvas.data());
                    copySelectionsToClipboard(state.allocator, state);
                    continue;
                }
                // 剪切 Cmd+X
                if (has_cmd_or_ctrl and !ke.mod.alt() and !ke.mod.shift() and ke.code == .x) {
                    e.handle(@src(), canvas.data());
                    copySelectionsToClipboard(state.allocator, state);
                    var has_sel = false;
                    for (state.selections) |sel| {
                        if (!sel.isCollapsed()) {
                            has_sel = true;
                            break;
                        }
                    }
                    const res = if (has_sel)
                        try doc_ops.deleteBackward(state.allocator, state.text, state.selections, false)
                    else
                        try doc_ops.deleteLines(state.allocator, state.text, state.selections);
                    try state.commitEdit(res.text, res.selections, false, now_ms);
                    state.setActionTitle("剪切");
                    continue;
                }
                // 粘贴 Cmd+V
                if (has_cmd_or_ctrl and !ke.mod.alt() and !ke.mod.shift() and ke.code == .v) {
                    e.handle(@src(), canvas.data());
                    const clip = dvui.clipboardText();
                    if (clip.len > 0) {
                        const res = try doc_ops.replaceSelections(state.allocator, state.text, state.selections, clip);
                        try state.commitEdit(res.text, res.selections, false, now_ms);
                        state.setActionTitle("粘贴");
                    }
                    continue;
                }
                // 常规方向键（支持可配置“跳转时同时选中”修饰键）
                if (ke.code == .left or ke.code == .right or ke.code == .up or ke.code == .down) {
                    const mod_set = dvuiModToSet(ke.mod);
                    const extend = if (state.keymap_cfg.selection_modifier) |sm|
                        mod_set.eql(switch (sm) {
                            .shift => .{ .shift = true },
                            .ctrl => .{ .ctrl = true },
                            .alt => .{ .alt = true },
                            .meta => .{ .meta = true },
                        })
                    else
                        false;
                    if (mod_set.isEmpty() or extend) {
                        e.handle(@src(), canvas.data());
                        const next_sels = switch (ke.code) {
                            .left => try doc_ops.moveHorizontally(state.allocator, .left, state.text, state.selections, extend),
                            .right => try doc_ops.moveHorizontally(state.allocator, .right, state.text, state.selections, extend),
                            .up => try doc_ops.moveVertically(state.allocator, .up, state.text, state.selections, extend),
                            .down => try doc_ops.moveVertically(state.allocator, .down, state.text, state.selections, extend),
                            else => unreachable,
                        };
                        state.applySelections(next_sels, .none);
                        continue;
                    }
                }
                // 退格 Backspace
                if (ke.code == .backspace) {
                    e.handle(@src(), canvas.data());
                    const res = try doc_ops.deleteBackward(state.allocator, state.text, state.selections, ke.mod.alt() or ke.mod.control());
                    try state.commitEdit(res.text, res.selections, false, now_ms);
                    continue;
                }
                // 前向删除 Delete
                if (ke.code == .delete) {
                    e.handle(@src(), canvas.data());
                    const res = try doc_ops.deleteForward(state.allocator, state.text, state.selections, ke.mod.alt() or ke.mod.control());
                    try state.commitEdit(res.text, res.selections, false, now_ms);
                    continue;
                }
                // 普通回车换行
                if ((ke.code == .enter or ke.code == .kp_enter) and !ke.mod.command() and !ke.mod.control() and !ke.mod.alt() and !ke.mod.shift()) {
                    e.handle(@src(), canvas.data());
                    const res = try doc_ops.insertNewline(state.allocator, state.text, state.selections);
                    try state.commitEdit(res.text, res.selections, false, now_ms);
                    continue;
                }
                // Tab / Shift+Tab 缩进
                if (ke.code == .tab and !ke.mod.command() and !ke.mod.control() and !ke.mod.alt()) {
                    e.handle(@src(), canvas.data());
                    const res = try doc_ops.indentSelections(state.allocator, state.text, state.selections, ke.mod.shift());
                    try state.commitEdit(res.text, res.selections, false, now_ms);
                    continue;
                }
            },
            .text => |te| {
                if (suppress_text_input or !state.editor_focused) continue;
                switch (te.action) {
                    .value => |v| {
                        if (!v.selected and v.txt.len > 0) {
                            e.handle(@src(), canvas.data());
                            const now_ms: i64 = @intCast(@divTrunc(dvui.frameTimeNS(), 1_000_000));
                            const res = try doc_ops.replaceSelections(state.allocator, state.text, state.selections, v.txt);
                            try state.commitEdit(res.text, res.selections, v.txt.len == 1, now_ms);
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    // 计算可见行索引区间，仅绘制视口内的行以保持高帧率
    const vis_local_top = origin_rs.pointFromPhysical(.{ .x = visible_clip.x, .y = visible_clip.y }).y - PAD_Y;
    const vis_local_bottom = origin_rs.pointFromPhysical(.{ .x = visible_clip.x, .y = visible_clip.y + visible_clip.h }).y - PAD_Y;
    const first_line: usize = if (vis_local_top <= 0 or state.line_bounds.len == 0)
        0
    else
        @min(@as(usize, @intFromFloat(@floor(vis_local_top / LINE_HEIGHT))), state.line_bounds.len - 1);
    const last_line: usize = if (state.line_bounds.len == 0)
        0
    else if (vis_local_bottom <= 0)
        0
    else
        @min(@as(usize, @intFromFloat(@ceil(vis_local_bottom / LINE_HEIGHT))), state.line_bounds.len - 1);

    // 1. 绘制行号槽背景与右侧分割线（随水平滚动固定在视口左侧）
    const gutter_x = scroll_info.viewport.x;
    const gutter_rect_phys = origin_rs.rectToPhysical(.{
        .x = gutter_x,
        .y = scroll_info.viewport.y,
        .w = GUTTER_WIDTH,
        .h = @max(canvas_h, scroll_info.viewport.h),
    });
    gutter_rect_phys.fill(.{}, .{ .color = .{ .color = palette.gutter_bg } });
    const gutter_sep_phys = origin_rs.rectToPhysical(.{
        .x = gutter_x + GUTTER_WIDTH - 1.0,
        .y = scroll_info.viewport.y,
        .w = 1.0,
        .h = @max(canvas_h, scroll_info.viewport.h),
    });
    gutter_sep_phys.fill(.{}, .{ .color = .{ .color = palette.gutter_border } });

    // 收集所有存在光标的行号，以便高亮当前行与行号
    var active_lines = try state.allocator.alloc(bool, @max(1, state.line_bounds.len));
    defer state.allocator.free(active_lines);
    @memset(active_lines, false);
    for (state.selections) |sel| {
        const lc = doc_ops.lineAndColumn(state.text, sel.active);
        if (lc.line < active_lines.len) active_lines[lc.line] = true;
    }

    // 2. 逐可见行绘制：当前行底色 + 多层高亮 + 语法着色文本
    const spans = state.analyzer.highlights;
    var span_cursor: usize = 0;
    if (first_line < state.line_bounds.len) {
        const first_start = state.line_bounds[first_line].start;
        while (span_cursor < spans.len and spans[span_cursor].end <= first_start) {
            span_cursor += 1;
        }
    }

    var line_idx = first_line;
    while (line_idx <= last_line and line_idx < state.line_bounds.len) : (line_idx += 1) {
        const bound = state.line_bounds[line_idx];
        const y = PAD_Y + @as(f32, @floatFromInt(line_idx)) * LINE_HEIGHT;

        // 当前行浅底高亮
        if (active_lines[line_idx]) {
            const line_bg_phys = origin_rs.rectToPhysical(.{
                .x = GUTTER_WIDTH,
                .y = y,
                .w = canvas_w - GUTTER_WIDTH,
                .h = LINE_HEIGHT,
            });
            line_bg_phys.fill(.{}, .{ .color = .{ .color = palette.active_line } });
        }

        // 同词/同文本高亮层
        for (state.occurrence_ranges) |occ| {
            drawLineRangeHighlight(fonts, state.text, bound, line_idx, occ, origin_rs, palette.occurrence, null);
        }

        // 查找匹配高亮层
        if (state.active_overlay == .find or state.active_overlay == .replace) {
            for (state.search_matches, 0..) |m, mi| {
                const is_active = (state.active_search_idx != null and state.active_search_idx.? == mi);
                drawLineRangeHighlight(
                    fonts,
                    state.text,
                    bound,
                    line_idx,
                    m,
                    origin_rs,
                    if (is_active) palette.search_active else palette.search,
                    null,
                );
            }
        }

        // 匹配括号高亮层
        for (state.bracket_highlights[0..state.bracket_highlight_count]) |br| {
            drawLineRangeHighlight(fonts, state.text, bound, line_idx, br, origin_rs, palette.bracket_fill, palette.bracket_border);
        }

        // 多选区高亮层
        for (state.selections) |sel| {
            const ord = sel.toOrdered(state.text.len);
            if (ord.end > ord.start) {
                drawLineRangeHighlight(fonts, state.text, bound, line_idx, ord, origin_rs, palette.selection, null);
            }
        }

        // 语法着色文本层（按 spans 切分单行切片并逐段绘制）
        const line_slice = state.text[bound.start..bound.end];
        var draw_x: f32 = GUTTER_WIDTH + PAD_X;
        const text_y: f32 = y + 2.0;
        var local_pos: usize = 0;
        var idx = span_cursor;

        while (idx < spans.len and spans[idx].start < bound.end) {
            const sp = spans[idx];
            const sp_start = if (sp.start > bound.start) @max(local_pos, sp.start - bound.start) else local_pos;
            const sp_end = @min(line_slice.len, sp.end - bound.start);

            if (sp_start > local_pos) {
                draw_x = drawMixedRun(fonts, line_slice[local_pos..sp_start], origin_rs, draw_x, text_y, palette.text_default);
            }
            if (sp_end > sp_start) {
                draw_x = drawMixedRun(fonts, line_slice[sp_start..sp_end], origin_rs, draw_x, text_y, palette.tokenColor(sp.category));
                local_pos = sp_end;
            }
            if (sp.end > bound.end) {
                span_cursor = idx;
                break;
            }
            idx += 1;
            span_cursor = idx;
        }
        if (local_pos < line_slice.len) {
            _ = drawMixedRun(fonts, line_slice[local_pos..], origin_rs, draw_x, text_y, palette.text_default);
        }

        // 行号文字（重绘在代码左侧固定槽内，确保水平滚动时不遮挡）
        var num_buf: [16]u8 = undefined;
        const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{line_idx + 1}) catch "";
        const num_w = fonts.mono.textSize(num_str).w;
        const num_x = gutter_x + GUTTER_WIDTH - 10.0 - num_w;
        const num_phys = origin_rs.pointToPhysical(.{ .x = num_x, .y = text_y });
        dvui.renderText(.{
            .font = fonts.mono.withSize(12.0),
            .text = num_str,
            .rs = origin_rs,
            .p = num_phys,
            .color = if (active_lines[line_idx]) palette.gutter_active_text else palette.gutter_text,
        }) catch {};
    }

    // 3. 绘制所有活动光标竖线（聚焦时或高亮提示）
    if (state.editor_focused) {
        for (state.selections, 0..) |sel, si| {
            const lc = doc_ops.lineAndColumn(state.text, sel.active);
            if (lc.line < first_line or lc.line > last_line or lc.line >= state.line_bounds.len) continue;
            const b = state.line_bounds[lc.line];
            const byte_col = doc_ops.utf8ByteOffsetForCol(state.text[b.start..b.end], lc.column);
            const cx = GUTTER_WIDTH + PAD_X + measureMixedWidth(fonts, state.text[b.start .. b.start + byte_col]);
            const cy = PAD_Y + @as(f32, @floatFromInt(lc.line)) * LINE_HEIGHT + 1.0;
            const caret_phys = origin_rs.rectToPhysical(.{ .x = cx, .y = cy, .w = 2.0, .h = LINE_HEIGHT - 2.0 });
            caret_phys.fill(.{}, .{ .color = .{ .color = if (si == 0) palette.caret_primary else palette.caret_secondary } });
        }
    }
}
