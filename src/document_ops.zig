// src/document_ops.zig
// 纯函数 UTF-8 文档与多光标演算引擎：对齐 IDEA 33 条快捷键与编辑操作的精准文本/选区状态迁移（全量逐行中文注释）

const std = @import("std");
const model = @import("model.zig");

const ColumnCaretAnchor = model.ColumnCaretAnchor;
const SelectionRange = model.SelectionRange;
const TextEditResult = model.TextEditResult;
const TextRange = model.TextRange;

/// 将字节偏移钳制到文本长度内，并向后退到合法 UTF-8 码点起始字节
pub fn clampUtf8Offset(text: []const u8, offset: usize) usize {
    // 钳制到文本总字节数
    var pos = @min(offset, text.len);
    // 若落在 UTF-8 续字节（10xxxxxx）上则回退到首字节
    while (pos > 0 and pos < text.len and (text[pos] & 0b1100_0000) == 0b1000_0000) {
        pos -= 1;
    }
    return pos;
}

/// 返回给定偏移前一个 UTF-8 字符的起始字节偏移
pub fn utf8PrevChar(text: []const u8, offset: usize) usize {
    // 先钳制偏移量
    var pos = clampUtf8Offset(text, offset);
    if (pos == 0) return 0;
    // 先退 1 字节，再跳过所有续字节
    pos -= 1;
    while (pos > 0 and (text[pos] & 0b1100_0000) == 0b1000_0000) {
        pos -= 1;
    }
    return pos;
}

/// 返回给定偏移后一个 UTF-8 字符的结束字节偏移
pub fn utf8NextChar(text: []const u8, offset: usize) usize {
    // 先钳制偏移量
    const pos = clampUtf8Offset(text, offset);
    if (pos >= text.len) return text.len;
    // 根据 UTF-8 首字节长度跳过整个码点
    const seq_len = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
    return @min(text.len, pos + seq_len);
}

/// 统计字节切片中包含的 UTF-8 码点数量（用于逻辑列号计算）
pub fn utf8CharCount(slice: []const u8) usize {
    // 记录码点总数
    var count: usize = 0;
    var i: usize = 0;
    while (i < slice.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
        i = @min(slice.len, i + seq_len);
        count += 1;
    }
    return count;
}

/// 根据逻辑字符列号返回切片内的字节偏移
pub fn utf8ByteOffsetForCol(slice: []const u8, target_col: usize) usize {
    // 逐码点推进直到达到目标列号或行尾
    var col: usize = 0;
    var i: usize = 0;
    while (i < slice.len and col < target_col) {
        const seq_len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
        i = @min(slice.len, i + seq_len);
        col += 1;
    }
    return i;
}

/// 行列坐标结构（0-based 行号与 0-based UTF-8 字符列号）
pub const LineColumn = struct {
    // 0-based 行号
    line: usize,
    // 0-based 逻辑字符列号
    column: usize,
};

/// 计算全文每一行的 [start, end) 字节边界列表（不含换行符 \n）
pub fn computeLineBounds(allocator: std.mem.Allocator, text: []const u8) ![]TextRange {
    // 初始化动态数组
    var bounds: std.ArrayList(TextRange) = .empty;
    errdefer bounds.deinit(allocator);

    // 逐字节扫描换行符并切分每行区间
    var line_start: usize = 0;
    for (text, 0..) |ch, i| {
        if (ch == '\n') {
            try bounds.append(allocator, .{ .start = line_start, .end = i });
            line_start = i + 1;
        }
    }
    // 追加最后一行（即使文本以换行符结尾也会产生一个末尾空行）
    try bounds.append(allocator, .{ .start = line_start, .end = text.len });
    return bounds.toOwnedSlice(allocator);
}

