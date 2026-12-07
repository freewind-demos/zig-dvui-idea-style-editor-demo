// src/language_ts.zig
// 基于真实 Tree-sitter C 库的多语言分析器：驱动语法着色、非代码区间隔离、AST 扩选、文件大纲与代码格式化（全量逐行中文注释）

const std = @import("std");
const dvui = @import("dvui");
const core = @import("editor_core");

const model = core.model;
const doc_ops = core.document_ops;

const HighlightSpan = model.HighlightSpan;
const LanguageId = model.LanguageId;
const OutlineItem = model.OutlineItem;
const OutlineItemKind = model.OutlineItemKind;
const SelectionRange = model.SelectionRange;
const SyntaxCategory = model.SyntaxCategory;
const TextEditResult = model.TextEditResult;
const TextRange = model.TextRange;

// 声明由 build.zig 链接进可执行文件的五套 Tree-sitter C 语言语法入口
extern fn tree_sitter_typescript() callconv(.c) *dvui.c.TSLanguage;
extern fn tree_sitter_zig() callconv(.c) *dvui.c.TSLanguage;
extern fn tree_sitter_python() callconv(.c) *dvui.c.TSLanguage;
extern fn tree_sitter_go() callconv(.c) *dvui.c.TSLanguage;
extern fn tree_sitter_json() callconv(.c) *dvui.c.TSLanguage;

/// TypeScript 高亮 S-表达式查询规则
const TS_HIGHLIGHT_QUERY =
    \\(comment) @comment
    \\(string) @string
    \\(template_string) @string
    \\(regex) @string
    \\(number) @number
    \\(true) @constant
    \\(false) @constant
    \\(null) @constant
    \\(undefined) @constant
    \\(type_identifier) @type
    \\(predefined_type) @type
    \\(function_declaration name: (identifier) @function)
    \\(method_definition name: (property_identifier) @function)
    \\(method_signature name: (property_identifier) @function)
    \\(call_expression function: (identifier) @function)
    \\(call_expression function: (member_expression property: (property_identifier) @function))
    \\(property_identifier) @property
    \\(shorthand_property_identifier_pattern) @property
    \\(required_parameter pattern: (identifier) @property)
    \\(optional_parameter pattern: (identifier) @property)
    \\(this) @keyword
    \\["import" "from" "export" "default" "interface" "type" "class" "extends" "implements" "private" "protected" "public" "readonly" "const" "let" "var" "function" "return" "if" "else" "for" "of" "in" "while" "new" "async" "await"] @keyword
    \\["=>" "=" "+" "-" "*" "/" ">" "<" "&&" "||" "!"] @operator
;

/// Zig 高亮 S-表达式查询规则
const ZIG_HIGHLIGHT_QUERY =
    \\(comment) @comment
    \\(string) @string
    \\(multiline_string) @string
    \\(character) @string
    \\(integer) @number
    \\(float) @number
    \\(boolean) @constant
    \\["null" "undefined" "unreachable"] @constant
    \\(builtin_type) @type
    \\(parameter type: (identifier) @type)
    \\(variable_declaration (identifier) @type "=" [(struct_declaration) (enum_declaration) (union_declaration)])
    \\(function_declaration name: (identifier) @function)
    \\(call_expression function: (identifier) @function)
    \\(call_expression function: (field_expression member: (identifier) @function))
    \\(builtin_identifier) @function
    \\(container_field name: (identifier) @property)
    \\(field_initializer (identifier) @property)
    \\(field_expression (_) member: (identifier) @property)
    \\["const" "var" "pub" "fn" "struct" "enum" "union" "return" "if" "else" "for" "while" "switch" "try" "catch" "defer" "errdefer" "comptime" "inline" "test" "orelse" "and" "or"] @keyword
    \\["=" "+" "+=" "-" "-=" "*" "/" "==" "!=" "<" ">" "<=" ">=" "!" "=>"] @operator
;

/// Python 高亮 S-表达式查询规则
const PYTHON_HIGHLIGHT_QUERY =
    \\(comment) @comment
    \\(string) @string
    \\(integer) @number
    \\(float) @number
    \\(true) @constant
    \\(false) @constant
    \\(none) @constant
    \\(class_definition name: (identifier) @type)
    \\(type (identifier) @type)
    \\(function_definition name: (identifier) @function)
    \\(decorator) @function
    \\(call function: (identifier) @function)
    \\(call function: (attribute attribute: (identifier) @function))
    \\(attribute attribute: (identifier) @property)
    \\["from" "import" "class" "def" "return" "if" "elif" "else" "for" "in" "while" "and" "or" "not" "is" "with" "as" "pass" "lambda"] @keyword
    \\["=" "+" "-" "*" "/" "==" "!=" "<" ">" "->"] @operator
;

/// Go 高亮 S-表达式查询规则
const GO_HIGHLIGHT_QUERY =
    \\(comment) @comment
    \\(interpreted_string_literal) @string
    \\(raw_string_literal) @string
    \\(int_literal) @number
    \\(float_literal) @number
    \\(true) @constant
    \\(false) @constant
    \\(nil) @constant
    \\(type_identifier) @type
    \\(function_declaration name: (identifier) @function)
    \\(method_declaration name: (field_identifier) @function)
    \\(call_expression function: (identifier) @function)
    \\(call_expression function: (selector_expression field: (field_identifier) @function))
    \\(field_identifier) @property
    \\["package" "import" "type" "struct" "interface" "func" "var" "const" "return" "if" "else" "for" "range" "switch" "case" "default" "defer" "go"] @keyword
    \\["=" ":=" "+" "-" "*" "/" "==" "!=" "<" ">" "&&" "||" "&"] @operator
