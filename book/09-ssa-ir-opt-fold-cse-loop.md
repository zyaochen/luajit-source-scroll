# LJT-09｜Trace JIT 编译与机器码生成｜线性双向 SSA IR、FOLD/CSE/DCE、循环剥离与 LICM 优化

> 多数即时编译器在「编译快」与「机器码快」之间被迫分层，靠后台多层控制流图与 Sea-of-Nodes 中间表示换取热代码质量。LuaJIT 2.1 在单线程内同时打穿两端：整条热 Trace 的 SSA IR 压入一块按 `REF_BIAS = 0x8000` 双向生长的 64 位定长数组，零图指针、零显式 CFG、零全局哈希表；录制器每发一条指令即刻穿过 4,008 B 半完美哈希折叠表、高层语义别名分析、按需反向传播降窄与限界倒扫 CSE，循环闭合时再凭一轮复制替换剥离免费完成 LICM 并合成最小 `PHI` 集。

## 导读 · 先给结论

字节码录制完成后，决定 Trace 机器码上限的是静态单赋值中间表示（SSA IR）与流式优化管道。方法 JIT（LLVM、HotSpot C2、V8 TurboFan）需用多层图 IR 与支配树处理任意汇合控制流；Trace JIT 录出的天然是带侧退守卫（Guard）的单一热路径。对照官方 LuaJIT 2.1（`b82d612fe6`）与 `openresty/luajit2`（`v2.1-20261117`）源码 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h) [[19]](http://lua-users.org/lists/lua-l/2009-11/msg00089.html) [[21]](https://github.com/tarantool/tarantool/wiki/LuaJIT-SSA-IR) [[22]](https://github.com/tarantool/tarantool/wiki/LuaJIT-Optimizations)，核心结论如下：

- **线性双向 64 位数组取代图 IR**：`union IRIns` 占 8 B（单 64 B 缓存行装 8 条），以 `REF_BIAS = 0x8000`（32,768）向负方向存去重常量（64 位常量双槽 16 B）、向正方向存指令。260 槽典型热 Trace 仅占 2,080 B（33 条缓存行），压缩至 64 B 图节点 IR（16,640 B）的八分之一 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h) [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.c)。
- **按 opcode 分离跳表免去哈希表**：`J->chain[101]` 仅 202 B，借 `prev` 串起逆序单链（汇编期就地复用为物理寄存器 `r` 与溢出槽 `s`）。`lj_opt_cse()` 倒扫至 `lim = max(op1, op2)` 自然剪枝，`lj_ir_rollback()` 退链即撤 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h) [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。
- **构建期半完美哈希驱动 On-the-fly `FOLD`**：`buildvm_fold.c` 将 380 条 `LJFOLD` 规则与 160 个处理函数（146 `LJFOLDF` + 14 `LJFOLDX`）编入 `fold_hash[1002]`（4,008 B，模 1,001，负载 37.92%，`lj_rol(lj_rol(k, 21) - k, 14) % 1001`）。运行时最多 4 阶掩码、每阶最多 2 次探测即可完成折叠、越界消除与内存转发分发 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c) [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_fold.c)。
- **高层语义 `AA/FWD/DSE` 与按需 `NARROW`**：`lj_opt_mem.c` 凭常量键、数组偏移算术、键类型、`aa_escape()` 与 C 严格别名消歧（`openresty/luajit2` 另补 `table.nkeys`/`table.clone` DSE 屏障）[[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c) [[15]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c)。`lj_opt_narrow.c` 保留常规算术在 FPU，仅对诱导变量预测降窄，并借 256 槽栈机（1,024 B）反向传播索引转换，把 `±2^30` 常量偏移溢出外包给无符号 `IR_ABC` [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_narrow.c)。
- **复制替换循环剥离免费赢得 LICM 与最小 `PHI`**：`lj_opt_dce()` 在循环前单趟清死码后，`lj_opt_loop.c` 以 `IR_LOOP` 分段并将录制指令复制替换重灌管道——第 0 轮留作前置段守住 Guard 控制依赖，第 1 轮自动经 CSE/FWD/ABC 外提全部不变量与不变守卫，经 5 遍 `loop_emit_phi()` 剪出最小 `PHI` 集（上限 64）追加于循环尾 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c) [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_dce.c)。

![SSA IR四级流式管道：从图节点到单遍线性优化](assets/09-ssa-ir-opt-fold-cse-loop/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | 线性双向 64 位 `IRIns` 数组、`REF_BIAS` 常量驻留与 `J->chain[]` 分离跳表 | `lj_ir.h`、`lj_ir.c`、`lj_def.h`、`lj_jit.h` | `fig-02`、`fig-03` |
| 第 2 章 | `buildvm_fold` 半完美哈希表、`lj_opt_fold` 四阶状态机与 `lj_opt_cse` 限界倒扫 | `buildvm_fold.c`、`lj_opt_fold.c`、`lj_iropt.h` | `fig-04`、`fig-05` |
| 第 3 章 | 高层语义别名分析、L2L/S2L 转发、DSE 屏障与 `NARROW` 256 槽栈机反向传播 | `lj_opt_mem.c`、`lj_opt_narrow.c`、`openresty/luajit2` | `fig-06`、`fig-07` |
| 第 4 章 | Pre-LOOP `DCE`、`loop_unroll` 复制替换剥离、免费 LICM/`ABCelim` 与 5 遍 `PHI` 合成 | `lj_opt_dce.c`、`lj_opt_loop.c`、`lj_trace.c`、`lj_record.c` | `fig-08` |
| 第 5 章 | 3 起上游优化器公开事故复盘 + 1 起网关评分热循环四档优化算例 | `LuaJIT#1194`、`#1262`、`#1534`、`calc/09.py` | `fig-09` |
| 第 6 章 | 12 条生产排障、`-O` 开关二分隔离与热循环 IR 调优 Runbook 清单 | `-jdump=i`、`-O-fwd/-O-abc/-O-narrow/-O-loop` | 12 条检查项 |

---

## 1. 线性双向 64 位 SSA IR：零指针图与按 opcode 分链的极简内存哲学

理解 LuaJIT 为何能在微秒级完成热循环编译并产出接近手写 C 的汇编，先看它刻意省略了哪些常规基础设施：源码中找不到基本块结构体，找不到支配树构建器，找不到指向 Use-Def 链表的堆指针，也找不到多层 IR 降级器。这套极简设计源自对 Trace 线性拓扑的彻底特化。

### 1.1 多层图 IR 的编译税与 LuaJIT 单层统一线性 IR

传统方法 JIT 与 AOT 编译器的输入是含任意分支汇合的完整函数，不得不维护复杂图结构：

1. **图节点指针追逐消耗缓存带宽**：HotSpot C2 Sea-of-Nodes、LLVM `Instruction`/`Use` 链与 V8 TurboFan Zone 节点单条约 64–96 B，多遍遍历反复触发离散指针缓存未命中（详见[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)对 C2 分层编译的分析）。
2. **多层降级折损高层语义**：LLVM（LLVM IR → SelectionDAG → MachineIR）与 TurboFan（JS → Simplified → Machine）逐层翻译，丢失高层对象边界后别名分析成本陡增。
3. **Trace 线性拓扑即 SSA 支配序**：LuaJIT Trace 是无汇合顺序流，分支失配走 Guard 侧退，唯一回边是末尾跳回 `IR_LOOP`。数组下标直接等价严格 SSA 拓扑序，任意操作数 `op1`/`op2` 严格小于当前 `ref` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h) [[21]](https://github.com/tarantool/tarantool/wiki/LuaJIT-SSA-IR)。因此单层统一 IR 可在同一块数组里同时携带高层表语义（`TNEW`/`HREFK`/`ALEN`）与底层机器细节（`XLOAD`/`ADDOV`/物理寄存器槽），全程零翻译。

### 1.2 `IRIns` 64 位联合体、`REF_BIAS = 0x8000` 双向增长与常量驻留

`src/lj_ir.h:556-580` 定义了整套 IR 的唯一存储槽 `union IRIns` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h)：

```c
/* LuaJIT/src/lj_ir.h:556-580 (b82d612fe6) */
typedef union IRIns {
  struct {
    LJ_ENDIAN_LOHI(
      IRRef1 op1;   /* 16-bit IR operand 1 */
    , IRRef1 op2;   /* 16-bit IR operand 2 */
    )
    IROpT ot;       /* 16-bit combined type + opcode */
    IRRef1 prev;    /* 16-bit previous ins in per-opcode chain */
  };
  struct {
    IRRef2 op12;    /* 32-bit packed op1 + op2 for single-cmp CSE */
    LJ_ENDIAN_LOHI(
      IRType1 t;    /* 8-bit type (5b type + MARK + ISPHI + GUARD) */
    , IROp1 o;      /* 8-bit opcode (0..IR__MAX-1, IR__MAX = 101) */
    )
    LJ_ENDIAN_LOHI(
      uint8_t r;    /* Physical register (overlaps prev during ASM) */
    , uint8_t s;    /* Spill slot index (overlaps prev during ASM) */
    )
  };
  int32_t i;        /* 32-bit signed int constant (overlaps op12) */
  GCRef gcr;        /* GCobj constant (32b in op12, or 64b in ir[1].gcr) */
  MRef ptr;         /* Pointer constant (32b in op12, or 64b in ir[1].ptr) */
  TValue tv;        /* 64-bit TValue constant in 2nd slot ir[1].tv */
} IRIns;
```

