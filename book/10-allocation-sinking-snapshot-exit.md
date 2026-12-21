# LJT-10｜Trace JIT 编译与机器码生成｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复

> 传统静态逃逸分析要求对象在所有可能分支上均不逃逸，但动态语言 Trace 内密布类型、边界与元表守卫（Guard），一旦把侧退快照视作逃逸汇，临时表与 FFI 结构体几乎无法标量替换。LuaJIT 2.1 以 264 行两趟标清反转了这一约束：在热 Trace 中先将临时对象及关联存储标记为 `RID_SINK` 并彻底移出热机器码，同时借 12 B 快照头与 4 B 稀疏槽项廉价记下「若从此 Guard 侧退，虚拟栈应呈现什么状态」；仅冷路径真正侧退时才由 `snap_unsink()` 现场物化，热侧退达 `hotexit = 10` 后则经 `lj_snap_replay()` 三遍重放与 `lj_asm_patchexit()` 热焊直跳彻底绕开物化。

## 导读 · 先给结论

完成循环剥离与不变量外提后，热循环里最顽固的性能开销常来自临时容器：Lua 代码习惯用 `{ x = a, y = b }` 或 `ffi.new(...)` 打包中间结果，若每轮迭代都在堆上分配 `GCtab` 或 `GCcdata`，分配与增量 GC 会把吞吐拖低一到两个数量级。对照官方 LuaJIT 2.1（`b82d612fe6`）与 `openresty/luajit2`（`v2.1-20261117`）源码 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c) [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c) [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_sink.c) [[19]](https://github.com/tarantool/tarantool/wiki/LuaJIT-Allocation-Sinking-Optimization) [[20]](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)，核心结论如下：

- **两趟线性标清打穿 Guard 逃逸墙**：`lj_opt_sink()` 要求 `SINK|FWD|DCE|CSE|FOLD` 五项联锁，并依赖 `barrier_tnew_tdup` 预先剥离新生白表写屏障 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c) [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。第一趟从非循环尾快照、剩余 Load、非常量键 Store、全部 Guard 与不对称 `IR_PHI` 逆向传播 `IRT_MARK`（`sink_phidep` 带 `work = 64` 预算 [[30]](https://github.com/LuaJIT/LuaJIT/commit/a01602a826)）；第二趟把未标红分配与存储标为 `RID_SINK`，在 2012 点类基准上把表耗时从 26.9 s 压至 0.2 s（加速 134.5 倍，追平 GCC 4.4.3 C++，快于 JVM 1.7 达 6.0 倍）[[19]](https://github.com/tarantool/tarantool/wiki/LuaJIT-Allocation-Sinking-Optimization)。
- **`IRIns.prev` 16 位槽以三枚哨兵驱动四态流转**：汇编期复用 `IRIns.prev` 为 `r`（8 位）与 `s`（8 位）[[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target.h)。下沉对象初标 `RID_SINK`（254），仅在逃逸至快照时由 `asm_snap_alloc1()` 升格为 `RID_SUNK`（253）并保活字段值寄存器；未入快照的死分配连同存储彻底消失 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c)。
- **稀疏快照与 `LJ_FR2` 双槽帧省去八成元数据**：12 B `SnapShot` 指向 4 B `SnapEntry` 切片并跳过未改写 `IR_SLOAD` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c) [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)。GC64 下 `LJ_FR2` 将帧链压成 8 B `pcbase` 尾部并辅以 `snap_usedef()` 裁剪；40 快照 × 24 槽典型 Trace 仅占 1,440 B，较全量转储（8,480 B）节省 83.02%。
- **`IR_RENAME` 与双重 BloomFilter 守住逆向一致性**：逆向分配改名寄存器时在 IR 尾挂 `IR_RENAME(ref, snapno)`；同快照多 Guard 冲突由 `asm_snap_checkrename()` 借 `snapfilt1`/`snapfilt2` 检出后强制 `ra_spill` 并作废重命名，保障多出口映射一致 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c)。
- **双架构出口桩与三遍侧迹重放贯通冷退与热分支**：x86-64 共享分组桩每组 32 出口（上限 16 组 512 出口，全表 2,160 B / 2.11 KiB），ARM64 逐 Trace 尾部 `BL` 阵列（20 出口 92 B 或 96 B）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h) [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)。冷退经 `trace_exit_cp()` 调用 `lj_snap_restore()`/`snap_unsink()` 物化；热侧退达 `hotexit = 10` 后经 `lj_snap_replay()` 三遍重放与 `lj_asm_patchexit()` 热焊直跳 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。

![分配下沉与快照恢复打通热路径零分配与冷退按需物化](assets/10-allocation-sinking-snapshot-exit/fig-01.svg)

| 段落 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| §1 | Allocation Sinking 五关判定、两趟标清与 `RID_SINK` / `RID_SUNK` 状态机 | `lj_opt_sink.c`、`lj_opt_fold.c`、`lj_target.h`、`jit/dump.lua` | `fig-02`、`fig-03` |
| §2 | `SnapShot`/`SnapEntry` 稀疏编码、`LJ_FR2` 双槽帧、`snap_usedef` 与 `IR_RENAME` | `lj_snap.c`、`lj_snap.h`、`lj_jit.h`、`lj_asm.c` | `fig-04`、`fig-05` |
| §3 | 双架构出口桩与 `ExitState`、`snap_unsink` 八步恢复、三遍重放与热修补 | `vm_x64.dasc`、`vm_arm64.dasc`、`lj_trace.c`、`lj_asm_x86.h`、`lj_asm_arm64.h` | `fig-06`、`fig-07`、`fig-08` |
| §4 | LuaJIT 下沉与 HotSpot C2、V8 TurboFan、Graal PEA 及 `openresty/luajit2` 对比 | `lj_opt_sink.c`、`openresty/luajit2` | 对照表 |
| §5 | 3 起上游公开事故复盘（`#1547`/`#1132`/`#1147`）+ 1 起 100k req/s 网关算例 | `LuaJIT#1547`、`#1132`、`#1128`、`#1147`、`#1196`、`calc/10.py` | `fig-09` |
| §6 | 12 条生产排障、`-jdump=is` 解读、`-O-sink` 二分与补丁基线核验 Runbook | `-jdump=is`、`-O-sink`、`maxsnap`/`hotexit`/`tryside` | 12 条检查项 |

---

## 1. Allocation Sinking 分配下沉：两趟标清与 `RID_SINK` 状态流转

静态语言编译器消除短命堆分配的常规武器是逃逸分析叠加标量替换：证明对象在函数所有路径上均不逃逸后，直接把字段拆进寄存器并删掉堆分配。但把这套方法放进动态语言 Trace 编译器，几乎立刻会在第一条 Guard 前失效。

### 1.1 Guard 侧退如何击穿传统逃逸分析与五项前置门控

Trace IR 中充斥类型、数组边界、元表与算术溢出守卫，每条守卫都绑定一张 Snapshot。考察常见向量累加循环：

```lua
local p = { x = 1, y = 2 }
for i = 1, 100000000 do
  p = { x = p.x + 1, y = p.y + 2 }
  if i == 99999999 then break end
end
```

