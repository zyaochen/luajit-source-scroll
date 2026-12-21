# LJT-15｜FFI 跨语言与 C 类型系统｜FFI C 解析器、CType 描述表、CData 布局与原生结构体直访

> 传统脚本语言触碰 C 世界总要付两笔过路费：传参跨越虚拟栈封箱拆箱，结构化记录拆成带哈希表头的独立 GC 对象。LuaJIT 2.1 在内核嵌了一套纯 C 类型子系统：手写递归下降解析器 `lj_cparse.c`、16 位 `CTypeID` 扁平描述表 `CTState->tab`、原生布局 `GCcdata`/`GCcdataVar`，以及在 Trace 编译期把结构体成员读写压成单条 `mov`、把 64 位整数临时装箱沉入寄存器的 `lj_crecord.c`。这套零拷贝契约换来逼近原生 C 的吞吐，也把内存对齐、位域边界与永不回收的全局类型表风险带进了运行时。

## 导读 · 先给结论

[LJT-07](./07-lua-c-api-stack-pcall-exceptions.md) 拆解了传统 Lua/C API 的栈帧开销，[LJT-10](./10-allocation-sinking-snapshot-exit.md) 分析了 Allocation Sinking，[LJT-14](./14-lj-alloc-mmap-memory-arena.md) 揭示了 `lj_alloc` 8 B 对齐契约。FFI 类型系统正站在三者交汇处，不依赖外部 C 编译器即让 Lua 直访原生字节并向 JIT 敞开全部类型元数据。

对照官方 LuaJIT 2.1（`b82d612fe6`）、`openresty/luajit2`（`v2.1-20261117`）与 `lua-resty-core` 源码，核心结论如下：

- **紧凑扁平的 16 位 `CType` 描述表**：`CTState->tab` 是按 `CTypeID` 索引的连续数组，LP64 GC64 下每条 24 B（非 GC64 16 B），14 种类型压进 32 位 `info`；`CTID_MAX` 硬锁 65,536 槽（封顶 1.50 MiB），启动预置 102 项，借 128 槽链式哈希与 `sib` 串联成员。
- **非校验型递归下降 C 声明解析器**：`lj_cparse.c` 省略预处理器（仅特判 `#line`、`#<数字>` 与 7 槽 `#pragma pack` 栈，遇 `#ifdef`/`#define`/`#include` 报错），经 `CPDecl.stack[100]` 与 `LJ_CTYPE_SAVE`/`RESTORE` 保障失败回滚；成功声明永久驻留全局表，名称经 `fixstring` 钉死永不回收。
- **双轨 `GCcdata` / `GCcdataVar` 原生布局**：对齐 ≤ 8 B（`CT_MEMALIGN = 3`）的定长对象仅带 16 B 头（非 GC64 8 B），`cdataptr(cd)` 零偏移直指载荷；VLA 或 > 8 B 高对齐对象走 `lj_cdata_newv`，置位 `marked |= 0x80` 并前置 8 B `GCcdataVar`。
- **64 路转换、受保护元表与弱键终结器**：`lj_cconv.h` 用魔法字 `0xf436fff5fff7f021` 派发 8×8 转换；`ffi.metatype` 写入 `cts->miscmap[-CTypeID]` 且以 `LJ_ERR_PROTMT` 锁定；`ffi.gc`/`__gc` 挂入弱键根表 `GCROOT_FFI_FIN` 经 `gc.mmudata` 延迟触发。
- **JIT 单条 `mov` 直访与 64 位整数下沉**：`recff_cdata_index` 守卫 `CTypeID` 并编译期算死偏移，经 `asm_fusexref` 融成单条访存指令；`int64_t`/`uint64_t` 生成不可变 `IR_CNEWI`，经 `fload_cdata_ptr_int64_cnew` 跨 `IR_PHI` 折叠拆箱并由 `lj_opt_sink` 标为 `RID_SINK`，热循环堆分配归零。

![FFI类型系统四阶演进：从C栈封箱到JIT单指令直访](assets/15-ffi-ctype-cdata-cparser/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | `CTState` 扁平数组、14 种 `CT_*`、32 位 `info` 位图与 128 槽哈希 | `lj_ctype.h`、`lj_ctype.c` | `fig-02`、`fig-03` |
| 第 2 章 | `lj_cparse.c` 递归下降、对齐/`#pragma pack`/VLA/位域与命名空间陷阱 | `lj_cparse.h`、`lj_cparse.c` | `fig-04`、`fig-05` |
| 第 3 章 | `GCcdata`/`GCcdataVar` 布局、64 路转换、`ffi.metatype` 与 `GCROOT_FFI_FIN` | `lj_obj.h`、`lj_cdata.c`、`lj_cconv.c`、`lj_carith.c`、`lib_ffi.c` | `fig-06`、`fig-07` |
| 第 4 章 | JIT `IR_XLOAD`/`IR_XSTORE` 单 `mov` 融合、聚合/位域展开与 `int64_t` 下沉 | `lj_crecord.c`、`lj_opt_fold.c`、`lj_opt_mem.c`、`lj_opt_sink.c`、`lj_asm_x86.h` | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起协议解码网关示意算例 | `LuaJIT#676`、`#1114`/`tarantool#9339`、`#1451` | `fig-09` |
| 第 6 章 | 12 条 FFI 声明治理、ABI 校验、终结器与 JIT 下沉 Runbook 清单 | 水位监控、对齐断言、缓冲池化与 `jit.dump` 核验 | 12 条检查项 |

---

## 1. CTState 与 CType 描述表：16 位 ID、扁平动态数组与链式哈希

不同于 `ctypes` 或 `libffi` 用堆上指针树描述 C 类型，LuaJIT 在 `src/lj_ctype.h` 与 `src/lj_ctype.c` 里把整套 C 类型系统压成一张以 16 位整数 `CTypeID` 索引的扁平数组，父子关系、字段链表与哈希链全部用 2 字节数组下标串联 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.h) [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.c) [[20]](https://luajit.org/ext_ffi.html)。

### 1.1 `CTState` 顶层状态、惰性加载与 102 条预置类型

虚拟机启动时 `global_State.ctype_state` 为空，直到首次 `require("ffi")` 或读取 `BC_KCDATA` 常量触发 `ctype_loadffi(L)`（`src/lj_ctype.h:397-404`），才调用 `lj_ctype_init(L)` 建表 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_ffi.c)。`luaopen_ffi`（`src/lib_ffi.c:840-858`）不污染 `_G`，只写入 `package.loaded["ffi"]`，并将 `ffi_meta` 挂到 `basemt_it(G(L), LJ_TCDATA)`。

`CTState` 定义于 `src/lj_ctype.h:174-183`：

```c
/* LuaJIT/src/lj_ctype.h:174-183 */
typedef struct CTState {
  CType *tab;                  /* 8 B: CType 扁平动态数组基址 */
  CTypeID top;                 /* 4 B: 当前最高 CTypeID（下一空闲槽） */
  MSize sizetab;               /* 4 B: tab 数组当前容量（槽数） */
  lua_State *L;                /* 8 B: 活跃协程指针 */
  global_State *g;             /* 8 B: 虚拟机全局状态 */
  GCtab *miscmap;              /* 8 B: -CTypeID -> 元表, callback slot -> 函数 */
  CCallback cb;                /* 168 B (上游) / 216 B (OpenResty luajit2) */
  CTypeID1 hash[CTHASH_SIZE];  /* 256 B: 128 个 16 位哈希链首锚点 */
} CTState;
```

两处细节影响生产排障：`ctype_cts(L)` 每次进入 FFI API 都会刷新 `cts->L = L;`（短命协程退出后的悬空 `cts->L` 风险见 [LJT-13](./13-incremental-tricolor-gc-barriers.md)）；对照上游与 `openresty/luajit2` 本文涉及的 11 个类型与解析核心文件（不含另因 PPC64/s390x 存在差异的 `lj_ccall.{h,c}` 与 `lj_ccallback.c`），唯一差异落在 `src/lj_ctype.h:156`——上游 `CCALL_MAX_FPR = 8` 令 LP64 下 `sizeof(CCallback) = 168` B、`sizeof(CTState) = 464` B，而 `openresty/luajit2` 为兼容 PPC64 将 `CCALL_MAX_FPR` 扩至 14，使两结构体分别为 216 B 与 512 B [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ctype.h)。

