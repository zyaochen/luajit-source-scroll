# LJT-22｜OpenResty 生产运行时与线上诊断｜jit.v / jit.dump、lj_profile 采样、OpenResty XRay/eBPF 火焰图与排障

> 读懂虚拟机内存布局、编译流水线与 OpenResty 调度机制之后，生产现场仍横亘着一道硬壁垒：单核 Worker 突然打满 CPU、P99 尾延迟暴涨、RSS 缓慢爬升或进程留下 Core Dump 时，原生 `perf record` 看到的 JIT 机器码几乎全是 `[unknown]`，盲开 `jit.dump` 又可能把吃紧的 Worker 直接拖垮。作为《LuaJIT 源码长卷》收官正文，本篇依次拆解 `lj_vmevent` 编译器事件通道、`lj_profile` 异步信号安全点采样器、SystemTap / eBPF / OpenResty XRay 进程外混合栈火焰图，以及 `lj_gdbjit` 与 `luajit21.py` 离线 Core Dump 验尸术，最终把全书二十二卷收束为一套「从线上症候到第一条诊断命令」的生产故障决策矩阵。

## 导读 · 先给结论

[LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md) 盘点了 `openresty/luajit2` 的配额与 API 增强，并划清了 LuaJIT 胶水与原生 C/Rust 热内核的边界。生产网关的排障速度取决于能否在不诱发二次事故的前提下看清虚拟机内部行为。对照 `LuaJIT/LuaJIT`（`b82d612fe6`）、`openresty/luajit2`（`v2.1-20261117`）与诊断工具链源码及 `calc/22.py`，核心结论如下：

- **`jit.v` 与 `jit.dump` 共用 `lj_vmevent`，生产代价差两个数量级**：`lj_vmevent.h` 定义了五类事件，未挂载时靠 1 字节 `vmevmask` 零开销跳过；2025 年 `#1403` 修复后回调迁至独立 `vmthread(g)` 隔离业务栈。`jit.v` 仅挂 `trace` 适合短时灰度查 NYI/Abort；`jit.dump` 开 `x`/`X` 在 5,000 req/s × 4 次侧出（20,000 次 `TEXIT`/s）下分别占 16.0% 与 36.0% 单核（`+X` 压栈 32 寄存器并产出 6.10 MiB/s 刷盘）。
- **`lj_profile`（`jit.p`）靠异步信号置位 + 安全点着陆保信号安全，却看不见 Off-CPU**：POSIX 用 `ITIMER_PROF` 默认每 10 ms（100 Hz）发 `SIGPROF`，信号句柄仅累加 `ps->samples`、记 `g->vmstate` 五桶（`N`/`I`/`C`/`G`/`J`）并置 `HOOK_PROFILE`（`0x80`），由解释器 `lj_vm_profhook` 或 JIT `IR_PROF` 守卫退回安全点折叠栈。启停 `f`/`l` 触发全量 `lj_trace_flushall`，且 `ITIMER_PROF` 仅计 On-CPU——80.0 ms 请求若含 78.4 ms（98.0%）Cosocket/`shdict` 阻塞，`jit.p` 只见 2.0%。
- **进程外无侵入剖析靠 DWARF 指针链穿透 `[unknown]`，但耦合结构体布局**：匿名 MCode 页无 ELF 符号且省略帧指针，`perf` 无法解析。SystemTap（`stapxx`）、eBPF（`nginx-lua-ebpf-toolkit` / `offcputime`）与 XRay 靠 `-g` 符号沿 `ngx_cycle` → `global_State` → `vmstate`/`jit_base`/`GCtrace.startpt` 还原 C + Lua 混合 On-CPU 与 Off-CPU 火焰图；结构体硬编码曾致 `stapxx` 在 GC64 与字符串表重构时两度断层，催生 2026 年 `LuaJIT#1457` 官方观测 ABI 提案。
- **生产不编入 `LUAJIT_USE_GDBJIT`，离线验尸靠 `-g` + `luajit21.py` + `LUA_USE_TRACE_LOGS`**：`LUAJIT_USE_GDBJIT` 为每条 Trace 构造约 1,072 B 的 9 节内存 ELF64 对象（8,000 Trace 占 8.18 MiB/Worker，32 Worker 达 261.7 MiB）并触发断点停顿。生产保留 `-g` 与仅占 2.50 KiB/Worker 的 64 槽环形 `LUA_USE_TRACE_LOGS`，事后按 `bt` → `lvmst` → `lbt` → `ltracebymcode` → `lgcstat`/`ltracelogs` 验尸。
- **五类线上症候直连全书二十二卷**：高 CPU 拆五桶，低 CPU 高 P99/502 立刻抓 Off-CPU 火焰图，RSS 爬升用 `lgcstat`/`lgcpath` 划清堆内外，SIGSEGV 直接离线 GDB 验尸。

![LuaJIT 线上可观测性四代工具链演进路线](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | `lj_vmevent` 隔离、`jit.v` Trace 解读、`jit.dump` 四层视图与 I/O 开销 | `lj_vmevent.h/.c`、`lib_jit.c`、`jit/v.lua`、`jit/dump.lua` | `fig-02`、`fig-03` |
| 第 2 章 | `lj_profile` 信号安全点、`IR_PROF` 守卫、五态桶与 Off-CPU 盲区 | `lj_profile.h/.c`、`lj_dispatch.c`、`lj_record.c`、`lj_asm_*.h`、`jit/p.lua` | `fig-04`、`fig-05` |
| 第 3 章 | SystemTap / eBPF / XRay 混合火焰图、`lj_gdbjit` 开销与 GDB 验尸 | `lj_gdbjit.c`、`openresty/luajit2 lj_debug.c`、`lj-lua-stacks.sxx`、`luajit21.py` | `fig-06`、`fig-07` |
| 第 4 章 | 全书收官的五大故障症候首诊决策矩阵与 LJT-01 至 LJT-21 跨卷索引 | 串联全书二十二卷核心机制与第一条诊断命令 | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 16 Worker 网关混合尾延迟排障示意算例 | `LuaJIT#1403`、`LuaJIT#512`、`stapxx#46`、`calc/22.py` | `fig-09` |
| 第 6 章 | 12 条生产级诊断接入、火焰图采集、安全边界与 Core 验尸 Runbook | 灰度规范、采样窗口、符号校验与五步验尸清单 | 12 条检查项 |

---

## 1. `jit.v` 与 `jit.dump` 诊断事件通道：VMEvent 钩子、四层编译视图与生产开销边界

Trace JIT 按运行时类型反馈决定录制边界与侧出位置（[LJT-08](./08-trace-jit-hotcount-recording.md)、[LJT-12](./12-nyis-trace-aborts-jit-tuning.md)），仅凭静态源码难以判断热点循环是否成功编译。LuaJIT 内置的 `jit.v` 与 `jit.dump` 充当编译器进程内显微镜，底层共用 `lj_vmevent` 事件分发通道。

### 1.1 `lj_vmevent` 通道：`vmevmask` 零开销快路径、`jit.attach` 与独立 `vmthread`

`LuaJIT/src/lj_vmevent.h:12-57` 定义了五个内部 `VMEvent` 事件编号，将 3 位低位索引与预计算的 29 位名字哈希打包进同一整型常量 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.h)：

```c
/* LuaJIT b82d612fe6 src/lj_vmevent.h:20-46 节选 */
#define VMEVENT_DEF(name, hash) \
  LJ_VMEVENT_##name##_, \
  LJ_VMEVENT_##name = ((LJ_VMEVENT_##name##_) & 7)|((hash) << 3)

typedef enum {
  VMEVENT_DEF(BC,     0x00003883),  /* 字节码生成完毕：lj_parse.c:1744 */
  VMEVENT_DEF(TRACE,  0x12d91467),  /* Trace flush/start/stop/abort：lj_trace.c */
  VMEVENT_DEF(RECORD, 0x1284bf4f),  /* 单步录制字节码：lj_trace.c:706 */
  VMEVENT_DEF(TEXIT,  0x129df2b0),  /* 触发 Side Exit：lj_trace.c:933 */
  VMEVENT_DEF(ERRFIN, 0x12d93888),  /* __gc 终结器异常：lj_gc.c:531 */
  LJ_VMEVENT__MAX
} VMEvent;

#define lj_vmevent_send(g, ev, args) \
  if ((g)->vmevmask & VMEVENT_MASK(LJ_VMEVENT_##ev)) { \
    lua_State *V = vmthread(g); \
    ptrdiff_t argbase = lj_vmevent_prepare(V, LJ_VMEVENT_##ev); \
    if (argbase) { \
      args \
      lj_vmevent_call(V, argbase); \
    } \
  }
```

