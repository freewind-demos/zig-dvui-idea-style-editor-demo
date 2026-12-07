const std = @import("std");

// 构建脚本入口：配置 DVUI（SDL3 后端）与多语言 Tree-sitter C 解析器，并定义运行与测试目标
pub fn build(b: *std.Build) void {
    // 解析标准编译目标参数（默认本机架构与系统）
    const target = b.standardTargetOptions(.{});
    // 解析标准优化级别参数（Debug / ReleaseSafe / ReleaseFast / ReleaseSmall）
    const optimize = b.standardOptimizeOption(.{});

    // 引入 DVUI 依赖并启用 SDL3 桌面后端（内含 FreeType 与 tree-sitter 核心库）
    const dvui_dep = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = .sdl3,
    });

    // 引入独立的 Tree-sitter TypeScript / Python / Go C 语法解析器依赖
    const ts_typescript_dep = b.dependency("tree_sitter_typescript", .{});
    const ts_python_dep = b.dependency("tree_sitter_python", .{});
    const ts_go_dep = b.dependency("tree_sitter_go", .{});

    // 创建纯 Zig 编辑器核心逻辑模块（零 GUI 依赖，供单元测试与主程序共用）
    const core_mod = b.addModule("editor_core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 创建主 GUI 可执行程序模块
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "dvui", .module = dvui_dep.module("dvui_sdl3") },
            .{ .name = "editor_core", .module = core_mod },
        },
    });

    // 为 TypeScript 解析器添加头文件目录并编译 parser.c 与 scanner.c
    exe_mod.addIncludePath(ts_typescript_dep.path("typescript/src"));
    exe_mod.addCSourceFiles(.{
        .root = ts_typescript_dep.path("typescript/src"),
        .files = &.{ "parser.c", "scanner.c" },
        .flags = &.{"-std=c11"},
    });

    // 为 Python 解析器添加头文件目录并编译 parser.c 与 scanner.c
    exe_mod.addIncludePath(ts_python_dep.path("src"));
    exe_mod.addCSourceFiles(.{
        .root = ts_python_dep.path("src"),
        .files = &.{ "parser.c", "scanner.c" },
        .flags = &.{"-std=c11"},
    });

    // 为 Go 解析器添加头文件目录并编译 parser.c
    exe_mod.addIncludePath(ts_go_dep.path("src"));
    exe_mod.addCSourceFiles(.{
        .root = ts_go_dep.path("src"),
        .files = &.{"parser.c"},
        .flags = &.{"-std=c11"},
    });

    // 定义桌面 GUI 可执行文件目标
    const exe = b.addExecutable(.{
        .name = "zig-dvui-idea-style-editor-demo",
        .root_module = exe_mod,
    });
    // 安装编译产物到 zig-out/bin/
    b.installArtifact(exe);

    // 注册 `zig build run` 运行步骤
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "运行 IDEA 风格编辑器桌面 Demo");
    run_step.dependOn(&run_cmd.step);

    // 注册单元测试目标：同时覆盖纯 Zig 编辑核心测试与带 Tree-sitter 的分析器测试
    const core_tests = b.addTest(.{
        .root_module = core_mod,
    });
    const exe_tests = b.addTest(.{
        .root_module = exe_mod,
    });
    const test_step = b.step("test", "运行编辑器核心与 Tree-sitter 单元测试");
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
}
