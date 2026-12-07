// src/model.zig
// 编辑器核心领域模型定义：包含选区、光标、快捷键、大纲条目、语法高亮、语言能力及浮层状态（全量逐行中文注释）

const std = @import("std");

/// 闭开字节偏移区间（保证 start <= end），用于描述语法高亮、搜索匹配、行边界与非代码区间
pub const TextRange = struct {
    // 起始字节偏移（包含）
    start: usize,
    // 结束字节偏移（不包含）
    end: usize,

    /// 返回区间长度（字节数）
    pub fn len(self: TextRange) usize {
        // 若 end 小于 start 则防御性返回 0
        return if (self.end > self.start) self.end - self.start else 0;
    }
};

/// 带方向的选区或光标：anchor 为锚点字节偏移，active 为活动端字节偏移；两者相等表示折叠光标
pub const SelectionRange = struct {
    // 选区锚点字节偏移
    anchor: usize,
    // 选区活动端（光标所在位置）字节偏移
    active: usize,

    /// 创建折叠光标
    pub fn collapsed(offset: usize) SelectionRange {
        // 锚点与活动端重合即表示单点光标
        return .{ .anchor = offset, .active = offset };
    }

    /// 判断当前是否为无选区的折叠光标
    pub fn isCollapsed(self: SelectionRange) bool {
        // 比较锚点与活动端是否相等
        return self.anchor == self.active;
    }

    /// 判断选区是否反向（active < anchor）
    pub fn isBackward(self: SelectionRange) bool {
        // 活动端在锚点之前则为反向选区
        return self.active < self.anchor;
    }

    /// 转换为 start <= end 的标准化区间
    pub fn toOrdered(self: SelectionRange, limit: usize) TextRange {
        // 将两端都钳制到文本总长度之内
        const a = @min(self.anchor, limit);
        const b = @min(self.active, limit);
        // 返回较小的作为 start，较大的作为 end
        return if (a <= b) .{ .start = a, .end = b } else .{ .start = b, .end = a };
    }
};

/// 文本编辑返回值：包含最新文本切片（调用方负责所有权）与更新后的选区列表
pub const TextEditResult = struct {
    // 编辑后生成的完整文本缓冲（由传入 allocator 分配）
    text: []u8,
    // 编辑后归一化并按需调整过的新光标/选区切片（由传入 allocator 分配）
    selections: []SelectionRange,
};

/// 可逆列光标锚点：记录垂直增减多光标时的起跳行、当前延伸头行与初始列偏移（按 UTF-8 字符列）
pub const ColumnCaretAnchor = struct {
    // 首次按下增列光标时的基准行号（0-based）
    anchor_line: usize,
    // 当前延伸到达的末端行号（0-based）
    head_line: usize,
    // 起跳时的目标字符列号（用于跨过短行后恢复对齐）
    target_column: usize,
};

/// 快捷键修饰键枚举（按 ⌃ ⌥ ⇧ ⌘ 规范顺序排列）
pub const KeyModifier = enum(u8) {
    // Control 键
    ctrl = 0,
    // Option / Alt 键
    alt = 1,
    // Shift 键
    shift = 2,
    // Command / Meta 键
    meta = 3,

    /// 返回下拉框中显示的人类可读修饰键名称
    pub fn displayName(self: KeyModifier) []const u8 {
        return switch (self) {
            .ctrl => "⌃ Control",
            .alt => "⌥ Option",
            .shift => "⇧ Shift",
            .meta => "⌘ Command",
        };
    }

    /// 返回 macOS 快捷键徽章使用的紧凑符号
    pub fn symbol(self: KeyModifier) []const u8 {
        return switch (self) {
            .ctrl => "⌃",
            .alt => "⌥",
            .shift => "⇧",
            .meta => "⌘",
        };
    }
};