该通道包含四项核心约束：

1. **1 字节 `vmevmask` 惰性消零**：首次触发某类事件时，若 `lj_vmevent_prepare` 在全局注册表 `_VMEVENTS`（初始哈希槽 `LJ_VMEVENTS_HSIZE = 4`）中未查到处理函数，便立即清零对应掩码位 `g->vmevmask &= ~VMEVENT_MASK(ev)`（`src/lj_vmevent.c:34`）[[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.c)。此后热路径上仅剩一次单字节位测试与恒定预测不跳分支，开销趋零。
2. **`jit.attach(cb, event)` 哈希直插注册表**：`src/lib_jit.c:123-149` 按 `h = h ^ (lj_rol(h, 6) + *p++)` 计算事件名哈希（`"bc"`/`"trace"`/`"record"`/`"texit"` 分别命中 `VMEVENT_DEF` 常量），写入 `_VMEVENTS[VMEVENT_HASHIDX(h)]` 并将 `g->vmevmask` 置为 `VMEVENT_NOCACHE`（255）刷新缓存；单参数 `jit.attach(fn)` 遍历置 `nil` 摘除 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c)。同一事件键仅占一槽，同时开启 `jit.v` 与 `jit.dump` 时后者会覆写 `"trace"` 监听函数。
3. **独立线程 `vmthread(g)` 隔离业务协程栈**：早期实现直接借用触发事件的业务协程 `L` 压参，当 `L` 接近栈顶时 `lj_vmevent_prepare` 自身就会触发栈溢出（2025 年 `LuaJIT#1403`）。commit `5c647754a6` 在 `global_State` 新增独立成员 `GCRef vmthref`（`src/lj_obj.h:651`）[[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)，所有事件改由 `vmthread(g)` 承载，与业务协程栈彻底解耦。
4. **防重入屏障与错误兜底**：`lj_vmevent_call`（`src/lj_vmevent.c:38-62`）进入回调前保存 `cur_L`、`vmevmask` 与 `hook_save(g)`，随即将 `vmevmask` 清零并置 `HOOK_ACTIVE | HOOK_VMEVENT` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.c)，阻止诊断代码自身触发嵌套事件、被录制或 Stitch（呼应 [LJT-08](./08-trace-jit-hotcount-recording.md) `#1429`）。回调在 `lj_vm_pcall` 下运行，抛错仅写 `stderr` 而不中断宿主；退出前恢复 `cur_L`、`G2J(g)->L` 与掩码（若回调内改过 `jit.attach` 致 `vmevmask == VMEVENT_NOCACHE`，则保留新状态）。

![VMEvent 事件派发与独立线程隔离状态机](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-03.svg)

### 1.2 `jit.v` 逐行解读 Trace 生命周期、Side Trace 与 NYI Abort

`src/jit/v.lua` 仅 174 行，调用 `jit.v.on(outfile)`（或 `-jv=outfile`）只挂接 `"trace"` 事件的 `dump_trace(what, tr, func, pc, otr, oex)`，不介入高频的 `"record"` 与 `"texit"`，开销在整个 `jit.*` 诊断家族中最低 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua)。`src/lj_trace.c` 在 `flush`（299 行）、`start`（475 行）、`stop`（567 行）与 `abort`（627 行）四处派发该事件 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)，线上常见五类标准日志行如下：

```text
[TRACE   1 foo.lua:10 loop]
[TRACE   2 (1/3) foo.lua:15 -> 1]
[TRACE   3 (2/stitch) bar.lua:28 stitch C:55b8a1c0]
[TRACE --- bar.lua:42 -- NYI: bytecode FNEW at bar.lua:45]
[TRACE flush]
```

对照 `src/jit/v.lua:75-139` 拆解每一项字段 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua)：

- **Root Trace 成环**：`[TRACE   1 foo.lua:10 loop]` 表示 1 号轨迹从 `foo.lua:10` 起录并自链接回自身循环头（`info.link == tr`、`linktype == "loop"`）；单函数轨迹常见 `return` 或各类 `recursion` 尾缀。
- **Side Trace 分支拼接**：`(1/3)` 表示从 1 号父轨迹第 3 号侧出口（`otr = 1, oex = 3`）热出（`HOTEXIT = 10`）录制的侧轨迹，末尾 `-> 1` 表示重新链接回 1 号轨迹，拼出健康 Trace Tree。
- **Trace Stitching（缝合）**：当 `oex == -1` 时前缀写作 `(2/stitch)`，表示前一条轨迹撞上不可录制但允许缝合的非 FFI C 函数，被迫切分接续。热路径高频出现 `stitch` 往往指向未开启 `lua-resty-core` 或老旧 C 扩展未 FFI 化（[LJT-20](./20-openresty-lua-resty-core-ffi.md)）。
- **Trace Abort 与 NYI 解码**：`fmterr(err, info)`（`v.lua:89-100`）查 `vmdef.traceerr[err]` 模板；遇 `"NYI: bytecode %s"` 时按固定 6 字节步长（`oidx = 6 * info`）从 `vmdef.bcnames` 解码出 `FNEW`、`GGET` 等指令助记符；若中止行 `loc` 异于起点 `startloc`，追加 `at bar.lua:45` 指出内联后的精确触礁行。冷路径少量 Abort 属正常探索，真正致命的是热点行反复 Abort 乃至退入黑名单（[LJT-12](./12-nyis-trace-aborts-jit-tuning.md)）。
- **全量冲洗 `[TRACE flush]`**：对应 `lj_trace_flushall`。稳态期周期性出现该行，优先核查 `maxtrace`/`maxmcode` 触顶（[LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)）、误留 `jit.flush()` 或启停 `jit.profile`。

### 1.3 `jit.dump` 四层编译视图与不可长期在线开启的开销边界

当 `jit.v` 已锁定热点 Trace，仍需排查隐藏 Guard、Allocation Sinking 失效（[LJT-10](./10-allocation-sinking-snapshot-exit.md)）或 LICM 未外提（[LJT-09](./09-ssa-ir-opt-fold-cse-loop.md)）时，使用 `src/jit/dump.lua` [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua)。它通过 `src/lib_jit.c:169-419` 的 `jit.util` 反射族（`funcinfo`/`funcbc`/`traceinfo`/`traceir`/`tracek`/`tracesnap`/`tracemc`/`traceexitstub`/`ircalladdr`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c) 输出四层视图，模式标志对照 `src/jit/dump.lua:29-46`：

| 标志 | 默认开启 | 挂接 VMEvent | 输出内容与诊断用途 |
|---|---|---|---|
| `t` | 是 | `trace` | 打印 `---- TRACE N start/stop/abort/flush` 起止边界 |
| `b` | 是 | `record` + `trace` | 逐条转储录制字节码；`openresty/luajit2` 额外附带 `(file:line)` 源码定位 [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/jit/dump.lua) |
| `i` | 是 | `trace` | 输出线性 SSA IR（含常量 ref、类型标签、`>` Guard 与 `+` PHI） |
| `r` | 否 | `trace` | 在 IR 左侧叠加寄存器名、溢出槽 `[hex]` 或下沉标记 `{sink` / `}` |
| `s` | 否 | `trace` | 与 IR 交错输出 `SNAP #n [ ... ]` 快照槽位图，验证对象逃逸 |
| `m` | 是 | `trace` | 按 `jit.arch` 反汇编 x86-64/ARM64 原生 MCode 并标出 `->LOOP:` |
| `a` | 否 | `trace` | 连同已 Abort 轨迹的半成品 IR 一并输出，定位中途失败原因 |
| `x` / `X` | 否 | `texit` | 每次运行期 Side Exit 打印退出编号；`X` 另转储全部 GPR 与 FPR 寄存器值 |
| `T`/`A`/`H` | `T`/`A` | — | 输出格式：纯文本 `T`、ANSI 彩色 `A` 或 HTML+CSS `H` |