因为 `p` 处于活动栈槽，它会出现在循环内每一张快照以及正常退出循环的快照中。传统全路径逃逸分析将「沿任意分支离开编译单元」判为逃逸，只能每轮执行一次 `IR_TNEW` 和两次 `IR_HSTORE`。Mike Pall 在 2009 年披露 [[20]](http://lua-users.org/lists/lua-l/2009-11/msg00089.html) 与 2012 年设计说明 [[19]](https://github.com/tarantool/tarantool/wiki/LuaJIT-Allocation-Sinking-Optimization) 中反转了这一思路：既然稀疏 Snapshot 原本就负责在侧退时重建虚拟栈，只需把分配与字段写入一并推迟（Sink）到侧退点执行，热路径就只需保活写入字段的标量寄存器（`p.x + 1` 与 `p.y + 2`）。前 99,999,999 轮堆分配为零，仅在第 1 亿次退出循环时由 `snap_unsink()` 现场分配最后一张表。

下表汇总 Mike Pall 2012 年 1 亿次点类基准实测与复算加速比 [[19]](https://github.com/tarantool/tarantool/wiki/LuaJIT-Allocation-Sinking-Optimization)：

| 运行配置 | 对象载体 | 实测耗时（s） | 相对 `-O+sink` 倍率 | 关键差异 |
|---|---|---:|---:|---|
| Lua 5.1.5 解释器 | Lua table | 140.0 | 700.0× | 字节码解释 + 每轮堆分配与 GC |
| LuaJIT 2.0 `-O-sink` | Lua table | 26.9 | 134.5× | 算术进原生码，但每轮执行 `TNEW` 与哈希写 |
| LuaJIT 2.0 `-O-sink` | FFI struct | 10.9 | 54.5× | `GCcdata` 更轻，但每轮仍分配堆块 |
| JVM 1.7（HotSpot C2） | Java `Point` | 1.2 | 6.0× | 全路径逃逸分析受限于部分分支 |
| GCC 4.4.3 `-O2` | C++ `Point` | 0.2 | 1.0× | 静态值语义，纯寄存器标量循环 |
| LuaJIT 2.0 `-O+sink` | Lua table / FFI struct | 0.2 / 0.2 | 1.0× | 两趟下沉彻底消除循环内堆分配与存储 |

`lj_opt_sink()` 在 `LJ_TRACE_END`（`src/lj_trace.c:742` [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)）执行前，还依赖两项前置配合：

1. **五项优化联锁门控**：`lj_opt_sink()`（`src/lj_opt_sink.c:246-260` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c)）要求 `(J->flags & need) == need`，覆盖 `SINK | FWD | DCE | CSE | FOLD` 共 5 位，且链上至少存在一条 `TNEW`/`TDUP`/`CNEW`/`CNEWI`。没有 `FWD` 把表读取转发自寄存器标量，残存 Load 会直接阻断下沉；没有 `DCE`/`FOLD`/`CSE`，死引用与未折叠偏移同样会制造假逃逸。
2. **写屏障预消去 `barrier_tnew_tdup`**：向表写入 GC 引用会生成 `IR_TBAR`，而下沉标记见到 `IR_TBAR` 会立即将目标表标红。`src/lj_opt_fold.c:2453-2461` [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c) 利用新生白表天然免屏障的性质，只要 `fins->op1 >= J->chain[IR_LOOP]`（未跨循环 GC 步进）就直接返回 `DROPFOLD` 删掉 `IR_TBAR`，使含引用字段的临时表也能顺利下沉。

### 1.2 第一趟逆向标记与五关判定：`sink_mark_ins` 与 `sink_remark_phi`

`lj_opt_sink()` 采用排除法：先把所有不可下沉的根染上 `IRT_MARK`（借用 `IRIns.t` 第 5 位）并自底向上单遍传播，遍历结束后仍未标红的分配即为合法下沉对象：

```c
/* LuaJIT/src/lj_opt_sink.c:246-260 (b82d612fe6) */
void lj_opt_sink(jit_State *J)
{
  const uint32_t need = (JIT_F_OPT_SINK|JIT_F_OPT_FWD|
                         JIT_F_OPT_DCE|JIT_F_OPT_CSE|JIT_F_OPT_FOLD);
  if ((J->flags & need) == need &&
      (J->chain[IR_TNEW] || J->chain[IR_TDUP] ||
       (LJ_HASFFI && (J->chain[IR_CNEW] || J->chain[IR_CNEWI])))) {
    if (!J->loopref)
      sink_mark_snap(J, &J->cur.snap[J->cur.nsnap-1]);
    sink_mark_ins(J);
    if (J->loopref)
      sink_remark_phi(J);
    sink_sweep_ins(J);
  }
}
```

对非循环 Trace（`!J->loopref`），末快照代表正常出口必然物化，因此 `sink_mark_snap()` 提前将其引用的非常量 IR 标红；对循环 Trace（`J->loopref != 0`），所有快照均属冷侧退，末快照不作为标红根。随后 `sink_mark_ins()` 从 `J->cur.nins - 1` 倒扫至 `IR_BASE`（`src/lj_opt_sink.c:82-146` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c)），可沉对象必须连续通过五道关卡：

![分配下沉五关判定：常量键与PHI收敛决定零堆分配](assets/10-allocation-sinking-snapshot-exit/fig-02.svg)