/// 修饰键集合位掩码：使用布尔字段清晰表达任意组合
pub const ModifierSet = struct {
    // 是否按下 Control
    ctrl: bool = false,
    // 是否按下 Option / Alt
    alt: bool = false,
    // 是否按下 Shift
    shift: bool = false,
    // 是否按下 Command / Meta
    meta: bool = false,

    /// 判断是否未按下任何修饰键
    pub fn isEmpty(self: ModifierSet) bool {
        // 四个修饰键全为 false 时为空
        return !self.ctrl and !self.alt and !self.shift and !self.meta;
    }

    /// 判断是否包含指定修饰键
    pub fn has(self: ModifierSet, mod: KeyModifier) bool {
        return switch (mod) {
            .ctrl => self.ctrl,
            .alt => self.alt,
            .shift => self.shift,
            .meta => self.meta,
        };
    }

    /// 返回移除指定修饰键后的副本
    pub fn without(self: ModifierSet, mod: KeyModifier) ModifierSet {
        // 复制当前集合并把目标修饰键置为 false
        var next = self;
        switch (mod) {
            .ctrl => next.ctrl = false,
            .alt => next.alt = false,
            .shift => next.shift = false,
            .meta => next.meta = false,
        }
        return next;
    }

    /// 比较两个修饰键集合是否完全一致
    pub fn eql(a: ModifierSet, b: ModifierSet) bool {
        // 逐个比对四个布尔位
        return a.ctrl == b.ctrl and a.alt == b.alt and a.shift == b.shift and a.meta == b.meta;
    }
};

/// 跨 GUI 与无头测试的抽象物理按键码枚举
pub const KeyCode = enum {
    // 字母键 A-Z
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    // 数字键 0-9
    digit_0,
    digit_1,
    digit_2,
    digit_3,
    digit_4,
    digit_5,
    digit_6,
    digit_7,
    digit_8,
    digit_9,
    // 功能键 F1-F12
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    // 导航与控制键
    escape,
    enter,
    tab,
    space,
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    // 常用符号键
    left_bracket,
    right_bracket,
    slash,
    backslash,
    semicolon,
    apostrophe,
    comma,
    period,
    minus,
    equal,
    grave,

    /// 将物理按键码转换为紧凑展示标签（对齐 macOS 键帽图标）
    pub fn label(self: KeyCode) []const u8 {
        return switch (self) {
            .a => "A",
            .b => "B",
            .c => "C",
            .d => "D",
            .e => "E",
            .f => "F",
            .g => "G",
            .h => "H",
            .i => "I",
            .j => "J",
            .k => "K",
            .l => "L",
            .m => "M",
            .n => "N",
            .o => "O",
            .p => "P",
            .q => "Q",
            .r => "R",
            .s => "S",
            .t => "T",
            .u => "U",
            .v => "V",
            .w => "W",
            .x => "X",
            .y => "Y",
            .z => "Z",
            .digit_0 => "0",
            .digit_1 => "1",
            .digit_2 => "2",
            .digit_3 => "3",
            .digit_4 => "4",
            .digit_5 => "5",
            .digit_6 => "6",
            .digit_7 => "7",
            .digit_8 => "8",
            .digit_9 => "9",
            .f1 => "F1",
            .f2 => "F2",
            .f3 => "F3",
            .f4 => "F4",
            .f5 => "F5",
            .f6 => "F6",
            .f7 => "F7",
            .f8 => "F8",
            .f9 => "F9",
            .f10 => "F10",
            .f11 => "F11",
            .f12 => "F12",
            .escape => "⎋",
            .enter => "↩",
            .tab => "⇥",
            .space => "Space",
            .backspace => "⌫",
            .delete => "⌦",
            .left => "←",
            .right => "→",
            .up => "↑",
            .down => "↓",
            .home => "↖",
            .end => "↘",
            .page_up => "⇞",
            .page_down => "⇟",
            .left_bracket => "[",
            .right_bracket => "]",
            .slash => "/",
            .backslash => "\\",
            .semicolon => ";",
            .apostrophe => "'",
            .comma => ",",
            .period => ".",
            .minus => "-",
            .equal => "=",
            .grave => "`",
        };
    }
};

