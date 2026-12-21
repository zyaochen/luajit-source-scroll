# LJT-06｜字节码与 DynASM 解释器｜DynASM 汇编解释器：寄存器约定、快速分发与内建 Fast Function

> 多数工程师把 LuaJIT 的性能优势归因于 Trace JIT，却忽略了一个反直觉的事实：即使以 `jit.off()` 或 `-joff` 彻底关闭即时编译，LuaJIT 2.1 的纯解释器仍领先标准 PUC-Rio Lua 2 至 4 倍，并在多项基准上追平或超过早期 V8 的基线 JIT。这套红利源自构建期由 DynASM 与 `buildvm` 生成的手写汇编内核——它把虚拟机状态钉死在硬件寄存器中，把全局态、热度表与双跳表打包进连续 6,384 字节 `GG_State`，以复制式直接线程化分发隐藏分支与加载延迟，并用 57 条纯汇编 Fast Function 绕开了高频标准库调用的 C 栈帧切换。

## 导读 · 先给结论

当动态语言关闭 JIT、处于冷启动预热期，或落入含 NYI 字节码与不可录制 C 回调的路径时，吞吐上限完全取决于解释器主循环。标准 Lua 5.1 采用纯 C 巨型 `switch` 循环（`luaV_execute`）[[21]](https://www.lua.org/source/5.1/lvm.c.html)；LuaJIT 2.1 将解释器下沉至跨架构汇编模板 `vm_*.dasc`，经构建期工具链编码为目标码 `lj_vm.S` 与 16 位偏移表 `lj_bc_ofs[]` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc) [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.c)。

对照官方 LuaJIT 2.1（`b82d612fe6`）与 OpenResty `openresty/luajit2`（`v2.1-20261117`）源码，核心结论如下：

- **构建期热冷分区与 64 KiB 偏移上限**：巨型 `switch` 菱形控制流与 Computed `goto` 尾合并会破坏寄存器分配与硬件 BTB。LuaJIT 借 DynASM 把热路径排入 `.code_op`、慢路径剥离至 `.code_sub`，并以 `uint16_t lj_bc_ofs[161]`（仅 322 B）将解释器体量锁在 64 KiB 偏移上限内。
- **跨架构固定寄存器契约**：x86-64 `LJ_GC64` 下（`vm_x64.dasc:21-57`），`BASE` 占 caller-save `rdx`（跨 C 调用重载），`PC`/`DISPATCH`/`KBASE` 在 POSIX 钉死 `rbx`/`r14`/`r15`（Win64 为 `rsi`/`rbx`/`rdi`），`RA`/`RB`/`RC(RD)` 占 `rcx`/`rbp`/`rax` 且 `OP` 复用 `ebp`；ARM64 下（`vm_arm64.dasc:30-60`），`BASE`/`KBASE`/`PC`/`GLREG`/`LREG`（`x19`–`x23`）及三项 NaN 常量 `TISNUM`/`TISNUMhi`/`TISNIL`（`x24`–`x26`）全部常驻 callee-save 寄存器。
- **`GG_State` 连续打包与零分支跳表覆写**：`GG_State` 在 x86-64 占 6,384 B（ARM64 占 6,376 B，占 32 KiB L1d 不足 20%），将 `L`、`g`、`J`、`hotcount[64]`、`dispatch[257]` 与 `bcff[57]` 紧邻排布，`GG_DISP2HOT = -128` 精准踩在 x86-64 `disp8` 下界。`lj_dispatch_update` 按 6 位 `DISPMODE_*` 原地覆写动态表，热路径单条 `jmp [DISPATCH+OP*8]` 零条件判断。
- **按 CPU 管线分流的预解码分发**：x86-64 与 ARM64 借乱序窗口采用 6 指令合并 `ins_NEXT`，跳转前预解码 `OP`/`RA`/`RD`；ARM32、PowerPC 与 MIPS 顺序核拆出 `ins_next1`/`2`/`3` 与指令体交错调度，掩盖 load-use 延迟。
- **57 条汇编 Fast Function 绕开 C 帧同步税**：标准库按 `LJLIB_ASM`（28）、`LJLIB_ASM_`（29）、`LJLIB_CF`（164，含 `table.insert`）与 `LJLIB_LUA`（8，含 `table.remove`/`table.move`/`string.len`）四级注册。57 个汇编 FF 经 `GG->bcff[i]` 直入 `->ff_*`，零 `L->base`/`L->top` 写回，仅失配时落入 `->fff_fallback` 调 `lj_ffh_*`。

![解释器四代演进：从C语言switch到DynASM汇编内核](assets/06-dynasm-assembly-interpreter/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | C 解释器的编译器天花板、DynASM + `buildvm` 流水线与冷热分区 | `dynasm.lua`、`buildvm.c`、`buildvm_asm.c`、`lvm.c` | `fig-02` |
| 第 2 章 | x86-64（POSIX/Win64）与 ARM64 固定寄存器契约及核心字节码拆解 | `vm_x64.dasc`、`vm_arm64.dasc`、`lj_arch.h` | `fig-03`、`fig-04` |
| 第 3 章 | `GG_State` 内存剖面、直接线程化分发流水与 `lj_dispatch_update` 状态机 | `lj_dispatch.h`、`lj_dispatch.c`、`vm_arm.dasc`、`vm_ppc.dasc` | `fig-05`、`fig-06`、`fig-07` |
| 第 4 章 | 标准库四级分发、57 条汇编 Fast Function 与 `lj_ffh_*` 慢路径协议 | `lj_ff.h`、`lj_lib.h`、`lj_lib.c`、`buildvm_lib.c`、`lib_math.c`、`lib_table.c` | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 `debug.sethook` 与慢路径叠加示意算例 | `LuaJIT#1266/#1275`、`#1391/#1400/#1415`、`#1531` | `fig-09` |
| 第 6 章 | 12 条解释器构建、硬件 CFI 与生产热路径排障 Runbook 清单 | CET/BTI、ICF、Hook 审计与 FF 快路径巡检 | 12 条检查项 |

---

## 1. 为什么手写汇编解释器在关闭 JIT 后仍快过 C 解释器

2010 年 3 月，Mike Pall 在 `lua-l` 邮件列表公布了关闭 JIT 后的实测数据：仅凭纯解释器，LuaJIT 2.0 就在 Computer Language Benchmarks Game 的 8 项测试中于 6 项跑赢了当时已带 JIT 的 Google V8（在 `k-nucleotide` 与 `pidigits` 上分别快 2.78 倍与 2.39 倍）[[22]](http://lua-users.org/lists/lua-l/2010-03/msg00305.html)。现代 C/C++ 优化编译器在常规代码上早已胜过人类手写汇编，唯独在字节码解释器主循环上频频失手。

### 1.1 C `switch` 菱形控制流与 Computed `goto` 的编译器天花板

标准 PUC-Rio Lua 5.1 的解释器全部塞在 `src/lvm.c` 的 `luaV_execute()` 函数中 [[21]](https://www.lua.org/source/5.1/lvm.c.html)。每条字节码先过循环顶部的钩子判断（`L->hookmask & (LUA_MASKLINE|LUA_MASKCOUNT)`），再经 `switch (GET_OPCODE(i))` 跳转。以 `OP_ADD` 为例，`RKB(i)`/`RKC(i)` 需按位掩码分支区分寄存器与常量，慢路径再用 `Protect()` 宏写回 `L->savedpc`、调用元方法并重载 `base`，最后 `continue` 回到循环头。

2011 年 2 月，Mike Pall 在回复 Josh Haberman 的长信中点破了 C 编译器的三重结构困境 [[23]](http://lua-users.org/lists/lua-l/2011-02/msg00742.html)：

1. **巨型嵌套菱形 CFG 瓦解全局寄存器分配**：几十个 `case` 与上百条元方法/GC/扩容慢路径在首尾汇合，形成编译器图着色算法最忌讳的嵌套菱形图。只要某条冷路径存在可能产生别名的外部函数调用，不变量外提就会失效，高频变量 `pc`/`base`/`k` 被迫溢出到栈槽，热路径充斥冗余读写。
2. **单一间接跳转点拖垮硬件 BTB**：所有字节码尾部都跳回同一个循环头，全虚拟机挤占同一条间接跳转指令。CPU 分支目标缓冲（BTB）按跳转指令地址记录历史，不同指令交替切换让间接分支误预测率居高不下，单次冲刷动辄损失 15–20 周期。
3. **Computed `goto` 难逃尾合并与寄存器漂移**：即便用 GCC/Clang 的 `goto *dispatch[op]` 在每条 `case` 尾部复制分发，编译器眼中的 CFG 变成任意节点互通的稠密图，`-O2`/`-O3` 的尾合并（tail-merging）与 CSE 常把复制出的分发尾部重新折叠回单点；且 C 语言无法要求分配器在每条 `goto` 出口前把 `PC`/`BASE`/`DISPATCH` 固定在同一组物理寄存器，导致块间夹杂大量搬运指令。

横向对照兄弟书也能印证同一趋势：[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)记录了 CPython 3.14+ 引入尾调用解释器绕开单函数寄存器退化的演进，[《Erlang 源码长卷》](https://zyaochen.github.io/erlang-source-scroll/)则展示了 BEAM 如何在 OTP 24 转向 BeamAsm 直接发射本地汇编。LuaJIT 选择了更彻底的构建期预处理汇编路线。

### 1.2 DynASM 与 `buildvm` 构建期流水线

LuaJIT 不直接维护裸 GNU `as` 或 MASM 文本，因为解释器代码既要读取 C 结构体偏移（`offsetof(GCtab, node)`、`GG_DISP2HOT`），又要按 `LJ_DUALNUM`/`X64WIN`/`LJ_ABI_BRANCH_TRACK` 条件编译，并兼容 ELF、Mach-O、PE/COFF 多目标格式。Mike Pall 为此编写了动态汇编预处理器 DynASM（`dynasm/dynasm.lua` 1.5.0）与构建期编码器 `src/host/buildvm.c` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.c) [[18]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/dynasm/dynasm.lua) [[20]](https://luajit.org/dynasm.html)。LuaJIT 1.1 曾以 DynASM 做运行时 x86 JIT 后端；2.0/2.1 将 JIT 后端改为轻量定制发射器，而把 DynASM 专门用于构建期多架构解释器生成。

![构建期流水线：vm.dasc经DynASM编成lj_vm.S与偏移表](assets/06-dynasm-assembly-interpreter/fig-02.svg)

`src/Makefile:666-710` 将构建过程分为四步：

1. **自举 `minilua`**：编译单文件极简解释器 `src/host/minilua.c`（仅宿主机运行，不进入产物），免除外部 Lua 依赖。
2. **预处理 `vm_*.dasc` 生成 `host/buildvm_arch.h`**：`minilua` 执行 `dynasm.lua` 解析目标架构源码（GC64 x64 读 `vm_x64.dasc`，ARM64 读 `vm_arm64.dasc`）。以 `|` 开头的汇编行编入字节数组 `build_actionlist`，普通 C 行原样保留，外层可用 `for (op = 0; op < BC__MAX; op++) build_ins(...)`（`vm_x64.dasc:4941`）批量展开字节码，内层精确掌控每条指令的物理寄存器 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)。
3. **运行 `host/buildvm` 编码整块机器码**：`buildvm.c:60-75` 包含目标架构编码器（`dasm_x86.h`/`dasm_arm64.h` 等）与 `buildvm_arch.h`。`build_code()` 依次调用 `dasm_init` → `build_backend` → `dasm_link` → `dasm_encode` 一次性把整个解释器编码进扁平字节缓冲区 `ctx->code`，同时由 `collect_reloc()`（`buildvm.c:134-154`）登记全部外部 C 符号重定位，并记录 104 个字节码标签与全局标签偏移 [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.c)。
4. **单源六模式发射产物**：同一份 `BuildCtx` 经 `buildvm -m <mode>` 产出全部目标汇编与头文件，保证编号、偏移、Fast Function 与 JIT 录制表原子对齐：

| `buildvm -m` 模式 | 输出产物 | 核心生成逻辑 | 对应源码 |
|---|---|---|---|
| `elfasm`/`machasm`/`coffasm`/`peobj` | `lj_vm.S` / `lj_vm.obj` | 发射原始 `.byte`/`.long` 机器码、外部重定位与 `.debug_frame`/`.eh_frame` | `buildvm_asm.c` [[17]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_asm.c) |
| `bcdef` | `lj_bcdef.h` | 生成 `const uint16_t lj_bc_ofs[161]`（104 字节码 + 57 汇编 FF）与 `lj_bc_mode[]` | `buildvm.c:312-322`、`buildvm_lib.c:148` |
| `ffdef` | `lj_ffdef.h` | 扫描 12 份 `lib_*.c` 生成 `FFDEF(name)` 与 `FF_NUM_ASMFUNC 57` | `buildvm_lib.c:135, 438` [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_lib.c) |
| `libdef` | `lj_libdef.h` | 生成各库函数表与紧凑字节码注册流 `uint8_t lj_lib_init_*[]` | `buildvm_lib.c:50-134` |
| `recdef` | `lj_recdef.h` | 生成 `recff_idmap[]` 与 `recff_func[]` 映射 JIT 录制器 | `buildvm_lib.c:229-247, 453` |
| `vmdef`/`folddef` | `jit/vmdef.lua`、`lj_folddef.h` | 生成调试元数据与 IR 折叠规则半完美哈希表 | `buildvm.c:325-369`、`buildvm_fold.c` |

`src/host/buildvm_asm.c:13-136` 藏有一条关键工程约束 [[17]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_asm.c)：`lj_vm.S` 里绝大多数指令并非文本助记符，而是 DynASM 预先编码的原始 `.byte`（x64）或 `.long`（ARM64）字节流，仅在外部符号调用点（x64 `0xe8 call`/`0xe9 jmp`/`0x0f 0x8x jcc` 或 ARM64 `bl`）切回带符号指令供链接器填补重定位。这杜绝了不同版本汇编器改动编码长度导致 `lj_bc_ofs[]` 偏移失准，同时 `emit_asm_debug()`（`vm_x64.dasc:4947`）手写 DWARF 栈帧展开表，让 GDB 与 C++ 异常展开器能无损穿透汇编内核。

### 1.3 `.code_op` 与 `.code_sub` 热冷分区与 64 KiB 偏移上限

每份 `vm_*.dasc` 顶部均声明 `.section code_op, code_sub`（`vm_x64.dasc:6`、`vm_arm64.dasc:6`），链接时把全部 104 条字节码热路径排在低地址 `.code_op`，把元方法（`->vmeta_*`）、栈扩容、GC 步进、Hook 蹦床与异常处理剥离到高地址 `.code_sub`。该隔离带来三项收益：热路径类型守卫全部成为前向跳转，契合硬件「前向不跳转」静态分支预测；紧凑热指令彼此紧邻，避免冷路径污染 L1i 缓存行；并且 `lj_bc_ofs[]` 采用 `uint16_t` 相对偏移配合 `src/lj_vm.h:120` 的 `makeasmfunc(ofs)`：

```c
/* LuaJIT/src/lj_vm.h:117-120 */
LJ_ASMF char lj_vm_asm_begin[];
#define makeasmfunc(ofs) lj_ptr_sign((ASMFunction)(lj_vm_asm_begin + (ofs)), 0)
```

按 `calc/06.py` 核算：161 项 `uint16_t` 偏移表仅占 322 B（比 64 位绝对指针表 1,288 B 压缩 4 倍，且在 PIE/共享库中零动态重定位），在 ARM64e PAC 平台还会由 `lj_ptr_sign` 统一签名 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h)。`uint16_t` 65,535 B（约 64 KiB）的寻址上限同时成为硬体量红线，倒逼整个解释器内核始终贴合现代 CPU 的 32–64 KiB L1i 容量。

---

## 2. 跨架构固定寄存器契约：x86-64 与 ARM64 如何死锁解释器状态

手写汇编解释器的首要纪律是在全部 104 条字节码、57 条汇编 Fast Function 与内部子例程之间锁死同一套全局寄存器契约，使指令交接全程停留在物理寄存器堆内，零冗余栈搬运。

### 2.1 x86-64（POSIX System V vs Win64）固定寄存器与 `CFRAME` 布局

x86-64 扣除 `rsp` 仅余 15 根通用寄存器，且 POSIX System V（`rdi`/`rsi` 为 `CARG1`/`CARG2`）与 Win64（`rdi`/`rsi`/`rbx` 为 callee-save）的调用约定截然不同。`src/vm_x64.dasc:21-57` 精确贴合两套 ABI 分配每一根寄存器 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)：

```text
/* LuaJIT/src/vm_x64.dasc:21-57 (LJ_GC64 模式固定寄存器契约) */
BASE     = rdx                // 当前 Lua 帧栈底（caller-save，跨 C 调用后从 L->base 重载）
POSIX:   KBASE=r15, PC=rbx, DISPATCH=r14   // 三者皆 C callee-save；PC 占无 REX 前缀的 rbx
X64WIN:  KBASE=rdi, PC=rsi, DISPATCH=rbx   // 三者皆 Win64 callee-save 且全部免 REX 前缀
RA       = rcx (cl/ch)        // 操作数 A
RB / OP  = rbp / ebp          // C callee-save；分发期作 OP，进处理器后释作 RB 或暂存 L*
RC / RD  = rax (al/ah)        // 操作数 C 与 16 位 D（兼 C 返回值）
TMPR     = r10, ITYPE = r11   // 临时与高 17 位标签移位专用寄存器
```

四处硬件级取舍决定了这套映射的效率：

1. **`BASE` 刻意选用 caller-save `rdx`**：任何外部 C 调用（如 `lj_tab_newkey`、`lj_gc_step`）都可能触发虚拟栈扩容搬迁 `L->stack`，从 C 返回后本就要重载 `mov BASE, L:RB->base`；因此把稀缺的 callee-save 寄存器全让给跨 C 调用不变的 `PC`/`DISPATCH`/`KBASE`/`RB`。
2. **优先把无 REX 前缀寄存器留给 `PC`**：访问 `r8`–`r15` 需附加 1 字节 REX 前缀，Win64 下三锚点全部免 REX；POSIX 下把每条指令都读写 `[PC]` 的 `PC` 放在 `rbx` 上，缩减整份解释器代码密度。
3. **借 `al`/`ah` 子字节寻址与 `OP`/`RB` 分时复用**：`ins_NEXT` 用 `mov RCd, [PC]` 载入整条 32 位 `BCIns` 后，零移位直接 `movzx OP, RCL` 与 `movzx RAd, RCH` 拆出 `OP` 和 `RA`，再 `shr RCd, 16` 把高 16 位降入 `RD`；进入 ABC 指令后 `OP`（`ebp`）立即释放，`ins_ABC` 再次借 `ah`/`al` 拆出 `RB` 与 `RC`。
4. **`L` 沉入 `CFRAME` 栈槽并维持 16 字节对齐**：热路径算术与表操作用不到 `lua_State*`，仅慢路径从 `SAVE_L` 读出。POSIX 启用外部 DWARF 展开（`!NO_UNWIND`，`vm_x64.dasc:143-189`）时，`saveregs` 仅保存 `rbp`/`rbx`/`r15`/`r14` 四根寄存器并 `sub rsp, 40`（`CFRAME_SPACE = 40 B`，连返回地址共 80 B，不碰 `r12`/`r13`），栈顶依次布局 `TMP1`/`MULTRES`、`SAVE_NRES`/`SAVE_ERRF`、`SAVE_L`、`SAVE_PC`、`SAVE_CFRAME`；Win64（`vm_x64.dasc:101-139`）则在 `[rsp]`..`[rsp+24]` 预留 32 B 被调方影子区，同时将入口调用方 32 B 影子区就地复用为 `SAVE_*` 槽位。

### 2.2 ARM64（AAPCS64）寄存器富余红利与交错依赖调度

ARM64 提供 31 根通用寄存器与 10 根连续 callee-save（`x19`–`x28`）。`src/vm_arm64.dasc:30-79` 将全部热状态与常用 NaN 哨兵一并常驻硬件寄存器 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)：

```text
/* LuaJIT/src/vm_arm64.dasc:31-60 (AAPCS64 固定寄存器契约) */
BASE=x19, KBASE=x20, PC=x21, GLREG=x22, LREG=x23   // 全部 C callee-save；L 与 GL 均常驻
TISNUM=x24 (LJ_TISNUM<<47), TISNUMhi=x25 (<<15), TISNIL=x26 (-1LL, w26 兼 ST_INTERP)
RA=x27, RC=x28 (callee-save), RB=x17, INS=x16, ITYPE=x15, TMP0..3=x8..x11, fp=x29
```

![跨架构固定寄存器契约：x86-64精打细算而ARM64常驻常量](assets/06-dynasm-assembly-interpreter/fig-03.svg)

对照 x86-64，ARM64 呈现四项截然不同的微架构策略：

1. **锚点反转：`GLREG` 取代 `DISPATCH`**：ARM64 `ldr` 仅支持无符号 12 位缩放正偏移（0..32,760 B，步长 8 B），不支持大负位移。`vm_arm64.dasc` 将 `x22` 锚定在低地址的 `global_State`：访问 `GL->hookmask` 等字段走极小正偏移，分发查表先算 `add TMP1, GL, INS, uxtb #3`，再以单条 `ldr TMP0, [TMP1, #GG_G2DISP]`（`+3,992 B = 499×8`）载入目标地址 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc) [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h)。
2. **三根寄存器常驻 NaN 标签常量**：ARM64 定长 32 位指令无法单条塞入 64 位立即数。解释器入口执行一次 `init_constants`（`vm_arm64.dasc:305-309`）将 `TISNIL`/`TISNUM`/`TISNUMhi` 钉在 `x24`–`x26`，使全篇 `LJ_DUALNUM=1` 的 `checkint` 缩成 `cmp TISNUMhi, reg, lsr #32; bne target` 两条指令，整数装箱 `add_TISNUM` 仅需单条 `add`，且 `w26`（`-1`）复用为 `~LJ_VMST_INTERP`。
3. **手工按依赖列错列排布**：`vm_arm64.dasc:13-14` 刻意采用相差 1 格的锯齿缩进标识独立数据依赖链，在双发射或弱乱序 ARM64 核上也能填满发射宽度。
4. **`CFRAME_SPACE = 208 B` 与安全指令护航**：入口一次保存 `x19`–`x28`、`d8`–`d15`、`fp`/`lr` 及 48 B 槽位（并用 `stp_unwind` 适配 macOS Compact Unwind 与 Windows ARM64 差异）；`vm_arm64.dasc:82-105` 同时内建 ARM64e PAC（`pacibsp`/`braaz`/`retab`）与 ARMv8.5 BTI（`bti j`/`bti c`/`bti jc`）宏，对应 `vm_x64.dasc:194-198` 的 `endbr64` [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)。

### 2.3 核心字节码热路径拆解：`BC_ADDVN`、`BC_TGETS`、`BC_CALL` 与 `BC_FUNCF`/`BC_FUNCC`

以最常见的浮点常量加法 `BC_ADDVN`（x86-64 `LJ_DUALNUM=0`，展开自 `vm_x64.dasc:3380-3467, 212-219`）观察完整热路径 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)：