1. **第一关：分配种类与定长约束**。仅 `IR_TNEW`、`IR_TDUP`、`IR_CNEW`、`IR_CNEWI` 可下沉。对 FFI 变长数组/结构体（VLA/VLS），`src/lj_opt_sink.c:104-109`（由 commit `5087291e7e` 补强 [[23]](https://github.com/LuaJIT/LuaJIT/commit/5087291e7e)）检查 `if (ir->op2 >= REF_FIRST)`：凡运行时动态尺寸的 `IR_CNEW`，立刻将 `op2` 与自身双双标红。
2. **第二关：零残留读取与零写屏障**。经过 `FWD` 后仍残留的 `IR_ALOAD`/`IR_HLOAD`/`IR_XLOAD`/`IR_TBAR`/`IR_ALEN` 无条件标红 `ir->op1`；`IR_FLOAD` 在自身标红或读取 `IRFL_TAB_META` 时标红目标表（`src/lj_opt_sink.c:92-95`）。
3. **第三关：常量键与合规寻址链（`sink_checkalloc`）**。遇到 `ASTORE`/`HSTORE`/`FSTORE`/`XSTORE` 时，`sink_checkalloc()`（`src/lj_opt_sink.c:22-36`）要求引用指令 `op2` 必须是常量（`irref_isk(ir->op2)`），寻址链必须是 `HREFK`/`AREF`（剥一层 `FLOAD`）或 `HREF`/`NEWREF`/`FREF`/`ADD` 且直指 `TNEW`/`TDUP`/`CNEW`；动态键或未知指针偏移直接标红。同时，所有存储的值操作数 `ir->op2`（含 `IR_USTORE`/`IR_CNEWI`）以及 `IR_CALLS`/`IR_CALLXS` 的 `op1` 一律标红，天然封住「把临时表 A 存入临时表 B 后将 A 下沉」的嵌套逃逸漏洞。
4. **第四关：全守卫与依赖闭环传播**。`default` 分支中，凡指令带 `IRT_MARK` 或 `IRT_GUARD`，均将非常量 `op1`/`op2` 标红，阻止任何被指针比较守卫或被逃逸调用消费的对象下沉。
5. **第五关：跨循环 `IR_PHI` 对称收敛与 `work = 64` 预算**。循环 carried 对象在剥离后形成 `IR_PHI(irl, irr)`，`sink_mark_ins()` 先清零 `irl->prev = irr->prev = 0` 作为 PHI 字段写入计数器，并要求 `irl->o == irr->o` 且同属四类分配。向 `irt_isphi(ira->t)` 对象写字段时，调用 `sink_checkphi()`（`src/lj_opt_sink.c:51-70`）验证该值要么是常量，要么是 `PHI`（或 `IRCONV_NUM_INT` 包装的 `PHI`，此时 `ira->prev++`），要么是 `ref < J->loopref` 的纯循环不变量——其中 `sink_phidep()` 递归排查传递 PHI 依赖，受 `int work = 64` 预算限制（commit `a01602a826` 引入 [[30]](https://github.com/LuaJIT/LuaJIT/commit/a01602a826)，预算耗尽即保守返回 1，杜绝深层 DAG 指数级编译超时）。

单遍倒扫结束后，`sink_remark_phi()`（`src/lj_opt_sink.c:161-176`）对尾部 `IR_PHI` 做轻量不动点迭代：若任意 `IR_PHI(irl, irr)` 两端 `IRT_MARK` 不同或 `irl->prev != irr->prev`（前置段与循环体写入了不对称的变体字段数），立刻把两端双双标红并继续迭代至收敛。

### 1.3 第二趟线性清扫与 `RID_SINK` / `RID_SUNK` 四态流转

`sink_sweep_ins()`（`src/lj_opt_sink.c:179-239` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c)）从 `J->cur.nins - 1` 扫至 `REF_BASE` 并清理 `[J->cur.nk, REF_BASE)` 常量区，清除所有 `IRT_MARK` 位，同时把 16 位 `IRIns.prev` 原地转为后端 `RegSP`（低 8 位寄存器号 `r` + 高 8 位溢出槽 `s`，定义于 `src/lj_target.h:21-51` [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target.h)）。三枚哨兵驱动全程状态流转：

- `RID_INIT = 0xff`（255）：常规未分配指令初态（`REGSP_INIT`）。
- `RID_SINK = 0xfe`（254）：未标红的可沉分配、关联存储、`IR_NEWREF` 与可沉 `IR_PHI`。
- `RID_SUNK = 0xfd`（253）：汇编期经 `asm_snap_alloc1()` 确认真正逃逸至至少一张快照后升格的下沉分配。

![下沉分配与存储标记四态流转：从常规IR到冷退物化](assets/10-allocation-sinking-snapshot-exit/fig-03.svg)

四处实现细节决定了整条链路零额外内存开销：

1. **剥离 `IRT_GUARD` 与置位 `sinktags`**：对未标红的四类分配清除 `IRT_GUARD`（解除防 DCE 锁）并设 `J->cur.sinktags = 1` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)。
2. **`s` 字节编码快速偏移 `delta`**：对归属 `ira` 的下沉存储写入 `REGSP(RID_SINK, delta > 255 ? 255 : delta)`（`delta = ir - ira`）。此后 `snap_sunk_store()`（`src/lj_snap.c:500-505`）只要见 `irs->s != 255`，一次指针加法 `ira + irs->s == irs` 即判定归属，仅超 255 跨度才退化到 `snap_sunk_store2()` 沿 `op1` 解链。
3. **按需升格与重汇编回退**：`asm_setup_regsp()`（`src/lj_asm.c:2252-2260` [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c)）在因 MCode 扩容重启汇编时，会把 `RID_SUNK` 安全退回 `RID_SINK`。自底向上代码生成期，所有 `RID_SINK` 存储、`IR_NEWREF`、`IR_PHI` 均被跳过不发机器码（`lj_asm_x86.h` / `lj_asm_arm64.h` 同步跳过 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h) [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)）；仅当某快照调用 `asm_snap_alloc1()`（`src/lj_asm.c:953-984`）触及下沉分配时，才将其翻成 `RID_SUNK`，并倒扫 `IR(as->snapref - 1)` 至 `ir` 间全部归属的 `RID_SINK` 存储，递归对其字段值 `irs->op2`（或 `CNEWI` 的 `ir->op2`）保活寄存器或溢出槽。
4. **`IR_CONV(NUM_INT)` 伴生下沉**：同一函数 `asm_snap_alloc1()`（`src/lj_asm.c:986-995`）若发现快照引用了未被非下沉指令消费的 `int32 → double` 转换，同样跳过浮点寄存器分配而只保活整型源 `ir->op1`，将转换推迟至冷退执行，顺手省掉热循环里的 `cvtsi2sd` / `scvtf`。

在 `luajit -jdump=is` 输出中，`src/jit/dump.lua:399-408` [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua) 的 `ridsp_name()` 直接将 `rid == 253/254` 渲染为 `{sink`（`slot == 0` 或 `255`）与 `{%04d`（指向 `ins - slot` 源分配）：

```text
0012 {sink   tab TNEW   #0    #2      -- 已下沉分配（RID_SUNK），热路径零指令
0013         p64 FREF   0012  tab.node
0014         p64 HREFK  0013  "x" @0
0015 {0012   num HSTORE 0014  0008    -- delta = 3，已下沉存储（RID_SINK），仅保活 0008
0016         p64 HREFK  0013  "y" @1
0017 {0012   num HSTORE 0016  0009    -- delta = 5，已下沉存储（RID_SINK），仅保活 0009
....         SNAP   #3   [ ---- ---- 0012 ]
```

若本应显示 `{sink` 的位置落成了 `rax` 或 `[4]`，即说明五关之一已被触发。

---

## 2. Snapshot 稀疏快照：32 位位段编码、双槽帧压扁与逆向重命名兜底

Allocation Sinking 的安全性完全建立在稀疏快照之上：`src/lj_snap.c` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c) 与 `src/lj_snap.h` [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.h) 通过紧凑位段、增量省略、双槽帧压扁与到达定值裁剪，在极小内存内精确刻画每处 Guard 的退出状态。

### 2.1 `SnapShot`（12 B）与 `SnapEntry`（4 B）紧凑结构及合并策略

`src/lj_jit.h:180-207` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h) 将快照元数据拆成两张连续扁平数组 `GCtrace.snap` 与 `GCtrace.snapmap`：

```c
/* LuaJIT/src/lj_jit.h:180-207 (b82d612fe6) */
typedef struct SnapShot {
  uint32_t mapofs;   /* Offset into snapshot map. */
  IRRef1 ref;        /* First IR ref for this snapshot. */
  uint16_t mcofs;    /* Offset into machine code in MCode units. */
  uint8_t nslots;    /* Number of valid slots. */
  uint8_t topslot;   /* Maximum frame extent. */
  uint8_t nent;      /* Number of compressed entries. */
  uint8_t count;     /* Count of taken exits for this snapshot. */
} SnapShot;          /* sizeof(SnapShot) == 12 B */

typedef uint32_t SnapEntry;
#define SNAP_FRAME      0x010000  /* Frame slot. */
#define SNAP_CONT       0x020000  /* Continuation slot. */
#define SNAP_NORESTORE  0x040000  /* No need to restore slot. */
#define SNAP_SOFTFPNUM  0x080000  /* Soft-float number. */
#define SNAP_KEYINDEX   0x100000  /* Traversal key index. */
```

每个 `SnapShot` 头严格占 12 B，记录 `snapmap` 切片起点 `mapofs`、生效边界 `ref`、汇编期回填的机器码偏移 `mcofs`（供 `lj_trace_unwind()` 二分查出口号 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)）、栈宽 `nslots`、最大帧高 `topslot`、压缩项数 `nent` 与退出计数 `count`（链接侧迹后置 `SNAPCOUNT_DONE = 255`）。每条 4 B `SnapEntry` 打包了高 8 位栈槽号（上限 255，匹配 `LJ_MAX_JSLOTS = 250`）、中 5 位标志（`FRAME`/`CONT`/`KEYINDEX` 经 `LJ_STATIC_ASSERT` 与 `TREF_*` 同位对齐，直接由 `SNAP_TR(s, tr)` 掩码生成）以及低 16 位 `IRRef`（0..65,535）。

![快照头与32位槽项位段：稀疏增量省掉八成栈状态](assets/10-allocation-sinking-snapshot-exit/fig-04.svg)

三层压缩把元数据压至极简：