/// 单条物理快捷键绑定：由物理键码与修饰键组合构成
pub const KeyBinding = struct {
    // 目标物理按键码
    code: KeyCode,
    // 需要同时按下的修饰键集合
    modifiers: ModifierSet = .{},

    /// 判断两个快捷键绑定是否完全等价
    pub fn eql(a: KeyBinding, b: KeyBinding) bool {
        // 按键码和修饰键集合同时相同则等价
        return a.code == b.code and a.modifiers.eql(b.modifiers);
    }

    /// 格式化快捷键为人类可读文本（如 ⇧⌘[、⌥↑、⌘F12）并写入缓冲区
    pub fn formatBuf(self: KeyBinding, buf: []u8) []const u8 {
        // 记录写入位置
        var pos: usize = 0;
        // 按标准顺序依次追加 ⌃ ⌥ ⇧ ⌘ 符号
        const mods = [_]KeyModifier{ .ctrl, .alt, .shift, .meta };
        for (mods) |m| {
            if (self.modifiers.has(m)) {
                const sym = m.symbol();
                if (pos + sym.len <= buf.len) {
                    @memcpy(buf[pos .. pos + sym.len], sym);
                    pos += sym.len;
                }
            }
        }
        // 追加按键自身标签
        const key_lbl = self.code.label();
        if (pos + key_lbl.len <= buf.len) {
            @memcpy(buf[pos .. pos + key_lbl.len], key_lbl);
            pos += key_lbl.len;
        }
        return buf[0..pos];
    }
};

/// 物理键盘输入事件（用于快捷键匹配引擎）
pub const KeyEventInput = struct {
    // 物理按键码
    code: KeyCode,
    // 当前修饰键状态
    modifiers: ModifierSet = .{},
};

/// 快捷键命令分组（用于右侧面板分组渲染）
pub const CommandGroup = enum(u8) {
    // 通用控制（面板顶栏展示）
    general = 0,
    // 光标与词导航
    navigation = 1,
    // 行编辑
    line_edit = 2,
    // 多光标
    multi_cursor = 3,
    // AST 与括号
    ast_and_bracket = 4,
    // 查找与替换
    search_replace = 5,

    /// 返回分组的中文标题
    pub fn title(self: CommandGroup, has_ast: bool) []const u8 {
        return switch (self) {
            .general => "通用控制",
            .navigation => "光标与词导航",
            .line_edit => "行编辑",
            .multi_cursor => "多光标",
            .ast_and_bracket => if (has_ast) "AST 与括号" else "选区与括号",
            .search_replace => "查找与替换",
        };
    }
};

/// 全部 33 个对齐 IDEA 行为规范的命令枚举
pub const CommandId = enum(u8) {
    collapse_to_single_cursor = 0,
    move_to_line_start,
    move_to_line_end,
    move_to_file_start,
    move_to_file_end,
    move_word_left,
    move_word_right,
    goto_line,
    delete_line,
    duplicate_line,
    split_line,
    join_lines,
    insert_line_below,
    insert_line_above,
    move_line_up,
    move_line_down,
    toggle_line_comment,
    format_code,
    clone_caret_below,
    clone_caret_above,
    select_next_occurrence,
    unselect_occurrence,
    select_all_occurrences,
    expand_selection,
    shrink_selection,
    jump_to_enclosing_open_bracket,
    jump_to_inner_bracket,
    jump_to_matching_bracket,
    show_outline,
    prev_outline_item,
    next_outline_item,
    open_find,
    open_replace,
};

/// 语言语义能力枚举：用于裁剪当前语言不支持的命令快捷键拦截
pub const LanguageFeature = enum {
    // 行注释切换能力
    comment,
    // 结构化大纲与条目跳转能力
    outline,
    // AST 作用域识别能力
    ast,
    // 代码格式化能力
    format,
};

/// 某门语言的完整能力开关集合
pub const LanguageCapabilities = struct {
    // 是否支持行注释
    comment: bool = false,
    // 是否支持大纲提取与大纲导航
    outline: bool = false,
    // 是否具备 Tree-sitter AST 语法树能力
    ast: bool = false,
    // 是否支持代码格式化
    format: bool = false,

    /// 判断是否满足指定的单一语言特性
    pub fn supports(self: LanguageCapabilities, feat: LanguageFeature) bool {
        return switch (feat) {
            .comment => self.comment,
            .outline => self.outline,
            .ast => self.ast,
            .format => self.format,
        };
    }
};