```asm
lj_BC_ADDVN:
  movzx ebp, ah                  ; ins_ABC: RB = 变量槽（RA 已在 rcx）
  movzx eax, al                  ; ins_ABC: RC = 数值常量索引
  mov   r11, [rdx + rbp*8]       ; 读操作数 TValue
  sar   r11, 47                  ; 提取有符号 itype
  cmp   r11d, -14                ; LJ_TISNUM = ~13u (-14)
  jae   lj_vmeta_arith_vn        ; 前向跳 .code_sub（静态预测不跳转）
  movsd xmm0, qword [rdx + rbp*8]
  addsd xmm0, qword [r15 + rax*8]; 直加 KBASE[RC]
  movsd qword [rdx + rcx*8], xmm0; 写回 BASE[RA]
  mov   eax, [rbx]               ; --- ins_NEXT 复制分发尾（6 条指令）---
  movzx ecx, ah                  ; 预解码下条 RA
  movzx ebp, al                  ; 预解码下条 OP
  add   rbx, 4                   ; PC += 4
  shr   eax, 16                  ; 预解码下条 RD
  jmp   qword [r14 + rbp*8]      ; 直接线程化跳转
```

整条 `BC_ADDVN` 仅 15 条指令，零栈读写。再看串起 `TValue`、`GCstr.sid`、`GCtab` 与 `nomm` 位图的字符串表查表 `BC_TGETS`（`vm_x64.dasc:3915-3952`）：`not RC` 取负下标从 `KBASE` 读出驻留 `GCstr*`，`and TMPRd, STR:RC->sid` 定位哈希主桶，`imul TMPRd, #NODE`（24 B）直达节点并按 64 位带标签键值单指令 `cmp NODE:TMPR->key, ITYPE` 比对（零 `strcmp`）；即便键缺失或值为 `nil`，也在汇编内联检测 `metatable == 0` 或 `test byte TAB:TMPR->nomm, 1<<MM_index` 过滤无 `__index` 元方法的表，仅真需元方法时才落入 `->vmeta_tgets`。

