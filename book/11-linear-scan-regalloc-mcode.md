# LJT-11｜Trace JIT 编译与机器码生成｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存

> 通用编译器后端通常需要活跃分析、冲突图或区间排序、溢出重写与指令发射四道工序，才敢把中间表示变成原生机器码。LuaJIT 2.1 借 Trace 线性无汇合拓扑，将整套后端压缩成单次逆序扫描：指令指针 `as->curins` 从 Trace 尾部倒扫向头部，机器码指针 `as->mcp` 从高地址向低地址倒长，首次遇引用即按混合成本分配寄存器、遇定义点立刻释放、常量与全局指针优先重物质化免落栈，并在同一趟内完成地址模式融合、循环 `PHI` 破环对齐与跨架构 MCode 事务提交。

## 导读 · 先给结论

经过 SSA IR 折叠、循环剥离与分配下沉后，一条热 Trace 进入最终成码关口 `lj_asm_trace()`（声明见 `src/lj_asm.h` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.h)）。决定机器码密度、寄存器溢栈率与线上 JIT 稳定性的，是逆向线性扫描分配器、x86-64/ARM64 差异化发射器与 MCode 可执行内存管理器三层协同。对照官方 LuaJIT 2.1（`b82d612fe6`）与 `openresty/luajit2`（`v2.1-20261117`）源码 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c) [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c) [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h) [[21]](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)，核心结论如下：

