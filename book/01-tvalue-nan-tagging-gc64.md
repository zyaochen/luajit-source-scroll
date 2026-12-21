# LJT-01｜值表示、容器与内存布局｜TValue NaN 装箱、GCobj 公共头与 GC64 突破 2 GiB 限制

> 动态类型虚拟机的第一道性能分水岭，落在单个值槽位占 8 字节还是 16 字节。LuaJIT 2.1 借用 IEEE 754 双精度静默 NaN 的闲置编码空间，把全部 14 类内部标签与 47 位宽指针压缩进 64 位 `TValue`；它让一条 64 字节缓存行装下 8 个值槽，也把低 2 GiB 寻址墙、ARM64 48 位指针截断与 `LJ_DUALNUM` 整型标签重叠这三类约束写进了运行时的位域契约。

## 导读 · 先给结论

任何动态语言运行时都要先回答一个物理问题：一个随时在浮点、布尔、字符串、表、函数和 C 指针间切换的变量，在虚拟栈与表槽位中占多少字节。标准 Lua 5.1 在 64 位平台（LP64）上采用分离字段的标签联合体，单槽对齐到 16 字节；LuaJIT 2.1 借 NaN 装箱死守 8 字节，并演化出非 GC64 与 `LJ_GC64` 两代指针编码。

对照官方 LuaJIT 2.1（commit `b82d612fe6`）与 OpenResty `openresty/luajit2`（`v2.1-20261117`）源码，核心结论如下：

