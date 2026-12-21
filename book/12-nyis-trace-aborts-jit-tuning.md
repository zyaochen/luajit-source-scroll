# LJT-12｜Trace JIT 编译与机器码生成｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优

> Trace JIT 沿热点路径将动态 Lua 字节码编译为原生机器码，但线上服务多半折损在「录不下去」与「反复重录」。只要热路径混入未录制字节码（如内联闭包触发的 `BC_FNEW`）或不支持的标准库变体，录制器便会中止 Trace、将起始 PC 送入 64 槽环形惩罚表做指数退避，并在字节码原位写入永久黑名单；若活跃中止点超过 64 个或 `maxmcode` / `maxtrace` 预算过小，惩罚表驱逐或全池冲刷会把 Worker 锁死在「录制—中止—回退解释器」的 CPU 活锁中。本文以 LuaJIT 2.1（`b82d612fe6`）与 `openresty/luajit2`（`v2.1-20261117`）源码为准，梳理 NYI 边界、35 项 `LJ_TRERR_*` 中止码、64 槽退避拉黑与 15 项 `jit.opt` 参数硬顶约束。

## 导读 · 先给结论

从热计数器越界进入 `lj_trace_hot()` 到汇编落盘 `trace_stop()`，Trace 在任一阶段触碰未实现语义、资源上限或优化失败，均经 `lj_trace_err()` 落入 `trace_abort()` 处置链 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。对照上游 LuaJIT 2.1 与 OpenResty 源码 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h) [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c) [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h) [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)，核心结论如下：