这个 8 B 定长联合体凝聚了五处核心设计：

1. **`REF_BIAS = 0x8000` 双向定址**：`IRRef1`（`uint16_t`）以 `0x8000`（32,768，`REF_BASE`）为轴，向上 `0x8001`（`REF_FIRST`）..`0xfffe` 存最多 32,767 条指令（`0xffff` 为 `REF_DROP`）；向下预置 `REF_NIL=0x7fff`、`REF_FALSE=0x7ffe`、`REF_TRUE=0x7ffd`，再由 `J->cur.nk` 递减至 `0x0001` 存最多 32,767 个常量槽（`0x0000` 为链尾）。常量判定 `irref_isk(ref)` 仅需 `(ref) < REF_BIAS` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h)。
2. **字面量落于 `< REF_BIAS`**：所有 16 位 `IRMlit`（`IRFL_*`、`IRCONV_*`、栈槽号）均小于 `0x8000`，CSE 求 `max(op1, op2)`、DCE 判 `>= REF_FIRST`、LOOP 跳过非引用时免查 `lj_ir_mode[]`。
3. **64 位常量双槽与驻留**：`IR_KINT`/`IR_KNULL`/`IR_KSLOT` 单槽走 `ir_nextk()`；`IR_KNUM`/`IR_KINT64` 及 `LJ_GC64` 下的 `IR_KGC`/`IR_KPTR`/`IR_KKPTR` 走 `ir_nextk64()` 占双槽，64 位载荷存于 `ir[1].tv`/`gcr`/`ptr`（`src/lj_ir.c:184-325`）[[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.c)。所有常量分配前沿 `J->chain[op]` 去重，同值共享唯一 `IRRef`；`lj_ir_knumint()` 用 `!tvismzero(&tv)` 排除 `-0.0`（`lj_ir.c:259`）。
4. **双端扩容与负偏置指针**：首次在 `lj_ir_growtop()`（`lj_ir.c:73-87`）按 `LJ_MIN_IRSZ = 32` 槽（256 B）分配，`irbotlim = REF_BASE - 8`、`irtoplim = REF_BASE + 24`，并将 `J->cur.ir = baseir - irbotlim` 负偏置以直接下标寻址。顶部满则倍增；底部满进 `lj_ir_growbot()`（`lj_ir.c:90-114`），若顶部空余过半仅 `memmove` 上移四分之一，否则倍增且底增封顶 128 槽。重分配会令 `IRIns *` 失效，优化器全程传递 `IRRef`/`TRef` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.c) [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)。
5. **`prev` 复用为 `r|s` 与 32 位 `TRef`**：高 16 位优化期为链指针 `prev`，汇编期就地改写为寄存器 `r` 与溢出槽 `s`。录制表 `J->slot[LJ_MAX_JSLOTS + LJ_STACK_EXTRA]`（`LJ_MAX_JSLOTS = 250`）存 32 位 `TRef`（低 16 位 `IRRef1`、中 8 位标志、高 8 位镜像 `IRType`：24 类占低 5 位余 8 槽，高 3 位为 `IRT_MARK=0x20`/`IRT_ISPHI=0x40`/`IRT_GUARD=0x80`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h) [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)。

![IRIns双向剖面：64位定长槽以REF_BIAS为轴向两端生长](assets/09-ssa-ir-opt-fold-cse-loop/fig-02.svg)

按 `calc/09.py` 核算体量：即便拉满默认参数上限（`maxrecord = 4,000` + `maxirconst = 500`），单条 Trace 的整块 IR 缓冲区也仅 36,000 B（35.16 KiB）；日常一条 260 槽中等热循环 Trace（约 80 常量槽 + 180 指令槽）仅占 2,080 B（33 条 64 B 缓存行），完整驻留于单个 CPU 核的 32 KiB L1d 缓存，相比 64 B 节点图 IR（16,640 B）压缩整整 8 倍。

![图节点IR与线性双向IR：编译延迟与缓存密度五维对照](assets/09-ssa-ir-opt-fold-cse-loop/fig-03.svg)

### 1.3 `J->chain[IR__MAX]` 分离跳表与单表达式副作用守卫

在无哈希表、无指针图的扁平数组上，优化器靠 `jit_State` 内仅占 202 B 的数组 `IRRef1 chain[IR__MAX]`（`IR__MAX = 101`，`src/lj_jit.h:478`）实现极速检索 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)。每当 `lj_ir_emit()`（`src/lj_ir.c:117-129`）发射指令 `ref`，只需两行赋值即可压入该操作码链头：

```c
/* LuaJIT/src/lj_ir.c:117-129 */
TRef LJ_FASTCALL lj_ir_emit(jit_State *J)
{
  IRRef ref = lj_ir_nextins(J);
  IRIns *ir = IR(ref);
  IROp op = fins->o;
  ir->prev = J->chain[op];
  J->chain[op] = (IRRef1)ref;
  ir->o = op;
  ir->op1 = fins->op1;
  ir->op2 = fins->op2;
  J->guardemit.irt |= fins->t.irt;
  return TREF(ref, irt_t((ir->t = fins->t)));
}
```

这套按 opcode 分离的逆序跳表同时提供四项红利：

1. **精准掠过无关指令**：查冲突写只需沿 `J->chain[IR_HSTORE]` 或 `J->chain[IR_NEWREF]` 跳跃；检查 Trace 是否含堆分配（`gcstep_barrier`）只需对 9 个分配类链头判非零，复杂度为 $`O(1)`$。
2. **严格递减支持早停**：指令向上增长，沿 `ir->prev` 倒扫时 `ref` 严格递减，触及下界 `lim` 即刻终止。
3. **零成本回滚**：`lj_ir_rollback(J, ref)`（`src/lj_ir.c:471-481`）从 `nins - 1` 退至 `ref`，逐条执行 `J->chain[ir->o] = ir->prev`，瞬间撤销 `loop_unroll()` 失败后的全部脏指令 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.c)。
4. **opcode 对齐与单表达式副作用判定**：`src/lj_ir.h:14-176` 用静态断言锁死比较指令编码（`IR_EQ ^ 1 == IR_NE`、`IR_LT ^ 1 == IR_GE`、`IR_LT ^ 3 == IR_GT`、`IR_LT ^ 4 == IR_ULT`）及五组读写等距（`IRDELTA_L2S = IR_ASTORE - IR_ALOAD` 对 `H`/`U`/`F`/`X` 全成立），Load 查对应 Store 链只需 `J->chain[fins->o + IRDELTA_L2S]`。配合 `lj_ir_mode[101]`（`IRM_N=0x00`、`IRM_A=0x20`、`IRM_L=0x40`、`IRM_S=0x60`，且最高位 `IRM_W=0x80` 经异或反转存入「非弱守卫」位，静态断言 `IRT_GUARD == IRM_W`），判断指令是否有不可删除副作用收拢成单条无分支表达式（`src/lj_ir.h:600-605`）：

```c
/* LuaJIT/src/lj_ir.h:600-605 */
static LJ_AINLINE int ir_sideeff(IRIns *ir)
{
  return (((ir->t.irt | ~IRT_GUARD) & lj_ir_mode[ir->o]) >= IRM_S);
}
```

带弱守卫 `W` 的指令（如 `ADDOV`、`TNEW`、`CALLL`、`UREFO`）表中高位为 `0`，即使置了 `IRT_GUARD`，按位与结果仍小于 `0x60`，结果无人使用时 DCE 可安全抹除；而硬守卫（`EQ`/`LT`/`ABC`/`ALOAD`）或任意 `IRM_S` 写操作必大于等于 `0x60`，DCE 绝对保留。

---

## 2. On-the-fly 流式优化：编译期 `buildvm_fold` 半完美哈希引擎与 `CSE` 限界扫描

