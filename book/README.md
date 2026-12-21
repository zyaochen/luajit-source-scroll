# LJT-00｜索引｜LuaJIT 源码长卷：地图、篇目与阅读路径

> **一句话**：从 8 字节 NaN 装箱 `TValue`、`GCstr` 驻留与 `GCtab` Brent 混合表一路讲到单趟字节码、DynASM 汇编解释器、Trace JIT（Hotcount/SSA IR/Allocation Sinking/逆向线性扫描/NYI 惩罚）、增量三色 GC、`lj_alloc`/GC64、FFI CParser/ABI/Callback，最终落脚到 OpenResty Worker VM、轻线程 Cosocket、`shdict`/`resty.lrucache`、`lua-resty-core` FFI、Kong/APISIX 热路径与 `jit.v`/`lj_profile`/eBPF 火焰图，把 LuaJIT 与 OpenResty 的 22 个核心机制域对齐到一手 C/汇编源码与真实公开事故。
>
> 🎯 **这本书解决什么问题**：写过 OpenResty/Nginx Lua 脚本、维护过 Kong/APISIX 边缘网关或嵌入式 LuaJIT 宿主（Neovim、Tarantool、游戏与代理引擎），在线上踩过 `NYI` Trace Abort 风暴、`not enough memory`（低 2 GiB 寻址枯竭）、`GCSatomic` 毫秒毛刺、`shdict` 全局自旋锁争用、`bad callback` 崩溃、Cosocket 连接池风暴或 ReDoS 锁死 Worker 的工程师；想知道一行 Lua 或 `ngx.*` 调用背后在 `LuaJIT/src/`、`openresty/luajit2/src/` 与 `lua-nginx-module/src/` 里对应哪段源码、为什么这样设计、踩过哪些真实生产坑。
>
> 使用方式：先看本篇主旨与三种阅读路线，按需直达 6 大阶段 22 篇目，或从文末「按具体问题速查表」定位正在排查的线上问题。文中公开资料核对于 2026 年 12 月。

## 主旨与边界

LuaJIT 2.1 在动态脚本虚拟机历史上近乎异类：核心代码库只有数万行 C 与 DynASM 汇编，却靠 64 位 NaN 装箱、手写寄存器虚拟机、线性双向 SSA IR Trace JIT、Allocation Sinking 与零封箱 FFI，在边缘网关与嵌入式脚本领域长期保持着接近手写 C 的热路径吞吐。而当 OpenResty 将这台虚拟机嵌入 Nginx 单线程非阻塞事件循环后，又演化出一套极具特色的云原生网关运行时：每 Worker 单一 LuaJIT VM、轻线程 + Cosocket 全双工 epoll、跨进程 `shdict` slab + 进程内 `resty.lrucache`、`lua-resty-core` FFI 化重构与 `jit.p`/SystemTap/eBPF 混合态剖析。全书按「机制 → 源码 → 演进」三步串起一条完整源码长卷：

- **机制**：每个抽象在虚拟机运行时与事件循环里的精确语义、不变量和失效边界，配最小反例与可复算的字节/时延/吞吐算例。
- **源码**：直接锚定三座上游仓库的一手源码——**`LuaJIT/LuaJIT`** `v2.1`（commit `b82d612fe6`，2026-11-28）、**`openresty/luajit2`**（tag `v2.1-20261117`，commit `2769af8852`）与 **`openresty/lua-nginx-module`**（tag `v0.10.31`，commit `4b21d8f5fd`）的真实文件路径、结构体偏移、宏常量与默认参数。
- **演进**：从 Lua 5.1 / LuaJIT 1.x → 2.0 → 2.1 GC64 → OpenResty 1.15/1.25/1.27 PCRE2 与 2026 年滚动分支的替换史，结合 66 起公开工程事故与 GitHub Issue/PR/CVE 复盘标出真实边界。

全书建立在三份公开资料的主线之上，重写并补齐至 2026 年末的一手源码演进：

- Mike Pall《LuaJIT 2.0/2.1 Internals & Wiki》（NaN 装箱、SSA IR、Allocation Sinking 与 NYI 官方设计笔记）
- Yichun Zhang（章亦春）《OpenResty Best Practices》与 `openresty/lua-nginx-module` 参考手册
- 三座上游仓库一手源码注释及提交历史（`LuaJIT/LuaJIT`、`openresty/luajit2`、`openresty/lua-nginx-module`）

