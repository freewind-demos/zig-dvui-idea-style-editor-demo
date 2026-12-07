// src/core.zig
// 编辑器纯 Zig 核心模块导出入口，负责聚合领域模型、示例源码、快捷键引擎与文档演算引擎（全量逐行中文注释）

const std = @import("std");

/// 导出领域模型定义
pub const model = @import("model.zig");
/// 导出内置多语言示例代码
pub const samples = @import("samples.zig");
/// 导出快捷键规格表与匹配引擎
pub const keymap = @import("keymap.zig");
/// 导出仓库级快捷键持久化模块
pub const keymap_store = @import("keymap_store.zig");
/// 导出纯函数文本编辑与多光标演算引擎
pub const document_ops = @import("document_ops.zig");

// 引用子模块内的单元测试，确保 `zig build test` 全部执行
comptime {
    _ = keymap;
    _ = keymap_store;
    _ = document_ops;
}