传统优化器常把 IR 先全部落地，再串行跑常量折叠、代数化简、GVN/CSE、内存转发与 DSE。LuaJIT 2.1 在录制期合多为一：录制器每次调用 `emitir(ot, a, b)`，先将待发指令写入 40 B 的 `J->fold`（`FoldState`：`ins` + `left[2]` + `right[2]`），即刻送入 `lj_opt_fold(J)` [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_iropt.h) [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。多数常量算术、冗余守卫、可转发访存与死写尚未占用 `J->cur.ir[]` 槽位就已原地消解。

### 2.1 `buildvm_fold.c` 编译期造表：380 条规则压进 4,008 B 半完美哈希

把 380 条模式匹配规则写成巨型嵌套 `switch` 会拖垮分支预测并冲刷 L1i。LuaJIT 将检索计算前移到构建期工具 `src/host/buildvm_fold.c`（由 `buildvm -m folddef` 生成 `src/lj_folddef.h`）[[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_fold.c)。

规则作者在 `src/lj_opt_fold.c` 行首以 `LJFOLD(op left right)` 声明模式，后接 `LJFOLDF(name)`（内部处理函数）或 `LJFOLDX(fn)`（外部入口，如 `lj_opt_fwd_aload`、`lj_opt_dse_ahstore`、`lj_opt_cse`）。`buildvm_fold.c` 解析后将每条规则编码为 24 位查询键与 32 位哈希表项（`buildvm_fold.c:143-166`、`lj_opt_fold.c:2522-2530`）：

```text
32-bit fold_hash[] entry layout:
  31       24 23      17 16      10 9                 0
 +-----------+----------+----------+-------------------+
 | funcidx   |    op    |   left   |       right       |
 |  (8 bit)  | (7 bit)  | (7 bit)  |     (10 bit)      |
 +-----------+----------+----------+-------------------+
   0..159      0..100     0..100     opcode(0..100) or
               (IR op)    or 0x7f    literal(IRFL/IRCONV/
                          ('any')    IRFPM/IRCALL) or 0x3ff ('any')
```

左操作数只取指令 opcode（`IR__MAX = 101 < 127`），7 位足够；右操作数还需承载 10 位 `IRCONV_*`（5 位目的类型 + 5 位源类型 = `0x3ff`）、`IRFL_*` 字段号、`IRFPM_*` 子操作与 `IRCALL_*` 编号，连 `lj_ir_ggfload()`（`src/lj_ir.c:155`）也特意断言 `GG_State` 偏移右移 2 位后不超过 `0x3ff` 以对齐这 10 位键宽 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.c) [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_fold.c)。

随后 `makehash()`（`buildvm_fold.c:62-91`）从 `nkeys | 1` 起按奇数递增表长 `sz`，对每个 `sz` 先穷举全部 1,024 组双移位哈希，再穷举全部 1,024 组双循环移位哈希 `lj_rol(lj_rol(k, r1) - k, r2) % sz`。每个键允许落入主槽 `htab[h]` 或紧邻次槽 `htab[h+1]`，次槽冲突时还会尝试把属于 `h+1` 主槽的已有键顺移至 `htab[h+2]`（`tryhash()` 第 32–38 行）。这种半完美哈希表保证运行时只需检查相邻两槽 `fold_hash[h]` 与 `fold_hash[h+1]`，零链表、零探测循环。

按 `calc/09.py` 复现 `buildvm_fold.c` 在官方基线 `b82d612fe6` 上的输出：

- 规则总数 `nkeys = 380` 条（上限 `BUILD_MAX_FOLD = 4,096` [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.h)），对应 160 个处理函数（146 个 `LJFOLDF` + 14 个 `LJFOLDX`）；
- 搜索出的最短奇数模数 `sz = 1,001`，生成 `fold_hash[1002]`（多留 1 槽接纳 `h = 1,000` 的 `h+1` 探测），体积仅 4,008 B，负载因子 37.92%，哈希式为 `lj_rol(lj_rol(k, 21) - k, 14) % 1001`；
- 加上 LP64 下 `fold_func[160]` 函数指针表（1,280 B），整套 FOLD 静态表仅占 5,288 B（5.16 KiB），稳居 L1d 缓存。

### 2.2 `lj_opt_fold` 四阶通配状态机、三条铁律与无符号除法折叠教训

运行时 `lj_opt_fold()`（`src/lj_opt_fold.c:2537-2609`）按四步流程运转 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)：

1. **快速默认路径**：默认 `-O3` 下 `(J->flags & JIT_F_OPT_MASK) == JIT_F_OPT_DEFAULT`，一条 `LJ_UNLIKELY` 分支绕过逐项检查；仅显式 `-O-fold`/`-O-fwd`/`-O-dse` 时按 `IRM_N`/`IRM_L`/`IRM_S` 分流。
2. **拷贝操作数并拼 24 位键**：`fins->op1 >= J->cur.nk` 时将 `IR(fins->op1)` 拷入 `J->fold.left[0]`（64 位常量 `< REF_TRUE` 连拷 `left[1]`），opcode 左移 10 位入 `key`；`op2` 同理，字面量取 `fins->op2 & 0x3ffu`。局部副本可避免规则内 `emitir()` 触发扩容踩野指针。
3. **四阶通配掩码**：单行 `any = (any | (any >> 10)) ^ 0xffc00`（配 `& 0x1ffff`）依次生成四步掩码（经 `calc/09.py` 断言）：`0x00000`（`ins left right`）→ `0x1fc00`（`ins any right`）→ `0x003ff`（`ins left any`）→ `0x1ffff`（`ins any any`，兜底拦截全部 Load/Store/Alloc 防止漏进 CSE）。
4. **返回分发**：命中 `fold_hash[h]` 或 `fold_hash[h+1]` 即调 `fold_func[fh >> 24](J)`：`NEXTFOLD` 放宽掩码，`RETRYFOLD` 跳回 `retry:` 重算，`KINTFOLD` 驻留整数常量，`FAILFOLD` 抛 `LJ_TRERR_GFAIL`，`DROPFOLD` 返 `REF_DROP`，其余 `>= MAX_FOLD` 打包 `TRef` 返回；四阶穷尽则转交 `lj_opt_cse(J)`。

![FOLD四阶通配引擎：380条规则两次探测直达终态](assets/09-ssa-ir-opt-fold-cse-loop/fig-04.svg)

`src/lj_opt_fold.c:95-133` 写明了维护这 380 条规则的三条硬不变量：

- **铁律一：保持目的类型**：整型规则统一用 `INTFOLD()` / `INT64FOLD()`，浮点统一用 `lj_ir_knum()`，不调用可能跨类型返回的 `lj_ir_knumint()`。
- **铁律二：遵守 `PHIBARRIER` 与 `gcstep_barrier`**：在循环剥离重放期间，若 `fleft` 或 `fright` 带有 `IRT_ISPHI`，改写操作数绕过它直接引用 `fleft->op1` 会凭空拉出跨循环边界的新依赖并衍生多余 `PHI`，因此重写规则先执行 `PHIBARRIER(ir)`。写屏障 `TBAR`/`OBAR` 与跨协程 `UREFO` 不能跨越增量 GC 步进做 CSE，由 `gcstep_barrier(J, ref)` 检查 `ref < J->chain[IR_LOOP]` 且 Trace 内存在 9 类堆分配之一来阻断 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。
- **铁律三：规则集单调收敛**：常规规则只做强度削减（如 `i * 2 -> ADDOV(i, i)`、`(i + k1) + k2 -> i + (k1 + k2)`）；规范化规则如交换律 `comm_swap()`（`lj_opt_fold.c:1964-1977`）严格单向——仅在 `fins->op1 < fins->op2` 时交换，将较小引用（含 `< REF_BIAS` 的常量）统一右置，从而省去对称规则、提升 CSE 命中率并让后端拿到右置立即数。

