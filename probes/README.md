# LuaJIT 源码长卷 · 单命令探针集（`probes/`）

本目录提供 6 条单命令探针，使用本机 `luajit` 直接观察《LuaJIT 源码长卷》中的 JIT 状态、单趟字节码、Trace 录制编译、NYI 中止退避、增量 GC 与 FFI 结构体对齐。

> 说明：`probes/` 用于机制层面的可复现观察，不是正文示意算例的基准复算脚本；不同 LuaJIT 2.1 分支（上游 / `openresty/luajit2`）输出细节可能略有差异。

## 探针清单

| 脚本 | 观察机制 | 所需工具链 | 对应篇目 |
|---|---|---|---|
| `bash probes/01-jit-status.sh` | 输出 LuaJIT 版本、架构、GC64 状态与启用的 JIT 优化标志 | `luajit` | LJT-01, LJT-08 |
| `bash probes/02-bytecode-dump.sh` | `luajit -bl` 查看单趟编译输出的寄存器字节码 | `luajit` | LJT-05, LJT-06 |
| `bash probes/03-trace-compile.sh` | `luajit -jv` 观察热循环触发 Trace 录制与原生机器码编译 | `luajit` | LJT-08, LJT-09 |
| `bash probes/04-nyi-abort.sh` | `luajit -jv` 触发 NYI（如 `pairs` / `pcall`）导致的 Trace Abort | `luajit` | LJT-12 |
| `bash probes/05-gc-jit-compare.sh` | 对比开启 JIT（Allocation Sinking）与 `-joff` 的内存与耗时差异 | `luajit` | LJT-10, LJT-13 |
| `bash probes/06-ffi-layout.sh` | `ffi.sizeof` / `ffi.offsetof` 观测 C 结构体对齐与零装箱访问 | `luajit` | LJT-15, LJT-16 |