- **8 字节 `TValue` 的红利与代价**：LuaJIT 用负静默 NaN 区间（高 13 位全 1，`0xfff8000000000000` 及以上）编码 14 个逆序标签 `LJ_TNIL`（`~0u`）至 `LJ_TNUMX`（`~13u`），64 B 缓存行可容 8 槽（Lua 5.1 仅 4 槽）；代价是占用 87.5% 负静默 NaN 空间并引入 NaN 规范化约束 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) [[15]](https://www.lua.org/source/5.1/lobject.h.html)。
- **NaN 规范化边界在 API 而不在 FFI**：`lua_pushnumber`、`string.buffer` 反序列化与 Trace 退出导出均用 `setnanV` 清洗为 `0xfff8000000000000`；FFI `lj_cconv_tv_ct` 为热路径零分支而跳过清洗，未初始化 C `double` 可伪造对象标签 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c) [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c) [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c)。
- **`GCobj` 同偏移契约与 `Node` 零膨胀**：8 类托管对象共享 `GCHeader`，靠 `LJ_STATIC_ASSERT` 锁死 `env`/`gclist`/`metatable` 偏移；GC64 下 `GCtab` 从 32 B 翻倍至 64 B，但因 `freetop` 迁出 `Node`，哈希节点维持 24 B，典型网关 Worker 堆总增幅仅 14.81% [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。
- **`LJ_DUALNUM` 分流与 `tvisnan` 陷阱**：x86-64 默认单数模（`LJ_DUALNUM=0`），ARM64/ARM/MIPS 强制双数模（`LJ_DUALNUM=1`），整型高 32 位为 `0xfff90000`，裸按 `double` 解释恒为 NaN，漏写 `tvisnum(o)` 的 `tvisnan(o)` 会误伤全部整型 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h) [[28]](https://github.com/LuaJIT/LuaJIT/issues/1438)。
- **GC64 打开 128 TiB 上限，分段 Lightuserdata 补齐 64 位外指针**：非 GC64 x86-64 锁死低 2 GiB（早期 Linux `MAP_32BIT` 仅 1 GiB）；`LJ_GC64` 扩至 47 位（128 TiB，放大 65,536 倍），代价为双槽帧 `LJ_FR2` 与约 5% 性能成本；8+39 位分段表 `lj_lightud_intern` 映射 255×512 GiB（127.5 TiB）化解 ARM64 48/52 位 VA 崩溃 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c) [[18]](https://github.com/LuaJIT/LuaJIT/issues/924) [[26]](https://github.com/LuaJIT/LuaJIT/commit/e9af1abec542e6f9851ff2368e7f196b6382a44c)。

![值表示四代演进：8字节NaN装箱突破2GiB墙](assets/01-tvalue-nan-tagging-gc64/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | 8 字节 `TValue`、NaN 装箱位域与规范化信任边界 | `lj_obj.h`、`lj_api.c`、`lj_cconv.c`、`lj_serialize.c` | `fig-02`、`fig-03` |
| 第 2 章 | `GCobj` 公共头、静态偏移契约与 GC64 体积核算 | `lj_obj.h`、`lj_gc.h`、`openresty/luajit2` | `fig-04` |
| 第 3 章 | `LJ_DUALNUM` 架构矩阵、`setintV` 与数值判定宏 | `lj_arch.h`、`lj_obj.h`、`lj_tab.c` | `fig-05` |
| 第 4 章 | 2 GiB 寻址墙、47 位探测守卫与分段 Lightuserdata | `lj_alloc.c`、`lj_udata.c`、`lj_frame.h`、`vm_*.dasc` | `fig-06`、`fig-07`、`fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 FFI/段表复合示意算例 | OpenResty、Cloudflare、ingress-nginx、`LuaJIT#1438` | `fig-09` |
| 第 6 章 | 12 条生产排障与内存治理 Runbook 清单 | GC64/DUALNUM/ARM64/FFI 边界巡检 | 12 条检查项 |

---

## 1. 为什么动态语言的 8 字节门槛非 NaN 装箱莫属

LuaJIT 宁可承担 47 位地址探测、双槽栈帧与分段 Lightuserdata 表的复杂度，也要把 `TValue` 压在 8 字节内，根源在于缓存行密度与单寄存器值传递对解释器和 JIT 热路径的决定性影响。

### 1.1 16 字节标签联合体的内存税与三条主流值表示路线

Lua 5.1 参考实现 `lobject.h` 用独立联合体与标签字段定义 `TValue` [[15]](https://www.lua.org/source/5.1/lobject.h.html)：

```c
/* Lua 5.1 lobject.h */
typedef union { GCObject *gc; void *p; lua_Number n; int b; } Value;
typedef struct lua_TValue { Value value; int tt; } TValue;
```

在 64 位 LP64 下，`Value` 占 8 字节并按 8 字节对齐，紧随其后的 `int tt`（4 B）迫使编译器在尾部补 4 字节填充，使 `sizeof(TValue) = 16 B`。这 8 字节额外开销按乘法放大到协程虚拟栈、表数组段 `array[]` 和哈希节点 `Node` 的 `key`/`val` 双槽。以 64 字节 L1 数据缓存行衡量：

$$
\text{Slots per 64 B Cache Line} = \frac{64}{\text{sizeof}(\text{TValue})} = \begin{cases} 4, & \text{Lua 5.1 (16 B)} \\ 8, & \text{LuaJIT 2.1 (8 B)} \end{cases}
$$

对 1,000,000 元素的数组而言，Lua 5.1 仅数组槽位就占 15.26 MiB（250,000 条缓存行），而 LuaJIT 2.1 仅占 7.63 MiB（125,000 条缓存行），且单槽恰好装进单个 64 位通用寄存器，一条 `mov` 即可完成搬运与参数传递。横向对照当代三大动态语言值表示路线（与兄弟书[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)、[《Erlang 源码长卷》](https://zyaochen.github.io/erlang-source-scroll/)形成呼应）：

| 路线 | 代表运行时 | 单槽体积 | 核心机制 | 主要收益与约束 |
|---|---|---|---|---|
| 全堆对象指针 | CPython 3.15 | 8 B 指针 + 堆头 | 栈与容器只存 `PyObject*` | 槽位统一；数值运算解引用与引用计数写放大明显 |
| 低位指针标记 / 压缩 | V8、BEAM | 4 B 或 8 B | 借对象对齐空闲低位区分 SMI 整型与指针，浮点堆封箱 | 整型算术零封箱；浮点热路径依赖 JIT 逃逸消箱 |
| IEEE 754 NaN 装箱 | LuaJIT 2.1、SpiderMonkey | 8 B | 借双精度静默 NaN 闲置载荷存标签与 47 位指针/整型 | 双精度浮点零封箱、单寄存器直传；指针受 47 位约束 |

Mike Pall 在 2022 年底的回顾 `LuaJIT#924` 中指出，对于 Lua 5.1/5.2 这类以 IEEE 754 双精度浮点为唯一外部数值类型的指令式语言，定长 8 字节槽位配 NaN 装箱仍是高效选型；JS 引擎向指针压缩与 SMI 收敛的背后，则伴随把重度浮点与 64 位整数交给 WASM 子虚拟机的维护成本 [[18]](https://github.com/LuaJIT/LuaJIT/issues/924)。

### 1.2 IEEE 754 静默 NaN 空间与 `LJ_T*` 逆序负整型编码

IEEE 754 双精度浮点（binary64）由 1 位符号位（bit 63）、11 位指数位（bits 62..52）和 52 位尾数位（bits 51..0）组成。当指数全 1 且尾数非零时表示 NaN，其中 bit 51 为 1 属于不触发异常的静默 NaN（qNaN）。硬件 FPU 正常运算只生成规范静默 NaN——LuaJIT 在 `setnanV(o)` 中固定采用 `0xfff8000000000000` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。于是从 `0xfff8000000000000` 到 `0xffffffffffffffff` 共 $`2^{51} = 2{,}251{,}799{,}813{,}685{,}248`$ 个编码模式几乎全数闲置。

LuaJIT `src/lj_obj.h:260-285` 将 14 个内部标签编为连续的按位取反小负整数（`~0u` 到 `~13u`，即 `-1` 到 `-14`），并严密锁定了类型次序 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* LuaJIT/src/lj_obj.h:260-285 */
#define LJ_TNIL         (~0u)   /* 0xffffffff (-1)  */
#define LJ_TFALSE       (~1u)   /* 0xfffffffe (-2)  */
#define LJ_TTRUE        (~2u)   /* 0xfffffffd (-3)  */
#define LJ_TLIGHTUD     (~3u)   /* 0xfffffffc (-4)  */
#define LJ_TSTR         (~4u)   /* 0xfffffffb (-5)  */
#define LJ_TUPVAL       (~5u)   /* 0xfffffffa (-6)  */
#define LJ_TTHREAD      (~6u)   /* 0xfffffff9 (-7)  */
#define LJ_TPROTO       (~7u)   /* 0xfffffff8 (-8)  */
#define LJ_TFUNC        (~8u)   /* 0xfffffff7 (-9)  */
#define LJ_TTRACE       (~9u)   /* 0xfffffff6 (-10) */
#define LJ_TCDATA       (~10u)  /* 0xfffffff5 (-11) */
#define LJ_TTAB         (~11u)  /* 0xfffffff4 (-12) */
#define LJ_TUDATA       (~12u)  /* 0xfffffff3 (-13) */
#define LJ_TNUMX        (~13u)  /* 0xfffffff2 (-14) */
#define LJ_TISNUM       (LJ_64 && !LJ_GC64 ? 0xfffeffffu : LJ_TNUMX)
```

这套逆序负整数布局同时换来三项硬件红利：

1. **单字节立即数短编码**：`-1` 到 `-14` 落在有符号 8 位立即数范围，在 x86-64 上 `cmp reg, imm8` 比 `imm32` 省下 3 字节指令编码，提升指令缓存密度 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。
2. **单条无符号比较完成多类型族判定**（`src/lj_obj.h:805-812`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：
   - `tvisnumber(o)`（`itype(o) <= LJ_TISNUM`）：所有合法 `double`（含规范 NaN，GC64 右移 47 位得 `0xfffffff0`）严格小于 `LJ_TISNUM`（`0xfffffff2`），`LJ_DUALNUM` 整型恰好等于 `LJ_TISNUM`，一条无符号比较覆盖全数值族。
   - `tvistruecond(o)`（`itype(o) < LJ_TFALSE`）：`nil` 与 `false` 钉在数值最顶端，整条 `if` 条件求值退化为单次比较。
   - `tvispri(o)`（`itype(o) >= LJ_TTRUE`）：一条指令区分无载荷原始值与带载荷值。
   - `tvisgcv(o)`（`(itype(o) - LJ_TISGCV) > (LJ_TNUMX - LJ_TISGCV)`）：借无符号减法下溢回绕把「落在 `[LJ_TUDATA, LJ_TSTR]` 闭区间」压成单次减法加比较（落在该区间时回绕为高位无符号值，大于 `0xfffffff6`），加速 GC 写屏障 `tviswhite(tv)` 过滤非托管值 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)。
   - `tvistabud(o)`（排除数值后 `itype(o) <= LJ_TTAB`）：仅有 `GCtab` 与 `GCudata` 持有实例级元表，将二者紧邻置于 GC 对象底端，加速 `getmetatable`。
3. **取反直通 IR 与查表索引**：`~itype(o)` 直接得出正整数 0..13，用作 `lj_obj_itypename[]`、`GCROOT_BASEMT` 与 Trace JIT `IRType`（`IRT_NIL`..`IRT_NUM`）的统一序号 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。

### 1.3 非 GC64 与 GC64 的 `TValue` 双模位域剖面

`src/lj_obj.h:174-213` 用条件编译在同一 8 字节 `union TValue` 内支持两代指针编码 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* LuaJIT/src/lj_obj.h:174-196 (小端序视图) */
typedef LJ_ALIGN(8) union TValue {
  uint64_t u64;
  lua_Number n;
#if LJ_GC64
  GCRef gcr;           /* 高 17 位标签 + 低 47 位指针 */
  int64_t it64;        /* itype(o) = (uint32_t)(o->it64 >> 47) */
  struct { int32_t i; uint32_t it; };
#else
  struct { union { GCRef gcr; int32_t i; }; uint32_t it; };
#endif
} TValue;
```

- **非 GC64（`!LJ_GC64`）**：高 32 位存完整 `itype`，低 32 位存 32 位 `GCRef` 或 `int32_t`。在 64 位 x86-64 非 GC64 下，为给 `lightuserdata` 腾出 47 位载荷，区间 `0xffff_0000_0000_0000`..`0xffff_7fff_ffff_ffff` 划给 `lightuserdata`（`tvislightud` 判 `((int32_t)itype(o) >> 15) == -2`），`LJ_TISNUM` 相应设为 `0xfffeffffu`，而所有 `GCobj` 指针被 `checkptr31` 锁死在低 31 位（2 GiB）内 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)。
- **GC64（`LJ_GC64=1`）**：高 17 位拆为「13 位全 1 静默 NaN 前缀（bits 63..51）+ 4 位 `itype`（bits 50..47）」，低 47 位（`LJ_GCVMASK = (1ULL << 47) - 1`）全部归属载荷，使 `GCobj` 可直接寻址低 128 TiB。

![64位TValue位剖面：高17位标签与47位载荷](assets/01-tvalue-nan-tagging-gc64/fig-02.svg)

下表列出 `LJ_GC64=1` 全部 14 个标签的精确位模式（由 `calc/01.py` 经有符号算术右移 `it64 >> 47` 双向验证）：

| 内部标签 | 宏定义 | `it32` | 零载荷 `u32.hi` | 原始值 `setpriV` 全 64 位 | 低 47 位载荷 |
|---|---|---|---|---|---|
| `LJ_TNIL` | `~0u` | `0xffffffff` | `0xffff8000` | `0xffffffffffffffff` | 全 1（`it64 == -1`） |
| `LJ_TFALSE` | `~1u` | `0xfffffffe` | `0xffff0000` | `0xffff7fffffffffff` | 全 1 |
| `LJ_TTRUE` | `~2u` | `0xfffffffd` | `0xfffe8000` | `0xfffeffffffffffff` | 全 1 |
| `LJ_TLIGHTUD` | `~3u` | `0xfffffffc` | `0xfffe0000` | — | 8 位 `seg` + 39 位 `ofs` |
| `LJ_TSTR` | `~4u` | `0xfffffffb` | `0xfffd8000` | — | 47 位 `GCstr*` |
| `LJ_TUPVAL` | `~5u` | `0xfffffffa` | `0xfffd0000` | — | 47 位 `GCupval*` |
| `LJ_TTHREAD` | `~6u` | `0xfffffff9` | `0xfffc8000` | — | 47 位 `lua_State*` |
| `LJ_TPROTO` | `~7u` | `0xfffffff8` | `0xfffc0000` | — | 47 位 `GCproto*` |
| `LJ_TFUNC` | `~8u` | `0xfffffff7` | `0xfffb8000` | — | 47 位 `GCfunc*` |
| `LJ_TTRACE` | `~9u` | `0xfffffff6` | `0xfffb0000` | — | 47 位 `GCtrace*` |
| `LJ_TCDATA` | `~10u` | `0xfffffff5` | `0xfffa8000` | — | 47 位 `GCcdata*` |
| `LJ_TTAB` | `~11u` | `0xfffffff4` | `0xfffa0000` | — | 47 位 `GCtab*` |
| `LJ_TUDATA` | `~12u` | `0xfffffff3` | `0xfff98000` | — | 47 位 `GCudata*` |
| `LJ_TNUMX` | `~13u` | `0xfffffff2` | `0xfff90000` | — | 高 15 位全 0 + `int32` |

这 14 个标签占用了 4 位标签槽位的 14/16（即负静默 NaN 空间的 87.5%，$`14 \times 2^{47}`$ 个模式），最低的 2 个槽位（`0xfff8000000000000`..`0xfff8ffffffffffff`，共 $`2^{48}`$ 个模式）留给合法浮点 NaN。此外，`setpriV(o, x) = (int64_t)~((uint64_t)~(x) << 47)` 将原始值的低 47 位全部置 1，使 `nil` 恰好为 `-1`，于是最高频的 `tvisnil(o)` 化简为单条 `o->it64 == -1`（省去右移 47 位）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。

### 1.4 规范化 NaN 信任边界：API 清洗与 FFI 零清洗直读

任何进入 `TValue` 的外部 `double` 若携带落入 `[0xfff9000000000000, 0xffffffffffffffff]` 的非规范 NaN 位模式，都会被误判为内部对象指针并触发崩溃或类型混淆。对照 LuaJIT 2.1 源码，各边界入口的清洗策略清晰分流：

- **显式规范化的安全入口**：`lua_pushnumber`（`src/lj_api.c:624-630`）在压栈后以 `if (LJ_UNLIKELY(tvisnan(L->top))) setnanV(L->top);` 强制折回规范 NaN [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)；`string.buffer` 反序列化（`src/lj_serialize.c:358, 431-434`）对浮点与复数 `cdata` 执行 `if (!tvisnum(o)) setnanV(o);` [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c)；`trace_exit_regs`（`src/lj_trace.c:865-870`）导出浮点寄存器前同样清洗；表写入 `lj_tab_set`（`src/lj_tab.c:549-550`）则直接拒绝 NaN 键并抛出 `LJ_ERR_NANIDX`。
- **刻意零清洗的信任入口**：FFI 从 C 类型向 `TValue` 转换的函数 `lj_cconv_tv_ct`（`src/lj_cconv.c:396-400`）出于热路径零分支考量，显式声明不规范化，仅保留调试断言 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c)：

```c
/* LuaJIT/src/lj_cconv.c:396-400 */
lj_cconv_ct_ct(cts, ctype_get(cts, CTID_DOUBLE), s,
               (uint8_t *)&o->n, sp, 0);
/* Numbers are NOT canonicalized here! Beware of uninitialized data. */
lj_assertCTS(tvisnum(o), "non-canonical NaN passed");
```

同样，预编译字节码加载器 `bcread_ktabk`（`src/lj_bcread.c:191-193`）直接以 ULEB128 拼出 `o->u32.lo`/`hi` 而不做范围校验。因此，生产网关若借 FFI 直接解析网络二进制流或未清零 C 缓冲区中的 `double` 字段，需在进入 Lua 前清零初始化或在 C 侧将 `x != x` 归一为规范 `NAN`。

![NaN信任边界流转：API清洗而FFI直读零规范化](assets/01-tvalue-nan-tagging-gc64/fig-03.svg)

---

## 2. GCobj 公共头、压缩指针与结构偏移契约

8 字节 `TValue` 守住了值槽密度，而堆上 8 类受 GC 托管的复合对象（`GCstr`、`GCupval`、`lua_State`、`GCproto`、`GCfunc`、`GCcdata`、`GCtab`、`GCudata`）则通过统一公共头与编译期偏移契约，让垃圾回收与汇编解释器免去大量类型分支。

### 2.1 `GCHeader`、`GChead` 与 8 类托管对象的统一多态

每个可回收对象结构体的开头都是 `GCHeader`（`src/lj_obj.h:63, 732-765`），并汇总为联合体 `GCobj` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* LuaJIT/src/lj_obj.h:63, 732-765 */
#define GCHeader  GCRef nextgc; uint8_t marked; uint8_t gct

typedef struct GChead {
  GCHeader; uint8_t unused1; uint8_t unused2;
  GCRef env; GCRef gclist; GCRef metatable;
} GChead;
```

三个公共字段各司其职：

- **`GCRef nextgc`**：把所有新分配的托管对象串进 `global_State->gc.root` 单向链表（`GCudata` 挂在 `mainthread(g)->nextgc` 之后便于终结器分离，`src/lj_udata.c:26-27`）[[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c)，清扫阶段无需扫描分配器元数据。
- **`uint8_t marked`**：单字节压满 8 个 GC 与类型状态位（`src/lj_gc.h:17-29`）[[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)——bits 0..1 为交替双白 `LJ_GC_WHITE0`/`WHITE1`，bit 2 为黑 `LJ_GC_BLACK`（三者全 0 即灰），bit 3 复用为 `LJ_GC_FINALIZED`/`LJ_GC_WEAKKEY`，bit 4 复用为 `LJ_GC_WEAKVAL`/`LJ_GC_CDATA_FIN`，bits 5..6 为固定对象标记 `LJ_GC_FIXED`/`SFIXED`，bit 7 在 `GCcdata` 上标示变长/重对齐头 `cdataisv`。
- **`uint8_t gct`**：存 `~LJ_T*` 正整数编码（如 `GCudata` 为 12）。开启 `LUA_USE_ASSERT` 时，`checklivetv` 在每次 `setgcV`/`copyTV` 交叉校验 `~itype(o) == gcval(o)->gch.gct` 及对象非死亡白色，即时捕获悬空引用与类型错写 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。

`src/lj_obj.h:64` 注释提到 `GCHeader` 占 6 字节、紧随 2 字节用于非 32 位字段，这是针对 `!LJ_GC64`（`4 + 1 + 1 = 6 B`）写的；在 `LJ_GC64=1` 下 `GCHeader` 占 `8 + 1 + 1 = 10 B`，各子类紧随其后的 2 字节业务字段（如 `GCstr` 的 `reserved`/`hashalg`、`GCtab` 的 `nomm`/`colo`、`GCfunc` 的 `ffid`/`nupvalues`、`GCcdata` 的 `ctypeid`）仍紧贴偏移 10..11，不浪费填充。

### 2.2 `LJ_STATIC_ASSERT` 锁死的同偏移契约与汇编快路径

`src/lj_obj.h:741-753` 用 8 条静态断言强制三个高频引用字段在不同对象中位于完全一致的字节偏移 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* LuaJIT/src/lj_obj.h:741-753 */
LJ_STATIC_ASSERT(offsetof(GChead, env)       == offsetof(GCfuncL, env));
LJ_STATIC_ASSERT(offsetof(GChead, env)       == offsetof(GCudata, env));
LJ_STATIC_ASSERT(offsetof(GChead, metatable) == offsetof(GCtab, metatable));
LJ_STATIC_ASSERT(offsetof(GChead, metatable) == offsetof(GCudata, metatable));
LJ_STATIC_ASSERT(offsetof(GChead, gclist)    == offsetof(lua_State, gclist));
LJ_STATIC_ASSERT(offsetof(GChead, gclist)    == offsetof(GCproto, gclist));
LJ_STATIC_ASSERT(offsetof(GChead, gclist)    == offsetof(GCfuncL, gclist));
LJ_STATIC_ASSERT(offsetof(GChead, gclist)    == offsetof(GCtab, gclist));
```

经 C 编译器实测，三个契约偏移在 `!LJ_GC64` 下固定为 `env=8`、`gclist=12`、`metatable=16`；在 `LJ_GC64=1` 下固定为 `env=16`、`gclist=24`、`metatable=32`（`GCproto` 为此在 `LJ_GC64` 下显式插入 `uint32_t unused_gc64;` 占位）。这项字节级约束直接省去汇编快路径中的类型分支。观察 ARM64 解释器 `src/vm_arm64.dasc:1075-1082` 的 `getmetatable` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)：

```asm
// LuaJIT/src/vm_arm64.dasc:1075-1082
.ffunc_1 getmetatable
  asr ITYPE, CARG1, #47
  cmn ITYPE, #-LJ_TTAB
  ccmn ITYPE, #-LJ_TUDATA, #4, ne
   and TAB:CARG1, CARG1, #LJ_GCVMASK
  bne >6
1:  // Field metatable must be at same offset for GCtab and GCudata!
  ldr TAB:RB, TAB:CARG1->metatable
```

只要入参属于 `GCtab` 或 `GCudata`，无需分支区分具体对象类型，直接按偏移 32 单条 `ldr` 即可取出元表；三色 GC 灰色队列推进也同理统一通过 `gch.gclist` 操作全部四类容器。

### 2.3 `MRef` / `GCRef` 翻倍后的体积核算与 `Node` 零膨胀

`MRef`（通用内存引用）与 `GCRef`（托管对象引用）在 `!LJ_GC64` 下为 `uint32_t`（4 B），在 `LJ_GC64=1` 下扩为 `uint64_t`（8 B，`GCSize` 同步升为 64 位防 4 GiB 计数溢出）。经 C 编译器直接对 `src/lj_obj.h` 实测全部 13 个核心结构（`calc/01.py` 锁定复算），实际增幅远非「全盘翻倍」：

| 核心结构体 | `!LJ_GC64` | `LJ_GC64=1` | 增幅 | `openresty/luajit2` | 关键布局变化 |
|---|---|---|---|---|---|
| `TValue` | 8 B | 8 B | +0.0% | 8 B | NaN 装箱死守 8 字节 |
| `Node` | 24 B | 24 B | +0.0% | 24 B | `freetop` 迁入 `GCtab`，抵消 `next` 扩 8 B |
| `GCstr` | 20 B | 24 B | +20.0% | 24 B | 仅 `nextgc` 增 4 B |
| `GCcdata` | 8 B | 16 B | +100.0% | 16 B | `GCHeader`(10 B)+`ctypeid`(2 B)+4 B 对齐 |
| `GChead` | 20 B | 40 B | +100.0% | 40 B | 4 个 `GCRef` 升 8 B |
| `GCtab` | 32 B | 64 B | +100.0% | 64 B | 4 个旧引用升 8 B + 迁入 8 B `freetop` |
| `GCudata` | 24 B | 48 B | +100.0% | 48 B | 3 个引用升 8 B，维持 `metatable` 偏移 32 |
| `GCupval` | 24 B | 48 B | +100.0% | 48 B | `prev`/`next`/`v` 升 8 B |
| `GCfuncL` | 24 B | 48 B | +100.0% | 48 B | 含内联 `uvptr[1]`，5 个引用升 8 B |
| `GCfuncC` | 40 B | 56 B | +40.0% | 56 B | `f` 与 `upvalue[1]` 原已 8 B |
| `GCproto` | 64 B | 104 B | +62.5% | 104 B | 7 个引用升 8 B + `unused_gc64` |
| `lua_State` | 64 B | 96 B | +50.0% | 112 B | OpenResty 尾部追加 `exdata`/`exdata2` |
| `global_State` | 504 B | 744 B | +47.6% | 752 B | OpenResty 追加 `saved_jit_base` |

![GC64对象体积对照：Node零膨胀而GCtab翻倍](assets/01-tvalue-nan-tagging-gc64/fig-04.svg)

整张表最关键的一笔优化落在哈希节点 `Node`（`src/lj_obj.h:488-495`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：在 `!LJ_GC64` 下 `val(8) + key(8) + next(4) = 20 B`，因 8 字节对齐尾部天然多出 4 B 空洞，LuaJIT 顺手把仅在 `node[0]` 使用的 `freetop` 放在其中；切到 `LJ_GC64=1` 后 `next` 扩为 8 B，源码通过 `#if !LJ_GC64` 把 `freetop` 搬入 `GCtab` 尾部，使 `Node` 精准保持 24 B 零膨胀，避免哈希表整体暴涨 33.3%。

代入一个典型 OpenResty Worker 堆模型（`calc/01.py` 复算）：100,000 张表（每表 8 个哈希 `Node`）、200,000 个 32 B 驻留字符串（含 1 B `\0` 并按 8 B 对齐）、10,000 个 Lua 闭包及 500 个 64 槽活跃协程：

$$
\begin{aligned}
\text{Heap}_{\text{!GC64}} &= 34{,}128{,}000\text{ B} \approx 32.55\text{ MiB} \\
\text{Heap}_{\text{GC64}}  &= 39{,}184{,}000\text{ B} \approx 37.37\text{ MiB} \quad (+5{,}056{,}000\text{ B},\; +14.81\%)
\end{aligned}
$$

常规生产负载下 GC64 的内存增幅集中在 15% 左右；仅在充斥数百万张空表或极短 `GCcdata` 的极端场景中，对象头翻倍效应才会逼近 40%–80%。

### 2.4 `openresty/luajit2` 对 `lua_State` 与 `global_State` 的生产扩展

比对 `openresty/luajit2`（`v2.1-20261117`）与上游 `b82d612fe6` 的 `src/lj_obj.h` 差异，OpenResty 完整保留了 `TValue` 与全部 `GChead` 偏移契约，仅在两个状态结构末尾各做一处增量扩展 [[14]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h)：

- **`lua_State` 尾部追加 `void *exdata` 与 `void *exdata2`**（64 位 `sizeof` 由 96 B 增至 112 B）：`lua-nginx-module` 将每请求 `ngx_http_request_t*` 直接挂在协程的 `exdata` 上，`lua-resty-core` 借 `thread.exdata()` 以可 JIT 内联的单条加载指令取回请求指针，彻底省去查全局 Registry 的开销。
- **`global_State` 尾部追加 `MRef saved_jit_base`**（744 B → 752 B）：在 `lj_err_throw` 异常展开期间保留 `jit_base`，支撑 OpenResty XRay 与 SystemTap 跨 JIT 帧回溯。

---

## 3. LJ_DUALNUM 双模数值表示与 32 位整数算术路径

Lua 5.1 对外仅暴露单一数值类型 `number`，但不同 CPU 架构的整型/浮点寄存器跨域代价悬殊，由此衍生出 `LJ_DUALNUM` 内部双模数值机制。

### 3.1 `LJ_ARCH_NUMMODE` 架构矩阵：x86-64 单数模与 ARM64 双数模

`src/lj_arch.h:43-47, 575-586` 按目标架构预设数值模式策略并派生 `LJ_DUALNUM` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)：

| 架构 | `LJ_ARCH_NUMMODE` | 默认 `LJ_DUALNUM` | 编译覆写 | 微架构动因 |
|---|---|---|---|---|
| x86 / x86-64 | `LJ_NUMMODE_SINGLE_DUAL` | 0（单数模） | 可设 `LUAJIT_NUMMODE=2` | SSE2 标量浮点极快，解释器免分支；热点循环由 JIT 窄化 `int32` |
| ARM64 (AArch64) | `LJ_NUMMODE_DUAL` | 1（双数模） | 禁止设为 1 | 通用与 FP/SIMD 寄存器组分离，解释器直接跑整型省 `scvtf`/`fcvtzs` 延迟 |
| ARM32 / MIPS | `LJ_NUMMODE_DUAL` | 1（双数模） | 禁止设为 1 | 软浮点或弱 FPU 平台双精度模拟成本高 |
| PowerPC（硬浮点） | `LJ_NUMMODE_DUAL_SINGLE` | 1（双数模） | 可设 `=1` | PPC 整型/浮点跨域需经内存栈中转 |
| s390x（OpenResty） | `LJ_NUMMODE_DUAL` | 1（双数模） | 禁止设为 1 | 无 JIT 后端，解释器双数模提速明显 |

把 OpenResty 网关从 x86-64 迁往 AWS Graviton 或 Apple Silicon（ARM64）时，即便 Lua 业务代码与 LuaJIT 版本不变，底层整型的 `TValue` 编码也会静默从 IEEE 754 `double` 切为 `LJ_DUALNUM=1` 整型态。

### 3.2 `setintV` 一石二鸟写入与汇编级浮点转整型

在 `LJ_DUALNUM=1` 下，落在 `[-2,147,483,648, 2,147,483,647]` 的 32 位整数通过 `src/lj_obj.h:874, 953-960` 写入 `TValue` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* LuaJIT/src/lj_obj.h:874, 953-960 */
#if LJ_GC64
#define setitype(o, i)  ((o)->it = ((i) << 15))
#else
#define setitype(o, i)  ((o)->it = (i))
#endif

static LJ_AINLINE void setintV(TValue *o, int32_t i) {
#if LJ_DUALNUM
  o->i = (uint32_t)i; setitype(o, LJ_TISNUM);
#else
  o->n = (lua_Number)i;
#endif
}
```

在 `LJ_GC64=1` 下，`LJ_TISNUM << 15` 等于 `0xfff90000`。写入高 32 位 `o->it` 时，一举填好高 17 位标签（`0xfff8` + 4 位 `~13u`）并把中间 15 位（bits 46..32）全部清零，低 32 位 `o->i` 写入补码整数，两条 32 位存储即构造出无脏位的 `0xfff90000_XXXXXXXX`。

当 `double` 需要逆向检验能否无损转为 `int32_t`（如数组下标或 `for` 边界）时，为规避 C 标准浮点强转越界的未定义行为，`src/lj_obj.h:1012-1039` 将精确转换全部交给汇编例程 `lj_vm_num2int_check(double x)`：成功（含 `-0.0` → 0）返回零扩展的非负 64 位整数，失败（小数/越界/NaN/±Inf）返回 `0x8000000080000000LL` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。由于失败哨兵低 32 位是 $`2^{31}`$ 而 `LJ_MAX_ASIZE = (1 << 27) + 1`，数组下标检查 `(uint32_t)i64 < t->asize` 一条无符号比较同时确认精确整数与下标合法。等值比较 `lj_obj_equal`（`src/lj_obj.c:23-34`）与表写入 `lj_tab_set`（`src/lj_tab.c:542-551`）则通过 `tvisnumber` 升浮点和 `lj_num2int_check` 归约，保证整型 1 与浮点 1.0 语义完全等价、命中同一表槽。

### 3.3 `tvisnum`、`tvisint`、`tvisnumber` 与 `tvisnan` 四宏陷阱

`src/lj_obj.h:805-815` 的四个宏名称极近，语义却差之千里 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* LuaJIT/src/lj_obj.h:805-815 */
#define tvisnumber(o)   (itype(o) <= LJ_TISNUM)              /* 任意数值（int 或 double） */
#define tvisint(o)      (LJ_DUALNUM && itype(o) == LJ_TISNUM)/* 仅 DUALNUM 整型 */
#define tvisnum(o)      (itype(o) < LJ_TISNUM)               /* 仅 IEEE 754 double，不含 int */
#define tvisnan(o)      ((o)->n != (o)->n)                   /* 裸按 double 比较，不查 itype */
```

在 x86-64（`LJ_DUALNUM=0`）上，`tvisint` 恒假，所有数值都是 `double`，对数值槽裸调 `tvisnan(o)` 恰好不会出错；但到了 ARM64（`LJ_DUALNUM=1`），整型 1 的 64 位位模式是 `0xfff9000000000001`——按 IEEE 754 `double` 解释它恰是一个静默 NaN，`tvisnan(o)` 恒返回真（`calc/01.py` 已用 `struct.unpack` 验证）。凡测试未知 `TValue` 是否为 NaN，都需写成 `tvisnum(o) && tvisnan(o)`；而 `tvismzero(o)`（`src/lj_obj.h:822`）直接比对完整位模式 `0x8000000000000000`，不会误判整型。

![DUALNUM数值判定：缺tvisnum将误伤整数](assets/01-tvalue-nan-tagging-gc64/fig-05.svg)

### 3.4 53 位精确整数上限与 FFI 64 位整型封箱边界

`LJ_DUALNUM` 仅加速 32 位整型，Lua 原生 `number` 的精确整数上限仍是 IEEE 754 `double` 的 $`\pm 2^{53} = \pm 9{,}007{,}199{,}254{,}740{,}992`$。超过该范围的雪花 ID、纳秒时钟或 64 位掩码无法装进 47 位 NaN 载荷，LuaJIT 统一交由 FFI `GCcdata`（`1LL`/`1ULL`）在堆上封箱：GC64 下单值占 `sizeof(GCcdata) + 8 = 24 B`（非 GC64 为 16 B），解释器路径会产生堆分配，热点循环则依赖 Trace JIT 分配下沉消箱到 64 位通用寄存器。

---

## 4. GC64 突破低 2 GiB 墙与 47 位指针、Lightuserdata 分段演进

### 4.1 非 GC64 x86-64 为何被锁死在低 2 GiB（甚至 1 GiB）

在 2019 年底上游默认切向 GC64 前，x86-64 默认采用「32-on-64」非 GC64 构建。`src/lj_def.h:49-53, 107-110` 不仅把 `GCRef` 限制为 32 位，还因 x86-64 汇编解释器与 JIT 后端大量使用 32 位带符号位移（disp32），进一步把合法指针收紧到低 31 位（`checkptr31`，即 $`2^{31}\text{ B} = 2\text{ GiB}`$，`LJ_MAX_MEM32 = 0x7fffff00`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)。