`lj_ctype_init` 按 `CTTYPETAB_MIN = 128` 分配初始数组，再从 412 B 静态压缩表 `lj_ctype_typeinfo[]`（102 项有效数据共 408 B 外加 1 项末尾 `0` 哨兵；6 位有符号尺寸 `sz` 暂存于 `info` bits 15..10，加载时算术右移解包）展开 x86-64/ARM64 上 `CTTYPEINFO_NUM = 102` 条预置项（PowerPC 多 1 条 `CTID_LINT32`）：25 条内建基型（`CTID_NONE = 0` 哨兵至 `CTID_CTYPEID = 24`，含 8..128 位整/浮点/复数/常用指针）、19 条标准 `typedef`（`size_t`/`ptrdiff_t`/`int8_t`..`uint128_t`/`intptr_t`/`ssize_t`/`va_list`）以及 58 条直接复用 `CT_KW` 槽位的 C/GCC/MSVC 关键字（省去独立词法关键字表，一次 `lj_ctype_getname` 即可分辨关键字、`typedef` 与普通标识符）。

初始化后 `cts->top = 102`，后续 `lj_mem_growvec` 按 2 的幂阶梯扩容（128 → … → 65,536，最多 9 次重分配），硬顶锁在 `CTID_MAX = 65536`，干净 VM 剩余可用槽位为 $`65{,}536 - 102 = 65{,}434`$。

### 1.2 `CType` 24 字节布局、14 种类型号与 32 位 `info` 紧凑编码

单条 `CType` 仅含 5 个字段（`src/lj_ctype.h:143-149`）：

```c
/* LuaJIT/src/lj_ctype.h:143-149 */
typedef struct CType {
  CTInfo info;      /* 4 B: 类型号 + 标志位 + 对齐指数/属性号 + 子类型 ID */
  CTSize size;      /* 4 B: 字节大小 / 字段偏移 / 常量值 / 参数个数 / 属性载荷 */
  CTypeID1 sib;     /* 2 B: 同级链（结构体字段、枚举常量、函数参数、重定向属性） */
  CTypeID1 next;    /* 2 B: 哈希冲突链下一项 CTypeID1 */
  GCRef name;       /* 8 B (GC64, 前置 4 B pad) 或 4 B (!GC64): GCstr* 名称 */
} CType;
```

LP64 GC64 下单条 `CType` 占 24 B（初始 128 槽 3.00 KiB，打满 65,536 槽封顶 1.50 MiB）；非 GC64 下消除 4 B 填充与 4 B 指针差，压缩至 16 B（单条 64 B 缓存行装 4 条，封顶 1.00 MiB）。高 4 位（bits 31..28）编入全部 14 种类型（0..8 外部类型，9..13 内部辅助节点）：

| 编号 | 枚举名 | `info` 中间位（bits 27..16） | `info` 低 16 位（`cid`） | `size` 语义 | `sib` 语义 |
|---|---|---|---|---|---|
| 0 | `CT_NUM` | `BFcvUL..` + 4 位对齐 `A` | 0 | 字节大小（1/2/4/8/16） | 0 |
| 1 | `CT_STRUCT` | `..cvU..V` + 4 位对齐 `A` | 0 | 总大小（未完成为 `0xffffffff`） | 首字段/常量 ID |
| 2 | `CT_PTR` | `..cvR...` + 4 位对齐 `A` | 目标子类型 ID | 8（`__ptr32` 为 4） | 0 |
| 3 | `CT_ARRAY` | `VCcv...V` + 4 位对齐 `A` | 元素子类型 ID | 总字节（VLA 为 `0xffffffff`） | 0 |
| 4 | `CT_VOID` | `..cv....` + 4 位对齐 `A` | 0 | `0xffffffff` | 0 |
| 5 | `CT_ENUM` | 4 位对齐 `A`（固定 2） | 底层整型 ID | 固定 4 B | 首枚举常量 ID |
| 6 | `CT_FUNC` | `....VS..` + 调用约定 `cc` | 返回值类型 ID | 固定参数个数 `nargs` | 首参数/重定向 ID |
| 7 | `CT_TYPEDEF` | 0 | 目标类型 ID | 0 | 0 |
| 8 | `CT_ATTRIB` | 8 位属性号 `CTA_*` | 被修饰子类型 ID | 修饰符掩码 / 对齐 / 偏移 | 可选下一属性 |
| 9 | `CT_FIELD` | 4 位对齐 `A` | 字段类型 ID | 字节偏移（或参数序号） | 下一成员 ID |
| 10 | `CT_BITFIELD` | `B.cvU` + `csz`(7b) + `bsz`(7b) | `pos`(7b)（与 `bsz` 合占 16 位） | 容器起始字节偏移 | 下一成员 ID |
| 11 | `CT_CONSTVAL` | `CTF_CONST` | 常量整型 ID | 32 位常量值 | 下一常量 ID |
| 12 | `CT_EXTERN` | 0 | 外部变量类型 ID | 0 | 可选 `CTA_REDIR` |
| 13 | `CT_KW` | 0 | 词法 token `CTOK_*` | 关联基型大小 | 0 |

这套紧凑编码有五项直接影响语义与边界的设计：

- **枚举编号支持无分支位判型**：源码静态断言 `((int)CT_PTR & (int)CT_ARRAY) == CT_PTR` 与 `((int)CT_STRUCT & (int)CT_ARRAY) == CT_STRUCT`，使 `ctype_ispointer(info)` 一条右移比较 `(ctype_type(info) >> 1) == (CT_PTR >> 1)` 同时覆盖指针与数组，`ctype_isvltype` 单次掩码覆盖 VLA/VLS，`ctype_hassize` 仅判 `<= CT_ENUM`。
- **互斥标志位复用**：bits 27..20 按类型号复用（如 `0x08000000u` 对数值是 `CTF_BOOL`、对数组是 `CTF_VECTOR`；`0x00800000u` 分别是 `CTF_UNSIGNED`/`CTF_REF`/`CTF_UNION`/`CTF_VARARG`），所有判定宏均先验 `CTMASK_NUM`。
- **对齐存 4 位指数**：`CTMASK_ALIGN = 15` 存 $`\log_2(\text{align})`$，解码为 `1u << ctype_align(info)`，覆盖 1 B 到 32 KiB。
- **`CT_ATTRIB` 包装链**：结构体与枚举按名义唯一，加 `const` 或 `aligned` 时串接 `CTA_QUAL`/`CTA_ALIGN`/`CTA_SUBTYPE`/`CTA_REDIR` 节点；`ctype_raw()` 沿链剥离属性，`lj_ctype_info()`（`src/lj_ctype.c:325-349`）则汇总限定符与最外层对齐。
- **位域与枚举的 32 位上限**：`CT_BITFIELD` 在低 23 位（bits 22..0，bit 23 归 `CTF_UNSIGNED`）分三字节存入 7 位 `csz`（bits 22..16）、`bsz`（bits 14..8）与 `pos`（bits 6..0），源码显式硬锁 `CTBSZ_MAX = 32` 且 `lj_cconv_tv_bf` 仅支持 1/2/4 B 容器，令 2.x 不支持 64 位位域；而 64 位枚举受限于 `CT_CONSTVAL` 与 `CPValue` 的 32 位 `size`/`i32` 字段。

![CType扁平数组与32位info字段实现紧凑无指针编码](assets/15-ffi-ctype-cdata-cparser/fig-02.svg)

### 1.3 128 槽链式哈希、永不回收的 `fixstring` 与扩容悬垂指针陷阱

`CTState` 用唯一一张 128 槽数组 `hash[128]`（256 B）承载两套索引（`src/lj_ctype.c:150-253`）：匿名派生类型经 `lj_ctype_intern` 以 `hashrot(info, size) & 127` 按 `(info, size)` 全等去重；具名符号经 `lj_ctype_addname`/`getname` 以驻留 `GCstr *` 地址算哈希，靠指针相等与命名空间掩码 `tmask`（区分 `CPNS_DEFAULT` 与 `CPNS_STRUCT`）检索。

由此衍生出三条硬约束：