- **2026 年上游 NYI 范围大幅收窄，核心杀伤面在闭包与半支持变体**：104 条字节码中直接抛 `LJ_TRERR_NYIBC` 的仅有 `BC_FNEW`（51）、`BC_UCLO`（50）、动态帧 `BC_VARG`（71）及大端 `BC_ITERN`（70）；`next()`/`pairs()` 借 `BC_ISNEXT`（72）+ `BC_ITERN` 已移出 NYI [[22]](https://blog.cloudflare.com/luajit-hacking-getting-next-out-of-the-nyi-list/)。233 个上游标库函数中 117 个有 `LJLIB_REC`、8 个为 `LJLIB_LUA`，合计 125/233（53.6%）可 JIT 编译；`openresty/luajit2` 另增 6 项 `LJLIB_REC`（`table.{clone,isarray,nkeys,isempty}` 与 `thread.{exdata,exdata2}`），总录制器达 123 个 [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c)。
- **快函数/C 函数 NYI 走 `recff_nyi()` 拼接分流，字节码 NYI 直接中止**：`recff_nyiu` 与 `recff_c` 归一到 `recff_nyi()`——已录 IR 数不低于 `minstitch + REF_BASE` 且满足 Lua 帧、非 `*M` 变参与非特殊内置函数条件时，由 `recff_stitch()` 插入 `lj_cont_stitch` 做 Trace Stitching，过短则抛 `LJ_TRERR_TRACEUV` [[30]](https://github.com/LuaJIT/LuaJIT/issues/13)；`BC_FNEW`/`BC_UCLO` 则直接抛 `LJ_TRERR_NYIBC`。
- **35 项 `LJ_TRERR_*` 分属 7 大类，仅 3 项具自动自愈路径**：`lj_traceerr.h` 覆盖录制（8）、循环（3）、调用返回（6）、索引（4）、FFI（3）、优化（3）与汇编（8）。仅 `MCODELM`（换块重汇编）、`RETRY`（置 `hotcount=1` 立即重录）与 `DOWNREC`（改从 `RET` 录下递归）可自愈；`TYPEINS`/`GFAIL` 在 `instunroll`（4）预算内回滚展开自救 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c)。
- **64 槽 `HotPenalty` 按 2 倍加 4 位抖动退避，第 11 次中止原位拉黑且 `jit.flush()` 无法解锁**：`penalty_pc()` 维护 1 KiB 环形表（16 B × 64 槽），从 `PENALTY_MIN = 72` 按 `(val << 1) + rand(0..15)` 增长，固定在第 11 次中止越过 `PENALTY_MAX = 60,000`（循环累计 36,894–44,487 趟，均值 40,684.2），由 `blacklist_pc()` 原位改写为 `BC_I*` [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)。活跃中止 PC 超 64 个会互相驱逐陷入风暴；`jit.flush()` 不还原 `BC_I*`，唯一解锁路径是 `jit.on(func, true)` 调 `lj_trace_reenableproto()` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c) [[26]](https://github.com/LuaJIT/LuaJIT/issues/232)。
- **15 项 `jit.opt` 参数缺上界钳位，调优必守三大架构硬顶**：`lib_jit.c` 仅钳位 `sizemcode` 并随 `hotloop` 重刷热计数 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c)。生产中 `maxirconst > 32768` 无符号下溢令全量 Trace 报 `TRACEOV` [[28]](https://github.com/LuaJIT/LuaJIT/issues/1540)，`maxrecord > 32766` 击穿 16 位 `IRRef1` 崩溃 [[29]](https://github.com/LuaJIT/LuaJIT/issues/1557)，x86-64 下 `maxsnap > 511` 仍被共享出口桩（32 × 16 = 512）拦截报 `SNAPOV` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)。

![NYI触发中止到永久拉黑与参数调优的全链路闭环](assets/12-nyis-trace-aborts-jit-tuning/fig-01.svg)

| 小节 | 核心议题 | 关键源码 | 配图 |
|---|---|---|---|
| 1. NYI 全景与拼接分流 | 104 字节码与 233 标库矩阵、`recff_nyi`/`recff_stitch`、FFI 中止 | `lj_record.c`、`lj_ffrecord.c`、`lj_crecord.c` | `fig-02`、`fig-03` |
| 2. 35 项中止枚举全谱 | 7 类 35 项 `LJ_TRERR_*`、3 种自愈例外、`LJ_TRLINK_INTERP` | `lj_traceerr.h`、`lj_trace.c`、`lj_opt_loop.c` | `fig-04` |
| 3. 退避、风暴与拉黑 | 64 槽 `HotPenalty`、驱逐活锁、原位拉黑、`jit.flush` 不解锁 | `lj_jit.h`、`lj_trace.c`、`lj_bc.h`、`lj_dispatch.c` | `fig-05`、`fig-06` |
| 4. 参数预算与硬顶决策 | 15 项 `jit.opt`、三大硬顶、三套生产基线与 `-jv` 决策树 | `lib_jit.c`、`lj_snap.c`、`lj_mcode.c`、`lj_def.h` | `fig-07`、`fig-08` |
| 5. 事故复盘与网关算例 | Kong `BC_FNEW`、`#1545`、`#1540/#1557` + 80 PC 网关算例 | Kong Blog、`LuaJIT#1545`、`#1540`、`#1557` | `fig-09` |
| 6. 生产排障 Runbook | 12 条 `-jv`/`-jdump` 采集、NYI 清理、解锁与硬顶校验清单 | `jit/v.lua`、`jit/dump.lua`、`jit.opt.start` | 12 条检查项 |

---

## 1. NYI 全景盘点与 Trace Stitching 分流：哪些操作会打断录制

排查 LuaJIT 性能退化时，工程界常沿用 2.0 时代的旧清单，把 `pairs()`、`next()`、`table.concat()` 一概视为禁区。核对 2.1（`b82d612fe6`）源码，大部分早期空白已由专用字节码与快函数录制器补齐，真正残留的杀伤面集中在闭包构造与标库半支持变体。

### 1.1 104 条字节码中的硬性 `NYIBC` 清单与 `BC_ITERN` 演进

LuaJIT 2.1 共定义 104 条字节码（索引 0–103）。在 `lj_record_ins()`（`src/lj_record.c`）中，仅有四条字节码会直接抛出 `LJ_TRERR_NYIBC`（`-jv` 打印 `NYI: bytecode <编号>`）：

| 字节码 | 编号 | 常见 Lua 触发写法 | 源码中止原因 | 工程替代方案 |
|---|---|---|---|---|
| `BC_FNEW` | 51 | 热循环内 `function(...) ... end`、高阶函数内联回调 | 需分配 `GCfuncL` 并绑定动态 Upvalue 链（`lj_record.c:2764`） | 提至模块顶层 `local` 函数；带状态回调改传上下文表 |
| `BC_UCLO` | 50 | 退出含被捕获局部变量的块或 `goto` 离开作用域 | 需遍历开放 Upvalue 链表搬迁至堆闭环，未实现录制 | 避免在热循环内声明被闭包捕获的局部变量 |
| `BC_VARG` | 71 | 变参函数在动态帧中读取 `...` | 仅当内联调用帧参数个数静态已知时展开，否则跳 `nyivarg:`（`:2078`） | 热路径固定参数签名，或用预分配表传可选参数 |
| `BC_ITERN` | 70 | 大端平台（`LJ_BE`）的 `for k, v in pairs(t)` | 小端已完整实现 `rec_itern()`，仅 `LJ_BE` 抛 `NYIBC`（`:685`） | 主流 x86-64 / ARM64 服务器无此限制 |

`pairs()` 与 `next()` 自 2015 年引入 `BC_ISNEXT`（72）与 `BC_ITERN`（70）后已彻底移出 NYI [[22]](https://blog.cloudflare.com/luajit-hacking-getting-next-out-of-the-nyi-list/)：前端对 `for k, v in pairs(t)` 发射 `BC_ISNEXT`，运行时验证原生 `next` 且初键为 `nil` 后，原位将 `BC_ITERC`（69）特化为 `BC_ITERN`；随后 `rec_isnext()`（`lj_record.c:729`）与 `rec_itern()`（`:677`）把数组与哈希段遍历直接内联为 `IR_ITERL` 机器码循环。唯有绕过该语法糖（如手工写 `local k = next(t, k)` 或元表覆盖 `__pairs`）才会退回慢路径。

### 1.2 233 个上游标准库函数的 JIT 支持矩阵与 OpenResty 扩展

清点上游 LuaJIT 2.1（`b82d612fe6`）全部 11 个标准库文件 `src/lib_*.c`，共导出 233 个函数：117 个具备 `LJLIB_REC` 录制器、8 个为纯 Lua/内置字节码（`LJLIB_LUA`，穿透内联）、6 个为无录制器汇编快函数（`ASM_NO_REC`）、102 个为传统 C 函数（`CF_NO_REC`），合计 125/233（53.6%）可直接 JIT 编译；`openresty/luajit2` 另增 6 项 `LJLIB_REC`——`table.clone`/`isarray`/`nkeys`/`isempty` [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c) 与 `thread.exdata`/`exdata2`，总录制器达 123 个。

| 模块 | 总数 | `REC` | `LUA` | `ASM_NO` | `CF_NO` | 核心已支持函数 | 高频 NYI / 半支持变体陷阱 |
|---|---|---|---|---|---|---|---|
| `lib_bit.c` | 12 | 12 | 0 | 0 | 0 | 全部 `bit.*`（100%） | 无 |
| `lib_buffer.c` | 19 | 16 | 0 | 0 | 3 | `string.buffer` `new`/`put`/`get`/`reset` | 序列化高级变体 |
| `lib_ffi.c` | 40 | 30 | 0 | 0 | 10 | `ffi.new`/`cast`/`copy`/`fill`/`string`/`istype` | `ffi.cdef`/`load`/`metatype`、`ffi.typeof` 传字符串 |
| `lib_math.c` | 28 | 22 | 2 | 3 | 1 | `abs`/`floor`/`ceil`/`sqrt`/`sin`/`cos`/`min`/`max`/`random` | `math.randomseed`、`math.frexp` |
| `lib_base.c` | 37 | 19 | 0 | 3 | 15 | `type`/`tonumber`/`tostring`/`assert`/`rawget`/`rawset`/`select`/`pcall` | `load`/`print`/`collectgarbage`/`setfenv`；`pcall` 真抛异常 |
| `lib_string.c` | 15 | 9 | 1 | 0 | 5 | `byte`/`char`/`sub`/`len`/`lower`/`upper`/`rep`/`reverse`/`find`（plain） | `gsub`/`gmatch`/`match`、`find` 模式匹配、`format` 的 `%p` 与 `%s` 非字符串参 |
| `lib_table.c` | 12 | 4 | 5 | 0 | 3 | `insert`（2 参尾插）、`remove`（`LJLIB_LUA` 全变体）、`concat`/`new`/`clear`/`move` | `table.insert(t, pos, v)` 3 参中间插、`table.maxn` |
| `lib_io.c` | 20 | 4 | 0 | 0 | 16 | 4 个基础文件操作 | `io.open`/`read`/`lines` 等绝大部分 I/O |
| `lib_debug.c` | 18 | 1 | 0 | 0 | 17 | `debug.getmetatable` | `getinfo`/`traceback`/`sethook`/`setupvalue` |
| `lib_os.c` | 11 | 0 | 0 | 0 | 11 | 无 | 全部 `os.time`/`date`/`clock`/`getenv` |
| `lib_jit.c` | 21 | 0 | 0 | 0 | 21 | 无 | 全部 `jit.*` 引擎控制与反射接口 |

![2026年LuaJIT标准库与字节码JIT支持矩阵](assets/12-nyis-trace-aborts-jit-tuning/fig-02.svg)

半支持变体（Partial NYI）更具隐蔽性——具备 `LJLIB_REC` 的高频函数在特定入参下仍会退入 `recff_nyiu()`：

1. **`string.find(s, pat, init, plain)`**：仅当 `plain` 为真或不含 Lua 魔法字符与捕获组时内联录制；传入 `%d`/`^`/`()` 立刻回落。OpenResty 热路径应统一改用 FFI 驱动的 `ngx.re.find(..., 'jo')`。
2. **`table.insert` 与 `table.remove`**：`table.insert` 仅录制两参数尾插，三参数中间插即退回 `recff_nyiu()`（高频尾插写成 `n = n + 1; t[n] = v` 可顺带消除快函数分发）；`table.remove` 实为 `LJLIB_LUA` 内置字节码，尾删与指定位置删均可直接录制。
3. **`string.format(fmt, ...)`**：`recff_format()` 对格式串发 `IR_EQ` 按值特化（运行期频繁变化的动态格式串会触发 Guard 侧退而非 `recff_nyiu()`），并支持 `%d`/`%u`/`%x`/`%f`/`%a`/`%s`/`%q`/`%c`/`%%` 等绝大多数说明符；真正退回 `recff_nyiu()` 的是 `%p`（`STRFMT_PTR`）以及 `%s`/`%q` 传入非字符串参数（`!tref_isstr`，含 `__tostring` 与 `string.buffer`）。
4. **`pcall()` 与 `xpcall()`**：2.1 仅录制无异常路径；一旦录制期真抛 Lua 异常即触发 `LJ_TRERR_RECERR`，热循环切忌用异常充当控制流。

### 1.3 `recff_nyi()` 与 `recff_stitch()` 的四路分流决策树

LuaJIT 2.1 通过 Trace Stitching（轨迹拼接）避免单次 C 函数或 NYI 快函数废掉整条热循环：`src/lj_ffrecord.c:162-195` 将 `recff_nyiu` 与 `recff_c` 两个宏统一映射至 `recff_nyi()` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)：

```c
/* LuaJIT/src/lj_ffrecord.c:162-195 (b82d612fe6) */
static void LJ_FASTCALL recff_nyi(jit_State *J, RecordFFData *rd)
{
  if (J->cur.nins < (IRRef)J->param[JIT_P_minstitch] + REF_BASE) {
    lj_trace_err_info(J, LJ_TRERR_TRACEUV);
  } else {
    if (J->framedepth && frame_islua(J->L->base-1)) {
      BCOp op = bc_op(*frame_pc(J->L->base-1));
      if (!(op == BC_CALLM || op == BC_CALLMT ||
            op == BC_RETM || op == BC_TSETM)) {
        switch (J->fn->c.ffid) {
        case FF_error:
        case FF_debug_sethook:
        case FF_jit_flush:
          break;
        default:
          recff_stitch(J);
          rd->nres = -1;
          return;
        }
      }
    }
    lj_record_stop(J, LJ_TRLINK_RETURN, 0);
    rd->nres = -1;
  }
}
```

四道关卡依次判定：首先比对已录 IR 数 `J->cur.nins - REF_BASE` 与 `minstitch`（上游 0、OpenResty 3、APISIX 2 [[25]](https://github.com/apache/apisix/blob/master/apisix/init.lua)），不足则抛 `LJ_TRERR_TRACEUV` 阻止无益碎片 Trace；其次要求处于嵌套 Lua 调用帧；再次排除返回后紧接变参多重指令（`BC_CALLM`/`BC_CALLMT`/`BC_RETM`/`BC_TSETM`）；最后拦截 `error`/`debug.sethook`/`jit.flush` 三个破坏栈或缓存的内置函数。不满足后三项者走 `LJ_TRLINK_RETURN` 保留前段并回退解释器。

通过全部关卡时，`recff_stitch()`（`lj_ffrecord.c:110-159`）把函数与参数在 IR 槽及 Lua 栈上移 `2 + LJ_FR2` 槽、写入 `lj_cont_stitch` 续体与前段 Trace 号后以 `LJ_TRLINK_STITCH` 结束录制。C 函数返回执行到续体桩时，调 `lj_trace_stitch()`（`lj_trace.c:819-829`）录后段并回填 `T->link`；若后段中止，`trace_abort()` 将前段 `T->link` 设为自指（`link = traceno`）拉黑该拼接点。

![命中NYI或C函数时的拼接与回退分流决策树](assets/12-nyis-trace-aborts-jit-tuning/fig-03.svg)

Mike Pall 在 `LuaJIT#13` 中明确划清边界 [[30]](https://github.com/LuaJIT/LuaJIT/issues/13)：拼接切开了两条独立 Trace，无法消除 C ABI 帧切换与快照恢复成本，且隔断跨调用 LICM 与 Allocation Sinking；高频内核接口仍需经 FFI 实现零边界内联。

### 1.4 FFI CData 路径上的五类专属中止

`src/lj_crecord.c` [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c) 定义了五类 FFI 专属中止出口：

- **`LJ_TRERR_NYIFFU`（`lj_crecord.c:1763`）**：`ffi.typeof()` 传入字符串声明而非已缓存 `ctype`/`cdata`，必须在模块加载期缓存至 `upvalue`。
- **`LJ_TRERR_BLACKL`（`:1287`）**：目标 C 函数曾通过 FFI Callback 重入 Lua，被永久标记回调黑名单，禁止 Trace 直接调用。
- **`LJ_TRERR_NYICALL`（`:1158-1293,1692`）**：C 函数按值传/返聚合结构体、变参非常规类型或参数超平台录制上限。
- **`LJ_TRERR_NYICONV`（`:556-1097`）**：VLA/VLS 或大体积聚合类型的初始化与隐式转换。
- **`LJ_TRERR_NOCACHE`（`:1671`）**：`ffi.C` 符号冷启动首次未命中缓存，回填后下一轮即可正常录制。

---

## 2. 35 种 Trace 中止枚举全谱：按编译阶段、重试语义与惩罚后果拆解

只看到 `-jv` 输出 `abort` 还不够，线上排查必须第一时间分清该枚举是「自动自愈」「进 64 槽退避拉黑」「Side Trace 转解释器桩」，还是「立刻触发全池 `flushall`」。

### 2.1 `lj_traceerr.h` 七大类 35 项 `TREDEF` 完整对照

`src/lj_traceerr.h:8-56` 共定义 35 项 `TREDEF` 枚举（8 + 3 + 6 + 4 + 3 + 3 + 8 = 35）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h)。早期文章常提的 `NYIFF` 与 `NYICF` 在 2.1 中已移除，统一经 `recff_nyi()` 转为 Stitching 或 `TRACEUV`。七大类全部 35 项枚举对照如下：

| 分组（项数） | 全部 `LJ_TRERR_*` 枚举 | 触发条件与源码锚点 | 重试与惩罚后果 |
|---|---|---|---|
| 录制（8） | `RECERR`、`TRACEUV`、`TRACEOV`、`STACKOV`、`SNAPOV`、`BLACKL`、`RETRY`、`NYIBC` | 异常/hook、`nins < minstitch+REF_BASE`、超 `maxrecord`/`maxirconst`、`LJ_MAX_JSLOTS=250`、超 `maxsnap`/x86-64 512 出口、回调黑名单、`BC_FNEW`/`BC_UCLO`/`BC_VARG` [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c) | 仅 `RETRY` 置 `hotcount=1` 立即重录；其余根 Trace 进 `penalty_pc()` |
| 循环（3） | `LLEAVE`、`LINNER`、`LUNROLL` | 根循环提前退出（`lj_record.c:638,995`）、撞未编内层循环（`:648,666`）、超 `loopunroll=15`（`:651,657,895`） | 进 `penalty_pc()` 并记 `reason` 让位内层先编 |
| 调用返回（6） | `BADTYPE`、`CJITOFF`、`CUNROLL`、`DOWNREC`、`NYIFFU`、`NYIRETL` | 参型错、命中 `PROTO_NOJIT`、递归超 `callunroll=3`（`:1899`）、下递归（`:914`）、快函数变体不支持、返更低/C 帧（`:883-1066`） | 仅 `DOWNREC` 调 `trace_downrec()` 从 `RET` 起录；其余常规惩罚 |
| 索引（4） | `STORENN`、`NOMM`、`IDXLOOP`、`NYITMIX` | 写 `nil`/`NaN` 键、缺元方法、元表链超 `LJ_MAX_IDXCHAIN=100`、稀疏/稠密混合写（`:1481`） | 常规惩罚 |
| FFI（3） | `NOCACHE`、`NYICONV`、`NYICALL` | `ffi.C` 符号首次解析、VLA/聚合转换、按值聚合/超限 C 调用 | `NOCACHE` 仅冷启动一次；其余常规惩罚 |
| 优化（3） | `GFAIL`、`PHIOV`、`TYPEINS` | 恒假 Guard、循环 `PHI` 超 `LJ_MAX_PHI=64`（`lj_opt_loop.c:167,339,368`）、槽类型翻转（`:352`） | `TYPEINS`/`GFAIL` 扣 `instunroll=4` 展开自救；耗尽才惩罚 |
| 汇编（8） | `MCODEAL`、`MCODEOV`、`MCODELM`、`SPILLOV`、`BADRA`、`NYIIR`、`NYIPHI`、`NYICOAL` | 破 `maxmcode`/`mmap` 败（`lj_mcode.c:345,465`）、超 `sizemcode`（`:463`）、换新块（`:467`）、溢栈超 256 槽、分配/合并过复杂 [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c) | `MCODELM` 静默重试汇编；`MCODEAL` 触发 `flushall`；其余常规惩罚 |

![35种Trace中止枚举按编译阶段与后果七类对照](assets/12-nyis-trace-aborts-jit-tuning/fig-04.svg)

### 2.2 `trace_abort()` 处置状态机：三类可自愈例外与优化回滚

任意阶段调用 `lj_trace_err()` 后跳出 `lj_vm_cpcall()` 进入 `trace_abort()`（`src/lj_trace.c:590-669` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)）：

```c
/* LuaJIT/src/lj_trace.c:602-668 (b82d612fe6, 核心分支节选) */
  if (tvisnumber(L->top-1))
    e = (TraceError)numberVint(L->top-1);
  if (e == LJ_TRERR_MCODELM) {
    L->top--;
    J->state = LJ_TRACE_ASM;
    return 1;  /* Retry ASM with new MCode area. */
  }
  if (J->parent == 0 && !bc_isret(bc_op(J->cur.startins))) {
    if (J->exitno == 0) {
      BCIns *startpc = mref(J->cur.startpc, BCIns);
      if (e == LJ_TRERR_RETRY)
        hotcount_set(J2GG(J), startpc+1, 1);
      else
        penalty_pc(J, &gcref(J->cur.startpt)->pt, startpc, e);
    } else {
      traceref(J, J->exitno)->link = J->exitno;  /* Self-link is blacklisted. */
    }
  }
  ... /* 派发 TRACE abort vmevent 并回收 traceno */
  L->top--;
  if (e == LJ_TRERR_DOWNREC) {
    return trace_downrec(J);
  } else if (e == LJ_TRERR_MCODEAL) {
    if (!J->mcarea) {
      J->flags &= ~JIT_F_ON;
      lj_dispatch_update(J2G(J), 0);
    }
    lj_trace_flushall(L);
  }
  return 0;
```

核心分流决定四种迥异的线上表现：

1. **`MCODELM` 静默切块**：当前 64 KiB MCode 块余量不足时，`lj_mcode_limiterr()` 确认未超 `maxmcode` 后申请新块并抛 `MCODELM`；`trace_abort()` 返回 1 重入 `LJ_TRACE_ASM`，不发 `abort` 事件。
2. **`MCODEAL` 全池清盘**：触顶 `maxmcode` 或 `mmap` 失败即执行 `lj_trace_flushall(L)` 清空所有已编 Trace；若首块就失败（`!J->mcarea`，如 SELinux `execmem` 拦截或 macOS Hardened Runtime 缺权），直接清 `JIT_F_ON` 永久关停进程 JIT。
3. **`TYPEINS`/`GFAIL` 展开自救**：`lj_opt_loop()`（`lj_opt_loop.c:431-436` [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c)）扣减 `instunroll`（默认 4）切回 `LJ_TRACE_RECORD` 多录一趟，使首趟 `nil` 初始化或交替布尔标志得以收敛；连展 4 趟仍不稳才真正中止。
4. **`LINNER` 与 OpenResty 内层展开阈值**：外层撞上未编内层循环先退让；`openresty/luajit2` 在 `src/lj_record.c` 中把根 Trace 内联展开内层循环的 IR 阈值从上游 24 提至 100 [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c)，显著减少中等嵌套循环中止。

### 2.3 Root Trace 惩罚与 Side Trace 退化分叉：`maxside`、`tryside` 与 `LJ_TRLINK_INTERP`

Side Trace（`J->parent != 0`）不进 64 槽惩罚表也不改写字节码，而是由 `SnapShot.count` 与 `lj_record_setup()` 双门限截断（`src/lj_record.c:2919-2928` [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)）：

```c
/* LuaJIT/src/lj_record.c:2919-2928 (b82d612fe6) */
  sidecheck:
    if ((traceref(J, J->cur.root)->nchild >= J->param[JIT_P_maxside] ||
         T->snap[J->exitno].count >= J->param[JIT_P_hotexit] +
                                     J->param[JIT_P_tryside])) {
      if (bc_op(*J->pc) == BC_JLOOP) {
        BCIns startins = traceref(J, bc_d(*J->pc))->startins;
        if (bc_op(startins) == BC_ITERN)
          rec_itern(J, bc_a(startins), bc_b(startins));
      }
      lj_record_stop(J, LJ_TRLINK_INTERP, 0);
    }
```

父 Guard 侧退达 `hotexit`（10）次发起首录，失败最多再试 `tryside`（4）次；一旦累计达到 $`10 + 4 = 14`$ 次，或根 Trace 子数 `root->nchild >= maxside`（100），编译器直接生成 `LJ_TRLINK_INTERP` 解释器回退桩并将 `snap->count` 锁为 `SNAPCOUNT_DONE`（255）。在 `-jv` 中表现为 `TRACE 128 stop -> interpreter` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua)：此后零报错、零重试，却把该分支每笔请求静默导回解释器，是多态路由最隐蔽的失血点。