由于系统 `malloc`/`mmap` 在 64 位 Linux 上默认返回靠近 128 TiB 顶部的高址页，非 GC64 x86-64 衍生出两条硬约束：

1. **禁止自定义分配器**：`src/lib_aux.c:391-398` 直接拦截 `lua_newstate(f, ud)` 并返回 `NULL`，强制改走 `luaL_newstate()` 内置分配器 `lj_alloc.c` [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_aux.c)。
2. **`MAP_32BIT` 仅 1 GiB，靠 `mmap_probe` 凑满 2 GiB**：Linux `MAP_32BIT` 默认仅覆盖约 1 GiB；2016 年 `lj_alloc.c:233-310` 加入 `mmap_probe` 兜底，最多重试 30 次（已有 `hint` 时前 5 次失败按 16 MiB 线性步进，第 6 次失败清空 `hint` 做一次无提示 ASLR 探测，其余轮次改用 `lj_prng_u64` 随机探测）[[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c)。

然而低 31 位空间由全进程共享，Nginx `shdict`、`sbrk` 堆与 C 模块碎片化挤占后，即便物理内存充裕也会提前触发 `not enough memory` [[19]](https://blog.openresty.com/en/luajit-gc64-mode/)。

### 4.2 GC64 架构改造全链路：47 位指针、`LJ_FR2` 双槽帧与 5% 性能税

`LJ_GC64` 将 `LJ_ALLOC_MBITS` 从 31 提至 47，托管堆寻址上限从 2 GiB 跃升至 $`2^{47}\text{ B} = 128\text{ TiB}`$（放大 65,536 倍）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c)。2019 年 5 月发布的 OpenResty 1.15.8.1（同年 1 月官方博客预告）率先在 x86-64 上默认开启 GC64，同年 12 月上游提交 `bd00094c` 正式切为默认（macOS 上在 `lj_arch.h:218-219` 明确以 `#error` 禁止关闭）[[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h) [[16]](https://luajit.org/install.html) [[21]](https://github.com/LuaJIT/LuaJIT/commit/bd00094c3b50e193fb32aad79b7ea8ea6b78ed25)。伴随扩容的三项深层改造如下：

- **双槽栈帧 `LJ_FR2=1` 与字节码不兼容**：非 GC64 下函数调用帧头仅占 1 槽（8 B，低 32 位 `func` + 高 32 位 `PC/ftsz`）；GC64 下 `func` 与 `PC` 皆为 64 位，迫使 `LJ_FR2=1` 将帧头扩为 2 槽（16 B，`base-2` 存带标签函数、`base-1` 存 64 位 `PC/delta/ft`），延续帧由 2 槽扩至 4 槽（32 B），`LJ_STACK_EXTRA` 从 5 槽（40 B）增至 8 槽（64 B）[[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h)。因字节码槽位编码依赖帧头宽度，`LJ_GC64` 与 32 位/非 GC64 的预编译字节码互不兼容 [[17]](https://luajit.org/extensions.html)。
- **指针解包的架构指令差异与约 5% 性能税**：非 GC64 读取 32 位指针在 x86-64 上硬件自动零扩展，零额外指令；GC64 每次解引用前都需剥离高 17 位标签。因 x86-64 `and` 不支持 64 位立即数，`vm_x64.dasc:259` 的 `cleartp` 需两条串行移位（`shl reg, 17; shr reg, 17`）[[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)，而 ARM64 `vm_arm64.dasc:1079` 可用单条 `and reg, reg, #LJ_GCVMASK` 完成 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)。Mike Pall 在 `LuaJIT#924` 中给出的一手评估为：GC64 标签值相比非 GC64 整体约有 5% 性能代价 [[18]](https://github.com/LuaJIT/LuaJIT/issues/924)。
- **ARM64 48 位 VA 下的 `mremap` 越界守卫**：Linux ARM64 默认 48 位用户态 VA（256 TiB）比 47 位宽出 1 位。2021 年 3 月 `LuaJIT#671` 中，Neovim/LuaRocks 加载约 1 MiB 清单触发 `mremap(..., MREMAP_MAYMOVE)`，内核忽略地址提示将扩容块迁至 `0xffffb7a0b010`（超 47 位），在调试构建中触发 `lj_gc.c:877` `checkptrGC` 断言失败、在发布构建中将因 `LJ_GCVMASK` 截断而段错误 [[27]](https://github.com/LuaJIT/LuaJIT/issues/671)。上游随后在 `src/lj_alloc.c:368-372` 将 ARM64 的 `CALL_MREMAP_MV` 锁死为 `CALL_MREMAP_NOMOVE`（无法原地扩充时改走 `mmap_probe` + `memcpy` + `munmap`），守住 47 位不变量 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c)。

![47位地址守卫时序：探测兜底与ARM64越界拦截](assets/01-tvalue-nan-tagging-gc64/fig-06.svg)

### 4.3 Lightuserdata 47 位困境与 8+39 位分段映射 `lj_lightud_intern`

LuaJIT 能靠 `lj_alloc` 把自有 `GCobj` 圈在低 47 位内，但 `lightuserdata` 承接的是宿主 C 栈、静态变量或内核映射的外部指针，无法限制其高位。2020 年 9 月前，任何超出 47 位的外部指针经 `lua_pushlightuserdata` 进入都会直接抛出 `LJ_ERR_BADLU`（`bad light userdata pointer`）。

提交 `e9af1abe`（2020-09）在不扩大 `TValue`、不引入 GC 分配的前提下，通过 `lj_lightud_intern`（`src/lj_udata.c:36-61`）实现了全 64 位分段 Lightuserdata [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c) [[26]](https://github.com/LuaJIT/LuaJIT/commit/e9af1abec542e6f9851ff2368e7f196b6382a44c)：

```c
/* LuaJIT/src/lj_udata.c:37-60 (核心片段) */
void *lj_lightud_intern(lua_State *L, void *p) {
  global_State *g = G(L);
  uint64_t u = (uint64_t)p;
  uint32_t up = lightudup(u);   /* 高 25 位 bits[63:39] 左移 7 位入 uint32_t */
  uint32_t *segmap = mref(g->gc.lightudseg, uint32_t);
  MSize segnum = g->gc.lightudnum;
  if (segmap) {
    for (MSize seg = 0; seg <= segnum; seg++)
      if (segmap[seg] == up)
        return (void *)(((uint64_t)seg << LJ_LIGHTUD_BITS_LO) | lightudlo(u));
    segnum++;
    if (segnum >= (1 << LJ_LIGHTUD_BITS_SEG)-1) lj_err_msg(L, LJ_ERR_BADLU);
  }
  if (!((segnum-1) & segnum) && segnum != 1) {
    lj_mem_reallocvec(L, segmap, segnum, segnum ? 2*segnum : 2u, uint32_t);
    setmref(g->gc.lightudseg, segmap);
  }
  g->gc.lightudnum = segnum;
  segmap[segnum] = up;
  return (void *)(((uint64_t)segnum << LJ_LIGHTUD_BITS_LO) | lightudlo(u));
}
```

位切分核算如下（`calc/01.py` 逐位验算）：

- **8 位段号 + 39 位偏移**：`LJ_LIGHTUD_BITS_SEG = 8`，`LJ_LIGHTUD_BITS_LO = 39`，单段覆盖 $`2^{39}\text{ B} = 512\text{ GiB}`$。常规进程的栈、静态段与堆区往往只占 2–5 个 512 GiB 段，线性扫描 `segmap` 几乎全命中单条 L1 缓存行。
- **保留第 255 段防撞 `LJ_KEYINDEX`**：表遍历 `ITERN` 借 `LJ_KEYINDEX = 0xfffe7fffu`（`src/lj_obj.h:288`）充当整数迭代哨兵，其段号位 `(0xfffe7fff00000000ULL >> 39) & 0xff` 恰为 255；因此 `lj_udata.c:51` 保留 `seg = 255`（`lightudV` 遇之返回 `NULL`），上限为 255 段（0..254），稀疏跨度 $`255 \times 512\text{ GiB} = 130{,}560\text{ GiB} = 127.5\text{ TiB}`$（覆盖 64 位空间 $`2^{25} = 33{,}554{,}432`$ 个候选段中的任意 255 个），满载 `segmap` 仅 1,024 B。
- **无损还原**：`lightudV`（`src/lj_obj.h:848-857`）按 `((uint64_t)segmap[seg] << 32) | lightudlo(u)` 恢复完整 64 位地址。以 ARM64 地址 `0x0000_ffff_b7a0_b010` 为例，`segmap[0] = 0x0000ff80`，`TValue = 0xfffe_007f_b7a0_b010`，查表左移 32 位后按位或低 39 位 `0x7fb7a0b010` 精确还原原址。

![Lightuserdata分段：8位段号配39位偏移](assets/01-tvalue-nan-tagging-gc64/fig-07.svg)

需要留意：`segmap` 仅随 `lua_close` 释放（`src/lj_state.c:230-233`），运行期内只增不减。若 C 扩展误用 `lua_pushlightuserdata` 传递伪随机 64 位整数或句柄而非真实内存地址，打穿 255 个段槽后该 VM 将永久抛出 `LJ_ERR_BADLU`。

### 4.4 47 位指针与现代操作系统虚拟地址扩展的博弈

面对 Intel/AMD 五级页表 LA57（56 位用户态 VA，64 PiB）与 ARMv8.2 LVA（52 位用户态 VA，4 PiB），Linux 内核为保护指针标记与 NaN 装箱类运行时设置了显式兼容护栏：

- **x86-64 LA57**：内核文档明确说明，为避免破坏利用指针高位存标签的 JIT 引擎，常规 `mmap()` 默认仍只返回低 47 位（128 TiB）地址，仅当应用显式传出高于 47 位的 `hint` 时才分配高位区间 [[29]](https://docs.kernel.org/arch/x86/x86_64/5level-paging.html)。
- **ARM64 52 位 LVA**：内核默认将常规 `mmap()` 控制在 48 位内 [[30]](https://docs.kernel.org/arch/arm64/memory.html)，LuaJIT 再借 `mmap_probe` 与 `CALL_MREMAP_NOMOVE` 把自有托管堆锁在低 47 位，同时由分段 Lightuserdata 与 FFI 64 位 `cdata` 指针无损承接所有外部高位指针。

![64位VA分区圈选：GC64驻留低47位128TiB](assets/01-tvalue-nan-tagging-gc64/fig-08.svg)

---

## 5. 典型故障与公开事故：低 2 GiB 枯竭、ARM64 48 位指针截断与 DUALNUM 误判

以下三起公开事故均出自一手社区 Issue、官方博客与开源仓库，分别击中非 GC64 31 位指针、GC64 47 位载荷与 `LJ_DUALNUM` 整型标签三条机制主线；最后一节给出按源码机制构造的复合示意算例。

![三类TValue线上事故对照：从2GiB墙到整数误判](assets/01-tvalue-nan-tagging-gc64/fig-09.svg)

### 5.1 【公开事故】OpenResty 与 Cloudflare 生产网关非 GC64 低 2 GiB 内存枯竭（2014–2019）

- **事发背景与现象**：2019 年前，采用默认非 GC64 x86-64 构建的 OpenResty 网关与 Cloudflare 边缘服务频繁在宿主机仍有数十 GiB 空闲内存时，遭遇 Worker 进程报 `PANIC: unprotected error in call to Lua API (not enough memory)`（退出码 134）。章亦春在 2019 年 1 月 OpenResty 官方博客中用 `grow.lua` 复现：非 GC64 下托管堆涨至约 2,057,316 KB 即崩溃，且在 FreeBSD 或启用 `ngx_http_slice_module` 时因共享内存抢占低址，崩溃阈值远低于 2 GiB [[19]](https://blog.openresty.com/en/luajit-gc64-mode/)。更早的 2014 年，Cloudflare 在 `cloudflare/luajit-mm` 中记录 Linux/x86-64 下 LuaJIT 受 `MAP_32BIT` 制约实际可用内存不足 1 GiB [[20]](https://github.com/cloudflare/luajit-mm)；2019 年 10 月 macOS 10.15 Catalina 调整虚拟内存布局后，Homebrew 非 GC64 LuaJIT 2.0.5 甚至启动即报 `cannot create state: not enough memory`（`LuaJIT#521`）[[22]](https://github.com/LuaJIT/LuaJIT/issues/521)。
- **根因链条**：非 GC64 x86-64 的 31 位指针校验（`checkptr31`）与 `MAP_32BIT` 1 GiB 窗口叠加，且低 2 GiB 限制按进程共享——同一 Worker 内若同时运行 `ngx_http_lua_module` 与 `ngx_stream_lua_module`，以及 Nginx `shdict` 与 C `sbrk` 堆，均争夺同一段 2 GiB 低地址空间 [[19]](https://blog.openresty.com/en/luajit-gc64-mode/)。
- **处置与演进**：Cloudflare 曾用 `cloudflare/luajit-mm` 预占 `sbrk(0)` 至 2 GiB 自建伙伴分配器应急 [[20]](https://github.com/cloudflare/luajit-mm)；2016 年上游合入 `mmap_probe` 补满 2 GiB；2019 年 5 月发布的 OpenResty 1.15.8.1 与 2019 年 12 月上游提交 `bd00094c` 相继将 x86-64 默认切换至 `LJ_GC64=1`，托管堆上限跃升至 128 TiB [[21]](https://github.com/LuaJIT/LuaJIT/commit/bd00094c3b50e193fb32aad79b7ea8ea6b78ed25)。
- **反例与警示**：撤除 2 GiB 硬天花板后，存在内存泄漏的脚本不再以单请求 Lua OOM 暴露，而是持续推高 RSS 直至触发宿主机 Linux OOM Killer，因此启用 GC64 后需同步配置 `collectgarbage("count")` 监控告警与容器 `memory.max` 限额。

### 5.2 【公开事故】Kubernetes `ingress-nginx` 与 OpenResty 在 ARM64 48 位 VA 下的 `bad light userdata pointer` 崩溃（2017–2020）

- **事发背景与现象**：ARM64 服务器普及初期，OpenResty 与下游云原生网关在 48 位 VA 的 AArch64 内核上集中出现启动崩溃。`openresty/lua-nginx-module#1152`（2017 年起）记录用户在 Scaleway ARMv8 主机加载 `cjson.safe` 等模块失败 [[24]](https://github.com/openresty/lua-nginx-module/issues/1152)；2018 年 7 月 Kubernetes `ingress-nginx` ARM64 镜像 0.17.1 在 Linux 4.17.2 aarch64 上启动即报 `unprotected error in call to Lua API (bad light userdata pointer)` 导致控制器宕机（`kubernetes/ingress-nginx#2802`）[[25]](https://github.com/kubernetes/ingress-nginx/issues/2802)；同期 Tarantool、Neovim 与 Kong 均因同一错误延迟了 ARM64 支持。
- **根因链条**：早期 `LuaJIT#49` 已暴露 48 位 VA 的 ARM64 内核会为栈、静态数据段与 `.so` 分配第 47 位为 1 的地址（如 `0x0000_ffff_xxxx_xxxx`）[[23]](https://github.com/LuaJIT/LuaJIT/issues/49)。虽然 `lj_alloc` 将 LuaJIT 自有对象压回了低 47 位，但 `lua-nginx-module` 与 C 模块频繁经 `lua_pushlightuserdata` 传递静态 Registry 键与 `ngx_cycle_t*` 原生指针，撞上旧版 47 位直存校验即抛 `LJ_ERR_BADLU`。
- **处置与演进**：OpenResty 过渡期曾对仅作键用的静态地址做 47 位掩码截断，并将真实结构体指针迁往 FFI `cdata` [[24]](https://github.com/openresty/lua-nginx-module/issues/1152)；2020 年 9 月上游提交 `e9af1abe` 引入 8+39 位分段表 `lj_lightud_intern`，在不改 `TValue` 尺寸与下游 C 代码的前提下全面消除了 ARM64 48/52 位 VA 的 Lightuserdata 崩溃 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c) [[26]](https://github.com/LuaJIT/LuaJIT/commit/e9af1abec542e6f9851ff2368e7f196b6382a44c)。
- **工程启示**：存量容器镜像向 ARM64 迁移前，核验二进制是否包含 `lj_lightud_intern` 符号或升级至 2021 年后 `openresty/luajit2` 版本，是避免启动即崩溃的首要门禁。

### 5.3 【公开事故】LuaJIT v2.1 在 ARM64 `LJ_DUALNUM` 平台因 `tvisnan()` 误判整数标签致全量 `for` 循环 JIT 失效（2026）

- **事发背景与现象**：2026 年 2 月 11 日，LuaJIT 上游合入提交 `54cce2e1` 以阻止录制步长为 `-0.0` 或含 NaN 控制变量的数值 `for` 循环。5 天后的 2 月 16 日，用户在 Apple Silicon（macOS ARM64）运行最基础的 `for i=1,1e6 do s=s+i end` 时发现严重性能退化，`luajit -jv` 刷屏输出 `[TRACE --- (command line):1 -- guard would always fail]`，全部整数 `for` 循环 Trace 录制中止，JIT 在 ARM64 与 ARM32 等 `LJ_DUALNUM` 平台上整体瘫痪（`LuaJIT#1438`）[[28]](https://github.com/LuaJIT/LuaJIT/issues/1438)。
- **根因链条**：提交 `54cce2e1` 在 `src/lj_record.c` 的 `rec_for()` 顶部直接调用 `tvisnan(&tv[FORL_IDX])` 等检查。x86-64（`LJ_DUALNUM=0`）下循环控制变量全是 `double`（1.0、1000000.0），测试全绿；而 ARM64（`LJ_DUALNUM=1`）下控制变量以 32 位整型存入 `TValue`（如整型 1 编码为 `0xfff9000000000001`），`tvisnan` 未先校验 `tvisnum` 直接按 `double` 自比较，硬件把整型标签位模式判定为 NaN，致使每一轮循环都在入口被 `LJ_TRERR_GFAIL` 踢回解释器 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) [[28]](https://github.com/LuaJIT/LuaJIT/issues/1438)。
- **处置与验证**：报告提交不足 7 小时，Mike Pall 合入修复提交 `1c3b5a4d`，为三处 `tvisnan(...)` 补齐前置 `tvisnum(...) &&` 守卫（`tvismzero` 直接比对精确 `u64` 位模式，不会误判整型）；演进至本书基线 `b82d612fe6`（`src/lj_record.c:531-535`）时，步长检查已进一步合并为 `tvisnum` 下的 `tvisnan || tviszero` 与整型零步长守卫。该回归表明，任何接触底层 `TValue` 浮点视图的补丁与 CI 流水线都应同时覆盖 `LJ_DUALNUM=0` 与 `LJ_DUALNUM=1` 双架构。

### 5.4 【示意】FFI 非规范 NaN 注入与 255 段 Lightuserdata 耗尽的复合排障算例

以下为按机制构造的示意场景，数字为算例，不涉及任何真实公司或线上服务。

设想某边缘代理基于 LuaJIT 2.1（`LJ_GC64=1`）运行两类插件：插件 A 用 FFI 将上游遥测报文直接强转为 `struct { double latency; double score; }*` 读取指标；插件 B 为把 64 位随机 `trace_id` 零分配塞进 Lua 表键，调用旧 C 模块的 `lua_pushlightuserdata(L, (void *)(uintptr_t)trace_id)`。压测暴露两类故障：

- **场景一（FFI 非规范 NaN 伪造表指针）**：异常报文在 `latency` 位置带入未初始化脏字节 `0xfffa0000deadbeef`。FFI 读取 `double` 走 `lj_cconv_tv_ct`（`src/lj_cconv.c:396-399`），线上未开 `LUA_USE_ASSERT` 且该路径不做 `setnanV` 清洗 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c)。按 `calc/01.py` 解码：有符号右移 47 位得 `itype = 0xfffffff4 = ~11u = LJ_TTAB`，低 47 位为伪造指针 `0x0000deadbeef`——`type(v)` 误报为 `table`，且下一次 GC 扫描该栈槽解引用 `gch.marked` 时直接 `SIGSEGV`。修复方式是在 C/FFI 边界对读入 `double` 做 `if (x != x) x = NAN;` 归位为 `0xfff8000000000000`（`itype = 0xfffffff0 < LJ_TISNUM`）。
- **场景二（随机 64 位整型打穿 255 段上限）**：插件 B 依次推入落在不同 512 GiB 段的伪造指针 $`p_k = k \times 2^{39} + \text{0x1000}`$（$`k = 0..255`$）。前 255 次调用将 `g->gc.lightudseg` 扩至 1,024 B、`lightudnum` 升至 254；第 256 次（$`k = 255`$，地址 `0x00007f8000001000`）使 `segnum` 达 255，触发 `src/lj_udata.c:51` 的 `LJ_ERR_BADLU` [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c)。因 `segmap` 永不收缩，该 Worker 自此永久无法注册任何新段 C 指针。修复方式是将非指针标量改用 FFI `uint64_t` `cdata` 或十六进制字符串，真实 C 指针则集中在少数内存池段内分配。

---

## 6. 生产排障与内存治理 Runbook（12 条可核验清单）

- [ ] **核查 `LJ_GC64` 开关**：执行 `luajit -e 'print(require("ffi").abi("gc64"))'`（OpenResty 用 `resty`），确认输出 `true`；若为 `false`，单 Worker 仍受低 2 GiB 墙限制。
- [ ] **建立 x86-64 与 ARM64 双架构 CI**：x86-64 默认 `LJ_DUALNUM=0` 而 ARM64 强制 `LJ_DUALNUM=1`；升级 LuaJIT 或改 C 扩展后在 ARM64 跑 `luajit -jv` 排查 `guard would always fail`。
- [ ] **按 `LJ_GC64` 隔离 `.ljbc` 产物**：`luajit -b` 预编译字节码受 `LJ_FR2` 帧宽影响，需分别构建并校验 GC64 与非 GC64/32 位产物。
- [ ] **核验 ARM64 分段 Lightuserdata 与 `mremap` 补丁**：用 `nm -D` 确认含 `lj_lightud_intern` 且 `openresty/luajit2` 不早于 2021-04（含 `e9af1abe` 与 `67dbec82`），规避 48 位 VA 崩溃。
- [ ] **为 GC64 Worker 配齐软硬内存护栏**：采集每 Worker `collectgarbage("count")` 与 RSS，配置容器 `memory.max` 与慢泄漏重启，防宿主机 OOM Killer。
- [ ] **排查遗留非 GC64 `not enough memory` 先查 `/proc/<pid>/maps`**：若托管堆远低于 2 GiB 却报错，检查低 2 GiB 区间是否被 `shdict`、`sbrk` 堆或动态库碎片占满。
- [ ] **审计 `lua_pushlightuserdata` 杜绝整型强转**：检索所有 C 扩展，确认入参为真实 C 地址而非哈希或 ID，防打穿 255 段上限致永久 `LJ_ERR_BADLU`。
- [ ] **为 FFI 读取外部 `double` 加装 NaN 清洗**：对网络包、共享内存或 C 结构体 `double` 统一 `calloc` 清零或在 C 边界归一非规范 NaN，防 `lj_cconv_tv_ct` 标签碰撞。
- [ ] **预发压测开启 `LUA_USE_ASSERT` 与 `LUA_USE_APICHECK`**：在 CI 临时编译双断言，提前拦截 `checkptrGC` 越界、`checklivetv` 错配与 FFI 非规范 NaN。
- [ ] **小表/小 `cdata` 密集负载迁 GC64 前做体积预算**：结合 `GCtab`（32→64 B）与 `Node`（24 B 不变）系数估算增量（常规约 +15%，极端空表可达 +50%+）。
- [ ] **超 $`2^{53}`$ 整型 ID 避开原生 `number`**：雪花 ID、64 位位图与纳秒时间戳在解析层即存 `GCstr` 或 FFI `uint64_t` `cdata`，防双精度截断。
- [ ] **避免加载不可信预编译字节码**：在 `load()` / `loadstring()` 显式传 `"t"` 文本模式，阻断 `bcread_ktabk` 注入非规范 NaN 或畸形指令。

---

## 延伸阅读

- **本书后续篇目**：[LJT-02｜GCstr 字符串驻留、哈希抗碰撞（SipHash）与 string.buffer 零拷贝](./02-gcstr-interning-hash-buffer.md)、[LJT-03｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)、[LJT-13｜增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动](./13-incremental-tricolor-gc-barriers.md)、[LJT-14｜lj_alloc（dlmalloc 变体）、低 2 GiB mmap 约束与 GC64 内存治理](./14-lj-alloc-mmap-memory-arena.md)。
- **兄弟长卷**：[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)（CPython 3.15 对象模型）、[《Erlang 源码长卷》](https://zyaochen.github.io/erlang-source-scroll/)（BEAM 低位标记 `Eterm`）、[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)（HotSpot CompressedOops）、[《Nginx 运维与开发实战》](https://zyaochen.github.io/nginx-devops/)（Worker 进程与 slab 内存）。

---

## 参考文献

[1] Mike Pall. LuaJIT 2.1 `src/lj_obj.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[2] Mike Pall. LuaJIT 2.1 `src/lj_arch.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)

[3] Mike Pall. LuaJIT 2.1 `src/lj_def.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[4] Mike Pall. LuaJIT 2.1 `src/lj_gc.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)

[5] Mike Pall. LuaJIT 2.1 `src/lj_udata.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c)

[6] Mike Pall. LuaJIT 2.1 `src/lj_alloc.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c)

[7] Mike Pall. LuaJIT 2.1 `src/lj_api.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)

[8] Mike Pall. LuaJIT 2.1 `src/lj_cconv.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c)

[9] Mike Pall. LuaJIT 2.1 `src/lj_serialize.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c)

[10] Mike Pall. LuaJIT 2.1 `src/lj_frame.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h)

[11] Mike Pall. LuaJIT 2.1 `src/lib_aux.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_aux.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_aux.c)

[12] Mike Pall. LuaJIT 2.1 `src/vm_x64.dasc` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)

[13] Mike Pall. LuaJIT 2.1 `src/vm_arm64.dasc` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)

[14] OpenResty. `openresty/luajit2` (`v2.1-20261117`) `src/lj_obj.h` (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h)

[15] Roberto Ierusalimschy et al. Lua 5.1.5 `lobject.h` (2012) [https://www.lua.org/source/5.1/lobject.h.html](https://www.lua.org/source/5.1/lobject.h.html)

[16] Mike Pall. LuaJIT Installation & GC64 Build Options (2026) [https://luajit.org/install.html](https://luajit.org/install.html)

[17] Mike Pall. LuaJIT Extensions & GC64 Bytecode Format (2026) [https://luajit.org/extensions.html](https://luajit.org/extensions.html)

[18] Mike Pall. `LuaJIT/LuaJIT#924`: LuaJIT NaN tagging - retrospect (2022) [https://github.com/LuaJIT/LuaJIT/issues/924](https://github.com/LuaJIT/LuaJIT/issues/924)

[19] Yichun Zhang. LuaJIT GC64 Mode: Removing the 2GB Memory Limit (2019) [https://blog.openresty.com/en/luajit-gc64-mode/](https://blog.openresty.com/en/luajit-gc64-mode/)

[20] Cloudflare. `cloudflare/luajit-mm`: Lower 2G Memory Allocator on AMD64 Linux (2014) [https://github.com/cloudflare/luajit-mm](https://github.com/cloudflare/luajit-mm)

[21] Mike Pall. `LuaJIT/LuaJIT@bd00094c`: x64: Enable LJ_GC64 mode by default (2019) [https://github.com/LuaJIT/LuaJIT/commit/bd00094c3b50e193fb32aad79b7ea8ea6b78ed25](https://github.com/LuaJIT/LuaJIT/commit/bd00094c3b50e193fb32aad79b7ea8ea6b78ed25)

[22] F.-X. Coudert & Mike Pall. `LuaJIT/LuaJIT#521`: macOS Catalina not enough memory (2019) [https://github.com/LuaJIT/LuaJIT/issues/521](https://github.com/LuaJIT/LuaJIT/issues/521)

[23] LuaJIT Community. `LuaJIT/LuaJIT#49`: 47 bit address space restriction on ARM64 (2015) [https://github.com/LuaJIT/LuaJIT/issues/49](https://github.com/LuaJIT/LuaJIT/issues/49)

[24] Yichun Zhang et al. `openresty/lua-nginx-module#1152`: Lightuserdata on ARM64 (2017) [https://github.com/openresty/lua-nginx-module/issues/1152](https://github.com/openresty/lua-nginx-module/issues/1152)

[25] Kubernetes Ingress NGINX. `kubernetes/ingress-nginx#2802`: arm64 bad light userdata pointer (2018) [https://github.com/kubernetes/ingress-nginx/issues/2802](https://github.com/kubernetes/ingress-nginx/issues/2802)

[26] Mike Pall. `LuaJIT/LuaJIT@e9af1abe`: Add support for full-range 64 bit lightuserdata (2020) [https://github.com/LuaJIT/LuaJIT/commit/e9af1abec542e6f9851ff2368e7f196b6382a44c](https://github.com/LuaJIT/LuaJIT/commit/e9af1abec542e6f9851ff2368e7f196b6382a44c)

[27] Raymond W. Ko & Mike Pall. `LuaJIT/LuaJIT#671`: Linux/ARM64 memory reallocation failure (2021) [https://github.com/LuaJIT/LuaJIT/issues/671](https://github.com/LuaJIT/LuaJIT/issues/671)

[28] Nicholas Davies & Mike Pall. `LuaJIT/LuaJIT#1438`: `tvisnan()` false positive on DUALNUM integer TValues (2026) [https://github.com/LuaJIT/LuaJIT/issues/1438](https://github.com/LuaJIT/LuaJIT/issues/1438)

[29] Linux Kernel Documentation. 5-level paging on x86_64 (LA57) (2026) [https://docs.kernel.org/arch/x86/x86_64/5level-paging.html](https://docs.kernel.org/arch/x86/x86_64/5level-paging.html)

[30] Linux Kernel Documentation. Memory Layout on AArch64 Linux (2026) [https://docs.kernel.org/arch/arm64/memory.html](https://docs.kernel.org/arch/arm64/memory.html)

---

上一篇：[LJT-00｜索引｜LuaJIT 源码长卷：地图、篇目与阅读路径](./README.md) · [目录](./README.md) · 下一篇：[LJT-02｜值表示、容器与内存布局｜GCstr 字符串驻留、哈希抗碰撞（SipHash）与 string.buffer 零拷贝](./02-gcstr-interning-hash-buffer.md)