即便规则集高度成熟，类型边界仍会露出缝隙。2026 年 8 月报告的 `LuaJIT#1499` 即为活例 [[30]](https://github.com/LuaJIT/LuaJIT/issues/1499)：一段 FFI `uint64_t` 恢复除法循环在 `-O3` 下产出错误商，加上 `-O-fwd` 后立即恢复正常。根因在于 `FWD` 透传循环变量后命中了 `simplify_nummuldiv_negneg` 规则（`(-a) / (-b) ==> a / b`）——这条代数恒等式对浮点与有符号整数成立，对无符号 32/64 位整数（`IRT_U32`/`IRT_U64`）却完全失效，因为无符号二补码取反 `0 - x` 会将小数值翻成接近 $`2^{64}`$ 的大正数再做无符号除法。上游 commit `5ed524c09f` 在该规则入口补入 `if (fins->o == IR_DIV && (irt_isu32(fins->t) || irt_isu64(fins->t))) return NEXTFOLD`，修复了这起由 `FWD` 诱发的 `FOLD` 语义越界。

### 2.3 `lj_opt_cse` 限界倒扫：靠 `lim = max(op1, op2)` 天然剪枝

未在 `FOLD` 中被消化的纯计算与常量守卫顺流进入 `lj_opt_cse()`（`src/lj_opt_fold.c:2614-2641`）[[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)：

```c
/* LuaJIT/src/lj_opt_fold.c:2614-2641 */
TRef LJ_FASTCALL lj_opt_cse(jit_State *J)
{
  /* Avoid narrow to wide store-to-load forwarding stall */
  IRRef2 op12 = (IRRef2)fins->op1 + ((IRRef2)fins->op2 << 16);
  IROp op = fins->o;
  if (LJ_LIKELY(J->flags & JIT_F_OPT_CSE)) {
    IRRef ref = J->chain[op];
    IRRef lim = fins->op1;
    if (fins->op2 > lim) lim = fins->op2;  /* Relies on lit < REF_BIAS. */
    while (ref > lim) {
      if (IR(ref)->op12 == op12)
        return TREF(ref, irt_t(IR(ref)->t));
      ref = IR(ref)->prev;
    }
  }
  /* Inline emit when no match found */
  ...
}
```

短短十余行包含两处微架构与语义亮点：

1. **无需哈希表的拓扑剪枝与防转发停顿**：依据 SSA 拓扑序，使用 `op1` 与 `op2` 的同类指令必位于两者定义之后，其下标严格大于 `lim = max(op1, op2)`。只要任一操作数是刚算出的临时值，逆扫通常在 0 至 2 步内即停，零哈希开销且全命中 L1d；并且字面量 `< REF_BIAS` 不会虚抬 `lim`。此外函数刻意在寄存器里由 `fins->op1`、`fins->op2` 移位拼出 32 位 `op12` 而不直接读 `fins->op12`，专门规避紧跟 `lj_ir_set()` 两次 16 位窄写之后的 32 位宽读 Store-to-Load Forwarding Stall。
2. **显式下界 `lj_opt_cselim` 与 `IR_CARG` 跨环隔离**：依赖当前栈基址 `REF_BASE` 的 `SUB`/`EQ` 在跨过 `IR_RETF` 后基址已变，由 `fold_base()` 强制限定 `lj_opt_cselim(J, J->chain[IR_RETF])`（`lj_opt_fold.c:2430-2436`）。另一处边界见于 2024 年 8 月的 `LuaJIT#1244` [[29]](https://github.com/LuaJIT/LuaJIT/issues/1244)：循环内调用 FFI 可变参函数时，若参数链 `IR_CARG` 被允许跨越 `IR_LOOP` 复用前置段的旧 `CARG`，`loop_emit_phi()` 扫描循环体时便漏过挂在 `CARG` 上的函数指针，导致 `PHI` 缺失并持续调用旧函数。上游 commit `3bdc6498c4` 新增 `cse_carg()` 规则（`lj_opt_fold.c:2511-2518`）：命中 `tref_ref(tr) < J->chain[IR_LOOP]` 时直接走 `EMITFOLD` 在循环体内重发，封堵了跨环 `CARG` 复用。

![单指令流式管道：录制即经FOLD、MEM与CSE直接落盘](assets/09-ssa-ir-opt-fold-cse-loop/fig-05.svg)

---

## 3. 内存别名分析、Load/Store 转发、DSE 与 `NARROW` 整型降窄

Lua 热路径的真正耗时大户位于高频查表（`HLOAD`/`ALOAD`）、表写入（`HSTORE`/`ASTORE`）、上值读写（`ULOAD`/`USTORE`）、结构体字段访问（`FLOAD`/`XLOAD`），以及把统一 `double` 数值转成数组下标和位运算整数。LuaJIT 用仅千余行的 `src/lj_opt_mem.c` 与 614 行的 `src/lj_opt_narrow.c`，将内存消歧与数值降窄直接嵌入 `FOLD` 管道。

### 3.1 高层语义别名分析（`AA`）：零指针图的三值消歧引擎

LuaJIT 单层 IR 保留完整表、键、字段与对象类型，`src/lj_opt_mem.c:35-39` 仅用三值 `AliasRet`（`ALIAS_NO` 精确不别名、`ALIAS_MAY` 保守可能、`ALIAS_MUST` 精确同位）分五类存储域消歧 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)：

1. **表消歧与逃逸扫描 `aa_table()`/`aa_escape()`（`lj_opt_mem.c:44-73`）**：双新分配 `TNEW`/`TDUP` 必 `ALIAS_NO`；单新分配 `taba` 对外部表 `tabb` 线性扫 `(taba, tabb)` 内有无存出 `taba` 的 `A/H/U/FSTORE`，未逃逸则 `ALIAS_NO`，否则 `ALIAS_MAY`；双外部表直接 `ALIAS_MAY`。
2. **数组/哈希消歧 `aa_ahref()`（`lj_opt_mem.c:104-159`）**：`refa == refb` 速返 `ALIAS_MUST`；解包 `IR_KSLOT` 并从 `AREF`/`HREFK` 上溯真实表 `ta`/`tb` 后：同键同表 `ALIAS_MUST`、异表交 `aa_table()`；双异驻留常量键 `ALIAS_NO`；`IR_AREF` 拆 `base + ofs`，同基址异偏移（如 `t[i]` 与 `t[i+1]`）`ALIAS_NO`；哈希引用异键类型 `ALIAS_NO`；其余同表 `ALIAS_MAY`、异表交 `aa_table()`。
3. **上值 `aa_uref()`（`491-511`）**：同函数按索引、跨函数比 `op2` 低 8 位哈希，一 `UREFO` 一 `UREFC` 则将 `UREFO` 升为带检查 `IRT_PGC` 后判 `ALIAS_NO`。
4. **字段 `aa_fref()`（`602-612`）**：异字段号 `ALIAS_NO`；同字段同对象 `ALIAS_MUST`；表元数据字段交 `aa_table()`，余者 `ALIAS_MAY`。
5. **FFI 严格别名 `aa_xref()`/`aa_cnew()`（`713-786`）**：拆 `base + ofs`（折叠两 `KPTR` 偏移差），同基址同偏移同宽同类 `ALIAS_MUST`、区间不重叠 `ALIAS_NO`、重叠或双关 `ALIAS_MAY`；异基址除成对有/无符号整型外异类型 `ALIAS_NO`，同类型再沿 `ADD` 树追 `IR_CNEW` 做 `aa_escape()`。

![AA别名分析决策树：如何零图结构判清表与指针冲突](assets/09-ssa-ir-opt-fold-cse-loop/fig-06.svg)

### 3.2 `FWD` 读写转发、`DSE` 死写消除与 OpenResty `table.nkeys`/`table.clone` 屏障

依托 `AA`，`lj_opt_mem.c` 通过 `LJFOLDX` 接入 `FOLD`，在 Load/Store 发射瞬间完成转发与死写清理：

- **S2L 与 L2L 转发**：`fwd_ahload()`（`162-255`）先沿 `J->chain[fins->o + IRDELTA_L2S]` 倒扫至 `xref`：`ALIAS_MUST` 直返 `store->op2`（S2L 省掉整次访存与类型守卫）；`ALIAS_MAY` 抬升 `lim = ref`。无冲突写时，未受损 `TNEW` 直返 `TREF_NIL`，常量键 `TDUP` 直接读模板表常量返回。最后沿读链倒扫至 `lim`，同 `op1 == xref` 即返旧 Load（L2L）。滑动窗口 `t[i-1]`/`t[i]` 由 `fwd_aload_reassoc()`（`258-278`）与 FFI `reassoc_xref()`（`804-847`）识别 `((i+k)+(-k))` 跨 `PHI` 转发 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)。
- **`ALEN` 提示与 `wasnonnil`**：`lj_opt_fwd_alen()`（`395-479`）识别 `t[#t+1] = x` 后将下标写入 `op2` 提示槽（运行时 `O(1)` 探测免二分），未改动的 `TNEW`/`TDUP` 直折 `KINT`；`lj_opt_fwd_wasnonnil()`（`974-1009`）确认同槽此前非 `nil` 后省去 `__newindex` 元表与 `niltv` 守卫。
- **表指针与 `string.buffer` 屏障**：`IRFL_TAB_ARRAY`/`NODE`/`ASIZE`/`HMASK` 与 `HREF` CSE 后由 `lj_opt_fwd_tptr()` 核查无冲突 `NEWREF`/`table.clear`；`IRFL_SBUF_W..R` 由 `lj_opt_fwd_sbuf()` 拦截跨 `IR_BUFPUT`/`lj_strfmt_put*` 误转发 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)。
- **死写消除 `DSE` 与 OpenResty 补丁**：`lj_opt_dse_ahstore()`（`352-392`）逆扫同类写链：`ALIAS_MUST` 同值则 `DROPFOLD` 弃新写；异值且 `ref > J->chain[IR_LOOP]` 时扫 `(store, nins)`，中间无 Guard 且无 `IR_ALEN` 才摘链置 `IR_NOP`（`lj_opt_dse_ustore()` 连删紧邻 `IR_OBAR`）。