函数调用链的衔接同样紧凑：`BC_CALL`（`vm_x64.dasc:4219-4228`）校验 `LJ_TFUNC`，将 `BASE` 前推 `RA*8 + 16`（越过 `LJ_FR2` 双槽帧头），经 `ins_call` 保存 `[BASE-8] = PC` 后直读被调方 `fn->pc` 首字节 `OP` 并 `jmp [DISPATCH+OP*8]`——定参 Lua（`BC_FUNCF`）、变参 Lua（`BC_FUNCV`）、常规 C（`BC_FUNCC`）与 57 条汇编 FF（`OP = 104+i`）共用同一条 7 指令无分支直通道。其中 `BC_FUNCF`（`vm_x64.dasc:4800-4836`）由 `src/lj_bc.h:228-237` 的 `LJ_STATIC_ASSERT` 锁死紧邻 `BC_IFUNCF`，发完 5 条 `hotcall` 计数后物理贯通（fall through）到 `BC_IFUNCF` 切 `KBASE` 并校验栈顶 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)。相比之下，`BC_FUNCC`（`vm_x64.dasc:4889-4924`）需同步 `L->base`/`L->top`、验证 `LUA_MINSTACK`、切 `vmstate` 为 `C`、发起 `call KBASE`（开启 `LUAJIT_MODE_WRAPCFUNC` 时走 `BC_FUNCCW` 调 `g->wrapf`），返回后再重载 `BASE`、恢复 `cur_L` 与 `vmstate = INTERP` 并计算多值偏移，这正是汇编 Fast Function 要绕开的跨边界同步税。