离线深度分析最常用 `-jdump=+rs,dump.txt` 与 `-jdump=+a`。`openresty/luajit2` 在 `src/jit/dump.lua:607-612` 补了 3 行实用补丁 [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/jit/dump.lua)，为每条 `pc > 0` 的录制字节码自动拼接 `(file:line)`。读 `dump_ir` 时盯紧三处记号：`}` 与 `{sink` 说明 `TNEW`/`TDUP`/`CNEW` 已成功分配下沉、循环零堆分配；`>` 标记 Guard，密集聚集在 `->LOOP:` 内部往往指向多态表或频繁类型切换；`->LOOP:` 下方才是稳态热循环指令体。

![编译器事件驱动四层视图与回调开销剖面](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-02.svg)

但 `jit.dump` 带有严苛的生产成本边界 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)：开启 `b` 后每录一条字节码均穿过 `RECORD` 回调与字符串格式化，每次 `dump_trace` 末尾又同步调用 `out:flush()`，在单线程 Worker 上直接把磁盘写延迟耦合进事件循环；更危险的是 `x`/`X` 挂接 `"texit"`——每次正常循环退出或分支侧出都会触发 `lj_vmevent_send(G(L), TEXIT, ...)`，在 x86-64 上 `trace_exit_regs`（`lj_trace.c:853-872`）还把 16 个 GPR 与 16 个 FPR（共 32 个寄存器值）全部压入 `vmthread` 栈。据 `calc/22.py` 复算，单 Worker 5,000 req/s × 4 次侧出（20,000 次 `TEXIT`/s）下：`+x`（按 8.0 us/次、36 B 计）占 16.0% 单核 CPU 与 0.69 MiB/s 刷盘；`+X`（18.0 us/次、320 B）直接烧掉 36.0% 单核并产出 6.10 MiB/s 同步刷新。生产若需核验 IR，仅在摘流或单机灰度短时开启 `tisrm` 并即时 `jit.dump.off()`，规避 `x`/`X`。

---

## 2. `lj_profile` 低开销采样剖析器：异步信号安全点、VM 状态五桶与 Off-CPU 盲区

`jit.v` 与 `jit.dump` 只展示「怎么编译」，不展示「算力花在哪」。LuaJIT 2.1 内置统计采样剖析器 `lj_profile`（C API `luaJIT_profile_*`、Lua 模块 `jit.profile` 与前端 `jit.p` / `-jp`）[[20]](https://luajit.org/ext_profiler.html)，以极低开销统计热点函数与虚拟机状态占比。

### 2.1 三平台定时后端、静态单例与异步信号安全铁律

翻阅本地源码，`LuaJIT/src/lj_arch.h:631-644` 与 `src/lj_profile.c:187-314` 将三套 OS 定时后端直接内聚在单一文件中（标准上游与 `openresty/luajit2` 均无独立的 `lj_profile_timer.c`）[[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.c)：

- **POSIX（Linux / macOS / BSD，`LJ_PROFILE_SIGPROF`）**：通过 `setitimer(ITIMER_PROF, &tm, NULL)` 设定默认 `LJ_PROFILE_INTERVAL_DEFAULT = 10` ms（100 Hz，最小 1 ms 即 1,000 Hz）的进程剖析定时器，并用 `sigaction(SIGPROF, &sa, &ps->oldsa)`（带 `SA_RESTART`）挂接 `profile_signal`。
- **PS3（`LJ_PROFILE_PTHREAD`）与 Windows（`LJ_PROFILE_WTHREAD`）**：由后台线程循环 `nanosleep` 或 `Sleep`（Windows 按需加载 `winmm.dll` 调 `timeBeginPeriod`），配合 `pthread_mutex_t` / `CRITICAL_SECTION` 保护 `g->hookmask` 更新（`src/lj_profile.h:14-19`）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.h)。

剖析器状态存放在文件级静态单例 `static ProfileState profile_state;`（`src/lj_profile.c:90`）中，同一 OS 进程内任意时刻只能剖析一个 VM（多 Worker 的 OpenResty 每进程单 VM 天然无冲突，但多线程多 VM 宿主无法并行开启多路 `jit.profile`）。`profile_trigger`（`src/lj_profile.c:166-183`）体现了严格的异步信号安全（Async-Signal-Safety）原则 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.c)：

```c
/* LuaJIT b82d612fe6 src/lj_profile.c:166-183 */
static void profile_trigger(ProfileState *ps)
{
  global_State *g = ps->g;
  uint8_t mask;
  profile_lock(ps);
  ps->samples++;  /* 无条件累加样本数，防止安全点延迟丢失时间权重 */
  mask = g->hookmask;
  if (!(mask & (HOOK_PROFILE|HOOK_VMEVENT|HOOK_GC))) {  /* 避开重入与 GC 终结器 */
    int st = g->vmstate;
    ps->vmstate = st >= 0 ? 'N' :
                  st == ~LJ_VMST_INTERP ? 'I' :
                  st == ~LJ_VMST_C ? 'C' :
                  st == ~LJ_VMST_GC ? 'G' : 'J';
    g->hookmask = (mask | HOOK_PROFILE);
    lj_dispatch_update(g, 1);
  }
  profile_unlock(ps);
}
```

`SIGPROF` 可在任意指令边界打断主线程——主线程可能正持有分配器内部锁、正在扩容 `L->stack` 或改写哈希链。在信号句柄内直接回溯 Lua 栈或触发分配会立即造成死锁或崩溃。因此 `profile_trigger` 仅做四步无分配原子级操作：递增 `ps->samples`、读取 `volatile int32_t g->vmstate` 映为单字符、置位 `HOOK_PROFILE`（`0x80`，`src/lj_obj.h:680` [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)）并刷新动态跳表；若此刻已处于 `HOOK_PROFILE`/`HOOK_VMEVENT`/`HOOK_GC`，则仅累加 `ps->samples` 保留计数权重，真正的栈回溯推迟到下一个安全点执行。

### 2.2 解释器跳表劫持与 JIT `IR_PROF` 双路安全点着陆

虚拟机处于解释器态或原生 JIT 态时，各有一条低延迟安全点着陆路径：

1. **解释器通道**：`lj_dispatch_update(g, 1)`（`src/lj_dispatch.c:106-219`，其中第 119 与 166–170 行处理 `DISPMODE_PROF`）见 `HOOK_PROFILE` 后置 `DISPMODE_PROF | DISPMODE_INS`，将动态分发跳表 `disp[0 .. GG_LEN_SDISP-1]` 全量改写为汇编桩 `lj_vm_profhook` [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)。下一条 `ins_next` 即跳入 `vm_x64.dasc:2429` 的 `->vm_profhook` → `lj_dispatch_profile`（`lj_dispatch.c:551-568`）→ `lj_profile_interpreter`（`lj_profile.c:143-163`）[[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.c)。回调结束清位、恢复跳表后将 `PC` 回退 4 字节重新分发原指令。
2. **原生 JIT 通道**：编译态代码不走解释器跳表。`luaJIT_profile_start`（`lj_profile.c:334-337`）解析到 `'f'` 或 `'l'` 模式时，设置 `L2J(L)->prof_mode = m` 并调用 `lj_trace_flushall(L)` 令热轨迹重编（`luaJIT_profile_stop` 时清零并再次 `flushall`）。重录期 `src/lj_record.c:752-790` 的 `rec_profile_need` 在跨函数原型（`pt != ppt`）、`'l'` 模式跨行号及返回点发射 `IRTG(IR_PROF, IRT_NIL)` + 快照 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)，落到 x86-64（约 13–14 B）与 ARM64（约 12–16 B）仅 2 至 3 条原生指令 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h) [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)：