/// 将任意字节偏移映射为 0-based 行号与 UTF-8 字符列号
pub fn lineAndColumn(text: []const u8, offset: usize) LineColumn {
    // 钳制到合法 UTF-8 边界
    const safe = clampUtf8Offset(text, offset);
    var line: usize = 0;
    var line_start: usize = 0;
    // 线性统计之前的换行符数量与最近行首偏移
    for (text[0..safe], 0..) |ch, i| {
        if (ch == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    return .{
        .line = line,
        .column = utf8CharCount(text[line_start..safe]),
    };
}

/// 将 0-based 行号与 UTF-8 字符列号转换回文本中的合法字节偏移
pub fn offsetAt(text: []const u8, bounds: []const TextRange, line: usize, column: usize) usize {
    // 若行列表为空则退回 0
    if (bounds.len == 0) return 0;
    // 钳制行号到有效范围
    const safe_line = @min(line, bounds.len - 1);
    const b = bounds[safe_line];
    // 在该行内按字符列号推进并钳制到行尾
    const byte_col = utf8ByteOffsetForCol(text[b.start..b.end], column);
    return b.start + byte_col;
}

/// 统计单行前导缩进（空格与制表符）所占字节数
pub fn leadingIndentBytes(text: []const u8, bound: TextRange) usize {
    // 从行首向右跳过空白字符
    var pos = bound.start;
    while (pos < bound.end and (text[pos] == ' ' or text[pos] == '\t')) {
        pos += 1;
    }
    return pos - bound.start;
}

/// 归一化选区列表：钳制越界、按起点升序排列、合并重叠或重合的选区/光标并保留方向
pub fn normalizeSelections(
    allocator: std.mem.Allocator,
    selections: []const SelectionRange,
    limit: usize,
    text: []const u8,
) ![]SelectionRange {
    // 空输入至少保留一个位于文首的光标
    if (selections.len == 0) {
        const res = try allocator.alloc(SelectionRange, 1);
        res[0] = SelectionRange.collapsed(0);
        return res;
    }

    // 复制并钳制到合法 UTF-8 偏移
    var sorted = try allocator.alloc(SelectionRange, selections.len);
    defer allocator.free(sorted);
    for (selections, 0..) |sel, i| {
        sorted[i] = .{
            .anchor = clampUtf8Offset(text, @min(sel.anchor, limit)),
            .active = clampUtf8Offset(text, @min(sel.active, limit)),
        };
    }

    // 按有序区间起点升序、终点升序排序
    std.mem.sort(SelectionRange, sorted, limit, struct {
        fn lessThan(lim: usize, a: SelectionRange, b: SelectionRange) bool {
            const ra = a.toOrdered(lim);
            const rb = b.toOrdered(lim);
            if (ra.start != rb.start) return ra.start < rb.start;
            return ra.end < rb.end;
        }
    }.lessThan);

    // 顺序合并重叠选区或同位置光标
    var merged: std.ArrayList(SelectionRange) = .empty;
    errdefer merged.deinit(allocator);

    for (sorted) |current| {
        if (merged.items.len == 0) {
            try merged.append(allocator, current);
            continue;
        }
        const last_idx = merged.items.len - 1;
        const last = merged.items[last_idx];
        const prev_r = last.toOrdered(limit);
        const cur_r = current.toOrdered(limit);
        const prev_empty = prev_r.start == prev_r.end;
        const cur_empty = cur_r.start == cur_r.end;

        const overlaps = if (prev_empty and cur_empty)
            prev_r.start == cur_r.start
        else if (prev_empty or cur_empty)
            cur_r.start >= prev_r.start and cur_r.end <= prev_r.end
        else
            cur_r.start <= prev_r.end;

        if (!overlaps) {
            try merged.append(allocator, current);
        } else {
            const start = @min(prev_r.start, cur_r.start);
            const end = @max(prev_r.end, cur_r.end);
            const backward = last.isBackward() or current.isBackward();
            merged.items[last_idx] = if (backward)
                .{ .anchor = end, .active = start }
            else
                .{ .anchor = start, .active = end };
        }
    }

    return merged.toOwnedSlice(allocator);
}

/// 收集选区集合覆盖到的全部唯一行号（升序排列）
fn uniqueSelectedLines(
    allocator: std.mem.Allocator,
    text: []const u8,
    bounds: []const TextRange,
    norm_sels: []const SelectionRange,
) ![]usize {
    // 用有序布尔/集合思路收集涉及的行号
    var lines: std.ArrayList(usize) = .empty;
    errdefer lines.deinit(allocator);

    for (norm_sels) |sel| {
        const range = sel.toOrdered(text.len);
        const start_line = lineAndColumn(text, range.start).line;
        var end_line = lineAndColumn(text, range.end).line;
        // 若选区终点刚好停在下一行第 0 列，则不把下一行算作选中行
        if (range.end > range.start and end_line < bounds.len and range.end == bounds[end_line].start) {
            end_line -= 1;
        }
        const top = @max(start_line, end_line);
        var l = start_line;
        while (l <= top) : (l += 1) {
            // 避免重复添加同一行号
            var exists = false;
            for (lines.items) |existing| {
                if (existing == l) {
                    exists = true;
                    break;
                }
            }
            if (!exists) try lines.append(allocator, l);
        }
    }

    std.mem.sort(usize, lines.items, {}, std.sort.asc(usize));
    return lines.toOwnedSlice(allocator);
}

/// 判断给定字节位置是否为词字符（支持 ASCII 字母/数字/_/$/中文多字节字符）
fn isWordCharAt(text: []const u8, pos: usize) bool {
    if (pos >= text.len) return false;
    const b = text[pos];
    // 非 ASCII 字节视为多字节 Unicode 词字符（忽略常见的全角空格/标点外先按多字节词处理）
    if (b >= 0x80) {
        // 解析 Unicode 码点以区分中文标点（如 ，。；：（）「」【】、“”）与文字
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
        if (pos + seq_len > text.len) return false;
        const cp = std.unicode.utf8Decode(text[pos .. pos + seq_len]) catch return false;
        return switch (cp) {
            0x3000...0x303f, 0xff01...0xff0f, 0xff1a...0xff20, 0xff3b...0xff40, 0xff5b...0xff65, 0x2018...0x2027 => false,
            else => true,
        };
    }
    return (b >= '0' and b <= '9') or
        (b >= 'A' and b <= 'Z') or
        (b >= 'a' and b <= 'z') or
        b == '_' or
        b == '$';
}

/// 判断字节是否为空白符
fn isSpaceByte(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

/// 字符类别枚举（用于词边界跳转）
const CharCat = enum { space, word, punct };

/// 返回指定 UTF-8 起始位置字符所属分类
fn charCategoryAt(text: []const u8, pos: usize) CharCat {
    if (pos >= text.len) return .space;
    if (isSpaceByte(text[pos])) return .space;
    if (isWordCharAt(text, pos)) return .word;
    return .punct;
}

/// 获取指定字节偏移所在的完整单词区间（若不在词字符上则返回 null）
pub fn wordRangeAt(text: []const u8, offset: usize) ?TextRange {
    if (text.len == 0) return null;
    const safe = clampUtf8Offset(text, offset);
    var anchor = if (safe < text.len) safe else utf8PrevChar(text, text.len);

    // 若光标紧贴词尾右侧，则向左回退一格命中该词
    if (!isWordCharAt(text, anchor) and anchor > 0) {
        const prev = utf8PrevChar(text, anchor);
        if (isWordCharAt(text, prev)) {
            anchor = prev;
        }
    }
    if (!isWordCharAt(text, anchor)) return null;

    var start = anchor;
    while (start > 0) {
        const prev = utf8PrevChar(text, start);
        if (!isWordCharAt(text, prev)) break;
        start = prev;
    }

    var end = utf8NextChar(text, anchor);
    while (end < text.len and isWordCharAt(text, end)) {
        end = utf8NextChar(text, end);
    }
    return .{ .start = start, .end = end };
}

/// 搜索全部字面匹配区间（不重叠）
pub fn searchRanges(allocator: std.mem.Allocator, query: []const u8, text: []const u8) ![]TextRange {
    // 空查询返回空列表
    if (query.len == 0) return allocator.alloc(TextRange, 0);

    var matches: std.ArrayList(TextRange) = .empty;
    errdefer matches.deinit(allocator);

    var pos: usize = 0;
    while (pos + query.len <= text.len) {
        if (std.mem.indexOfPos(u8, text, pos, query)) |found| {
            try matches.append(allocator, .{ .start = found, .end = found + query.len });
            pos = found + query.len;
        } else {
            break;
        }
    }
    return matches.toOwnedSlice(allocator);
}

/// 计算当前主光标/选区对应的全篇同词/同文本高亮区间（至少 2 个字符或选中内容非空才高亮）
pub fn occurrenceRanges(
    allocator: std.mem.Allocator,
    primary: SelectionRange,
    text: []const u8,
) ![]TextRange {
    const ordered = primary.toOrdered(text.len);
    var needle: []const u8 = "";
    if (ordered.end > ordered.start) {
        const sel_slice = text[ordered.start..ordered.end];
        if (std.mem.indexOfScalar(u8, sel_slice, '\n') == null) {
            needle = sel_slice;
        }
    } else if (wordRangeAt(text, ordered.start)) |word| {
        needle = text[word.start..word.end];
    }

    if (needle.len == 0) return allocator.alloc(TextRange, 0);
    const all = try searchRanges(allocator, needle, text);
    // 只有出现次数大于 1 时才高亮全部同词
    if (all.len <= 1) {
        allocator.free(all);
        return allocator.alloc(TextRange, 0);
    }
    return all;
}

// MARK: - 导航与跳转

/// 跳到行首 Smart Home：在首个非空白字符与第 0 列之间切换
pub fn moveToLineStart(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out = try allocator.alloc(SelectionRange, norm.len);
    defer allocator.free(out);
    for (norm, 0..) |sel, i| {
        const lc = lineAndColumn(text, sel.active);
        const bound = bounds[lc.line];
        const smart_offset = bound.start + leadingIndentBytes(text, bound);
        const target = if (sel.active == smart_offset) bound.start else smart_offset;
        out[i] = if (extend) .{ .anchor = sel.anchor, .active = target } else SelectionRange.collapsed(target);
    }
    return normalizeSelections(allocator, out, text.len, text);
}

/// 跳到行尾
pub fn moveToLineEnd(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out = try allocator.alloc(SelectionRange, norm.len);
    defer allocator.free(out);
    for (norm, 0..) |sel, i| {
        const lc = lineAndColumn(text, sel.active);
        const target = bounds[lc.line].end;
        out[i] = if (extend) .{ .anchor = sel.anchor, .active = target } else SelectionRange.collapsed(target);
    }
    return normalizeSelections(allocator, out, text.len, text);
}

/// 跳到文件头
pub fn moveToFileStart(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const res = try allocator.alloc(SelectionRange, 1);
    if (!extend) {
        res[0] = SelectionRange.collapsed(0);
        return res;
    }
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    res[0] = .{ .anchor = norm[0].anchor, .active = 0 };
    return res;
}

/// 跳到文件尾
pub fn moveToFileEnd(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const res = try allocator.alloc(SelectionRange, 1);
    if (!extend) {
        res[0] = SelectionRange.collapsed(text.len);
        return res;
    }
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    res[0] = .{ .anchor = norm[norm.len - 1].anchor, .active = text.len };
    return res;
}

/// 单光标向左跨一个词边界
fn stepWordLeft(text: []const u8, offset: usize) usize {
    var pos = clampUtf8Offset(text, offset);
    while (pos > 0) {
        const prev = utf8PrevChar(text, pos);
        if (!isSpaceByte(text[prev])) break;
        pos = prev;
    }
    if (pos > 0) {
        const cat = charCategoryAt(text, utf8PrevChar(text, pos));
        while (pos > 0) {
            const prev = utf8PrevChar(text, pos);
            if (charCategoryAt(text, prev) != cat) break;
            pos = prev;
        }
    }
    return pos;
}

/// 单光标向右跨一个词边界
fn stepWordRight(text: []const u8, offset: usize) usize {
    var pos = clampUtf8Offset(text, offset);
    while (pos < text.len and isSpaceByte(text[pos])) {
        pos = utf8NextChar(text, pos);
    }
    if (pos < text.len) {
        const cat = charCategoryAt(text, pos);
        while (pos < text.len and charCategoryAt(text, pos) == cat) {
            pos = utf8NextChar(text, pos);
        }
    }
    return pos;
}

/// 前跳一个词（支持同步扩展选区）
pub fn moveWordLeft(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    var out = try allocator.alloc(SelectionRange, norm.len);
    for (norm, 0..) |sel, i| {
        const next = stepWordLeft(text, sel.active);
        out[i] = if (extend) .{ .anchor = sel.anchor, .active = next } else SelectionRange.collapsed(next);
    }
    return out;
}

/// 后跳一个词（支持同步扩展选区）
pub fn moveWordRight(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    var out = try allocator.alloc(SelectionRange, norm.len);
    for (norm, 0..) |sel, i| {
        const next = stepWordRight(text, sel.active);
        out[i] = if (extend) .{ .anchor = sel.anchor, .active = next } else SelectionRange.collapsed(next);
    }
    return out;
}

/// 常规左右方向键移动或扩展选区（不扩展且存在选区时先折叠到选区对应端点）
pub fn moveHorizontally(
    allocator: std.mem.Allocator,
    dir: enum { left, right },
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    const raw = try allocator.alloc(SelectionRange, norm.len);
    defer allocator.free(raw);

    for (norm, 0..) |sel, i| {
        if (!extend and !sel.isCollapsed()) {
            const ord = sel.toOrdered(text.len);
            raw[i] = SelectionRange.collapsed(if (dir == .left) ord.start else ord.end);
        } else {
            const next = if (dir == .left) utf8PrevChar(text, sel.active) else utf8NextChar(text, sel.active);
            raw[i] = if (extend) .{ .anchor = sel.anchor, .active = next } else SelectionRange.collapsed(next);
        }
    }
    return normalizeSelections(allocator, raw, text.len, text);
}

/// 常规上下方向键移动或扩展选区
pub fn moveVertically(
    allocator: std.mem.Allocator,
    dir: enum { up, down },
    text: []const u8,
    selections: []const SelectionRange,
    extend: bool,
) ![]SelectionRange {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    const raw = try allocator.alloc(SelectionRange, norm.len);
    defer allocator.free(raw);

    for (norm, 0..) |sel, i| {
        const lc = lineAndColumn(text, sel.active);
        const target = if (dir == .up)
            (if (lc.line == 0) 0 else offsetAt(text, bounds, lc.line - 1, lc.column))
        else
            (if (lc.line + 1 >= bounds.len) text.len else offsetAt(text, bounds, lc.line + 1, lc.column));
        raw[i] = if (extend) .{ .anchor = sel.anchor, .active = target } else SelectionRange.collapsed(target);
    }
    return normalizeSelections(allocator, raw, text.len, text);
}

/// 跳转到 1-based 行号（可选 1-based 列号，未传列号时停在该行首个非空白字符处）
pub fn gotoLine(
    allocator: std.mem.Allocator,
    text: []const u8,
    line_1based: usize,
    col_1based: ?usize,
) ![]SelectionRange {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const target_idx = if (line_1based == 0) 0 else @min(line_1based - 1, bounds.len - 1);
    const b = bounds[target_idx];
    const target_offset = if (col_1based) |col| blk: {
        const zero_col = if (col == 0) 0 else col - 1;
        break :blk offsetAt(text, bounds, target_idx, zero_col);
    } else b.start + leadingIndentBytes(text, b);

    const res = try allocator.alloc(SelectionRange, 1);
    res[0] = SelectionRange.collapsed(target_offset);
    return res;
}

// MARK: - 文本与行编辑（真实更新文本和选区）

/// 统一把文本切片拼接回带换行符的完整字符串
fn joinLineSlices(allocator: std.mem.Allocator, lines: []const []const u8) ![]u8 {
    // 累加所有行内容和分隔换行符长度
    var total_len: usize = 0;
    for (lines, 0..) |l, idx| {
        total_len += l.len;
        if (idx + 1 < lines.len) total_len += 1;
    }
    var buf = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    for (lines, 0..) |l, idx| {
        if (l.len > 0) {
            @memcpy(buf[pos .. pos + l.len], l);
            pos += l.len;
        }
        if (idx + 1 < lines.len) {
            buf[pos] = '\n';
            pos += 1;
        }
    }
    return buf;
}

/// 把全文拆分成可变的 ArrayList([]const u8) 视图，便于插删行操作
fn splitLinesList(allocator: std.mem.Allocator, text: []const u8) !std.ArrayList([]const u8) {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    for (bounds) |b| {
        try list.append(allocator, text[b.start..b.end]);
    }
    return list;
}

/// 用给定字符串替换所有当前选区（多光标批量输入/粘贴核心）
pub fn replaceSelections(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    inserted: []const u8,
) !TextEditResult {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    errdefer allocator.free(next_sels);

    var cursor: usize = 0;
    for (norm, 0..) |sel, i| {
        const ord = sel.toOrdered(text.len);
        try out.appendSlice(allocator, text[cursor..ord.start]);
        try out.appendSlice(allocator, inserted);
        next_sels[i] = SelectionRange.collapsed(out.items.len);
        cursor = ord.end;
    }
    try out.appendSlice(allocator, text[cursor..]);

    const new_text = try out.toOwnedSlice(allocator);
    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    allocator.free(next_sels);
    return .{ .text = new_text, .selections = final_sels };
}

/// 退格删除（支持单字符或按词退格，并兼容多光标）
pub fn deleteBackward(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    by_word: bool,
) !TextEditResult {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    errdefer allocator.free(next_sels);

    var cursor: usize = 0;
    for (norm, 0..) |sel, i| {
        const ord = sel.toOrdered(text.len);
        const del_start = if (ord.end > ord.start)
            ord.start
        else if (by_word)
            @max(cursor, stepWordLeft(text, ord.start))
        else
            @max(cursor, utf8PrevChar(text, ord.start));

        try out.appendSlice(allocator, text[cursor..del_start]);
        next_sels[i] = SelectionRange.collapsed(out.items.len);
        cursor = ord.end;
    }
    try out.appendSlice(allocator, text[cursor..]);

    const new_text = try out.toOwnedSlice(allocator);
    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    allocator.free(next_sels);
    return .{ .text = new_text, .selections = final_sels };
}

/// 前向删除 Delete（支持单字符或按词前向删除，并兼容多光标）
pub fn deleteForward(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    by_word: bool,
) !TextEditResult {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    errdefer allocator.free(next_sels);

    var cursor: usize = 0;
    for (norm, 0..) |sel, i| {
        const ord = sel.toOrdered(text.len);
        const next_bound = if (i + 1 < norm.len) norm[i + 1].toOrdered(text.len).start else text.len;
        const del_end = if (ord.end > ord.start)
            ord.end
        else if (by_word)
            @min(next_bound, stepWordRight(text, ord.end))
        else
            @min(next_bound, utf8NextChar(text, ord.end));

        try out.appendSlice(allocator, text[cursor..ord.start]);
        next_sels[i] = SelectionRange.collapsed(out.items.len);
        cursor = del_end;
    }
    try out.appendSlice(allocator, text[cursor..]);

    const new_text = try out.toOwnedSlice(allocator);
    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    allocator.free(next_sels);
    return .{ .text = new_text, .selections = final_sels };
}

// MARK: - 剪贴板

/// 计算 Cmd+C / Cmd+X 需要写入系统剪贴板的文本
/// 有非空选区：按选区顺序用 \n 拼接各选区内容（折叠光标不产生多余空行）
/// 无选区：按行号升序去重所有光标所在行，逐行写入「整行文本 + \n」；空文档写入空串
pub fn extractClipboardText(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) ![]u8 {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    // 先判断是否存在非空选区，决定走选区级还是行级语义
    var has_non_empty = false;
    for (norm) |sel| {
        const ord = sel.toOrdered(text.len);
        if (ord.start != ord.end) {
            has_non_empty = true;
            break;
        }
    }

    if (has_non_empty) {
        var first = true;
        for (norm) |sel| {
            const ord = sel.toOrdered(text.len);
            // 折叠光标没有内容可复制，直接跳过，避免拼出多余换行
            if (ord.start == ord.end) continue;
            if (!first) try out.append(allocator, '\n');
            first = false;
            try out.appendSlice(allocator, text[ord.start..ord.end]);
        }
        return out.toOwnedSlice(allocator);
    }

    // 空文档没有任何行内容可复制，直接返回空串
    if (text.len == 0) return out.toOwnedSlice(allocator);

    // 行级语义：同行的多个光标只复制一次，跨行按行号升序拼接
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);

    for (target_lines) |line| {
        const b = bounds[line];
        try out.appendSlice(allocator, text[b.start..b.end]);
        try out.append(allocator, '\n');
    }

    return out.toOwnedSlice(allocator);
}

/// 只删除非空选区的内容（Cmd+X 在有选区时调用）
/// 折叠光标不删除任何字符，只随前面被删掉的字节整体左移，保持原列位置
pub fn deleteSelectionContents(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    errdefer allocator.free(next_sels);

    var cursor: usize = 0;
    for (norm, 0..) |sel, i| {
        const ord = sel.toOrdered(text.len);
        // 保留选区起点之前的文本；折叠光标时 start == end，等于什么都没删
        try out.appendSlice(allocator, text[cursor..ord.start]);
        next_sels[i] = SelectionRange.collapsed(out.items.len);
        cursor = ord.end;
    }
    try out.appendSlice(allocator, text[cursor..]);

    const new_text = try out.toOwnedSlice(allocator);
    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    allocator.free(next_sels);
    return .{ .text = new_text, .selections = final_sels };
}

/// 普通回车换行（自动继承当前行前导缩进）
pub fn insertNewline(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    errdefer allocator.free(next_sels);

    var cursor: usize = 0;
    for (norm, 0..) |sel, i| {
        const ord = sel.toOrdered(text.len);
        const lc = lineAndColumn(text, ord.start);
        const indent_len = leadingIndentBytes(text, bounds[lc.line]);
        const indent = text[bounds[lc.line].start .. bounds[lc.line].start + indent_len];

        try out.appendSlice(allocator, text[cursor..ord.start]);
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, indent);
        next_sels[i] = SelectionRange.collapsed(out.items.len);
        cursor = ord.end;
    }
    try out.appendSlice(allocator, text[cursor..]);

    const new_text = try out.toOwnedSlice(allocator);
    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    allocator.free(next_sels);
    return .{ .text = new_text, .selections = final_sels };
}

/// Tab / Shift+Tab 缩进与反缩进（单光标无选区时插入两个空格，有选区或多行时整行缩进）
pub fn indentSelections(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    unindent: bool,
) !TextEditResult {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    // 单光标无选区按下 Tab 时直接插入 2 个空格
    if (!unindent and norm.len == 1 and norm[0].isCollapsed()) {
        return replaceSelections(allocator, text, norm, "  ");
    }

    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);

    var line_deltas = try allocator.alloc(isize, bounds.len);
    defer allocator.free(line_deltas);
    @memset(line_deltas, 0);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    for (bounds, 0..) |b, line_idx| {
        const line_slice = text[b.start..b.end];
        var selected = false;
        for (target_lines) |tl| {
            if (tl == line_idx) {
                selected = true;
                break;
            }
        }
        if (selected) {
            if (unindent) {
                var remove_count: usize = 0;
                if (line_slice.len > 0 and line_slice[0] == '\t') {
                    remove_count = 1;
                } else {
                    while (remove_count < 2 and remove_count < line_slice.len and line_slice[remove_count] == ' ') {
                        remove_count += 1;
                    }
                }
                line_deltas[line_idx] = -@as(isize, @intCast(remove_count));
                try out.appendSlice(allocator, line_slice[remove_count..]);
            } else {
                line_deltas[line_idx] = 2;
                try out.appendSlice(allocator, "  ");
                try out.appendSlice(allocator, line_slice);
            }
        } else {
            try out.appendSlice(allocator, line_slice);
        }
        if (line_idx + 1 < bounds.len) try out.append(allocator, '\n');
    }

    const new_text = try out.toOwnedSlice(allocator);
    const new_bounds = try computeLineBounds(allocator, new_text);
    defer allocator.free(new_bounds);

    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    defer allocator.free(next_sels);

    for (norm, 0..) |sel, i| {
        const a_lc = lineAndColumn(text, sel.anchor);
        const c_lc = lineAndColumn(text, sel.active);
        const a_col: usize = @intCast(@max(0, @as(isize, @intCast(a_lc.column)) + line_deltas[a_lc.line]));
        const c_col: usize = @intCast(@max(0, @as(isize, @intCast(c_lc.column)) + line_deltas[c_lc.line]));
        next_sels[i] = .{
            .anchor = offsetAt(new_text, new_bounds, a_lc.line, a_col),
            .active = offsetAt(new_text, new_bounds, c_lc.line, c_col),
        };
    }

    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    return .{ .text = new_text, .selections = final_sels };
}