1. **跳过未修改槽位（`snapshot_slots`）**：`src/lj_snap.c:63-107` 忽略 `ref == 0` 空槽；同槽 `IR_SLOAD`（`ir->op1 == s && ref > J->chain[IR_RETF]`）若非继承槽（`LJ_FR2` 下避开帧槽下方函数槽）直接跳过；继承但只读或非父写回槽置 `SNAP_NORESTORE` 免写栈。
2. **相邻无守卫合并（`lj_snap_add`）**：`src/lj_snap.c:181-201` 若与上快照间无新指令，或 `J->mergesnap && !irt_isguard(J->guardemit)`，则原地覆写上快照（`nsnap == 1` 时插 `IR_NOP` 保 Snap #0 PC）。总快照数受 `maxsnap = 500` 约束，越界抛 `LJ_TRERR_SNAPOV`。
3. **定量收益（`calc/10.py`）**：40 快照 × 24 槽、均值改写 4 槽时，全量转储需 8,480 B；GC64 `LJ_FR2 = 1` 稀疏编码仅 240 项共 1,440 B（省 83.02%，槽项降 83.33%）；旧版 `LJ_FR2 = 0`（帧深 3）占 320 项、1,760 B。

### 2.2 `LJ_FR2` 双槽帧压扁调用链与到达定值裁剪

快照尾部负责保存恢复用 `PC` 与内联调用帧链（`src/lj_snap.c:110-158` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c)）：

- **传统 `LJ_FR2 = 0`**：函数指针与帧链接共用单 8 B 槽，必须在尾部首项放 32 位 `SNAP_MKPC(J->pc)`，再逐层倒序追加 `frame_pc`/`frame_ftsz`，尾部占 `1 + J->framedepth` 项。
- **GC64 `LJ_FR2 = 1`**：调用帧采用双 8 B 槽（低槽函数、高槽 `pc | ftsz`），内联返回地址已在 `snapshot_slots()`（77–81 行）固化为常规槽位的 `IR_KNUM` 常量。无论内联多深，尾部恒定仅占 2 个 `SnapEntry`（8 B），直接以 `memcpy` 存入一条 64 位 `pcbase`：

$$
\text{pcbase} = (\text{u64ptr}(J\to\text{pc}) \ll 8) \mid (J\to\text{baseslot} - 2), \quad 2 \le J\to\text{baseslot} \le 257
$$

恢复时 `snap_pc()` 右移 8 位取回 56 位 `PC`，`L->base += (map[nent + LJ_BE] & 0xff)` 一步复原帧基址；同时 `snapshot_framelinks()` 仍顺帧链计算最大栈高 `topslot` 供扩栈使用。

为防止死局部槽绑架后端寄存器，`snap_usedef()`（`src/lj_snap.c:208-313`）以字节码到达定值分析驱动录制前清理 `lj_snap_purge()` 与事后压缩 `lj_snap_shrink()`：

- **三态无分支算术**：`udf[258]`（GC64 下 `LJ_FR2 = 1`，`LJ_STACK_EXTRA = 5 + 3 * LJ_FR2 = 8`，故 `SNAP_USEDEF_SLOTS = LJ_MAX_JSLOTS + LJ_STACK_EXTRA = 250 + 8`）初始化全 1；扫后续字节码时，读槽做 `udf[s] &= ~1`（首次读从 1 变 0 判活跃），写槽做 `udf[s] *= 3`（首次写从 1 变 3，后续再读变 2 仍非 0 判死槽；若已活跃为 0 则 `0 * 3` 恒 0）。
- **上值保守保护**：开上值链表 `J->L->openupval` 中落于当前帧以上的槽直接置 0；若原型含子闭包（`PROTO_CHILD`），`snap_useuv()`（`src/lj_snap.c:316-338`）把所有子原型的局部捕获槽 `PROTO_UV_LOCAL` 一律置 0，宁可少裁剪绝不误删。

### 2.3 逆向寄存器分配下的快照一致性：`IR_RENAME` 与双重 BloomFilter

LuaJIT 后端采用自底向上逆向线性扫描，与快照正向时序存在天然错位：某指令在靠后的快照 #4 分到 `rbx`，回扫到更靠前的固定寄存器约束时被 `ra_rename()`（`src/lj_asm.c:734-760` [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c)）改名为 `r12` 并插 `mov rbx, r12`，导致 `ir->r` 覆盖为前半段的 `r12`。LuaJIT 用两套低成本机制兜底：

![GC64双槽帧与传统单槽帧快照及重命名策略对比](assets/10-allocation-sinking-snapshot-exit/fig-05.svg)

1. **尾挂 `IR_RENAME` + 恢复期位图快筛**：对尚无溢出槽的改名指令，`ra_addrename()` 在 IR 尾追加 `IR_RENAME(ref, snapno)` 并将 `r` 记为改名前原寄存器 `down`。恢复时 `snap_renamefilter()`（`src/lj_snap.c:387-395`）倒扫尾部连续 `IR_RENAME`，把 `op2 <= snapno` 的 `op1` 填入 64 位 `BloomFilter rfilt`；绝大多数槽位阴性跳过，仅命中时调 `snap_renameref()` 取回旧 `RegSP`。
2. **同快照多 Guard 冲突的双重 BloomFilter 强制落栈**：同一快照下的多条 Guard 共享同一 `exitno`，若它们之间夹有针对快照活跃引用的改名，冷退时无法区分来自哪条 Guard。`asm_snap_alloc()` 首次为快照分配时把全部活跃 `ref` 同时写入 `as->snapfilt1` 与 `as->snapfilt2`（后者哈希 `hashrot(ref, ref + HASH_BIAS)`）；后续 Guard 经 `asm_snap_prep()` 调用 `asm_snap_checkrename()`（`src/lj_asm.c:1043-1071`），双命中即调 `ra_spill()` 强制落固定栈槽，并将该 `IR_RENAME` 的 `op2` 置为 `REF_BIAS - 1` 作废。

---

## 3. Side Exit 侧退恢复、跨迹重放与热修补

Guard 失配后，一条条件跳转把执行流引入轻量出口桩，经受保护的 C 恢复路径重建虚拟机栈与下沉对象后无缝切回解释器；若同一出口高频触发，侧迹录制与热修补则把分支重新焊回原生机器码。

### 3.1 x86-64 与 ARM64 出口桩及 `ExitState` 栈帧剖面

由于指令长度与短跳范围不同，x86-64 与 ARM64 采用了两种截然不同的出口桩拓扑：

| 对比维度 | x86-64（`lj_asm_x86.h` / `vm_x64.dasc`） | ARM64（`lj_asm_arm64.h` / `vm_arm64.dasc`） |
|---|---|---|
| 出口桩位置 | 全局共享，按需生成于 MCode 区底部 | 每条 Trace 独立附于自身 `mctop` |
| 单出口编码 | `push imm8`（2 B）+ `jmp rel8`（2 B），步距 4 B | 单条 `BL` 跳向尾段公共桩，步距 4 B |
| 容量与上限 | 32 出口/组（最大短跳 122 B ≤ 127 B），最多 16 组共 512 桩位（`nsnap >= 512` 报错，单 Trace 有效出口 0..510） | 匹配 Trace 实际 `nsnap`，受 `maxsnap` 限制 |
| 机器码体积 | 133 B/组（直跳）或 134 B/组（RIP 间接跳）；16 组 + 16 B 指针表 = 2,160 B（2.11 KiB） | 20 出口 Trace 仅 92 B（直跳）或 96 B（经 `GL->k64` 间接跳） |
| `traceno` 获取 | 读 `g->vmstate`（`EXITTRACE_VMSTATE = 1`） | 从 `[lr]` 处 `MOVZ W0, traceno` 指令 `ubfx #5, #16` 提取 |
| `exitno` 解码 | 两次 `push imm8`（低字节 + 组高字节）拼 16 位 | 计算 `(saved_lr - lr) >> 2 - 2` |
| `ExitState` 布局 | 16 FPR (128 B) + 16 GPR (128 B) + 256 spill (1,024 B) = 1,280 B | 32 FPR (256 B) + 32 GPR (256 B) + 256 spill (1,024 B) = 1,536 B |