- **逆向单趟合并活跃分析、DCE 与成码**：`lj_asm_trace()` 从 `T->nins - 1` 倒扫至 `as->stopins`，原地把 `IRIns` 高 16 位 `prev` 改写为物理寄存器 `r` 与溢出槽 `s`（`RegSP`），零活跃区间数组、零显式 Liveness 遍；未被下游引用且无副作用的指令凭 `!ra_used(ir) && !ir_sideeff(ir)` 在成码期二次剪除。
- **混合成本 `RegCost` 让重物质化优先于溢栈**：寄存器池满时，`ra_evict()` 按 32 位成本值 `((ref + (isPHI ? 64 : 0)) << 16) | ref` 挑最小项，自然排成常量 < 循环不变量 < 变体 < `PHI`（+64 权重）；凡 `ref <= REF_BASE`（常量、`REF_BASE`、`ASMREF_L`）直接 `ra_rematk()` 重算而不消耗 256 槽（1,024 B）栈溢出区 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target.h)。
- **跨循环 `PHI` 对齐与 Side Trace 合并靠 Hint + `IR_RENAME` 兜底**：`asm_phi()` 保留至少 1 个空闲非 `PHI` 槽防死锁，并用 Hint 引导零复制对齐；冲突或成环时由 `asm_phi_shuffle()` / `asm_phi_break()` 调 `ra_rename()` 逆向插移动并在 IR 尾追加 `IR_RENAME`——95% Trace 零 `RENAME`、3% 仅 1 条落入预留空槽，全量仅约 2% 需重汇编。
- **x86-64 与 ARM64 在寄存器池、退出口桩与窥孔策略上分叉**：x86-64 GC64 仅 14 GPR + 16 XMM（30 槽，32 位 `RegSet`），用 `bswap` 优先低 8 槽省 REX 前缀、共享 32×16=512 槽底端桩、128 B 小循环二次 16 B 对齐与 512 B 长度解码表补丁；ARM64 具 27 GPR + 32 D（59 槽，64 位 `RegSet`），用每 Trace 尾段私有桩、`emit_lso()` 窥孔 `LDP`/`STP` 合并与逐字位掩码补丁。
- **MCode 内存受相对跳距、W^X 保护与默认 2 MiB 上限约束**：每块默认 `sizemcode = 64` KiB，低端存 16 B `MCLink` + 60 B DWARF2 展开模板，高端倒长机器码；默认 `LUAJIT_SECURITY_MCODE = 1` 严守 `MCPROT_RW` ↔ `MCPROT_RX` 切换，macOS Hardened Runtime 经 `LUAJIT_ENABLE_OSX_HRT` 切入 `MAP_JIT` + `pthread_jit_write_protect_np`；上游 `maxmcode = 2,048` KiB（32 块）极易在大型网关触发 `flushall`，`openresty/luajit2` 将默认值升至 40,960 KiB（40 MiB），2025 年 `68354f4447` 以跨窗间接退出口终结困扰多平台八年的 `LJ_TRERR_MCODEAL` [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.h) [[28]](https://github.com/LuaJIT/LuaJIT/commit/68354f444728ef99bb51bb4d86e8f1b40853a898) [[29]](https://github.com/LuaJIT/LuaJIT/issues/1334)。

![逆向单趟后端：砍掉三遍前端分析，从尾到头一次成码](assets/11-linear-scan-regalloc-mcode/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | 逆向单趟寄存器分配、`RegSP`/`RegCost`、`ra_rematk` 重物质化与快照弱引用 | `lj_asm.c`、`lj_asm.h`、`lj_target.h` | `fig-02`、`fig-03` |
| 第 2 章 | `PHI` 跨循环对齐破环、Side Trace 三趟合并与 `asm_fuseahuref`/`asm_fusexref` 融合 | `lj_asm.c`、`lj_asm_x86.h`、`lj_asm_arm64.h` | `fig-04`、`fig-05` |
| 第 3 章 | x86-64 与 ARM64 寄存器启发式、退出口桩、循环对齐、`LDP`/`STP` 窥孔与 `patchexit` | `lj_target_x86.h`、`lj_target_arm64.h`、`lj_emit_x86.h`、`lj_emit_arm64.h` | `fig-06` |
| 第 4 章 | MCode 双向剖面、`LJ_TARGET_JUMPRANGE` 探址、W^X `mprotect` 与 macOS `MAP_JIT` | `lj_mcode.c`、`lj_mcode.h`、`lj_err.c`、`lib_jit.c`、`lj_arch.h` | `fig-07`、`fig-08` |
| 第 5 章 | 3 起后端与 MCode 公开事故复盘 + 1 起高并发网关 Worker MCode 三档容量算例 | `LuaJIT#1016/#1031`、`#1056`、`#285`、`calc/11.py` | `fig-09` |
| 第 6 章 | 12 条后端 Abort 诊断、`-jdump=m` 审计与 MCode 内存参数治理 Runbook 清单 | `-jv`、`-jdump=im`、`-O-fuse`、`-Osizemcode`/`-Omaxmcode` | 12 条检查项 |

---

## 1. 逆向单趟寄存器分配：一次倒扫同时完成活跃分析、分配与成码

在通用编译器后端中，Chaitin/Briggs 图着色器（如 GCC IRA、早期 HotSpot C2）需在 CFG 上迭代求 LiveIn/LiveOut，再建 $`O(V^2)`$ 冲突图并多轮着色与插溢栈代码；Poletto 与 Sarkar 提出的正向线性扫描算法（LSRA）省去了冲突图，却仍需单独跑一遍活跃分析以收集排序后的 `[start, end]` 区间，再单独执行指令发射。LuaJIT 2.1 在 `src/lj_asm.c` 里用单个倒序 `for` 循环同时完成这三步 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c)。

### 1.1 Trace 线性拓扑为何省去独立 Liveness 遍

函数级编译面对任意 `if/else` 汇合，正向扫到变量定义点时无从预知它何处死亡。LuaJIT Trace 则是无分支汇合的单行道：失配路径全由带快照 Guard 侧退，唯一回边是循环尾回到 `IR_LOOP`，且线性 SSA 下标严格满足支配序（任意操作数 `op < ref`）。将扫描调转为从尾向头，活跃性分析自动退化为两件即时动作：

1. **首遇引用即活跃起点（正向最后使用点）**：倒扫遇某指令读取 `op1` 且 `ra_noreg(IR(op1)->r)` 为真，说明尾部代码再无对该值的引用，此刻即为正向执行的最后一次使用；分配器当场为其指派物理寄存器。
2. **抵达定义点即活跃终点（正向唯一定义点）**：倒扫推进到 `as->curins == op1` 时，全部下游使用已处理完毕；发射该指令后调用 `ra_free(as, dest)` 即刻归还寄存器。

与此同时，机器码写入指针 `as->mcp` 从已预留 MCode 块的高地址 `as->mctop` 朝低地址 `as->mcbot` 递减书写，先扫的后继指令落在高地址、后扫的前驱指令落在低地址，最终正向执行时指令序恰好与 SSA 拓扑序对齐。

![IR与MCode双指针逆扫：遇引用即分配，遇定义即释放](assets/11-linear-scan-regalloc-mcode/fig-02.svg)

倒序成码顺手带来免费的二次死代码消除（DCE）。分配下沉把未逃逸对象标成 `RID_SINK`、指令融合吞掉内层寻址后，主循环只需一行判空即可零开销跳过：

```c
/* LuaJIT/src/lj_asm.c:2566-2580 (b82d612fe6) */
for (as->curins--; as->curins > as->stopins; as->curins--) {
  IRIns *ir = IR(as->curins);
  asm_snap_prev(as);
  if (!ra_used(ir) && !ir_sideeff(ir) && (as->flags & JIT_F_OPT_DCE))
    continue;  /* Dead-code elimination can be soooo easy. */
  if (irt_isguard(ir->t))
    asm_snap_prep(as);
  checkmclim(as);
  asm_ir(as, ir);
}
```

只要某无副作用指令在后继代码和快照中均未被分配寄存器或溢栈槽（`!ra_used(ir)`），倒扫经过时直接 `continue`，连地址融合吞掉的 `AREF`/`FLOAD` 都无需显式标记删除。

### 1.2 `ASMState`、`RegSP` 原地复用与四组位图

全部后端状态收容在栈上结构体 `struct ASMState`（`src/lj_asm.c:41-112`），全程零堆分配活跃区间：

1. **原地复写 `IRIns.prev` 为 16 位 `RegSP`**：`lj_asm_trace()` 先借 `lj_trace_alloc()` 拷贝最终不可移动 IR 至 `J->curfinal->ir`，再由 `asm_setup_regsp()` 将每条指令的 16 位链指针 `prev` 原地改为 `REGSP_INIT`（`0x00ff`）或初始提示 `REGSP_HINT(r)`：低 8 位为物理寄存器 `ir->r`，高 8 位为溢栈槽号 `ir->s`。
2. **高比特区分真实槽与控制标记**：`src/lj_target.h:21-34` 规定，已分配物理寄存器号最高位为 0（可直接编入机器码免掩码）；最高位 `RID_NONE = 0x80` 置 1 时，低 7 位 `RID_MASK = 0x7f` 表达四类状态：`RID_INIT = 0xff`（未分配无提示）、`RID_SINK = 0xfe`（下沉对象）、`RID_SUNK = 0xfd`（已在快照登记，重汇编时复位为 `RID_SINK`），以及 `0x80..0xfc`（`ra_hashint(r)` 为真，低 7 位即期望寄存器 Hint）。
3. **四组位图 `RegSet` 驱动 $`O(1)`$ 集合操作**：用单个无符号整数位图（x86-64 为 32 位 `uint32_t`，ARM64 为 64 位 `uint64_t`）同时覆盖全部 GPR 与 FPR：`freeset` 管空闲集、`modset` 记循环内被改写的寄存器、`weakset` 记快照弱引用、`phiset` 记 `PHI` 锁定槽，`rset_picktop`/`rset_pickbot` 直接落到单条硬件位扫描指令。

按 `calc/11.py` 核算，`ASMState` 三个定长数组极为紧凑：`cost[RID_MAX]` 在 x86-64 上占 128 B、ARM64 上占 256 B；`phireg[RID_MAX]` 占 64 B / 128 B；Side Trace 继承映射 `parentmap[LJ_MAX_JSLOTS]`（250 槽）占 500 B，完整驻留 L1d 缓存。

### 1.3 混合成本 `RegCost`、`ra_rematk` 重物质化与 256 槽溢栈

`ra_allocref()`（`src/lj_asm.c:670-711`）在空闲集 `pick = as->freeset & allow` 非空时按三层启发式选槽：① 优先命中 Hint，即便目标槽被占，只要占用者满足 `emit_canremat()` 就立刻重算腾槽；② 对循环不变量（`ref < as->loopref && !irt_isphi(ir->t)`），优先从 `pick & ~as->modset` 自底向上（`rset_pickbot`）挑槽，避免与循环体自顶向下（`rset_picktop`）的分配流相撞；③ 在 `RID_NUM_GPR > 8` 的 64 位架构上，普通变体优先取 Callee-Save 槽（`pick & ~RSET_SCRATCH`）降低 C 调用驱逐成本。

当 `pick == 0` 触发 `ra_evict()` 时，逆向 SSA 中每个值的活跃终点正是其定义下标 `ref`，`ref` 越小意味着还需存活越久。LuaJIT 在 `src/lj_target.h:121-132` 将其扩展为 32 位混合成本 `RegCost`：

$$
\mathrm{RegCost}(\mathrm{ref}, t) = \bigl((\mathrm{ref} + \mathbb{I}[\mathrm{ISPHI}(t)] \cdot 64) \ll 16\bigr) \;|\; \mathrm{ref}
$$

高 16 位为加权得分、低 16 位即原 `IRRef1`。由于双向数组天然排成常量（`< 0x8000`）< 循环不变量 < 循环变体，再叠上 `REGCOST_PHI_WEIGHT = 64`，单次无分支加法自动排出四档驱逐序（见 `calc/11.py`）：常量 `K010`（`0x7ff67ff6`）< 不变量 `+12`（`0x800c800c`）< 变体 `+60`（`0x803c803c`）< `PHI` `+15`（`0x804f800f`）。`ra_evict()` 用展开宏线性找最小 `cost`，取低 16 位即得受害者；若受害者非常量且允许集内存在弱引用，则优先转踢弱引用。

![寄存器生命周期与驱逐阶梯：常量重物质化优先于溢栈](assets/11-linear-scan-regalloc-mcode/fig-03.svg)

`ra_restore()`（`src/lj_asm.c:468-486`）对受害者分两条路径处置：

- **零栈重物质化（`emit_canremat(ref)` 即 `ref <= REF_BASE`）**：覆盖全部常量、ARM64 `kref`、`REF_BASE`（重读 `g->jit_base`）与 `ASMREF_L`（重读 `g->cur_L`）。`ra_rematk()` 直接发射立即数加载或全局读指令，清 `ir->r = RID_INIT` 归还物理槽，零栈写开销。
- **256 槽栈溢出（`ra_spill()`）**：将栈帧溢出区切成每槽 4 B（`sps_scale(slot) = 4 * slot`）；64 位值按 `as->evenspill` 步进 2 取 8 B 对齐偶奇对，32 位值优先回填空洞 `as->oddspill`。若 `as->evenspill > 256`（超出 1,024 B 上限即 `ExitState.spill[256]`），抛 `LJ_TRERR_SPILLOV` 中止（全部后端错误码见 `src/lj_traceerr.h` [[17]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h)）。分完槽后保留原寄存器号为 Hint，非弱引用立刻逆向发射 `emit_spload`；待倒扫至定义点，`ra_dest()` 见 `ra_hasspill(ir->s)` 为真再补 `ra_save`（`emit_spstore`），正向执行恰好排成定义 → 落栈 → 复用 → 重载。

### 1.4 快照弱引用、双布隆过滤与 2% 重汇编兜底

某些值在 Trace 后续代码里已经死亡，却仍活在某个中间 Snapshot 里。`asm_snap_alloc1()`（`src/lj_asm.c:953-1012`）对此采用弱引用机制：遇下沉对象（`RID_SINK`/`RID_SUNK`）仅递归对其下沉存储的右值 `irs->op2` 分配位置；遇普通引用，若寄存器池有空位（或 FPR 有可重算 `KNUM`），分配寄存器后调 `ra_weak(as, r)` 标弱，池满则直接落栈 `ra_spill()` 绝不挤占热值。弱引用最关键的收益位于 `ra_restore()`：一旦被热指令抢槽，只给它记溢栈槽而不发 `emit_spload`（热路径不读该槽，只需定义点落栈供冷出口恢复）；若前驱热代码随后真正读取该值，`ra_alloc1()` 调 `ra_noweak()` 原地升强。

同一 Snapshot 下的多条 Guard 共用同一个 `exitno`，退出口看到的值位置须完全一致。`asm_snap_alloc1()` 用两个 64 位布隆过滤器 `snapfilt1`/`snapfilt2` 记录当前快照引用；后续同快照 Guard 进 `asm_snap_prep()` 时仅增量检查水位线 `snaprename..nins` 间新增的 `IR_RENAME`，命中 `asm_snap_checkrename()` 即强制 `ra_spill()` 并抹掉该重命名。由于 `J->curfinal->ir` 含被 MCode 引用的常量而不可原地扩容，`lj_asm_trace()` 在进入循环前预先多留 1 个空槽（`as->orignins` 填 `IR_NOP`）：源码统计 95% Trace 零 `RENAME`、3% 仅 1 条（落入空槽免扩容）、1.5% 有 2 条、0.5% 超 2 条——约 98% Trace 一遍过，仅约 2% 需在结尾释放旧 `curfinal` 并扩容重汇编。

---

## 2. 跨循环 `PHI` 对齐、Side Trace 合并与地址模式融合

逆向单趟处理直线段几乎零额外代价，但循环闭合处的 `IR_PHI`、Side Trace 与父 Trace 交接处以及多层访存折叠，考验着分配器的全局协调能力。

### 2.1 `asm_phi` 定槽、`asm_phi_shuffle` 重排与 `asm_phi_break` 破环

循环剥离后的 `IR_PHI(op1, op2)` 排在 Trace 最末尾：`op1` 为循环前初值，`op2` 为循环体新值。倒扫最先触及 `asm_phi()`（`src/lj_asm.c:1648-1682`）：它首先校验当前同类空闲集满足 `afree & (afree - 1)`（至少留 2 个空槽，确保每类寄存器池永远保留至少 1 个非 `PHI` 逃生槽用于破环），随后给 `op2` 分配物理槽 `r`、记入 `phiset` 与 `phireg[r] = op1`、给 `op1` 打 `IRT_MARK` 并写入 Hint `r`。若空槽不足则改走共用溢栈槽，复杂冲突情形抛出 `LJ_TRERR_NYIPHI`。

倒扫穿过循环体抵达 `IR_LOOP` 时，`asm_loop()` 清零 `sectref` 与 `fuseref`，并调用 `asm_phi_shuffle()`（`src/lj_asm.c:1492-1566`）对齐全部 `PHI` 左操作数：

```c
/* LuaJIT/src/lj_asm.c:1497-1532 (b82d612fe6, core loop) */
for (;;) {
  RegSet blocked = RSET_EMPTY, blockedby = RSET_EMPTY, phiset = as->phiset;
  while (phiset) {
    Reg r = rset_pickbot(phiset);
    IRIns *irl = IR(as->phireg[r]);
    Reg left = irl->r;
    if (r != left) {
      if (!rset_test(as->freeset, r)) {
        IRRef ref = regcost_ref(as->cost[r]);
        if (!ra_iskref(ref) && irt_ismarked(IR(ref)->t)) {
          rset_set(blocked, r);
          if (ra_hasreg(left)) rset_set(blockedby, left);
          left = RID_NONE;
        } else {
          ra_restore(as, ref);  /* Evict invariant blocking PHI reg. */
        }
      }
      if (ra_hasreg(left)) ra_rename(as, left, r);
    }
    rset_clear(phiset, r);
  }
  if (!blocked) break;
  if (!(as->freeset & blocked)) {
    asm_phi_break(as, blocked, blockedby, RSET_GPR);
    if (!LJ_SOFTFP) asm_phi_break(as, blocked, blockedby, RSET_FPR);
  }
}
```

这套并行赋值解算器按四路分流：目标槽 `r` 空闲时直接 `ra_rename(as, left, r)`（逆向发射 `mov left, r` 并在 IR 尾写 `IR_RENAME`）；被不变量挡住时直接 `ra_restore()` 夺槽；被另一 `PHI` 挡住时暂记 `blocked` 等链式解锁；全组互锁成环（如 `eax <-> edx`）时由 `asm_phi_break()` 借预留自由槽把环撬开。随后 `asm_phi_shuffle()` 还会将所有在循环内被改写过的循环不变量（`as->modset & ~(as->freeset | as->phiset)`）统一 `ra_restore()` 护在循环入口外；极少数未同步溢栈 `PHI` 由 `asm_phi_copyspill()` 在 `mcloop` 前做栈间拷贝，而循环外才溢栈的左 `PHI` 由 `asm_phi_fixup()` 在 Trace 头部补 `IR_RENAME`。

![跨循环PHI寄存器对齐：逆向重命名与破环回溯时序](assets/11-linear-scan-regalloc-mcode/fig-04.svg)

### 2.2 `asm_head_side` 三趟合并与 `LJ_TRERR_NYICOAL`

Side Trace 从父 Trace 的热 Guard 侧退衍生，头部是一串带 `IRSLOAD_PARENT` 标志的 `IR_SLOAD` 与 `IR_PVAL`。进入汇编前，`asm_setup_regsp()` 调 `lj_snap_regspmap()` 把父出口快照的 `RegSP` 填进 `as->parentmap[]`（超 250 槽即抛 `LJ_TRERR_NYICOAL`）并把父寄存器设成子 Hint。倒扫抵达 `as->stopins` 后，`asm_head_side()`（`src/lj_asm.c:1942-2112`）分三趟完成父子寄存器交接：

1. **Pass 1（直并 + 依赖采集）**：子寄存器与父 `RegSP` 同号则零指令直并并 `ra_free`；子溢栈无寄存器者打 `IRT_MARK` 留给 Pass 2；父溢栈子寄存器者置 `pass3 = 1`；其余登记进 `live` 位图，同时从父栈检查掩码 `pallow` 中清除所有活父寄存器与 `pbase`。
2. **Pass 2（子溢栈落地 + 栈差计算）**：算栈帧差 `spdelta = spadj - parent->spadjust`（负值归零不缩帧）；对打标子溢栈项，若父子槽偏移相等则跳过，否则从 `allow` 借临时寄存器 `ra_save()` 落栈——一旦 `allow` 同类位图为空，抛 `LJ_TRERR_NYICOAL`（`NYI: register coalescing too complex`）。
3. **Pass 3 与循环洗牌**：发 `emit_setvmstate` 与 `emit_spsub(as, spdelta)`，重载父溢栈至子寄存器，再循环把 `freeset & live` 搬往目标槽；遇置换环则从 `freeset & ~live & allow` 借临时槽 `ra_rename()` 破环（无空闲槽再抛 `NYICOAL`）。收尾若 `as->topslot > parent->topslot`，以保留的 `pallow` 发射 `asm_stack_check()`。

### 2.3 `mayfuse` 与 31 步无冲突窗口

逆向扫描天然提供「单次使用」判据：处理外层访存或算术时，若操作数 `ref` 满足 `ra_noreg(IR(ref)->r)`，说明其后全部代码都不再读取 `ref`，外层指令可直接吞掉 `ref` 并给更底层输入分槽；倒扫经过 `ref` 时 `!ra_used(ir)` 自动跳过。两重护栏守住边界（`src/lj_asm.c:130-133`、`lj_asm_x86.h:99-145`、`lj_asm_arm64.h:135-163`）[[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h) [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)：

1. **循环隔离 `fuseref`**：组装循环变体段时 `as->fuseref = as->loopref`（`-O-fuse` 时置 `FUSE_DISABLED`），防止把 `IR_LOOP` 前已外提的不变量拖回循环体；跨过 `IR_LOOP` 后归零恢复融合。
2. **有界冲突扫描 `CONFLICT_SEARCH_LIM = 31`**：`noconflict()` 仅向前最多检查 31 条 IR，确认无同名写（`ASTORE`/`HSTORE`/`FSTORE`/`XSTORE`）、`IR_NEWREF`、`IR_CALLS` 或第二个引用，超距即弃，锁死线性编译复杂度。

### 2.4 `asm_fuseahuref`、`asm_fusexref` 与 `asm_fuseload` 四级折叠

以热循环表数组累加 `sum = sum + t[i]` 对应的 `FLOAD t, TAB_ARRAY` → `AREF arr, i` → `ALOAD aref` → `ADD sum, aload` 为例，x86-64 后端四级折成单条指令：

1. **共置小表消除基址加载（`asm_fuseabase`）**：对 `IR_TNEW` 且 `op1 <= LJ_MAX_COLOSIZE`（16）且无 `IR_NEWREF` 的共置数组表，直接跳过 `FLOAD t->array`，把基址替换为表对象 `t` 加固定偏移 `sizeof(GCtab)`（64 B）。
2. **表/上值寻址折入 `x86ModRM`（`asm_fuseahuref`）**：`IR_AREF` 常量索引折成 `ofs += 8 * k`，变量索引编码为 `[base + idx * 8 + ofs]`（`XM_SCALE8`）；`IR_HREFK` 折成 `slot * sizeof(Node)`；GC64 下常量 `IR_UREFC` 与 `IR_TMPREF` 若距 `R14`（`RID_DISPATCH`）在 32 位偏移内，直接编为 `[r14 + dispofs]` 省掉基址寄存器。x86-64 在 `lj_asm_x86.h:186` 刻意用 `!LJ_64` 禁用 `t[i+1]` 偏移折叠，防止 32 位负索引零扩展进 64 位寄存器后偏移错址。
3. **FFI 指针与字符串偏移折叠（`asm_fusexref`）**：识别 `(base + (idx << b)) + ofs`（`b` 为 0..3）与 `idx + idx`（`XM_SCALE2`）一步入 SIB；遇 `IR_STRREF` 自动累加 `sizeof(GCstr)`。
4. **访存吞入算术与比较（`asm_fuseload`）**：`asm_fparith()`/`asm_intarith()` 将未占槽且无冲突的 `ALOAD`/`HLOAD`/`ULOAD`/`FLOAD`/`XLOAD`/`SLOAD`/`VLOAD` 转为伪寄存器 `RID_MRM`，`emit_mrm()` 直接发射 `addsd xmm0, [rax + rcx*8 + 0x40]`，四条 IR 与两个中间 GPR 全部消失。

![地址模式融合四级折叠：把四条IR压成单条原生访存](assets/11-linear-scan-regalloc-mcode/fig-05.svg)

---

## 3. x86-64 与 ARM64 双架构后端：变长 CISC 与定长 RISC 的工程分叉

同一份 `lj_asm.c` 在编译期静态包含目标架构的 `lj_asm_<arch>.h` 与 `lj_emit_<arch>.h`。对比服务器与终端最核心的两大 64 位目标——变长二操作数 CISC 的 x86-64 与定长三操作数 RISC 的 ARM64——可见后端在六大维度上的工程分叉。

![x86-64与ARM64后端六维对照：寄存器、桩与编码取舍](assets/11-linear-scan-regalloc-mcode/fig-06.svg)

### 3.1 寄存器池与分配启发式：30 槽省前缀 vs 59 槽三操作数自由

对照 `src/lj_target_x86.h` 与 `src/lj_target_arm64.h`（数字经 `calc/11.py` 核验）[[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_x86.h) [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_arm64.h)：

- **x86-64（System V ABI）**：16 GPR + 16 XMM 装入 32 位 `RegSet`。扣除 `RSP` 与 GC64 绑定分发表的 `R14`（`RID_DISPATCH`），可用 GPR 仅 14 个（非 GC64 为 15 个），合计 30 个可分配槽；`SPS_FIXED = 2`（8 B，非 GC64 为 4 槽 16 B）；`ExitState` 占 1,280 B。为避开高 8 号寄存器带来的 1 字节 REX 前缀，`lj_target_x86.h:120` 用 `lj_fls(lj_bswap(rs)) ^ 0x18` 先翻转字节序再挑高位，零分支优先选用 `EAX`–`EDI` 与 `XMM0`–`XMM7`。
- **ARM64（AArch64，强制 `LJ_GC64 = 1`）**：32 GPR + 32 D 启用 64 位 `RegSet`。扣除 `X18`、`FP`（`X29`）、`LR`（`X30`/`RID_TMP`）、`SP`（`X31`/`RID_ZERO`）与常驻 `global_State` 指针 `GL`（`X22`），可用 GPR 达 27 个，加 32 个浮点槽共 59 个可分配槽（接近 x86-64 两倍）；`SPS_FIXED = 4`（16 B）；`ExitState` 占 1,536 B。配合三操作数正交编码与 `ra_hintalloc()`/`ra_alloc2()`，基本免去为保源操作数而补 `mov`。

### 3.2 退出口桩的相反取舍：共享桩组 vs 每 Trace 尾段私有桩

- **x86-64：跨 Trace 共享于 `mcbot`，上限 512 出口**。`asm_exitstub_gen()`（`src/lj_asm_x86.h:9-48`）在 MCode 低端按每组 `EXITSTUBS_PER_GROUP = 32` 槽、槽距 4 B（2 B `jmp short` + 2 B `push imm8`）生成共享桩，最大前向短跳 `(2 + 2) * 31 - 2 = 122` B ≤ 127 B；组尾补 2 B 高字节 `push` 与 5 B 直接 `jmp`（超 ±2 GiB 时切 6 B RIP 相对间接跳，读取组 0 前预埋的 16 B 指针表），每组 133 B（直接）或 134 B（间接），16 组共排布 512 个桩位（`asm_exitstub_setup` 对 `nsnap >= 512` 报 `LJ_TRERR_SNAPOV`，单条 Trace 有效出口上限 511 个，编号 0..510），所有 Trace 共享，单条 Guard 仅需 6 B `jcc rel32`。
- **ARM64：每条 Trace 尾段私有桩**。ARM64 条件分支 `B.cc`/`CBZ`/`CBNZ` 仅具 ±1 MiB（`S19`）跳距，`TBZ`/`TBNZ` 更只有 ±32 KiB（`S14`），远端共享桩不可达。`asm_exitstub_setup()`（`src/lj_asm_arm64.h:51-77`）直接在每条 Trace 尾端贴身放置私有桩：每出口 1 条 4 B `BL` 指向桩头 3 条公共指令（`str lr,[sp]; bl lj_vm_exit_handler; movz w0, traceno`），若超 ±128 MiB 则切 4 条间接跳板（经 `GL` 读 `LJ_K64_VM_EXIT_HANDLER` 后调 `BLR_AUTH`，`arm64e` 自动编 `BLRAAZ`）。16 快照私有桩仅占 76 B（直接）或 80 B（间接），且因 `traceno` 已内置于桩头，`emit_setvmstate` 直接置空 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_emit_arm64.h)。

### 3.3 x86-64 专属打磨：`ra_left`、`asm_lea`、`flagmcp` 与 128 B 小循环二次对齐

`lj_asm_x86.h` 与 `lj_emit_x86.h` 针对二操作数破坏性语义与变长编码做了五处精细打磨 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_emit_x86.h)：

1. **`ra_left()` 零拷贝左操作数绑定**：发射 `add dest, right` 后调 `ra_left(as, dest, lref)`；若左操作数未占槽，直接以 `dest` 为 Hint 占槽免复制；已占它槽且为 `PHI` 时走 `ra_rename()`，否则才补 `mov dest, left`。
2. **`asm_lea()` 四操作数加法**：32 位 `IR_ADD` 遇两源已占槽或 `(a+b)+k` 二层加法时，用单条 `lea dest, [base + idx + ofs]` 替代 `mov + add` 并免改标志位。
3. **`flagmcp` 吞掉冗余 `test r, r`**：与 0 比较的 Guard 先写 `jcc + test r, r` 并记 `flagmcp = mcp`；若紧邻前驱是置标志的整数算术，`asm_intarith()` 匹配后直接回退 `mcp` 抹掉 `test` 并微调条件码（`L/NL` → `S/NS`）。
4. **128 B 小循环二次汇编与 16 B 对齐**：`asm_loop_fixup()`（`lj_asm_x86.h:2851-2893`）首遍按 5–6 B 近跳试编循环；若缩为短跳后循环体小于 128 B，立刻置 `as->realign = newloop`、设 `as->curins = as->stopins` 掐断首遍并回退 `RENAME`。重编时 `asm_tail_prep()` 在尾部填 `((intptr_t)realign) & 15` 个 `0x90`（`NOP`），将循环入口精准对齐 16 B 边界，回边缩成 2 B 短跳（`JMPs`/`JCCs`）。叠加 `asm_guardcc()` 对末尾 Guard 取反条件码（`invmcp`），把热继续路径变为条件回跳，每轮迭代再省一条无条件 `jmp`。
5. **超距 64 位常量驻留 `mcbot`**：GC64 下若常量指针既不在低 2 GiB 又距 `R14` 与 `RIP` 超 ±2 GiB，`emit_loadk64()` / `asm_fuseloadk64()` 将其 8 B 对齐追加到 `mcbot`（间隙填 `0xcc`），再走 `movsd xmm, [rip + ofs]` 省下 10 B `movabs`。

### 3.4 ARM64 专属打磨：五级常数合成、位域融合与 `emit_lso` 窥孔合并

`lj_emit_arm64.h` 与 `lj_asm_arm64.h` 充分利用 32 位定长指令集的规则性：

1. **五级常数梯队（`emit_loadk()` / `emit_loadk64()`）**：需要 2 条以上 `MOVZ`/`MOVN`+`MOVK` 时，依次试探 ① `emit_isk13()` 13 位循环位掩码逻辑立即数（单条 `ORR`）；② `emit_kdelta()` 搜索所有活跃常量槽与 `GL`，差值入 `K12` 即单条 `ADD`/`SUB` 派生；③ `emit_kadrp()` 走单条 `ADR`（±1 MiB）或 `ADRP + ADD`（±4 GiB）；④ 浮点优先 `FMOV_DI`（8 位 FP 立即数）与 `MOVI_DI`（全 `0x00`/`0xff` 字节）。
2. **`asm_fuseopm()`、位域与 FMA 融合**：第二源操作数免费携带桶形移位与 `SXTW`；`asm_fuseandshift()` 把掩码移位折成单条 `UBFM`；`asm_fuseorshift()` 把互补移位或运算折成 `EXTR`；`-O+fma` 启用 `FMADDd`/`FMSUBd`。`openresty/luajit2`（`v2.1-20261117`）在 `src/lj_asm_arm64.h:376-403` 另增 `asm_fusenmadd()`，把 `-(a*b ± c)` 融成 `FNMADDd`/`FNMSUBd` [[20]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_asm_arm64.h)。
3. **逆向窥孔 `LDP`/`STP` 合并（`emit_lso()`）**：发射 32/64 位 `LDR`/`STR`（`sc = 2` 或 `3`）且未跨 `mcloop` 时，偷看 `*as->mcp`（正向下一条访存）：基址相同、方向一致且偏移紧邻 `±(1 << sc)`，并经对齐与范围校验通过，即原地覆写为单条 `LDP`/`STP`，访存吞吐翻倍；`emit_movrr()` 同样会在紧邻访存时直接换槽消除数据相关。

### 3.5 Side Trace 补丁扫描：`lj_asm_patchexit` 的分野

Side Trace 编译后，`lj_asm_patchexit()` 回头改写父 Trace `T` 指向 `exitno` 桩的分支以直连子入口：

- **x86-64（`src/lj_asm_x86.h:3026-3164`）**：指令长 1–15 B，内嵌 512 B 查表（`map_op1[256]` + `map_op2[256]`）与 `asm_x86_inslen()` 逐指令步进，先越过 `vmstate` 更新避开父栈检查，再改写命中 `px` 的 `0f 8x` 与尾 `e9`；遇 `CALL lj_gc_step_jit`（及超距间接调用后的 `XI_NOP`）特意跳过其后 `jnz`，防止误补 GC 出口成死循环。
- **ARM64（`src/lj_asm_arm64.h:2047-2100`）**：按 4 B 定步线性扫描，4 条位掩码覆盖 `B.cc`/`B`/`CBZ`/`CBNZ`/`TBZ`/`TBNZ`。因目标可能超出 `S19`/`S14` 但仍在 `S26`（±128 MiB）内，同时将私有桩处的 `BL` 改写为 26 位长跳 `A64I_B`（遇 `p[-1] == ARM64_NOPATCH_GC_CHECK` 即 `orr xzr, xzr, xzr` 时置 `patchlong = 0` 保护 GC 出口），最后必调 `lj_mcode_sync()` 刷指令缓存。

---

## 4. MCode 可执行内存区：跳距半径、W^X 保护与 macOS Hardened Runtime

机器码落入操作系统匿名可执行页（MCode Area），由 `src/lj_mcode.c` 与 `src/lj_mcode.h` 统一托管。这一层直接决定 JIT 的虚拟地址生存空间、内核安全合规性与线上 `flushall` 风险。

### 4.1 64 KiB 块双向剖面、DWARF2 注册与红区事务

LuaJIT 按 `sizemcode`（默认 64 KiB）整块 `mmap`，以 16 B 单链表头 `MCLink`（`next` + `size`）串联并累加 `J->szallmcarea` [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)。块内采取低高相向生长：

1. **低端 `mcbot` 向上生长**：首 16 B 放 `MCLink`；紧邻处由 `lj_err_register_mcode()`（`src/lj_err.c:557-629`）拷贝并修补 60 B DWARF2 展开模板（32 B CIE + 24 B FDE + 4 B Final FDE，LP64）并调 `__register_frame()` 注册，使异常展开零开销穿过 JIT 帧（详见[LJT-07](./07-lua-c-api-stack-pcall-exceptions.md)）[[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.c)。每块固定头部元信息 76 B；x86-64 在其上陆续追加共享退出口桩组与 64 位常量池，经 `lj_mcode_commitbot()` 提交。
2. **高端 `mctop` 向下生长与红区检查**：`lj_mcode_reserve()` 返回 `mctop` 与 `mcbot`，在 `as->mclim = as->mcbot + MCLIM_REDZONE` 设红区（64 个 `MCode` 单位：x86-64 为 64 B，ARM64 为 256 B），每条 IR 仅查一次 `checkmclim()`。提交用 `lj_mcode_commit()` 推进 `mctop`，失败用 `lj_mcode_abort()` 零回滚成本作废。
3. **三路溢满裁决（`lj_mcode_limiterr()`）**：触碰红区时（`lj_mcode.c:456-468`），若单条 Trace 需求大于整块 `sizemcode` 抛 `LJ_TRERR_MCODEOV`（快照偏移 `SnapShot.mcofs` 达 16 位上限 `0x10000`，即 x86-64 64 KiB / ARM64 256 KiB 时亦在 `src/lj_asm.c:1078` `asm_snap_prev()` 中抛同款 `LJ_TRERR_MCODEOV`）；若 `szallmcarea + sizemcode > maxmcode` 抛 `LJ_TRERR_MCODEAL`，由 `trace_abort()`（`lj_trace.c:661-667`）清空全池（`lj_trace_flushall()`）并在首块失败时关闭 JIT [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)；未超上限则开新块并抛 `LJ_TRERR_MCODELM`，`trace_abort()` 截获后不惩罚、不重录，直接置 `LJ_TRACE_ASM` 在新块重编。

![MCode内存块双向剖面：元信息低位生长，机器码高位倒长](assets/11-linear-scan-regalloc-mcode/fig-07.svg)

### 4.2 `LJ_TARGET_JUMPRANGE` 与 16 次探址

为使整池任意两块 MCode 之间能用单条直接相对跳转互相直连，`src/lj_arch.h` 为各架构标定了位宽 `LJ_TARGET_JUMPRANGE` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)，`src/lj_mcode.c:266-285` 据此计算互达窗宽 `MCODE_RANGE64 = (1u << LJ_TARGET_JUMPRANGE) - 0x10000u`：

| 架构 | `LJ_TARGET_JUMPRANGE` | 硬件单跳半径 | `MCODE_RANGE64` 互达窗宽 | `mcode_setrange` 单侧半窗 | `lib_jit.c` `sizemcode` 上限 |
|---|---|---|---|---|---|
| x86-64 | 31 | ±2 GiB（±2,048 MiB） | 2,047.94 MiB（2,147,418,112 B） | ±1,023.97 MiB | 2,097,088 KiB |
| ARM64 | 27 | ±128 MiB | 127.94 MiB（134,152,192 B） | ±63.97 MiB | 131,008 KiB |
| ARM32 / PPC | 25 | ±32 MiB | 31.94 MiB | ±15.97 MiB | 32,704 KiB |
| MIPS | 28 | 256 MiB 对齐域 | 256 MiB 整域 | 整域对齐 | 262,080 KiB |

ARM64 互达窗口（127.94 MiB）只有 x86-64（2,047.94 MiB）的十六分之一。`mcode_alloc()`（`src/lj_mcode.c:295-347`）先尝试紧贴上一块低地址 `J->mcarea - sz`；若内核把映射落到 `[mcmin, mcmax]` 之外，立刻 `munmap` 并在窗内做最多 16 次 64 KiB 对齐伪随机探测。2025 年 11 月 `68354f4447` 补丁引入了跨窗脱困机制：当旧窗枯竭且 `J->mcarea == NULL`（或 macOS 首次初始化），直接切入 `newrange`——macOS 特意用 `0x00004c4a00000000`（`0x4c4a` 即 ASCII 字符 `LJ`）异或随机数避开共享库与 `xzone` 分配区重建互达窗，远距离退出口则交给间接跳转表兜底。

### 4.3 W^X 保护机与跨架构 I-Cache 同步

`src/lj_arch.h:765` 默认启用 `LUAJIT_SECURITY_MCODE = 1`，全程执行 W^X（Write XOR Execute）互斥：

- **生成/补丁态（`MCPROT_RW`）**：仅在 `lj_mcode_reserve()` 或 `lj_mcode_patch(..., 0)` 改写微秒窗口内切为可写不可执行；
- **执行态（`MCPROT_RX`）**：`lj_mcode_commit()`、`lj_mcode_abort()` 与 `lj_mcode_patch(..., 1)` 立刻切回只读可执行，`J->mcprot` 缓存状态减少冗余系统调用；一旦内核因 SELinux `execmem`、PaX 或容器 seccomp 拒绝 `mprotect()`，`mcode_protfail()` 直接以 `LJ_ERR_JITPROT` 触发 `panic` 或退出；
- **跨核指令缓存同步（`lj_mcode_sync()`）**：x86-64 硬件维护 I-Cache/D-Cache 一致性故为空操作；ARM64/iOS 弱序哈佛缓存架构下，提交与补丁后须调 `__clear_cache()` 或 `sys_icache_invalidate()` 执行 `DC CVAU`/`IC IVAU`/`ISB`，防止取指读到旧字节 [[30]](https://developer.apple.com/documentation/apple-silicon/porting-just-in-time-compilers-to-apple-silicon)。

![MCode保护状态与W^X切换：RW生成与RX执行的严格隔离](assets/11-linear-scan-regalloc-mcode/fig-08.svg)

### 4.4 macOS Apple Silicon Hardened Runtime：`MAP_JIT` 与线程级切换

macOS 11+ Apple Silicon 在硬件层（APRR/SPRR）强推线程级 W^X。开启 Hardened Runtime（`codesign --options runtime`）的应用哪怕签入 `com.apple.security.cs.allow-jit`，沿用常规 `mmap` + `mprotect(PROT_READ|PROT_EXEC)` 仍会在首次进入 JIT 代码时遭内核 `EXC_BAD_ACCESS (SIGKILL (Code Signature Invalid))`（`Code 2 Invalid Page`）强杀。

2025 年 1–3 月 `LuaJIT#1334` 落地了 Hardened Runtime 支持（经 `0254770582` 与修复常规运行 `SIGBUS` 回归的 `9fd1d2cbee`，见 `src/lj_mcode.c:117-163`）：

```c
/* LuaJIT/src/lj_mcode.c:117-159 (b82d612fe6, simplified) */
#if defined(LUAJIT_ENABLE_OSX_HRT) && LUAJIT_SECURITY_MCODE != 0 && \
    defined(MAP_JIT) && __ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__ >= 110000
#include <pthread.h>
#define MCMAP_CREATE   MAP_JIT
#define MCPROT_CREATE  PROT_EXEC
#endif

static void *mcode_alloc_at(uintptr_t hint, size_t sz, int prot)
{
  void *p = mmap((void *)hint, sz, prot|MCPROT_CREATE,
                 MAP_PRIVATE|MAP_ANONYMOUS|MCMAP_CREATE, -1, 0);
  if (p == MAP_FAILED) return NULL;
#if MCMAP_CREATE
  pthread_jit_write_protect_np(0);  /* Current thread: writable, non-exec */
#endif
  return p;
}
```

三处细节关乎线上落地：① 创建 `MAP_JIT` 页时页表权限须带 `MCPROT_CREATE = PROT_EXEC`，否则初次跳转即触发 `SIGBUS`（`9fd1d2cbee` 正是补齐该宏并将其置于编译开关 `-DLUAJIT_ENABLE_OSX_HRT` 之下）；② `mcode_setprot()` 改调 `pthread_jit_write_protect_np(prot & PROT_EXEC)`，只切当前线程硬件寄存器，无内核页表锁与跨核 TLB Shootdown（`src/lj_ccallback.c:288` 同步适配 FFI 回调页）；③ `src/lj_mcode.c:156` 在 `void mcode_setprot` 的 `#if MCMAP_CREATE` 分支内遗留了一条早期重构残留的 `return 0;`，开启 `-DLUAJIT_ENABLE_OSX_HRT` 配 `-Werror=return-type` 编译时需留意处理。

### 4.5 参数上限与分支分叉：2 MiB vs 40 MiB 及 `lib_jit.c` 截断

官方 LuaJIT 2.1（`b82d612fe6`）在 `src/lj_jit.h:126-128` 设定默认 `sizemcode = 64` KiB、`maxmcode = 2048` KiB（2 MiB，32 块）。面对大型云原生网关数百上千条并发插件 Trace，2 MiB 极易撞顶冲刷，因此 `openresty/luajit2`（`v2.1-20261117`）在 `src/lj_jit.h:110-129` 将默认值拉升为 `maxtrace = 8000`、`maxrecord = 16000`、`minstitch = 3`、`maxmcode = 40960` KiB（40 MiB，640 块）。此外，`src/lib_jit.c:494-502` 对 `-Osizemcode` 执行两道硬裁剪：向上对齐至 `LJ_PAGESIZE`（x86-64 为 4 KiB，ARM64 为 16 KiB），并封顶于 `(1 << (LJ_TARGET_JUMPRANGE - 10)) - 64`（x86-64 为 2,097,088 KiB，ARM64 为 131,008 KiB）[[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c) [[18]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/doc/running.html)。

---

## 5. 典型故障与公开事故：从寄存器错并、ARM64 写偏到八年跳距围困

逆向单趟分配、窥孔合并与相对跳距把后端速度推到极限，也将每处不变量的容错边际压到最薄。下面拆解三起一手公开事故与一组高并发网关算例。

![后端Abort与MCode治理决策树：按错误码直达根因与调优](assets/11-linear-scan-regalloc-mcode/fig-09.svg)

### 5.1 【公开事故】Tarantool / KOReader（LuaJIT#1016 / #1031）：Side Trace 头部寄存器合并漏保父 Trace 栈检查集合与 `BASE` 指针

2023 年 6 月，Tarantool 团队成员 Sergey Kaplun（`@Buristan`）在跟进 OSS-Fuzz 58555 时向 LuaJIT 提交 `#1016`（*0th register may be considered as RID_NONE in asm_head_side*）；首次修复合入仅 4 天后，KOReader 与 Tarantool 又共同触发关联回归 `#1031` [[22]](https://github.com/LuaJIT/LuaJIT/issues/1016) [[23]](https://github.com/LuaJIT/LuaJIT/issues/1031) [[24]](https://github.com/LuaJIT/LuaJIT/commit/aa2db7ebd1267836af5221336ccb4e9b4aa8372d)。

1. **故障现象**：在复杂 Trace 树中（Side Trace 3 从父 Trace 1 侧退并链接至循环 Trace 2，且子 Trace 需要更高的 Lua 栈水位 `as->topslot > parent->topslot`），JIT 开启时于 x86-64 与 ARM64 上出现随机崩溃与栈破坏，`-joff` 后消失。
2. **第一层根因（`#1016`）**：`asm_head_side()` 末尾发射的 `asm_stack_check()` 一旦触发栈扩容，退回的是父 Trace 上下文出口（`exitno = as->J->exitno`）。旧代码仅把子 Trace 用到的父寄存器从 `allow` 剔除，并将 `allow` 直接交给 `asm_stack_check()` 作临时寄存器池；若父 Trace 的某个活寄存器（尤其是 0 号寄存器 `RAX`）在子 Trace 里未被使用，它既不在 `live` 里也留在 `allow` 中，结果栈检查顺手覆写 `RAX`，退回父 Trace 恢复快照时原值已被篡改。2023 年 7 月 8 日 `b7a8c7c184` 将父栈检查池 `pallow` 独立出来，凡父侧活寄存器一律清除。
3. **第二层回归与收口（`#1031` / `aa2db7ebd1`）**：4 天后 KOReader 维护者 `@NiLuJe` 报告升级该提交后复杂业务全面崩溃，`@Buristan` 在 ARM64 复现，`@corsix` 迅速查出漏项：`b7a8c7c184` 虽建了 `pallow`，但 `asm_head_side_base()` 处理父 `BASE` 合并时只清了 `allow` 却漏清 `pallow`，导致栈检查误拿父 `BASE` 当临时槽。2023 年 7 月 12 日提交 `aa2db7ebd1` 统一重构五套架构的 `asm_head_side_base()` 返回 `pbase`，在 `lj_asm.c:1959-1963` 同步执行 `rset_clear(allow, pbase)` 与 `rset_clear(pallow, pbase)` 完成修复。

### 5.2 【公开事故】LuaJIT ARM64（LuaJIT#1056）：`emit_lso` 窥孔合并遗漏对齐校验，非对齐写静默偏址 1 字节

2023 年 8 月 28 日，Peter Cawley（`@corsix`）披露了 ARM64 后端静默写偏缺陷 `#1056`（*ARM64 LDP/STP fusing overlooks alignment*）[[25]](https://github.com/LuaJIT/LuaJIT/issues/1056) [[26]](https://github.com/LuaJIT/LuaJIT/commit/0fa2f1cbcf023ad0549f1428809e506fa2c78552)。

1. **极简复现**：在 ARM64 上向 9 B `string.buffer` 填充 `99`，热循环执行 60 次相邻非对齐 32 位写入：
   ```lua
   ffi.cast("int32_t*", ptr + 1)[0] = i -- 期望写 ptr+1..ptr+4
   ffi.cast("int32_t*", ptr + 5)[0] = i -- 期望写 ptr+5..ptr+8
   ```
   解释器下结果正确为 `99,60,0,0,0,60,0,0,0`；触发 JIT 后静默左偏 1 字节改写到 `ptr + 0` 与 `ptr + 4`，覆盖首字节 `99` 且无任何报错。
2. **根因与位运算修复（`0fa2f1cbcf`）**：ARM64 单条非缩放 `STUR` 支持 `+1`/`+5` 非对齐偏移，但成对 `STP`/`LDP` 的 7 位立即数强制按访问宽度缩放（`sc = 2` 时步长 4 B，范围 `[-256, +252]`）。旧代码第 162 行仅检查 `ofsm >= (-64<<sc) && ofsm <= (63<<sc)`，`ofsm = +1` 满足范围检查后经 `(ofsm >> 2)` 静默截断成 0，把两笔非对齐 `STUR` 错合成 `stp w, w, [ptr, #0]`。同日（提交间隔约 9 小时）Mike Pall 在 `0fa2f1cbcf` 改为单行循环右移校验：
   ```c
   if (lj_ror((unsigned int)ofsm + (64u<<sc), sc) <= 127u)
   ```
   按 `calc/11.py` 验算：将 `[-256, +252]` 平移至 `[0, 508]` 再循环右移 2 位，仅当低 2 位全 0（严格对齐）且商在 `0..127` 时方可通过；非对齐 `ofsm = +1` 得出 `0x40000040 > 127u` 被立即拦截。

### 5.3 【公开事故】macOS / Android / Cgo 嵌入生态（LuaJIT#285）：相对跳转半径围困 `mcode_alloc` 引发八年 `LJ_TRERR_MCODEAL` 刷新风暴

2017 年 2 月 sysbench 作者 Alexey Kopytov（`@akopytov`）开出 `#285`，直至 2025 年 11 月 5 日 Mike Pall 以 `68354f4447` 关闭，这起历时近九年的跨平台故障集中暴露了 MCode 相对跳距围城效应 [[27]](https://github.com/LuaJIT/LuaJIT/issues/285) [[28]](https://github.com/LuaJIT/LuaJIT/commit/68354f444728ef99bb51bb4d86e8f1b40853a898)：

1. **多平台实测症状**：Android ARM64 60 Hz 顶点变换热路径上（`@MikuAuahDark`，2020）`mcode_alloc()` 失败率达 95%，开 JIT 比关 JIT 更慢；macOS Intel + Go Cgo 嵌入下（`@folays`，2023）进入 `main()` 时 `lj_vm_exit_handler` 周边 2 GiB 仅余约 3% 空闲页；Apple Silicon 嵌入应用（`@slime73`、`@MarioSieg`，2021–2024）中，SDL2/GLFW 与 C++ 宿主下开启 JIT 反而不如解释器，`-jdump` 连续刷出数百次 `failed to allocate mcode memory` 与 `TRACE flush` 且零 Trace 编译成功，M3 Pro AArch64 宿主被迫整体关闭 JIT。
2. **根因链路**：旧设计要求所有 MCode 块既互相直跳又用直接相对跳转触及静态符号 `lj_vm_exit_handler` 与 `lj_vm_exit_interp`，迫使 `mcode_alloc()` 死守该符号上下半窗（ARM64 仅 ±63.97 MiB）。宿主动态库与堆分配器占满周边地址后，内核 `mmap` 屡屡忽略 `hint`，16 次探测落空抛出 `LJ_TRERR_MCODEAL` → `lj_trace_flushall()` 清空全池，热循环陷入重录—冲刷死循环。
3. **2025 年破局（`68354f4447`）**：一次改造 19 个文件（覆盖五套架构与 `lj_mcode.c`），把「MCode 块互达」与「跳向静态支持代码」彻底解耦——x86-64 改由组 0 前 16 B 指针表走 RIP 相对间接跳，ARM64 改由 `GL + LJ_K64_*` 走 `BLR_AUTH`/`BR_AUTH`，`mcode_alloc()` 遇旧窗枯竭或 macOS 初始化即切 `newrange`（macOS 异或 `0x00004c4a00000000`）另辟新窗，彻底终结八年冲刷风暴。

### 5.4 【示意】高并发多插件 API 网关 Worker 的 MCode 容量与 `mprotect` 震荡三档算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/11.py` 按源码常量复算核验）。

设想一个单进程单 LuaJIT VM 的边缘 API 网关 Worker，挂载鉴权、限流、路由与日志十余个 Lua 插件，稳态需同时保留 1,200 条热 Trace，每条平均消耗 2.2 KiB 机器码，合计有效工作集 2,640.0 KiB。扣除每块 76 B 头部（16 B `MCLink` + 60 B DWARF2）、共享退出口桩、常量池与尾部碎片共 5.0% 综合开销，三档参数对比如下：

| 配置档位 | `sizemcode` / `maxmcode` | 最大块数 | 净可用容量（扣 5%） | 可容纳 Trace 数 | 是否触发 `flushall` | 装载工作集所需块数 | 单轮填满 `mprotect` 次数 |
|---|---|---|---|---|---|---|---|
| 配置 A（上游默认） | 64 KiB / 2,048 KiB | 32 块 | 1,945.6 KiB | 884 条 | 是（135.7% 溢出） | 触顶 32 块（2,048 KiB） | 1,768 次/轮（周期震荡） |
| 配置 B（定向调优） | 128 KiB / 8,192 KiB | 64 块 | 7,782.4 KiB | 3,537 条 | 否（占比 33.9%） | 22 块（2,816 KiB） | 2,400 次（冷启动一次） |
| 配置 C（OpenResty 默认） | 64 KiB / 40,960 KiB | 640 块 | 38,912.0 KiB | 17,687 条 | 否（占比 6.8%） | 44 块（2,816 KiB） | 2,400 次（冷启动一次） |

算例给出三条直接判断：① 配置 A 编至第 885 条即撞破 2 MiB 触发 `LJ_TRERR_MCODEAL` 全池冲刷，每轮重填伴随 1,768 次 `mprotect` 与跨核 TLB Shootdown，造成周期性尾延迟毛刺；② 配置 B 将 `sizemcode` 增至 128 KiB 后，装载同等 2,640.0 KiB 工作集的 `mmap` 与 DWARF2 注册次数从 44 次减半至 22 次；③ ARM64 互达窗仅 127.94 MiB，单进程若内嵌多个独立 `lua_State` 且未含 `68354f4447`，每 VM 给到 40 MiB 易争抢跳窗，生产中 `sizemcode` 宜稳在 64–256 KiB，`maxmcode` 按工作集 2–3 倍预留至 8,192–40,960 KiB。

---

## 6. 后端汇编与 MCode 生产排障 Runbook 清单

- [ ] **采集 `-jv` 后端错误码基线**：开启 `luajit -jv=abort.log`（或 OpenResty `jit.v`），统计 `MCODEAL`、`MCODELM`、`MCODEOV`、`SPILLOV`、`NYIPHI`、`NYICOAL`、`BADRA` 七类中止码频次，核查是否存在周期性 `TRACE flush`。
- [ ] **核对当前二进制的 `maxmcode` 与 `sizemcode` 默认值**：区分上游 LuaJIT（2,048 KiB）与 `openresty/luajit2`（40,960 KiB）；热 Trace 超 800 条的网关 Worker 在启动期调用 `jit.opt.start("sizemcode=128", "maxmcode=8192")` 或更高配额。
- [ ] **用 `-jdump=im` 审计热循环溢栈密度**：检视 `->LOOP:` 后是否密集出现 `[rsp+0x..]`（x86-64）或 `[sp, #..]`（ARM64）；高频溢栈或报 `SPILLOV`（突破 256 槽 / 1,024 B）时，拆分过长内联热循环或减少跨迭代活变量。
- [ ] **用 `-O-fuse` 与 `-O-fma` 二分隔离后端融合缺陷**：遇仅在 JIT 开启下出现的架构错算（如非对齐写偏或浮点舍入漂移），依次对比 `-joff`、`-O-fuse`、`-O-fma` 锁定是否源自地址融合或 FMA。
- [ ] **核查 x86-64 小循环 16 B 对齐与短跳收敛**：在 `-jdump=m` 输出中检查热循环 `->LOOP:` 地址低 4 位是否为 `0x0` 及回边是否缩为 2 B 短跳；若略超 128 B 失去 `realign`，排查循环体内残留的冷 Guard。
- [ ] **校验 ARM64 生产基线已合入 `#1056` 与 `68354f4447`**：在 Graviton / Ampere / Apple Silicon 上线前确认包含 `0fa2f1cbcf`（`LDP`/`STP` 对齐修复）与 `68354f4447`（超跳距间接出口与 `newrange`）。
- [ ] **核验 macOS Hardened Runtime 编译与签名双条件**：分发 `codesign --options runtime` 应用时，确认带 `-DLUAJIT_ENABLE_OSX_HRT` 编译且 entitlements 声明 `com.apple.security.cs.allow-jit = true`，规避首次 JIT 编译即遭 `SIGKILL`。
- [ ] **避免在公网服务用 `LUAJIT_SECURITY_MCODE=0` 绕过 W^X**：遇 Linux SELinux `execmem`、PaX 或容器 seccomp 触发 `mcode_protfail`（`JITPROT`）时，按最小权限放行进程匿名可执行映射，不回退至常驻 `RWX` 页。
- [ ] **尊重 ARM64 16 KiB 页对齐与 `sizemcode` 硬顶**：牢记 ARM64 `LJ_PAGESIZE = 16,384` B 且 `lib_jit.c` 截顶 131,008 KiB；单块稳在 64–256 KiB，兼顾页对齐与单次 `mprotect` 停顿。
- [ ] **定位 `NYICOAL` 与 `NYIPHI` 复杂 Trace 树**：`-jv` 频报寄存器合并或 `PHI` 重排过复杂时，用 `-jdump=i` 查看父快照槽位数（上限 250）与 `PHI` 规模，通过收敛外层闭包捕获变量和扁平化分支降压。
- [ ] **定位 `MCODEOV` 巨型 Trace 截断**：单条 Trace 机器码超 `sizemcode` 或 `SnapShot.mcofs` 撞破 16 位上限（x86-64 64 KiB / ARM64 256 KiB）时，优先调低 `-Oloopunroll` / `-Ocallunroll` 抑制过度展开。
- [ ] **观测稳态期 `mprotect` 与 TLB 抖动**：用 `strace -c -e mprotect,mmap` 或 `perf stat -e dTLB-load-misses,iTLB-load-misses` 复核预热后稳态期；健康服务稳态 `mprotect` 趋近于 0，持续上升代表 Trace 冲刷或补丁风暴未收敛。

---

## 延伸阅读

- **上篇回顾**：[LJT-10｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)——衔接理解 `RID_SINK`/`RID_SUNK` 如何流经 `asm_snap_alloc1()` 以及 `ExitState` 如何把物理寄存器与 256 槽溢栈区还原回虚拟栈。
- **下篇预告**：[LJT-12｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md)——系统盘点全部 `LJ_TRERR_*` 中止码、指数退避黑名单与生产 `-O` 参数调优矩阵。
- **跨语言对照**：[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)（HotSpot C1 线性扫描与 C2 图着色对比）、[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)（Go SSA 正向线性扫描与寄存器 ABI）与 [《Erlang 源码长卷》](https://zyaochen.github.io/erlang-source-scroll/)（BeamAsm 模板式 JIT 零寄存器分配与 W^X 双映射）。
- **底层论文与调试宏**：Poletto & Sarkar *Linear Scan Register Allocation*（ACM TOPLAS 1999，DOI `10.1145/330249.330250`）与 `src/lj_asm.c`（启用 `#define LUAJIT_DEBUG_RA` 可打印每条 IR 的完整逆向分配轨迹）。

---

## 参考文献

[1] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_asm.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.c)

[2] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_asm.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm.h)

[3] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_target.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target.h)

[4] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_target_x86.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_x86.h)

[5] Mike Pall, Djordje Kovacevic, Stefan Pejic. LuaJIT 2.1 Source Code: `src/lj_target_arm64.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_target_arm64.h)

[6] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_asm_x86.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[7] Mike Pall, Djordje Kovacevic, Stefan Pejic. LuaJIT 2.1 Source Code: `src/lj_asm_arm64.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)

[8] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_emit_x86.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_emit_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_emit_x86.h)

[9] Mike Pall, Djordje Kovacevic, Stefan Pejic. LuaJIT 2.1 Source Code: `src/lj_emit_arm64.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_emit_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_emit_arm64.h)

[10] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_mcode.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c)

[11] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_mcode.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.h)

[12] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_jit.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)

[13] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_arch.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)

[14] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_trace.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[15] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_err.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.c)

[16] Mike Pall. LuaJIT 2.1 Source Code: `src/lib_jit.c` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_jit.c)

[17] Mike Pall. LuaJIT 2.1 Source Code: `src/lj_traceerr.h` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h)

[18] Mike Pall. Running LuaJIT: `doc/running.html` (`b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/doc/running.html](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/doc/running.html)