---

## 3. 64 槽 HotPenalty 指数退避、驱逐风暴与字节码原位拉黑

64 槽惩罚表与字节码原位拉黑总共不到 60 行 C 代码，却直接决定含 NYI 的热路径是局部安静退场、陷入烧干 CPU 的中止风暴，还是沦为 `jit.flush()` 也解不开的永久黑名单。

### 3.1 `HotPenalty` 1 KiB 环形表与 `penalty_pc()` 精确退避算术

`jit_State` 内嵌一张 64 槽定长环形表（`src/lj_jit.h:303-312,485-486` [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)）：

```c
/* LuaJIT/src/lj_jit.h:303-312 (b82d612fe6) */
typedef struct HotPenalty {
  MRef pc;          /* Starting bytecode PC. */
  uint16_t val;     /* Penalty value, i.e. hotcount start. */
  uint16_t reason;  /* Abort reason (really TraceErr). */
} HotPenalty;

#define PENALTY_SLOTS    64      /* Penalty cache slot. Must be a power of 2. */
#define PENALTY_MIN      (36*2)  /* Minimum penalty value. */
#define PENALTY_MAX      60000   /* Maximum penalty value. */
#define PENALTY_RNDBITS  4       /* # of random bits to add to penalty value. */
```

GC64 下单槽 16 B，整表恰好 $`16 \times 64 = 1{,}024`$ B（1 KiB）。根 Trace 中止进入 `penalty_pc()`（`src/lj_trace.c:397-419`）后：未命中旧槽则覆写环形游标 `J->penaltyslot`（游标前移 `(slot + 1) & 63`），写入初值 $`v_1 = 72`$；命中旧槽则翻倍叠加 4 位伪随机抖动：