x86-64 的 `asm_exitstub_gen()`（`src/lj_asm_x86.h:9-44` [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)）每组折叠 32 个 4 B 入口，入口 0 跳到组尾的短跳位移为 $`(2 + 2) \times (32 - 1) - 2 = 122`$ B（恰好不超有符号 8 位上限 127 B [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_x86.h)），组尾压入高字节后直跳或经第 0 组下方 16 B 指针表间接跳往 `vm_exit_handler`，全站上限 16 组仅占 2.11 KiB。ARM64 的 `asm_exitstub_setup()`（`src/lj_asm_arm64.h:51-77` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)）利用 `BL` 自带链接寄存器，在公共头 `str lr, [sp]` 后调 `vm_exit_handler`，并紧跟一条作数据字用的 `movz w0, traceno`；`vm_arm64.dasc:2033-2068` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc) 扣出 512 B 栈帧存 `d0..d31` 与 `x0..x29`，借两条移位减法解出 `exitno` 与 `traceno`，并配合 `exitstub_trace_addr()` 供热修补定位 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_arm64.h)。

![双架构ExitState栈帧剖面：寄存器转储与溢出槽](assets/10-allocation-sinking-snapshot-exit/fig-07.svg)

两套架构的 `vm_exit_handler`（x86-64 见 `src/vm_x64.dasc:2449-2498` [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)）都在 Trace 原有 `spill[256]`（1,024 B）正下方原位拼出与 C 结构体 `ExitState` 字节对齐的帧（x86-64 顺势将最初两个 `push imm8` 槽位覆写成 `r14`/`r15`），让 C 侧直接按 RID 下标索引零搬运读取。

### 3.2 `lj_trace_exit` 到 `lj_snap_restore` / `snap_unsink` 的八步受保护恢复

进入 `lj_trace_exit()`（`src/lj_trace.c:891-979` [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)）后，侧退恢复按八步有序执行：

![Guard失配后八步无缝恢复：从出口桩到解释器续跑](assets/10-allocation-sinking-snapshot-exit/fig-06.svg)

1. **异常接管与栈检退回**：若 `J->exitcode != 0`，先暂存栈顶错误对象 `exiterr`；在启用 `EXITSTATE_CHECKEXIT` 的平台上，若 `J->exitno == T->nsnap`（子 Trace 入口栈检失败），直接重定向回 `T->ir[REF_BASE].op1`/`op2` 对应的父快照。
2. **受保护调用 `lj_snap_restore()`**：经 `lj_vm_cpcall(L, NULL, &exd, trace_exit_cp)`（`src/lj_trace.c:840-849, 926-928`）包住快照恢复，捕获扩栈或 `snap_unsink()` 分配时的 OOM/栈溢出异常并转为负错误码返回。
3. **预置 `cframe` PC 与按需扩栈**：`lj_snap_restore()`（`src/lj_snap.c:945-1034` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c)）先写 `cframe` PC（非返回/尾调用取 `pc + 1`），再检查 `L->base + snap->topslot >= tvref(L->maxstack)` 调 `lj_state_growstack()`。历史事故 `LuaJIT#1196`（2024 年 4–8 月 [[29]](https://github.com/LuaJIT/LuaJIT/issues/1196)）即源于扩栈抛错时 `cframe` PC 链与部分恢复栈不一致，后经 `86e7123bb1` 修正。
4. **逐槽还原与下沉对象去重**：跳过 `SNAP_NORESTORE` 项；遇 `ir->r == RID_SUNK` 先在 `0 .. n - 1` 中查同 `ref` 项，命中则 `copyTV()` 保持对象身份严格相等，首次遇见则调 `snap_unsink()`。
5. **值还原层级（`snap_restoreval` / `snap_restoredata`）**：`snap_restoreval()`（`src/lj_snap.c:698-763`）按常量 `lj_ir_kvalue()` → `rfilt` 重命名查表 → `ex->spill[]` → `ex->gpr[]`/`ex->fpr[]` → 下沉 `IR_CONV(NUM_INT)` 递归转浮点顺序取值；FFI 原始字节由 `snap_restoredata()`（`src/lj_snap.c:767-829`）按 1/2/4/8 B 写入目标地址。
6. **对象现场物化（`snap_unsink`）**：见 `src/lj_snap.c:833-942`。对表（`IR_TNEW`/`IR_TDUP`）调 `lj_tab_new()`/`lj_tab_dup()` 分配白表并回放 `ir + 1 .. snap->ref` 间全部归属的 `RID_SINK` 存储（`IRFL_TAB_META` 特判 `IR_KNULL` 置空元表，普通键调 `lj_tab_set()`，新生白表免写屏障）；对 FFI（`IR_CNEW`/`IR_CNEWI`）查 `lj_ctype_info()`，遇定长 VLA 改取常量 `T->ir[ir->op2].i` 覆盖 `sz` [[23]](https://github.com/LuaJIT/LuaJIT/commit/5087291e7e)，调 `lj_cdata_newx()` 分配后按 `IR_ADD` 常量字节偏移回放 `IR_XSTORE`。
7. **帧基址收尾、`GC`/`hotside` 与 `MULTRES` 返回**：GC64 累加 `L->base += (map[nent + LJ_BE] & 0xff)` 并按退出字节码设置 `L->top`。返回 `lj_trace_exit()` 后，若因 `GCSatomic`/`GCSfinalize` 侧退则推进 `lj_gc_step(L)`，否则调 `trace_hotside()`；最终为多返回值字节码返回 `MULTRES`，为 `BC_JLOOP` 特殊返回/迭代指令返回 `-17` 保障解释器前进。
8. **切回解释器与异常二分定位**：`->vm_exit_interp` 恢复寄存器并派发 `PC` 处字节码；若原生栈需做异常展开，`lj_trace_unwind()`（`src/lj_trace.c:983-1015`）对单调递增的 `snap[mid].mcofs` 做最右二分查找定位 `exitno`。

### 3.3 热度达标后的三遍侧迹重放与热修补

当 `trace_hotside()`（`src/lj_trace.c:804-816`）累计 `++snap->count >= hotexit`（默认 10，`tryside = 4`、`maxside = 100` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)）后，侧迹入口首先运行 `lj_snap_replay()`（`src/lj_snap.c:508-689` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c)），分三遍承接父快照状态与未物化对象：

![侧迹三遍重放与热修补：下沉对象跨迹零栈移交](assets/10-allocation-sinking-snapshot-exit/fig-08.svg)