- **只增不减与 `fixstring` 钉死**：`ctype_setname`（`src/lj_ctype.h:454-459`）直接调用 `fixstring(s)` 标记 `LJ_GC_FIXED`；类型表永不回收，卸载 Lua 模块不会释放已注册 `CType` 槽位与名称字符串。
- **固定 128 桶无 rehash**：4,096 / 16,384 / 65,536 条 CType 时均链长分别达 32.0 / 128.0 / 512.0，直接拉慢运行期字符串类型解析。
- **`cts->tab` 扩容引发 `CType *` 悬垂**：`lj_ctype_new`/`intern` 触发 `lj_mem_growvec` 搬移数组时，栈上裸 `CType *` 瞬间失效。commit `cc96ab9d51` 修复了 `recff_cdata_arith` 跨驻留未按 `CTypeID` 锚定的 UAF，并在 `src/lj_ctype.c:162-168` 增设 `LUAJIT_CTYPE_CHECK_ANCHOR`（每加 1 槽即重分配并清零释放旧表）用于 CI 排雷 [[30]](https://github.com/LuaJIT/LuaJIT/commit/cc96ab9d513582703f8663a8775a935b56db32b7)。

另外，`lj_ctype_repr`（`src/lj_ctype.c:382-576`）在 512 B 栈缓冲中点（偏移 256）同时维护前写指针 `pb` 与后写指针 `pe`，指针与限定符向前压、数组与参数列表向后追加，无堆分配还原螺旋 C 类型名（如 `int (*)[4]`）。

![CTState以128槽哈希锚点串联类型表与元表映射](assets/15-ffi-ctype-cdata-cparser/fig-03.svg)

---

## 2. 手写递归下降 C 声明解析器：`lj_cparse.c` 的能力边界与隐性陷阱

`src/lj_cparse.c`（1,934 行）是一台手写单趟递归下降 C 声明解析器 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cparse.c)。文件注释开宗明义：它不是校验型解析器，仅保证对合规 C 声明产出精确类型，对部分非法语法可能照单全收，以此换取极小体积与极低解析延迟。

### 2.1 `CPState`、`CPDecl` 声明栈与单次解析的原子回滚

`ffi.cdef`（`CPARSE_MODE_MULTI | CPARSE_MODE_DIRECT`）与 `ffi.new`/`cast`/`typeof`（`CPARSE_MODE_ABSTRACT | CPARSE_MODE_NOIMPLICIT`）共享入口 `lj_cparse`（`src/lj_cparse.c:1924-1932`）：

```c
/* LuaJIT/src/lj_cparse.c:1924-1932 */
int lj_cparse(CPState *cp)
{
  LJ_CTYPE_SAVE(cp->cts);
  int errcode = lj_vm_cpcall(cp->L, NULL, cp, cpcparser);
  if (errcode)
    LJ_CTYPE_RESTORE(cp->cts);
  cp_cleanup(cp);
  return errcode;
}
```

进入解析前 `LJ_CTYPE_SAVE` 快照 `CTState`；若 `lj_vm_cpcall` 内抛错，`LJ_CTYPE_RESTORE` 将 `cts->top` 与 `cts->hash[128]` 整体回滚（保留已扩容 `tab` 缓冲防泄漏），保证失败的 `ffi.cdef` 不留半残类型。