;

/// JSON 高亮 S-表达式查询规则
const JSON_HIGHLIGHT_QUERY =
    \\(comment) @comment
    \\(pair key: (_) @property)
    \\(string) @string
    \\(number) @number
    \\[(true) (false) (null)] @constant
;

/// 带优先权重的原始语法高亮区间（用于扫描线压平重叠捕获）
const WeightedSpan = struct {
    // 起始字节偏移
    start: usize,
    // 结束字节偏移
    end: usize,
    // 目标语法颜色分类
    category: SyntaxCategory,
    // 查询匹配出现顺序（同宽度时后者胜出）
    order: usize,
};

/// 将 Tree-sitter 查询捕获名称映射为编辑器语义色板枚举
fn mapCaptureName(name: []const u8) ?SyntaxCategory {
    if (std.mem.startsWith(u8, name, "comment")) return .comment;
    if (std.mem.startsWith(u8, name, "string")) return .string;
    if (std.mem.startsWith(u8, name, "keyword")) return .keyword;
    if (std.mem.startsWith(u8, name, "type")) return .type_name;
    if (std.mem.startsWith(u8, name, "function")) return .function_name;
    if (std.mem.startsWith(u8, name, "number") or std.mem.startsWith(u8, name, "constant")) return .number;
    if (std.mem.startsWith(u8, name, "property")) return .property;
    if (std.mem.startsWith(u8, name, "operator")) return .operator;
    return null;
}

/// 扫描线算法：把嵌套/重叠的 Tree-sitter 捕获区间压平为严格升序且零重叠的高亮列表
/// 规则：长度更短（更深层子节点）优先；长度相同时，序号更大（更具体的规则）优先
fn flattenWeightedSpans(allocator: std.mem.Allocator, raw: []const WeightedSpan) ![]HighlightSpan {
    if (raw.len == 0) return allocator.alloc(HighlightSpan, 0);

    // 收集所有有效端点并排序去重
    var points: std.ArrayList(usize) = .empty;
    defer points.deinit(allocator);
    for (raw) |s| {
        if (s.end > s.start) {
            try points.append(allocator, s.start);
            try points.append(allocator, s.end);
        }
    }
    if (points.items.len < 2) return allocator.alloc(HighlightSpan, 0);

    std.mem.sort(usize, points.items, {}, std.sort.asc(usize));
    var unique_pts: std.ArrayList(usize) = .empty;
    defer unique_pts.deinit(allocator);
    for (points.items) |pt| {
        if (unique_pts.items.len == 0 or unique_pts.items[unique_pts.items.len - 1] != pt) {
            try unique_pts.append(allocator, pt);
        }
    }
    if (unique_pts.items.len < 2) return allocator.alloc(HighlightSpan, 0);

    // 把有效候选按起点升序排列
    const sorted = try allocator.alloc(WeightedSpan, raw.len);
    defer allocator.free(sorted);
    @memcpy(sorted, raw);
    std.mem.sort(WeightedSpan, sorted, {}, struct {
        fn less(_: void, a: WeightedSpan, b: WeightedSpan) bool {
            return a.start < b.start;
        }
    }.less);

    var result: std.ArrayList(HighlightSpan) = .empty;
    errdefer result.deinit(allocator);
    var active: std.ArrayList(WeightedSpan) = .empty;
    defer active.deinit(allocator);
    var cursor: usize = 0;

    var i: usize = 0;
    while (i + 1 < unique_pts.items.len) : (i += 1) {
        const seg_start = unique_pts.items[i];
        const seg_end = unique_pts.items[i + 1];
        if (seg_end <= seg_start) continue;

        while (cursor < sorted.len and sorted[cursor].start <= seg_start) {
            if (sorted[cursor].end > seg_start) {
                try active.append(allocator, sorted[cursor]);
            }
            cursor += 1;
        }

        // 移除已结束的区间
        var a: usize = active.items.len;
        while (a > 0) {
            a -= 1;
            if (active.items[a].end <= seg_start) {
                _ = active.swapRemove(a);
            }
        }
        if (active.items.len == 0) continue;

        var winner = active.items[0];
        var winner_len = winner.end - winner.start;
        for (active.items[1..]) |cand| {
            const cand_len = cand.end - cand.start;
            if (cand_len < winner_len or (cand_len == winner_len and cand.order > winner.order)) {
                winner = cand;
                winner_len = cand_len;
            }
        }

        if (result.items.len > 0) {
            const prev = &result.items[result.items.len - 1];
            if (prev.end == seg_start and prev.category == winner.category) {
                prev.end = seg_end;
                continue;
            }
        }
        try result.append(allocator, .{ .start = seg_start, .end = seg_end, .category = winner.category });
    }

    return result.toOwnedSlice(allocator);
}

/// 获取指定语言的 TSLanguage 指针与高亮查询源码
fn languageResources(lang: LanguageId) ?struct { ts_lang: *dvui.c.TSLanguage, query: []const u8 } {
    return switch (lang) {
        .typescript => .{ .ts_lang = tree_sitter_typescript(), .query = TS_HIGHLIGHT_QUERY },
        .zig => .{ .ts_lang = tree_sitter_zig(), .query = ZIG_HIGHLIGHT_QUERY },
        .python => .{ .ts_lang = tree_sitter_python(), .query = PYTHON_HIGHLIGHT_QUERY },
        .go => .{ .ts_lang = tree_sitter_go(), .query = GO_HIGHLIGHT_QUERY },
        .json => .{ .ts_lang = tree_sitter_json(), .query = JSON_HIGHLIGHT_QUERY },
        .plain_text => null,
    };
}

