# LJT-04｜值表示、容器与内存布局｜Proto、闭包 Upvalue 逃逸、Metatable 缓存与协程栈帧

> 在完成 `TValue` 值装箱、`GCstr` 驻留字符串与 `GCtab` 混合表三块数据地基之后，虚拟机还需要四类运行时结构把静态脚本变成可挂起、可重载、可编译的活程序：共享只读指令的 `GCproto`、承载词法捕获的 `GCfunc` 与 `GCupval`、驱动面向对象与运算重载的 `Metatable` 派发层，以及隔离每次请求执行的 `lua_State` 协程栈。LuaJIT 2.1 在这四处均围绕 64 B 缓存行、单块连续分配与 Trace JIT 特化前提做了底层重排；线上网关常见的闭包分配风暴、单态特化退化、元表缓存失效以及协程栈越界与重定位缺陷，根因都落在这些结构体字段与宏常量之间。

## 导读 · 先给结论

逐行核对官方 LuaJIT 2.1（commit `b82d612fe6`）核心源码与 OpenResty `luajit2`（`v2.1-20261117`）分支，经本机 C 编译器实测偏移并由 `calc/04.py` 复算后，直接左右线上吞吐与稳定性的四条核心结论如下：

- **GCproto 热字段卡满首条 64 B 缓存行，整块原型一次分配到位**：`LJ_GC64=1` 下 `GCproto` 头占 104 B，前 64 B 全为执行与 JIT 热字段，后 40 B 全为回溯调试冷字段；`fs_finish` 把原型头、字节码、`k` 双向常量表（负偏移 GC 常量、正偏移数值常量）、上值描述符与行号符号压成单块连续内存（48 条指令典型路由函数仅 532 B），取代 Lua 5.1 的 6 次离散分配，`GCfuncL` 仅存 `proto_bc(pt)` 并靠减 104 B 反向定位原型 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。
- **Upvalue 逃逸是不可逆堆化跃迁，单原型建第 3 个闭包即击穿单态常量折叠**：`GCupval` 在 `LJ_GC64=1` 下占 48 B，Open 态挂入协程降序单链 `L->openupval` 与全局双链 `g->uvhead` 直指栈槽，离开作用域时由 `lj_func_closeuv` 拷入 `tv` 转为 Closed 态且永不逆回；同一原型在 `func_newL` 累满 3 个闭包（`PROTO_CLC_POLY = 0x60`）后，JIT 从闭包特化退回原型特化，`immutable` 上值不再折叠为常量，跨函数别名消歧靠 `dhash` 低 8 位哈希压低撞桶率至 0.39% [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_func.c) [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c) [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)。
- **nomm 6 位负缓存屏蔽缺失元方法，但写元表即全位清零、改基础类型元表清全 VM 机器码**：`MM_FAST = MM_len = 5` 将 `__index`、`__newindex`、`__gc`、`__mode`、`__eq`、`__len` 编进 1 B 位图，只读元表做 100,000 次缺失查找命中率达 99.999%；但解释器写表与 `lj_meta_tset` 均无条件清零 `t->nomm = 0`，将元表兼作可变状态表会使命中率归零；经 `lua_setmetatable` 修改 `basemt` 会触发 `lj_trace_flushall` 清空全 VM 已编译 Trace [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.h) [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.c) [[17]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)。
- **单协程起步仅 480 B（OpenResty 496 B），但栈扩容重定位须同步平移四类指针**：`lua_State` 头占 96 B（OpenResty 追加 `exdata`/`exdata2` 后占 112 B），初始栈仅 48 槽（384 B），10,000 并发协程仅占 4.58 MiB（OpenResty 4.73 MiB）；深递归触发 `resizestack` 翻倍搬迁时须同步平移 `L->base`、`L->top`、`G(L)->jit_base` 与整条 `L->openupval` 链，近年三起高危漏洞（`#1048`、`#1152`/CVE-2024-25178、`#1435`）均集中在此边界 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c) [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h) [[28]](https://github.com/LuaJIT/LuaJIT/commit/defe61a56751a0db5f00ff3ab7b8f45436ba74c8) [[30]](https://github.com/LuaJIT/LuaJIT/commit/233ad24035944ece5367157e824e8357df3417d9)。

![原型共置、双态上值、负缓存与轻协程共筑执行骨架](assets/04-closures-upvalues-metatables-coroutines/fig-01.svg)

全文按「原型与闭包布局 → 上值双态逃逸与 JIT 别名 → 元表负缓存与续体帧 → 协程栈帧与扩缩 → 公开事故与算例 → 生产排障清单」展开，导航如下：

| 模块 | 解决的核心问题 | 关键源码与产物 |
|---|---|---|
| 第 1 章：函数原型与三类闭包 | `GCproto` 104 B 热冷分区与 532 B 单块共置、`k` 双向常量表、`GCfunc` 分发与 `PROTO_CLC_POLY` | `src/lj_obj.h`, `src/lj_parse.c`, `src/lj_func.c` |
| 第 2 章：Upvalue 逃逸与 JIT 别名 | Open/Closed 迁移、`L->openupval` 与 `g->uvhead` 双链、三色写屏障、`immutable` 与 `dhash`/`aa_uref` | `src/lj_func.c`, `src/lj_gc.c`, `src/lj_record.c`, `src/lj_opt_mem.c` |
| 第 3 章：Metatable 缓存与派发 | `nomm` 6 位负缓存、`nommstr` 过滤、`mmcall` 借 `LJ_STACK_EXTRA` 传参、运算元方法与 `basemt` 刷机 | `src/lj_meta.h`, `src/lj_meta.c`, `src/lj_api.c`, `src/lib_base.c` |
| 第 4 章：协程栈帧与几何扩缩 | `lua_State` 96/112 B、`LJ_FR2` 双槽帧与 7 种帧标、`cframe` 链、翻倍扩容、GC 折半缩容与 `exdata` | `src/lj_state.c`, `src/lj_frame.h`, `openresty/luajit2` |
| 第 5 章：典型故障与公开事故 | 3 起一线公开事故（`#1085`、`#1048`、`#1152`/CVE-2024-25178 与 `#1435`）+ 1 起网关算例 | `LuaJIT#1085`, `LuaJIT#1048`, `LuaJIT#1152`, `233ad24035` |
| 第 6 章：生产排障与调优 Runbook | 面向 OpenResty 与独立 LuaJIT 服务的 12 条可核验巡检动作 | 12 项自检清单 |

---

## 1. GCproto 单块共置与三类闭包：一次分配、双向常量表与多态门限

标准 Lua 5.0/5.1 将函数定义拆成只读的 `Proto` 与运行期实例 `LClosure`，让多个闭包共享字节码与常量池 [[1]](https://www.lua.org/doc/jucs05.pdf)。但在经典实现里，`Proto` 的指令、常量、行号、局部变量与子原型分作 6 块独立堆内存分配，每次加载消耗 6 份分配器头且打散缓存局部性。LuaJIT 2.1 用单块共置重排 `GCproto`，并用单字节 `ffid` 将 Lua 闭包、C 闭包与内建 Fast Function 收束进同一分发轨道。

### 1.1 GCproto 104 B 对象头：热冷分离的 64 B 缓存行边界

`src/lj_obj.h` 第 372–396 行定义了 `GCproto`：

```c
typedef struct GCproto {
  GCHeader;
  uint8_t numparams;    /* Number of parameters. */
  uint8_t framesize;    /* Fixed frame size. */
  MSize sizebc;         /* Number of bytecode instructions. */
#if LJ_GC64
  uint32_t unused_gc64;
#endif
  GCRef gclist;
  MRef k;               /* Split constant array (points to the middle). */
  MRef uv;              /* Upvalue list. local slot|0x8000 or parent uv idx. */
  MSize sizekgc;        /* Number of collectable constants. */
  MSize sizekn;         /* Number of lua_Number constants. */
  MSize sizept;         /* Total size including colocated arrays. */
  uint8_t sizeuv;       /* Number of upvalues. */
  uint8_t flags;        /* Miscellaneous flags (see below). */
  uint16_t trace;       /* Anchor for chain of root traces. */
  /* ------ The following fields are for debugging/tracebacks only ------ */
  GCRef chunkname;      /* Name of the chunk this function was defined in. */
  BCLine firstline;     /* First line of the function definition. */
  BCLine numline;       /* Number of lines for the function definition. */
  MRef lineinfo;        /* Compressed map from bytecode ins. to source line. */
  MRef uvinfo;          /* Upvalue names. */
  MRef varinfo;         /* Names and compressed extents of local variables. */
} GCproto;
```

经本机 C 编译器实测 `LJ_GC64=1` 并按精确对齐核验 `x64 LJ_GC64=0`（与 `calc/04.py` 一致），逐字段偏移如下：

| 字段 | 类型 | `LJ_GC64=1` 偏移 | `x64 LJ_GC64=0` 偏移 | 冷热分区与职责 |
|---|---|---|---|---|
| `GCHeader` | `GCRef`+2×`u8` | 0..9（10 B） | 0..5（6 B） | 热：GC 单链表、三色标记、`~LJ_TPROTO` |
| `numparams` / `framesize` | `uint8_t` × 2 | 10..11（2 B） | 6..7（2 B） | 热：形参数与固定栈帧槽数（`LJ_MAX_SLOTS = 250`） |
| `sizebc` | `MSize` | 12..15（4 B） | 8..11（4 B） | 热：字节码指令条数（上限 $`2^{26}`$） |
| `unused_gc64` | `uint32_t`+pad | 16..23（8 B） | 无 | 占位填充，锁死 `gclist` 跨对象同偏移 |
| `gclist` | `GCRef` | 24..31（8 B） | 12..15（4 B） | 热：与 `GChead`/`GCtab`/`GCfuncL`/`lua_State` 同偏移 |
| `k` / `uv` | `MRef` × 2 | 32..47（16 B） | 16..23（8 B） | 热：双向常量表中点指针、上值描述符数组 |
| `sizekgc` / `sizekn` / `sizept` | `MSize` × 3 | 48..59（12 B） | 24..35（12 B） | 热：GC 常量数、数值常量数、整块总字节数 |
| `sizeuv` / `flags` / `trace` | `u8`+`u8`+`u16` | 60..63（4 B） | 36..39（4 B） | 热：上值数、标志与闭包计数、Root Trace 链锚点 |
| `chunkname` .. `varinfo` | 调试段 6 字段 | 64..103（40 B） | 40..63（24 B） | 冷：仅报错回溯、`debug.getinfo` 或 `jit.dump` 访问 |
| 合计 | — | 104 B（热 64 B + 冷 40 B） | 64 B（热 40 B + 冷 24 B） | GC64 下热区严丝合缝占满首条 64 B 缓存行 |

这套排布兑现了三项底层收益：第一，偏移 0..63 装齐执行与 JIT 编译全部热字段，偏移 64..103 的调试冷段在无报错热路径上零污染 L1D 缓存行；第二，`src/lj_obj.h` 第 750–753 行用 `LJ_STATIC_ASSERT` 将 `gclist` 锁在偏移 24，三色标记器入队/出队 `g->gc.gray` 无需按对象类型分支；第三，释放函数原型 `lj_func_freeproto`（`src/lj_func.c` 第 20–23 行）仅有一句 `lj_mem_free(g, pt, pt->sizept);`，一次归还全部共置段，且 `pt->trace` 锚定的 Root Trace 链由 `gc_traverse_proto` 统一保活 [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。

### 1.2 fs_finish 单块连续布局与双向常量表 k

单趟解析器收尾函数体时，`src/lj_parse.c` 第 1707–1753 行的 `fs_finish` 一次算清全部子段长度并调用一次 `lj_mem_newgco`：

```c
  sizept = sizeof(GCproto) + fs->pc*sizeof(BCIns) + fs->nkgc*sizeof(GCRef);
  sizept = (sizept + sizeof(TValue)-1) & ~(sizeof(TValue)-1);
  ofsk = sizept; sizept += fs->nkn*sizeof(TValue);
  ofsuv = sizept; sizept += ((fs->nuv+1)&~1)*2;
  ofsli = sizept; sizept += fs_prep_line(fs, numline);
  ofsdbg = sizept; sizept += fs_prep_var(ls, fs, &ofsvar);
  pt = (GCproto *)lj_mem_newgco(L, (MSize)sizept);
```

以一个含 48 条指令（`fs->pc = 48`）、6 个 GC 常量（`fs->nkgc = 6`）、4 个数值常量（`fs->nkn = 4`）、5 个上值（`fs->nuv = 5`）、行跨度小于 256 行（`lineinfo = 48 B`）及 96 B 调试符号的网关路由函数为例（`calc/04.py` 核算）：

- **0..103 B（104 B）**：`GCproto` 头（热 64 B + 冷 40 B）。
- **104..295 B（192 B）**：`BCIns[48]`，紧贴表头末尾，`bc[0]` 存放 `BC_FUNCF`/`BC_FUNCV` 函数头指令。故 `proto_bc(pt)` 即 `(BCIns *)((char *)pt + 104)`；`GCfuncL` 只存 `fn->l.pc = proto_bc(pt)`，回查原型时 `funcproto(fn)` 只需减去 104 B，省去闭包内多余原型指针。
- **296..343 B（48 B）**：`kgc[-6..-1]`，存放 6 个 8 B `GCRef`。对齐到 8 B 边界得到 `ofsk = 344 B`（若 `fs->pc` 为奇数，第 1737 行会把字节码与 `kgc` 间的 4 B 填充缝清零以防未初始化读）。
- **344..375 B（32 B）**：`kn[0..3]`，存放 4 个 8 B `TValue` 数值常量。`pt->k` 锚定在 344 B 交界处：数值常量用正下标 `k[0..3]`，GC 常量用负下标 `k[-6..-1]`（`~(ptrdiff_t)d`）。在 `LJ_DUALNUM` 平台上，`fs_fixup_k` 还会把非 `-0.0` 的整值浮点数直接窄化为 `int32_t` 整数存进 `kn`。
- **376..387 B（12 B）**：`uv[5]`，按 `((5 + 1) & ~1) * 2 = 12 B` 偶数对齐的 `uint16_t` 上值描述符。
- **388..531 B（144 B）**：压缩行号段（48 B）与调试符号段（96 B），整块合计 532 B。

![单块连续 GCproto 让字节码与双向常量表零碎片共享](assets/04-closures-upvalues-metatables-coroutines/fig-02.svg)

双向锚点 `pt->k` 让汇编解释器只需一根 `KBASE` 硬件寄存器即可覆盖两类常量，且让 GC 的 `gc_traverse_proto` 只需负向扫描 `sizekgc` 个 `GCRef` 而完全跳过数值常量数组 `kn`。

### 1.3 三类函数形态：GCfuncL、GCfuncC 与 Fast Function 的统一分发

`src/lj_obj.h` 第 455–484 行把全部函数对象统一在 `union GCfunc` 下，共享 40 B（`LJ_GC64=1`）或 20 B（`x64 LJ_GC64=0`）的 `GCfuncHeader`：

```c
#define GCfuncHeader \
  GCHeader; uint8_t ffid; uint8_t nupvalues; \
  GCRef env; GCRef gclist; MRef pc

typedef struct GCfuncC {
  GCfuncHeader;
  lua_CFunction f;      /* C function to be called. */
  TValue upvalue[1];    /* Array of upvalues (TValue). */
} GCfuncC;

typedef struct GCfuncL {
  GCfuncHeader;
  GCRef uvptr[1];       /* Array of _pointers_ to upvalue objects (GCupval). */
} GCfuncL;
```

偏移 10 的单字节 `ffid` 将三类函数引向不同执行轨道：

- **Lua 闭包 `GCfuncL`（`ffid == FF_LUA == 0`）**：40 B 头部后接 `GCRef uvptr[n]`，尺寸公式为 $`40 + 8n`$ B（`x64 GC64=0` 为 $`20 + 4n`$ B）。`uvptr[i]` 间接指向堆上 `GCupval` 以支持跨闭包词法共享。运行时 `BC_FNEW` 走 `lj_func_newL_gc` 从父栈帧查找或继承上值；而 `load()` / `require()` 装载顶层块时走 `lj_func_newL_empty`，为每个上值调用 `func_emptyuv` 建值为 `nil` 的闭合空上值并按 `pt` 初始化 `immutable` 与 `dhash`。
- **C 闭包 `GCfuncC`（`ffid == FF_C == 1`）**：40 B 头部加 8 B 函数指针 `f` 后内联 `TValue upvalue[n]`，尺寸为 $`48 + 8n`$ B（`x64 GC64=0` 为 $`32 + 8n`$ B）。C 上值不跨闭包共享，值内联省去间接对象。其 `pc` 指向 `G(L)->bc_cfunc_ext`，调用时切入 C ABI 并压入 `cframe`，常规 C 调用在 Trace JIT 中属于 NYI，命中即触发 Trace Abort。
- **内建 Fast Function（`ffid >= 2`）**：复用 `GCfuncC` 内存布局，但 `pc` 指向 `GG_State->bcff[ffid]` 汇编快路径（如 `math.abs`、`string.byte`、`table.insert`），解释器不建 C 栈帧直接跑汇编，JIT 侧按 `ffid` 进 `src/lj_ffrecord.c` 编译原生 SSA IR。对 `FF_coroutine_wrap_aux` 与 `FF_string_gmatch_aux` 这类多实例内建迭代器，`rec_call_specialize` 还会专门按 `IRFL_FUNC_FFID` 特化以防单态守卫抖动。

![Lua 闭包、C 闭包与 Fast Function 的内存与分发对照](assets/04-closures-upvalues-metatables-coroutines/fig-03.svg)

| 上值数 `nupvalues` | `GCfuncL` (`GC64=1`) | `GCfuncL` (`x64 GC64=0`) | `GCfuncC` (`GC64=1`) | `GCfuncC` (`x64 GC64=0`) |
|---|---:|---:|---:|---:|
| 0 | 40 B | 20 B | 48 B | 32 B |
| 1 | 48 B | 24 B | 56 B | 40 B |
| 4 | 72 B | 36 B | 80 B | 64 B |
| 8 | 104 B | 52 B | 112 B | 96 B |
| 60（`LJ_MAX_UPVAL`） | 520 B | 260 B | 528 B | 512 B |

### 1.4 PROTO_FLAGS 位域复用与 PROTO_CLC_POLY：第 3 个闭包如何改变 JIT 命运

`GCproto->flags` 仅 1 B：低 5 位存运行期属性（`PROTO_CHILD`、`PROTO_VARARG`、`PROTO_FFI`、`PROTO_NOJIT`、`PROTO_ILOOP`），高 3 位（bit 5..7）在解析收尾清除解析临时标志后，移交给闭包饱和计数器 `PROTO_CLCOUNT = 0x20`。每次 `func_newL` 实例化闭包时执行无分支饱和加 1（`src/lj_func.c` 第 133–135 行）：

```c
  /* Saturating 3 bit counter (0..7) for created closures. */
  count = (uint32_t)pt->flags + PROTO_CLCOUNT;
  pt->flags = (uint8_t)(count - ((count >> PROTO_CLC_BITS) & PROTO_CLCOUNT));
```

高 3 位从 0 累到 7（`0xe0`）即饱和封顶。`src/lj_record.c` 第 797–829 行的 `rec_call_specialize` 将多态门限钉在 `PROTO_CLC_POLY = 3 * 0x20 = 0x60`：

- **单态路径（创建 1 或 2 个闭包，`pt->flags < 0x60`）**：JIT 发射 `IR_EQ(fn, kfunc)` 直接特化到具体闭包对象，使得函数内全部 `immutable` 上值（模块顶层缓存的库函数、配置常量等）可经 `rec_upvalue_constify` 折叠成编译期常量，运行期零访存。
- **多态路径（创建满 3 个闭包，`pt->flags >= 0x60`）**：JIT 判定其为闭包工厂，改为守卫 `IR_FLOAD(fn, IRFL_FUNC_PC) == proto_bc(pt)` 并以 `lj_ir_kgc` 锚定原型，避免每次换闭包就录新 Side Trace；但 `rec_upvalue` 检测到 `pt->flags >= PROTO_CLC_POLY` 后直接跳往 `noconstify`，永久关闭该原型的不可变上值常量折叠。

由于该 3 位饱和计数只增不减，哪怕只是初始化或测试代码误把同一核心原型实例化了 3 次，线上即便长期只调用其中 1 个实例，常量折叠能力也已永久丧失。

---

## 2. GCupval 逃逸模型、双链 GC 维护与 JIT 别名消歧

词法闭包面临外层栈帧退出而内层函数仍存活的生命周期错位。Lua 5.0 首创扁平闭包（flat closure）与双态 `UpVal`：外层栈帧存活时直接指向栈槽共享读写，栈帧退出时将值拷贝进 `UpVal` 内部实现堆化逃逸。LuaJIT 2.1 在此基础上叠加了协程降序链、全局双链 GC 标记、`immutable` 编译期不变性与 `dhash` 别名消歧。

### 2.1 GCupval 48 B 联合体布局与双态指针统一

`src/lj_obj.h` 第 433–446 行定义了 `GCupval`：

```c
typedef struct GCupval {
  GCHeader;
  uint8_t closed;       /* Set if closed (i.e. uv->v == &uv->u.value). */
  uint8_t immutable;    /* Immutable value. */
  union {
    TValue tv;          /* If closed: the value itself. */
    struct {            /* If open: double linked list, anchored at thread. */
      GCRef prev;
      GCRef next;
    };
  };
  MRef v;               /* Points to stack slot (open) or above (closed). */
  uint32_t dhash;       /* Disambiguation hash: dh1 != dh2 => cannot alias. */
} GCupval;
```

实测 `LJ_GC64=1` 下 `sizeof(GCupval) = 48 B`（`x64 LJ_GC64=0` 下为 24 B）：

| 字段 | `LJ_GC64=1` 偏移 | `x64 LJ_GC64=0` 偏移 | 语义说明 |
|---|---|---|---|
| `nextgc` / `marked` / `gct` | 0..9（10 B） | 0..5（6 B） | Open 挂 `L->openupval`；Closed 挂 `g->gc.root` |
| `closed` / `immutable` | 10..11（+4 B pad） | 6..7（无 pad） | 双态开关（0=Open，1=Closed）与不可变标记 |
| `union { tv; {prev, next}; }` | 16..31（16 B） | 8..15（8 B） | Closed 存 8 B `tv`；Open 存 `g->uvhead` 双链指针 |
| `v` | 32..39（8 B） | 16..19（4 B） | 统一解引用指针：Open 指栈槽，Closed 指 `&uv->tv` |
| `dhash` | 40..43（+4 B 尾 pad） | 20..23（4 B） | 来源消歧哈希，服务 JIT `aa_uref` |
| 合计 | 48 B | 24 B | 解释器 `BC_UGET` 直接解引用 `uv->v`，免判双态 |

`union` 复用省掉 16 B 冗余；而写屏障函数 `lj_gc_barrieruv`（`src/lj_gc.c` 第 825–831 行）直接接收 Closed 上值的 `&uv->tv` 指针，通过 `TV2MARKED(x)` 宏用固定减法 `- offsetof(GCupval, tv) + offsetof(GCupval, marked)`（GC64 下即减 8 B）反推 `uv->marked`，免传 `GCupval*` 参数。但这一捷径只对 Closed 态成立，Open 态的 `uv->v` 指向栈槽而非 `GCupval` 内部，无法靠减法反推对象头。

### 2.2 Open 态双链维护、多级穿透继承与伪复活翻白

执行 `BC_FNEW` 实例化内层闭包时，`lj_func_newL_gc`（`src/lj_func.c` 第 157–183 行）按 16 位描述符 `v = proto_uv(pt)[i]` 分流：带 `PROTO_UV_LOCAL (0x8000)` 则取当前帧槽 `base + (v & 0xff)` 调 `func_finduv` 并计算 `uv->dhash = (uint32_t)(uintptr_t)mref(parent->pc, char) ^ (v << 24)`；不带该标志（多层嵌套穿透捕获祖父层变量）则直接复制 `parent->uvptr[v]`，确保同一词法变量在全 VM 中永远只有唯一 `GCupval` 实例。

`func_finduv`（`src/lj_func.c` 第 37–69 行）维护着三条关键不变量：

```c
  while (gcref(*pp) != NULL && uvval((p = gco2uv(gcref(*pp)))) >= slot) {
    lj_assertG(!p->closed && uvval(p) != &p->tv, "closed upvalue in chain");
    if (uvval(p) == slot) {  /* Found open upvalue pointing to same slot? */
      if (isdead(g, obj2gco(p)))  /* Resurrect it, if it's dead. */
        flipwhite(obj2gco(p));
      return p;
    }
    pp = &p->nextgc;
  }
```

1. **`L->openupval` 按栈槽地址严格降序**：高地址（靠近栈顶）在链表头，既使查找遇 `uvval(p) < slot` 立即早停插入，又让退出块闭合时只需从表头弹出 `uvval(uv) >= level` 节点。
2. **伪复活（Resurrection）翻白**：若上轮 GC 标记完后原闭包已死，该 Open `GCupval` 保持旧白色、尚未被 `gc_fullsweep(g, &th->openupval)` 清理，此时新闭包又捕获同一栈槽 `slot`，需立即执行 `flipwhite` 翻成当前活白色，防止随后的清扫阶段误删它造成悬垂 `uvptr`。
3. **双链职责彻底正交**：Open `GCupval` 经 `lj_mem_newt` 分配，刻意不进 `g->gc.root`；私有单链 `L->openupval`（走 `nextgc`）管复用、栈扩容重定位和退出闭合，全局双链 `g->uvhead`（走 `prev`/`next`）支持 `O(1)` 摘链 `unlinkuv` 并供 GC 原子阶段 `gc_mark_uv` 统一遍历。

### 2.3 逃逸闭合 lj_func_closeuv 与三色状态机守卫

当 `do ... end` 退出（`BC_UCLO`）、函数返回、异常展开或协程销毁时，`lj_func_closeuv(L, level)`（`src/lj_func.c` 第 83–100 行）从 `L->openupval` 头部弹出所有 `uvval(uv) >= level` 的上值：若已 `isdead` 则直接 `lj_func_freeuv` 脱链释放 48 B；否则 `unlinkuv` 后进入 `lj_gc_closeuv(g, uv)`（`src/lj_gc.c` 第 835–855 行）完成逃逸：

```c
void lj_gc_closeuv(global_State *g, GCupval *uv)
{
  GCobj *o = obj2gco(uv);
  copyTV(mainthread(g), &uv->tv, uvval(uv));
  setmref(uv->v, &uv->tv);
  uv->closed = 1;
  setgcrefr(o->gch.nextgc, g->gc.root);
  setgcref(g->gc.root, o);
  if (isgray(o)) {  /* A closed upvalue is never gray, so fix this. */
    if (g->gc.state == GCSpropagate || g->gc.state == GCSatomic) {
      gray2black(o);
      if (tviswhite(&uv->tv))
        lj_gc_barrierf(g, o, gcV(&uv->tv));
    } else {
      makewhite(g, o);
    }
  }
}
```

这里锁死了增量三色 GC 的上值着色定律：Open 上值只允许白或灰、永不染黑（因为普通栈寄存器写入不带写屏障，只能留到原子阶段经 `gc_mark_uv` 统扫 `g->uvhead`）；Closed 上值只允许白或黑、永不停留灰色（后续所有写入均走带屏障的 `BC_USET*`/`IR_OBAR`）。因此由灰转闭合进 `g->gc.root` 的瞬间，若处于标记期就当场转黑并对刚拷入的白值补发前向写屏障 `lj_gc_barrierf`。

![GCupval 在栈槽直指与堆内闭合逃逸之间单向迁移](assets/04-closures-upvalues-metatables-coroutines/fig-04.svg)

按 `calc/04.py` 核算，`LJ_GC64=1` 下每构造 1 个捕获 4 个独立局部变量的逃逸闭包，堆上净增 1 个 72 B `GCfuncL(4)` 加 4 个 48 B `GCupval` = 264 B（5 个 GC 对象）。若单 Worker 10,000 QPS 每请求建 3 个此类回调，每秒产生 7.92 MB/s 与 150,000 个短命堆对象，且因逃离当前循环而无法被 JIT Allocation Sinking 消除。

### 2.4 immutable 常量折叠、dhash 消歧与 JIT 的四条上值录制路径

解析期 `fs_fixup_uv2`（`src/lj_parse.c` 第 1488–1502 行）对从未被重新赋值的外层局部变量打上 `PROTO_UV_IMMUTABLE (0x4000)`。JIT 录制上值读写时，`rec_upvalue`（`src/lj_record.c` 第 1761–1862 行）沿四条分支决策：

1. **路径一（编译期常量折叠）**：只读、`uvp->immutable == 1`、`pt->flags < PROTO_CLC_POLY`，且通过 `rec_upvalue_constify` 安全筛查——允许常量化数值、字符串、函数及 `<= 16 B` 无终结器的定长 `cdata`，刻意拒绝 `table`、`userdata`、`thread` 和大 `cdata`（防止编译后的 MCode 常量池永久钉死大容器引发内存泄漏）。通过后补发 `IR_EQ(fn, kfunc)` 并直接产出编译期常量。
2. **路径二（Open 且别名当前活跃 SSA 槽）**：`uvval(uvp)` 落在当前协程栈已录制区间（`slot >= 0`），发 `IR_UREFO(IRT_PGC)` 加 `IR_EQ(REF_BASE, uref + offset)` 校验后，直接读写 `J->base[slot]` 消除内存访存。
3. **路径三（Open 但不别名当前 SSA 槽，如外层未录制帧或他协程栈）**：发 `IR_UREFO`（写 GC 值用 `IRT_PGC`，其余初态为 `IRT_IGC`）加 `IR_UGT` 确认不与活跃帧重叠，再走 `IR_ULOAD`/`IR_USTORE`。
4. **路径四（Closed 态）**：发 `IR_UREFC`（若 `fn` 已单态常量则因 Closed 永不逆回可省去 `IRT_GUARD`），写入 GC 值时追加 `IR_OBAR` 写屏障。

![JIT 录制上值访问按不可变性与逃逸状态分走四条路径](assets/04-closures-upvalues-metatables-coroutines/fig-05.svg)

跨函数 Load Forwarding（`lj_opt_fwd_uload`）与死写消除（`lj_opt_dse_ustore`）全仰仗 `src/lj_opt_mem.c` 第 491–511 行的 `aa_uref`：录制期 `rec_upvalue` 把上值索引左移 8 位，低字节塞入 `hashrot(uvp->dhash, uvp->dhash + HASH_BIAS) & 0xff`（这也锁死了 `LJ_MAX_UPVAL` 默认 60、理论编码天花板 127 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)）。`aa_uref` 比对两上值引用时：同闭包同索引判 `ALIAS_MUST`（直接转发 Store 值）；同闭包异索引或不同闭包低 8 位哈希不等判 `ALIAS_NO`（撞桶概率仅 $`1/256 \approx 0.39\%`$）；撞桶但一 Open 一 Closed 则将 `IRT_IGC` 升级为 `IRT_PGC` 强制运行时核验开放态并判 `ALIAS_NO`；仅同态撞桶才保守退回 `ALIAS_MAY`。

---

## 3. Metatable 派发、nomm 负向位图与 Continuation 栈帧

Lua 将面向对象、运算符重载与弱引用回收悉数收束进 `Metatable` [[2]](https://www.lua.org/manual/5.1/manual.html) [[3]](https://www.lua.org/doc/hopl.pdf)。为消除表读空、表插新键与 GC 终结器排查时的海量空查开销，LuaJIT 2.1 引入全局驻留元方法名表、6 位 `GCtab->nomm` 负向缓存以及零重分配的 `mmcall` Continuation 伪帧。

### 3.1 MMDEF 排序、6 位 nomm 负向缓存与清零陷阱

`src/lj_obj.h` 第 557–573 行用 `MMDEF` 固定全部 22 个元方法的顺序，启动时由 `lj_meta_init` 一次性驻留并钉在 `g->gcroot[GCROOT_MMNAME + mm]`。排最前的 6 个（`MM_index = 0` .. `MM_len = 5`，`MM_FAST = MM_len`）直接映射至 `GCtab` 偏移 10 的 1 B 字段 `nomm`：

| bit 位 | 枚举常量 | 元方法名 | 高频触发路径 |
|---:|---|---|---|
| 0 | `MM_index` | `__index` | 表读 `t[k]` 遇 `nil` 查原型链 |
| 1 | `MM_newindex` | `__newindex` | 表写 `t[k] = v` 遇新键或 `nil` 槽 |
| 2 | `MM_gc` | `__gc` | `lj_gc_separateudata` 筛选待终结 userdata |
| 3 | `MM_mode` | `__mode` | GC `gc_traverse_tab` 判别弱表模式 |
| 4 | `MM_eq` | `__eq` | 同类型 GC 对象指针不等时查自定义相等 |
| 5 | `MM_len` | `__len` | Lua 5.2 兼容模式下表执行 `#t` |
| 6..7 | 空置 | 保留位 | `uint8_t` 最多支持 8 个，当前占 6 位 |

热路径通过 `src/lj_meta.h` 第 19–22 行的 `lj_meta_fastg` 短路：

```c
#define lj_meta_fastg(g, mt, mm) \
  ((mt) == NULL ? NULL : ((mt)->nomm & (1u<<(mm))) ? NULL : \
   lj_meta_cache(mt, mm, mmname_str(g, mm)))
```

新建空表默认 `nomm = 0xff`（全 1，标明均无元方法）；`src/lib_base.c` 第 695 行的 `newproxy_weaktable` 写入 `"__mode"` 后精准设为 `~(1u << MM_mode) = 0xf7` [[18]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_base.c)。查元方法时若对应位为 1，单条位与直接返回 `NULL`；为 0 才进 `lj_meta_cache` 查一次哈希段，确认不存在就将对应位置 1 缓存下来（`lj_gc_separateudata` 同样借 bit 2 快速跳过海量无 `__gc` 的 userdata）。在只读元表上执行 100,000 次缺失键读取，仅第 1 次查哈希，其余 99,999 次全被位与拦截，命中率达 99.999%（`calc/04.py`）。

然而在解释器与 C API 侧，只要向表写入任意键（包括整数下标或普通字段），`lj_meta_tset`（第 176、180 行）与 `lj_tab_set` 都会无条件清零 `t->nomm = 0`。如果业务把共享元表兼作可变统计表（如写 `mt.ts = now`），负缓存命中率立即归零，100,000 次查询退化为 100,000 次哈希探查。JIT 侧虽在 `src/lj_record.c` 第 1515–1529 行用 `nommstr` 做了精准过滤——仅当写键是变量字符串或 6 个 `MM_FAST` 常量名之一时才发 `IR_FSTORE(IRFL_TAB_NOMM, 0)`——但一旦路径落回解释器或使用动态键写元表，全清惩罚依然生效。

![八位 nomm 负向缓存屏蔽缺失元方法但任意写表即清零](assets/04-closures-upvalues-metatables-coroutines/fig-06.svg)

### 3.2 mmcall、Continuation 栈帧与 LJ_STACK_EXTRA 的真实槽数

查到函数型元方法后，LuaJIT 不从 C 辅助函数嵌套 `lua_call`（那会引入禁止 `coroutine.yield` 的 C 调用边界），而是由 `mmcall`（`src/lj_meta.c` 第 111–135 行）在协程栈顶铺设 Continuation 续体伪帧交回汇编解释器：

```text
LJ_FR2=0（单槽帧头）: [func slots ...] [cont|PC] [mo|delta] [a] [b]
LJ_FR2=1（双槽帧头）: [func slots ...] [cont] [PC] [mo] [delta] [a] [b] ([v for __newindex])
                      ^-- func base                         ^-- mm base
```

元方法返回时汇编自动跳入续体回调（`lj_cont_ra` 写回结果槽、`lj_cont_condt`/`lj_cont_condf` 条件分支、`lj_cont_nop` 丢弃返回值、`lj_cont_cat` 继续拼接），全程无新增 C 栈帧，因此在 `__index`/`__newindex` 等元方法里可无缝 `yield` 或发起 OpenResty Cosocket I/O。

因为传进 `lj_meta_tget`/`lj_meta_tset`/`lj_meta_arith` 的 `o`、`k` 等参数是指向栈槽的裸 `TValue*` 指针，`mmcall` 铺帧前刻意不做栈扩容检查以防 `realloc` 使入参指针悬垂；取而代之的是在 `L->maxstack` 外侧永久预留 `LJ_STACK_EXTRA = (5 + 3*LJ_FR2)` 槽（`src/lj_def.h` 第 72 行）：`LJ_FR2=0` 为 5 槽，`LJ_FR2=1` 为 8 槽（`src/lj_state.c` 第 54 行旧注释仍写着「2 more slots」，实际已由 2023 年 9 月修复 `#1048` 的 commit `d1a2fef8a8` 扩至 `3*LJ_FR2` 即 8 槽 [[25]](https://github.com/LuaJIT/LuaJIT/commit/d1a2fef8a8f53b0055ee041f7f63d83a27444ffa)）。真正的栈上限检查推迟到目标元方法自身的函数头（`BC_FUNCF`/`BC_IFUNCF`）执行。

![元方法调用借 LJ_STACK_EXTRA 预留槽绕开重分配悬垂指针](assets/04-closures-upvalues-metatables-coroutines/fig-07.svg)

### 3.3 全套运算元方法、继承链上限与 basemt 全量刷机

`src/lj_meta.c` 与 `src/lj_api.c` 中还有四处决定性能与正确性的边界规则：

1. **`__index`/`__newindex` 继承链上限 `LJ_MAX_IDXCHAIN = 100`**：表型 `mo` 逐跳下钻最多 100 层，超限抛 `loop in gettable` / `loop in settable`。JIT `lj_record_mm_lookup` 每多 1 层普通表继承就要多发 1 组 `IR_FLOAD(IRFL_TAB_META)`、非空守卫与 `IR_HREFK`，生产类体系宜压平到 1–2 层。
2. **运算与比较派发规则**：`lj_meta_arith` 先走 `str2num` 尝试字符串转数值，失败再按 `rb` → `rc` 查元方法；`lj_meta_cat` 贪婪合并连续多段字符串/数值/`SBufExt` 借 `tmpbuf` 一次拼接避免 $`O(n^2)`$ 中间串，遇非字符串才铺 `lj_cont_cat`；`lj_meta_equal` 仅在同类型且两侧 `__eq` 相等时调用；`lj_meta_comp` 遇 `<=` 缺 `__le` 时交换操作数并翻转条件（`op ^= 3`）回退尝试 `__lt`；`lj_meta_call` 将 `[func+1 .. top]` 高移 1 槽把原对象作为首参 `self`；`lj_meta_for` 在 `DUALNUM` 平台将 `for` 三槽统一窄化为 `int32` 或统一宽化为 `double`。
3. **修改基础类型全局元表 `basemt` 触发全 VM 刷机**：除 `table` 与 `userdata` 拥有实例级同偏移 `metatable` 外，其余八类基础值共用 `g->gcroot[GCROOT_BASEMT + itypemap(o)]`。因 Trace JIT 将 `basemt` 视作编译期常量特化，`lua_setmetatable`（`src/lj_api.c` 第 1036–1048 行）修改任何基础类型元表前均无条件调用 `lj_trace_flushall(L)` 清空全 VM 机器码，且拒绝在 `__gc` 终结器中执行。
4. **特殊对象的不可变元表特化**：`lj_record_mm_lookup`（`src/lj_record.c` 第 1101–1136 行）将 FFI `cdata`、I/O 文件、C 库命名空间与 `string.buffer` 的元表及方法表按 `immutable_mt` 直接折为 `lj_ir_kgc` 常量，跳过运行期元表查找。

---

## 4. lua_State 协程栈帧、几何扩缩与 OpenResty 扩展

Lua 的协程是非对称、有栈、协作式的轻量执行流。OpenResty 能在单个 Nginx Worker 内同时挂起数万条 Cosocket 请求而内存开销温和，靠的正是 `lua_State` 与 `global_State` 彻底解耦的按需增长栈。

### 4.1 lua_State 96 B（OpenResty 112 B）与 global_State 共享边界

`src/lj_obj.h` 第 692–706 行定义了官方 `lua_State`；OpenResty `openresty/luajit2`（`v2.1-20261117`）在其末尾追加 `void *exdata` 与 `void *exdata2`（`lj_state_new` 自动继承父协程指针）并在 `lj_ir.h` 暴露 `IRFL_THREAD_EXDATA`/`IRFL_THREAD_EXDATA2`，让 `lua-resty-core` 单指令加载当前请求的 `ngx_http_request_t*` [[20]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_state.c) [[21]](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)。实测三套布局偏移如下：

| 字段 | 官方 `GC64=1` 偏移 | OpenResty `GC64=1` 偏移 | 官方 `x64 GC64=0` 偏移 |
|---|---|---|---|
| `GCHeader` + `dummy_ffid` + `status` | 0..11（+4 B pad） | 0..11（+4 B pad） | 0..7（无 pad） |
| `glref` / `gclist` | 16..31（16 B） | 16..31（16 B） | 8..15（8 B） |
| `base` / `top` | 32..47（16 B） | 32..47（16 B） | 16..31（16 B） |
| `maxstack` / `stack` | 48..63（16 B） | 48..63（16 B） | 32..39（8 B） |
| `openupval` / `env` | 64..79（16 B） | 64..79（16 B） | 40..47（8 B） |
| `cframe` | 80..87（8 B） | 80..87（8 B） | 48..55（8 B） |
| `stacksize` | 88..91（+4 B 尾 pad） | 88..91（+4 B pad） | 56..59（+4 B 尾 pad） |
| `exdata` / `exdata2` | 无 | 96..111（16 B） | 无 |
| 合计 | 96 B | 112 B | 64 B |

所有协程经 `glref` 共享唯一一份 `global_State`（实测 744 B，外包 `GG_State` 在 ARM64 为 6,376 B、x86-64 为 6,384 B；OpenResty 在 ARM64 为 752 B 与 6,432 B），共享字符串池、39 槽 `gcroot`、`nilnode`、`uvhead` 与 MCode；主线程 `mainthread` 带 `LJ_GC_FIXED | LJ_GC_SFIXED` 永不回收，同时 `cpluaopen` 另建 `g->vmthref` 线程隔离 VM 事件与 `__gc` 终结器执行环境。偏移 10 的 `dummy_ffid = FF_C` 与 `GCfunc->ffid` 同偏移，使空栈底部的自身哨兵槽在 `curr_funcisL(L)` 下无分支安全判假。

![lua_State 协程栈与全局状态共享原型但隔离调用帧与上值](assets/04-closures-upvalues-metatables-coroutines/fig-08.svg)

### 4.2 LJ_FR2 双槽栈帧、7 种帧标记与 cframe 边界

LuaJIT 把调用帧直接嵌在虚拟栈 `TValue` 数组中，不设旁路 `CallInfo` 数组（`src/lj_frame.h` 第 14–111 行）[[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h)：

- **`LJ_FR2=0`（单槽 8 B 帧头）**：`base - 1` 低 32 位存 `GCfunc*`，高 32 位存返回 `PC` 或跨度 `ftsz`；续体帧占 2 槽 16 B。
- **`LJ_FR2=1`（GC64 双槽 16 B 帧头）**：`base - 2` 存带标记的 `GCfunc*`（`curr_func` 读 `gcval(L->base - 2)`），`base - 1` 存 64 位 `ftsz`；续体帧再在 `base - 4`/`base - 3` 存 `cont` 与 `PC`，共 4 槽 32 B。

`ftsz` 利用自然对齐空出的最低 3 位编码帧类型：4 B 对齐的合法 `PC` 末两位恒为 `00`（`FRAME_LUA = 0`），回溯上帧直接读调用指令 `frame_pc(f)[-1]` 的 `RA` 字段以 `f - (1 + LJ_FR2 + bc_a(pc[-1]))` 反推；8 B 步长的非 Lua 帧跨度 `delta` 末 3 位则编码 `FRAME_C (001)`、`FRAME_CONT (010)`、`FRAME_VARG (011)`、`FRAME_CP (101)`、`FRAME_PCALL (110)` 与带 Hook 的 `FRAME_PCALLH (111)`。原生 C 栈链表 `L->cframe`（x86-64 POSIX 80 B，ARM64 208 B）则用最低 2 位标示 `CFRAME_RESUME (1)` 与 `CFRAME_UNWIND_FF (2)`：经常规 `lua_call` 重入的新 `cframe` 缺 `CFRAME_RESUME`，触发挂起即报错 `attempt to yield across C-call boundary`。

### 4.3 初始 480 B 轻协程、几何扩容重定位与 GC 折半缩容

`stack_init`（`src/lj_state.c` 第 173–185 行）以 `LJ_STACK_MIN = LUA_MINSTACK = 20`、`LJ_STACK_START = 40`、`LJ_STACK_EXTRA = 5 + 3*LJ_FR2`（GC64 为 8）起步，新协程仅分配 48 槽（384 B，有效可用上限 `maxstack` 39 槽），连同 `lua_State` 合计 480 B（OpenResty 496 B，经典 `x64 GC64=0` 为 424 B） [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h) [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lua.h)。10,000 个同时挂起的请求协程，官方版仅占 4.58 MiB，OpenResty 仅占 4.73 MiB（`calc/04.py`）。

触及 `maxstack` 时，`lj_state_growstack`（以及受 `lj_vm_cpcall` OOM 保护的 `lj_state_cpgrowstack`）按 2 倍几何翻倍（封顶 `LJ_STACK_MAX = 65500`）调 `resizestack(L, n)` 分配 `n + 1 + LJ_STACK_EXTRA` 槽。若深递归推高至 1,000 槽，需经历 5 轮搬迁：

| 扩容阶段 | `stacksize`（总槽） | `maxstack` 可用上限 | 本次栈数组字节 | 累计扩容分配字节 |
|---|---:|---:|---:|---:|
| 初始（step 0） | 48 | 39 | 384 B | 384 B（初始） |
| 第 1 次扩容 | 105 | 96 | 840 B | 840 B |
| 第 2 次扩容 | 219 | 210 | 1,752 B | 2,592 B |
| 第 3 次扩容 | 447 | 438 | 3,576 B | 6,168 B |
| 第 4 次扩容 | 903 | 894 | 7,224 B | 13,392 B |
| 第 5 次扩容 | 1,815 | 1,806 | 14,520 B | 27,912 B |

`resizestack`（`src/lj_state.c` 第 63–87 行）搬迁后，会将四类指向旧栈的指针同步加上 `delta = (char *)st - (char *)oldst`：

```c
  delta = (char *)st - (char *)oldst;
  setmref(L->maxstack, st + n);
  while (oldsize < realsize)  /* Clear new slots. */
    setnilV(st + oldsize++);
  L->stacksize = realsize;
  if ((size_t)(mref(G(L)->jit_base, char) - (char *)oldst) < (size_t)oldsize * sizeof(TValue))
    setmref(G(L)->jit_base, mref(G(L)->jit_base, char) + delta);
  L->base = (TValue *)((char *)L->base + delta);
  L->top = (TValue *)((char *)L->top + delta);
  for (up = gcref(L->openupval); up != NULL; up = gcnext(up))
    setmref(gco2uv(up)->v, (TValue *)((char *)uvval(gco2uv(up)) + delta));
```

GC 在 `gc_traverse_thread` 扫描协程时，会在 `GCSatomic` 阶段将 `top .. stack+stacksize` 的残留旧槽清成 `nil`（防幽灵引用），再经 `gc_traverse_frames` 算出最小必需栈高 `used` 调用 `lj_state_shrinkstack`：仅当非溢出态（`<= LJ_STACK_MAXEX`）、活跃占用低于 25%（`4 * used < stacksize`）、总槽高于 `2 * (40 + 8) = 96` 且非当前活 Trace 所属协程时，才按 `stacksize >> 1` 折半缩容。从 1,815 槽回落至 20 槽需连续 5 轮 GC（`1,815 → 916 → 467 → 242 → 130 → 74`）。一旦彻底冲破 65,500 槽（511.79 KiB），`lj_state_growstack` 会为错误处理器临时扩出 `LJ_STACK_ERREX = 1 + 2 * 20 = 41` 槽应急区（总槽 65,550 / 524,400 B），展开回落后由 `lj_state_relimitstack` 缩回上限；若错误处理器自身再溢出则直接抛 `LUA_ERRERR` 截断。

---

## 5. 典型故障与公开事故：上值漏屏障、元方法穿栈与协程栈重定位缺陷

前四类结构在运行时紧密耦合：原型计数器牵动上值折叠，元方法参数借道协程栈 `EXTRA` 区，协程销毁与扩容直接拨动 `openupval` 与 `jit_base`。下面用 3 起经上游仓库与 CVE 核实的【公开事故】和 1 起【示意】网关算例复盘真实失效链。

### 5.1 【公开事故】LuaJIT `IR_UREFO` 未校验开放态与跨协程上值逃逸致 GC 断言崩溃（`LuaJIT#1085`，2023）

2023 年 9 月 18 日，Peter Cawley（`corsix`）向官方 `LuaJIT/LuaJIT` 提交 `#1085`（`IR_UREFO unsoundness`），揭露 Open 上值 JIT 录制与别名分析中的双重内存安全缺陷 [[22]](https://github.com/LuaJIT/LuaJIT/issues/1085)。

在修复之前，第 ② 类上值（录制时 Open 但不别名当前 Trace 活跃 SSA 槽）发射 `IR_UREFO` 后仅跟 `IR_UGT` 确认不重叠，汇编后端从未发出运行期开放态校验。按作者最小复现：

```lua
local set, get
local function f()
  for i = 1, 100 do
    set({get()})
    collectgarbage("step", 1)
  end
end
do
  local uv
  set = function(v) uv = v end
  get = function() return uv end
  f() -- 录制期 uv 为 Open 态，Trace 省略 IR_OBAR 写屏障
end
f(); f() -- 离开 do 块后 uv 已闭合，重跑旧 Trace 写新表漏屏障
```

首次跑 `f()` 时 `uv` 处于 Open 态，Trace 省略了 `IR_OBAR` 写屏障；退出 `do` 块触发 `lj_func_closeuv` 闭合后，再次执行该机器码往已变黑的 Closed `GCupval->tv` 写入新白表 `{get()}` 却跳过写屏障，导致增量 GC 在 `gc_traverse_tab` 或 `gc_mark` 抛出 `TValue and GC type mismatch` 或 `mark of dead object` 断言崩溃。报告同时指出另一条跨协程路径：若 `IR_UREFO` 指向另一条死协程的栈槽且录制中途被 GC 回收触发 `lj_state_free` → `lj_func_closeuv`，同一 Trace 前半段录 `IR_UREFO`、后半段录 `IR_UREFC`，诱使 `aa_uref` 误判 `ALIAS_NO` 破坏读写序。

2023 年 11 月 5 日，Mike Pall 以 commit `07b3cd3cf9` 在 9 个文件中落定双层修复 [[23]](https://github.com/LuaJIT/LuaJIT/commit/07b3cd3cf9b57a3801a1ebc48144767e31671f21)：其一，将第 ② 类 `IR_UREFO` 细分为 `IRT_IGC` 与 `IRT_PGC`，凡写入 GC 值或依赖 Open/Closed 差异做别名消歧时自动升级为 `IRT_PGC`，并在全部五套汇编后端补发 `uv->closed == 0` 守卫（一旦闭合即 Side Exit 重录）；其二，在 `lj_state_free` 检测到非空 `L->openupval` 闭合后立即调用 `lj_trace_abort(g)` 中止当前录制。

### 5.2 【公开事故】LuaJIT `LJ_FR2` 下 `pcall` 充当元方法击穿 `LJ_STACK_EXTRA` 引发栈越界崩溃（`LuaJIT#1048`，2023）

2023 年 8 月 14 日，Peter Cawley 报告 `#1048`（`pcall as metamethod can overflow stack`），直指 `LJ_STACK_EXTRA` 预留区与 `LJ_FR2` 交互时的堆越界写穿漏洞 [[24]](https://github.com/LuaJIT/LuaJIT/issues/1048)。

修复前，`pcall`/`xpcall` 汇编快路径不做栈检查，且存在两条隐形吃槽路径：解包首参数 `__call` 元方法推进 1 槽，`setmetatable({}, {__call = pcall})()` 形成无限自循环写穿栈尾直致 SIGSEGV；而在默认 `LJ_FR2=1` 下常规 `pcall` 自身也增 1 槽，把 `pcall` 挂作 `__newindex`（常规 `__newindex` 已耗尽旧 `LJ_STACK_EXTRA`）并叠加 `__call` 或变参 `BC_IFUNCV` 时直接冲到 `LJ_STACK_EXTRA + 2` 越界覆写相邻堆块，同时 ARM64/MIPS64 的 `BC_IFUNCV` 与 `lj_dispatch.c:call_init` 对 `PROTO_VARARG` 均存在 1 槽差一漏算。

上游分两步根治：2023 年 9 月 21 日（commit `d1a2fef8a8`）将 `LJ_STACK_EXTRA` 从 `5 + 2*LJ_FR2` 增厚为 `5 + 3*LJ_FR2`（8 槽）并修补 `BC_IFUNCV`/`call_init` 差一检查；2023 年 11 月 12 日（commit `a4c1640432` 及其随后的 `v2.1` 合并提交）在验证链式 `pcall(pcall, ...)` 仍可在 `LJ_FR2` 穿栈后，为全架构汇编后端（`v2.0` 5 份与 `v2.1` 新增 64 位 `.dasc`）的 `pcall`/`xpcall` 补齐栈检查，彻底封堵穿栈通道 [[26]](https://github.com/LuaJIT/LuaJIT/commit/a4c1640432a9d8a60624cdc8065b15078c228e36)。

### 5.3 【公开事故】LuaJIT 协程栈溢出期 `BC_IFUNCF` 越界与错误处理器二次溢出（`LuaJIT#1152` / CVE-2024-25178，2024）及 2026 年重定位演进

2024 年 1 月 29 日，`pwnhacker0x18` 通过模糊测试提交 `#1152`（编号 CVE-2024-25178），AddressSanitizer 在 `gc_sweep` 捕获全局缓冲越界读，并在 `lj_strfmt_pushvf` → `setgcVraw` 触发非法写段错误 [[27]](https://github.com/LuaJIT/LuaJIT/issues/1152) [[29]](https://nvd.nist.gov/vuln/detail/CVE-2024-25178)。根因在于递归逼近 `LJ_STACK_MAX = 65500` 时，`BC_IFUNCF` 已把 `L->base` 推至新帧导致 `curr_topL(L) > maxstack`，随后溢出抛错或 `xpcall` 错误处理器直接向 `L->top++` 写入错误串砸穿栈尾、破坏相邻堆对象。

2024 年 2 月 4 日，Mike Pall 与 Peter Cawley 以 commit `defe61a567` 重构整个栈溢出处理流程：检测 `L->top > maxstack` 时拉回 `L->top = L->base` 并将违规帧替换为 `dummy` 线程帧；首次溢出扩出 41 槽应急空间（后正式命名为 `LJ_STACK_ERREX`）供错误处理器运行；若错误处理器自身再溢出则跳过回调直抛 `LUA_ERRERR`。该修复同步合入 OpenResty `luajit2`（`v2.1-20240314` 起）与 Tarantool。

而在 2026 年 2 月 11 日，上游又经 commit `233ad24035`（`#1435`）修掉了潜伏多年的 `resizestack` 单位错配缺陷：原代码用 `(size_t)(mref(G(L)->jit_base, char) - (char *)oldst) < oldsize` 判断 `jit_base` 是否在旧栈中，把左侧字节差和右侧槽数直接比较，漏乘了 `sizeof(TValue) = 8`。按 `calc/04.py` 核算，这导致 87.5% 的栈区间被漏判（48 槽初始栈仅前 6 槽里的 `jit_base` 会被平移，第 6..47 槽在栈搬迁后直接沦为悬垂指针）。

![协程栈扩容重定位须同步修正栈指针、上值链与 jit_base](assets/04-closures-upvalues-metatables-coroutines/fig-09.svg)

### 5.4 【示意】高并发网关热路径：闭包逃逸 + 共享元表写穿 nomm + 协程栈震荡算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/04.py` 精确复算）。设想单 Worker 处理 10,000 QPS 的 API 网关插件链，在 `access_by_lua` 热路径同时踩中三处结构反模式：

1. **每请求闭包工厂**：认证、限流、审计 3 个插件各构造 1 个捕获 4 个请求局部变量的逃逸闭包，单请求分配 3 × (72 + 192) = 792 B（15 个 GC 对象），10,000 QPS 持续产出 7.92 MB/s 与 150,000 对象/秒 GC 压力，且在首毫秒即顶破 `PROTO_CLC_POLY = 0x60` 丧失常量折叠。
2. **共享元表兼作可变统计表**：每请求向共享基类元表写 `BasePluginMT._last_ts = now`，触发 `t->nomm = 0` 使每请求 12 次缺失字段读取的负缓存命中率跌至 0%，每秒徒增 120,000 次元表哈希探查。
3. **复用协程跑深递归策略树**：5% 重请求（500 QPS）深递归推高协程栈至 1,000 槽，触发 5 次几何翻倍（48 → 1,815 槽，单次累计搬迁 27,912 B），500 QPS 制造 13.96 MB/s 栈搬迁与 `openupval` 重定位，随后普通请求又遭 GC 折半缩容形成锯齿震荡。

| 维度 | 改造前（10,000 QPS 单 Worker） | 改造动作 | 改造后 |
|---|---|---|---|
| 闭包与上值分配 | 792 B/req（7.92 MB/s），单态折叠失效 | 回调提为模块顶层函数，经 `ngx.ctx`/`self` 传态 | 0 B/req，原型保持单态，`immutable` 折叠恢复 |
| 元表 `nomm` 命中 | 0% 命中，120,000 次/s 无效哈希探查 | 冻结共享元表只读，`_last_ts` 迁入独立状态表 | 约 100% 命中（仅首查 1 次），0 次/s 冗余探查 |
| 协程栈搬迁带宽 | 500 重请求/s × 27,912 B = 13.96 MB/s 震荡 | 递归树改显式工作栈迭代，活跃帧压至 36 槽内 | 稳定留在初始 48 槽内，0 次 `resizestack` 搬迁 |

---

## 6. 生产排障与调优 Runbook

- [ ] **清查热路径 `FNEW` 闭包工厂**：用 `luajit -bl <file.lua>` 检索请求热路径中的 `FNEW` 指令，将请求级循环或回调中的匿名闭包提成模块顶层具名函数并显式传参，把每请求 `GCfuncL` + `GCupval` 分配压至 0 B。
- [ ] **守住单态闭包门限（`< 3` 实例）**：对依赖模块级局部缓存的核心原型，避免在初始化、热重载或测试桩中实例化满 3 次，防止 `pt->flags` 跨过 `PROTO_CLC_POLY = 0x60` 永久停用 `rec_upvalue_constify`。
- [ ] **拆出标量不可变上值而非指望常量折叠大表**：记住 `rec_upvalue_constify` 刻意拒绝常量化 `table`、`userdata`、`thread` 和超 16 B `cdata`；热点循环中高频读取的配置标量拆为独立只读 `local` 数值或短串。
- [ ] **将单函数上值数量控制在 40 以内**：受 `LJ_MAX_UPVAL = 60`（IR 编码硬上限 127）约束，模块顶部局部缓存超过 40 个时按子域归拢进本地表或拆分文件，防止迭代时突然触发 `too many upvalues` 编译失败。
- [ ] **彻底隔离元表与可变状态表**：挂入 `setmetatable` 的表在模块加载期定型后保持只读，不在请求热路径向元表写入任何字段，确保 `mt->nomm` 6 位负缓存维持 99.999% 级短路命中。
- [ ] **压平面向对象 `__index` 原型继承链**：把类继承控制在 1–2 层，或在注册阶段把父类方法扁平复制到子类表，减少解释器多跳查表与 JIT 级联守卫，远离 `LJ_MAX_IDXCHAIN = 100` 上限。
- [ ] **拦截运行期改写基础类型 `basemt`**：在代码评审与静态规则中禁止请求路径调用 `debug.setmetatable` 修改 `string`/`number`/`boolean`/`nil` 元表，避免 `lj_trace_flushall` 清空全 Worker 机器码引发延迟尖刺。
- [ ] **避免把 `pcall`/`xpcall` 直接挂为元方法**：在自定义代理表中不将 `pcall`/`xpcall` 设为 `__call` 或 `__newindex`，并确认运行时包含 `d1a2fef8a8`（8 槽 `LJ_STACK_EXTRA`）与 `a4c1640432`（`pcall` 栈检查）补丁。
- [ ] **核验线上 LuaJIT 四项安全修复基线**：上线前通过版本与提交记录确认镜像覆盖 `#1085`（`07b3cd3cf9`）、`#1048`（`a4c1640432`）、CVE-2024-25178/`#1152`（`defe61a567`）与 `#1435`（`233ad24035`），封堵上值漏屏障与 `G->jit_base` 87.5% 漏重定位隐患。
- [ ] **采样定位协程栈 `resizestack` 扩缩震荡**：用 `jit.p` 或 SystemTap/eBPF 火焰图观察 `resizestack`、`lj_state_growstack` 与 `lj_state_shrinkstack` 热点；深层嵌套 JSON 或规则树解析改用显式表栈迭代，将常规栈深控在初始 39 可用槽（48 总槽）内。
- [ ] **消除不可挂起的 C 调用边界**：监控报错日志中的 `attempt to yield across C-call boundary`，排查在旧式 Lua C 扩展回调或 `require()` 路径内触发 `coroutine.yield` / Cosocket I/O 的链路，高频接口优先迁至 FFI 或 `lua-resty-core`。
- [ ] **监控单 Worker 存活协程数防僵尸 `lua_State` 泄漏**：虽单条 OpenResty 初始协程仅 496 B，但泄漏协程若借 `openupval` 或栈槽锚住大请求表仍会推高 RSS；结合 `collectgarbage("count")` 与 `ngx.thread` 生命周期对账，及时清理未 `wait`/`kill` 的挂起轻线程。

---

## 延伸阅读

- [LJT-03｜值表示、容器与内存布局｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)：回看 `GCtab` 64 B 缓存行与 `nomm` 字段所在偏移的物理上下文。
- [LJT-05｜字节码与 DynASM 解释器｜单趟解析器、32 位定长寄存器字节码与 BCIns 编码](./05-lexer-parser-single-pass-bytecode.md)：衔接单趟无 AST 解析器如何产出字节码并由 `fs_finish` 封装为单块 `GCproto`。
- [LJT-07｜字节码与 DynASM 解释器｜Lua/C API 虚拟栈、pcall/xpcall 错误传播与零开销异常展开](./07-lua-c-api-stack-pcall-exceptions.md)：深入 `FRAME_*` 帧回溯、`cframe` 异常展开与跨 C 边界挂起限制。
- [LJT-13｜垃圾回收与内存分配器｜增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动](./13-incremental-tricolor-gc-barriers.md)：细拆 `g->uvhead` 原子遍历、`lj_gc_closeuv` 写屏障与 `gc_traverse_thread` 缩栈交互。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) 与 [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：横向对照 Go 2 KiB 可扩容 Goroutine 栈、BEAM 233 字轻进程堆栈与 LuaJIT 480 B 协程栈在指针重定位与逃逸上的取舍。

---

## 参考文献

[1] Roberto Ierusalimschy, Luiz Henrique de Figueiredo, Waldemar Celes. The Implementation of Lua 5.0 (2005) [https://www.lua.org/doc/jucs05.pdf](https://www.lua.org/doc/jucs05.pdf)

[2] Lua.org. Lua 5.1 Reference Manual (2006) [https://www.lua.org/manual/5.1/manual.html](https://www.lua.org/manual/5.1/manual.html)

[3] Roberto Ierusalimschy, Luiz Henrique de Figueiredo, Waldemar Celes. The Evolution of Lua, HOPL III (2007) [https://www.lua.org/doc/hopl.pdf](https://www.lua.org/doc/hopl.pdf)

[4] Mike Pall. LuaJIT 2.1 `src/lj_obj.h` — GCproto, GCupval, GCfunc, MMDEF and lua_State definitions (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[5] Mike Pall. LuaJIT 2.1 `src/lj_def.h` — VM limits (LJ_MAX_UPVAL, LJ_MAX_IDXCHAIN, LJ_STACK_EXTRA) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[6] Mike Pall. LuaJIT 2.1 `src/luaconf.h` — LUAI_MAXSTACK and GC tunables (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h)

[7] Lua.org / Mike Pall. LuaJIT 2.1 `src/lua.h` — LUA_MINSTACK and thread status codes (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lua.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lua.h)

[8] Mike Pall. LuaJIT 2.1 `src/lj_func.c` — Prototype freeing, upvalue open/close lifecycle and closure creation (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_func.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_func.c)

[9] Mike Pall. LuaJIT 2.1 `src/lj_meta.h` — lj_meta_fastg negative cache macro (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.h)

[10] Mike Pall. LuaJIT 2.1 `src/lj_meta.c` — Metamethod lookup, negative caching, mmcall and continuation setup (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.c)

[11] Mike Pall. LuaJIT 2.1 `src/lj_state.c` — Coroutine stack initialization, resizestack relocation, grow/shrink and overflow handling (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)

[12] Mike Pall. LuaJIT 2.1 `src/lj_frame.h` — LJ_FR2 two-slot frame layout, FRAME_* markers and cframe macros (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h)

[13] Mike Pall. LuaJIT 2.1 `src/lj_parse.c` — fs_finish colocated GCproto allocation and fs_fixup_uv2 immutable marking (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)

[14] Mike Pall. LuaJIT 2.1 `src/lj_gc.c` — Open upvalue atomic traversal, thread stack shrinking and lj_gc_closeuv barrier (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)

[15] Mike Pall. LuaJIT 2.1 `src/lj_record.c` — rec_call_specialize, lj_record_mm_lookup, nommstr and rec_upvalue recording (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[16] Mike Pall. LuaJIT 2.1 `src/lj_opt_mem.c` — aa_uref dhash alias analysis and ULOAD/USTORE optimization (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)

[17] Mike Pall. LuaJIT 2.1 `src/lj_api.c` — lua_setmetatable and lj_trace_flushall on base type metatable update (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)

[18] Mike Pall. LuaJIT 2.1 `src/lib_base.c` — newproxy_weaktable nomm initialization and coroutine library registration (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_base.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_base.c)

[19] OpenResty. `openresty/luajit2` `src/lj_obj.h` — lua_State exdata and exdata2 pointer extensions (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h)

[20] OpenResty. `openresty/luajit2` `src/lj_state.c` — Coroutine inheritance of exdata and exdata2 (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_state.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_state.c)

[21] OpenResty. `openresty/luajit2` README — New Lua APIs: thread.exdata and thread.exdata2 (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)

[22] Peter Cawley (corsix). LuaJIT Issue #1085: IR_UREFO unsoundness (2023) [https://github.com/LuaJIT/LuaJIT/issues/1085](https://github.com/LuaJIT/LuaJIT/issues/1085)

[23] Mike Pall. LuaJIT Commit `07b3cd3cf9`: Check for upvalue state transition in IR_UREFO (2023) [https://github.com/LuaJIT/LuaJIT/commit/07b3cd3cf9b57a3801a1ebc48144767e31671f21](https://github.com/LuaJIT/LuaJIT/commit/07b3cd3cf9b57a3801a1ebc48144767e31671f21)

[24] Peter Cawley (corsix). LuaJIT Issue #1048: pcall as metamethod can overflow stack (2023) [https://github.com/LuaJIT/LuaJIT/issues/1048](https://github.com/LuaJIT/LuaJIT/issues/1048)

[25] Mike Pall. LuaJIT Commit `d1a2fef8a8`: LJ_FR2: Fix stack checks in vararg calls (2023) [https://github.com/LuaJIT/LuaJIT/commit/d1a2fef8a8f53b0055ee041f7f63d83a27444ffa](https://github.com/LuaJIT/LuaJIT/commit/d1a2fef8a8f53b0055ee041f7f63d83a27444ffa)

[26] Mike Pall. LuaJIT Commit `a4c1640432`: Add stack check to pcall/xpcall (2023) [https://github.com/LuaJIT/LuaJIT/commit/a4c1640432a9d8a60624cdc8065b15078c228e36](https://github.com/LuaJIT/LuaJIT/commit/a4c1640432a9d8a60624cdc8065b15078c228e36)

[27] pwnhacker0x18 / Peter Cawley. LuaJIT Issue #1152: Stack overflow in error handler during stack overflow (2024) [https://github.com/LuaJIT/LuaJIT/issues/1152](https://github.com/LuaJIT/LuaJIT/issues/1152)

[28] Mike Pall / Peter Cawley. LuaJIT Commit `defe61a567`: Rework stack overflow handling (2024) [https://github.com/LuaJIT/LuaJIT/commit/defe61a56751a0db5f00ff3ab7b8f45436ba74c8](https://github.com/LuaJIT/LuaJIT/commit/defe61a56751a0db5f00ff3ab7b8f45436ba74c8)

[29] NVD. CVE-2024-25178 — Out-of-bounds read in LuaJIT lj_state.c stack overflow handling (2024) [https://nvd.nist.gov/vuln/detail/CVE-2024-25178](https://nvd.nist.gov/vuln/detail/CVE-2024-25178)

[30] Mike Pall. LuaJIT Commit `233ad24035`: Fix G->jit_base relocation on stack resize (#1435) (2026) [https://github.com/LuaJIT/LuaJIT/commit/233ad24035944ece5367157e824e8357df3417d9](https://github.com/LuaJIT/LuaJIT/commit/233ad24035944ece5367157e824e8357df3417d9)

---

上一篇：[LJT-03｜值表示、容器与内存布局｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md) · [目录](./README.md) · 下一篇：[LJT-05｜字节码与 DynASM 解释器｜单趟解析器、32 位定长寄存器字节码与 BCIns 编码](./05-lexer-parser-single-pass-bytecode.md)