正是这条扫描清单引发了 `openresty/luajit2#147` / PR `#148`（2022 年 2 月）[[17]](https://github.com/openresty/luajit2/issues/147) [[18]](https://github.com/openresty/luajit2/pull/148)：`table.nkeys(t)`（`IRCALL_lj_tab_nkeys`）与 `table.clone(t)`（`IRCALL_lj_tab_clone`）均无 `IRT_GUARD`，循环内 `t.idx = nil; n = nkeys(t); c = clone(t); t.idx = i` 中第一次 `HSTORE` 被误删为 `IR_NOP`，结果从 `0 nil` 算错成 `1 99999`。`openresty/luajit2`（`v2.1-20261117`）在 `src/lj_opt_mem.c:379-381` 补齐两项屏障（两仓 `lj_opt_mem.c` 唯一差异），并在 `src/lj_ir.h:199-200` 将 `IRFLDEF` 从 25 扩至 27 字段（增 `THREAD_EXDATA`/`THREAD_EXDATA2`）[[15]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c) [[16]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ir.h)：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_opt_mem.c:378-382 */
for (ir = IR(J->cur.nins-1); ir > store; ir--)
  if (irt_isguard(ir->t) || ir->o == IR_ALEN ||
      (ir->o == IR_CALLL && ir->op2 == IRCALL_lj_tab_nkeys) ||
      (ir->o == IR_CALLS && ir->op2 == IRCALL_lj_tab_clone))
    goto doemit;  /* No elimination possible. */
```

### 3.3 `NARROW` 浮点降窄与 `STRIPOV`：256 槽栈机与 `±2^30` 溢出外包

Lua 5.1 仅有单一数值类型 `double`。`src/lj_opt_narrow.c:22-90` 阐述了 LuaJIT 为何拒绝激进全量降窄 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_narrow.c)：现代超标量 x86-64 / ARM64 的 FPU 与整数 ALU 并行执行，强行把常规算术挪回拥挤的整数端口反而浪费一半执行带宽；且浮点算术无溢出分支，把纯数据依赖改造成带溢出守卫的控制依赖（`ADDOV`）会挤占分支预测端口与 ROB 并阻断代数化简。因此单数字模式下常规算术保持 `IRT_NUM`，仅对三类热点精准降窄（双数字 `LJ_DUALNUM` 平台如 ARM64 则在双输入本为整数时走 `ADDOV`/`SUBOV`/`MULOV`）：

1. **预测式诱导变量降窄 `lj_opt_narrow_forl()`（`lj_opt_narrow.c:590-607`）**：录制 `FORI`/`FORL` 时检查运行时 `start`/`stop`/`step` 均能无损转 `int32_t`，且满足 `step >= 0` 时 `stop + step <= 2,147,483,647.0`（或 `step < 0` 时 `stop + step >= -2,147,483,648.0`），即直接以 `IRT_INT` 录制循环索引，省去循环递增的溢出守卫。
2. **需求驱动反向传播与 256 槽嵌入式栈机（`lj_opt_narrow.c:182-422`）**：单数字模式下 `t[i + 1]` 最初录成 `CONV.int.num(ADD.num(CONV.num.int(i), 1.0))`。外层转换经 `FOLD` 的 `narrow_convert`（`lj_opt_fold.c:1309-1324`）进入 `lj_opt_narrow_convert()`，由双阶段栈机处理：
   - **采集阶段 `narrow_conv_backprop()`**：最大深度 `NARROW_MAX_BACKPROP = 100`，使用 `NarrowConv.stack[256]`（1,024 B，红区 4 槽 `maxsp = &stack[252]`）递归拆 `ADD`/`SUB`：`CONV.num.int(i)` 抵消压 `NARROW_REF i`（0 转换）；小整数 `KNUM`（`TOBIT` 许全 `int32`，余限 `checki16`）压 `NARROW_INT` + imm32（0 转换）；沿 `J->chain[CONV/TOBIT]` 或 16 槽轮询缓存 `J->bpropcache[16]`（128 B）命中亦计 0。仅当总新增转换 `count <= 1`（`343`）才提交，否则 `nc->sp = savesp` 回溯。
   - **发射阶段 `narrow_conv_emit()`**：回放 `NarrowIns` 并就地复用 `nc->stack[]` 作操作数栈，经 `emitir()` 发整型 `ADD`/`SUB`（带守卫发 `ADDOV`/`SUBOV`）并写入 `BPropEntry`；原废弃浮点转换交 `DCE` 回收。
3. **`±2^30` 溢出外包给无符号 `IR_ABC`（`161-178, 387-393, 459-461`）**：数组访问紧跟无符号 `IR_ABC(asize, idx)`（核验 `(uint32_t)idx < asize`，表数组上限 $`\text{LJ\_MAX\_ASIZE} = 2^{27} + 1 = 134,217,729`$）。当最外层常量偏移 $`k \in [-2^{30}, +2^{30})`$（`(uint32_t)k + 0x40000000u < 0x80000000u`），`calc/09.py` 核验最坏绕回：$`(-2^{31}) - 2^{30}`$ 绕回 `0x40000000`（$`1,073,741,824 \ge 2^{27}+1`$），$`(2^{31}-1) + 2^{30}`$ 绕回 `0xbfffffff`（$`3,221,225,471 \ge 2^{27}+1`$），均被 `IR_ABC` 拦截。由此 `guardot` 清零将 `ADDOV(i, 1)` 降为纯 `ADD(i, 1)`，后端 x86-64 更将其与 `AREF` 融合进单条访存 `[rbase + ridx*8 + 8]`。对 `bit.*` 与 C 数组索引，`narrow_stripov()`（`427-448`）另递归剥离 `ADDOV`/`SUBOV`（`toint`/`cindex` 连剥 `MULOV`，`tobit` 保留 `MULOV`）。

![NARROW栈机反向传播：把浮点索引链压成单条整型ADD](assets/09-ssa-ir-opt-fold-cse-loop/fig-07.svg)

---

## 4. `DCE` 与 `LOOP` 单次循环剥离：借 Copy-Substitution 免费赢得 LICM、`ABCelim` 与最小 `PHI` 集

录制器绕热循环跑回起始 PC 后，`J->state` 切入 `LJ_TRACE_END`（`src/lj_trace.c:725-745`）[[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。对于满足自环闭合且栈帧平衡（`J->cur.link == J->cur.traceno && J->framedepth + J->retdepth == 0`）并开启 `JIT_F_OPT_LOOP` 的 Trace，编译器顺序调用 `lj_opt_dce(J)` 与 `lj_opt_loop(J)`，随后进入 `lj_opt_split`、`lj_opt_sink`（见 LJT-10）与 `lj_asm_trace`（见 LJT-11）。这两道遍合计不足 530 行 C 代码，却一举攻克动态语言 LICM 难题。

### 4.1 动态语言传统 LICM 失灵的根因

传统 LICM 把无副作用、操作数定义在循环外的指令搬进 Pre-header。Mike Pall 在 2009 年 11 月 `lua-l` 公开披露与 `src/lj_opt_loop.c:24-33` 中指明，这套做法在动态语言 IR 上几乎无效 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c) [[19]](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)：循环内布满类型、哈希键、元表与越界守卫，后续指令全部控制依赖于前置 Guard，首条不可外提的变体 Guard 会封死后面全部不变量外提，且零散搬运会破坏稀疏 Snapshot 状态。LuaJIT 转而用单次循环剥离叠加复制替换重灌流式管道。

### 4.2 `lj_opt_dce`：Pre-LOOP 唯一独立死码清除遍

进入剥离前先清扫录制期废弃的指令（如 `NARROW` 废弃的 `CONV`/`ADD.num` 与 `FWD` 旁路的地址计算），避免 `loop_unroll()` 复制死码并派生伪 `PHI`。

`src/lj_opt_dce.c` 仅 75 行，两步完成 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_dce.c)：先由 `dce_marksnap()`（`21-34`）扫过全部 `nsnap` 个 Snapshot 的 `SnapEntry`，将 `ref >= REF_FIRST` 置位 `IRT_MARK` 保住侧退恢复根；再由 `dce_propagate()`（`37-56`）用栈数组 `IRRef1 *pchain[IR__MAX]` 从 `nins - 1` 倒扫至 `REF_FIRST`——已标活则清标保留，未标活且 `!ir_sideeff(ir)` 则 `*pchain[ir->o] = ir->prev` 摘链并 `lj_ir_nop(ir)` 原地置 `IR_NOP`，保留指令则更新前驱指针并标活 `op1`/`op2 >= REF_FIRST`，最后清空 `J->bpropcache`。不紧缩搬移 `IR_NOP` 是因全量重编号成本高于汇编器跳过空槽，且逆向汇编器天然按需生成，故全编译器仅此一遍独立 DCE。

### 4.3 `loop_unroll` 复制替换全流程：免费 LICM、`ABCelim` 与 5 遍最小 `PHI` 合成

`loop_unroll()`（`src/lj_opt_loop.c:265-381`）在保护调用 `lj_vm_cpcall()` 下执行单次剥离 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c)：

1. **双段切分与映射表**：记 `invar = J->cur.nins`，分配 `invar - REF_BIAS` 长度的偏置 `IRRef1 subst[]`（`subst[REF_BASE] = REF_BASE`），发射 `IR_LOOP` 分隔前置预热段（第 0 轮，立住全部控制依赖）与变体循环体（余下迭代）。
2. **逐条替换并重灌管道（`311-374`）**：遍历 `ins = REF_FIRST..invar-1`：`ins >= osnap->ref` 时由 `loop_subst_snap()` 归并复制快照（无新 Guard 则覆写复用旧槽）；普通 `IRM_N` 若双操作数未变直置 `subst[ins] = ins` 留在前置段；其余指令清 `IRT_ISPHI` 后重走 `emitir()` 进入 `FOLD -> MEM -> CSE`：
   - **免费 LICM**：不变量及不变 Guard（元表为空、函数身份、`HREFK`、类型检查）经 `CSE` 命中前置段返回 `ref == ins` 自动退出环体；`self.idx = self.idx + 1` 等跨轮读写经 `FWD` 退化为纯寄存器递推；
   - **标量演进（SCEV）与三级 `ABCelim`**：`rec_for_loop()`（`lj_record.c:480-516`）填充 `J->scev`，`rec_idx_abc()`（`1399-1436`）在 `stop + ofs < asize` 时改发针对 `stop + ofs` 的不变量 `IR_ABC` 并标 `IRT_U32`（常量 `asize`）或 `IRT_P32`（`FLOAD`）[[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)。重放时 `abc_invar()`（`lj_opt_fold.c:1943-1952`）对循环前非 `PHI` 的 `ABC` 直返 `DROPFOLD`（环体零越界检查）；`abc_k()` 合并同表常量下标为 `max(k1, k2)`；`abc_fwd()` 消除跨 `PHI` 的 `(i+k)+(-k)` 冗余检查。
3. **五遍 `loop_emit_phi()` 合成最小 `PHI` 集（`104-203, 332-372`）**：重放返回 `ref != ins && ref < invar`（非常量、非原始类型）即标 `IRT_ISPHI` 并登记 `phi[LJ_MAX_PHI]`（上限 64，超限抛 `LJ_TRERR_PHIOV`；`int <-> num` 自动插 `IR_CONV`，彻底不兼容抛 `LJ_TRERR_TYPEINS`）。结束后五遍剪枝：Pass #1 剔不变量并对非简单自递推置暂定冗余 `IRT_MARK`；Pass #2 逆扫循环体（含跨 `invar` 的 `IR_CARG` 链）与快照清活标；Pass #3 补无 `SLOAD` 的变体活跃槽 `PHI`；Pass #4 不动点传播拉活被存活 `PHI` 右值引用的候选；Pass #5 将存活 `IR_PHI` 统一追加于循环体末尾，让 LJT-11 逆向汇编器倒扫第一眼即获全部 `PHI` 寄存器提示。

![LOOP复制替换剥离：一轮重放同时完成LICM与PHI合成](assets/09-ssa-ir-opt-fold-cse-loop/fig-08.svg)

### 4.4 `TYPEINS`/`GFAIL` 回滚与 `instunroll = 4` 自适应展开

遇到延迟初始化（首轮 `nil` 次轮赋数）或交替翻转的布尔标志，`loop_unroll()` 重放第 1 轮会触发 `LJ_TRERR_TYPEINS` 或 `LJ_TRERR_GFAIL`。`lj_opt_loop()`（`415-447`）捕获两类异常 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c)：只要递减后 `J->instunroll >= 0`（默认 `JIT_P_instunroll = 4`），即调 `loop_undo()` 恢复快照 PC、回滚 `nsnap`/`nsnapmap`、经 `lj_ir_rollback()` 抹净脏指令并清 `bpropcache` 与 `IRT_ISPHI`/`IRT_MARK`，返回 `1` 令 `trace_state()` 切回 `LJ_TRACE_RECORD` 多录一轮直至稳定；超 4 轮仍抖动才放弃编译。

---

## 5. 典型故障与公开事故：当单层流式优化器撞上边界假设

单层流式管道把 `FOLD`、`AA/FWD/DSE`、`NARROW`、`ABCelim` 与 `LOOP` 紧耦合在同一块原地改写的 IR 阵列与轻量标志位上：一旦两个通道对某条隐式不变量的假设差了一比特，就可能击穿安全边界。以下三起上游公开事故与一起量化示意算例，分别对应 `LOOP+ABC`、`NARROW` 与 `MEM/FWD` 三条核心链路。

### 5.1 【公开事故】LuaJIT#1194（2024）：LOOP 剥离期表尺寸折叠绕过越界守卫

2024 年 4 月，`pwnhacker0x18` 提交了 `LuaJIT#1194`（*IR_ABC hoisting failure*），Tarantool 团队成员 Sergey Kaplun（`Buristan`）化简出十余行纯 Lua 复现，Peter Cawley（`corsix`）与 Mike Pall 于 2024 年 8 月 14 日以 commit `7369eff67d` 修复 [[23]](https://github.com/LuaJIT/LuaJIT/issues/1194) [[24]](https://github.com/LuaJIT/LuaJIT/commit/7369eff67d)。

触发链与源码根因：复现循环内先执行 `s[i] = nil`（旧表数组段 `asize` 较大），紧接着将 `s = {}` 重绑为空表（`IR_TNEW`，`asize = 0`）：

1. 录制期 `rec_idx_abc()`（`src/lj_record.c:1424`）借 `J->scev` 发现 `stop < s.asize`，发出带 `IRT_P32` 的不变量 `IR_ABC(asizeref, stop)`，其中 `asizeref` 是 `FLOAD(s, IRFL_TAB_ASIZE)`；修复前未区分 `asizeref` 原本是常量还是表字段读。
2. 进入 `loop_unroll()` 重放第 1 轮时，`s` 是循环携带 `PHI`（前置段旧大表，循环体新空表 `IR_TNEW`）。重放 `FLOAD(s, IRFL_TAB_ASIZE)` 命中 `fload_tab_tnew_asize()`（`lj_opt_fold.c:2243-2249`），被直接折叠成常量 `KINT 0`。
3. 随后重放 `IR_ABC(KINT 0, stop)` 进入 `abc_invar()`（`lj_opt_fold.c:1943-1952`）。修复前代码仅检查：

```c
/* 修复前 lj_opt_fold.c:abc_invar (commit 7369eff67d 之前) */
if (!irt_isint(fins->t) && fins->op1 < J->chain[IR_LOOP] &&
    !irt_isphi(IR(fins->op1)->t))
  return DROPFOLD;
```

因所有常量位于 `REF_BIAS` 以下且永不带 `IRT_ISPHI`，`KINT 0` 顺利通过检验，`abc_invar()` 直接返回 `DROPFOLD` 删光针对空表 `s = {}` 的越界检查，后续 `AREF` + `ASTORE` 直接越界写内存。

修复方案：Mike Pall 否决了在 `fload_tab_tnew_asize()` 加 `PHIBARRIER` 的方案（会破坏 Allocation Sinking），采纳 Peter Cawley 在 commit `7369eff67d` 中的精准切分——`rec_idx_abc()` 仅在录制期 `tref_isk(asizeref)` 为真时标 `IRT_U32`，否则标 `IRT_P32`；`abc_invar()` 改为 `irt_isu32(fins->t) || (!irref_isk(fins->op1) && !irt_isphi(IR(fins->op1)->t))`，一比特分化同时保住越界安全与表尺寸折叠。

### 5.2 【公开事故】Tarantool / LuaJIT#1262（2024）：NARROW 递归回溯漏检栈限触发缓冲区溢出

2024 年 8 月 23 日，Tarantool 团队的 Sergey Kaplun 在 ASan 模糊测试中报告 `LuaJIT#1262`（*stack-buffer-overflow in `narrow_conv_backprop`*），Mike Pall 次日以 commit `e45fd4cb71` 修复 [[25]](https://github.com/LuaJIT/LuaJIT/issues/1262) [[26]](https://github.com/LuaJIT/LuaJIT/commit/e45fd4cb71)。

触发链与源码根因：复现脚本借嵌套 `add()` 拼出深层浮点加法树并送入整数转换上下文，驱动 `NarrowConv.stack[256]`（`src/lj_opt_narrow.c:210`，红区 `maxsp = &stack[252]`）。审视 `narrow_conv_backprop()` 核心分支：

```c
/* LuaJIT/src/lj_opt_narrow.c:338-349 (对比 commit e45fd4cb71 前后) */
if (++depth < NARROW_MAX_BACKPROP && nc->sp < nc->maxsp) {
  NarrowIns *savesp = nc->sp;
  int count = narrow_conv_backprop(nc, ir->op1, depth);
  count += narrow_conv_backprop(nc, ir->op2, depth);
  /* 修复前仅检查 if (count <= 1)，漏检 nc->sp < nc->maxsp */
  if (count <= 1 && nc->sp < nc->maxsp) {
    *nc->sp++ = NARROWINS(IRT(ir->o, nc->t), ref);
    return count;
  }
  nc->sp = savesp;  /* Too many conversions, need to backtrack. */
}
```

入口虽查了 `nc->sp < nc->maxsp`，但左右子树递归返回时可能联手将 `nc->sp` 推过 `maxsp`（如 `NARROW_INT` 或 `NARROW_SEXT` 均占双槽）。当总转换数 `count <= 1` 时，逐层出栈不再复检上限便直接 `*nc->sp++ = ...`，连穿 4 槽红区击穿 C 栈上的 `NarrowConv.stack[256]`，触发 ASan 栈缓冲区溢出。

修复方案：commit `e45fd4cb71` 在写入前补入 `&& nc->sp < nc->maxsp`，超限即回退 `nc->sp = savesp` 并退回常规单次转换。排查疑似降窄引发的崩溃时，`-O-narrow` 可直接隔离该模块。

### 5.3 【公开事故】Tarantool / LuaJIT#1534（2026）：ALEN 转发漏检 NEWREF 重哈希致表长算错

2026 年 10 月 20 日，Tarantool 团队报告 `LuaJIT#1534`（*Missed check for NEWREF across ALEN forwarding*），Mike Pall 当日以 commit `95f931cb1e` 修复并合入 `openresty/luajit2`（`v2.1-20261117`）[[27]](https://github.com/LuaJIT/LuaJIT/issues/1534) [[28]](https://github.com/LuaJIT/LuaJIT/commit/95f931cb1e)。

触发链与源码根因：纯 Lua 最小复现如下：

```lua
local res = 0
for _ = 1, 4 do
  local t = {[2] = 2, [3] = 3}
  local len1 = #t   -- ALEN #1：模板表数组段为空，[2]/[3] 在哈希段，返回 0
  t.x = 1           -- NEWREF + HSTORE：插入字符串键触发 rehash，2、3 迁入数组段，#t 变为 3
  local len2 = #t   -- ALEN #2：本应重算返回 3，却被错误转发为 len1 (= 0)
  res = len2
end
assert(res == 3)    -- 断言失败，res 静默得到 0
```

按 LJT-03 的 `GCtab` 布局，稀疏表 `{[2] = 2, [3] = 3}` 构造时因缺键 `1` 而数组段为空，`#t` 返回 `0`；随后插入看似无关的字符串键 `t.x = 1` 触发 `lj_tab_newkey()` 重哈希，重算数组段容量后将键 `2`、`3` 搬进数组段，使 `#t` 合法跳变为 `3`。修复前的 `lj_opt_fwd_alen()`（`src/lj_opt_mem.c:402-416`）沿 `IR_HSTORE` 链倒扫时，仅把数字键 `HSTORE` 当作冲突，漏掉了任意键类型的 `IR_NEWREF` 均可能触发重哈希——结果不仅使 `len2` 跨 `t.x = 1` 误复用 `len1`（`0`），更让无 `len1` 的单次 `#t` 触发 `TDUP` 常量折叠（2026 年 8 月 commit `1ee778a4e3` 引入）直接返 `0`。

修复方案：commit `95f931cb1e` 先经 `aa_table()` 消歧目标表，再对 `xref->o == IR_NEWREF || irt_isnum(...)` 一律截断 `lim = ref`，彻底封堵跨重哈希 `ALEN` 误转发与误折叠。

### 5.4 【示意】网关报文加权评分热循环：四档优化的 IR 体积与周期拆解

> 以下为按机制构造的示意场景，数字为算例（全部可由 `calc/09.py` 复算，不对应任何真实公司或生产基准）。

设想一个高频网关 Worker，每秒处理 20,000 次请求，在 3.0 GHz 单核上对长度为 256 的整型向量 `scores` 执行滑动窗口加权评分并同步更新统计字段：

```lua
for i = 1, 256 do
  local w = cfg.weight
  local b = cfg.bias
  acc = acc + (scores[i] + scores[i + 1]) * w + b
  stats.last = acc
end
```

依次按 `-O0` 至 `-O3` 放开通道（`src/lj_jit.h:97-103` [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h) [[20]](https://luajit.org/running.html)），并在 `-O3` 中增设「循环内混入外部动态键写破坏 `AA`」的对照项，量化拆解如下（口径见 `calc/09.py`）：

| 优化档位 | 开启核心通道 | Pre-roll + 环体 IR 槽数（总字节） | 环体 Guard / Load / Store | 每迭代周期（相对 `-O0`） | 单请求 256 迭代耗时 | 20k RPS 单核占比 |
|---|---|---|---|---|---|---|
| `-O0` | 无 IR 优化（仅基础录制） | 0 + 46（368 B） | 16 / 10 / 2 | 28.0 cyc（1.00×） | 7,168.0 cyc / 2.39 μs | 47.8 ms/s（4.8%） |
| `-O1` | `fold` + `cse` + `dce` | 0 + 32（256 B） | 11 / 8 / 2 | 19.5 cyc（1.44×） | 4,992.0 cyc / 1.66 μs | 33.3 ms/s（3.3%） |
| `-O2` | + `narrow` + `loop` | 28 + 15（344 B） | 5 / 4 / 2 | 9.0 cyc（3.11×） | 2,318.0 cyc / 0.77 μs | 15.5 ms/s（1.5%） |
| `-O3`（默认） | + `fwd` + `dse` + `abc` + `sink` + `fuse` | 26 + 8（272 B） | 1 / 1 / 1 | 3.5 cyc（8.00×） | 910.0 cyc / 0.30 μs | 6.1 ms/s（0.6%） |
| `-O3`（AA 破坏） | 循环内插入 `other[dyn_key] = v` | 26 + 19（360 B） | 4 / 6 / 2 | 10.5 cyc（2.67×） | 2,702.0 cyc / 0.90 μs | 18.0 ms/s（1.8%） |

各档杠杆清晰可见：`-O0 -> -O1`（1.44×）由 `FOLD`/`CSE` 合并单轮内重复 `FLOAD` 与常量键定位（46 → 32 条）；`-O1 -> -O2`（累计 3.11×）由 `NARROW` 将 `i` 与 `scores[i+1]` 压成单条整型 `ADD(i, 1)`、`LOOP` 剥离 28 条前置预热指令（环体降至 15 条 IR、5 守卫）；`-O2 -> -O3`（累计 8.00×）叠加 `ABCelim` 提前越界检查、`fwd_aload_reassoc()` 跨 `PHI` 转发 `scores[i+1] -> scores[i]`、L2L 清空 `cfg` 环内读取及 `wasnonnil` 省 `stats.last` 元表守卫，环体仅余 8 条核心 IR 与 1 条边界守卫（总计 272 B），单请求降至 0.30 μs（20k RPS 单核 0.6%）。反过来，一旦循环内插入外部表动态键写 `other[dyn_key] = v`，`aa_table()` 保守返回 `ALIAS_MAY` 立刻截断跨轮转发并召回元表守卫，每迭代弹回 10.5 cyc、单请求 0.90 μs（比干净 `-O3` 慢 2.97 倍）。

![四档优化与三起缺陷：各通道收益边界与失效触发条件](assets/09-ssa-ir-opt-fold-cse-loop/fig-09.svg)

---

## 6. 生产排障与调优 Runbook 清单

- [ ] **用 `luajit -jdump=i` 核对 `IR_LOOP` 分隔位置**：确认热循环 Trace 产出 `LOOP`；若缺失，多因帧不平衡、分支未闭合或 NYI 截断（按 LJT-08/LJT-12 排查）。
- [ ] **盘点 `IR_LOOP` 后 Guard 与 Load 密度**：健康变体段仅留诱导算术、新访存与边界比较；若反复出现同 `HREFK`/`FLOAD(TAB_ARRAY)`/`EQ(TAB_META, NULL)`，说明被冲突写截断。
- [ ] **用 `-O-fwd`/`-O-dse`/`-O-abc`/`-O-narrow`/`-O-loop`/`-O-fold` 二分隔离**：面对 `-joff` 正常而 `-O3` 异常，逐关通道（`luajit.org/running.html` [[20]](https://luajit.org/running.html)）迅速锁进单文件。
- [ ] **消除热循环内 `ALIAS_MAY` 外部动态键写**：将只读配置字段提到循环外 `local`，或隔离写入键类型/常量键，避免动态 `HSTORE`/`table.clear` 击穿 `aa_table()`。
- [ ] **对齐 `NARROW` 诱导变量与 `±2^30` 偏移条件**：保持 `for` 起止步长在 `int32` 且 `stop + step` 不溢出，数组下标用 `i`/`i + k`，避开 `t[x + 1.5]` 与 `t[a + b]`。
- [ ] **控制循环 `IR_PHI` 数量防 `LJ_TRERR_PHIOV`（上限 64）**：单循环变体状态超 64 会中止；拆分循环职责并将 `PHI` 控在 32 以内，同步减轻寄存器溢出。
- [ ] **消除 `LJ_TRERR_TYPEINS` 延迟初始化展开**：`jit.v` 频现 `loop unroll`/`type instability` 时，把首轮 `nil` 次轮赋数的槽位改为稳定同类型初值，免去 `instunroll` 回滚重录。
- [ ] **核验 `openresty/luajit2` 已含 `#148` 与 `#1534`**：热路径混用 `table.nkeys`/`table.clone` 与表覆写，或稀疏表交替 `#t` 与插新键时，确认含 PR `#148` 与 `95f931cb1e`（`v2.1-20261117` 已合）。
- [ ] **排查 2024 年 8 月前旧基线的 `#1194` 与 `#1262`**：若循环内重绑新表按 `for` 索引写或拼深层算术树，评估升级至含 `7369eff67d` 与 `e45fd4cb71` 的版本。
- [ ] **配 `table.new` 与 `t[#t + 1] = x` 吃满 `ALEN` 提示**：预分配数组段避免 `NEWREF` 重哈希，保持紧邻 `#t` + 追加惯用型使 `lj_opt_fwd_alen()` 自动填 `op2` 提示。
- [ ] **监控 `maxrecord`（4,000）与 `maxirconst`（500）**：触发 `trace too long`/`too many constants` 先清无意义展开与重复常量，再审慎微调防撑爆 32 KiB L1d。
- [ ] **遵循 `aa_xref()` 严格别名规避 FFI 双关**：热循环操作 `cdata` 结构体保持同类型偏移；确需跨类型别名读同一内存时用 `volatile` 或联合体强制重载。

---

## 延伸阅读

- **本系列前导篇**：[LJT-08｜Trace JIT 编译与机器码生成｜Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树](./08-trace-jit-hotcount-recording.md)——梳理字节码如何被录制器转为初始 SSA IR 流并建立稀疏 Snapshot。
- **本系列后续篇**：[LJT-10｜Trace JIT 编译与机器码生成｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)——承接 `lj_opt_loop()` 后的 `lj_opt_sink()`，拆解临时表如何实现循环内零堆分配。
- **本系列后端篇**：[LJT-11｜Trace JIT 编译与机器码生成｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md)——看汇编器如何利用尾部 `IR_PHI`、`prev`→`r|s` 原地复用与 `ADD(i, 1)` 寻址融合生成机器码。
- **本系列容器基础**：[LJT-03｜值表示、容器与内存布局｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)——深入理解 `IRFL_TAB_*` 与 `NEWREF` 重哈希对 `ALEN` 的影响。
- **跨语言对照**：[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)（HotSpot C2 Sea-of-Nodes 图 IR 与分层编译）、[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)（CPython 3.15 Tier 2 微操作 Trace 优化器）。

---

## 参考文献

[1] LuaJIT Project. `src/lj_ir.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.h)

[2] LuaJIT Project. `src/lj_ir.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ir.c)

[3] LuaJIT Project. `src/lj_iropt.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_iropt.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_iropt.h)

[4] LuaJIT Project. `src/lj_opt_fold.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)

[5] LuaJIT Project. `src/host/buildvm_fold.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_fold.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_fold.c)

[6] LuaJIT Project. `src/lj_opt_mem.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)

[7] LuaJIT Project. `src/lj_opt_narrow.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_narrow.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_narrow.c)

[8] LuaJIT Project. `src/lj_opt_loop.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_loop.c)

[9] LuaJIT Project. `src/lj_opt_dce.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_dce.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_dce.c)

[10] LuaJIT Project. `src/lj_jit.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)