/// 读取 Tree-sitter 节点的类型名称切片
fn nodeTypeSlice(node: dvui.c.TSNode) []const u8 {
    // ts_node_type 返回以 NUL 结尾的常量 C 字符串
    const c_str = dvui.c.ts_node_type(node);
    return std.mem.span(c_str);
}

/// 读取 Tree-sitter 节点对应的源码字节切片
fn nodeTextSlice(node: dvui.c.TSNode, source: []const u8) []const u8 {
    const s: usize = @intCast(dvui.c.ts_node_start_byte(node));
    const e: usize = @intCast(dvui.c.ts_node_end_byte(node));
    if (s >= e or e > source.len) return "";
    return source[s..e];
}

/// 按字段名读取子节点（若不存在则校验 is_null 并返回 null）
fn childByField(node: dvui.c.TSNode, field_name: []const u8) ?dvui.c.TSNode {
    const child = dvui.c.ts_node_child_by_field_name(node, field_name.ptr, @intCast(field_name.len));
    if (dvui.c.ts_node_is_null(child)) return null;
    return child;
}

/// 递归收集 CST 中的注释与字符串字面量区间（放行模板字符串插值内部以便匹配括号）
fn walkNonCodeRanges(
    allocator: std.mem.Allocator,
    node: dvui.c.TSNode,
    out: *std.ArrayList(TextRange),
) !void {
    const t = nodeTypeSlice(node);
    const s: usize = @intCast(dvui.c.ts_node_start_byte(node));
    const e: usize = @intCast(dvui.c.ts_node_end_byte(node));

    if (std.mem.eql(u8, t, "comment") or
        std.mem.eql(u8, t, "line_comment") or
        std.mem.eql(u8, t, "block_comment") or
        std.mem.eql(u8, t, "doc_comment"))
    {
        try out.append(allocator, .{ .start = s, .end = e });
        return;
    }

    if (std.mem.eql(u8, t, "string_fragment") or
        std.mem.eql(u8, t, "string_content") or
        std.mem.eql(u8, t, "raw_string_literal") or
        std.mem.eql(u8, t, "multiline_string") or
        std.mem.eql(u8, t, "character") or
        std.mem.eql(u8, t, "regex_pattern"))
    {
        try out.append(allocator, .{ .start = s, .end = e });
        return;
    }

    if (std.mem.eql(u8, t, "string") or
        std.mem.eql(u8, t, "template_string") or
        std.mem.eql(u8, t, "interpreted_string_literal"))
    {
        const ncount = dvui.c.ts_node_named_child_count(node);
        var has_inner = false;
        var idx: u32 = 0;
        while (idx < ncount) : (idx += 1) {
            const child = dvui.c.ts_node_named_child(node, idx);
            const ct = nodeTypeSlice(child);
            if (std.mem.eql(u8, ct, "template_substitution") or
                std.mem.eql(u8, ct, "interpolation") or
                std.mem.eql(u8, ct, "string_content") or
                std.mem.eql(u8, ct, "string_fragment"))
            {
                has_inner = true;
                break;
            }
        }
        if (!has_inner) {
            try out.append(allocator, .{ .start = s, .end = e });
            return;
        }
    }

    const count = dvui.c.ts_node_child_count(node);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const child = dvui.c.ts_node_child(node, i);
        try walkNonCodeRanges(allocator, child, out);
    }
}

/// 向大纲结果中安全压入一个条目
fn pushOutlineItem(
    allocator: std.mem.Allocator,
    source: []const u8,
    name_node_opt: ?dvui.c.TSNode,
    kind: OutlineItemKind,
    depth: u8,
    out: *std.ArrayList(OutlineItem),
) !void {
    const name_node = name_node_opt orelse return;
    const raw = std.mem.trim(u8, nodeTextSlice(name_node, source), " \t\r\n");
    if (raw.len == 0) return;
    const pt = dvui.c.ts_node_start_point(name_node);
    const name_copy = try allocator.dupe(u8, raw);
    errdefer allocator.free(name_copy);
    try out.append(allocator, .{
        .name = name_copy,
        .kind = kind,
        .depth = depth,
        .offset = @intCast(dvui.c.ts_node_start_byte(name_node)),
        .line = @as(usize, pt.row) + 1,
    });
}