全书规模：22 篇正文 + 1 篇总览索引、199 张手绘 SVG（每篇 9 张 + 本篇总览 1 张）、66 起公开事故、22 份纯标准库可复算 Python 算例脚本、680 条一手引用。全书已按篇完成独立事实核查与 108 项源码/图数回填。

与兄弟书的分工（按需跳转，不重复展开）：

- [Nginx 运维与开发](https://zyaochen.github.io/nginx-devops/)：Nginx 事件循环、内存池、slab 分配器与 C 模块开发主线。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 GMP 调度器、Green Tea GC 与运行时源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin 与并发内存序源码长卷。
- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：CPython 3.15.3 对象模型、PEP 659/703 无 GIL 与 mimalloc 源码长卷。
- [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：BEAM/ERTS 与 OTP 29.2 软实时 Actor 虚拟机源码长卷。
- [Java 源码长卷](https://zyaochen.github.io/java-source-scroll/)：OpenJDK 27 紧凑对象头、分层 JIT、虚拟线程与分代 ZGC 源码长卷。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上进程运行时治理与排障清单。
- [SRE-System](https://zyaochen.github.io/sre-system/)：操作系统、CPU 缓存、虚拟内存与网络层性能排障。

## 阅读路线（三种入口）

1. **想搞清 LuaJIT 为什么快、数据在内存里占多大、DynASM 解释器怎么把 C 甩在身后**：按顺序读 [LJT-01](./01-tvalue-nan-tagging-gc64.md) → [LJT-02](./02-gcstr-interning-hash-buffer.md) → [LJT-03](./03-gctab-array-hash-brent.md) → [LJT-04](./04-closures-upvalues-metatables-coroutines.md) → [LJT-05](./05-lexer-parser-single-pass-bytecode.md) → [LJT-06](./06-dynasm-assembly-interpreter.md) → [LJT-07](./07-lua-c-api-stack-pcall-exceptions.md)。
2. **排查 Trace Abort 风暴、GC 毛刺、RSS 不回落与 FFI 跨语言性能/崩溃**：读 [LJT-08](./08-trace-jit-hotcount-recording.md) → [LJT-09](./09-ssa-ir-opt-fold-cse-loop.md) → [LJT-10](./10-allocation-sinking-snapshot-exit.md) → [LJT-11](./11-linear-scan-regalloc-mcode.md) → [LJT-12](./12-nyis-trace-aborts-jit-tuning.md) → [LJT-13](./13-incremental-tricolor-gc-barriers.md) → [LJT-14](./14-lj-alloc-mmap-memory-arena.md) → [LJT-15](./15-ffi-ctype-cdata-cparser.md) → [LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md)。
3. **专注 OpenResty / Kong / APISIX 边缘网关架构、缓存并发与线上火焰图排障**：直达 [LJT-17](./17-openresty-worker-vm-lifecycle.md) → [LJT-18](./18-openresty-light-threads-cosocket.md) → [LJT-19](./19-openresty-shdict-lrucache-locks.md) → [LJT-20](./20-openresty-lua-resty-core-ffi.md) → [LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md) → [LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)。

## 6 大阶段 22 篇目

| 阶段 | 篇目 |
|---|---|
| 值表示、容器与内存布局 | [LJT-01 TValue NaN 装箱、GCobj 公共头与 GC64 突破 2 GiB 限制](./01-tvalue-nan-tagging-gc64.md)；[LJT-02 GCstr 字符串驻留、哈希抗碰撞（SipHash）与 string.buffer 零拷贝](./02-gcstr-interning-hash-buffer.md)；[LJT-03 GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)；[LJT-04 Proto、闭包 Upvalue 逃逸、Metatable 缓存与协程栈帧](./04-closures-upvalues-metatables-coroutines.md) |
| 字节码与 DynASM 解释器 | [LJT-05 单趟解析器、32 位定长寄存器字节码与 BCIns 编码](./05-lexer-parser-single-pass-bytecode.md)；[LJT-06 DynASM 汇编解释器：寄存器约定、快速分发与内建 Fast Function](./06-dynasm-assembly-interpreter.md)；[LJT-07 Lua/C API 虚拟栈、pcall/xpcall 错误传播与零开销异常展开](./07-lua-c-api-stack-pcall-exceptions.md) |
| Trace JIT 编译与机器码生成 | [LJT-08 Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树](./08-trace-jit-hotcount-recording.md)；[LJT-09 线性双向 SSA IR、FOLD/CSE/DCE、循环剥离与 LICM 优化](./09-ssa-ir-opt-fold-cse-loop.md)；[LJT-10 Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)；[LJT-11 逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md)；[LJT-12 NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md) |
| 垃圾回收与内存分配器 | [LJT-13 增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动](./13-incremental-tricolor-gc-barriers.md)；[LJT-14 lj_alloc（dlmalloc 变体）、低 2 GiB mmap 约束与 GC64 内存治理](./14-lj-alloc-mmap-memory-arena.md) |
| FFI 跨语言与 C 类型系统 | [LJT-15 FFI C 解析器、CType 描述表、CData 布局与原生结构体直访](./15-ffi-ctype-cdata-cparser.md)；[LJT-16 FFI C 调用 ABI、JIT 内联消除封箱与 C Callback 性能陷阱](./16-ffi-ccall-callbacks-jit-inlining.md) |
| OpenResty 生产运行时与线上诊断 | [LJT-17 OpenResty Worker 单 LuaJIT VM、Nginx 阶段钩子与 ngx.ctx 隔离](./17-openresty-worker-vm-lifecycle.md)；[LJT-18 ngx.thread 轻线程、Cosocket 非阻塞 epoll 调度与连接池保活](./18-openresty-light-threads-cosocket.md)；[LJT-19 ngx.shared.DICT 红黑树/LRU slab 锁与 worker 级 resty.lrucache](./19-openresty-shdict-lrucache-locks.md)；[LJT-20 lua-resty-core FFI 化重构、ngx.re PCRE2 JIT 与零拷贝缓冲](./20-openresty-lua-resty-core-ffi.md)；[LJT-21 openresty/luajit2 增强分支与云原生网关（Kong/APISIX）热路径实践](./21-openresty-luajit2-extensions-kong-apisix.md)；[LJT-22 jit.v / jit.dump、lj_profile 采样、OpenResty XRay/eBPF 火焰图与排障](./22-jit-v-dump-profile-systemtap-ebpf.md) |

## 4 个核心维度（全书统一用词）

- **结构**：值、容器与运行时在 C/汇编层怎么排布——8 字节 NaN-tagged `TValue`、47 位 `LJ_GC64` 载荷、64 B `GCtab`、`GG_State` 负偏移分发表、双向线性 `IRIns`、`SnapShot`、`malloc_state` 32+32 桶、`CType` 扁平表与 `ngx_http_lua_shdict_node_t`。
- **时序**：一次字节码分发、一次 `hotloop=56` 触发的录制与编译、一次 Side Exit 退出与对象物化、一次增量 GC 跨阶段跃迁、一次 Cosocket 遇 `NGX_AGAIN` 的 `lua_yield`/`lua_resume` 往返与一次 `SIGPROF` 异步采样。
- **成本**：开销从哪儿来——字符串碰撞、表重哈希、Trace Abort 惩罚退避、MCode 跳距围困、`GCSatomic` 重扫 `grayagain`、回调槽位上限、`shdict` 跨进程自旋锁与 PCRE2 回溯，全部配可复算算例。
- **演进**：从 LuaJIT 2.0 到 2.1 GC64、从 PCRE1 到 PCRE2、从纯 Lua 路由到 Rust/C FFI 热内核，配演进图与 66 起公开事故复盘。

![LuaJIT 与 OpenResty 六代跃迁：从 1.x 模板 JIT 走到 GC64、FFI 与云原生网关](assets/00-index/fig-01.svg)

## 按具体问题速查（线上踩坑时该翻哪一篇）

| 你遇到的问题 | 直达篇目 |
|---|---|
| `not enough memory`（低 2 GiB 耗尽）、ARM64 `bad light userdata pointer`、HashDoS 碰撞 CPU 100%、`table overflow` 或表重哈希死循环？ | [LJT-01](./01-tvalue-nan-tagging-gc64.md)、[LJT-02](./02-gcstr-interning-hash-buffer.md)、[LJT-03](./03-gctab-array-hash-brent.md)、[LJT-04](./04-closures-upvalues-metatables-coroutines.md) |
| GC64 预编译字节码不兼容、macOS/Clang ICF 撕裂 `lj_vm.o`、CET/BTI 拦截、`pcall` 遇 C++ 异常展开失败或跨 C 边界 `attempt to yield`？ | [LJT-05](./05-lexer-parser-single-pass-bytecode.md)、[LJT-06](./06-dynasm-assembly-interpreter.md)、[LJT-07](./07-lua-c-api-stack-pcall-exceptions.md) |
| 热循环不进 JIT、`NYI: bytecode` / `stitch` / `TRACE flush` 风暴、`maxtrace`/`maxmcode` 怎么调、Allocation Sinking 为什么失效或 MCode 跳距围困？ | [LJT-08](./08-trace-jit-hotcount-recording.md)、[LJT-09](./09-ssa-ir-opt-fold-cse-loop.md)、[LJT-10](./10-allocation-sinking-snapshot-exit.md)、[LJT-11](./11-linear-scan-regalloc-mcode.md)、[LJT-12](./12-nyis-trace-aborts-jit-tuning.md) |
| `GCSatomic` 尾延迟毛刺、`setpause`/`setstepmul` 调参、`collectgarbage("count")` 很小但进程 RSS 居高不下、或切 `LUAJIT_USE_SYSMALLOC`？ | [LJT-13](./13-incremental-tricolor-gc-barriers.md)、[LJT-14](./14-lj-alloc-mmap-memory-arena.md) |
| `ffi.cdef` 撞 `CTID_MAX = 65536` 报 `table overflow`、按值结构体/位域 ABI 错位、`too many callbacks` 泄漏或 `bad callback` 崩溃？ | [LJT-15](./15-ffi-ctype-cdata-cparser.md)、[LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md) |
| `ngx.ctx` 在内部重定向后变空、`lua_max_running_timers` 静默丢回调、Cosocket 连接池 `TIME_WAIT` 暴涨或 `socket busy reading`？ | [LJT-17](./17-openresty-worker-vm-lifecycle.md)、[LJT-18](./18-openresty-light-threads-cosocket.md) |
| `shdict:get_keys(0)` 锁死全部 Worker、`no memory` slab 碎片、双键版本竞态锁死 `lrucache`、`ngx.re` 缺 `jo` 致 ReDoS 或 `MAP_JIT` 跨 `fork()` 崩溃？ | [LJT-19](./19-openresty-shdict-lrucache-locks.md)、[LJT-20](./20-openresty-lua-resty-core-ffi.md) |
| `openresty/luajit2` 比上游多了哪些 API、Kong/APISIX 热路径为何禁用 `pairs()` 并下沉 RadixTree/ATC、线上怎么看 `jit.v`/`jit.p`/eBPF 混合态火焰图与 GDB Core 验尸？ | [LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)、[LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md) |

## 单位与口径

- 时间：`ns` / `µs` / `ms` / `s`，单表与算例口径统一。
- 容量：`B` / `KiB` / `MiB` / `GiB`，二进制单位用大写 `i`（默认 64 位 LP64 与 `LJ_GC64 = 1`、`LJ_FR2 = 1` 口径；对比非 GC64 或外部复盘原单位如 GB/MB 时显式注明）。
- 默认源码基线为 **`LuaJIT/LuaJIT` `v2.1`**（commit `b82d612fe6`，2026-11-28）、**`openresty/luajit2`**（tag `v2.1-20261117`，commit `2769af8852`）与 **`openresty/lua-nginx-module`**（tag `v0.10.31`，commit `4b21d8f5fd`）；分支差异与尚未合并的 PR 均在正文显式标出。

## 致谢与延伸阅读

- Mike Pall 的 LuaJIT 源码、设计邮件与官方 Wiki，以及 Yichun Zhang（章亦春）的 OpenResty 源码与工程实践文章构成了本书的架构地图；
- LuaJIT、OpenResty、Cloudflare、Kong、Apache APISIX、Tarantool、Neovim 与 PowerDNS 社区的公开源码、Issue/PR 与事故复盘提供了大量一手工程证据。

相关兄弟书：

- [Nginx 运维与开发](https://zyaochen.github.io/nginx-devops/)：Nginx 事件循环、内存池、slab 与 C 模块底层实现。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 运行时、GMP 调度器、Green Tea GC 与工具链源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin 与编译器源码长卷。
- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：CPython 3.15.3 对象模型、PEP 659/703 无 GIL 与 mimalloc 源码长卷。
- [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：BEAM/ERTS 与 OTP 29.2 软实时 Actor 虚拟机源码长卷。
- [Java 源码长卷](https://zyaochen.github.io/java-source-scroll/)：OpenJDK 27 紧凑对象头、分层 JIT、虚拟线程与分代 ZGC 源码长卷。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上运行时治理与排障清单。
- [SRE-System](https://zyaochen.github.io/sre-system/)：操作系统、CPU 缓存、虚拟内存与网络层性能排障。

---

上一篇：无（本篇为总览） · [目录](./README.md) · 下一篇：[LJT-01｜值表示、容器与内存布局｜TValue NaN 装箱、GCobj 公共头与 GC64 突破 2 GiB 限制](./01-tvalue-nan-tagging-gc64.md)