[11] LuaJIT Project. `src/lj_trace.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[12] LuaJIT Project. `src/lj_record.c` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[13] LuaJIT Project. `src/lj_def.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[14] LuaJIT Project. `src/host/buildvm.h` (commit `b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.h)

[15] OpenResty Project. `openresty/luajit2` `src/lj_opt_mem.c` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c)

[16] OpenResty Project. `openresty/luajit2` `src/lj_ir.h` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ir.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ir.h)

[17] XmiliaH / OpenResty. `openresty/luajit2#147`: Invalid `HSTORE` elimination over `nkeys` and `clone` (2022) [https://github.com/openresty/luajit2/issues/147](https://github.com/openresty/luajit2/issues/147)

[18] OpenResty Project. `openresty/luajit2#148`: Do not eliminate `HSTORE` over `nkeys` and `clone` (2022) [https://github.com/openresty/luajit2/pull/148](https://github.com/openresty/luajit2/pull/148)

[19] Mike Pall. LuaJIT 2.0 intellectual property disclosure (`lua-l`, Nov 2009) [http://lua-users.org/lists/lua-l/2009-11/msg00089.html](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)

[20] LuaJIT Official Docs. Running LuaJIT (`-O` flags, 2026) [https://luajit.org/running.html](https://luajit.org/running.html)

[21] Tarantool Wiki. LuaJIT 2.0 SSA IR Specification (2024) [https://github.com/tarantool/tarantool/wiki/LuaJIT-SSA-IR](https://github.com/tarantool/tarantool/wiki/LuaJIT-SSA-IR)

[22] Tarantool Wiki. LuaJIT Optimizations Catalog (2024) [https://github.com/tarantool/tarantool/wiki/LuaJIT-Optimizations](https://github.com/tarantool/tarantool/wiki/LuaJIT-Optimizations)

[23] pwnhacker0x18 / Sergey Kaplun / Peter Cawley. `LuaJIT#1194`: `IR_ABC` hoisting failure (2024) [https://github.com/LuaJIT/LuaJIT/issues/1194](https://github.com/LuaJIT/LuaJIT/issues/1194)

[24] Peter Cawley / Mike Pall. LuaJIT commit `7369eff67d`: Fix `IR_ABC` hoisting (2024) [https://github.com/LuaJIT/LuaJIT/commit/7369eff67d](https://github.com/LuaJIT/LuaJIT/commit/7369eff67d)

[25] Sergey Kaplun (Tarantool). `LuaJIT#1262`: `stack-buffer-overflow` in `narrow_conv_backprop` (2024) [https://github.com/LuaJIT/LuaJIT/issues/1262](https://github.com/LuaJIT/LuaJIT/issues/1262)

[26] Mike Pall. LuaJIT commit `e45fd4cb71`: Fix limit check in `narrow_conv_backprop()` (2024) [https://github.com/LuaJIT/LuaJIT/commit/e45fd4cb71](https://github.com/LuaJIT/LuaJIT/commit/e45fd4cb71)

[27] Sergey Kaplun (Tarantool). `LuaJIT#1534`: Missed check for `IR_NEWREF` across `IR_ALEN` forwarding (2026) [https://github.com/LuaJIT/LuaJIT/issues/1534](https://github.com/LuaJIT/LuaJIT/issues/1534)

[28] Mike Pall. LuaJIT commit `95f931cb1e`: Check for `IR_NEWREF` in `IR_ALEN` forwarding (2026) [https://github.com/LuaJIT/LuaJIT/commit/95f931cb1e](https://github.com/LuaJIT/LuaJIT/commit/95f931cb1e)

[29] Peter Cawley (`corsix`). `LuaJIT#1244`: Phi elimination fails to traverse FFI vararg `IR_CARG` (2024) [https://github.com/LuaJIT/LuaJIT/issues/1244](https://github.com/LuaJIT/LuaJIT/issues/1244)

[30] Peter Marreck / Peter Cawley. `LuaJIT#1499`: Incorrect result from `uint64_t` cdata division loop (2026) [https://github.com/LuaJIT/LuaJIT/issues/1499](https://github.com/LuaJIT/LuaJIT/issues/1499)

---

上一篇：[LJT-08｜Trace JIT 编译与机器码生成｜Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树](./08-trace-jit-hotcount-recording.md) · [目录](./README.md) · 下一篇：[LJT-10｜Trace JIT 编译与机器码生成｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)