/// TypeScript AST 大纲遍历
fn visitTsOutline(
    allocator: std.mem.Allocator,
    source: []const u8,
    node: dvui.c.TSNode,
    member_depth: u8,
    out: *std.ArrayList(OutlineItem),
) !void {
    const t = nodeTypeSlice(node);
    const ncount = dvui.c.ts_node_named_child_count(node);

    if (std.mem.eql(u8, t, "interface_declaration")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .interface_kind, 0, out);
        var i: u32 = 0;
        while (i < ncount) : (i += 1) {
            try visitTsOutline(allocator, source, dvui.c.ts_node_named_child(node, i), 1, out);
        }
        return;
    }
    if (std.mem.eql(u8, t, "type_alias_declaration")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .interface_kind, 0, out);
        return;
    }
    if (std.mem.eql(u8, t, "class_declaration")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .class_kind, 0, out);
        var i: u32 = 0;
        while (i < ncount) : (i += 1) {
            try visitTsOutline(allocator, source, dvui.c.ts_node_named_child(node, i), 1, out);
        }
        return;
    }
    if (std.mem.eql(u8, t, "property_signature") or std.mem.eql(u8, t, "public_field_definition")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .property_kind, @max(1, member_depth), out);
        return;
    }
    if (std.mem.eql(u8, t, "method_signature") or std.mem.eql(u8, t, "method_definition")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .method_kind, @max(1, member_depth), out);
        return;
    }
    if (std.mem.eql(u8, t, "function_declaration")) {
        const parent = dvui.c.ts_node_parent(node);
        const pt = if (!dvui.c.ts_node_is_null(parent)) nodeTypeSlice(parent) else "";
        const is_top = std.mem.eql(u8, pt, "program") or std.mem.eql(u8, pt, "export_statement");
        try pushOutlineItem(allocator, source, childByField(node, "name"), .function_kind, if (is_top) 0 else member_depth, out);
        return;
    }
    if (std.mem.eql(u8, t, "lexical_declaration") or std.mem.eql(u8, t, "variable_declaration")) {
        const parent = dvui.c.ts_node_parent(node);
        const pt = if (!dvui.c.ts_node_is_null(parent)) nodeTypeSlice(parent) else "";
        const is_top = std.mem.eql(u8, pt, "program") or std.mem.eql(u8, pt, "export_statement");
        if (is_top) {
            var i: u32 = 0;
            while (i < ncount) : (i += 1) {
                const decl = dvui.c.ts_node_named_child(node, i);
                if (std.mem.eql(u8, nodeTypeSlice(decl), "variable_declarator")) {
                    try pushOutlineItem(allocator, source, childByField(decl, "name"), .variable_kind, 0, out);
                }
            }
        }
        return;
    }

    var i: u32 = 0;
    while (i < ncount) : (i += 1) {
        try visitTsOutline(allocator, source, dvui.c.ts_node_named_child(node, i), member_depth, out);
    }
}

/// Zig AST 大纲遍历
fn visitZigOutline(
    allocator: std.mem.Allocator,
    source: []const u8,
    node: dvui.c.TSNode,
    inside_container: bool,
    out: *std.ArrayList(OutlineItem),
) !void {
    const t = nodeTypeSlice(node);
    const ncount = dvui.c.ts_node_named_child_count(node);

    if (std.mem.eql(u8, t, "variable_declaration")) {
        // 查找变量名（identifier）和初始化右侧是否包含 struct/enum/union
        var name_node: ?dvui.c.TSNode = null;
        var container_node: ?dvui.c.TSNode = null;
        var i: u32 = 0;
        while (i < ncount) : (i += 1) {
            const c = dvui.c.ts_node_named_child(node, i);
            const ct = nodeTypeSlice(c);
            if (name_node == null and std.mem.eql(u8, ct, "identifier")) {
                name_node = c;
            } else if (std.mem.eql(u8, ct, "struct_declaration") or
                std.mem.eql(u8, ct, "enum_declaration") or
                std.mem.eql(u8, ct, "union_declaration"))
            {
                container_node = c;
            }
        }
        if (container_node) |cont| {
            try pushOutlineItem(allocator, source, name_node, .struct_kind, 0, out);
            const cc = dvui.c.ts_node_named_child_count(cont);
            var j: u32 = 0;
            while (j < cc) : (j += 1) {
                try visitZigOutline(allocator, source, dvui.c.ts_node_named_child(cont, j), true, out);
            }
        } else if (!inside_container) {
            const parent = dvui.c.ts_node_parent(node);
            const pt = if (!dvui.c.ts_node_is_null(parent)) nodeTypeSlice(parent) else "";
            if (std.mem.eql(u8, pt, "source_file")) {
                try pushOutlineItem(allocator, source, name_node, .variable_kind, 0, out);
            }
        }
        return;
    }

    if (std.mem.eql(u8, t, "container_field")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .property_kind, 1, out);
        return;
    }

    if (std.mem.eql(u8, t, "function_declaration")) {
        const kind: OutlineItemKind = if (inside_container) .method_kind else .function_kind;
        const depth: u8 = if (inside_container) 1 else 0;
        try pushOutlineItem(allocator, source, childByField(node, "name"), kind, depth, out);
        return;
    }

    var i: u32 = 0;
    while (i < ncount) : (i += 1) {
        try visitZigOutline(allocator, source, dvui.c.ts_node_named_child(node, i), inside_container, out);
    }
}