![函数调用路径对照：汇编FastFunction绕过C栈帧同步](assets/06-dynasm-assembly-interpreter/fig-04.svg)

---

## 3. `GG_State` 紧邻布局、直接线程化分发与零分支模式切换

固定寄存器打通了指令接力，接下来解释器要解决三个紧耦合问题：用单根基址一步触达跳表、全局态与热度表；在各类 CPU 管线上隐藏取指与间接分支延迟；在不往热路径加任何 `if` 的前提下动态切入 JIT 录制、Debug Hook 与 `SIGPROF` 剖析。

### 3.1 `GG_State` 连续内存剖面：单基址负偏移的缓存美学

LuaJIT 在 `src/lj_dispatch.h:90-110` 将主线程 `L`、全局态 `g`、JIT 态 `J`、`hotcount[64]`、动/静态双跳表 `dispatch[257]` 与 Fast Function 合成字节码 `bcff[57]` 打包进单一连续结构体 `GG_State` 一次分配（MIPS 与 `openresty/luajit2` `v2.1-20261117` 的 PPC32 另在 `g` 与 `J` 间嵌入私有 `got[]` 规避旧式 BSS-PLT 冲突）[[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h) [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_dispatch.h)：

```c
/* LuaJIT/src/lj_dispatch.h:83-110 */
#define GG_NUM_ASMFF    57
#define GG_LEN_DDISP    (BC__MAX + GG_NUM_ASMFF)      /* 104 + 57 = 161 */
#define GG_LEN_SDISP    BC_FUNCF                      /* 96 */
#define GG_LEN_DISP     (GG_LEN_DDISP + GG_LEN_SDISP) /* 257 */

typedef struct GG_State {
  lua_State L;
  global_State g;
#if LJ_HASJIT
  jit_State J;
  HotCount hotcount[HOTCOUNT_SIZE];   /* 64 * uint16_t = 128 B */
#endif
  ASMFunction dispatch[GG_LEN_DISP];  /* 161 动态 + 96 静态 = 257 * 8 B */
  BCIns bcff[GG_NUM_ASMFF];           /* 57 * 4 B = 228 B */
} GG_State;
```

对 LP64（`LJ_GC64=1`）下的 `GG_State` 进行头文件实测并由 `calc/06.py` 复算：

| 结构体字段 | 槽数 / 类型 | x86-64 体积与偏移 | ARM64 体积与偏移 | 相对 `DISPATCH`（x64） / `GL`（ARM64） |
|---|---|---|---|---|
| `L` (`lua_State`) | 1 结构体 | 96 B（@ 0） | 96 B（@ 0） | `DISPATCH - 4096` / `GL - 96` |
| `g` (`global_State`) | 1 结构体 | 744 B（@ 96） | 744 B（@ 96） | `GG_DISP2G = -4000` / `GL + 0` |
| `J` (`jit_State`) | 1 结构体 | 3,128 B（@ 840） | 3,120 B（@ 840） | `GG_DISP2J = -3256` / `GG_G2J = +744` |
| `hotcount[64]` | `64 × uint16_t` | 128 B（@ 3,968） | 128 B（@ 3,960） | `GG_DISP2HOT = -128` / `GL + 3864` |
| `dispatch[0..160]`（动态） | `161 × 8 B` | 1,288 B（@ 4,096） | 1,288 B（@ 4,088） | `DISPATCH + 0` / `GG_G2DISP = +3992` |
| `dispatch[161..256]`（静态） | `96 × 8 B` | 768 B（@ 5,384） | 768 B（@ 5,376） | `GG_DISP2STATIC = +1288` / `GL + 5280` |
| `bcff[57]` | `57 × 4 B` | 228 B（@ 6,152） | 228 B（@ 6,144） | `DISPATCH + 2056` / `GL + 6048` |
| 合计 `sizeof(GG_State)` | 8 B 对齐 | 6,384 B（99.75 缓存行） | 6,376 B（99.62 缓存行） | 占 32 KiB L1d 19.48%，48 KiB 12.99% |

![GG_State内存剖面：6384B将热状态锁进单基址偏移](assets/06-dynasm-assembly-interpreter/fig-05.svg)

这份剖面存在三处精确到字节的硬件咬合：

1. **`GG_DISP2HOT = -128` 恰好落入 x86-64 `disp8` 下界**：`hotcount[64]` 占 128 B（整 2 条缓存行）紧贴 `dispatch[0]` 之前，使偏移恰好等于有符号 8 位位移 $`[-128, +127]`$ 的最小值。于是 `vm_x64.dasc:332-346` 的 `hotloop`/`hotcall` 宏（`sub word [DISPATCH+reg-128], 2; jb ->vm_hotloop`）每处只占 1 字节位移编码，比 `disp32` 省 3 字节。按 `lj_dispatch.c:88-89` 默认 `hotloop = 56`、`HOTCOUNT_LOOP = 2`、`HOTCOUNT_CALL = 1`，热度初值与触发次数满足：

   $$
   \text{start} = 56 \times 2 - 1 = 111, \qquad
   N_{\text{loop}} = \left\lfloor\frac{111}{2}\right\rfloor + 1 = 56, \qquad
   N_{\text{call}} = \left\lfloor\frac{111}{1}\right\rfloor + 1 = 112
   $$

   第 56 次循环回边与第 112 次函数入口调用分别触发无符号借位 `jb`，自然实现函数录制门槛恰为循环门槛 2 倍。
2. **`GG_G2DISP = +3,992` 落入 ARM64 单指令缩放立即数窗口**：3,992 B 为 8 的整数倍（索引 499），远低于上限 32,760 B（$`4095 \times 8`$），保证分发查表为单条 `ldr`。
3. **跨对象指针互转零内存读取**：`G2GG`/`J2GG`/`G2J`/`L2J` 与 `DISPATCH_GL`/`DISPATCH_J` 全为编译期常量加减，消除核心结构间的二级指针解引用。

### 3.2 直接线程化分发 `ins_NEXT` 与跨架构预解码流水

`vm_x64.dasc:211-237` 与 `vm_arm64.dasc:229-254` 将 6 指令预解码分发宏复制到每条字节码尾部，让硬件 BTB 为不同字节码建立独立跳转历史（注释实测：切回单点共用分发在 Core2 上会慢 10%–30%，且 `lodsd` 反不如 `mov` + `add` 快）：

```text
/* vm_x64.dasc:212-219 */                       /* vm_arm64.dasc:230-237 */
mov   RCd, [PC]                                 ldr   INSw, [PC], #4
movzx RAd, RCH                                  add   TMP1, GL, INS, uxtb #3
movzx OP,  RCL                                   decode_RA RA, INS
add   PC,  4                                    ldr   TMP0, [TMP1, #GG_G2DISP]
shr   RCd, 16                                    decode_RD RC, INS
jmp   aword [DISPATCH+OP*8]                     br_auth TMP0
```

在顺序核或长加载延迟 RISC 架构上，LuaJIT 进一步拆分分发宏与指令主体交错调度。例如 ARM32（`src/vm_arm.dasc:122-148, 3116-3124`）把取指、解码、跳转拆成 `ins_next1`/`ins_next2`/`ins_next3`，插在 `BC_MOV` 的 `lsl`/`ldrd`/`strd` 之间填满 2–3 拍 load-use 气泡 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm.dasc)：

```text
/* LuaJIT/src/vm_arm.dasc:3116-3124 (BC_MOV 交错预取) */
lsl   RC, RC, #3      ; 算源偏移       |  ins_next1 = ldrb OP, [PC]
 ins_next1            ; 预取下条 OP    |  ins_next2 = ldr INS, [PC], #4
ldrd  CARG12, [BASE, RC]               |  ins_next3 = ldr OP, [DISPATCH, OP, lsl #2]; decode; bx OP
 ins_next2            ; 预取下条 BCIns
strd  CARG12, [BASE, RA]
 ins_next3            ; 零停顿查表跳转
```

PowerPC（`src/vm_ppc.dasc:401-415`）则拆成 `ins_next1` 与 `ins_next2`，在 `mtctr TMP0` 装入分支计数器后、执行 `bctr` 前顺手用 `rlwinm` 同时拆完 `RB`/`RD`/`RA`/`RC` 四个缩放操作数 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_ppc.dasc)。而现代 x86-64 与 ARM64 具备宽阔的乱序重排序缓冲，硬件自动将尾存储与下条取指并行化，无需人工拆散宏。

![直接线程化分发：预解码流水隐藏分支与加载延迟](assets/06-dynasm-assembly-interpreter/fig-06.svg)

