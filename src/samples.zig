// src/samples.zig
// 内置六种模式（TypeScript / Zig / Python / Go / JSON / 纯文本）的开箱即用示例源码（全量逐行中文注释）

const model = @import("model.zig");

/// TypeScript 示例源码：包含接口、类、嵌套回调及字符串/注释内的干扰括号
pub const TYPESCRIPT_SAMPLE =
    \\// 示例：包含 (注释里的假括号) 与嵌套结构，用于测试 AST 与括号跳转
    \\export interface TaskItem {
    \\  id: number
    \\  title: string
    \\  tags: string[]
    \\}
    \\
    \\export class TaskFormatter {
    \\  private readonly prefix: string
    \\
    \\  constructor(prefix: string) {
    \\    this.prefix = prefix
    \\  }
    \\
    \\  formatItem(item: TaskItem): string {
    \\    const cleanTitle = item.title.trim()
    \\    // 字符串中的 "[测试]" 不应干扰外层括号匹配
    \\    return `[${this.prefix}] ${cleanTitle} (${item.tags.length})`
    \\  }
    \\
    \\  renderAll(items: TaskItem[]): string[] {
    \\    const activeItems = items.filter((item) => {
    \\      return item.title.length > 0 && item.tags.length > 0
    \\    })
    \\
    \\    return activeItems.map((item) => this.formatItem(item))
    \\  }
    \\}
    \\
    \\const sampleItems: TaskItem[] = [
    \\  { id: 1, title: "实现 AST 扩大选区", tags: ["ast", "select"] },
    \\  { id: 2, title: "支持 IDEA 可逆多光标", tags: ["cursor", "keymap"] },
    \\  { id: 3, title: "高亮全部匹配标识符", tags: ["highlight", "search"] },
    \\]
    \\
    \\const formatter = new TaskFormatter("IDEA")
    \\for (const line of formatter.renderAll(sampleItems)) {
    \\  console.log(line)
    \\}
    \\
;

/// Zig 示例源码：展示 Zig struct/fn/字段大纲、Tree-sitter 着色与括号栈跳转
pub const ZIG_SAMPLE =
    \\// 示例：Zig 结构体与方法大纲，注释中的 (假括号) 不会干扰括号跳转
    \\const std = @import("std");
    \\
    \\pub const TaskItem = struct {
    \\    id: u32,
    \\    title: []const u8,
    \\    done: bool,
    \\};
    \\
    \\pub const TaskFormatter = struct {
    \\    prefix: []const u8,
    \\    total_count: usize,
    \\
    \\    pub fn init(prefix: []const u8) TaskFormatter {
    \\        return .{
    \\            .prefix = prefix,
    \\            .total_count = 0,
    \\        };
    \\    }
    \\
    \\    pub fn formatTitle(self: *TaskFormatter, item: TaskItem, buf: []u8) ![]const u8 {
    \\        self.total_count += 1;
    \\        // 字符串里的 "[标记]" 属于非代码区间，跳过括号匹配
    \\        return std.fmt.bufPrint(buf, "[{s}] #{d} {s}", .{
    \\            self.prefix,
    \\            item.id,
    \\            item.title,
    \\        });
    \\    }
    \\};
    \\
    \\pub fn countPending(items: []const TaskItem) usize {
    \\    var pending: usize = 0;
    \\    for (items) |item| {
    \\        if (!item.done) {
    \\            pending += 1;
    \\        }
    \\    }
    \\    return pending;
    \\}
    \\
;

/// Python 示例源码：展示 Python 类与缩进块大纲
pub const PYTHON_SAMPLE =
    \\# 示例：包含 (注释里的假括号) 与类定义，演示 Python 大纲与编辑操作
    \\from dataclasses import dataclass
    \\
    \\
    \\@dataclass
    \\class TaskItem:
    \\    id: int
    \\    title: str
    \\    tags: list[str]
    \\
    \\
    \\class TaskFormatter:
    \\    prefix: str
    \\
    \\    def __init__(self, prefix: str) -> None:
    \\        self.prefix = prefix
    \\
    \\    def format_item(self, item: TaskItem) -> str:
    \\        clean_title = item.title.strip()
    \\        # 字符串中的 "[测试]" 不应干扰括号匹配
    \\        return f"[{self.prefix}] {clean_title} ({len(item.tags)})"
    \\
    \\    def render_all(self, items: list[TaskItem]) -> list[str]:
    \\        active = [item for item in items if item.title and item.tags]
    \\        return [self.format_item(item) for item in active]
    \\
    \\
    \\sample_items = [
    \\    TaskItem(1, "实现 Python 语法高亮", ["python", "outline"]),
    \\    TaskItem(2, "支持 IDEA 可逆多光标", ["cursor", "keymap"]),
    \\    TaskItem(3, "演示字段上下快速跳转", ["ctrl-up", "ctrl-down"]),
    \\]
    \\
    \\formatter = TaskFormatter("IDEA")
    \\for text in formatter.render_all(sample_items):
    \\    print(text)
    \\