/// 删除当前行（Cmd+Y）：支持多光标跨行删除，并保持列位置不变
pub fn deleteLines(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);

    const primary_col = lineAndColumn(text, norm[0].active).column;
    var lines = try splitLinesList(allocator, text);
    defer lines.deinit(allocator);

    // 逆序删除行以避免下标偏移
    var i: usize = target_lines.len;
    while (i > 0) {
        i -= 1;
        const line_idx = target_lines[i];
        if (lines.items.len == 1) {
            lines.items[0] = "";
        } else {
            _ = lines.orderedRemove(line_idx);
        }
    }

    const new_text = try joinLineSlices(allocator, lines.items);
    const new_bounds = try computeLineBounds(allocator, new_text);
    defer allocator.free(new_bounds);

    var next_sels = try allocator.alloc(SelectionRange, target_lines.len);
    defer allocator.free(next_sels);

    var removed_before: usize = 0;
    for (target_lines, 0..) |orig_line, idx| {
        const raw_line = if (orig_line >= removed_before) orig_line - removed_before else 0;
        const adj_line = @min(raw_line, lines.items.len - 1);
        removed_before += 1;
        next_sels[idx] = SelectionRange.collapsed(offsetAt(new_text, new_bounds, adj_line, primary_col));
    }

    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    return .{ .text = new_text, .selections = final_sels };
}