/// Python AST 大纲遍历
fn visitPythonOutline(
    allocator: std.mem.Allocator,
    source: []const u8,
    node: dvui.c.TSNode,
    inside_class: bool,
    inside_func: bool,
    out: *std.ArrayList(OutlineItem),
) !void {
    const t = nodeTypeSlice(node);
    const ncount = dvui.c.ts_node_named_child_count(node);

    if (std.mem.eql(u8, t, "class_definition")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .class_kind, 0, out);
        if (childByField(node, "body")) |body| {
            const bc = dvui.c.ts_node_named_child_count(body);
            var i: u32 = 0;
            while (i < bc) : (i += 1) {
                try visitPythonOutline(allocator, source, dvui.c.ts_node_named_child(body, i), true, false, out);
            }
        }
        return;
    }

    if (std.mem.eql(u8, t, "function_definition")) {
        const kind: OutlineItemKind = if (inside_class) .method_kind else .function_kind;
        const depth: u8 = if (inside_class) 1 else 0;
        try pushOutlineItem(allocator, source, childByField(node, "name"), kind, depth, out);
        if (childByField(node, "body")) |body| {
            const bc = dvui.c.ts_node_named_child_count(body);
            var i: u32 = 0;
            while (i < bc) : (i += 1) {
                try visitPythonOutline(allocator, source, dvui.c.ts_node_named_child(body, i), inside_class, true, out);
            }
        }
        return;
    }

    if (std.mem.eql(u8, t, "assignment")) {
        if (!inside_func) {
            if (childByField(node, "left")) |left| {
                if (std.mem.eql(u8, nodeTypeSlice(left), "identifier")) {
                    try pushOutlineItem(allocator, source, left, if (inside_class) .property_kind else .variable_kind, if (inside_class) 1 else 0, out);
                }
            }
        }
        return;
    }

    var i: u32 = 0;
    while (i < ncount) : (i += 1) {
        try visitPythonOutline(allocator, source, dvui.c.ts_node_named_child(node, i), inside_class, inside_func, out);
    }
}

/// Go AST 大纲遍历
fn visitGoOutline(
    allocator: std.mem.Allocator,
    source: []const u8,
    node: dvui.c.TSNode,
    out: *std.ArrayList(OutlineItem),
) !void {
    const t = nodeTypeSlice(node);
    const ncount = dvui.c.ts_node_named_child_count(node);

    if (std.mem.eql(u8, t, "type_spec")) {
        const type_node = childByField(node, "type");
        const is_iface = if (type_node) |tn| std.mem.eql(u8, nodeTypeSlice(tn), "interface_type") else false;
        try pushOutlineItem(allocator, source, childByField(node, "name"), if (is_iface) .interface_kind else .struct_kind, 0, out);
        if (type_node) |tn| {
            try visitGoOutline(allocator, source, tn, out);
        }
        return;
    }

    if (std.mem.eql(u8, t, "field_declaration")) {
        var cur = dvui.c.ts_node_parent(node);
        var in_struct = false;
        while (!dvui.c.ts_node_is_null(cur)) {
            const ct = nodeTypeSlice(cur);
            if (std.mem.eql(u8, ct, "struct_type")) {
                in_struct = true;
                break;
            }
            if (std.mem.eql(u8, ct, "function_declaration") or std.mem.eql(u8, ct, "method_declaration")) {
                break;
            }
            cur = dvui.c.ts_node_parent(cur);
        }
        if (in_struct) {
            var i: u32 = 0;
            while (i < ncount) : (i += 1) {
                const c = dvui.c.ts_node_named_child(node, i);
                if (std.mem.eql(u8, nodeTypeSlice(c), "field_identifier")) {
                    try pushOutlineItem(allocator, source, c, .property_kind, 1, out);
                }
            }
        }
        return;
    }

    if (std.mem.eql(u8, t, "method_declaration")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .method_kind, 0, out);
        return;
    }
    if (std.mem.eql(u8, t, "function_declaration")) {
        try pushOutlineItem(allocator, source, childByField(node, "name"), .function_kind, 0, out);
        return;
    }
    if (std.mem.eql(u8, t, "var_spec") or std.mem.eql(u8, t, "const_spec")) {
        const p1 = dvui.c.ts_node_parent(node);
        if (!dvui.c.ts_node_is_null(p1)) {
            const p2 = dvui.c.ts_node_parent(p1);
            if (!dvui.c.ts_node_is_null(p2) and std.mem.eql(u8, nodeTypeSlice(p2), "source_file")) {
                try pushOutlineItem(allocator, source, childByField(node, "name"), .variable_kind, 0, out);
            }
        }
        return;
    }

    var i: u32 = 0;
    while (i < ncount) : (i += 1) {
        try visitGoOutline(allocator, source, dvui.c.ts_node_named_child(node, i), out);
    }
}