$$v_{k+1} = 2 v_k + r_k, \qquad r_k \in \{0, 1, \dots, 15\}$$

4 位随机抖动用于打破固定周期分支共振；`openresty/luajit2` 专门将 `J->prng` 与用户 `math.random` 隔离 [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)，防止 `math.randomseed()` 锁死抖动。一旦 $`v_{k+1} > 60{,}000`$，当场调用 `blacklist_pc(pt, pc)` 拉黑。

循环每趟扣 `HOTCOUNT_LOOP = 2`、调用扣 `HOTCOUNT_CALL = 1` 且借位小于 0 触发，写入 $`v_k`$ 后距下次触发精确相隔 $`\lfloor v_k / \Delta \rfloor + 1`$ 趟。加上首次触发的 `HOTLOOP = 56` 趟（调用 112 次），经 `calc/12.py` 精确递推与 10,000 次蒙特卡洛复算核验：

| 抖动场景（$`r_k`$） | 拉黑中止序号 | 末次写入值 $`v_{10}`$ | 溢出值 $`v_{11}`$ | 循环拉黑总迭代 | 调用拉黑总次数 |
|---|---|---|---|---|---|
| 最小边界（恒取 +0） | 第 11 次中止 | 36,864 | 73,728 | 36,894 趟 | 73,778 次 |
| 中位偏低（恒取 +7） | 第 11 次中止 | 40,441 | 80,889 | 40,435 趟 | 80,869 次 |
| 中位偏高（恒取 +8） | 第 11 次中止 | 40,952 | 81,912 | 40,946 趟 | 81,882 次 |
| 最大边界（恒取 +15） | 第 11 次中止 | 44,529 | 89,073 | 44,487 趟 | 88,973 次 |
| 10,000 次蒙特卡洛（循环） | 100% 第 11 次 | — | — | 中位 40,653 / 均值 40,684.2 | — |