;

/// Go 示例源码：展示 Go 结构体、方法与包级符号
pub const GO_SAMPLE =
    \\// 示例：包含 (注释里的假括号) 与结构体，演示 Go 大纲与字段跳转
    \\package main
    \\
    \\import (
    \\    "fmt"
    \\    "strings"
    \\)
    \\
    \\type TaskItem struct {
    \\    ID    int
    \\    Title string
    \\    Tags  []string
    \\}
    \\
    \\type TaskFormatter struct {
    \\    prefix string
    \\}
    \\
    \\func (f *TaskFormatter) FormatItem(item TaskItem) string {
    \\    cleanTitle := strings.TrimSpace(item.Title)
    \\    // 字符串中的 "[测试]" 不应干扰括号匹配
    \\    return fmt.Sprintf("[%s] %s (%d)", f.prefix, cleanTitle, len(item.Tags))
    \\}
    \\
    \\func (f *TaskFormatter) RenderAll(items []TaskItem) []string {
    \\    result := make([]string, 0, len(items))
    \\    for _, item := range items {
    \\        if item.Title != "" && len(item.Tags) > 0 {
    \\            result = append(result, f.FormatItem(item))
    \\        }
    \\    }
    \\    return result
    \\}
    \\
    \\var sampleItems = []TaskItem{
    \\    {ID: 1, Title: "实现 Go 结构体大纲", Tags: []string{"go", "struct"}},
    \\    {ID: 2, Title: "支持 Ctrl+上下跳字段", Tags: []string{"outline", "jump"}},
    \\}
    \\
    \\func main() {
    \\    formatter := &TaskFormatter{prefix: "IDEA"}
    \\    for _, line := range formatter.RenderAll(sampleItems) {
    \\        fmt.Println(line)
    \\    }
    \\}
    \\
;

/// JSON 示例源码：展示无注释/无大纲但保留 AST 扩选与格式化的能力裁剪模式
pub const JSON_SAMPLE =
    \\{
    \\  "editor": "zig-dvui-idea-style-editor",
    \\  "selectionModifier": "shift",
    \\  "features": [
    \\    "multi-cursor",
    \\    "ast-expand-shrink",
    \\    "bracket-stack"
    \\  ],
    \\  "keymap": {
    \\    "expandSelection": "Cmd+E",
    \\    "shrinkSelection": "Shift+Cmd+E",
    \\    "cloneCaretBelow": "Ctrl+Shift+Down"
    \\  },
    \\  "metrics": {
    \\    "commandCount": 33,
    \\    "treeSitter": true
    \\  }
    \\}
    \\
;

/// 纯文本示例：展示无语言插件时自动关闭注释/大纲/格式化拦截，并保留词/行/段/全文扩选
pub const PLAIN_TEXT_SAMPLE =
    \\今天下午和产品、客户端同学一起过了一遍编辑器需求（记录时间：2026-12-07）。
    \\先说结论：普通文本场景下虽然没有编程语言的语法树，但行操作、多光标和括号配对依然很好用。
    \\
    \\先试一下第一类操作：Smart Home 与选区跳转。
    \\    这一行前面刻意留了四个空格缩进，按 Cmd+Left 会先停在“这一行”的“这”字前，再按一次才回到第 0 列。
    \\    在句子中间按 Opt+Left 或 Opt+Right 可以按中英文词边界跳转，按住 Shift 就会同步拉出选区。
    \\
    \\再试一下第二类操作：多光标批量改写与复制删行。
    \\待办事项一：整理快捷键默认键位（优先保证 macOS 下手感一致）
    \\待办事项二：补充大纲弹窗显示与 Ctrl+Up / Ctrl+Down 字段跳转
    \\待办事项三：核对普通文本与 TypeScript / Zig / Python / Go 的切换逻辑
    \\
    \\你可以选中上面某个“待办事项”，然后连按“多光标选中下一个”或“选中全部匹配”，
    \\也可以把光标放到“待办事项”前面，按列扩出三行光标同时修改前缀，按错多加一行时随时用向上键收回。
    \\
    \\最后还有两组经常顺手用到的普通文本操作（已确认可直接体验）：
    \\1. 把光标停在任意单词里连续按 Cmd+E，会按「词 -> 整行 -> 整段 -> 全文」逐层扩大选区。
    \\2. 按 Cmd+D 复制当前行、Cmd+Y 删除当前行、Opt+Up/Down 上下移动一整行，或者用 Cmd+G 跳转到任意行。
    \\
;

/// 根据语言枚举获取对应的默认示例文本
pub fn sampleForLanguage(lang: model.LanguageId) []const u8 {
    return switch (lang) {
        .typescript => TYPESCRIPT_SAMPLE,
        .zig => ZIG_SAMPLE,
        .python => PYTHON_SAMPLE,
        .go => GO_SAMPLE,
        .json => JSON_SAMPLE,
        .plain_text => PLAIN_TEXT_SAMPLE,
    };
}