/// 复制当前行到下方（Cmd+D）：支持多光标逐行复制，并把光标放到新复制行同列
pub fn duplicateLines(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);

    var lines = try splitLinesList(allocator, text);
    defer lines.deinit(allocator);

    const CaretPos = struct { line: usize, col: usize };
    var next_carets = try allocator.alloc(CaretPos, target_lines.len);
    defer allocator.free(next_carets);

    var inserted_count: usize = 0;
    for (target_lines, 0..) |orig_line, idx| {
        const cur_idx = orig_line + inserted_count;
        var col: usize = 0;
        for (norm) |sel| {
            const lc = lineAndColumn(text, sel.active);
            if (lc.line == orig_line) {
                col = lc.column;
                break;
            }
        }
        const dup_slice = lines.items[cur_idx];
        try lines.insert(allocator, cur_idx + 1, dup_slice);
        inserted_count += 1;
        next_carets[idx] = .{ .line = cur_idx + 1, .col = col };
    }

    const new_text = try joinLineSlices(allocator, lines.items);
    const new_bounds = try computeLineBounds(allocator, new_text);
    defer allocator.free(new_bounds);

    var next_sels = try allocator.alloc(SelectionRange, next_carets.len);
    defer allocator.free(next_sels);
    for (next_carets, 0..) |c, idx| {
        next_sels[idx] = SelectionRange.collapsed(offsetAt(new_text, new_bounds, c.line, c.col));
    }

    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    return .{ .text = new_text, .selections = final_sels };
}

/// 折成两行但光标停在原位置（Cmd+Enter）
pub fn splitLines(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    errdefer allocator.free(next_sels);

    var cursor: usize = 0;
    for (norm, 0..) |sel, i| {
        const ord = sel.toOrdered(text.len);
        const lc = lineAndColumn(text, ord.start);
        const indent_len = leadingIndentBytes(text, bounds[lc.line]);
        const indent = text[bounds[lc.line].start .. bounds[lc.line].start + indent_len];

        try out.appendSlice(allocator, text[cursor..ord.start]);
        // 光标保持在插入换行符之前的位置
        next_sels[i] = SelectionRange.collapsed(out.items.len);
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, indent);
        cursor = ord.end;
    }
    try out.appendSlice(allocator, text[cursor..]);

    const new_text = try out.toOwnedSlice(allocator);
    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    allocator.free(next_sels);
    return .{ .text = new_text, .selections = final_sels };
}

/// 合并相邻两行（Shift+Cmd+J）：去除前一行末尾空白和下一行前导空白并用单空格拼接
pub fn joinLines(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);

    var lines = try splitLinesList(allocator, text);
    defer lines.deinit(allocator);
    // 记录为合并行动态分配的临时字符串以便统一释放
    var owned_temp: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_temp.items) |s| allocator.free(s);
        owned_temp.deinit(allocator);
    }

    const CaretPos = struct { line: usize, col: usize };
    var new_carets = try allocator.alloc(CaretPos, target_lines.len);
    defer allocator.free(new_carets);

    var merged_count: usize = 0;
    for (target_lines, 0..) |orig_line, i| {
        const idx = if (orig_line >= merged_count) orig_line - merged_count else 0;
        if (idx + 1 >= lines.items.len) {
            const safe_idx = @min(idx, lines.items.len - 1);
            new_carets[i] = .{ .line = safe_idx, .col = utf8CharCount(lines.items[safe_idx]) };
            continue;
        }

        const first = std.mem.trimEnd(u8, lines.items[idx], " \t");
        const second = std.mem.trimStart(u8, lines.items[idx + 1], " \t");
        const sep: []const u8 = if (first.len > 0 and second.len > 0) " " else "";
        const caret_col = utf8CharCount(first);
        const combined = try std.mem.concat(allocator, u8, &.{ first, sep, second });
        try owned_temp.append(allocator, combined);

        lines.items[idx] = combined;
        _ = lines.orderedRemove(idx + 1);
        merged_count += 1;
        new_carets[i] = .{ .line = idx, .col = caret_col };
    }

    const new_text = try joinLineSlices(allocator, lines.items);
    const new_bounds = try computeLineBounds(allocator, new_text);
    defer allocator.free(new_bounds);

    var next_sels = try allocator.alloc(SelectionRange, new_carets.len);
    defer allocator.free(next_sels);
    for (new_carets, 0..) |c, i| {
        next_sels[i] = SelectionRange.collapsed(offsetAt(new_text, new_bounds, c.line, c.col));
    }

    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    return .{ .text = new_text, .selections = final_sels };
}