1. **第一遍：承接常规父槽并标记下沉空洞**。用 64 位 `BloomFilter seen` + `snap_dedup()` 去重多槽共享引用；常量经 `snap_replay_const()` 复刻；父 Trace 已占寄存器/溢出槽的引用发 `IR_SLOAD(s, IRSLOAD_INHERIT | IRSLOAD_PARENT)`；未分配物理位置的下沉项（`!regsp_used(ir->prev)`）置 `pass23 = 1` 并将槽号暂存 `J->slot[s]`。
2. **第二遍：头部集中发射依赖 `IR_PVAL`**。为满足后端 `lj_snap_regspmap()`（`src/lj_snap.c:408-441`）对 `IR_SLOAD(PARENT)` 与 `IR_PVAL` 连续排布于 `REF_FIRST` 头部的约束，第二遍统一扫描每个 `RID_SUNK` 对象，校验 `irm_op1/op2 == IRMref` [[25]](https://github.com/LuaJIT/LuaJIT/commit/9bdfd34dcc) 后经 `snap_pref()` 集中发出其自身操作数及全部下沉存储值 `irs->op2` 对应的 `IR_PVAL`（穿透下沉 `IR_CONV`）。
3. **第三遍：重放分配存储、去重 `IR_NEWREF` 并补发 `IR_GCSTEP`**。按原序重新发射 `TNEW`/`TDUP`/`CNEW`/`CNEWI` 及 `RID_SINK` 存储（多槽复用同对象直接查 `J->slot` 去重，`IR_NEWREF` 查 `J->chain[IR_NEWREF]` 防止重复插键触发 `LuaJIT#1128` [[26]](https://github.com/LuaJIT/LuaJIT/issues/1128)，`IR_CNEW` 同步重放 `IR_XBAR`）。随后拍下子 Trace 初始快照 #0，若 `pass23` 为真则紧随其后补发 `IR_GCSTEP` 防止分配跳过 GC 步进。

重放进子 Trace 的分配随后还会再过一遍 `lj_opt_fwd` 与 `lj_opt_sink()`：只要子 Trace 同样没有让对象真正逃逸，它就会被二次下沉，全程零堆分配。汇编期 `lj_asm.c:2232-2248` [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c) 调 `lj_snap_regspmap()` 将父寄存器抄进 `as->parentmap` 并设为 `REGSP_HINT`，令子 Trace 直接沿用父寄存器零栈移交；落地前再由 `lj_asm_patchexit()`（x86-64 见 `src/lj_asm_x86.h:3127-3164` [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)，ARM64 见 `src/lj_asm_arm64.h` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)）跳过入口栈检查与 `lj_gc_step_jit` 出口，把父 Trace 指向 `exitstub_addr` 的条件跳转原地热改为子 Trace 入口，永久绕开 `vm_exit_handler` 与 `snap_unsink()`。

---

## 4. 架构对比与演进：逃逸分析、标量替换与分支实现差异

### 4.1 主流 JIT 逃逸优化路线横向对比

| 维度 | LuaJIT 2.1 Allocation Sinking | HotSpot C2 Escape Analysis | V8 TurboFan Escape Analysis | GraalVM Partial Escape Analysis (PEA) |
|---|---|---|---|---|
| 编译单元与 IR | 线性 Trace（单路径 + Guard） | 方法级 Sea-of-Nodes 图 IR | 方法级 Sea-of-Nodes 图 IR | 方法级 High-Level 图 IR（CFG + 虚拟状态） |
| 低频逃逸分支处理 | 热路径照常下沉，冷侧退 `snap_unsink` 现场物化 | 保守全局判定：任一分支逃逸即整体放弃 | 依赖整体不逃逸或去优化守卫 | 按路径跟踪 `VirtualObjectState`，仅在逃逸分支插物化 |
| 核心实现体量 | `lj_opt_sink.c` 264 行 + `lj_snap.c` 1,039 行 | `escape.cpp`/`macro.cpp` 数千行连接图求解 | 独立 EscapeAnalysis Pass 与 VirtualObject 跟踪 | Virtualizer + CFG 汇合点状态交并，数千行基础设施 |
| 编译期代价 | 两趟线性扫 + 轻量 `PHI` 收敛，`work = 64` 硬帽 | 连接图多轮迭代，依赖后台编译线程 | 额外图遍，仅顶层 Tier 启用 | 需在每个 CFG 汇合点对齐虚拟状态 |
| 支持载体与边界 | `TNEW`/`TDUP`/`CNEW`/`CNEWI`；需常量键、定长 VLA、对称 `PHI` | 任意定长对象与小数组 | 固定 HiddenClass 对象，字典模式失效 | 任意对象，支持嵌套虚拟对象递归物化 |

与 LuaJIT 最神似的是 GraalVM PEA：二者均允许热路径无视冷分支逃逸实现零分配。区别在于载体——Graal 在带汇合边的 CFG 上维护显式虚拟对象表，LuaJIT 借线性 Trace 与既有稀疏 Snapshot 零附加结构即拿到等价收益，代价是不支持动态键下沉、不支持子表存入临时父表的嵌套下沉，也不支持动态尺寸 VLA 下沉。

### 4.2 官方 `LuaJIT` 与 `openresty/luajit2` 分支差异

逐行核对官方 `LuaJIT b82d612fe6` 与 `openresty/luajit2 v2.1-20261117` [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_sink.c) [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_snap.c) 的 `lj_opt_sink.c` 和 `lj_snap.c`，核心机制及历史修复（`a01602a826`、`9bdfd34dcc`、`1761fd2ef7`、`85b4fed0b0`、`86e7123bb1`）均已对齐，但存在一处高危同步窗口差：

- **上游 `LuaJIT b82d612fe6`**：已合入 2026 年 11 月的 `5087291e7e` [[23]](https://github.com/LuaJIT/LuaJIT/commit/5087291e7e)，在 `sink_mark_ins()` 拦截非常量尺寸 VLA 并在 `snap_unsink()` 读取定长 VLA 的常量 `op2`。
- **`openresty/luajit2 v2.1-20261117`**：尚未同步该补丁，其 `snap_unsink()` 仍把 `lj_ctype_info()` 返回的 `sz` 直接传给 `lj_cdata_newx()`。热路径使用 FFI VLA 的 OpenResty 集群需核对合入进度。

---

## 5. 公开事故复盘与网关下沉收益算例

Allocation Sinking 与 Snapshot 恢复横跨前端、中端、后端与运行时四层隐式契约，违背不变量往往潜伏至冷侧退或侧迹重放时爆发。以下复盘三起上游【公开事故】，再用一起【示意】网关算例给出量化边界。

### 5.1 【公开事故】LuaJIT#1547（2026-11）：下沉定长 FFI VLA 触发 32 位整数回绕与堆越界写

- **背景与现象**：2026 年 11 月 `bycruz` 报告 `LuaJIT#1547` [[22]](https://github.com/LuaJIT/LuaJIT/issues/1547)：热循环中创建常量长度 FFI VLA（如 `ffi.new("int32_t[?]", 32)`）并写字段，冷侧退经 `snap_unsink()` 物化时触发堆越界写（ASan `heap-buffer-overflow`）。
- **源码根因与复现**：VLA 类型带 `CTF_VLA`，模板尺寸为 `CTSIZE_INVALID = 0xffffffff`，真实字节数 128 B（`32 × 4 B`）挂在 `IR_CNEW` 的 `op2`。旧版 `snap_unsink()` 漏读 `op2`，将 `0xffffffff` 传入 `lj_cdata_newv()`（`src/lj_cdata.c:29-59` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c)）。GC64 下 `extra = 8 + 16 = 24 B`，32 位 `MSize` 回绕：
  $$
  (\text{extra} + \text{sz}) \bmod 2^{32} = (24 + \text{0xffffffff}) \bmod 2^{32} = 23\text{ B}
  $$
  本应分 152 B 却只分 23 B，随后回放 `IR_XSTORE` 向后越界 129 B 踩坏相邻堆块。
- **上游修复**：`5087291e7e` [[23]](https://github.com/LuaJIT/LuaJIT/commit/5087291e7e) 在 `sink_mark_ins()` 拦截动态 VLA 并在 `snap_unsink()` 读 `T->ir[ir->op2].i`。`openresty/luajit2 v2.1-20261117` 仍早于该修复 [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_snap.c)，建议改用定长 `int32_t[32]` 或升级。

### 5.2 【公开事故】LuaJIT#1132（2023-12）：`lj_snap_replay` 误将 `IR_TNEW` 字面量 `asize = 32762` 判作常量 `IRRef`

- **背景与现象**：2023 年 12 月 Peter Cawley 提交 `LuaJIT#1132` [[24]](https://github.com/LuaJIT/LuaJIT/issues/1132)：热路径调用 `table.new(0x7ff9, 0)` 建可沉表并在热侧退进 `lj_snap_replay()` 时，触发断言失败或将浮点常量误作 `GCobj` 崩溃。
- **源码根因与复现**：Lua 1-based 数组额外留槽 0，使 `IR_TNEW` 字面量 `op1` 为 `asize = 32,762`，恰好落于 `REF_BIAS = 32,768` 下方 6 槽（常量区 `[T->nk, 32767]`）。旧版 `lj_snap_replay()` 未查 `lj_ir_mode[ir->o]` 区分 `IRMlit`/`IRMref`，直接拿 `op1 >= T->nk` 猜引用，将 -6 号槽浮点常量 `0.5029296875` 误认作 `IR_KGC`。
- **修复与姊妹缺陷**：`9bdfd34dcc` [[25]](https://github.com/LuaJIT/LuaJIT/commit/9bdfd34dcc) 在第二、三遍补 `irm_op1/op2 == IRMref` 校验。同月 `LuaJIT#1128` [[26]](https://github.com/LuaJIT/LuaJIT/issues/1128) 则揭露重放同键复写时重复发射 `IR_NEWREF` 静默返回 `-1` 取代 `0`（`1761fd2ef7` 借 `J->chain[IR_NEWREF]` 去重修复）。

### 5.3 【公开事故】LuaJIT#1147（2024-01）：下沉 `setmetatable(t, nil)` 的 `IR_KNULL` 击穿 `snap_unsink` 引发 SIGSEGV

- **背景与现象**：2024 年 1 月 `pwnhacker0x18` 提交 `LuaJIT#1147` [[27]](https://github.com/LuaJIT/LuaJIT/issues/1147)：热路径对可下沉临时表执行 `setmetatable(t, nil)` 后经侧退物化，进程在 GC 遍历或 `lj_tab_getstr()` 处发生 `SIGSEGV`。
- **源码根因与修复**：`setmetatable(t, nil)` 生成下沉的 `IR_FSTORE(FREF(t, IRFL_TAB_META), IR_KNULL)`。旧版 `snap_unsink()` 对 `IRFL_TAB_META` 直接调 `snap_restoreval()` 再解引用 `tabV(&tmp)`，既违背 `snap_restoreval()` 禁止还原 `IR_KNULL` 的断言，又在发布版往 `t->metatable` 写入非法指针；`snap_replay_const()` 亦漏掉 `IR_KNULL`。commit `85b4fed0b0` [[28]](https://github.com/LuaJIT/LuaJIT/commit/85b4fed0b0) 在两处补齐 `IR_KNULL` 处理并对空元表执行 `setgcrefnull(t->metatable)`。

### 5.4 【示意】100,000 req/s 网关热路径临时表与 FFI 结构体六档下沉算例

下面构造一起【示意】网关算例（对象字节数按 GC64 源码结构精确计算，延迟参数为单核基准假设，全部数值由 `calc/10.py` 复算）：某 OpenResty Worker 处理 100,000 req/s 流量，单请求在评分热路径创建 1 张 4 键临时哈希表（`GCtab 64 B + 4 × Node 96 B = 160 B`）与 1 个 16 B 负载 FFI 结构体（`GCcdata 16 B + 16 B = 32 B`），合计 192 B/req（不沉时 19.20 MB/s / 18.31 MiB/s）。模型取热路径零分配 45 ns、侧退物化 680 ns、关下沉 JIT 310 ns、动态键破表沉 245 ns、纯解释器 1,450 ns：

![六档运行模式对比：下沉消除与侧退率决定分配成本](assets/10-allocation-sinking-snapshot-exit/fig-09.svg)

| 模式 | 说明 | 热路径堆分配率 | 单请求耗时（ns） | 堆分配速率（MB/s / MiB/s） | 单核 CPU 占用 |
|---|---|---:|---:|---:|---:|
| M1 | 纯解释器（`-joff`） | 100% | 1,450.00 | 19.20 / 18.31 | 14.50% |
| M2 | 开 JIT 关下沉（`-O-sink`） | 100% | 310.00 | 19.20 / 18.31 | 3.10% |
| M3 | 动态键破沉（表未沉 / FFI 已沉） | 100%（仅表） | 245.00 | 16.00 / 15.26 | 2.45% |
| M4 | 开下沉 + 20% 侧退物化（侧迹未成） | 20% | 172.00 | 3.84 / 3.66 | 1.72% |
| M5 | 开下沉 + 1% 侧退物化（真冷路径） | 1% | 51.35 | 0.19 / 0.18 | 0.51% |
| M6 | 开下沉 + 0% 热路径逃逸 | 0% | 45.00 | 0.00 / 0.00 | 0.45% |

三组关键比率决定线上取舍：
1. **下沉杠杆**：M6 较 M2 再提速 6.89 倍（较 M1 提速 32.22 倍），并把 19.20 MB/s 短命 GC 分配归零。
2. **动态键隐形代价**：M3 仅因一处 `ctx[field] = val` 破坏表下沉，耗时即较 M6 放大 5.44 倍（45 ns → 245 ns）。
3. **侧退率拐点**：1% 侧退（M5）相对理想零逃逸（M6）仅抬升 1.14 倍（51.35 ns vs 45 ns）；但 20% 且无法热焊侧迹的侧退（M4）会把耗时放大至 3.82 倍（172 ns），必须先消除侧迹中止原因或前置隔离逃逸分支。

---

## 6. 生产排障与调优 Runbook

- [ ] **用 `luajit -jdump=is` 确认下沉**：核对 `TNEW`/`TDUP`/`CNEW`/`CNEWI` 左侧为 `{sink`、关联存储为 `{%04d` [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua) [[21]](https://luajit.org/running.html)；若出现物理寄存器或 `[x]`，按五关排查。
- [ ] **疑似下沉错算先用 `-O-sink` 二分**：`-joff` 正常而 `-O3` 异常时试 `-O-sink`，恢复即锁定 `lj_opt_sink.c` / `lj_snap.c`。
- [ ] **消除动态键与嵌套临时表**：将 `t[dynamic_key] = v` 改常量键或 FFI 结构体，避免 `sink_checkalloc()` 拒沉；勿把短命子表存入临时父表。
- [ ] **保持循环 `IR_PHI` 字段写入对称**：统一循环前置段与循环体对 carried 对象的变体字段数，防止 `sink_remark_phi()` 因 `irl->prev != irr->prev` 撤沉。
- [ ] **消除跨 `IR_LOOP` 的 `IR_TBAR` 与 `IRFL_TAB_META`**：循环外建表、循环内写 GC 引用无法走 `barrier_tnew_tdup` 消屏障；将建表移入循环内或改用复用池。
- [ ] **禁热路径动态 VLA 并核验 `#1547` 基线**：确认含 `ffi.new("T[?]", n)` 的 `openresty/luajit2` 节点已合入 `5087291e7e`（`v2.1-20261117` 未含 [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_sink.c) [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_snap.c)），或改定长 C 数组。
- [ ] **核验旧基线含 `#1132`/`#1128`/`#1147`/`#1196`**：涉大 `table.new(N, 0)`、同键复写、`setmetatable(t, nil)` 或深递归栈边界的集群，核对 `9bdfd34dcc`、`1761fd2ef7`、`85b4fed0b0` 与 `86e7123bb1`。
- [ ] **监控 `LJ_TRERR_SNAPOV` 与 x86-64 512 出口硬限**：`-jv` 报 `too many snapshots` 时先收敛分支再调 `-Omaxsnap`；x86-64 共享桩最多 16 组 512 个桩位，单条 Trace `nsnap >= 512` 即触发 `LJ_TRERR_SNAPOV`（有效出口 0..510）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)。
- [ ] **定位高频未热焊侧退**：排查反复在同 `trace:exitno` 退出却耗尽 4 次 `tryside` 的点位，移走侧退后的 NYI 调用以恢复 `lj_asm_patchexit()` 直跳。
- [ ] **治理高侧退率 `snap_unsink()` 毛刺**：超 15%–20% 请求落入无法成迹的冷退时，物化会使延迟放大 3–4 倍，应前置隔离逃逸分支或改表复用。
- [ ] **排查 `IR_RENAME` 引起的批量落栈**：`-jdump=im` 中若快照附近密集出现 `RENAME` 与栈溢出，缩减跨 Guard 活变量减轻 `asm_snap_checkrename()` 冲突。
- [ ] **留意侧迹 `pass23` 补发的 `IR_GCSTEP`**：继承 `RID_SUNK` 的极短高频侧迹会在快照 #0 后插 `IR_GCSTEP`，观测到微停顿时减少跨迹逃逸的临时对象。

---

## 延伸阅读

- **前导篇**：[LJT-09｜Trace JIT 编译与机器码生成｜线性双向 SSA IR、FOLD/CSE/DCE、循环剥离与 LICM 优化](./09-ssa-ir-opt-fold-cse-loop.md)——`FOLD`/`CSE`/`FWD`/`DCE` 与循环剥离 `IR_PHI` 前置管道。
- **后端篇**：[LJT-11｜Trace JIT 编译与机器码生成｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md)——`RID_SINK`/`RID_SUNK`、`IR_RENAME` 与逆向寄存器分配。
- **调优篇**：[LJT-12｜Trace JIT 编译与机器码生成｜NYI 列表、Trace Abort 机制与 JIT 性能诊断调优](./12-nyis-trace-aborts-jit-tuning.md)——侧迹中止与高侧退率的常见 NYI 陷阱。
- **FFI 篇**：[LJT-15｜FFI 外部函数接口｜CType 类型系统、GCcdata 布局与 C 解析器](./15-ffi-ctype-cdata-cparser.md)——`GCcdata`/`GCcdataVar`、`CTF_VLA` 与 `lj_cdata_newv()` 分配路径。
- **跨语言对照**：[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)（HotSpot C2 逃逸分析）、[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)（CPython 3.15 Tier 2 侧退与帧重建）。

---

## 参考文献

[1] LuaJIT Project. `src/lj_opt_sink.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c)

[2] LuaJIT Project. `src/lj_snap.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.c)

[3] LuaJIT Project. `src/lj_snap.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_snap.h)

[4] LuaJIT Project. `src/lj_jit.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)

[5] LuaJIT Project. `src/lj_trace.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[6] LuaJIT Project. `src/lj_asm.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c)

[7] LuaJIT Project. `src/lj_asm_x86.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[8] LuaJIT Project. `src/lj_asm_arm64.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)

[9] LuaJIT Project. `src/lj_target.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target.h)

[10] LuaJIT Project. `src/lj_target_x86.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_x86.h)

[11] LuaJIT Project. `src/lj_target_arm64.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_arm64.h)

[12] LuaJIT Project. `src/vm_x64.dasc` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)

[13] LuaJIT Project. `src/vm_arm64.dasc` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)

[14] LuaJIT Project. `src/lj_opt_fold.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)

[15] LuaJIT Project. `src/lj_cdata.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c)

[16] LuaJIT Project. `src/jit/dump.lua` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/dump.lua)

[17] OpenResty Project. `openresty/luajit2` `src/lj_opt_sink.c` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_sink.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_sink.c)

[18] OpenResty Project. `openresty/luajit2` `src/lj_snap.c` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_snap.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_snap.c)

[19] Mike Pall / Tarantool Wiki. LuaJIT Allocation Sinking Optimization (2012) [https://github.com/tarantool/tarantool/wiki/LuaJIT-Allocation-Sinking-Optimization](https://github.com/tarantool/tarantool/wiki/LuaJIT-Allocation-Sinking-Optimization)

[20] Mike Pall. LuaJIT 2.0 intellectual property disclosure (`lua-l`, Nov 2009) [http://lua-users.org/lists/lua-l/2009-11/msg00089.html](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)

[21] LuaJIT Official Docs. Running LuaJIT (`-O` flags and `-jdump`, 2026) [https://luajit.org/running.html](https://luajit.org/running.html)

[22] bycruz. `LuaJIT#1547`: Unsinking constant-size FFI VLA passes `CTSIZE_INVALID` to `lj_cdata_newv` (Nov 2026) [https://github.com/LuaJIT/LuaJIT/issues/1547](https://github.com/LuaJIT/LuaJIT/issues/1547)

[23] Mike Pall. LuaJIT commit `5087291e7e`: Fix unsinking of FFI VLA/VLS allocations (Nov 2026) [https://github.com/LuaJIT/LuaJIT/commit/5087291e7e](https://github.com/LuaJIT/LuaJIT/commit/5087291e7e)

[24] Peter Cawley (`corsix`). `LuaJIT#1132`: `lj_snap_replay` treats `TNEW` literal operand as constant `IRRef` (Dec 2023) [https://github.com/LuaJIT/LuaJIT/issues/1132](https://github.com/LuaJIT/LuaJIT/issues/1132)

[25] Mike Pall. LuaJIT commit `9bdfd34dcc`: Check `IRMref` before `snap_pref` in `lj_snap_replay` (Dec 2023) [https://github.com/LuaJIT/LuaJIT/commit/9bdfd34dcc](https://github.com/LuaJIT/LuaJIT/commit/9bdfd34dcc)

[26] Sergey Kaplun (Tarantool). `LuaJIT#1128`: Duplicate `IR_NEWREF` emission during `lj_snap_replay` returns stale value (Dec 2023) [https://github.com/LuaJIT/LuaJIT/issues/1128](https://github.com/LuaJIT/LuaJIT/issues/1128)

[27] pwnhacker0x18. `LuaJIT#1147`: SIGSEGV in `lj_tab_getstr` after `snap_unsink` mishandles `IR_KNULL` metatable store (Jan 2024) [https://github.com/LuaJIT/LuaJIT/issues/1147](https://github.com/LuaJIT/LuaJIT/issues/1147)

[28] Mike Pall. LuaJIT commit `85b4fed0b0`: Handle `IR_KNULL` in `snap_replay_const` and `snap_unsink` (Jan 2024) [https://github.com/LuaJIT/LuaJIT/commit/85b4fed0b0](https://github.com/LuaJIT/LuaJIT/commit/85b4fed0b0)

[29] Junlong Li / Peter Cawley. `LuaJIT#1196`: Partial snapshot restore on `lj_state_growstack` stack overflow corrupts `cframe` PC chain (2024) [https://github.com/LuaJIT/LuaJIT/issues/1196](https://github.com/LuaJIT/LuaJIT/issues/1196)

[30] XmiliaH. LuaJIT commit `a01602a826`: Add `work = 64` recursion cap to `sink_phidep` in `lj_opt_sink.c` (Jan 2022) [https://github.com/LuaJIT/LuaJIT/commit/a01602a826](https://github.com/LuaJIT/LuaJIT/commit/a01602a826)

---

上一篇：[LJT-09｜Trace JIT 编译与机器码生成｜线性双向 SSA IR、FOLD/CSE/DCE、循环剥离与 LICM 优化](./09-ssa-ir-opt-fold-cse-loop.md) · [目录](./README.md) · 下一篇：[LJT-11｜Trace JIT 编译与机器码生成｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md)