[19] OpenResty. `openresty/luajit2`: `src/lj_jit.h` (`v2.1-20261117`) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)

[20] OpenResty. `openresty/luajit2`: `src/lj_asm_arm64.h` (`v2.1-20261117`) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_asm_arm64.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_asm_arm64.h)

[21] Mike Pall. LuaJIT 2.0 intellectual property disclosure and research opportunities (`lua-l`) (2009) [http://lua-users.org/lists/lua-l/2009-11/msg00089.html](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)

[22] Sergey Kaplun (Tarantool). LuaJIT Issue #1016: 0th register may be considered as `RID_NONE` in `asm_head_side` (2023) [https://github.com/LuaJIT/LuaJIT/issues/1016](https://github.com/LuaJIT/LuaJIT/issues/1016)

[23] Sergey Kaplun (Tarantool), NiLuJe (KOReader). LuaJIT Issue #1031: Incorrect register allocation for spill restore in `asm_head_side` (2023) [https://github.com/LuaJIT/LuaJIT/issues/1031](https://github.com/LuaJIT/LuaJIT/issues/1031)

[24] Mike Pall. LuaJIT Commit `aa2db7ebd1`: Fix base register coalescing in side trace (2023) [https://github.com/LuaJIT/LuaJIT/commit/aa2db7ebd1267836af5221336ccb4e9b4aa8372d](https://github.com/LuaJIT/LuaJIT/commit/aa2db7ebd1267836af5221336ccb4e9b4aa8372d)

[25] Peter Cawley (`corsix`). LuaJIT Issue #1056: ARM64 `LDP`/`STP` fusing overlooks alignment (2023) [https://github.com/LuaJIT/LuaJIT/issues/1056](https://github.com/LuaJIT/LuaJIT/issues/1056)

[26] Mike Pall. LuaJIT Commit `0fa2f1cbcf`: ARM64: Fix `LDP`/`STP` fusing for unaligned accesses (2023) [https://github.com/LuaJIT/LuaJIT/commit/0fa2f1cbcf023ad0549f1428809e506fa2c78552](https://github.com/LuaJIT/LuaJIT/commit/0fa2f1cbcf023ad0549f1428809e506fa2c78552)

[27] Alexey Kopytov et al. LuaJIT Issue #285: Increase available allocation range in `mcode_alloc()` (2017–2025) [https://github.com/LuaJIT/LuaJIT/issues/285](https://github.com/LuaJIT/LuaJIT/issues/285)

[28] Mike Pall. LuaJIT Commit `68354f4447`: Allow mcode allocations outside of the jump range to the support code (2025) [https://github.com/LuaJIT/LuaJIT/commit/68354f444728ef99bb51bb4d86e8f1b40853a898](https://github.com/LuaJIT/LuaJIT/commit/68354f444728ef99bb51bb4d86e8f1b40853a898)

[29] Pedro Torres, Peter Cawley, vanc, Mike Pall. LuaJIT Issue #1334: Support JIT on Apple Hardened Runtime (2025) [https://github.com/LuaJIT/LuaJIT/issues/1334](https://github.com/LuaJIT/LuaJIT/issues/1334)

[30] Apple Inc. Porting Just-in-Time Compilers to Apple Silicon (Apple Developer Documentation) (2020–2025) [https://developer.apple.com/documentation/apple-silicon/porting-just-in-time-compilers-to-apple-silicon](https://developer.apple.com/documentation/apple-silicon/porting-just-in-time-compilers-to-apple-silicon)

---

上一篇：[LJT-10｜Trace JIT 编译与机器码生成｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md) · [目录](./README.md) · 下一篇：[LJT-12｜Trace JIT 编译与机器码生成｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md)