预解码同时锁死了一条全局不变量：`PC` 永远超前当前正在执行的字节码 1 槽（4 B）。因此汇编回读宏均以 `PC-4` 为基址（`PC_OP`/`PC_RA`/`PC_RB`/`PC_RC`/`PC_RD`），C 侧 `lj_dispatch_ins` 录制时也以 `lj_trace_ins(J, pc-1)` 减 1 还原当前指令位置 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)。

### 3.3 `lj_dispatch_update` 跳表原地覆写状态机与拦截回调

为彻底消除热路径上的 `if (hookmask || recording)` 判断，LuaJIT 在 `GG_State.dispatch[257]` 中维护两张表：前 161 槽（1,288 B）为动态表，后 96 槽（768 B）为静态表。模式变化时，`lj_dispatch_update(g, nolock)`（`src/lj_dispatch.c:98-219`）依 6 位 `DISPMODE_*` 位图原地覆写动态表 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)：

```c
/* LuaJIT/src/lj_dispatch.c:98-103 */
#define DISPMODE_CALL   0x01    /* 覆写调用区 96..160 -> lj_vm_callhook */
#define DISPMODE_RET    0x02    /* 覆写 RETM/RET/RET0/RET1 -> lj_vm_rethook */
#define DISPMODE_INS    0x04    /* 覆写指令区 0..95 -> profhook / record / inshook */
#define DISPMODE_JIT    0x10    /* 开启 6 个入口的 hotloop/hotcall */
#define DISPMODE_REC    0x20    /* Trace 录制中（联动置位 INS|CALL） */
#define DISPMODE_PROF   0x40    /* 采样剖析触发（联动置位 INS） */
```

![Dispatch双跳表六态切换：原地覆写免热路径分支](assets/06-dynasm-assembly-interpreter/fig-07.svg)

整套状态机有六处严密设计：

1. **冷启动默认关闭计数与 `lj_vm_IITERN` 独立入口**：`lj_dispatch_init()` 把 `BC_FORL`/`ITERL`/`LOOP`/`FUNCF`/`FUNCV` 指向无计数的 `BC_I*`，而 `BC_ITERN` 为维持 v2.1 字节码编号兼容改指独立符号 `&lj_vm_IITERN` [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h)；`luaopen_jit()` 置位 `JIT_F_ON` 后切回计数版并重置 `hotcount[]`。
2. **录制与采样期间自动停用 Hotcount**：`lj_dispatch.c:130` 要求 `(mode & (DISPMODE_JIT|DISPMODE_REC)) == DISPMODE_JIT` 才启用计数，录制态还将静态表 4 个循环槽切为非计数版，防录制期嵌套下溢。拦截优先级为 `lj_vm_profhook` > `lj_vm_record` > `lj_vm_inshook`。
3. **静态表二次派发、`cur_topslot` 与 `errno` 保护**：`lj_dispatch_ins(L, pc)` 返回后，汇编从 `PC-4` 重解 `OP`/`RA`/`RD`，经 `jmp [DISPATCH+OP*8+GG_DISP2STATIC]`（+1,288 B）直达静态表执行原字节码，末尾 `ins_next` 再回到动态表。回调内 `cur_topslot()` 为 `BC_CALLM`/`RETM`/`TSETM` 修正 `L->top`，首尾用 `ERRNO_SAVE`/`ERRNO_RESTORE` 保护 FFI `errno` 与 `GetLastError()`。
4. **`lj_dispatch_call` 位 0 标记与缺参补 `nil`**：`->vm_hotcall`（`vm_x64.dasc:2348-2374`）借 4 B 对齐 `PC` 空闲的 bit 0 置 1 与 `->vm_callhook` 共享 `lj_dispatch_call(L, pc)`；`LUA_MASKCALL` 期间按 `call_init` 算出的 `missing` 临时补 `nil` 供 `lua_setlocal` 改写，返回静态入口地址由 `jmp RB` 接管。
5. **极速恢复与返回钩子点射**：退出录制或撤销钩子时单次 `memcpy(&disp[0], &disp[161], 768)`（12 条缓存行）即恢复指令区，调用区 65 槽（520 B）按 `lj_bc_ofs[96..160]` 还原；仅开 `LUA_MASKRET` 只改写 4 条返回槽，其余 92 条字节码零损耗。
6. **异步剖析竞态（`LuaJIT#512`）与 Trace 缝合**：`SIGPROF` 经 `->vm_profhook` → `lj_dispatch_profile` 采样后清 `HOOK_PROFILE` 并 `sub PC, 4` 重派发。2019 年 `LuaJIT#512` 暴露了 `SIGPROF` 击中 GC 调用 Lua `cdata` `__gc` 终结器时 `hookmask` 与跳表失步、致剖析停摆或 `lj_debug_funcname` 段错误的竞态，上游随后补齐 `HOOK_GC`/`HOOK_PROFILE` 协调保护 [[24]](https://github.com/LuaJIT/LuaJIT/issues/512)。无法内联的 C 调用退出点另经 `->cont_stitch` → `lj_dispatch_stitch` 在解释器返回边界缝合下段 Trace。

---

## 4. 内建 Fast Function：绕过 C 栈切换的 57 条汇编快路径

真实 Lua 负载高度依赖 `math.abs`、`string.byte`、`string.sub`、`type`、`rawget`、`pairs`、`bit.band` 等标准库调用。若全走 `BC_FUNCC` 做 C 帧同步，框架税远高于计算本身。LuaJIT 通过 `buildvm_lib.c` 与 `GG->bcff[57]` 构建了四级标准库分发体系。

### 4.1 标准库四类注册形态与 `GG->bcff[57]` 合成字节码

统计 `src/Makefile` `LJLIB_O` 全部 12 份标准库文件（`LJ_52=0`），`src/host/buildvm_lib.c:333-345` 将 229 个注册函数归为四类（经 `calc/06.py` 逐项验证）[[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_lib.c)：

| 注册宏 | 数量（`LJ_52=0`） | 运行时对象 | `pc` 指针与解释器入口 | 代表函数（一手源码核对） |
|---|---|---|---|---|
| `LJLIB_ASM(name)` | 28 | `GCfuncC`（含 `ffid`） | `GG->bcff[i]`（`OP = 104+i`）→ `->ff_*`；自有 `lj_ffh_*` | `assert`、`rawget`、`pairs`、`pcall`、`math.abs`、`math.sqrt`、`string.byte`、`string.sub`、`bit.band` |
| `LJLIB_ASM_(name)` | 29 | `GCfuncC`（含 `ffid`） | `GG->bcff[i]`（`OP = 104+i`）→ `->ff_*`；复用前条 `lj_ffh_*` | `type`、`getmetatable`、`xpcall`、`math.floor`/`ceil`/`sin`/`cos`/`max`、`bit.bor`/`bxor`、`string.lower`/`upper` |
| `LJLIB_CF(name)` | 164 | `GCfuncC`（含 `ffid`） | `&g->bc_cfunc_int`（`BC_FUNCC`）→ 常规 C 调用 `lj_cf_*` | `table.insert`、`table.concat`、`table.sort`、`string.find`、`string.format`、`ffi.new` |
| `LJLIB_LUA(name)` | 8 | `GCfuncL`（Lua 闭包） | 指向预编译 `GCproto` 字节码流（无 `ffid`） | `math.deg`、`math.rad`、`string.len`、`table.foreachi`/`foreach`/`getn`/`remove`/`move` |

![标准库四级分发树：57个汇编FF零切换与慢路径兜底](assets/06-dynasm-assembly-interpreter/fig-08.svg)

两处常见误传可由一手源码直接澄清：第一，`LJLIB_ASM_` 同样具备 C 慢路径——`src/lib_math.c:25-50` 中 `math.floor`/`ceil` 紧跟 `LJLIB_ASM(math_abs)`，`src/lj_lib.c:108-111` 遇到 `LIBINIT_ASM_` 直接 `fn->c.f = ofn->c.f` 复用前一个回退函数，同理 `log10`..`modf` 共 13 个单参函数（含 `log10`..`tanh` 及 `frexp`/`modf`，连同 `math_sqrt` 本身共 14 个）共享 `math_sqrt` 的 `lj_lib_checknum` 回退 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lib.c) [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_math.c)；第二，`table.insert` 在 `src/lib_table.c:79` 是 `LJLIB_CF(table_insert) LJLIB_REC(.)`（因涉及数组扩容与写屏障，解释器走 `BC_FUNCC`，JIT 靠录制器内联），而 `table.remove`/`table.move`/`string.len` 等 8 个 `LJLIB_LUA` 函数则由 `host/genlibbc.lua` 在构建期预编译入 `host/buildvm_libbc.h`，运行时反序列化为 `GCfuncL`，零汇编开发成本即可解释直跑并被 JIT 自动内联 [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_table.c)。

`src/lj_ff.h:10-16` 的 `FastFunc` 枚举含 `FF_LUA = 0`、`FF_C = 1` 及 57 + 164 个库函数，总计 `FF__MAX = 223`（距 `uint8_t ffid` 上限 256 余 33 槽）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ff.h)。初始化时 `lj_dispatch_init()` 为 57 个汇编 FF 合成 `GG->bcff[i] = BCINS_AD(BC__MAX + i, 0, 0)`，`lj_lib_register()` 将 `fn->c.pc` 指向它，而 `buildvm -m bcdef` 通过 `find_ffofs()` 把 `->ff_<name>` 偏移追加到 `lj_bc_ofs[104..160]` [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c) [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_lib.c)。因此 `BC_CALL` 无需特殊分支即可经跳表直入汇编 FF；开启 `DISPMODE_CALL` 时覆写 `disp[96..160]` 也一并拦截全部 57 个 FF。尾调用 `BC_CALLT`（`vm_x64.dasc:4262-4269`）额外判断 `LFUNC:RB->ffid > 1`，以便为 FF 快路径补齐调用方 `KBASE` 后再入场。