/// Tree-sitter 多语言分析器实例：负责增量/全量解析并缓存非代码区间、高亮、AST 作用域与大纲
pub const LanguageAnalyzer = struct {
    // 分配器（用于缓存高亮、大纲、源码备份）
    allocator: std.mem.Allocator,
    // 当前激活语言
    language: LanguageId = .typescript,
    // 复用的 Tree-sitter 解析器句柄
    parser: ?*dvui.c.TSParser = null,
    // 当前预编译的高亮查询对象
    query: ?*dvui.c.TSQuery = null,
    // 当前生成的语法树句柄
    tree: ?*dvui.c.TSTree = null,
    // 上一次解析对应的源码拷贝
    parsed_source: []u8 = &.{},
    // 缓存的高亮片段
    highlights: []HighlightSpan = &.{},
    // 缓存的非代码区间（注释与字符串）
    non_code_ranges: []TextRange = &.{},
    // 缓存的大纲符号列表
    outline_items: []OutlineItem = &.{},

    /// 初始化分析器并立即载入初始语言
    pub fn init(allocator: std.mem.Allocator, lang: LanguageId) LanguageAnalyzer {
        var self = LanguageAnalyzer{
            .allocator = allocator,
            .language = lang,
            .parser = dvui.c.ts_parser_new(),
        };
        self.applyLanguage(lang);
        return self;
    }

    /// 释放 Tree-sitter 资源与所有缓存切片
    pub fn deinit(self: *LanguageAnalyzer) void {
        self.clearTreeAndCaches();
        if (self.query) |q| {
            dvui.c.ts_query_delete(q);
            self.query = null;
        }
        if (self.parser) |p| {
            dvui.c.ts_parser_delete(p);
            self.parser = null;
        }
    }

    /// 清空当前语法树及所有派生产物缓存
    fn clearTreeAndCaches(self: *LanguageAnalyzer) void {
        if (self.tree) |t| {
            dvui.c.ts_tree_delete(t);
            self.tree = null;
        }
        if (self.parsed_source.len > 0) {
            self.allocator.free(self.parsed_source);
            self.parsed_source = &.{};
        }
        if (self.highlights.len > 0) {
            self.allocator.free(self.highlights);
            self.highlights = &.{};
        }
        if (self.non_code_ranges.len > 0) {
            self.allocator.free(self.non_code_ranges);
            self.non_code_ranges = &.{};
        }
        if (self.outline_items.len > 0) {
            for (self.outline_items) |item| {
                self.allocator.free(item.name);
            }
            self.allocator.free(self.outline_items);
            self.outline_items = &.{};
        }
    }

    /// 切换解析器绑定的语法规则并重新编译高亮查询
    pub fn setLanguage(self: *LanguageAnalyzer, lang: LanguageId) void {
        if (self.language == lang and (self.query != null or lang == .plain_text)) return;
        self.clearTreeAndCaches();
        if (self.query) |q| {
            dvui.c.ts_query_delete(q);
            self.query = null;
        }
        self.language = lang;
        self.applyLanguage(lang);
    }

    fn applyLanguage(self: *LanguageAnalyzer, lang: LanguageId) void {
        const res = languageResources(lang) orelse return;
        const p = self.parser orelse return;
        _ = dvui.c.ts_parser_set_language(p, res.ts_lang);
        var err_offset: u32 = 0;
        var err_type: dvui.c.TSQueryError = dvui.c.TSQueryErrorNone;
        const q = dvui.c.ts_query_new(res.ts_lang, res.query.ptr, @intCast(res.query.len), &err_offset, &err_type);
        if (q == null) {
            std.log.err("Tree-sitter query compile error for {s} at {d} ({d})", .{ lang.label(), err_offset, err_type });
        }
        self.query = q;
    }

    /// 解析最新源码并同步重建高亮、非代码区间与大纲缓存
    pub fn parse(self: *LanguageAnalyzer, source: []const u8) void {
        if (self.parsed_source.len == source.len and std.mem.eql(u8, self.parsed_source, source) and (self.tree != null or self.language == .plain_text)) {
            return;
        }
        self.clearTreeAndCaches();
        self.parsed_source = self.allocator.dupe(u8, source) catch return;

        if (self.language == .plain_text) return;
        const p = self.parser orelse return;
        const parsed = dvui.c.ts_parser_parse_string(p, null, self.parsed_source.ptr, @intCast(self.parsed_source.len));
        self.tree = parsed orelse return;

        const root = dvui.c.ts_tree_root_node(parsed);

        // 1. 收集非代码区间（注释与字符串）
        var nc_list: std.ArrayList(TextRange) = .empty;
        walkNonCodeRanges(self.allocator, root, &nc_list) catch {};
        self.non_code_ranges = nc_list.toOwnedSlice(self.allocator) catch &.{};

        // 2. 运行高亮查询并压平重叠区间
        if (self.query) |q| {
            const cursor = dvui.c.ts_query_cursor_new();
            defer dvui.c.ts_query_cursor_delete(cursor);
            dvui.c.ts_query_cursor_exec(cursor, q, root);

            var raw_spans: std.ArrayList(WeightedSpan) = .empty;
            defer raw_spans.deinit(self.allocator);
            var match: dvui.c.TSQueryMatch = undefined;
            var cap_idx: u32 = 0;
            var order_seq: usize = 1;

            while (dvui.c.ts_query_cursor_next_capture(cursor, &match, &cap_idx)) {
                if (cap_idx >= match.capture_count) continue;
                const cap = match.captures[cap_idx];
                var name_len: u32 = 0;
                const name_ptr = dvui.c.ts_query_capture_name_for_id(q, cap.index, &name_len);
                const cap_name = name_ptr[0..name_len];
                const cat = mapCaptureName(cap_name) orelse continue;
                const start_b: usize = @intCast(dvui.c.ts_node_start_byte(cap.node));
                const end_b: usize = @intCast(dvui.c.ts_node_end_byte(cap.node));
                if (end_b > start_b) {
                    raw_spans.append(self.allocator, .{
                        .start = start_b,
                        .end = end_b,
                        .category = cat,
                        .order = order_seq,
                    }) catch break;
                    order_seq += 1;
                }
            }
            self.highlights = flattenWeightedSpans(self.allocator, raw_spans.items) catch &.{};
        }

        // 3. 提取文件大纲符号列表
        var out_list: std.ArrayList(OutlineItem) = .empty;
        switch (self.language) {
            .typescript => visitTsOutline(self.allocator, self.parsed_source, root, 0, &out_list) catch {},
            .zig => visitZigOutline(self.allocator, self.parsed_source, root, false, &out_list) catch {},
            .python => visitPythonOutline(self.allocator, self.parsed_source, root, false, false, &out_list) catch {},
            .go => visitGoOutline(self.allocator, self.parsed_source, root, &out_list) catch {},
            .json, .plain_text => {},
        }
        self.outline_items = out_list.toOwnedSlice(self.allocator) catch &.{};
    }

    /// 返回主光标或选区所在的最小 CST 节点类型名（用于顶部状态标签展示）
    pub fn currentNodeType(self: *const LanguageAnalyzer, sel: SelectionRange) []const u8 {
        if (self.language == .plain_text) return "plain_text";
        const tree = self.tree orelse return "parsing";
        const ord = sel.toOrdered(self.parsed_source.len);
        const root = dvui.c.ts_tree_root_node(tree);
        const leaf = dvui.c.ts_node_descendant_for_byte_range(root, @intCast(ord.start), @intCast(ord.end));
        if (dvui.c.ts_node_is_null(leaf)) return nodeTypeSlice(root);
        return nodeTypeSlice(leaf);
    }

    /// 结合 Tree-sitter CST 祖先节点链、去定界符内区间、括号区间与文本层级计算扩大后的选区
    pub fn expandedRange(self: *const LanguageAnalyzer, text: []const u8, selection: SelectionRange) !SelectionRange {
        const ord = selection.toOrdered(text.len);
        var ast_cands: std.ArrayList(TextRange) = .empty;
        defer ast_cands.deinit(self.allocator);

        if (self.tree) |tree| {
            const root = dvui.c.ts_tree_root_node(tree);
            var cur = dvui.c.ts_node_descendant_for_byte_range(root, @intCast(ord.start), @intCast(ord.end));
            while (!dvui.c.ts_node_is_null(cur)) {
                const parent = dvui.c.ts_node_parent(cur);
                const s: usize = @intCast(dvui.c.ts_node_start_byte(cur));
                const e: usize = @intCast(dvui.c.ts_node_end_byte(cur));
                // 跳过整篇文档根节点（由全文兜底）以及孤立的单字符匿名标点叶节点（如 { } ( ) [ ]）
                const is_root = dvui.c.ts_node_is_null(parent);
                const is_single_punct = !dvui.c.ts_node_is_named(cur) and (e - s == 1) and s < text.len and switch (text[s]) {
                    '{', '}', '(', ')', '[', ']', '<', '>', ';', ',' => true,
                    else => false,
                };
                if (e > s and !is_root and !is_single_punct) {
                    try ast_cands.append(self.allocator, .{ .start = s, .end = e });
                    const cc = dvui.c.ts_node_child_count(cur);
                    if (cc >= 2) {
                        const first = dvui.c.ts_node_child(cur, 0);
                        const last = dvui.c.ts_node_child(cur, cc - 1);
                        const ft = nodeTextSlice(first, text);
                        const lt = nodeTextSlice(last, text);
                        const is_pair = (std.mem.eql(u8, ft, "(") and std.mem.eql(u8, lt, ")")) or
                            (std.mem.eql(u8, ft, "[") and std.mem.eql(u8, lt, "]")) or
                            (std.mem.eql(u8, ft, "{") and std.mem.eql(u8, lt, "}")) or
                            (std.mem.eql(u8, ft, "<") and std.mem.eql(u8, lt, ">")) or
                            (std.mem.eql(u8, ft, "\"") and std.mem.eql(u8, lt, "\"")) or
                            (std.mem.eql(u8, ft, "'") and std.mem.eql(u8, lt, "'")) or
                            (std.mem.eql(u8, ft, "`") and std.mem.eql(u8, lt, "`"));
                        if (is_pair) {
                            const fe: usize = @intCast(dvui.c.ts_node_end_byte(first));
                            const ls: usize = @intCast(dvui.c.ts_node_start_byte(last));
                            if (ls > fe) {
                                try ast_cands.append(self.allocator, .{ .start = fe, .end = ls });
                            }
                        }
                    }
                }
                cur = parent;
            }
        }

        return doc_ops.pickExpandedCandidate(text, selection, ast_cands.items, self.non_code_ranges, self.allocator);
    }

    /// 格式化当前语言文档（Alt+Cmd+L）：清理行尾空白、合并多余空行，并对括号型语言自动重排缩进
    pub fn formatDocument(
        self: *const LanguageAnalyzer,
        allocator: std.mem.Allocator,
        text: []const u8,
        selections: []const SelectionRange,
    ) !TextEditResult {
        const bounds = try doc_ops.computeLineBounds(allocator, text);
        defer allocator.free(bounds);
        const norm = try doc_ops.normalizeSelections(allocator, selections, text.len, text);
        defer allocator.free(norm);

        const indent_unit: usize = switch (self.language) {
            .typescript, .json => 2,
            .zig, .python, .go => 4,
            .plain_text => 2,
        };
        const reindent_braces = switch (self.language) {
            .typescript, .zig, .go, .json => true,
            .python, .plain_text => false,
        };

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var brace_depth: usize = 0;
        var blank_run: usize = 0;
        var has_emitted_line = false;

        for (bounds, 0..) |b, idx| {
            const raw_line = text[b.start..b.end];
            const trimmed_end = std.mem.trimEnd(u8, raw_line, " \t");
            if (trimmed_end.len == 0) {
                if (has_emitted_line and blank_run < 1 and idx + 1 < bounds.len) {
                    try out.append(allocator, '\n');
                    blank_run += 1;
                }
                continue;
            }
            blank_run = 0;

            if (has_emitted_line) {
                try out.append(allocator, '\n');
            }
            has_emitted_line = true;

            if (reindent_braces) {
                const content = std.mem.trimStart(u8, trimmed_end, " \t");
                // 若当前行以闭合括号开头，则先回退一层缩进
                var leading_closes: usize = 0;
                for (content) |ch| {
                    if (ch == '}' or ch == ']' or ch == ')') {
                        leading_closes += 1;
                    } else break;
                }
                const line_depth = if (brace_depth > leading_closes) brace_depth - leading_closes else 0;
                var sp: usize = 0;
                while (sp < line_depth * indent_unit) : (sp += 1) {
                    try out.append(allocator, ' ');
                }
                try out.appendSlice(allocator, content);

                // 统计本行净括号层级变化（忽略字符串/注释内部，仅作简洁演示级括号深度追踪）
                var in_str: ?u8 = null;
                var escaped = false;
                for (content, 0..) |ch, ci| {
                    if (escaped) {
                        escaped = false;
                        continue;
                    }
                    if (in_str) |q| {
                        if (ch == '\\') {
                            escaped = true;
                        } else if (ch == q) {
                            in_str = null;
                        }
                        continue;
                    }
                    if (ch == '/' and ci + 1 < content.len and content[ci + 1] == '/') break;
                    if (ch == '"' or ch == '\'' or ch == '`') {
                        in_str = ch;
                        continue;
                    }
                    if (ch == '{' or ch == '[' or ch == '(') {
                        brace_depth += 1;
                    } else if (ch == '}' or ch == ']' or ch == ')') {
                        if (brace_depth > 0) brace_depth -= 1;
                    }
                }
            } else {
                try out.appendSlice(allocator, trimmed_end);
            }
        }

        if (text.len > 0 and text[text.len - 1] == '\n') {
            try out.append(allocator, '\n');
        }

        const new_text = try out.toOwnedSlice(allocator);
        const new_bounds = try doc_ops.computeLineBounds(allocator, new_text);
        defer allocator.free(new_bounds);

        var next_sels = try allocator.alloc(SelectionRange, norm.len);
        defer allocator.free(next_sels);
        for (norm, 0..) |sel, i| {
            const lc = doc_ops.lineAndColumn(text, sel.active);
            next_sels[i] = SelectionRange.collapsed(doc_ops.offsetAt(new_text, new_bounds, lc.line, lc.column));
        }
        const final_sels = try doc_ops.normalizeSelections(allocator, next_sels, new_text.len, new_text);
        return .{ .text = new_text, .selections = final_sels };
    }
};