/// 在当前行下方插入继承缩进的新行（Shift+Enter）
pub fn insertLineBelow(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    return insertLineAdjacent(allocator, text, selections, true);
}

/// 在当前行上方插入继承缩进的新行（Shift+Cmd+Enter）
pub fn insertLineAbove(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    return insertLineAdjacent(allocator, text, selections, false);
}

/// 上下插行共用实现：保持缩进并把光标定位到新插入行缩进之后
fn insertLineAdjacent(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    below: bool,
) !TextEditResult {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);
    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);

    var lines = try splitLinesList(allocator, text);
    defer lines.deinit(allocator);

    const CaretPos = struct { line: usize, col: usize };
    var next_carets = try allocator.alloc(CaretPos, target_lines.len);
    defer allocator.free(next_carets);

    var inserted: usize = 0;
    for (target_lines, 0..) |orig_line, i| {
        const idx = orig_line + inserted;
        const cur_line = lines.items[idx];
        var indent_len: usize = 0;
        while (indent_len < cur_line.len and (cur_line[indent_len] == ' ' or cur_line[indent_len] == '\t')) {
            indent_len += 1;
        }
        const indent = cur_line[0..indent_len];
        const insert_at = if (below) idx + 1 else idx;
        try lines.insert(allocator, insert_at, indent);
        inserted += 1;
        next_carets[i] = .{ .line = insert_at, .col = utf8CharCount(indent) };
    }

    const new_text = try joinLineSlices(allocator, lines.items);
    const new_bounds = try computeLineBounds(allocator, new_text);
    defer allocator.free(new_bounds);

    var next_sels = try allocator.alloc(SelectionRange, next_carets.len);
    defer allocator.free(next_sels);
    for (next_carets, 0..) |c, i| {
        next_sels[i] = SelectionRange.collapsed(offsetAt(new_text, new_bounds, c.line, c.col));
    }

    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    return .{ .text = new_text, .selections = final_sels };
}

/// 向上或向下整行搬移（Alt+Up / Alt+Down），并保留选区方向与相对列号
pub fn moveLines(
    allocator: std.mem.Allocator,
    dir: enum { up, down },
    text: []const u8,
    selections: []const SelectionRange,
) !TextEditResult {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    if (bounds.len <= 1) {
        return .{
            .text = try allocator.dupe(u8, text),
            .selections = try allocator.dupe(SelectionRange, norm),
        };
    }

    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);
    const start_line = target_lines[0];
    const end_line = target_lines[target_lines.len - 1];

    if ((dir == .up and start_line == 0) or (dir == .down and end_line + 1 >= bounds.len)) {
        return .{
            .text = try allocator.dupe(u8, text),
            .selections = try allocator.dupe(SelectionRange, norm),
        };
    }

    var lines = try splitLinesList(allocator, text);
    defer lines.deinit(allocator);

    const line_delta: isize = if (dir == .up) -1 else 1;
    if (dir == .up) {
        const above = lines.orderedRemove(start_line - 1);
        try lines.insert(allocator, end_line, above);
    } else {
        const below = lines.orderedRemove(end_line + 1);
        try lines.insert(allocator, start_line, below);
    }

    const new_text = try joinLineSlices(allocator, lines.items);
    const new_bounds = try computeLineBounds(allocator, new_text);
    defer allocator.free(new_bounds);

    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    defer allocator.free(next_sels);
    for (norm, 0..) |sel, i| {
        const a_lc = lineAndColumn(text, sel.anchor);
        const c_lc = lineAndColumn(text, sel.active);
        const na_line: usize = @intCast(@as(isize, @intCast(a_lc.line)) + line_delta);
        const nc_line: usize = @intCast(@as(isize, @intCast(c_lc.line)) + line_delta);
        next_sels[i] = .{
            .anchor = offsetAt(new_text, new_bounds, na_line, a_lc.column),
            .active = offsetAt(new_text, new_bounds, nc_line, c_lc.column),
        };
    }

    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    return .{ .text = new_text, .selections = final_sels };
}

/// 切换注释时记录每行的缩进阈值与字符偏移变化量
const CommentLineAdj = struct {
    // 触发偏移调整的基准列位置
    threshold: usize,
    // 字符列号增减差值
    delta: isize,
};

/// 切换行注释（Cmd+/）：支持对齐公共缩进插入注释或批量取消注释，并动态调整选区位置
pub fn toggleLineComments(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
    comment_prefix: ?[]const u8,
) !TextEditResult {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    const prefix = comment_prefix orelse {
        return .{
            .text = try allocator.dupe(u8, text),
            .selections = try allocator.dupe(SelectionRange, norm),
        };
    };

    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const target_lines = try uniqueSelectedLines(allocator, text, bounds, norm);
    defer allocator.free(target_lines);

    // 收集非空目标行（若全是空行则直接针对全部目标行）
    var check_lines: std.ArrayList(usize) = .empty;
    defer check_lines.deinit(allocator);
    for (target_lines) |idx| {
        const line = text[bounds[idx].start..bounds[idx].end];
        if (std.mem.trim(u8, line, " \t").len > 0) {
            try check_lines.append(allocator, idx);
        }
    }
    const effective_check = if (check_lines.items.len > 0) check_lines.items else target_lines;

    var all_commented = true;
    for (effective_check) |idx| {
        const line = text[bounds[idx].start..bounds[idx].end];
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, prefix)) {
            all_commented = false;
            break;
        }
    }

    var lines = try splitLinesList(allocator, text);
    defer lines.deinit(allocator);
    var owned_temp: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_temp.items) |s| allocator.free(s);
        owned_temp.deinit(allocator);
    }

    var adjustments = try allocator.alloc(?CommentLineAdj, bounds.len);
    defer allocator.free(adjustments);
    @memset(adjustments, null);

    if (all_commented) {
        for (effective_check) |idx| {
            const line = lines.items[idx];
            const indent_len = leadingIndentBytes(text, bounds[idx]);
            const after = line[indent_len..];
            const has_space = after.len > prefix.len and after[prefix.len] == ' ';
            const remove_len = prefix.len + @as(usize, if (has_space) 1 else 0);
            const updated = try std.mem.concat(allocator, u8, &.{ line[0..indent_len], line[indent_len + remove_len ..] });
            try owned_temp.append(allocator, updated);
            lines.items[idx] = updated;
            adjustments[idx] = .{
                .threshold = utf8CharCount(line[0..indent_len]),
                .delta = -@as(isize, @intCast(utf8CharCount(line[indent_len .. indent_len + remove_len]))),
            };
        }
    } else {
        var min_indent: usize = std.math.maxInt(usize);
        for (effective_check) |idx| {
            const indent_len = leadingIndentBytes(text, bounds[idx]);
            if (indent_len < min_indent) min_indent = indent_len;
        }
        if (min_indent == std.math.maxInt(usize)) min_indent = 0;

        for (target_lines) |idx| {
            const line = lines.items[idx];
            const pad_len = if (line.len < min_indent) min_indent - line.len else 0;
            const insert_at = @min(min_indent, line.len);
            var buf = try allocator.alloc(u8, line.len + pad_len + prefix.len + 1);
            try owned_temp.append(allocator, buf);

            var p: usize = 0;
            @memcpy(buf[p .. p + insert_at], line[0..insert_at]);
            p += insert_at;
            if (pad_len > 0) {
                @memset(buf[p .. p + pad_len], ' ');
                p += pad_len;
            }
            @memcpy(buf[p .. p + prefix.len], prefix);
            p += prefix.len;
            buf[p] = ' ';
            p += 1;
            @memcpy(buf[p..], line[insert_at..]);

            lines.items[idx] = buf;
            adjustments[idx] = .{
                .threshold = min_indent,
                .delta = @as(isize, @intCast(pad_len + utf8CharCount(prefix) + 1)),
            };
        }
    }

    const new_text = try joinLineSlices(allocator, lines.items);
    const new_bounds = try computeLineBounds(allocator, new_text);
    defer allocator.free(new_bounds);

    var next_sels = try allocator.alloc(SelectionRange, norm.len);
    defer allocator.free(next_sels);

    for (norm, 0..) |sel, i| {
        next_sels[i] = .{
            .anchor = adjustCommentOffset(text, new_text, new_bounds, adjustments, sel.anchor),
            .active = adjustCommentOffset(text, new_text, new_bounds, adjustments, sel.active),
        };
    }

    const final_sels = try normalizeSelections(allocator, next_sels, new_text.len, new_text);
    return .{ .text = new_text, .selections = final_sels };
}