/// 单条命令的静态规格描述（SSOT）
pub const CommandSpec = struct {
    // 命令唯一枚举值
    id: CommandId,
    // 所属右侧边栏分组
    group: CommandGroup,
    // 有 AST 语言下显示的中文标题
    title: []const u8,
    // 纯文本/无 AST 模式下显示的替代标题（为空则复用 title）
    plain_title: ?[]const u8 = null,
    // macOS 默认快捷键绑定
    default_mac_binding: KeyBinding,
    // 是否支持叠加“跳转选中修饰键”同时拉出选区
    supports_shift_selection: bool,
    // 是否要求编辑器本体处于聚焦状态才可触发
    requires_editor_focus: bool,
    // 若该命令依赖特定语言能力，则填写对应要求
    required_feature: ?LanguageFeature = null,
};

/// 快捷键匹配结果：包含命中的命令 ID 以及是否叠加了跳转选中控制符
pub const MatchedCommand = struct {
    // 命中的命令枚举
    command_id: CommandId,
    // 是否通过额外按住 selectionModifier 触发延伸选区
    extend_selection: bool,
};

/// 编辑器支持的语言模式枚举
pub const LanguageId = enum(u8) {
    typescript = 0,
    zig = 1,
    python = 2,
    go = 3,
    json = 4,
    plain_text = 5,

    /// 返回界面下拉菜单显示名称
    pub fn label(self: LanguageId) []const u8 {
        return switch (self) {
            .typescript => "TypeScript",
            .zig => "Zig",
            .python => "Python",
            .go => "Go",
            .json => "JSON",
            .plain_text => "纯文本 (Plain Text)",
        };
    }

    /// 返回大纲标题栏使用的示例文件名
    pub fn fileName(self: LanguageId) []const u8 {
        return switch (self) {
            .typescript => "taskFormatter.ts",
            .zig => "task_formatter.zig",
            .python => "task_formatter.py",
            .go => "task_formatter.go",
            .json => "keymap_config.json",
            .plain_text => "notes.txt",
        };
    }

    /// 返回该语言的行注释前缀（纯文本或 JSON 返回 null）
    pub fn commentPrefix(self: LanguageId) ?[]const u8 {
        return switch (self) {
            .typescript, .zig, .go => "//",
            .python => "#",
            .json, .plain_text => null,
        };
    }

    /// 返回该语言启用的语义能力集合
    pub fn capabilities(self: LanguageId) LanguageCapabilities {
        return switch (self) {
            .typescript, .zig, .python, .go => .{
                .comment = true,
                .outline = true,
                .ast = true,
                .format = true,
            },
            .json => .{
                .comment = false,
                .outline = false,
                .ast = true,
                .format = true,
            },
            .plain_text => .{},
        };
    }
};

/// 大纲符号分类枚举
pub const OutlineItemKind = enum {
    interface_kind,
    class_kind,
    struct_kind,
    function_kind,
    method_kind,
    property_kind,
    variable_kind,

    /// 返回大纲条目左侧的单字母徽章
    pub fn badge(self: OutlineItemKind) []const u8 {
        return switch (self) {
            .interface_kind => "I",
            .class_kind => "C",
            .struct_kind => "S",
            .function_kind => "F",
            .method_kind => "M",
            .property_kind => "P",
            .variable_kind => "V",
        };
    }
};

/// 单个文件大纲条目
pub const OutlineItem = struct {
    // 符号名称（由分析器统一分配并在清理时释放）
    name: []u8,
    // 符号类型
    kind: OutlineItemKind,
    // 层级深度（0 为顶层，1 为类/结构体成员）
    depth: u8,
    // 符号名称在源码中的起始字节偏移
    offset: usize,
    // 符号所在的 1-based 行号
    line: usize,
};

/// 语法着色语义类别
pub const SyntaxCategory = enum(u8) {
    comment = 0,
    string = 1,
    keyword = 2,
    type_name = 3,
    function_name = 4,
    number = 5,
    property = 6,
    operator = 7,
};

/// 扁平化后互不重叠的语法高亮字节区间
pub const HighlightSpan = struct {
    // 起始字节偏移
    start: usize,
    // 结束字节偏移
    end: usize,
    // 着色语义分类
    category: SyntaxCategory,
};

/// 当前激活的交互浮层上下文（决定 Esc 优先关闭上下文还是折叠选区）
pub const ActiveOverlay = enum {
    none,
    find,
    replace,
    goto_line,
    outline,
};

/// 撤销/重做栈使用的文档快照
pub const UndoSnapshot = struct {
    // 文档文本拷贝
    text: []u8,
    // 选区集合拷贝
    selections: []SelectionRange,
};