### 4.2 `math.abs`、`string.byte`、`string.sub` 与 `type` 汇编快路径拆解

精读 `src/vm_x64.dasc` 四条高频汇编 FF，可见零 C 栈切换的紧凑度 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)：

1. **`math.abs`（`vm_x64.dasc:1718-1743`）**：默认 `!DUALNUM` 模式不动用 FPU，直接 `shl RB, 1; shr RB, 1` 清除 IEEE 754 符号位：
   ```asm
   ->ff_math_abs:
     endbr
     cmp  NARGS:RDd, 1+1; jb ->fff_fallback
     mov  RB, [BASE]
     checknum RB, ->fff_fallback        ; 字符串等非 double 转慢路径强转
     shl  RB, 1; shr RB, 1              ; 清 bit 63 符号位
     mov  PC, [BASE-8]
     mov  [BASE-16], RB                 ; 结果直写调用帧头槽位
     jmp  ->fff_res1                    ; 校验返回个数、还原 BASE 后 ins_next
   ```
   连同 `->fff_res1`（`vm_x64.dasc:1751-1765`）与 `ins_next`，全程仅约 23 条指令、0 次 C 调用、0 次 `L->base`/`L->top` 写入，且 `KBASE` 原样复用。ARM64 `LJ_DUALNUM=1`（`vm_arm64.dasc:1441-1450`）对浮点用单条 `and #0x7fffffffffffffff`，对整型则用 `csel` 无分支处理 `INT32_MIN` 溢出转为浮点 $`2^{31}`$ [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)。
2. **`string.byte`（`vm_x64.dasc:1939-1951`）**：首句 `cmp NARGS:RDd, 1+1; jne ->fff_fallback` 专精高频单参 `string.byte(s)`，空串直返 `->fff_res0`，非空单条 `movzx RBd, byte STR:RB[1]` 读首字节转数值直返；双参 `string.byte(s, i)` 与区间多值在解释器下走慢路径（开启 JIT 后由 `recff_string_byte` 内联）。
3. **`string.sub`（`vm_x64.dasc:1983-2041`）**：纯汇编完成负索引折算、越界钳位与空串短路，随后跳入 `->fff_newstr` 直调 `lj_str_new` 避开 `BC_FUNCC` 包装；入口内联 4 指令 `ffgccheck` 宏（`vm_x64.dasc:1226-1232`）比对 `gc.total` 与 `gc.threshold`，仅越线才进 `->fff_gcstep`，防高频切串饿死增量 GC。
4. **`type` 与 `getmetatable`（`vm_x64.dasc:1258-1305`）**：`type(v)` 把 14 种类型名驻留串预装在自身 `upvalue[]`，运行时右移 47 位、`cmovb` 钳位浮点、`not` 取反一步直查 `upvalue[RC]`，全程零条件分支；`getmetatable(t)` 先写默认元表结果到 `[BASE-16]`，再沿哈希链查 `"__metatable"` 键，x86-64 在 `vm_x64.dasc:1303-1304` 严格以 `mov RB, NODE:RA->val; cmp RB, LJ_TNIL` 过滤已被清空为 `nil` 的残留键。

### 4.3 `->fff_fallback` 与 `lj_ffh_*` 慢路径协同协议

参数数量或类型不满足快路径时，全部 57 条汇编 FF 统一跳入 `->fff_fallback`（`vm_x64.dasc:2190-2240`）：补做 `SAVE_PC`、`L->base`/`L->top` 同步与 `LUA_MINSTACK` 栈检查（不足则先调 `lj_state_growstack` 并模拟返回 0 重试），再调用 `CFUNC:RD->f(L)`（即 `lj_ffh_*`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)。按 `src/lj_lib.h:11-31` 协议，`lj_ffh_*` 若未抛错，返回值驱动三条恢复路径 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lib.h)：

- **`FFH_RES(n)`（$`n + 1 > 0`$）**：慢路径已算完并将 `n` 个结果写入 `[BASE-16]`（如双参 `math.log(x, base)`，`lib_math.c:62-63`），汇编 `jg ->fff_res` 直接交回调用方。
- **`FFH_RETRY`（`0`）**：慢路径仅原地强转参数（如 `lj_ffh_math_abs` 将字符串 `"-42"` 原地转为 `-42.0`），汇编重算 `NARGS` 后 `ins_callt` 重入快路径。按 `lj_lib.h:24` 约定，返回 0 前参数需完全满足快路径条件，否则将在 `->ff_*` 与 `->fff_fallback` 间无限循环。
- **`FFH_TAILCALL`（`-1`）**：需要移交执行权给另一函数（如 `tostring` 触发 `__tostring` 元方法），汇编跳入 `->vm_call_tail` 还原前驱帧并重新派发尾调用。

---

## 5. 典型故障与公开事故：链接器去重撕裂、硬件 CFI 拦截与汇编寄存器错检

手写汇编解释器把虚拟机直接推到三类底层契约红线前：链接器对单体机器码的重排折叠、现代 CPU 硬件 CFI 对间接跳转的拦截，以及跨架构手写汇编中细微的寄存器名误用。以下三起公开事故均经 `LuaJIT/LuaJIT` 一手 Issue 核实，最后一节为机制构造示意算例。

![三类解释器线上事故对照：链接器、硬件CFI与寄存器错检](assets/06-dynasm-assembly-interpreter/fig-09.svg)

### 5.1 【公开事故】Apple Xcode 16 链接器 ICF 去重撕裂 `lj_vm.o` 字节码布局（Homebrew / Neovim / Surge XT，2024）