/// 根据注释前后行长度变化修正单个字节偏移
fn adjustCommentOffset(
    old_text: []const u8,
    new_text: []const u8,
    new_bounds: []const TextRange,
    adjustments: []const ?CommentLineAdj,
    offset: usize,
) usize {
    const lc = lineAndColumn(old_text, offset);
    if (lc.line >= adjustments.len) return offsetAt(new_text, new_bounds, lc.line, lc.column);
    const adj = adjustments[lc.line] orelse return offsetAt(new_text, new_bounds, lc.line, lc.column);
    const next_col: usize = if (adj.delta > 0) blk: {
        break :blk if (lc.column >= adj.threshold)
            lc.column + @as(usize, @intCast(adj.delta))
        else
            lc.column;
    } else blk: {
        if (lc.column > adj.threshold) {
            const shifted = @as(isize, @intCast(lc.column)) + adj.delta;
            break :blk @intCast(@max(@as(isize, @intCast(adj.threshold)), shifted));
        }
        break :blk lc.column;
    };
    return offsetAt(new_text, new_bounds, lc.line, next_col);
}

// MARK: - 多光标（可逆列光标与匹配项）

/// 可逆列光标延伸与回退（Ctrl+Shift+Up/Down）：记住起跳行与列锚点，跨短行不丢列
pub fn updateColumnCarets(
    allocator: std.mem.Allocator,
    dir: enum { up, down },
    text: []const u8,
    selections: []const SelectionRange,
    anchor_state: ?ColumnCaretAnchor,
) !struct { selections: []SelectionRange, next_anchor: ColumnCaretAnchor } {
    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);

    const primary = if (selections.len > 0) selections[0] else SelectionRange.collapsed(0);
    const primary_lc = lineAndColumn(text, primary.active);

    const base_anchor = anchor_state orelse ColumnCaretAnchor{
        .anchor_line = primary_lc.line,
        .head_line = primary_lc.line,
        .target_column = primary_lc.column,
    };

    const next_head_line = switch (dir) {
        .down => @min(bounds.len - 1, base_anchor.head_line + 1),
        .up => if (base_anchor.head_line > 0) base_anchor.head_line - 1 else 0,
    };

    const lower = @min(base_anchor.anchor_line, next_head_line);
    const upper = @max(base_anchor.anchor_line, next_head_line);
    var next_sels = try allocator.alloc(SelectionRange, upper - lower + 1);
    var line_idx = lower;
    var i: usize = 0;
    while (line_idx <= upper) : ({
        line_idx += 1;
        i += 1;
    }) {
        next_sels[i] = SelectionRange.collapsed(offsetAt(text, bounds, line_idx, base_anchor.target_column));
    }

    return .{
        .selections = next_sels,
        .next_anchor = .{
            .anchor_line = base_anchor.anchor_line,
            .head_line = next_head_line,
            .target_column = base_anchor.target_column,
        },
    };
}

/// 选中下一个匹配项（Ctrl+G）：单折叠光标先选当前词，之后依次向右回环追加未选中的匹配
pub fn selectNextOccurrence(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) ![]SelectionRange {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    const first_ord = norm[0].toOrdered(text.len);
    // 单折叠光标首次触发时先选中当前单词
    if (norm.len == 1 and first_ord.start == first_ord.end) {
        if (wordRangeAt(text, first_ord.start)) |word| {
            const res = try allocator.alloc(SelectionRange, 1);
            res[0] = .{ .anchor = word.start, .active = word.end };
            return res;
        }
        return allocator.dupe(SelectionRange, norm);
    }

    // 取第一个非空选区作为检索关键字
    var needle: []const u8 = "";
    for (norm) |sel| {
        const ord = sel.toOrdered(text.len);
        if (ord.end > ord.start) {
            needle = text[ord.start..ord.end];
            break;
        }
    }
    if (needle.len == 0) return allocator.dupe(SelectionRange, norm);

    const matches = try searchRanges(allocator, needle, text);
    defer allocator.free(matches);
    if (matches.len == 0) return allocator.dupe(SelectionRange, norm);

    const last_ord = norm[norm.len - 1].toOrdered(text.len);

    // 先找位于最后一个选区之后的匹配，再回环找前面的匹配
    var chosen: ?TextRange = null;
    for ([2]bool{ true, false }) |after_last| {
        for (matches) |m| {
            if (after_last and m.start < last_ord.end) continue;
            if (!after_last and m.start >= last_ord.end) continue;
            var already_selected = false;
            for (norm) |existing| {
                const eo = existing.toOrdered(text.len);
                if (eo.start == m.start and eo.end == m.end) {
                    already_selected = true;
                    break;
                }
            }
            if (!already_selected) {
                chosen = m;
                break;
            }
        }
        if (chosen != null) break;
    }

    const match = chosen orelse return allocator.dupe(SelectionRange, norm);
    var combined = try allocator.alloc(SelectionRange, norm.len + 1);
    defer allocator.free(combined);
    @memcpy(combined[0..norm.len], norm);
    combined[norm.len] = .{ .anchor = match.start, .active = match.end };
    return normalizeSelections(allocator, combined, text.len, text);
}

/// 选中全部匹配项（Ctrl+Cmd+G）
pub fn selectAllOccurrences(
    allocator: std.mem.Allocator,
    text: []const u8,
    selections: []const SelectionRange,
) ![]SelectionRange {
    const norm = try normalizeSelections(allocator, selections, text.len, text);
    defer allocator.free(norm);

    const primary_ord = norm[0].toOrdered(text.len);
    var needle: []const u8 = "";
    if (primary_ord.end > primary_ord.start) {
        needle = text[primary_ord.start..primary_ord.end];
    } else if (wordRangeAt(text, primary_ord.start)) |word| {
        needle = text[word.start..word.end];
    }
    if (needle.len == 0) return allocator.dupe(SelectionRange, norm);

    const matches = try searchRanges(allocator, needle, text);
    defer allocator.free(matches);
    if (matches.len == 0) return allocator.dupe(SelectionRange, norm);

    var raw = try allocator.alloc(SelectionRange, matches.len);
    defer allocator.free(raw);
    for (matches, 0..) |m, i| {
        raw[i] = .{ .anchor = m.start, .active = m.end };
    }
    return normalizeSelections(allocator, raw, text.len, text);
}

// MARK: - 括号匹配与层级扩选

fn isOpenBracket(ch: u8) bool {
    return ch == '(' or ch == '[' or ch == '{';
}

fn isCloseBracket(ch: u8) bool {
    return ch == ')' or ch == ']' or ch == '}';
}

fn matchingBracketChar(ch: u8) u8 {
    return switch (ch) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        ')' => '(',
        ']' => '[',
        '}' => '{',
        else => ch,
    };
}

fn isInRanges(idx: usize, ranges: []const TextRange) bool {
    for (ranges) |r| {
        if (idx >= r.start and idx < r.end) return true;
    }
    return false;
}

/// 跳过注释与字符串等非代码区间，向左查找最近未闭合的外层左括号偏移（Cmd+[）
pub fn findEnclosingOpenBracket(
    offset: usize,
    source: []const u8,
    non_code_ranges: []const TextRange,
) ?usize {
    var stack_buf: [256]u8 = undefined;
    var stack_len: usize = 0;

    var i = @min(offset, source.len);
    while (i > 0) {
        i -= 1;
        if (isInRanges(i, non_code_ranges)) continue;
        const ch = source[i];
        if (isCloseBracket(ch)) {
            if (stack_len < stack_buf.len) {
                stack_buf[stack_len] = ch;
                stack_len += 1;
            }
        } else if (isOpenBracket(ch)) {
            const expected_close = matchingBracketChar(ch);
            if (stack_len > 0 and stack_buf[stack_len - 1] == expected_close) {
                stack_len -= 1;
            } else {
                return i;
            }
        }
    }
    return null;
}