无论抖动取 0（`[72, 144, ..., 36864]`）还是取 15（`[72, 159, ..., 44529]`），均严格在第 11 次中止越过 60,000 触发拉黑。2026 年 11 月 `LuaJIT#1545` 实测 `table.foreach()` 在第 42,496 趟崩溃 [[27]](https://github.com/LuaJIT/LuaJIT/issues/1545)，恰好落在 `[36,894, 44,487]` 区间内。

### 3.2 突破 64 槽的环形驱逐活锁（Abort Storm）

`HotPenalty` 纯 FIFO 轮询覆写埋下硬临界点：一旦同一窗口内活跃中止 PC 数 $`N_{\text{abort}} > 64`$，先入表的 PC 未熬过 10 轮指数退避便被第 65 个中止 PC 抹掉槽位，下次触发只能重新写入 `PENALTY_MIN = 72`（仅隔 37 趟循环再次触发），永远爬不到 60,000 的拉黑门槛。

![64槽HotPenalty环形退避轨迹与驱逐风暴](assets/12-nyis-trace-aborts-jit-tuning/fig-05.svg)

进程由此陷入 Trace Abort Storm：热路径既退回解释器慢跑，又每隔几十趟切入 `LJ_TRACE_START` → `LJ_TRACE_RECORD` → `trace_abort()` 空烧大量编译 CPU，吞吐反而低于直接 `jit.off()`。

### 3.3 `blacklist_pc()` 字节码原位改写与 `BC_ITERN` 特化降级

`src/lj_bc.h:228-235` 通过静态相邻断言将四类热点字节码排成「原版 / `+1` 解释器黑名单版 `BC_I*` / `+2` JIT 入口版 `BC_J*`」三联体 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)，使 `blacklist_pc()` 零分支完成原位拉黑（`src/lj_trace.c:380-394`）：

```c
/* LuaJIT/src/lj_trace.c:380-394 (b82d612fe6) */
static void blacklist_pc(GCproto *pt, BCIns *pc)
{
  if (bc_op(*pc) == BC_ITERN) {
    BCIns *isnext = pc+1+bc_j(pc[1]);
    if (bc_op(*isnext) == BC_ISNEXT) {
      setbc_op(isnext, BC_JMP);
      setbc_op(pc, BC_ITERC);
    } else {  /* Cannot despecialize table.foreach() loop. */
      pt->flags |= PROTO_NOJIT;  /* Disable JIT for the builtin. */
    }
  } else {
    setbc_op(pc, (int)bc_op(*pc)+(int)BC_ILOOP-(int)BC_LOOP);
    pt->flags |= PROTO_ILOOP;
  }
}
```

普通循环与函数头直接加 1 改写为 `BC_IFORL`/`BC_IITERL`/`BC_ILOOP`/`BC_IFUNCF` 并置 `PROTO_ILOOP`，解释器从此跳过 `hotcount` 递减；`BC_ITERN` 则逆查 `isnext = pc + 1 + bc_j(pc[1])`，确认 `BC_ISNEXT` 后退化为 `BC_JMP` + `BC_ITERC`，否则（如内置 `table.foreach()`）置 `PROTO_NOJIT` 防破坏字节码。

### 3.4 为什么 `jit.flush()` 无法解除黑名单：唯一解锁路径

核对 `lj_trace_flushall()`（`src/lj_trace.c:276-303`）与 `setptmode()`（`src/lj_dispatch.c:225-235` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)）：