- **事发背景与现象**：2024 年 9 月 macOS 15 Sequoia 与 Apple Clang 16 / Xcode 16 发布期间，Homebrew 在 ARM64 Mac 上以 `-O3` 编译 LuaJIT 2.1，REPL 调用 `ffi.C.printf` 即 `EXC_BAD_ACCESS` 崩溃（`LuaJIT#1266`）[[25]](https://github.com/LuaJIT/LuaJIT/issues/1266)。随后音频合成器 Surge XT 与 Neovim 报告：Xcode 16 发布模式静态链接 `libluajit.a` 后，一进入 LuaJIT 执行算术或回调即 `SIGSEGV`（停在 `lj_meta_arith`），Intel Mac 上甚至卡死为无输出死循环；追加 `-Wl,-no_deduplicate` 链接参数后立刻恢复（`LuaJIT#1275`）[[26]](https://github.com/LuaJIT/LuaJIT/issues/1275)。
- **根因链条**：Xcode 16 发布构建默认启用新版代码去重（ICF）。Mike Pall 对比 `otool -tv` 发现，链接器打散并合并了 `lj_vm.o` 内部代码块——其中 `_lj_vmeta_tgetb` 与 `_lj_vmeta_tsetb` 前 5 条指令字节完全一致，末尾同以 `b +12` 越过紧随其后的 `tgetv`/`tsetv` 落入共享尾部，但前者尾调 `_lj_meta_tget`、后者尾调 `_lj_meta_tset`。Mach-O 链接器敢拆散 `lj_vm.o`，是因为 `vm_arm64.dasc`、`vm_x64.dasc` 与 `vm_x86.dasc` 末尾遗留了 2010 年添加的 `.subsections_via_symbols` 声明，向链接器承诺每个符号后均可独立重排与折叠，直接撕裂了 `buildvm` 的 `lj_bc_ofs[]` 固定相对偏移与跨标签贯通契约 [[26]](https://github.com/LuaJIT/LuaJIT/issues/1275)。
- **处置与启示**：2024 年 10 月上游（commit `2240d84464`）移除了这三份 `.dasc` 中的 `.subsections_via_symbols`，令 `lj_vm.o` 作为不可拆分的整体保留原始偏移，免去下游逐一添加 `-Wl,-no_deduplicate`。静态嵌入 `libluajit.a` 且启用 `--icf=all` 等链接期重排时，需确认基线含此修复。

### 5.2 【公开事故】OpenBSD 7.4+ Intel CET IBT 与 ARM64 BTI 硬件间接跳转拦截击穿直接线程化分发（2025）

- **事发背景与现象**：OpenBSD 从 7.4 起在支持 Intel CET IBT 的 x86-64 CPU（如 Xeon 6325P）与支持 ARMv8.5 BTI 的 ARM64 宿主（如 Apple M4 虚拟化环境）上默认强制校验间接分支目标：凡 `jmp [reg]` / `br reg` 落点首指令不是 `endbr64` 或 `bti j`/`bti c`，硬件直接抛 `SIGILL` 终止进程。2025 年 10 月社区报告原生 LuaJIT 2.1 在 OpenBSD 7.4–7.7 上启动即因直接线程化分发核心转储（`LuaJIT#1391`）[[27]](https://github.com/LuaJIT/LuaJIT/pull/1391)。
- **根因链条**：解释器热路径 `jmp aword [DISPATCH+OP*8]` 与 `br TMP0` 属于高密度间接跳转，落点涵盖 104 个 `lj_BC_*`、57 个 `lj_ff_*`、全部 Hook/录制蹦床与内部间接返回点。即便合入初版 x64 IBT（`#1391`）与 ARM64 BTI（`#1398`）补丁后，回归测试仍迅速揪出两处隐蔽漏网点：一是 `LuaJIT#1400` 在 ARM64 BTI 下运行 `test.lua` 于 `lj_vm_IITERN` 入口即刻 `SIGILL`——因 `lj_dispatch.c:72` 把 `BC_ITERN` 切向独立符号 `lj_vm_IITERN`，x64 与 ARM64 均漏插了着陆指令 [[28]](https://github.com/LuaJIT/LuaJIT/issues/1400)；二是 `LuaJIT#1415` 发现 ARM64 `->vm_tobit_fb` 尾部经 `lr` 间接跳转返回，调用点目标标签缺少 `bti_jump` [[29]](https://github.com/LuaJIT/LuaJIT/pull/1415)。
- **处置与权衡**：上游在 `src/lj_arch.h:222-240, 291-295` 引入条件宏 `LUAJIT_ENABLE_CET_BR` 注入 `endbr64`/`bti` 及 Linux ELF `.note.gnu.property` 特性注记 [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)。Mike Pall 刻意将其默认关闭，理由明确：每条字节码入口插入 `endbr64` 会对全部 x64 CPU 带来可测量的解释器减速，仅当工具链开启 `-fcf-protection=branch` 或系统强制 IBT/BTI 时才传 `XCFLAGS=-DLUAJIT_ENABLE_CET_BR`；而 CET 影子栈（`LJ_ABI_SHADOW_STACK`）零额外代码税，默认无条件启用。

### 5.3 【公开事故】ARM64 `getmetatable` Fast Function 寄存器错检潜伏十一年致解释器错值与 JIT 段错误（2026）

- **事发背景与现象**：2026 年 10 月，开发者在 Apple Silicon（macOS ARM64）上运行仅 4 行 Lua 代码——先设 `mt.__metatable = 1` 再置为 `nil` 清空，随后调用 `getmetatable(t)`——发现在 x86-64 LuaJIT 与标准 Lua 下均返回 `mt`，但 ARM64 关闭 JIT 时错误返回 `nil`；放入 300 次热循环开启 JIT 后进程直接 `SIGSEGV`（`LuaJIT#1531`）[[30]](https://github.com/LuaJIT/LuaJIT/issues/1531)。
- **根因链条**：缺陷位于 `src/vm_arm64.dasc` 的 `->ff_getmetatable`。遍历哈希链时，`ldp CARG1, TMP0, NODE:CARG3->val` 把节点 `val` 读入 `CARG1`、把 `key` 读入 `TMP0`。键命中 `"__metatable"` 后，标签 `5:` 原应判断值 `CARG1` 是否为 `LJ_TNIL`（删除表字段后残留键仍在节点中，仅 `val` 为 `nil`，应回退返回 `mt`），却误写成 `cmp_nil TMP0`——检测了恒非空的键寄存器，导致快路径总把 `nil` 当保护值返回；JIT 录制器则按正确语义假定返回元表，引发语义撕裂与段错误。该笔误自 2015 年 1 月 3 日首个 ARM64 解释器移植提交（`f307d0ad`）起潜伏长达十一年 [[30]](https://github.com/LuaJIT/LuaJIT/issues/1531)。
- **处置与验证**：三天内上游在 `src/vm_arm64.dasc:1106` 将 `cmp_nil TMP0` 改为 `cmp_nil CARG1`（已含于基线 `b82d612fe6`）[[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)。该事故提醒维护者：手写多架构汇编缺少 C 类型检查，跨架构差分回归测试需显式覆盖「写入 → 清空残键 → 再读」边界。

### 5.4 【示意】生产网关误开全量 `debug.sethook` 与 Fast Function 慢路径退化叠加的吞吐坍塌算例

以下为按机制构造的示意场景，数字为算例，不涉及任何真实公司或线上服务。

设想某边缘网关在单核 3.0 GHz Worker 上运行受 NYI 限制退回解释器的鉴权脚本，单请求执行 800 条普通字节码与 40 次汇编 FF 调用（`math.abs`/`string.byte`/`type`）。按 `calc/06.py` 周期预算（正常字节码 6 cyc、汇编 FF 快路径 9 cyc、`->fff_fallback` 同步与字符串强转 72 cyc、行级 `debug.sethook(fn, "l")` 经 `lj_vm_inshook`→`lj_dispatch_ins`→静态重派发 85 cyc），逐层核算退化效应：

| 运行形态 | 单请求周期消耗 | 单请求耗时（3.0 GHz） | 单核理论上限 | 相对基线退化 |
|---|---|---|---|---|
| 基线（纯解释器 + 汇编 FF 快路径） | 5,160 cyc | 1.72 μs | 581,395 req/s | 1.00× |
| 仅 FF 退化（字符串传 `math.abs` 或双参 `string.byte`） | 7,680 cyc | 2.56 μs | 390,625 req/s | 1.49× |
| 仅误开行级 `debug.sethook(fn, "l")`（`DISPMODE_INS` 覆写 96 槽） | 68,360 cyc | 22.79 μs | 43,885 req/s | 13.25× |
| 双重叠加（行级 Hook + FF 慢路径回退） | 70,880 cyc | 23.63 μs | 42,325 req/s | 13.74× |

算例清晰标出两条杠杆：热路径未预 `tonumber()` 或循环调双参 `string.byte(s, i)` 会让 FF 在 `->fff_fallback` 与 `FFH_RETRY` 间折返，单次耗时放大 8 倍、整链路吞吐损失近三分之一；若排障脚本在生产 Worker 遗留行级 `debug.sethook`，`lj_dispatch_update` 将 96 槽动态表全刷为 `lj_vm_inshook` 并中止 Trace 录制，单核理论上限从 581,395 req/s 骤降至 42,325 req/s（退化 13.74 倍）。线上热点采样应改用异步 `jit.profile`（`SIGPROF`）或外部 eBPF。

---

## 6. 生产排障与解释器性能治理 Runbook（12 条可核验清单）

- [ ] **核验 `lj_vm.o` 未在链接期被 ICF 代码折叠破坏**：在 macOS Xcode 16+ 或 Linux `lld --icf=all` 静态链接 `libluajit.a` 时，确认基线已含 `LuaJIT#1275` 修复（移除 `.subsections_via_symbols`）；旧版在链接参数显式追加 `-Wl,-no_deduplicate` 或 `--icf=none` 并跑算术与 FFI 回归测试。
- [ ] **对齐宿主机 Intel CET IBT / ARM64 BTI 策略与编译宏**：OpenBSD 7.4+ 或启用 `-fcf-protection=branch`/`-mbranch-protection=bti` 的 Linux 发行版使用 `XCFLAGS=-DLUAJIT_ENABLE_CET_BR` 编译并用 `readelf -n` 核对 `IBT, SHSTK`；无硬件 IBT 强制要求的网关保持默认关闭以保留解释器吞吐。
- [ ] **巡检并清理生产 Worker 常驻 `debug.sethook`**：通过管理端点调用 `debug.gethook()` 确认返回 `nil, "", 0`，防 `DISPMODE_INS` 将动态表 96 槽锁死在 `lj_vm_inshook`。
- [ ] **线上剖析改用 `jit.profile` 并确认基线含 `LuaJIT#512` 修复**：采用基于 `SIGPROF` 的 `jit.p`/`jit.profile`（采样瞬间短暂覆写跳表），并核对版本晚于 2019-12 避开 `__gc` 终结器跳表失步。
- [ ] **排查 ARM64 异常值或段错误先做 `-joff` 与 x86-64 双对照**：遇到非常规 `nil` 或热循环 `SIGSEGV`，用最小脚本对比 `luajit -joff` 与 x86-64 结果，快速界定缺陷源自 `vm_arm64.dasc`（如 `LuaJIT#1531`）还是 JIT 后端。
- [ ] **消除热路径向汇编 FF 传入需强转的异类参数**：对请求头或 JSON 数值字段在入口统一做一次 `tonumber()`，避免把字符串直接喂给 `math.abs`/`math.floor`/`math.min` 反复跌入 `->fff_fallback` 走 `FFH_RETRY`。
- [ ] **核对 `string.byte` 单参与多参快路径边界**：不可 JIT 路径中高频按偏移读字节时，留意双参 `string.byte(s, i)` 会跳过 `vm_x64.dasc:1940` 单参快路径，必要时改用 `ffi.cast("const uint8_t *", s)[i-1]` 直读。
- [ ] **区分标准库四类实现，避免误判皆为汇编快路径**：高频调用 `table.insert`（`LJLIB_CF`）或 `table.remove`（`LJLIB_LUA`）时，用 `luajit -jv` 验证是否成功录制；若落在 NYI 上下文反复退回解释器，改写为显式下标 `t[n] = v; n = n + 1`。
- [ ] **联合 `jit.p` 与 `jit.v` 区分「解释器慢」与「JIT 退回」**：先看 `jit.p` 的 VM 状态分布（`I`/`J`/`C`），若 `I` 占比偏高再用 `jit.v` 排查为何未跨过 56/112 次 `hotcount` 阈值或频繁 Abort。
- [ ] **跨架构迁移 ARM64 前运行标准库与变参帧回归套件**：覆盖 `__metatable` 置空重读、`BC_IFUNCV` 变参栈扩容与深层 `pcall`/`xpcall` 嵌套边界，拦截 `vm_*.dasc` 平台差异回归。
- [ ] **审慎评估 `LUAJIT_MODE_WRAPCFUNC` 包装器范围**：该开关将 `g->bc_cfunc_ext` 从 `BC_FUNCC` 切为 `BC_FUNCCW` 增加 `g->wrapf` 蹦床，仅在宿主 C++ 框架确需跨边界捕获异常时开启。
- [ ] **交叉编译校验宿主与目标指针宽度一致**：遵循 `buildvm.c:449` 的 `sizeof(void *) == 4*LJ_32 + 8*LJ_64` 约束，选用同位宽 `HOST_CC` 生成 `buildvm`，防止产出错位 `lj_bc_ofs[]`。

---

## 延伸阅读

- **本系列前后衔接**：上一篇 [LJT-05｜单趟解析器、32 位定长寄存器字节码与 BCIns 编码](./05-lexer-parser-single-pass-bytecode.md) 拆解了 `BCIns` 四字段编码与 `GCproto` 常量表，是 `ins_NEXT` 预解码与 `KBASE` 寻址的输入源；下一篇 [LJT-07｜Lua/C API 虚拟栈、pcall/xpcall 错误传播与零开销异常展开](./07-lua-c-api-stack-pcall-exceptions.md) 将沿着 `CFRAME`、`BC_FUNCC` 与 DWARF 展开表继续剖析异常回卷；[LJT-08｜Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树](./08-trace-jit-hotcount-recording.md) 则从 `hotcount[64]` 下溢跳入 `->vm_hotloop` 与 `lj_vm_record` 接棒。
- **兄弟书对照**：[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/) 剖析了 CPython 3.15 专门化字节码与尾调用解释器；[《Erlang 源码长卷》](https://zyaochen.github.io/erlang-source-scroll/) 展示了 BEAM 从 Computed `goto` 到 BeamAsm 本地汇编的演进路径。

---

## 参考文献

[1] Mike Pall. `src/vm_x64.dasc` — x86-64 GC64 DynASM 解释器 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)

[2] Mike Pall. `src/vm_arm64.dasc` — ARM64 AAPCS64 DynASM 解释器 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)

[3] Mike Pall. `src/vm_arm.dasc` — ARM32 拆分 `ins_NEXT1/2/3` 分发 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm.dasc)

[4] Mike Pall. `src/vm_ppc.dasc` — PowerPC 拆分 `ins_NEXT1/2` 分发 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_ppc.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_ppc.dasc)

[5] Mike Pall. `src/lj_dispatch.h` — `GG_State`、Hotcount 与跳表布局 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h)

[6] Mike Pall. `src/lj_dispatch.c` — 双跳表覆写与 Hook 回调 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)

[7] Mike Pall. `src/lj_ff.h` — Fast Function 枚举定义 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ff.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ff.h)

[8] Mike Pall. `src/lj_lib.h` — 慢路径返回协议与 `LJLIB_*` 宏 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lib.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lib.h)