/// 括号配对跳转结果：包含成对左/右括号偏移及本次跳转目标位置
pub const BracketMatchInfo = struct {
    // 成对左括号偏移
    open_offset: usize,
    // 成对右括号偏移
    close_offset: usize,
    // 光标跳转目标偏移
    target_offset: usize,
};

/// 查找光标所在位置或紧邻左侧括号的配对另一端（Cmd+]）
pub fn findMatchingBracket(
    offset: usize,
    source: []const u8,
    non_code_ranges: []const TextRange,
) ?BracketMatchInfo {
    // 依次检查光标右侧和光标左侧两个紧邻字符
    var check_positions: [2]usize = undefined;
    var check_len: usize = 0;
    if (offset < source.len) {
        check_positions[check_len] = offset;
        check_len += 1;
    }
    if (offset > 0) {
        check_positions[check_len] = offset - 1;
        check_len += 1;
    }

    for (check_positions[0..check_len]) |pos| {
        if (isInRanges(pos, non_code_ranges)) continue;
        const ch = source[pos];
        if (!isOpenBracket(ch) and !isCloseBracket(ch)) continue;

        const is_open = isOpenBracket(ch);
        const target_char = matchingBracketChar(ch);
        var depth: usize = 0;
        var idx: isize = @as(isize, @intCast(pos)) + (if (is_open) @as(isize, 1) else @as(isize, -1));

        while (idx >= 0 and idx < @as(isize, @intCast(source.len))) {
            const uidx: usize = @intCast(idx);
            if (!isInRanges(uidx, non_code_ranges)) {
                const cur = source[uidx];
                if (cur == ch) {
                    depth += 1;
                } else if (cur == target_char) {
                    if (depth == 0) {
                        return .{
                            .open_offset = if (is_open) pos else uidx,
                            .close_offset = if (is_open) uidx else pos,
                            .target_offset = uidx,
                        };
                    }
                    depth -= 1;
                }
            }
            idx += if (is_open) @as(isize, 1) else @as(isize, -1);
        }
    }
    return null;
}

/// 收集源码中所有配对括号的“含括号外框”与“不含括号内框”候选区间
pub fn collectBracketPairRanges(
    allocator: std.mem.Allocator,
    source: []const u8,
    non_code_ranges: []const TextRange,
) ![]TextRange {
    const Entry = struct { ch: u8, start: usize };
    var stack: std.ArrayList(Entry) = .empty;
    defer stack.deinit(allocator);
    var ranges: std.ArrayList(TextRange) = .empty;
    errdefer ranges.deinit(allocator);

    for (source, 0..) |ch, i| {
        if (isInRanges(i, non_code_ranges)) continue;
        if (isOpenBracket(ch)) {
            try stack.append(allocator, .{ .ch = ch, .start = i });
        } else if (isCloseBracket(ch)) {
            const expected = matchingBracketChar(ch);
            var s = stack.items.len;
            while (s > 0) {
                s -= 1;
                if (stack.items[s].ch == expected) {
                    const open_start = stack.items[s].start;
                    stack.items.len = s;
                    try ranges.append(allocator, .{ .start = open_start, .end = i + 1 });
                    if (i > open_start + 1) {
                        try ranges.append(allocator, .{ .start = open_start + 1, .end = i });
                    }
                    break;
                }
            }
        }
    }
    return ranges.toOwnedSlice(allocator);
}

/// 文本层级候选条目（标记是否为行级候选，便于过滤跨多行 AST/括号边界的半截行）
const TextHierarchyItem = struct {
    range: TextRange,
    is_line: bool,
};

/// 判断行级区间与某 AST 节点或括号区间是否发生跨边界部分重叠
fn crossesBoundary(line: TextRange, span: TextRange) bool {
    return (span.start >= line.start and span.start < line.end and span.end > line.end) or
        (span.start < line.start and span.end > line.start and span.end <= line.end);
}

/// 收集通用文本层级候选区间（带行级标记）：单词 -> 去缩进行 -> 整行 -> 段落 -> 全文
fn collectTaggedTextHierarchyRanges(
    allocator: std.mem.Allocator,
    text: []const u8,
    selection: SelectionRange,
) ![]TextHierarchyItem {
    var candidates: std.ArrayList(TextHierarchyItem) = .empty;
    errdefer candidates.deinit(allocator);

    const ord = selection.toOrdered(text.len);
    if (wordRangeAt(text, ord.start)) |word| {
        try candidates.append(allocator, .{ .range = word, .is_line = false });
    }

    const bounds = try computeLineBounds(allocator, text);
    defer allocator.free(bounds);
    const lc = lineAndColumn(text, ord.start);

    if (lc.line < bounds.len) {
        const lb = bounds[lc.line];
        const trimmed_start = lb.start + leadingIndentBytes(text, lb);
        if (trimmed_start < lb.end) {
            try candidates.append(allocator, .{
                .range = .{ .start = trimmed_start, .end = lb.end },
                .is_line = true,
            });
        }
        try candidates.append(allocator, .{ .range = lb, .is_line = true });
    }

    // 按空行边界查找自然段落
    var para_start = lc.line;
    while (para_start > 0) {
        const prev_b = bounds[para_start - 1];
        if (std.mem.trim(u8, text[prev_b.start..prev_b.end], " \t").len == 0) break;
        para_start -= 1;
    }
    var para_end = lc.line;
    while (para_end + 1 < bounds.len) {
        const next_b = bounds[para_end + 1];
        if (std.mem.trim(u8, text[next_b.start..next_b.end], " \t").len == 0) break;
        para_end += 1;
    }
    if (para_end >= para_start and para_end < bounds.len) {
        try candidates.append(allocator, .{
            .range = .{
                .start = bounds[para_start].start,
                .end = bounds[para_end].end,
            },
            .is_line = false,
        });
    }

    if (text.len > 0) {
        try candidates.append(allocator, .{
            .range = .{ .start = 0, .end = text.len },
            .is_line = false,
        });
    }
    return candidates.toOwnedSlice(allocator);
}

/// 收集通用文本层级候选区间：单词 -> 去缩进行 -> 整行 -> 段落 -> 全文
pub fn collectTextHierarchyRanges(
    allocator: std.mem.Allocator,
    text: []const u8,
    selection: SelectionRange,
) ![]TextRange {
    const tagged = try collectTaggedTextHierarchyRanges(allocator, text, selection);
    defer allocator.free(tagged);
    var out = try allocator.alloc(TextRange, tagged.len);
    for (tagged, 0..) |item, i| {
        out[i] = item.range;
    }
    return out;
}

/// 从 AST 候选、括号候选与文本层级候选中挑选严格包含并大于当前选区的最小区间
pub fn pickExpandedCandidate(
    text: []const u8,
    selection: SelectionRange,
    extra_candidates: []const TextRange,
    non_code_ranges: []const TextRange,
    allocator: std.mem.Allocator,
) !SelectionRange {
    const ord = selection.toOrdered(text.len);
    const cur_len = ord.len();

    const text_cands = try collectTaggedTextHierarchyRanges(allocator, text, selection);
    defer allocator.free(text_cands);
    const bracket_cands = try collectBracketPairRanges(allocator, text, non_code_ranges);
    defer allocator.free(bracket_cands);

    var best: ?TextRange = null;

    // 1. 先检查文本层级候选（若行级候选与任一 AST 节点或配对括号发生跨边界部分重叠，则予以过滤）
    for (text_cands) |item| {
        const c = item.range;
        if (item.is_line) {
            var crosses = false;
            for (extra_candidates) |span| {
                if (crossesBoundary(c, span)) {
                    crosses = true;
                    break;
                }
            }
            if (!crosses) {
                for (bracket_cands) |span| {
                    if (crossesBoundary(c, span)) {
                        crosses = true;
                        break;
                    }
                }
            }
            if (crosses) continue;
        }
        if (c.start <= ord.start and c.end >= ord.end and c.len() > cur_len and (c.start < ord.start or c.end > ord.end)) {
            if (best == null or c.len() < best.?.len()) {
                best = c;
            }
        }
    }

    // 2. 再检查配对括号候选与 AST 节点候选
    const structural_slices = [_][]const TextRange{ bracket_cands, extra_candidates };
    for (structural_slices) |slice| {
        for (slice) |c| {
            if (c.start <= ord.start and c.end >= ord.end and c.len() > cur_len and (c.start < ord.start or c.end > ord.end)) {
                if (best == null or c.len() < best.?.len()) {
                    best = c;
                }
            }
        }
    }

    const chosen = best orelse return selection;
    return if (selection.isBackward())
        .{ .anchor = chosen.end, .active = chosen.start }
    else
        .{ .anchor = chosen.start, .active = chosen.end };
}

