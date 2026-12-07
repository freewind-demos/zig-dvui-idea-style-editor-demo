# Zig + DVUI + Tree-sitter IDEA 风格编辑器 Demo

## 简介

这是一个使用 **Zig（0.16.0）**、**DVUI（SDL3 + FreeType 桌面 GUI 框架）** 与真实 **Tree-sitter C 解析库**从零独立实现的 IDEA 风格多光标代码编辑器桌面应用 Demo。程序内置纯 Zig 无头文本/快捷键核心引擎，完整对齐 33 条 IDEA 经典快捷键与可逆栈交互、多语言 Tree-sitter 语法着色与大纲提取、能力驱动快捷键裁剪、中英文混排光标对齐，以及就地快捷键录制与冲突检测。

## 快速开始

### 环境要求

- Zig `0.16.0`（本机路径为 `~/opt/zig-0.16.0/zig`，与 `dvui 0.5.0-dev` 及 `tree-sitter 0.27.0` 要求一致）
- macOS 系统（用于测试字体加载与 SDL3 Cocoa/Metal 桌面窗口；已通过 `build.zig.zon` 声明全部依赖，首次构建会自动编译链接 SDL3、FreeType 与 Tree-sitter 各语言 C 解析器）

### 运行

```bash
# 运行单元测试（覆盖文档编辑、快捷键匹配、Tree-sitter 查询与状态机可逆栈）
~/opt/zig-0.16.0/zig build test

# 构建并启动桌面 GUI 应用
~/opt/zig-0.16.0/zig build run
```

## 注意事项

- 本仓库在 `build.zig.zon` 中声明的 `dvui` 为 `0.5.0-dev`，需要 **Zig 0.16.0** 才能编译（若系统默认 `zig` 为旧版本 `0.13.0`，请显式使用 `0.16.0` 可执行文件运行 `build` / `test`）。
- 界面中文与 `⌘ ⌥ ⇧ ⌃ ↩ ⎋` 键帽符号默认优先加载 macOS 系统内置的 `/System/Library/Fonts/Supplemental/Arial Unicode.ttf`，代码区 ASCII 部分使用 DVUI 内置的 `Vera Sans Mono` 等宽字体、中文字符按片段自动回退到中文体并用完全相同的分段测量函数计算坐标。
- 切换到 **JSON** 或 **纯文本 (Plain Text)** 模式时，不支持的能力（如注释 `⌘/`、大纲 `⌘F12` / `⌃↑` / `⌃↓`、格式化 `⌥⌘L`）会自动从右侧栏隐藏并停止按键拦截，避免无效操作。
- `⌘C` / `⌘X` 采用 IDEA 的按行语义：所有光标都折叠时，按行号升序去重后把每个光标所在行整行（含末尾换行）写入系统剪贴板，`⌘X` 随后整行删除并可 `⌘Z` 撤销；存在非空选区时仍按选区级处理，只删除选区内容，折叠光标不额外删除字符；空文档复制写入空串。
- 自定义快捷键配置、清空状态与“跳转时同时选中”修饰键会直接持久化到当前仓库根目录下的 `keymap.json`（不写入 `~/.config`），启动时会自动从可执行文件所在路径向上定位 `build.zig` 并读取该配置。

## 教程

### 1. 关键概念、背景

主流 IDEA 风格编辑器的核心手感来自三组机制的配合：

1. **带方向的多光标与选区归一化**：每个光标或选区都由 `anchor`（锚点）和 `active`（活动端）构成，两者相等即为折叠光标，所有编辑和跳转先做排序和重叠合并再执行。
2. **四套可逆导航历史栈**：列扩展光标（`⌃⇧↑/↓`）记住起跳基准行与目标字符列，跨过短行后不丢失垂直对齐；AST 扩大/缩小选区（`⌘E` / `⇧⌘E`）记录逐层缩回快照；跳到外层/内收左括号（`⌘[` / `⇧⌘[`）记录跳转前坐标；选中下一个/回退匹配（`⌃G` / `⌃⇧G`）保存增量多光标快照。
3. **能力驱动的快捷键裁剪**：并非所有文档都是编程语言。通过显式声明每种语言的 `comment / outline / ast / format` 四项能力开关，状态机只在能力存在时启用对应命令，在纯文本下自动退化为「词 -> 行 -> 段落 -> 全文」扩选与基础行编辑。

### 2. demo 原理

整个工程分为四层，由 `build.zig` 统一编译并在 `zig build test` 中做无头验证：

1. **纯 Zig 核心引擎层（`editor_core` 模块）**：完全脱离 GUI，仅操作 UTF-8 字节切片与 `SelectionRange` 数组，实现行边界、Smart Home、增删改行、列光标、多光标匹配、跨边界过滤、括号栈与 33 条快捷键表及匹配器。
2. **Tree-sitter 真实 AST 分析层（`src/language_ts.zig`）**：将 `tree-sitter` C 核心与 `typescript`、`zig`、`python`、`go`、`json` 五套 C 解析器直接编进二进制，通过 S-表达式查询驱动语法着色（扫描线压平：更窄节点优先、同宽后写优先），并遍历具体语法树（CST）提取非代码区间、文件大纲与嵌套 AST 候选范围。
3. **状态协调层（`src/editor_state.zig`）**：把文档编辑、撤销/重做（350ms 连续打字合并）、四套可逆栈、查找替换、跳行、大纲浮层及快捷键录制串联成单一状态容器。
4. **DVUI 自研画布与工具栏（`src/editor_widget.zig` + `src/main.zig`）**：绕过单光标输入框限制，直接在 DVUI `ScrollAreaWidget` 内分层渲染行号槽、当前行底色、同词高亮、搜索高亮、配对括号框、多选区、语法着色代码以及多条光标竖线，同时捕获全局物理键盘事件与鼠标拖选/`Option+点击`多光标操作。

### 3. 关键代码解读

- [src/model.zig](src/model.zig)：定义 `SelectionRange`、`CommandId`（33 条命令枚举）、`LanguageCapabilities`、`OutlineItem` 与 `HighlightSpan` 等核心数据结构。
- [src/keymap.zig](src/keymap.zig)：33 条快捷键的单一事实来源（SSOT），`matchCommand` 采用“先精确匹配、再剥离跳转选中控制符”的两段式策略，确保 `⇧⌘[` 优先命中内收左括号，而 `⇧⌘]` 触发匹配括号并拉出选区。
- [src/keymap_store.zig](src/keymap_store.zig)：负责定位当前仓库根目录下的 `keymap.json`（优先从可执行文件与工作目录向上寻找 `build.zig`，再回退 `@src().file` 与当前目录），实现自定义快捷键与 `selectionModifier` 的 JSON 读写持久化。
- [src/document_ops.zig](src/document_ops.zig)：实现全部 UTF-8 感知文本演算与可逆列光标；`pickExpandedCandidate` 会主动过滤掉与多行 AST 节点或括号块交叉的半截行级候选，保证光标位于 `{` 后时直接扩选到 `{}` 内部而非半截标题行。
- [src/language_ts.zig](src/language_ts.zig)：封装 `LanguageAnalyzer`，通过 `dvui.c.ts_parser_*` 与 `dvui.c.ts_query_*` 完成多语言真实解析、非代码区间收集（放行模板插值 `${...}`）、大纲树遍历与跳行/缩进格式化。
- [src/editor_state.zig](src/editor_state.zig) 与 [src/editor_widget.zig](src/editor_widget.zig)：分别承担状态迁移与像素级分层渲染，在可视区域内按行切片绘制，结合 `dvui.wantTextInput` 支持系统级输入法（包括中文输入）与快捷键就地录制。