[9] Mike Pall. `src/lj_lib.c` — `lj_lib_register` 库注册反序列化 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lib.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lib.c)

[10] Mike Pall. `src/lj_vm.h` — 汇编入口符号与 `makeasmfunc` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h)

[11] Mike Pall. `src/lj_bc.h` — 104 条 `BCDEF` 与紧邻断言 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)

[12] Mike Pall. `src/lj_arch.h` — `LJ_ABI_BRANCH_TRACK`/`SHADOW_STACK`/`PAUTH` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)

[13] Mike Pall. `src/lib_math.c` — Math 标准库注册 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_math.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_math.c)

[14] Mike Pall. `src/lib_table.c` — Table 库（`LJLIB_CF`/`LJLIB_LUA`） (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_table.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_table.c)

[15] Mike Pall. `src/host/buildvm.c` — 构建期 DynASM 编码器与 `lj_bc_ofs[]` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm.c)

[16] Mike Pall. `src/host/buildvm_lib.c` — 库定义编译器 (`ffdef`/`bcdef`/`libdef`/`recdef`) (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_lib.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_lib.c)

[17] Mike Pall. `src/host/buildvm_asm.c` — ELF/Mach-O/COFF 原始字节码发射 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_asm.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/host/buildvm_asm.c)

[18] Mike Pall. `dynasm/dynasm.lua` — DynASM 1.5.0 预处理器 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/dynasm/dynasm.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/dynasm/dynasm.lua)

[19] OpenResty. `openresty/luajit2` `src/lj_dispatch.h` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_dispatch.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_dispatch.h)

[20] Mike Pall. DynASM 官方文档 (2005–2026) [https://luajit.org/dynasm.html](https://luajit.org/dynasm.html)

[21] Lua 5.1.5 `src/lvm.c` — `luaV_execute` Switch 解释器基线 (2012) [https://www.lua.org/source/5.1/lvm.c.html](https://www.lua.org/source/5.1/lvm.c.html)

[22] Mike Pall. `lua-l`: LuaJIT 2.0 Interpreter vs V8 JIT Benchmarks (2010) [http://lua-users.org/lists/lua-l/2010-03/msg00305.html](http://lua-users.org/lists/lua-l/2010-03/msg00305.html)

[23] Mike Pall. `lua-l`: Why C Compilers Struggle with Interpreter Main Loops (2011) [http://lua-users.org/lists/lua-l/2011-02/msg00742.html](http://lua-users.org/lists/lua-l/2011-02/msg00742.html)

[24] LuaJIT#512. Profiler hook not called with Lua cdata finalizers (2019) [https://github.com/LuaJIT/LuaJIT/issues/512](https://github.com/LuaJIT/LuaJIT/issues/512)

[25] LuaJIT#1266. Segfault on macOS 15 Sequoia / Apple Clang 16 (`-Wl,-no_deduplicate`) (2024) [https://github.com/LuaJIT/LuaJIT/issues/1266](https://github.com/LuaJIT/LuaJIT/issues/1266)

[26] LuaJIT#1275. Apple Clang 16 ICF deduplicating `lj_vm.o` (`.subsections_via_symbols`) (2024) [https://github.com/LuaJIT/LuaJIT/issues/1275](https://github.com/LuaJIT/LuaJIT/issues/1275)

[27] LuaJIT#1391. Intel IBT support for x86_64 on OpenBSD 7.4+ (2025) [https://github.com/LuaJIT/LuaJIT/pull/1391](https://github.com/LuaJIT/LuaJIT/pull/1391)

[28] LuaJIT#1400. ARM64 BTI `SIGILL` at `lj_vm_IITERN` (2025) [https://github.com/LuaJIT/LuaJIT/issues/1400](https://github.com/LuaJIT/LuaJIT/issues/1400)

[29] LuaJIT#1415. ARM64 `bti_jump` landing pads for `vm_tobit_fb` (2025) [https://github.com/LuaJIT/LuaJIT/pull/1415](https://github.com/LuaJIT/LuaJIT/pull/1415)

[30] LuaJIT#1531. ARM64 `getmetatable()` `cmp_nil TMP0` vs `CARG1` bug (2026) [https://github.com/LuaJIT/LuaJIT/issues/1531](https://github.com/LuaJIT/LuaJIT/issues/1531)

---

上一篇：[LJT-05｜字节码与 DynASM 解释器｜单趟解析器、32 位定长寄存器字节码与 BCIns 编码](./05-lexer-parser-single-pass-bytecode.md) · [目录](./README.md) · 下一篇：[LJT-07｜字节码与 DynASM 解释器｜Lua/C API 虚拟栈、pcall/xpcall 错误传播与零开销异常展开](./07-lua-c-api-stack-pcall-exceptions.md)