- **`jit.flush()` 绝不还原 `BC_I*`**：`lj_trace_flushall()` 仅反补丁已编 `BC_J*`、清空 `J->penalty` 并释放 MCode 块，绝不扫描还原原型内已改写的 `BC_I*` 指令。
- **`lj_trace_reenableproto()` 仅由 `jit.on(func, true)` 触发**：全仓只有 `lj_dispatch.c:229` 的 `setptmode()` 在 `LUAJIT_MODE_ON` 作用于函数原型时调用 `lj_trace_reenableproto()`（`lj_trace.c:187-201`）还原 `BC_I*`；Lua 层须显式执行 `jit.on(func, true)` 递归解锁全部子原型 [[21]](https://luajit.org/ext_jit.html)。

![字节码原位拉黑状态转换与jit.on唯一解锁路径](assets/12-nyis-trace-aborts-jit-tuning/fig-06.svg)

Snabb 作者在 `LuaJIT#232` 中指出双重盲区 [[26]](https://github.com/LuaJIT/LuaJIT/issues/232)：`blacklist_pc()` 不发任何 `vmevent`（`-jv` 在 10 次 `abort` 后骤然安静易被误认自愈），且 `jit.flush()` 无法解黑。对注定无法编译的管理面冷函数应主动调用 `jit.off(cold_fn, true)` 隔离免污染 64 槽表；冷启动期误拉黑的热函数则在初始化后用 `jit.on(entry_fn, true)` 解锁。

---

## 4. 15 项 `jit.opt` 参数预算、三大架构硬顶与生产调优决策

清除热路径 NYI 后，决定多插件服务能否稳态驻留机器码的关键是 `jit.opt.start(...)` 的 15 项参数。上游默认值偏向小型独立脚本，而盲目放大参数又会撞破底层位宽硬顶。

### 4.1 `JIT_PARAMDEF` 15 项参数全表与 `lib_jit.c` 缺失钳位校验

全部 15 项参数定义于 `src/lj_jit.h:108-129` 与 `running.html` [[20]](https://luajit.org/running.html)：

| 分组 | 参数名 | 上游默认 | 作用与触发中止码 | 硬顶与生效约束 |
|---|---|---|---|---|
| 容量（6） | `maxtrace` | 1,000 | 全局缓存最大 Trace 槽数；耗尽 `flushall` | `trace_findfree()` 将 `lim = maxtrace + 1` 硬钳 `[2, 65535]`（有效 Trace 号 1..65,534） |
| 容量 | `maxrecord` | 4,000 | 单 Trace 最大录制 IR 数；越界 `TRACEOV` | 16 位 `IRRef1` 硬顶 32,766（无钳位） |
| 容量 | `maxirconst` | 500 | 单 Trace 最大 IR 常量数；越界 `TRACEOV` | `REF_BIAS - 3 = 32,765`（> 32,768 下溢） |
| 容量 | `maxside` | 100 | 单 Root Trace 最大 Side 数；超限转 `INTERP` | 受 `maxtrace` 与侧退链长制约 |
| 容量 | `maxsnap` | 500 | 单 Trace 最大快照数；越界 `SNAPOV` | x86-64 共享出口桩硬顶 511 |
| 容量 | `minstitch` | 0 | `recff_stitch()` 最小已录 IR 数；不足 `TRACEUV` | 建议 2–3 |
| 热度（3） | `hotloop` | 56 | 根循环热阈值（函数调用为 2 倍） | 修改时 `lib_jit.c:505` 自动重刷 `hotcount` |
| 热度 | `hotexit` | 10 | 触发 Side Trace 的快照侧退阈值 | 须 < `SNAPCOUNT_DONE`（255） |
| 热度 | `tryside` | 4 | 单出口最大侧录重试；超 `hotexit+tryside` 转解释器 | 默认 14 次截断，须 < 255 |
| 展开（4） | `instunroll` | 4 | 类型不稳定循环最大展开自救轮次 | 过大易撑爆 `maxrecord` |
| 展开 | `loopunroll` | 15 | Side Trace 嵌套循环最大展开；超限 `LUNROLL` | 过大易触发 `MCODEOV` |
| 展开 | `callunroll` | 3 | 递归内联展开上限；超限 `CUNROLL` | 受 `LJ_MAX_JSLOTS = 250` 制约 |
| 展开 | `recunroll` | 2 | 真递归最小展开次数 | 须 ≤ `callunroll` |
| MCode（2） | `sizemcode` | 64 | 单块 MCode 大小（KiB）；单 Trace 超限 `MCODEOV` | 页对齐并截顶跳距 `maxkb` |
| MCode | `maxmcode` | 2,048 | 单 VM MCode 总上限（KiB）；超限 `MCODEAL` → `flushall` | 上游 32 块（2 MiB）；ARM64 受跳窗制约 |

此外，`-O0`–`-O3` 与 `-O+/-flag` 控制 11 项优化开关（`fold`/`cse`/`dce`/`fwd`/`dse`/`narrow`/`loop`/`abc`/`sink`/`fuse` 默认开，`fma` 默认关）。`jitopt_param()`（`src/lib_jit.c:481-511` [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c)）除钳位 `sizemcode` 与随 `hotloop` 重刷热计数外，对其余 13 项参数仅校验非负 32 位整型，完全未做语义上界保护。

### 4.2 三大架构与数据结构硬顶的交集约束

1. **16 位 `IRRef1` 寻址硬顶（`maxrecord <= 32,766`、`maxirconst <= 32,765`）**：`IRRef1` 为 16 位无符号整型，以 `REF_BIAS = 32,768` 为中轴向两侧生长——指令区 `[32769, 65535)` 硬顶 32,766 条，常量区扣 3 原语硬顶 32,765 个。`lj_record.c:2786-2788` 无符号比较遇 `maxirconst > 32768` 即下溢致全量 `TRACEOV`，遇 `maxrecord > 32766` 击穿 16 位索引崩溃。生产建议稳在 `maxrecord=8000..16000`、`maxirconst=500..2000`。
2. **x86-64 共享退出口桩硬顶（`maxsnap <= 511`）**：虽然 `lj_snap_grow_buf_()`（`src/lj_snap.c:38-45`）按 `maxsnap` 扩容，x86-64 汇编器 `src/lj_asm_x86.h:54` 仍强制校检 `nexits >= 32 * 16`（512）即抛 `LJ_TRERR_SNAPOV` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h) [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)，调超 511 无效。
3. **MCode 预算与静态编译常限**：`lj_mcode_limiterr()`（`src/lj_mcode.c:456-468`）受 `sizemcode`/`maxmcode` 双钳；`src/lj_def.h` 另焊死三道不可调参的静态硬限：`LJ_MAX_JSLOTS = 250`、`LJ_MAX_PHI = 64`、`LJ_MAX_IDXCHAIN = 100`，撞墙只能重构 Lua 代码。

![15项jit.opt参数与三大硬件架构硬顶交集](assets/12-nyis-trace-aborts-jit-tuning/fig-07.svg)

### 4.3 上游 LuaJIT、OpenResty 与 Apache APISIX 三套基线对照

对比上游、`openresty/luajit2`（`v2.1-20261117`）与 Apache APISIX（`apisix/init.lua` [[25]](https://github.com/apache/apisix/blob/master/apisix/init.lua)）：

| 参数 | 上游 LuaJIT 2.1 | `openresty/luajit2` | Apache APISIX | 工程考量 |
|---|---|---|---|---|
| `maxtrace` | 1,000 | 8,000（8×） | 4,000（4×） | 容纳数千条插件/路由 Trace，防槽满 `flushall` |
| `maxrecord` | 4,000 | 16,000（4×） | 8,000（2×） | 适配多层调用内联，减少 `TRACEOV` |
| `maxirconst` | 500 | 500 | 1,000（2×） | 容纳路由字面串与 Header 常量 |
| `minstitch` | 0 | 3 | 2 | 过滤 0–2 条 IR 负收益短拼接 |
| `sizemcode` | 64 KiB | 64 KiB | 64 KiB | 平衡页对齐与单次 `mprotect` 开销 |
| `maxmcode` | 2,048 KiB（32 块） | 40,960 KiB（640 块） | 4,000 KiB（62 块） | 防冲刷核心闸门；APISIX 4,000 KiB 相对 4,000 槽偏紧 |

需留意 APISIX 默认配置中 4,000 KiB 仅容约 1,428 条平均 2.8 KiB 的 Trace，远未用足 4,000 条 `maxtrace` 槽位；多插件集群见周期性 `TRACE flush` 时应将 `maxmcode` 上调至 16,384–40,960 KiB。

### 4.4 从 `-jv` / `-jdump` 线上症状反推调优决策树

结合 `jit/v.lua` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua) 与 `jit/dump.lua` [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua) 信号，调优须守「先修代码、再扩容量、后微调阈值」次序：

1. **高频 `NYI: bytecode 51/50` 或 `NYI: unsupported variant`**：参数无效，立即外提闭包、改 `string.find` 为 plain/`ngx.re`、缓存 `ffi.typeof`。
2. **周期性 `TRACE flush` 伴 `MCODEAL` 或 Trace 号触顶**：按「稳态 Trace 数 × 3 KiB × 2」同步扩 `maxmcode` 与 `maxtrace`。
3. **高频 `TRACEOV`**：用 `-jdump=ia`（`+a` 打印中止 IR）辨明指令还是常量超限；合理长链放宽 `maxrecord=16000`/`maxirconst=1000..2000`，过度展开则降 `loopunroll`。
4. **密集 `-> interpreter` 或 `TYPEINS`/`GFAIL`**：先归一化入口数据类型、收束超长分支链，勿盲抬 `maxside`。
5. **高频 `TRACEUV` 或锯齿拼接**：保持 `minstitch = 2..3` 止损，高频 C API 迁至 FFI。

![生产网关jit.opt.start分场景调优决策树](assets/12-nyis-trace-aborts-jit-tuning/fig-08.svg)

---

## 5. 生产事故复盘与多态网关算例

以下三起均为可核查原文的【公开事故】，末节附一起按前述源码机制构造的【示意】多态网关算例（全部数字经 `calc/12.py` 复算核验）。

### 5.1 【公开事故】Kong 3.6 路由缓存键重构触发 `BC_FNEW`（字节码 51）致 RPS 跌落约 10%

2024 年 4 月 15 日，Kong 工程团队（Qiqi Zhang）披露了 3.6 压测期捕获的一起隐蔽性能退化 [[23]](https://konghq.com/blog/engineering/mysterious-performance-regression)：

- **现象与盲区**：一次路由字段遍历重构后，网关端到端 RPS 下跌约 10%，但针对改动模块单写的微基准测试却完全复现不出退化。
- **根因**：端到端压测挂载 `jit.v` 后，立刻在 `kong/router/fields.lua` 第 295 行抓到刷屏的 `TRACE 1545 abort ... NYI: bytecode 51` [[24]](https://github.com/Kong/kong/blob/c9fd6c127a9576da09d9af4fa4ba1139b30b3509/kong/router/fields.lua)。编号 51 即 `BC_FNEW`：重构向 `fields_visitor()` 传入了按请求构造的内联匿名闭包，令热路由录制频抛 `LJ_TRERR_NYIBC` 中止、丧失跨函数内联；微基准未还原完整网关调用栈与热 Trace 拓扑故而漏检。
- **修复与启示**：外提模块级函数并显式传参后 RPS 全额恢复。热路径代码评审对内联 `function(...)` 须零容忍，回归验证须以挂 `-jv` 的端到端压测为准。

### 5.2 【公开事故】`table.foreach()` 在第 42,496 趟被 `blacklist_pc()` 改写 `BC_ITERN` 永久破坏

2026 年 11 月 19 日，Sergey Bronnikov 在 `LuaJIT#1545` 报告了「前 42,495 趟正常、第 42,496 趟起全局永久报错」的黑名单缺陷 [[27]](https://github.com/LuaJIT/LuaJIT/issues/1545)：

- **现象**：热循环调用 `table.foreach(t, cb)`（回调 `cb` 含中止操作），第 42,496 趟突然抛运行时错误，此后同一 VM 内即便改传干净回调也永久失败。
- **根因与修复**：内置 `table.foreach()` 循环体使用 `BC_ITERN`（70）却无前置 `BC_ISNEXT`（72）。该 PC 历经 10 轮指数退避，正好在第 11 次中止（理论区间 36,894–44,487 趟，该次落在 42,496 趟）触发 `blacklist_pc()`；旧版未检验头部便原位改写为 `BC_ITERC`，直接损毁内置原型字节码。上游现已在 `lj_trace.c:384-389` 补充 `bc_op(*isnext) == BC_ISNEXT` 守卫，无法反特化时改置 `PROTO_NOJIT`。

![Kong闭包中止与table.foreach拉黑时序](assets/12-nyis-trace-aborts-jit-tuning/fig-09.svg)

### 5.3 【公开事故】`maxirconst > 32768` 无符号下溢与 `maxrecord > 32766` 击穿 `IRRef1` 崩溃

2026 年底两起上游 Issue 集中暴露了 `lib_jit.c` 缺失参数上界钳位的风险：

- **`LuaJIT#1540`（2026 年 11 月 1 日，RaphaelIT7）**：配置 `jit.opt.start('maxirconst=40000')` 使 `lj_record.c:2787` 的无符号减法 `REF_BIAS - 40000` 下溢为 `0xffffe3c0`（4,294,960,064），所有合法 `J->cur.nk < 32768` 恒满足越界条件，100% Trace 立即报 `LJ_TRERR_TRACEOV` 令 JIT 停摆 [[28]](https://github.com/LuaJIT/LuaJIT/issues/1540)。
- **`LuaJIT#1557`（2026 年 12 月 17 日，Tarantool Sergey Kaplun）**：设置 `maxrecord > 32766` 使长 Trace 突破 16 位 `IRRef1` 上限（65,535）并回绕，调试版命中 `rec_check_ir` 断言崩溃，发布版引致 IR 引用错乱 [[29]](https://github.com/LuaJIT/LuaJIT/issues/1557)。
- **防线**：配置中心与启动脚本须自行断言 `maxrecord <= 32766`、`maxirconst <= 32765`、x86-64 下 `maxsnap <= 511`。

### 5.4 【示意】多态插件网关 80 热点 PC 驱逐风暴与 `maxmcode` 冲刷周期算例

以下为按源码机制构造的示意场景，数字均为算例（经 `calc/12.py` 确定性复算核验）。

设单 Worker 承载 1,200 req/s 的多插件网关稳态需保留 2,400 条热 Trace，每条均值 2.80 KiB（有效 MCode 6,720 KiB，约 6.56 MiB），抖动期每秒新增 45 条 Trace；插件含 80 个未修复 NYI 热点 PC（超 64 槽 16 个）。设单请求 CPU 耗时在全 JIT 态为 0.08 ms、纯解释器态为 0.48 ms（6.0 倍）、活跃风暴态为 0.62 ms（含 0.14 ms 无效编译/冲刷开销，7.75 倍）：

| 工况 | 配置与代码状态 | MCode 可容 Trace 数 | 是否 `flushall` | 64 槽惩罚表状态 | 单核 CPU（1,200 req/s） | 单核极限吞吐 |
|---|---|---|---|---|---|---|
| 工况 A（上游默认 + 80 NYI） | `maxtrace=1000`、`maxmcode=2048` KiB | 731 条（先撞 2,048 KiB 顶） | 是：每 16.24 s 全池冲刷 | 80 > 64，驱逐活锁永不拉黑 | 74.4%（活跃风暴） | 1,613 req/s |
| 工况 B（纯解释器或 APISIX 欠容） | 退回解释器 / APISIX `maxmcode=4000` KiB | 4,000 KiB 仅容 1,428 条 | 是：2,400 条仍超 4,000 KiB | 拉黑收敛后退出风暴但陷解释器 | 57.6%（解释器态） | 2,083 req/s |
| 工况 C（清 NYI + OpenResty 扩容） | 消除 80 处 NYI + `maxtrace=8000`、`maxmcode=40960` KiB | 14,628 条（稳态占 16.41%） | 否：零周期性冲刷 | 零风暴、零误拉黑 | 9.6%（稳态全 JIT） | 12,500 req/s |

三点结论直接落定：工况 A 第 731 条即撞破 2,048 KiB 每 16.24 s 全池清盘，APISIX 4,000 KiB 在 1,428 条同样撞墙；80 个中止 PC 突破 64 槽使工况 A 比纯解释器态多烧 16.8 个百分点 CPU（故失控时临时 `jit.off()` 反而降 CPU）；清零 NYI 并扩容至 40,960 KiB 后，单核 CPU 从 74.4% 降至 9.6%，极限吞吐提升 7.75 倍。

---

## 6. NYI、Trace Abort 与 JIT 参数治理生产 Runbook 清单

- [ ] **采集全量 `-jv` 基线并按三类信号聚类**：灰度 Worker 挂 `jit.v`（或 CLI `-jv=jit_v.log`），分别汇总 `abort`（按错误码与 `file:line`）、`-> interpreter` 降级桩与 `TRACE flush` 频次。
- [ ] **清零热路径 `NYIBC`（重点消灭 51 `BC_FNEW` 与 50 `BC_UCLO`）**：扫描 `NYI: bytecode` 记录，将热循环和请求链中内联匿名闭包外提至模块顶层 `local`，避免循环内构造捕获局部变量的新闭包。
- [ ] **替换标准库半支持变体 NYI**：热路径 `string.find` 模式匹配改 `plain = true` 或 `ngx.re.find(..., 'jo')`，三参 `table.insert` 改尾插或游标写，`ffi.typeof('...')` 移至模块加载期缓存。
- [ ] **启用 `openresty/luajit2` 录制扩展**：在 OpenResty/Kong/APISIX 中用具备 `LJLIB_REC` 的 `table.isempty`/`nkeys`/`isarray`/`clone` 取代手写 `pairs()` 遍历或 C 扩展调用。
- [ ] **监控 64 槽 `HotPenalty` 驱逐活锁风险**：统计单分钟内发生 `abort` 的去重 `file:line` 数；逼近或超 64 即存风暴风险，优先修复 Top 20 热点并对管理冷函数调用 `jit.off(fn, true)` 隔离。
- [ ] **排查静默黑名单并用 `jit.on(func, true)` 解锁**：高 CPU 且 `-jv` 无新 Trace 时用 `jit.profile` 查解释器占比；勿指望 `jit.flush()` 解锁，修复诱因后对入口函数执行 `jit.on(fn, true)` 调 `lj_trace_reenableproto()`。
- [ ] **确保 `maxtrace` 与 `maxmcode` 成比例扩容**：按「稳态 Trace 数 × 3 KiB × 2」预留 `maxmcode`，APISIX/Kong 集群若见周期性 `flushall`，将 `maxmcode` 从 4,000 KiB 升至 16,384–40,960 KiB。
- [ ] **在 CI 与启动期强制断言三大参数硬顶**：锁死 `maxrecord <= 32766`（建议 ≤ 16,000）、`maxirconst <= 32765`（建议 ≤ 2,000）、x86-64 下 `maxsnap <= 511`、`maxtrace <= 65535`，杜绝 `#1540` 下溢与 `#1557` 崩溃。
- [ ] **合理设置 `minstitch` 拦截碎片拼接**：频繁跨 C API 网关保持 `minstitch = 2..3` 过滤 0–1 条 IR 短拼接；若热路径大量报 `TRACEUV`，推动对应接口迁至 FFI。
- [ ] **用 `-jdump=ia` 精查 `TRACEOV`、`TYPEINS` 与 `PHIOV`**：抓取中止前完整 SSA IR，辨明指令/常量超限、字段多态翻转还是活变量超 64，先归一化数据结构再微调参数。
- [ ] **优先用 `-O-flag` 二分止血而非全局 `jit.off()`**：怀疑特定优化遍引发异常时，依次验证 `-O-sink`/`-O-fuse`/`-O-loop`/`-O-abc` 精准隔离，保留其余热点机器码收益。
- [ ] **将 `-jv` 回归门禁纳入端到端压测**：吸取 Kong 3.6 微基准漏检教训，路由/插件改造或 LuaJIT 升级（核验含 `LuaJIT#1545` `BC_ISNEXT` 守卫）均须在端到端压测校验新增 `NYIBC`、稳态 `flush` 与 `-> interpreter` 零增长。

---

## 延伸阅读

- **上篇回顾**：[LJT-11｜Trace JIT 编译与机器码生成｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md)——衔接理解 `MCODEAL`/`MCODEOV`/`SPILLOV`/`NYIPHI` 与 x86-64 512 槽共享出口桩布局。
- **下篇预告**：[LJT-13｜垃圾回收与内存分配器｜增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动](./13-incremental-tricolor-gc-barriers.md)——转入内存与 GC 子系统，剖析增量标记与 JIT 写屏障联动。
- **同卷关联**：[LJT-08｜Trace JIT 热点计数与字节码录制](./08-trace-jit-hotcount-recording.md)、[LJT-21｜OpenResty luajit2 扩展与 Kong/APISIX 实战](./21-openresty-luajit2-extensions-kong-apisix.md)与 [LJT-22｜jit.v、jit.dump、jit.profile 与 eBPF 诊断](./22-jit-v-dump-profile-systemtap-ebpf.md)。
- **官方手册**：Mike Pall《Running LuaJIT》[[20]](https://luajit.org/running.html) 与《The `jit.*` Library》[[21]](https://luajit.org/ext_jit.html)。

---

## 参考文献

[1] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_traceerr.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h)

[2] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_trace.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[3] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_record.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[4] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_ffrecord.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)

[5] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_crecord.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c)

[6] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_jit.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)

[7] Mike Pall. LuaJIT 2.1 Source Code: `src/lib_jit.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c)

[8] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_dispatch.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)

[9] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_bc.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)

[10] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_opt_loop.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c)

[11] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_snap.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c)

[12] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_mcode.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c)

[13] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_asm_x86.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[14] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_def.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[15] Mike Pall. LuaJIT 2.1 Source Code: `src/jit/v.lua` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/v.lua)

[16] Mike Pall. LuaJIT 2.1 Source Code: `src/jit/dump.lua` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua)

[17] OpenResty. `openresty/luajit2`: `src/lj_jit.h` (`v2.1-20261117`) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)

[18] OpenResty. `openresty/luajit2`: `src/lib_table.c` (`v2.1-20261117`) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c)

[19] OpenResty. `openresty/luajit2`: `src/lj_record.c` (`v2.1-20261117`) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c)

[20] Mike Pall. Running LuaJIT (Official Documentation) (2026) [https://luajit.org/running.html](https://luajit.org/running.html)

[21] Mike Pall. The `jit.*` Library (Official Documentation) (2026) [https://luajit.org/ext_jit.html](https://luajit.org/ext_jit.html)

[22] Javier Honduvilla Coto (Cloudflare). LuaJIT Hacking: Getting `next()` out of the NYI list (2015) [https://blog.cloudflare.com/luajit-hacking-getting-next-out-of-the-nyi-list/](https://blog.cloudflare.com/luajit-hacking-getting-next-out-of-the-nyi-list/)

[23] Qiqi Zhang (Kong Engineering). Uncovering a Mysterious Performance Regression in Kong 3.6 (2024) [https://konghq.com/blog/engineering/mysterious-performance-regression](https://konghq.com/blog/engineering/mysterious-performance-regression)

[24] Kong. `kong/router/fields.lua` (`c9fd6c127a`) (2024) [https://github.com/Kong/kong/blob/c9fd6c127a9576da09d9af4fa4ba1139b30b3509/kong/router/fields.lua](https://github.com/Kong/kong/blob/c9fd6c127a9576da09d9af4fa4ba1139b30b3509/kong/router/fields.lua)

[25] Apache APISIX. `apisix/init.lua` (`jit.opt.start` Startup Configuration) (2026) [https://github.com/apache/apisix/blob/master/apisix/init.lua](https://github.com/apache/apisix/blob/master/apisix/init.lua)

[26] Luke Gorrie (Snabb) et al. LuaJIT Issue #232: `jit.flush()` does not clear blacklisted bytecodes & no blacklisting event in `jit.v` (2016–2022) [https://github.com/LuaJIT/LuaJIT/issues/232](https://github.com/LuaJIT/LuaJIT/issues/232)

[27] Sergey Bronnikov. LuaJIT Issue #1545: `table.foreach()` broken after blacklisting `BC_ITERN` at iteration 42496 (2026) [https://github.com/LuaJIT/LuaJIT/issues/1545](https://github.com/LuaJIT/LuaJIT/issues/1545)

[28] RaphaelIT7. LuaJIT Issue #1540: Setting `maxirconst > 32768` underflows unsigned `REF_BIAS - maxirconst` causing all traces to abort with `TRACEOV` (2026) [https://github.com/LuaJIT/LuaJIT/issues/1540](https://github.com/LuaJIT/LuaJIT/issues/1540)

[29] Sergey Kaplun (Tarantool). LuaJIT Issue #1557: Setting `maxrecord > 32766` overflows 16-bit `IRRef1` causing `rec_check_ir` assertion crash (2026) [https://github.com/LuaJIT/LuaJIT/issues/1557](https://github.com/LuaJIT/LuaJIT/issues/1557)

[30] Mike Pall. LuaJIT Issue #13: Trace stitching trade-offs vs FFI and `minstitch` semantics (2015) [https://github.com/LuaJIT/LuaJIT/issues/13](https://github.com/LuaJIT/LuaJIT/issues/13)

---

上一篇：[LJT-11｜Trace JIT 编译与机器码生成｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md) · [目录](./README.md) · 下一篇：[LJT-13｜垃圾回收与内存分配器｜增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动](./13-incremental-tricolor-gc-barriers.md)