// MARK: - 单元测试

test "smart home toggles between first non-whitespace and col 0" {
    const gpa = std.testing.allocator;
    const src = "    const x = 1\n  const y = 2";

    const s0 = [_]SelectionRange{SelectionRange.collapsed(10)};
    const s1 = try moveToLineStart(gpa, src, &s0, false);
    defer gpa.free(s1);
    try std.testing.expectEqual(@as(usize, 4), s1[0].active);

    const s2 = try moveToLineStart(gpa, src, s1, false);
    defer gpa.free(s2);
    try std.testing.expectEqual(@as(usize, 0), s2[0].active);
}

test "line operations duplicate delete split join move and comment" {
    const gpa = std.testing.allocator;
    const src = "  alpha\n  beta";

    // 复制行到下方
    const dup = try duplicateLines(gpa, src, &[_]SelectionRange{SelectionRange.collapsed(4)});
    defer {
        gpa.free(dup.text);
        gpa.free(dup.selections);
    }
    try std.testing.expectEqualStrings("  alpha\n  alpha\n  beta", dup.text);

    // 切换注释与取消注释
    const c1 = try toggleLineComments(gpa, "  let a = 1\n  let b = 2", &[_]SelectionRange{.{ .anchor = 2, .active = 15 }}, "//");
    defer {
        gpa.free(c1.text);
        gpa.free(c1.selections);
    }
    try std.testing.expectEqualStrings("  // let a = 1\n  // let b = 2", c1.text);

    const c2 = try toggleLineComments(gpa, c1.text, c1.selections, "//");
    defer {
        gpa.free(c2.text);
        gpa.free(c2.selections);
    }
    try std.testing.expectEqualStrings("  let a = 1\n  let b = 2", c2.text);

    // 合并相邻两行
    const joined = try joinLines(gpa, "  hello   \n   world", &[_]SelectionRange{SelectionRange.collapsed(2)});
    defer {
        gpa.free(joined.text);
        gpa.free(joined.selections);
    }
    try std.testing.expectEqualStrings("  hello world", joined.text);
    try std.testing.expectEqual(@as(usize, 7), joined.selections[0].active);
}

test "reversible column carets and occurrence multicursor" {
    const gpa = std.testing.allocator;
    const src = "const foo = 1\nconst bar = 2\nconst baz = 3";

    // 向下增列光标两次，再向上收回一次
    const r1 = try updateColumnCarets(gpa, .down, src, &[_]SelectionRange{SelectionRange.collapsed(6)}, null);
    defer gpa.free(r1.selections);
    try std.testing.expectEqual(@as(usize, 2), r1.selections.len);

    const r2 = try updateColumnCarets(gpa, .down, src, r1.selections, r1.next_anchor);
    defer gpa.free(r2.selections);
    try std.testing.expectEqual(@as(usize, 3), r2.selections.len);

    const r3 = try updateColumnCarets(gpa, .up, src, r2.selections, r2.next_anchor);
    defer gpa.free(r3.selections);
    try std.testing.expectEqual(@as(usize, 2), r3.selections.len);

    // 选中下一个匹配与全部匹配
    const occ1 = try selectNextOccurrence(gpa, src, &[_]SelectionRange{SelectionRange.collapsed(1)});
    defer gpa.free(occ1);
    try std.testing.expectEqual(@as(usize, 1), occ1.len);
    try std.testing.expectEqualStrings("const", src[occ1[0].anchor..occ1[0].active]);

    const occ_all = try selectAllOccurrences(gpa, src, occ1);
    defer gpa.free(occ_all);
    try std.testing.expectEqual(@as(usize, 3), occ_all.len);
}

test "bracket lookup skips non code ranges" {
    const src = "fn demo() { const s = \"[fake]\"; return (1 + 2); }";
    const quote_start = std.mem.indexOfScalar(u8, src, '"').?;
    const quote_end = std.mem.lastIndexOfScalar(u8, src, '"').? + 1;
    const non_code = [_]TextRange{.{ .start = quote_start, .end = quote_end }};

    // 光标停在 return 处时向左找外层左括号，应跳过 "[fake]" 中的 '[' 命中 '{'
    const ret_pos = std.mem.indexOf(u8, src, "return").?;
    const brace_pos = std.mem.indexOfScalar(u8, src, '{').?;
    try std.testing.expectEqual(@as(?usize, brace_pos), findEnclosingOpenBracket(ret_pos, src, &non_code));
}

test "clipboard extraction copies whole lines when every caret is collapsed" {
    const gpa = std.testing.allocator;

    // 单光标：整行文本 + 末尾换行
    const single = try extractClipboardText(gpa, "  alpha\n  beta", &[_]SelectionRange{SelectionRange.collapsed(4)});
    defer gpa.free(single);
    try std.testing.expectEqualStrings("  alpha\n", single);

    // 多光标同行只复制一次，跨行按行号升序拼接
    const multi = try extractClipboardText(gpa, "aa\nbb\ncc", &[_]SelectionRange{
        SelectionRange.collapsed(7),
        SelectionRange.collapsed(1),
        SelectionRange.collapsed(2),
    });
    defer gpa.free(multi);
    try std.testing.expectEqualStrings("aa\ncc\n", multi);

    // 空文档没有任何行内容，复制结果为空串
    const empty = try extractClipboardText(gpa, "", &[_]SelectionRange{SelectionRange.collapsed(0)});
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("", empty);

    // 末行是空行时同样写入「空行 + 换行」
    const blank_line = try extractClipboardText(gpa, "aa\n", &[_]SelectionRange{SelectionRange.collapsed(3)});
    defer gpa.free(blank_line);
    try std.testing.expectEqualStrings("\n", blank_line);
}

test "clipboard extraction joins non empty selections and skips collapsed carets" {
    const gpa = std.testing.allocator;
    const src = "one two three";

    // 选区 0..3 = "one"、折叠光标位于 4、"three" = 8..13，折叠光标不产生空行
    const payload = try extractClipboardText(gpa, src, &[_]SelectionRange{
        .{ .anchor = 0, .active = 3 },
        SelectionRange.collapsed(4),
        .{ .anchor = 8, .active = 13 },
    });
    defer gpa.free(payload);
    try std.testing.expectEqualStrings("one\nthree", payload);
}

test "cut removes only non empty selections and keeps collapsed carets" {
    const gpa = std.testing.allocator;

    const res = try deleteSelectionContents(gpa, "abc def", &[_]SelectionRange{
        .{ .anchor = 0, .active = 3 },
        SelectionRange.collapsed(6),
    });
    defer {
        gpa.free(res.text);
        gpa.free(res.selections);
    }
    // 只删掉 "abc"，折叠光标原来在 6，删除后整体左移 3 个字节
    try std.testing.expectEqualStrings(" def", res.text);
    try std.testing.expectEqual(@as(usize, 2), res.selections.len);
    try std.testing.expectEqual(@as(usize, 0), res.selections[0].active);
    try std.testing.expectEqual(@as(usize, 3), res.selections[1].active);
}

test "deleteLines removes every line when multicursors cover the whole document" {
    const gpa = std.testing.allocator;

    // 三个光标分别落在三行上，一次删完全部行
    const all = try deleteLines(gpa, "a\nb\nc", &[_]SelectionRange{
        SelectionRange.collapsed(0),
        SelectionRange.collapsed(2),
        SelectionRange.collapsed(4),
    });
    defer {
        gpa.free(all.text);
        gpa.free(all.selections);
    }
    try std.testing.expectEqualStrings("", all.text);
    try std.testing.expectEqual(@as(usize, 1), all.selections.len);
    try std.testing.expectEqual(@as(usize, 0), all.selections[0].active);

    // 文档以换行结尾时末行为空行，一起删除同样不能崩溃
    const trailing = try deleteLines(gpa, "a\nb\n", &[_]SelectionRange{
        SelectionRange.collapsed(0),
        SelectionRange.collapsed(2),
        SelectionRange.collapsed(4),
    });
    defer {
        gpa.free(trailing.text);
        gpa.free(trailing.selections);
    }
    try std.testing.expectEqualStrings("", trailing.text);
}