```c
/* x86-64: LuaJIT b82d612fe6 src/lj_asm_x86.h:2695-2701 */
static void asm_prof(ASMState *as, IRIns *ir)
{
  UNUSED(ir);
  asm_guardcc(as, CC_NE);                                   /* jne exitstub (6 B) */
  emit_i8(as, HOOK_PROFILE);                                /* imm8 0x80 */
  emit_rma(as, XO_GROUP3b, XOg_TEST, &J2G(as->J)->hookmask);/* test byte [g->hookmask], 0x80 */
}

/* ARM64: LuaJIT b82d612fe6 src/lj_asm_arm64.h:1763-1771 */
static void asm_prof(ASMState *as, IRIns *ir)
{
  uint32_t k = emit_isk13(HOOK_PROFILE, 0);
  UNUSED(ir);
  asm_guardcc(as, CC_NE);                                   /* b.ne exitstub */
  emit_n(as, A64I_TSTw^k, RID_TMP);                         /* tst w_tmp, #0x80 */
  emit_lsptr(as, A64I_LDRB, RID_TMP, (void *)&J2G(as->J)->hookmask);
}
```

一旦 `HOOK_PROFILE` 置位，经过 `IR_PROF` 立即侧出进入 `lj_trace_exit`（`src/lj_trace.c:932-952`）[[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。`lj_trace_exit` 专门跳过 `TEXIT` 诊断事件与 `trace_hotside` 热度累加，干净退回解释器并在首条字节码撞上 `lj_vm_profhook`。Lua 绑定层 `jit_profile_callback`（`src/lib_jit.c:548-588`）则在独立协程 `L2 = lua_newthread(L)` 上运行回调，返回后调 `lj_trace_abort(G(L2))` 清理残留 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c)。

![SIGPROF 异步置位到安全点折叠采样时序](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-04.svg)

### 2.3 五大 VM 状态桶、`luaJIT_profile_dumpstack` 折叠格式与 `jit.zone`

`src/lj_obj.h:529-540` 定义了 7 个 `LJ_VMST_*` 内部态（写入 `g->vmstate` 时按位取反为负数），进入 JIT 机器码后则写入非负 Trace 编号 [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。`profile_trigger` 与 `src/jit/p.lua:61-67` 将其压缩为五桶 [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/p.lua)：

- **`N`（Compiled，`vmstate >= 0`）**：执行原生 JIT 机器码，健康网关的纯 Lua 算力主力。
- **`I`（Interpreted，`~LJ_VMST_INTERP = -1`）**：停留汇编解释器；线上超过 15%–20% 多指向 NYI、黑名单或多态 Guard 退化。
- **`C`（C code，`~LJ_VMST_C = -2`）**：运行在 Nginx 核心、PCRE2、OpenSSL 或 FFI 外部 C 库。
- **`G`（Garbage Collector，`~LJ_VMST_GC = -3`）**：三色增量标记清除；持续高于 10% 预警高分配率。
- **`J`（JIT Compiler，`~EXIT(-4)` / `~RECORD(-5)` / `~OPT(-6)` / `~ASM(-7)` 四态合并）**：稳态服务应趋近 0%–2%；长期高于 5% 指向 MCode 刷新或 Abort 重试风暴。

栈折叠由 `luaJIT_profile_dumpstack` → `lj_debug_dumpstack`（`src/lj_debug.c:587-657`）复用 `ProfileState.sb` 缓冲完成 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_debug.c)：

| 格式符 | 源码行为（`src/lj_debug.c:600-646`） | 典型输出样例 |
|---|---|---|
| `p` | 保留完整文件路径（`pathstrip = 0`） | `/usr/local/apisix/core/router.lua` |
| `f` | 优先推导函数名，失败回退 `文件:定义行` | `match_route` 或 `router.lua:42` |
| `F` | 同 `f`，对普通 Lua 函数恒定加 `模块名:` 前缀 | `router.lua:match_route` |
| `l` | `模块名:当前行`；内置快函数 `[builtin#N]`；C 函数 `@0x地址` | `router.lua:58`、`[builtin#42]`、`@0x7f1a...` |
| `Z` | 记录 `lastlen`，末尾截去尾部多余分隔符 | 配合 `;` 产出无尾分号折叠栈 |
| 负 `depth` | 从外层调用者向内层逆序遍历（`dir = -1`） | `-100` 配 `fZ;` 直接喂给 FlameGraph |

`src/jit/p.lua` 封装了 `-jp=vl`（五态下钻行热点）、`-jp=a`/`A`（源码左侧百分比注解）与 `-jp=G,out.folded`（`fZ;` + `-100` 逆序直出火焰图输入，借 `newproxy` `__gc` 退出落盘）[[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/p.lua)；搭配仅 45 行的 `src/jit/zone.lua` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/zone.lua)，在请求阶段入口压栈 `zone("auth")`、出口弹栈 `zone()`，可用 `-jp=zf` 按业务区域拆分 CPU。

![采样剖析器五大 VM 状态桶与盲区对照](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-05.svg)

### 2.4 `lj_profile` 的统计误差边界与两大结构性盲区

先核对样本置信区间（`calc/22.py`）：10 ms（100 Hz）在 80% 忙碌 Worker 采 60 s 得 4,800 样本，25% 热点标准误仅 0.625 pp（95% CI ±1.23 pp）；仅采 2 s（满载 200 样本）标准误扩至 3.06 pp（95% CI ±6.00 pp）。低载 Worker 宜拉长至 30–60 s 或短时改用 `i1`（1,000 Hz，60 s 80% 负载得 48,000 样本）。

此外存在两类结构盲区：其一，Off-CPU 完全失明——`ITIMER_PROF` 仅计进程占 CPU 时间，挂入 Cosocket `epoll_wait`、`shdict` `ngx_shmtx_t` 锁睡眠或 `ngx.sleep` 时计时器冻结；80.0 ms 请求若含 1.6 ms（2.0%）On-CPU 与 78.4 ms（98.0%）Off-CPU（62.0 ms Cosocket + 14.2 ms `shdict` 锁 + 2.2 ms DNS/文件），`jit.p` 对那 98.0% 延迟完全失明。其二，安全点偏移与 C 栈黑盒——长 C 函数或密集无 `IR_PROF` 循环累加的 `ps->samples` 会堆到离开后的首个安全点，且 C 态仅见顶层地址 `@0x...`；另启停 `f`/`l` 触发全量 `lj_trace_flushall`，波峰起止易现毛刺。

---

## 3. 进程外无侵入剖析与 Core Dump 验尸：SystemTap、eBPF、OpenResty XRay、`lj_gdbjit` 与 GDB

对运行中的 OpenResty Worker 执行常规 `perf record -F 99 -g -p <pid>`，火焰图常呈现大片 `[unknown]` 与停在 `lj_vm_call` 的断头栈。穿透这层迷雾，依靠进程外直接读取虚拟机内存结构。

### 3.1 为什么原生 `perf` 看不懂 JIT 机器码：从匿名 MCode 到 DWARF 指针链

LuaJIT 2.1 的 MCode 页由 `lj_mcode.c` 经匿名 `mmap` 动态分配，既无磁盘 ELF 符号表也默认不生成 `/tmp/perf-<pid>.map`；同时 `Makefile` 默认带 `-fomit-frame-pointer`，且解释器与 JIT 代码将 `RBP` 用作虚拟栈 `BASE` 或通用寄存器（[LJT-06](./06-dynasm-assembly-interpreter.md)、[LJT-11](./11-linear-scan-regalloc-mcode.md)），内联多层 Lua 调用的 Trace 在硬件栈上甚至没有对应 C 帧。

SystemTap、eBPF、OpenResty XRay 与 GDB 扩展的共同破局路径，是依托 `openresty/luajit2` 在 `src/Makefile:58` 默认开启的 `CCDEBUG = -g` DWARF 符号，绕过硬件帧盲区，直接沿内存指针链还原逻辑 Lua 栈再与内核 C 栈缝合 [[22]](https://github.com/openresty/stapxx/blob/master/samples/lj-lua-stacks.sxx) [[25]](https://blog.openresty.com/en/lua-cpu-flame-graph/)。对照 `openresty/stapxx` 的 `samples/lj-lua-stacks.sxx` 与 `tapset/luajit.sxx:708-762` [[22]](https://github.com/openresty/stapxx/blob/master/samples/lj-lua-stacks.sxx)：

1. **找主虚拟机 `mL`**：独立进程读 `globalL`，OpenResty Worker 沿全局符号 `ngx_cycle` → `conf_ctx` 找到 `ngx_http_lua_main_conf_t->lua`。
2. **定位全局状态 `g` 与活跃协程 `L`**：经 `mL->glref`（GC64 为 `ptr64`，非 GC64 为 `ptr32`）取得 `global_State *g`，再读 `g->cur_L` 锁定当前运行协程。
3. **按 `g->vmstate` 解析 Trace 与栈顶基址**：若 `vmstate >= 0`，索引 `G2J(g)->trace[vmstate]` 取得 `GCtrace *T`，读取 `T->startpt`（`GCproto *`）与 `T->startpc` 输出轨迹起点（如 `T:router.lua:42`）。此时 `L->base` 可能尚未写回，探针需改读 `g->jit_base` 作为栈顶基址（`vmstate == -3` 即 JIT 触发 GC 且 `jit_base != 0` 时同理；抛错瞬间则由 `openresty/luajit2` 的 `g->saved_jit_base` 兜底）。
4. **回溯虚拟栈帧并拼接 C 栈**：沿 `FRAME_LUA`/`FRAME_C`/`FRAME_VARG`/`FRAME_CONT` 标记（[LJT-07](./07-lua-c-api-stack-pcall-exceptions.md)）逐帧解析 `GCproto` 文件名与行号，在顶层接上内核捕获的 C 函数名（如 `lj_BC_IFORL`、`pcre2_jit_match` 或 `ngx_shmtx_lock`），拼出完整的 Lua + C 混合态火焰图。

### 3.2 三代进程外剖析工具链：SystemTap → eBPF → OpenResty XRay 与 `LuaJIT#1457`

- **第一代 · SystemTap（`openresty-systemtap-toolkit` 与 `stapxx`）**：章亦春据此确立了 Lua On-CPU 与 Off-CPU 火焰图标准 [[21]](https://github.com/openresty/openresty-systemtap-toolkit) [[26]](https://www.brendangregg.com/offcpuanalysis.html)。`openresty-systemtap-toolkit` 提供 `sample-bt`、`sample-bt-off-cpu`（每样本代表 1 us 阻塞）、`ngx-sample-lua-bt`、`ngx-lua-bt` 与 `fix-lua-bt`；`stapxx` 以 `samples/lj-lua-stacks.sxx` 覆盖 LuaJIT 2.1 JIT/解释器双态 [[22]](https://github.com/openresty/stapxx/blob/master/samples/lj-lua-stacks.sxx)。但 SystemTap 依赖匹配内核的 `kernel-devel`/`debuginfo` 并加载 `.ko` 模块，在容器化环境部署受限，且开源上游未同步跟进 GC64 后的全部布局演进。
- **第二代 · Linux 原生 eBPF（`offcputime` 与 `nginx-lua-ebpf-toolkit`）**：无需内核模块、由验证器护航安全。Off-CPU 阻塞可用 BCC / libbpf `offcputime` 挂接 `sched_switch` 在内核 Map 原地聚合阻塞微秒数，开销低廉 [[26]](https://www.brendangregg.com/offcpuanalysis.html)。Lua + C 混合 On-CPU 采样方面，Apache APISIX 社区孵化了 `yunwei37/nginx-lua-ebpf-toolkit` [[24]](https://github.com/yunwei37/nginx-lua-ebpf-toolkit)：在 Linux ≥ 5.13 上通过 `uprobe` 捕获 `lua_State *`，原生支持 32 位与 GC64，零重启直出混合火焰图；但受内核 eBPF 验证器指令数上限约束，Lua 栈展开深度被限定在 15 层，超深框架栈会被截断。
- **第三代 · OpenResty XRay 与官方观测 ABI 演进（`LuaJIT#1457`）**：商业引擎 OpenResty XRay 通过 `eBPF+` 与 `Stap+` 自动适配多内核版本与 GC64 偏移，覆盖 On-CPU、Off-CPU、GC 对象引用路径与协程让出图 [[25]](https://blog.openresty.com/en/lua-cpu-flame-graph/)。面向整个开源生态，2026 年 5 月 Mike Pall 提交 `LuaJIT#1457`（*VM instrumentation for third-party tools*）[[30]](https://github.com/LuaJIT/LuaJIT/issues/1457)，计划由 LuaJIT 自身导出近零开销的常量符号、极简查找表与可选机器码 `nop` 补丁点，为 `2.1.*` 提供类 ABI 契约，终结外部工具靠猜偏移与反汇编取常量的脆弱现状。

![进程内与进程外六类剖析工具能力与代价矩阵](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-06.svg)

### 3.3 `LUAJIT_USE_GDBJIT` 的 ELF 代价与离线 Core Dump 验尸术

LuaJIT 源码内置 `src/lj_gdbjit.c`（编译宏 `-DLUAJIT_USE_GDBJIT`）对接 GDB JIT API [[17]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gdbjit.c)，但源码注释与 `Makefile:136-139` 明确指出其仅适合调试 JIT 编译器自身：

1. **9 节内存 ELF64/DWARF 元数据膨胀**：每编译一条 Trace，`lj_gdbjit_addtrace`（`lj_gdbjit.c:773-795`）先在 C 栈开辟 `GDBJITobj`（64 B `ELFheader` + 9 × 64 B `ELFsectheader` + 3 × 24 B `ELFsymbol` + 4,096 B `space` = 4,808 B），填入 `.text`/`.eh_frame`/`.debug_line` 等 9 节与 `TRACE_N` 符号，再在 LuaJIT 堆上分配 `GDBJITentryobj` 拷贝。按 `calc/22.py` 核算：32 B `GDBJITentry` + 8 B `sz` + 712 B 固定头节表 + 约 320 B 负载 ≈ 1,072 B（1.05 KiB）/ Trace；`openresty/luajit2` 8,000 Trace 配额下单 Worker 占 8.18 MiB，32 Worker 达 261.7 MiB。
2. **无条件构造开销与多 VM 冲突**：即使未挂载 GDB，`gdbjit_newentry`（`lj_gdbjit.c:749-770`）照样执行 ELF 拼装、抢占全局自旋锁 `gdbjit_lock`（源于 2016 年 `LuaJIT#170` 多线程竞态修复）并调用 `__jit_debug_register_code()`；挂 GDB 时每次编译更会触发断点停顿，且多 VM 的 `TRACE_1` 符号相互覆盖。

![进程外读虚拟机状态与 GDBJIT 内存对象剖面](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-07.svg)

因此生产标准崩溃取证路线是：保留默认 `CCDEBUG = -g` DWARF 符号 + 合理配置 `worker_rlimit_core` 收集 Core Dump + 离线在 GDB 中加载 `openresty/openresty-gdb-utils` 的 `luajit21.py` [[23]](https://github.com/openresty/openresty-gdb-utils/blob/master/luajit21.py)，按六步还原死因：

```bash
gdb -q /usr/local/openresty/nginx/sbin/nginx /var/cores/core.18422
(gdb) source /opt/openresty-gdb-utils/luajit21.py
(gdb) bt                      # 1. 看原生 C 栈，区分 Nginx / FFI C 库 / LuaJIT VM
(gdb) lvmst                   # 2. 查 g->vmstate：>= 0 说明死在原生 JIT Trace #N 内
(gdb) lbt                     # 3. 还原崩溃瞬间当前请求协程的完整 Lua 调用栈
(gdb) ltracebymcode $rip      # 4. 停在匿名 MCode 页时按 RIP 反查对应 GCtrace 与源码起点
(gdb) lgcstat                 # 5. 疑为 OOM 或堆破坏时按 GCobj 类型统计存活字节
(gdb) ltracelogs              # 6. 灰度带 -DLUA_USE_TRACE_LOGS 时回放最后 64 条轨迹事件
```

其中 `openresty/luajit2` 专属的 `-DLUA_USE_TRACE_LOGS`（`openresty-luajit2/src/lj_debug.c:716-840`）[[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_debug.c) 是排查偶发 JIT 崩溃的轻量黑匣子：静态环形缓冲 `lj_trace_events[64]` 每槽仅 40 B，总计固定 2,560 B（2.50 KiB/Worker，`calc/22.py`），记录最近 64 次 `START`/`ENTER`/`EXIT` 事件，离线一条 `ltracelogs` 即可复现崩溃前最后的轨迹跳转链。

---

## 4. 全书收官的生产故障诊断决策矩阵：五大线上症候到第一条命令

前面二十一卷拆解的全部内核机制——NaN 装箱与 GC64、SipHash 与 `string.buffer`、Brent 混合表、Upvalue 逃逸、32 位字节码、DynASM 跳表、DWARF 异常展开、Hotcount 录制、SSA IR 与 Allocation Sinking、线性扫描与 MCode、NYI/Blacklist、三色增量 GC、`lj_alloc`、FFI CType/Callback、OpenResty 阶段与 Cosocket/`shdict`/PCRE2——落到深夜值班告警时，最终都归于五类外部症候。

![生产五大故障症候到全书子系统首诊决策树](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-08.svg)

下表将五类高频症候、第一条低侵入诊断命令、分流判据与全书对应卷号收口为值班首诊矩阵：

| 线上故障症候 | 第一条诊断命令（低侵入优先） | 关键分流判据 | 高发底层根因与对应全书卷号 |
|---|---|---|---|
| 1. CPU 100% / 吞吐骤降（`I`/`J` 主导） | 进程外 On-CPU 混合火焰图（eBPF / XRay / `lj-lua-stacks.sxx`）+ 单 Worker `-jp=vl`（60 s） | `I` > 15% 或 `J` > 5% | 热路径撞 NYI（`FNEW`/`pairs`/未走 `lua-resty-core`）、多态 Guard 侧出、Blacklist 退化或 MCode 配额触顶刷新（[LJT-08](./08-trace-jit-hotcount-recording.md)、[LJT-11](./11-linear-scan-regalloc-mcode.md)、[LJT-12](./12-nyis-trace-aborts-jit-tuning.md)、[LJT-20](./20-openresty-lua-resty-core-ffi.md)、[LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)） |
| 1b. CPU 100%（`C`/`G`/`N` 主导） | 同上，展开 C 栈帧与行级分配热点 | `C`/`G`/`N` 单桶 > 50% | `C` 高：PCRE2 ReDoS、路由线性扫描、FFI 热点或 HashDoS（[LJT-02](./02-gcstr-interning-hash-buffer.md)、[LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md)、[LJT-20](./20-openresty-lua-resty-core-ffi.md)、[LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)）；`G` 高：`..` 拼接风暴或未池化临时表（[LJT-02](./02-gcstr-interning-hash-buffer.md)、[LJT-03](./03-gctab-array-hash-brent.md)、[LJT-13](./13-incremental-tricolor-gc-barriers.md)） |
| 2. P99 尾延迟周期毛刺 | 并行抓 60 s On-CPU + 30 s Off-CPU 火焰图（`offcputime` / `sample-bt-off-cpu`） | 毛刺落在 On-CPU 还是 Off-CPU | On-CPU：`GCSatomic` 原子停顿与 `gcstepmul` 失配（[LJT-13](./13-incremental-tricolor-gc-barriers.md)）、MCode `flushall` 锯齿（[LJT-11](./11-linear-scan-regalloc-mcode.md)）、全量路由重建（[LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)）；Off-CPU：`shdict` 大值争抢 `shpool->mutex`（[LJT-19](./19-openresty-shdict-lrucache-locks.md)） |
| 3. RSS 缓慢爬升 / `not enough memory` | 对比 `collectgarbage("count")` 与 `/proc/<pid>/smaps`，再用 `lgcstat` + `lgcpath` | 涨在 LuaJIT 堆内还是堆外 C/mmap | 堆内：`package.loaded` 污染、`lrucache` 误用瞬态键、稀疏表扩容（[LJT-03](./03-gctab-array-hash-brent.md)、[LJT-17](./17-openresty-worker-vm-lifecycle.md)、[LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)）；堆内小却 OOM：非 GC64 2 GiB 墙或 `lj_alloc` 空段滞留（[LJT-01](./01-tvalue-nan-tagging-gc64.md)、[LJT-14](./14-lj-alloc-mmap-memory-arena.md)）；堆外：`ffi.C.malloc` 漏 `ffi.gc`、CTypeID/Callback 槽泄漏或 `shdict` slab 碎片（[LJT-15](./15-ffi-ctype-cdata-cparser.md)、[LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md)、[LJT-19](./19-openresty-shdict-lrucache-locks.md)） |
| 4. 502 / 超时 / Worker 假死 | 立即抓 30 s Off-CPU 火焰图 + 查 Nginx `error.log` 定时器与连接池日志 | 堵在同步系统调用、`epoll_wait` 还是锁 | 同步 `io.open`/`os.execute`/阻塞 C 库或 DNS 锁死单线程事件循环（[LJT-18](./18-openresty-light-threads-cosocket.md)）；Cosocket 漏 `setkeepalive`、`socket busy` 或连接池失配（[LJT-18](./18-openresty-light-threads-cosocket.md)）；`lua_max_running_timers` 饱和或内部重定向清零 `ngx.ctx`（[LJT-17](./17-openresty-worker-vm-lifecycle.md)） |
| 5. SIGSEGV / Core Dump | `gdb` 加载 `luajit21.py` 依次执行 `bt` → `lvmst` → `lbt` → `ltracebymcode $rip` → `ltracelogs` | `lvmst` 为非负 Trace 编号还是负 VM 态 | 非负 Trace 态：IR 优化/DSE 误删、下沉快照越界或 FFI 对齐/ABI 错位（[LJT-09](./09-ssa-ir-opt-fold-cse-loop.md)、[LJT-10](./10-allocation-sinking-snapshot-exit.md)、[LJT-15](./15-ffi-ctype-cdata-cparser.md)、[LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md)）；负态：Upvalue 逃逸、GC 写屏障破坏、DWARF 异常展开损坏或轻线程并发覆写 `downstream`（[LJT-04](./04-closures-upvalues-metatables-coroutines.md)、[LJT-06](./06-dynasm-assembly-interpreter.md)、[LJT-07](./07-lua-c-api-stack-pcall-exceptions.md)、[LJT-13](./13-incremental-tricolor-gc-barriers.md)、[LJT-18](./18-openresty-light-threads-cosocket.md)） |

实操守两条纪律可绕开多数弯路：其一，先判「On-CPU 还是 Off-CPU」再选工具——CPU 未满却尾延迟暴涨，直接从 Off-CPU 火焰图切入；其二，坚守「进程外零侵入定全局 → 单机灰度进程内 `jit.v` 抓 Abort → 离线复现 `jit.dump=+rs` 看 IR」的三级递进，把观测者效应关在笼子里。

---

## 5. 典型故障与公开事故：诊断器观测者效应、采样器竞态与外部探针断层

下面三起公开事故均直接发生在诊断工具与虚拟机的交互边界上，提醒团队：可观测性组件同样受限于虚拟机栈、异步信号与内存 ABI。

### 5.1 【公开事故】Tarantool / LuaJIT（#1403）：开启 `jit.dump` 遇栈溢出在 `lj_vmevent_prepare` 留空 `startpc` 触发 `SIGSEGV`

- **时间与来源**：2025 年 11 月，Tarantool 团队 Sergey Kaplun 报告于 `LuaJIT/LuaJIT#1403`，Mike Pall 于 2025-11-10 以 commit `5c647754a6` 修复 [[27]](https://github.com/LuaJIT/LuaJIT/issues/1403)。
- **现象与根因**：含深度递归的脚本正常运行时能被 `pcall` 捕获栈溢出，挂载 `jit.dump`（`luajit -jdump=i -Ohotloop=1`）却在 `lj_trace.c:372` `blacklist_pc(pt, pc=0x0)` 触发 `SIGSEGV`。修复前 `lj_vmevent_send` 直接借用业务协程 `L` 压参：`trace_start(J)` 先 `memset` 置空 `J->cur.startpc` 后即派发 `"start"` 事件，`lj_vmevent_prepare` 调 `lj_state_checkstack(L, LUA_MINSTACK)` 在已满业务栈上抛栈溢出，直接跳入 `trace_abort(J)` 并对仍为 `NULL` 的 `startpc` 打惩罚触发空指针段错误。
- **修复与启示**：commit `5c647754a6` 在 `global_State` 新增独立 `GCRef vmthref`（`vmthread(g)`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.h) [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) 隔离所有 `VMEvent` 与终结器栈；旧版 LuaJIT 上挂 `jit.dump` 或 `jit.attach` 在栈紧张场景下可能诱发观测者崩溃。

### 5.2 【公开事故】LuaJIT（#512）：`jit.profile` 采样信号撞 GC Lua 终结器致跳表失步与 `lj_debug_funcname` 崩溃

- **时间与来源**：2019 年 8 月至 12 月，生产用户报告于 `LuaJIT/LuaJIT#512`，Mike Pall 于 2019-12-08 修复 [[28]](https://github.com/LuaJIT/LuaJIT/issues/512)。
- **现象与根因**：生产大代码库启用 `jit.profile` 后随机 `SIGSEGV`，Core Dump 停在 `gc_call_finalizer` → `lj_vm_profhook` → `lj_profile_interpreter` → `luaJIT_profile_dumpstack` → `lj_debug_funcname`；最小复现给 FFI `cdata`（或 `newproxy`）挂 Lua `__gc` 并跑 `profile.start("li100", cb)`，230 万次分配后回调永久静默直至 `Ctrl+C` 吐出积压 `samples = 111`，`hookmask` 在 `128` 与 `209` 间震荡。旧代码 `profile_trigger` 未屏蔽 `HOOK_GC`，且 `gc_call_finalizer` 进出未按 `oldh & HOOK_PROFILE` 同步调用 `lj_dispatch_update`，致使 `hookmask` 与动态跳表失步。
- **修复与启示**：修复在 `src/lj_profile.c:173` 屏蔽 `HOOK_GC` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.c)，并在 `src/lj_gc.c:515,525` 终结器进出补齐 `lj_dispatch_update`；遇到重度 `ffi.gc` 业务采样器静默停摆时优先核对补丁。

### 5.3 【公开事故】OpenResty `stapxx`（#46）：GC64 切 `ptr64` 与字符串表重构令进程外 SystemTap 探针两度断层

- **时间与来源**：2019 年 6 月 `openresty/stapxx#46`（叠加 2021 年 `stapxx#52` 与 2026 年 `LuaJIT#1457`）[[29]](https://github.com/openresty/stapxx/issues/46) [[30]](https://github.com/LuaJIT/LuaJIT/issues/1457)。
- **现象与根因**：OpenResty 1.15.8.1 默认启用 GC64 后，执行 `lj-lua-stacks.sxx` 直接报 `semantic error: unable to find member 'ptr32' for struct MRef (alternatives: ptr64)`；2021 年 OpenResty 1.19.3.1 字符串表重构后，`lj-gc-objs.sxx` 再因 `unable to find member 'strmask' for struct global_State`（迁入 `g->str.mask`）失效。进程外探针零侵入的代价是硬编码内部结构体字段。
- **演进与启示**：这一结构性脆弱推动生态转向 GC64 eBPF 探针、自适应商业引擎及 2026 年 Mike Pall 发起的 `LuaJIT#1457` 官方观测 ABI [[24]](https://github.com/yunwei37/nginx-lua-ebpf-toolkit) [[30]](https://github.com/LuaJIT/LuaJIT/issues/1457)。每次升级 OpenResty 或切 GC64 后，在预发跑通一次火焰图与 GDB `lbt` 是必要发版验收项。

### 5.4 【示意】16 Worker 边缘网关混合尾延迟排障：从 `jit.p` 盲区到 Off-CPU eBPF 火焰图全链路收口

以下为按机制构造的示意场景，数字为算例，全部数值均由 `calc/22.py` 复算核验。

一套基于 `openresty/luajit2` 的 16 Worker 边缘网关稳态承载 24,000 req/s（单 Worker 1,500 req/s）。某次发布后 QPS 未跌、Worker CPU 从 28% 升至 68.0%（仍未满核），但 P99 延迟从 12.0 ms 飙至 148.0 ms。值班团队按四步法收口：

1. **步骤 1（`-jp=vl` 采 60 s 暴露 On-CPU 结构与盲区）**：在单台灰度 Worker 跑默认 10 ms（100 Hz）采样 60 s，按 68.0% 忙碌度得 4,080 样本，五态为 `N` 42%、`I` 31%、`C` 19%、`G` 5%、`J` 3%。折算单请求 On-CPU 仅 453.33 us，表明 P99 148.0 ms 中有 147.55 ms（99.7%）位于 `jit.p` 失明的 Off-CPU 等待区。
2. **步骤 2（10 s `jit.v` 清掉解释器退化，验证单修 CPU 救不了 P99）**：灰度短开 10 s `jit.v` 捕获 `[TRACE --- auth.lua:88 -- NYI: bytecode FNEW]` 与 `pairs()` 回退。将闭包上移模块顶层并改索引数组后，On-CPU 从 453.33 us 降至 195.0 us、CPU 降至 29.25%，P99 却仍停在 145.2 ms。
3. **步骤 3（eBPF `offcputime` 抓 30 s 锁定双阻塞崖）**：Off-CPU 火焰图暴露两座平顶——112.0 ms 堵在 `ngx_shmtx_lock`（每请求读 128 KiB JSON 策略，16 Worker 以 24,000 req/s 争抢 `shdict` 互斥锁，[LJT-19](./19-openresty-shdict-lrucache-locks.md)）；26.5 ms 堵在 `ngx_http_lua_socket_tcp_connect` → `epoll_wait`（审计 Cosocket 漏调 `setkeepalive` 逐次重走 TCP+TLS 握手，[LJT-18](./18-openresty-light-threads-cosocket.md)）；余下 9.05 ms 为上游 RTT（共 147.55 ms）。
4. **步骤 4（组合治理收敛）**：`shdict` 前挂 L1 `resty.lrucache` 并补 `setkeepalive(60000, 128)`。复测：On-CPU 降至 165.0 us（提速 2.75 倍），Worker CPU 降至 24.75%，Off-CPU P99 压至 9.40 ms，端到端 P99 降至 9.56 ms（降幅 15.47 倍）。

![十六 Worker 网关尾延迟四步联查与根因收敛](assets/22-jit-v-dump-profile-systemtap-ebpf/fig-09.svg)

| 诊断阶段 | 单请求 On-CPU | Worker CPU 利用率 | P99 Off-CPU 阻塞 | 端到端 P99 延迟 | 核心动作与工具 |
|---|---|---|---|---|---|
| 故障初态 | 453.33 us | 68.00% | 147.55 ms | 148.00 ms | CPU 68% 与 P99 148.0 ms 告警 |
| 步骤 1–2（仅修 On-CPU） | 195.00 us | 29.25% | ~145.00 ms | 145.20 ms | `-jp=vl` + 10 s `jit.v` 消 `FNEW`/`pairs` NYI |
| 步骤 3–4（补 Off-CPU） | 165.00 us | 24.75% | 9.40 ms | 9.56 ms | `offcputime` 揪出 `shdict` 锁与无保活建连并修复 |

---

## 6. 线上诊断与排障 Runbook

- [ ] **保留 `-g` 调试符号**：确认生产 `libluajit-5.1.so` 与 `nginx` 携带 DWARF 信息（避免误跑 `strip --strip-all`，瘦身用 `objcopy --only-keep-debug` 分离归档）。
- [ ] **升级或切 GC64 后预演剖析链**：预发跑通一次进程外火焰图与 GDB `luajit21.py` 的 `lvmst`/`lbt`，防结构体字段漂移导致现场失效（`stapxx#46`/`#52`）。
- [ ] **确认生产未编入 `LUAJIT_USE_GDBJIT`**：规避约 1.05 KiB/Trace 元数据膨胀（8,000 Trace 占 8.18 MiB/Worker）、被动注册停顿与多 VM 符号冲突。
- [ ] **预备 `-DLUA_USE_TRACE_LOGS` 灰度包**：固定 2.50 KiB/Worker 64 槽环形日志，崩溃后在 GDB 用 `ltracelogs` 回放最后 64 次轨迹事件。
- [ ] **按 On-CPU / Off-CPU 象限选首诊工具**：CPU ≥ 80% 抓 On-CPU 火焰图与 `-jp=vl`；CPU ≤ 60% 却高 P99/502 立刻切 Off-CPU 火焰图。
- [ ] **限制 `jit.v` 仅单机灰度短开**：单 Worker 挂载 `jit.v.on("/tmp/jit-v.log")` 10–30 s 抓完 Abort 与 `[TRACE flush]` 即刻 `jit.v.off()`。
- [ ] **线上不常开 `jit.dump`，规避 `+x`/`+X`**：仅离线或摘流灰度短开 `tisrm`，避开 `+x`/`+X` 在 20,000 侧出/s 下吞噬 16.0%–36.0% 单核与同步刷盘。
- [ ] **为 `jit.p` 留足采样窗并错峰启停**：默认 10 ms 采 30–60 s（≥ 3,000 样本）；留意 `f`/`l` 模式启停均触发 `lj_trace_flushall`，避免波峰全集群齐启停。
- [ ] **核对 `jit.profile` 与 Lua 终结器补丁**：重度用 `ffi.gc` 时确认 `lj_profile.c:173` 含 `HOOK_GC` 且 `lj_gc.c:515,525` 含跳表同步修复（`LuaJIT#512`）。
- [ ] **核查 eBPF 栈深截断上限**：使用 `nginx-lua-ebpf-toolkit` 时留意 15 层验证器上限，超深调用栈切 GC64 补丁版 `lj-lua-stacks.sxx` 或 XRay。
- [ ] **固化 Core Dump 六步验尸 SOP**：配齐 `worker_rlimit_core`，离线按 `bt` → `lvmst` → `lbt` → `ltracebymcode $rip` → `lgcstat` → `ltracelogs` 顺序取证。
- [ ] **将五大症候矩阵挂接告警剧本**：在监控看板为高 CPU、低 CPU 高 P99、RSS 爬升、502 阻塞、进程崩溃五类告警直链对应首诊命令。

---

## 延伸阅读

- **全书前序关联卷**：[LJT-08](./08-trace-jit-hotcount-recording.md)（Root/Side Trace 与 Stitch）、[LJT-10](./10-allocation-sinking-snapshot-exit.md)（Allocation Sinking 与 Snapshot）、[LJT-12](./12-nyis-trace-aborts-jit-tuning.md)（NYI 与 Abort 惩罚）、[LJT-18](./18-openresty-light-threads-cosocket.md) 与 [LJT-19](./19-openresty-shdict-lrucache-locks.md)（Cosocket 与 `shdict` 阻塞源）、[LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)（`openresty/luajit2` 分支增强）
- **兄弟书跨生态对照**：[Nginx 运维与开发实战（nginx-devops）](https://zyaochen.github.io/nginx-devops/)、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)、[SRE-System](https://zyaochen.github.io/sre-system/)、[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)、[Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)、[Java 源码长卷](https://zyaochen.github.io/java-source-scroll/)

---

## 参考文献

[1] Mike Pall. `src/lj_vmevent.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.h)

[2] Mike Pall. `src/lj_vmevent.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vmevent.c)

[3] Mike Pall. `src/lib_jit.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c)

[4] Mike Pall. `src/jit/v.lua` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua)

[5] Mike Pall. `src/jit/dump.lua` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua)

[6] Mike Pall. `src/lj_trace.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[7] Mike Pall. `src/lj_profile.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.h)

[8] Mike Pall. `src/lj_profile.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_profile.c)

[9] Mike Pall. `src/lj_dispatch.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)

[10] Mike Pall. `src/lj_record.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[11] Mike Pall. `src/lj_asm_x86.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[12] Mike Pall. `src/lj_asm_arm64.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)

[13] Mike Pall. `src/lj_debug.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_debug.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_debug.c)

[14] Mike Pall. `src/jit/p.lua` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/p.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/p.lua)

[15] Mike Pall. `src/jit/zone.lua` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/zone.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/zone.lua)

[16] Mike Pall. `src/lj_obj.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[17] Mike Pall. `src/lj_gdbjit.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gdbjit.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gdbjit.c)

[18] OpenResty. `openresty/luajit2 src/lj_debug.c` (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_debug.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_debug.c)

[19] OpenResty. `openresty/luajit2 src/jit/dump.lua` (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/jit/dump.lua](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/jit/dump.lua)

[20] Mike Pall. LuaJIT Profiler Documentation (2013) [https://luajit.org/ext_profiler.html](https://luajit.org/ext_profiler.html)

[21] Yichun Zhang. `openresty-systemtap-toolkit` (2023) [https://github.com/openresty/openresty-systemtap-toolkit](https://github.com/openresty/openresty-systemtap-toolkit)

[22] Yichun Zhang. `stapxx/samples/lj-lua-stacks.sxx` (2019) [https://github.com/openresty/stapxx/blob/master/samples/lj-lua-stacks.sxx](https://github.com/openresty/stapxx/blob/master/samples/lj-lua-stacks.sxx)

[23] OpenResty. `openresty-gdb-utils/luajit21.py` (2025) [https://github.com/openresty/openresty-gdb-utils/blob/master/luajit21.py](https://github.com/openresty/openresty-gdb-utils/blob/master/luajit21.py)

[24] Yusheng Zheng. `nginx-lua-ebpf-toolkit` (2022) [https://github.com/yunwei37/nginx-lua-ebpf-toolkit](https://github.com/yunwei37/nginx-lua-ebpf-toolkit)

[25] OpenResty Blog. Lua CPU Flame Graphs: Profiling LuaJIT in Production (2020) [https://blog.openresty.com/en/lua-cpu-flame-graph/](https://blog.openresty.com/en/lua-cpu-flame-graph/)

[26] Brendan Gregg. Off-CPU Analysis (2015) [https://www.brendangregg.com/offcpuanalysis.html](https://www.brendangregg.com/offcpuanalysis.html)

[27] Sergey Kaplun & Mike Pall. `LuaJIT#1403`: Stack Overflow in `lj_vmevent_prepare()` (2025) [https://github.com/LuaJIT/LuaJIT/issues/1403](https://github.com/LuaJIT/LuaJIT/issues/1403)

[28] Julien Desgats & Mike Pall. `LuaJIT#512`: Profiler Hook with Lua `cdata` Finalizers (2019) [https://github.com/LuaJIT/LuaJIT/issues/512](https://github.com/LuaJIT/LuaJIT/issues/512)

[29] OpenResty Community. `stapxx#46`: `unable to find member 'ptr32' for struct MRef` (2019) [https://github.com/openresty/stapxx/issues/46](https://github.com/openresty/stapxx/issues/46)

[30] Mike Pall. `LuaJIT#1457`: VM Instrumentation for Third-Party Tools (2026) [https://github.com/LuaJIT/LuaJIT/issues/1457](https://github.com/LuaJIT/LuaJIT/issues/1457)

---

上一篇：[LJT-21｜OpenResty 生产运行时与线上诊断｜openresty/luajit2 增强分支与云原生网关（Kong/APISIX）热路径实践](./21-openresty-luajit2-extensions-kong-apisix.md) · [目录](./README.md)