// MARK: - Tree-sitter 集成单元测试

test "tree-sitter queries compile and extract outline and ast scopes for all languages" {
    const gpa = std.testing.allocator;
    const samples = core.samples;

    const langs = [_]LanguageId{ .typescript, .zig, .python, .go, .json, .plain_text };
    for (langs) |lang| {
        var analyzer = LanguageAnalyzer.init(gpa, lang);
        defer analyzer.deinit();

        if (lang != .plain_text) {
            try std.testing.expect(analyzer.query != null);
        }

        const sample = samples.sampleForLanguage(lang);
        analyzer.parse(sample);

        if (lang.capabilities().outline) {
            try std.testing.expect(analyzer.outline_items.len > 0);
        } else {
            try std.testing.expectEqual(@as(usize, 0), analyzer.outline_items.len);
        }

        if (lang != .plain_text) {
            try std.testing.expect(analyzer.highlights.len > 0);
        }

        // 验证格式器可运行且不泄漏内存
        const fmt = try analyzer.formatDocument(gpa, sample, &[_]SelectionRange{SelectionRange.collapsed(0)});
        gpa.free(fmt.text);
        gpa.free(fmt.selections);
    }
}

test "expandSelection after opening brace skips partial line and selects inner brace block first" {
    const gpa = std.testing.allocator;
    const src =
        \\// prefix comment
        \\export class OrderRenderer {
        \\  id: number
        \\  render(): string {
        \\    return "ok"
        \\  }
        \\}
    ;

    var analyzer = LanguageAnalyzer.init(gpa, .typescript);
    defer analyzer.deinit();
    analyzer.parse(src);

    // 光标停在 `export class OrderRenderer {` 紧邻左花括号之后
    const open_brace = std.mem.indexOfScalar(u8, src, '{').?;
    const after_brace = SelectionRange.collapsed(open_brace + 1);

    // 第 1 次扩选：必须跳过当前半截标题行，直接选中 `{}` 内部内容（不含外层 { }）
    const step1 = try analyzer.expandedRange(src, after_brace);
    try std.testing.expectEqual(open_brace + 1, step1.anchor);
    try std.testing.expectEqual(src.len - 1, step1.active);
    try std.testing.expect(src[step1.anchor] != '{');
    try std.testing.expect(src[step1.active] == '}');

    // 第 2 次扩选：选中包含 `{ ... }` 的整个类体块
    const step2 = try analyzer.expandedRange(src, step1);
    try std.testing.expectEqual(open_brace, step2.anchor);
    try std.testing.expectEqual(src.len, step2.active);

    // 第 3 次扩选：选中 `class OrderRenderer { ... }`
    const step3 = try analyzer.expandedRange(src, step2);
    const class_kw = std.mem.indexOf(u8, src, "class OrderRenderer").?;
    try std.testing.expectEqual(class_kw, step3.anchor);
    try std.testing.expectEqual(src.len, step3.active);

    // 第 4 次扩选：选中 `export class OrderRenderer { ... }`
    const step4 = try analyzer.expandedRange(src, step3);
    const export_kw = std.mem.indexOf(u8, src, "export class").?;
    try std.testing.expectEqual(export_kw, step4.anchor);
    try std.testing.expectEqual(src.len, step4.active);
}