为在不建堆上 AST 的前提下理顺 C 螺旋声明，`CPDecl` 用 100 槽栈数组 `stack[CPARSE_MAX_DECLSTACK]` 配游标 `pos`/`top` 完成变换 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cparse.h)：`cp_decl_spec` 填基型于 `stack[0]`（多声明用 `cp_decl_reset` 复用）；`cp_declarator` 对前缀 `*`/`&` 用 `cp_push` 前插并移 `pos`，对后缀 `[N]`/`(args)` 用 `cp_add` 后追不动 `pos`，遇圆括号则暂存/恢复 `pos` 递归；最终 `cp_decl_intern` 从 `idx = 0` 沿 `next` 校验（单数组 `< 0x80000000u` 即 2 GiB）并写入 `tab`。四道硬上限（`src/lj_cparse.h:15-18`）：`CPARSE_MAX_BUF = 32768` B、`DECLSTACK = 100`、`DECLDEPTH = 20`、`PACKSTACK = 7`。此外，`cp_decl_func` 遇内联函数体 `{...}` 切入 `CPARSE_MODE_SKIP` 跳过；`cp_param` 支持 `$` 参数化类型模板，免去脆弱字符串拼接 [[22]](https://luajit.org/ext_ffi_api.html)。

![lj_cparse以声明栈与快照回滚守护类型表原子性](assets/15-ffi-ctype-cdata-cparser/fig-04.svg)

### 2.2 没有预处理器：为什么原始 `.h` 头文件不能直接喂给 `ffi.cdef`

把系统 `.h` 直接贴进 `ffi.cdef` 会触发 `unexpected symbol near '#'`。`cp_decl_multi`（`src/lj_cparse.c:1823-1839`）对 `#` 仅接受三种指令：

```c
/* LuaJIT/src/lj_cparse.c:1823-1839 */
if (cp->tok == '#') {  /* Workaround, since we have no preprocessor, yet. */
  BCLine hashline = cp->linenumber;
  CPToken tok = cp_next(cp);
  if (tok == CTOK_INTEGER) {
    cp_line(cp, hashline);
    continue;
  } else if (tok == CTOK_IDENT && cp_str_is(cp->str, "line")) {
    if (cp_next(cp) != CTOK_INTEGER) cp_err_token(cp, tok);
    cp_line(cp, hashline);
    continue;
  } else if (tok == CTOK_IDENT && cp_str_is(cp->str, "pragma")) {
    cp_pragma(cp, hashline);
    continue;
  } else {
    cp_errmsg(cp, cp->tok, LJ_ERR_XSYMBOL);
  }
}
```

除 `#<数字>`、`#line` 与 `#pragma pack(...)`（其余 `#pragma` 整行忽略）外，遇 `#ifdef`/`#define`/`#include` 一律抛 `LJ_ERR_XSYMBOL` [[23]](https://luajit.org/ext_ffi_semantics.html)。解析器支持反斜杠折行、C/C++ 注释、`asm("symbol")` 符号重定向（借 `CTA_REDIR` 属性挂在 `sib` 链头）及 11 级优先级常量表达式求值 `cp_expr_infix`（支持 `sizeof`/`__alignof__` 与算术位运算，但限定 32 位整型求值，64 位常量与浮点/字符串 `static const` 均不支持）。生产环境应用 `ffi.os`/`ffi.arch`/`ffi.abi(...)` 按平台裁剪 `ffi.cdef`，或在 CI 经 `cc -E -P` 预处理后按白名单摘取目标声明，避免把系统头文件数千条无用声明灌满全局类型表 [[21]](https://luajit.org/ext_ffi_tutorial.html)。

### 2.3 结构体布局引擎 `cp_struct_layout`：对齐、`#pragma pack`、VLA、透明嵌套与位域

`cp_decl_struct` 与 `cp_struct_layout`（`src/lj_cparse.c:1280-1442`）统一以位偏移 `bofs` 排版普通成员、透明子结构与位域：

1. **自然对齐与 32 位 ABI 钳制**：x86-64/ARM64 直接取 `ctype_align(info)`；System V i386（非 Windows）与 32 位 iOS ARM 下，`cp_field_align` 将未标 `aligned` 的 64 位标量及其非向量数组对齐钳制在 4 B（`align = 2`）。
2. **`packed`、`aligned` 与 `#pragma pack` 优先级**：字段/结构体属性先叠加（`CTFP_PACKED` 压至 1 B，显式 `CTFP_ALIGNED` 向上覆盖），随后被当前 `packstack[curpack]`（存 `lj_fls(N)`，栈底 255 不限）向下钳制；总对齐取最大非零宽字段与 `sattr`，末尾按 `maxalign` 向上圆整 `sct->size`。
3. **透明匿名嵌套（`CTA_SUBTYPE`）**：C11 匿名内嵌 `struct`/`union` 生成 `CT_ATTRIB(CTA_SUBTYPE)` 节点存子偏移，`lj_ctype_getfieldq`（`src/lj_ctype.c:265-278`）递归累加 `*ofs += ct->size` 与外层限定符，支持直接 `s.inner_field`。
4. **VLA / 灵活数组（`a[]` / `a[?]`）**：仅允许作 `struct` 末字段（`lastdecl = 1`），排为 0 B 并传播 `CTF_VLA`；实例化时 `lj_ctype_vlsize`（`src/lj_ctype.c:302-322`）按 `ct->size + elem_size * nelem` 计算实际尺寸并以 `< 0x80000000u` 防溢出。
5. **位域打包与 2026 容器收缩补丁**：基型限 ≤ 32 位整型或 `bool`；零宽位域、显式 `aligned` 或未打包跨容器推进至下一起点；满宽对齐位域降格为普通 `CT_FIELD`；commit `e4c7d8b380` 补入 `if (csz > amask+1 && bsz <= amask+1) csz = amask+1;` 收缩紧凑位域容器 [[29]](https://github.com/LuaJIT/LuaJIT/commit/e4c7d8b38040518d42599eef8ddb5e67aa967a9c)。

![内置C声明解析器省略预处理器但保留核心ABI特性](assets/15-ffi-ctype-cdata-cparser/fig-05.svg)

### 2.4 `ffi.cdef` 全局命名空间、重定义规则与只增不减的泄漏路径

整个 VM 共享单张全局类型表，三条规则决定是否触发 `attempt to redefine` 或 `table overflow`：

- **具名 `struct`/`union`/`enum` 定义体只允许完成一次**：`cp_struct_name` 遇 `{` 校验 `ct->size != CTSIZE_INVALID || ct->sib`，前向声明后补定义体合法，二次定义立抛错；共享系统结构应收口到公共模块（如 `lua-resty-core` 的 `lib/resty/core/base.lua`）或加 `pcall(ffi.typeof, ...)` 守卫 [[19]](https://github.com/openresty/lua-resty-core/blob/master/lib/resty/core/base.lua)。
- **重复 `typedef`/`extern` 外层忽略，内层照常扣槽**：`cp_decl_multi` 遇同名跳过外层注册，但右侧匿名 `struct` 及其 `CT_FIELD` 已被 `lj_ctype_new` 永久写入。
- **裸函数 `typedef` 永不驻留**：`cp_decl_intern`（`src/lj_cparse.c:886`）对 `CT_FUNC` 无条件调用 `lj_ctype_new`，声明 `typedef void (cb)();` 后反复 `ffi.cast("cb*", fn)` 每轮漏 2 槽 [[24]](https://github.com/LuaJIT/LuaJIT/issues/676)。

---

## 3. `GCcdata` 内存布局、类型转换矩阵与生命周期管理

传统 `GCudata` 在 GC64 下头部高达 48 B（内嵌 `env`/`len`/`metatable`），而 `GCcdata` 把元数据与元表外移至 `CTState->tab[ctypeid]` 与 `cts->miscmap`，将定长对象头压至 16 B（非 GC64 仅 8 B）[[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。

### 3.1 `GCcdata` 与 `GCcdataVar` 双轨布局：从 16 B 定长头到高对齐垫片

`src/lj_obj.h:348-365` 定义了定长头与变长/高对齐前置头：

```c
/* LuaJIT/src/lj_obj.h:348-365 */
typedef struct GCcdata {
  GCHeader;           /* GC64: nextgc(8)+marked(1)+gct(1)=10 B; !GC64: 6 B */
  uint16_t ctypeid;   /* 2 B: CTState->tab 索引 (+ GC64 4 B 尾填充) */
} GCcdata;            /* sizeof(GCcdata) = 16 B (GC64) / 8 B (!GC64) */

typedef struct GCcdataVar {
  uint16_t offset;    /* 2 B: 从 GCcdata 倒推原始分配基址 p 的字节偏移 */
  uint16_t extra;     /* 2 B: 垫片 + GCcdataVar + GCcdata 总附加字节 */
  MSize len;          /* 4 B: 实际用户载荷字节数 */
} GCcdataVar;         /* sizeof(GCcdataVar) = 8 B */
```

`lj_cdata_newx`（`src/lj_cdata.c:53-59`）按两条路径分流 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.h) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c)：

1. **定长快轨 `lj_cdata_new`（非 VLA 且对齐 ≤ 8 B）**：`CT_MEMALIGN = 3`（8 B）与 `lj_alloc` 的 `MALLOC_ALIGNMENT = 8` 精确契合，直接一次分配 `sizeof(GCcdata) + sz` B，`cdataptr(cd) = (void *)(cd + 1)` 零偏移直指原生载荷；GC 释放时 `lj_cdata_free` 查 `ctype_raw(cts, cd->ctypeid)->size` 即可归还。
2. **变长与高对齐慢轨 `lj_cdata_newv`（VLA/VLS 或对齐 > 8 B）**：按以下公式计算额外开销与垫片预留：

$$
\text{extra} = \text{sizeof}(\text{GCcdataVar}) + \text{sizeof}(\text{GCcdata}) + \begin{cases} 2^{\text{align}} - 8, & \text{align} > 3 \\ 0, & \text{align} \le 3 \end{cases}
$$

申请 `extra + sz` 字节原生块 `p`，将 `p + 24` 向上圆整到目标对齐得载荷起点 `adata`，把 `GCcdata` 倒退 16 B 紧贴载荷前、再向前紧贴 8 B `GCcdataVar`（记 `offset = cd - p`、`extra`、`len = sz`），最后置位 `cd->marked |= 0x80`（`cdataisv(cd)`）。`offset` 16 位无符号恰好覆盖 32 KiB 最大对齐；释放时凭 `cdataisv(cd)` 经 `memcdatav(cd)` 找回原指针 `p` 并归还 `len + extra`。

下表由 `calc/15.py` 按源码精确核算 GC64 下各类对象头与垫片开销：

| 对象形态（GC64） | 分配路径 | `extra` / 头开销 | 对齐垫片预留 | 总请求字节 | 头部占比 |
|---|---|---|---|---|---|
| `int64_t`（8 B，定长） | `lj_cdata_new` | 16 B | 0 B | 24 B | 66.7% |
| 32 B 协议头结构体（align 8 B） | `lj_cdata_new` | 16 B | 0 B | 48 B | 33.3% |
| `uint8_t[?]` VLA（64 B，align 1 B） | `lj_cdata_newv` | 24 B | 0 B | 88 B | 27.3% |
| `uint8_t[?]` VLA（1,024 B，align 1 B） | `lj_cdata_newv` | 24 B | 0 B | 1,048 B | 2.3% |
| `aligned(16)` 32 B SIMD 结构体 | `lj_cdata_newv` | 32 B | 8 B | 64 B | 50.0% |
| `aligned(32)` 32 B AVX2 结构体 | `lj_cdata_newv` | 48 B | 24 B | 80 B | 60.0% |
| `aligned(64)` 64 B 缓存行对齐结构体 | `lj_cdata_newv` | 80 B | 56 B | 144 B | 55.6% |

在大规模记录存储场景下，这组数字直接转化为 5.50 倍内存收益：保存 100 万条 32 B 四字段记录时，100 万张 Lua 表（每张 `GCtab` 64 B + 4 槽 `Node` 96 B + 两块 `lj_alloc` 块头 16 B ≈ 176 B）占 167.85 MiB 且制造 100 万个 GC 标记节点；改用单个 `ffi.new("struct rec[1000000]")` 仅占 30.52 MiB 且退化为 1 个无子引用的原子 GC 对象。

需特别留意 `lj_cdata_newref`（`src/lj_cdata.c:20-26`）：读取嵌套子结构体或子数组（`local hdr = pkt.header`）时，`lj_cconv_tv_ct` 不拷贝数据，而是创建带 `CTF_CONST|CTF_REF` 的 24 B 引用 `GCcdata` 指向 `pkt` 内部地址，且不持有对父对象 `pkt` 的 GC 强引用——一旦 `pkt` 提前不可达被回收，`hdr` 即变为悬空指针 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c) [[23]](https://luajit.org/ext_ffi_semantics.html)。

![GCcdata定长16字节与GCcdataVar前置头双轨对齐](assets/15-ffi-ctype-cdata-cparser/fig-06.svg)

### 3.2 `ffi.new`/`ffi.cast`/`ffi.typeof`/`ffi.metatype` 与 64 路 `cconv_idx` 转换矩阵

`ffi_checkctype`（`src/lib_ffi.c:39-66`）面对字符串首参每次都走 `lj_cparse`，面对 `ffi.typeof` 缓存的 `CTID_CTYPEID` 构造器则直接读 `*(CTypeID *)cdataptr(cd)` 零解析取 ID，这是把 `ffi.typeof` 提到模块顶层局部变量的直接原因。

跨 C/Lua 类型转换涵盖布尔、整型、浮点、复数、向量、指针、数组与结构体 8 大类共 64 路。`src/lj_cconv.h:27-44` 用单条 64 位魔法字将 `CTInfo` 无分支压缩为 3 位枚举 `CCX_B`..`CCX_S`（0..7）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.h)：

```c
/* LuaJIT/src/lj_cconv.h:27-44 */
static LJ_AINLINE uint32_t cconv_idx(CTInfo info)
{
  uint32_t idx = ((info >> 26) & 15u);
  idx = ((uint32_t)(U64x(f436fff5,fff7f021) >> 4*idx) & 15u);
  return idx;
}
#define cconv_idx2(dinfo, sinfo) ((cconv_idx((dinfo)) << 3) + cconv_idx((sinfo)))
```

`info >> 26 & 15u` 抽取类型号低 2 位与标志高 2 位，`0xf436fff5fff7f021` 的 8 个有效半字节分别映射至 `CCX_I`/`F`/`B`/`S`/`P`/`A`/`C`/`V`（其余填 `0xf` 触发断言），再经 `cconv_idx2` 合成 0..63 跳表驱动 `lj_cconv_ct_ct` 与 `crec_ct_ct`。

六个高频 API 的源码边界：

- **`ffi.new` 初始化与表构造 NYI**：无初值全清零；数组传单标量向后复制填满；传 Lua 表初始化在 `src/lj_crecord.c:668` 标为 `NYI: tref_istab(sp)` 会中止 Trace，热路径改用位置参数 `ctor(a, b, c)`。
- **`ffi.cast` 强转与零分配短路**：常规赋值走 `lj_cconv_compatptr` 校验限定符与结构体一致（`void *` 双向放行、允许同宽有/无符号整型指针互转）；`ffi.cast` 设 `CCF_CAST` 绕过兼容检查，且同 `ctypeid` 时短路返回（`src/lib_ffi.c:539`）。
- **`ffi.metatype` 负 ID 映射与不可变保护**：`ffi_metatype`（`src/lib_ffi.c:773-795`）仅接受 `CT_STRUCT`、复数与向量，按 `-(int32_t)id` 存入 `cts->miscmap`；二次绑定立抛 `LJ_ERR_PROTMT`。运行期查元方法对 `struct *` 自动剥一层 `CT_PTR`，使值与指针共享方法表。
- **指针与 64 位整数算术（`src/lj_carith.c`）**：`carith_ptr` 按元素步长缩放指针加减、同类型相减取元素差（JIT 中非 2 次幂步长指针减法触发 NYI）、与 `nil` 判等即与 `NULL` 判等；`carith_int64` 遇无符号走 `uint64_t`，并在 `lj_carith_divi64`/`modi64` 拦截除零与 `INT64_MIN / -1` 防 `SIGFPE` [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_carith.c)。
- **`ffi.copy` 两参尾零越界**：`src/lib_ffi.c:706-707` 对两参 `ffi.copy(dst, lua_str)` 取 `len + 1` 写入末尾 `\0`；定长二进制缓冲须写三参 `ffi.copy(dst, s, #s)`。
- **自省函数 JIT 常量折叠**：`ffi.offsetof` 对普通字段返回偏移，对位域返回 `(容器偏移, pos, bsz)`；`ffi.istype("struct S", ptr_to_S)` 返回 `true`（严格判等用 `ffi.typeof(a) == ffi.typeof(b)`）。`sizeof`/`alignof`/`offsetof`/`istype` 在 JIT 中均折叠为常量。

### 3.3 `ffi.new` 托管 vs `C.malloc + ffi.gc`：终结器如何穿过 `GCROOT_FFI_FIN`

`ffi.metatype` 的 `__gc` 与显式 `ffi.gc(cdata, fn)` 统一走 `lj_cdata_setfin`（`src/lj_cdata.c:87-104`）：

```c
/* LuaJIT/src/lj_cdata.c:87-104 */
void lj_cdata_setfin(lua_State *L, GCcdata *cd, GCobj *obj, uint32_t it)
{
  GCtab *t = tabref(G(L)->gcroot[GCROOT_FFI_FIN]);
  if (gcref(t->metatable)) {
    TValue *tv, tmp;
    setcdataV(L, &tmp, cd);
    lj_gc_anybarriert(L, t);
    tv = lj_tab_set(L, t, &tmp);
    if (it == LJ_TNIL) {
      setnilV(tv);
      cd->marked &= ~LJ_GC_CDATA_FIN;
    } else {
      setgcV(L, tv, obj, it);
      cd->marked |= LJ_GC_CDATA_FIN;
    }
  }
}
```

整条终结链路分四步走完：`lj_ctype_initfin` 创建弱键表（`__mode = "k"`）挂到 `G(L)->gcroot[GCROOT_FFI_FIN]`，GC 标记期只标其强值终结器、不标弱键 `cdata`（`src/lj_gc.c:191-193`）[[17]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)；当含 `LJ_GC_CDATA_FIN` 的 `cdata` 死亡进入 `lj_cdata_free` 时暂不释放内存，而是 `makewhite` + `markfinalized` 转挂 `g->gc.mmudata`；待 `GCSfinalize` 脱离 JIT Trace 的安全点（`tvref(g->jit_base) == NULL`），`gc_finalize`（`src/lj_gc.c:550-566`）摘链、清标志、清表项并在保护帧内调用终结器，下一轮 GC 才真正归还 `GCcdata` 内存。

因此管理 `C.malloc`、fd 或 OpenSSL 句柄时，创建后立即 `ffi.gc(ptr, cleanup)` 兜底异常路径，而确定性 `close()` 后紧跟 `ffi.gc(ptr, nil)` 摘表清标——既防 double free，也避免大量短命句柄撑大 `GCROOT_FFI_FIN` 推高 GC 阈值（见 [LJT-13](./13-incremental-tricolor-gc-barriers.md) `LuaJIT#1350`）。另外 `ffi.gc` 录制调用 `IRCALL_lj_cdata_setfin`，会阻断该 `cdata` 下沉。

![按生命周期与对齐约束选择FFI构造与终结器路径](assets/15-ffi-ctype-cdata-cparser/fig-07.svg)

---

## 4. JIT 原生结构体直访：`IR_XLOAD`/`IR_XSTORE`、单条 `mov` 与 64 位整数下沉

解释器读 `pkt.len` 要层层遍历字段链表并做通用转换，算 `acc + 1ULL` 每次都要分配 24 B `GCcdata`（`lj_alloc` 32 B chunk）。Trace JIT 依靠 `lj_crecord.c`、`lj_opt_fold.c`、`lj_opt_mem.c`、`lj_opt_sink.c` 与机器码后端联手，把结构体直访与 64 位算术压回寄存器级原生指令。

### 4.1 从 `ffi_meta___index` 到单条 `mov`：特化、重结合与寻址模式融合

考察网络协议统计热循环：

```lua
local ffi = require("ffi")
ffi.cdef[[
  typedef struct {
    uint32_t magic;    /* offset 0  */
    uint32_t flags;    /* offset 4  */
    uint64_t ts;       /* offset 8  */
    uint64_t bytes;    /* offset 16 */
    double   latency;  /* offset 24 */
  } pkt_t;             /* sizeof = 32 B, align = 8 B */
]]

local function sum_latency(pkts, n)
  local sum = 0.0
  for i = 0, n - 1 do
    sum = sum + pkts[i].latency
  end
  return sum
end
```

录制 `pkts[i].latency` 时，`recff_cdata_index`（`src/lj_crecord.c:815-957`）完成四步消解 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c)：

1. **守卫 `CTypeID` 并解出基址**：`argv2cdata` 发射 `IR_FLOAD(IRFL_CDATA_CTYPEID)` + `IR_EQ`（LOOP/LICM 外提至循环外）；指针解出 `IRFL_CDATA_PTR`（`ofs = 0`），数组则直接令 `ofs = sizeof(GCcdata)`（16 B）跳过对象头。
2. **算死步长并抹除中间引用**：`lj_ctype_size` 录制期算出步长 32，发射 `IR_BSHL(i, 5)` + `IR_ADD`；`pkts[i]` 语义上发射的引用 `IR_CNEWI(CTID_REF_PKT, elem_ptr)` 随即被 `.latency` 的 `IR_FLOAD(IRFL_CDATA_PTR)` 命中 `fload_cdata_ptr_int64_cnew` 折叠还原，中间引用对象经 DCE 彻底消失 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。
3. **字段偏移静态化**：`lj_ctype_getfield` 录制期得出 `fofs = 24`，对字面量 `"latency"` 的守卫由 FOLD 折叠消除，发射 `IR_XLOAD(IRT_NUM, elem_ptr + 24, 0)`。
4. **偏移重结合与后端单指令融合**：`crec_reassoc_ofs`（`src/lj_crecord.c:717-732`）归并常量位移；x86-64 `asm_fusexref`（`src/lj_asm_x86.h:335-385`）与 `asm_fxload` 把 `[base + idx<<scale + disp32]` 整体融进单条 ModRM+SIB 指令 [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)。

稳定态 x86-64 循环体精简如下：

```text
-- pkts 为 pkt_t * (sizeof = 32 B, offsetof(latency) = 24):
->LOOP:
  mov   rax, rcx             ; rax = i
  shl   rax, 5               ; rax = i * 32
  addsd xmm0, [rdx+rax+24]   ; 融合 XLOAD + ADDSD
  add   ecx, +0x01
  cmp   ecx, ebx
  jl    ->LOOP

-- 遍历 double *arr (sizeof = 8 B, scale=8 直接融进 SIB):
->LOOP:
  addsd xmm0, [rdx+rcx*8]    ; 单条访存融合指令
  add   ecx, +0x01
  cmp   ecx, ebx
  jl    ->LOOP
```

ARM64 后端 `asm_fusexref`（`src/lj_asm_arm64.h:274-309`）更进一步，能把 32 位到 64 位符号扩展 `IR_CONV(I64, INT, IRCONV_SEXT)` 与匹配访存宽度的移位融成单条 `ldr d1, [x2, w3, sxtw #3]`。写入路径 `IR_XSTORE` 同样落为单条 `mov`/`movsd` 或 `str`；结构体指针用点号 `p.field` 自动解引用在循环外提 `IRFL_CDATA_PTR` 后与值访问等速。

### 4.2 聚合拷贝、清零广播、位域展开与 `aa_xref` 别名分析

`lj_crecord.c` 与 `lj_opt_mem.c` 围绕复合访存补齐了四项优化：

- **小聚合窗口展开拷贝（`crec_copy`）**：常量长度 `K <= 128` B 且步数 ≤ 16 时，绕过 `memcpy` 按字段或对齐步长拆解，以 `CREC_COPY_REGWIN = 4`（64 位）先载入寄存器再写回；超限或含位域/嵌套结构则退回 `IRCALL_memcpy` + `IR_XBAR`。
- **清零与填充广播（`crec_fill`）**：常量长度 `K <= 128` B 时，把填充字节乘以 `0x0101010101010101ULL` 广播到整字并展开为若干条 `IR_XSTORE` + `IR_XBAR`，消除 `memset` 调用。
- **位域纯移位展开（`crec_index_bf`）**：有符号位域转为 `IR_XLOAD` → `IR_BSHL` → `IR_BSAR`，无符号位域转为 `IR_BSHR` + `IR_BAND`（`bsz < 32` 省去 `U32 → NUM` 转换），写入转为非原子读-改-写 `IR_XSTORE`。
- **静态偏移别名分析（`aa_xref` / `lj_opt_fwd_xload`）**：`src/lj_opt_mem.c:727-915` 剥离 `IR_ADD(base, k)` 偏移，同基址区间不重叠或分属独立 `IR_CNEW`（`aa_cnew`）均判 `ALIAS_NO`，同址同宽直接 Store-to-Load 转发；遇 `IR_CALLXS` 或 `IR_XBAR` 立即截断搜索强制重载 [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)。

### 4.3 64 位整数与临时结构体下沉：`IR_CNEWI` 跨 `IR_PHI` 折叠与 `RID_SINK`

Lua `number` 精确整数止于 $`2^{53}`$；`int64_t`/`uint64_t` 无法塞进 8 B `TValue` NaN 装箱（见 [LJT-01](./01-tvalue-nan-tagging-gc64.md)），解释器每趟算术都要分配 24 B `GCcdata`（32 B `lj_alloc` chunk）。JIT 借三段联动将其彻底压进通用寄存器：

1. **发射不可变 `IR_CNEWI`**：`crec_arith_int64` 以 `IRFL_CDATA_INT64` 拆箱、发射原生 64 位 `IR_ADD(IRT_U64)`（`bit.*` 64 位同路），再以 `IR_CNEWI` 包装结果（`src/lj_crecord.c:1416-1418`）。
2. **跨 `IR_PHI` 折叠拆箱**：`src/lj_opt_fold.c:2368-2387` 的 `fload_cdata_ptr_int64_cnew` 因指针与 64 位整数载荷不可变而不设 `PHIBARRIER` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)：

```c
/* LuaJIT/src/lj_opt_fold.c:2368-2380 */
/* Pointer, int and int64 cdata objects are immutable. */
LJFOLD(FLOAD CNEWI IRFL_CDATA_PTR)
LJFOLD(FLOAD CNEWI IRFL_CDATA_INT)
LJFOLD(FLOAD CNEWI IRFL_CDATA_INT64)
LJFOLDF(fload_cdata_ptr_int64_cnew)
{
  /* Fold even across PHI to avoid allocations. */
  if (LJ_LIKELY(J->flags & JIT_F_OPT_FOLD)) {
    IRRef ref = fleft->op2;
    IRType1 st = IR(ref)->t, dt = fins->t;
    if (fins->op2 == IRFL_CDATA_PTR || irt_sametype(st, dt))
      return ref;
    ...
```

经此折叠，循环携带节点直接化为纯寄存器 `IR_PHI(u64_0, u64_1)`，完全脱离 `GCcdata`。
3. **SINK 标记 `RID_SINK` 零堆分配**：`lj_opt_sink`（`src/lj_opt_sink.c:82-239`）倒扫标记逃逸对象；未逃逸的 `IR_CNEWI` 与定长 `IR_CNEW` 全部打上 `RID_SINK` 跳过汇编发射，热循环达成 0 B/s 堆分配，仅在 Side Exit 时由 `snap_unsink` 按快照物化（详见 [LJT-10](./10-allocation-sinking-snapshot-exit.md)）[[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c)。

按 `calc/15.py` 核算：单 Worker 100 万帧/秒 × 每帧 3 次 `uint64_t` 运算在解释器下产生 91.55 MiB/s 短命块分配，成功下沉后直接归零。工程上需绕开三条阻断下沉的硬边界：运行期变长 VLA（`IR_CNEW` 的 `op2 >= REF_FIRST`）永不下沉；`IR_XSTORE` 带动态偏移（`!irref_isk(ir->op2)`）立即取消临时结构体下沉；任何存入 Lua 表、跨 `pcall` 或传给 `IR_CALLXS` 的引用都会传播逃逸标记。

![结构体直访与64位整数借XLOAD与下沉消除堆装箱](assets/15-ffi-ctype-cdata-cparser/fig-08.svg)

---

## 5. 典型故障与公开事故：类型表耗尽、对齐栈越界与紧凑位域读穿

以下三起公开事故分别击中类型表枯竭、对齐栈越界静默错位与紧凑位域读穿；第四节给出按机制构造的高频协议网关示意算例。

### 5.1 【公开事故】OpenResty / Kong 生态（LuaJIT#676）：裸函数 typedef 逐次漏槽耗尽 65,536 类型上限

2021 年 3 月，`fffonion` 在 `LuaJIT#676` 报告了一段已显式 `pp:free()` 却仍打爆类型表的最小复现 [[24]](https://github.com/LuaJIT/LuaJIT/issues/676)：

```lua
local ffi = require("ffi")
ffi.cdef([[ typedef void (cb)(); ]])

for i = 1, 40000 do
  local pok, pp = pcall(ffi.cast, "cb*", function() end)
  if not pok then
    print(pp, " at ", i)  -- 实测输出: table overflow at 32539
    break
  end
  pp:free()
end
```

对照具名结构体 `ffi.new("P*")` 完全不泄漏，根因直指 `cp_decl_intern`（`src/lj_cparse.c:886`）：`typedef void (cb)();` 定义的是 C 函数类型而非函数指针，按 C 语义每次引用都代表独立新函数，因此无条件调用 `lj_ctype_new` 分配全新匿名 `CT_FUNC` ID；随后的 `*` 因指向新 ID 导致 `lj_ctype_intern` 驻留未命中，再漏第 2 槽；`pp:free()` 只归还 `CCallback` 蹦床槽，不回收 `CTState->tab`。在预载约 459–460 项的环境里第 32,539 次即撞上 65,536 上限（干净 `b82d612fe6` VM 占 104 槽，满额跑完 32,716 轮后于第 32,717 次溢出）并抛 `table overflow`。

修复与防线：回调别名一律声明为函数指针 `typedef void (*cb)();`，并在模块顶层缓存 `local cb_t = ffi.typeof("cb")`，热路径绝不传声明字符串给 `ffi.cast`/`ffi.new`。

### 5.2 【公开事故】Tarantool / LuaJIT（tarantool#9339 / LuaJIT#1114）：#pragma pack(push) 七槽栈越界覆写 curpack

2023 年 11 月，Tarantool 团队借 Svace 静态分析发现 `cp_pragma` 栈上 1 字节溢出（`tarantool#9339`），Sergey Kaplun 报上游 `LuaJIT#1114` 并给出静默篡改结构体尺寸的复现 [[25]](https://github.com/LuaJIT/LuaJIT/issues/1114) [[26]](https://github.com/tarantool/tarantool/issues/9339)：

```lua
local ffi = require("ffi")
ffi.cdef[[
#pragma pack(push, 1)
#pragma pack(push, 1)
#pragma pack(push, 1)
#pragma pack(push, 1)
#pragma pack(push, 8)
#pragma pack(push, 8)
#pragma pack(push, 8)
#pragma pack(pop)
struct test { uint64_t a; uint8_t b; };
]]
print(ffi.sizeof("struct test"))  -- 期望 16 B；修复前静默返回 9 B
```

查看 `CPState` 尾部布局（`src/lj_cparse.h:57-58`）：`uint8_t curpack` 内存上紧贴 `uint8_t packstack[7]`（合法下标 0..6）之后 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cparse.h)。修复前 `cp_pragma` 误判 `curpack < CPARSE_MAX_PACKSTACK`（`< 7`）却写 `packstack[curpack + 1]`：前 6 次压栈令 `packstack[1..4] = 0`（pack 1）、`packstack[5..6] = 3`（pack 8）、`curpack = 6`；第 7 次压栈触发 off-by-one，把 `3` 写进 `packstack[7]`（即 `&cp->curpack`），随后的 `curpack++` 令 `curpack` 变为 4，再把 `3` 写进 `packstack[4]`；紧接着的 `pop` 让 `curpack` 退回 3，落到早先的 `packstack[3] = 0`（pack 1），把本应 16 B 的 `struct test` 静默压缩成 9 B（跨 C 边界相差 7 B 极易堆越界）。

2023 年 11 月 commit `433d7e8d8d` 将边界修正为 `< CPARSE_MAX_PACKSTACK - 1` 并在溢出时抛 `LJ_ERR_XLEVELS` [[27]](https://github.com/LuaJIT/LuaJIT/commit/433d7e8d8d182f44e88b5cfdc4b2d3026469dfb7)。工程上对所有 `#pragma pack` 结构体在启动期执行 `assert(ffi.sizeof(...) == ...)` 与 `ffi.offsetof` 核对，能第一时间拦截此类静默 ABI 漂移。

### 5.3 【公开事故】LuaJIT 2.1（LuaJIT#1451）：紧凑位域容器未收缩致 lj_cconv_tv_bf 越界读穿 GCcdata 堆区

2026 年 3 月 29 日，Huang Haiyang 提交 `LuaJIT#1451`：在 ASAN + `-DLUAJIT_USE_SYSMALLOC` 构建下，仅 6 行合法的紧凑位域代码即 100% 触发 `heap-buffer-overflow` [[28]](https://github.com/LuaJIT/LuaJIT/issues/1451)：

```lua
local ffi = require("ffi")
ffi.cdef[[
#pragma pack(push, 2)
typedef struct { int __attrib; int a:1; } T;
#pragma pack(pop)
]]
local p = ffi.new("T")
print(p.a)  -- 修复前 ASAN: READ of size 4 at +4, 越出 22 B GCcdata 尾界 2 B
```

几何尺寸清晰明了：`#pragma pack(push, 2)` 下 `int __attrib` 占 `[0..3]`，`int a:1` 对齐被钳为 2 B（`amask = 15` bits），最终 `sizeof(T) = 6` B，GC64 下整块 `GCcdata` 仅申请 `16 + 6 = 22` B。但修复前的 `cp_struct_layout` 仍按 `int` 基型把位域容器宽记为 `csz = 32` bits（4 B），导致 `lj_cconv_tv_bf`（`src/lj_cconv.c:433-436`）及 JIT `crec_index_bf` 在偏移 4 处执行 `*(uint32_t *)sp` 读 `[4..7]`，直接越过 22 B 堆块尾界 2 B [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c)。

次日 Mike Pall 以 commit `e4c7d8b380` 在 `src/lj_cparse.c:1333-1334` 补入两行容器收缩逻辑 [[29]](https://github.com/LuaJIT/LuaJIT/commit/e4c7d8b38040518d42599eef8ddb5e67aa967a9c)：

```c
/* LuaJIT/src/lj_cparse.c:1333-1334 (commit e4c7d8b380) */
if (csz > amask+1 && bsz <= amask+1)
  csz = amask+1;  /* Shrink container of packed bitfield. */
```

在 `pack(2)` 下 `csz` 自动收至 16 bits（2 B），改走 `*(uint16_t *)sp` 精准落在 `[4..5]` 界内。未升级集群应在紧凑位域中直接选用匹配打包粒度的 `uint8_t`/`uint16_t` 基型或改用 `bit.*` 手动解包。

### 5.4 【示意】高频协议解码网关：动态匿名 cdef 与未下沉 uint64_t 的双压故障推演

以下为按机制构造的示意场景，数字为算例。

假设一台 OpenResty 协议解码网关单 Worker 峰值 5,000 req/s，每请求解包 200 帧（折合 1,000,000 帧/秒），热路径并存两处误用：

1. **按请求拼接含匿名结构体的 `ffi.cdef`**：每次调用净漏 4 条永久 `CType`（1 条匿名 `CT_STRUCT` + 3 条 `CT_FIELD`），速率 $`5{,}000 \times 4 = 20{,}000`$ 槽/秒。按启动已占 536 槽、剩余 65,000 槽计，撞顶时间仅需：

$$
T_{\text{overflow}} = \frac{65{,}000}{5{,}000 \times 4} = 3.25\ \text{s}
$$

不到 4 秒全部 Worker 即抛出 `table overflow`，此前 128 槽哈希冲突链均长也早已飙破 300 项。
2. **热循环含 NYI 阻断 `uint64_t` 下沉**：每帧执行 3 次 `uint64_t` 运算却被循环内 `tostring(seq)` 打回解释器，每次运算申请 24 B `GCcdata`（`lj_alloc` 对齐至 32 B chunk），每秒凭空制造：

$$
1{,}000{,}000\ \text{帧/s} \times 3\ \text{次/帧} \times 32\ \text{B} = 96{,}000{,}000\ \text{B/s} \approx 91.55\ \text{MiB/s}
$$

单 Worker 每秒近 92 MiB 的短命分配风暴叠加 GC 停顿，直接拉爆 P99 尾延迟。

止血方案：全部结构体声明收敛至 `init_by_lua*` 单次加载并用 `ffi.typeof` 缓存（变长载荷改用末字段 VLA 配合 Worker 级缓冲池或 `string.buffer`）；移出循环内 NYI，经 `jit.dump` 确认所有 `CNEWI` 标为 `SINK`，热路径堆分配归零。

![三起公开事故暴露类型表枯竭与对齐位域布局暗礁](assets/15-ffi-ctype-cdata-cparser/fig-09.svg)

---

## 6. 生产排障与治理 Runbook 清单

以下 12 条检查项覆盖类型表治理、跨平台 ABI 校验、内存生命周期与 JIT 下沉核验：

- [ ] **收敛 `ffi.cdef` 至启动期单次加载**：确认无请求回调或热循环内调用 `ffi.cdef`；公共系统结构体统一置于共享基础模块（参照 `lua-resty-core` 的 `lib/resty/core/base.lua`）并加 `pcall(ffi.typeof, ...)` 守卫。
- [ ] **建立 `CTypeID` 水位巡检探针**：利用二分探测 `ffi.typeinfo(id)`（返回 `nil` 即触及 `cts->top`）定期采集各 Worker `cts->top`；超过 16,384（25% 配额，均链长 128）即告警排查泄漏。
- [ ] **禁用裸函数 `typedef` 与热路径字符串构造**：将 `typedef ... (name)(...)` 改为函数指针 `typedef ... (*name)(...)`；热路径 `ffi.new`/`cast` 一律改用顶层缓存的 `ffi.typeof` 构造器。
- [ ] **严控预处理头文件喂入规模**：清理 `#ifdef`/`#define`/`#include`；经 `cc -E -P` 提取 C 声明时在 CI 按白名单裁剪，避免挤占 `CTID_MAX` 并拉长 128 槽冲突链。
- [ ] **模块初始化阶段执行 ABI 静态断言**：对跨 C/Lua 关键结构体（含 `#pragma pack`、`packed`/`aligned`、位域或 `long`/`size_t`）用 `assert(ffi.sizeof(...) == N)`、`alignof`、`offsetof` 对齐 C 侧 `static_assert` 常量。
- [ ] **审计紧凑位域与 64 位枚举兼容性**：核查位域基型 ≤ 32 位且在 `#pragma pack` 下与打包对齐匹配；早于 2026-03-30（未含 `e4c7d8b380`）的集群升级或改用 `uint8_t`/`uint16_t` 加 `bit.*` 手动解包。
- [ ] **锚定子引用与底层缓冲区生命周期**：排查 `pkt.header` 与 `ffi.cast("const char *", s)` 等派生引用，确认父对象在整个读取或回调窗口内保持 GC 强引用。
- [ ] **核查 `ffi.copy` 两参调用防 1 B 尾零越界**：对无 `\0` 余量的二进制拷贝一律补齐三参 `ffi.copy(dst, src, len)`，避开两参自动写入 `len + 1` 字节。
- [ ] **规范 `C.malloc` + `ffi.gc` 显式释放解绑**：确定性关闭路径中紧跟 `ffi.gc(h, nil)` 摘除 `GCROOT_FFI_FIN` 条目与 `LJ_GC_CDATA_FIN` 标志，防二次释放并抑制弱键表膨胀。
- [ ] **高对齐对象与 VLA 移出高频短命分配**：对 `aligned(16/32/64)`（32–80 B `extra` 税）及运行时变长 `T[?]`（不可下沉），改用每 Worker 预分配缓冲池或 `string.buffer`。
- [ ] **用 `jit.dump` 核验 `XLOAD`/`XSTORE` 与 `RID_SINK`**：跑 `luajit -jdump=ism` 确认结构体读写落成单条 `mov`/`ldr`、`CNEW`/`CNEWI` 标为 `SINK`，且未因 Lua 表初始化或 `CALLXS`/`XBAR` 打断转发与下沉。
- [ ] **CI 开启 `LUAJIT_CTYPE_CHECK_ANCHOR` 与 ASAN 回归定制内核**：含自定义 FFI 补丁的分支用 `-DLUAJIT_USE_SYSMALLOC -DLUAJIT_CTYPE_CHECK_ANCHOR -fsanitize=address` 跑回归，提前拦截 `cts->tab` 扩容悬垂与位域越界。

---

## 延伸阅读

- [LJT-16｜FFI 跨语言与 C 类型系统｜FFI C 调用 ABI、JIT 内联消除封箱与 C Callback 性能陷阱](./16-ffi-ccall-callbacks-jit-inlining.md)：深入 `dlopen`/`dlsym`、`lj_ccall_func`、`IR_CALLXS` JIT 内联与 C Callback 槽位耗尽陷阱。
- [LJT-10｜Trace JIT 编译与机器码生成｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)：详述 `IR_CNEW`/`IR_CNEWI` 下沉后的快照编码与 Side Exit `snap_unsink` 恢复。
- [LJT-14｜垃圾回收与内存分配器｜lj_alloc（dlmalloc 变体）、低 2 GiB mmap 约束与 GC64 内存治理](./14-lj-alloc-mmap-memory-arena.md)：解释 `CT_MEMALIGN = 3`（8 B）背后的 `lj_alloc` 对齐契约与 GC64 边界。
- [LJT-20｜OpenResty 生产运行时与线上诊断｜lua-resty-core FFI 化重构、ngx.re PCRE2 JIT 与零拷贝缓冲](./20-openresty-lua-resty-core-ffi.md)：展示 OpenResty 如何将 `ngx.*` 接口全面 FFI 化消除 NYI。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) 与 [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：横向对照 Rust 编译期 `#[repr(C)]` 与 CPython `ctypes`/C API 封箱成本。

---

## 参考文献

[1] Mike Pall. LuaJIT v2.1 Source: `src/lj_ctype.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.h)

[2] Mike Pall. LuaJIT v2.1 Source: `src/lj_ctype.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.c)

[3] Mike Pall. LuaJIT v2.1 Source: `src/lj_cparse.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cparse.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cparse.h)

[4] Mike Pall. LuaJIT v2.1 Source: `src/lj_cparse.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cparse.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cparse.c)

[5] Mike Pall. LuaJIT v2.1 Source: `src/lj_cdata.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.h)

[6] Mike Pall. LuaJIT v2.1 Source: `src/lj_cdata.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c)

[7] Mike Pall. LuaJIT v2.1 Source: `src/lj_cconv.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.h)

[8] Mike Pall. LuaJIT v2.1 Source: `src/lj_cconv.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cconv.c)

[9] Mike Pall. LuaJIT v2.1 Source: `src/lj_carith.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_carith.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_carith.c)

[10] Mike Pall. LuaJIT v2.1 Source: `src/lib_ffi.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_ffi.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_ffi.c)

[11] Mike Pall. LuaJIT v2.1 Source: `src/lj_crecord.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c)

[12] Mike Pall. LuaJIT v2.1 Source: `src/lj_obj.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[13] Mike Pall. LuaJIT v2.1 Source: `src/lj_opt_fold.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)

[14] Mike Pall. LuaJIT v2.1 Source: `src/lj_opt_mem.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)

[15] Mike Pall. LuaJIT v2.1 Source: `src/lj_opt_sink.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_sink.c)

[16] Mike Pall. LuaJIT v2.1 Source: `src/lj_asm_x86.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[17] Mike Pall. LuaJIT v2.1 Source: `src/lj_gc.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)

[18] OpenResty. `openresty/luajit2` v2.1-20261117: `src/lj_ctype.h` (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ctype.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ctype.h)

[19] OpenResty. `lua-resty-core`: `lib/resty/core/base.lua` (2026) [https://github.com/openresty/lua-resty-core/blob/master/lib/resty/core/base.lua](https://github.com/openresty/lua-resty-core/blob/master/lib/resty/core/base.lua)

[20] Mike Pall. LuaJIT Official Documentation: FFI Library (2026) [https://luajit.org/ext_ffi.html](https://luajit.org/ext_ffi.html)

[21] Mike Pall. LuaJIT Official Documentation: FFI Tutorial (2026) [https://luajit.org/ext_ffi_tutorial.html](https://luajit.org/ext_ffi_tutorial.html)

[22] Mike Pall. LuaJIT Official Documentation: FFI API Functions (2026) [https://luajit.org/ext_ffi_api.html](https://luajit.org/ext_ffi_api.html)

[23] Mike Pall. LuaJIT Official Documentation: FFI Semantics (2026) [https://luajit.org/ext_ffi_semantics.html](https://luajit.org/ext_ffi_semantics.html)

[24] fffonion & Mike Pall. LuaJIT Issue #676: FFI typedefs of functions (not function pointers) (2021) [https://github.com/LuaJIT/LuaJIT/issues/676](https://github.com/LuaJIT/LuaJIT/issues/676)

[25] Sergey Kaplun (Buristan). LuaJIT Issue #1114: `cp->packstack` buffer overflow in `cp_pragma()` (2023) [https://github.com/LuaJIT/LuaJIT/issues/1114](https://github.com/LuaJIT/LuaJIT/issues/1114)

[26] Tarantool Team. Tarantool Issue #9339: `[svace] buffer overflow at third_party/luajit/src/lj_cparse.c:1781` (2023) [https://github.com/tarantool/tarantool/issues/9339](https://github.com/tarantool/tarantool/issues/9339)

[27] Mike Pall. LuaJIT Commit `433d7e8d8d`: FFI: Fix pragma push stack limit check and throw on overflow (2023) [https://github.com/LuaJIT/LuaJIT/commit/433d7e8d8d182f44e88b5cfdc4b2d3026469dfb7](https://github.com/LuaJIT/LuaJIT/commit/433d7e8d8d182f44e88b5cfdc4b2d3026469dfb7)

[28] Huang Haiyang (haiyang4). LuaJIT Issue #1451: heap-buffer-overflow in `lj_cconv_tv_bf` with packed bitfield struct (2026) [https://github.com/LuaJIT/LuaJIT/issues/1451](https://github.com/LuaJIT/LuaJIT/issues/1451)

[29] Mike Pall. LuaJIT Commit `e4c7d8b380`: FFI: Shrink container of packed bitfield (2026) [https://github.com/LuaJIT/LuaJIT/commit/e4c7d8b38040518d42599eef8ddb5e67aa967a9c](https://github.com/LuaJIT/LuaJIT/commit/e4c7d8b38040518d42599eef8ddb5e67aa967a9c)

[30] Mike Pall. LuaJIT Commit `cc96ab9d51`: FFI: Fix dangling reference to CType. Improve checks (2022) [https://github.com/LuaJIT/LuaJIT/commit/cc96ab9d513582703f8663a8775a935b56db32b7](https://github.com/LuaJIT/LuaJIT/commit/cc96ab9d513582703f8663a8775a935b56db32b7)

---

上一篇：[LJT-14｜垃圾回收与内存分配器｜lj_alloc（dlmalloc 变体）、低 2 GiB mmap 约束与 GC64 内存治理](./14-lj-alloc-mmap-memory-arena.md) · [目录](./README.md) · 下一篇：[LJT-16｜FFI 跨语言与 C 类型系统｜FFI C 调用 ABI、JIT 内联消除封箱与 C Callback 性能陷阱](./16-ffi-ccall-callbacks-jit-inlining.md)
