# LJT-16｜FFI 跨语言与 C 类型系统｜FFI C 调用 ABI、JIT 内联消除封箱与 C Callback 性能陷阱

> 传统脚本虚拟机的跨语言调用需付两笔过路费：虚拟栈封箱搬运税与打断 JIT 的边界税。LuaJIT 2.1 FFI 将这两笔税压缩成不对称的两极：正向从 Lua 调用 C 时，`lj_crecord.c` 与后端汇编器能把符号地址折成立即数，直接发射单条 `call rel32` 或 `bl` 并下沉返回值封箱；反向由 C 通过函数指针回调 Lua 时，`lj_ccallback.c` 却受限于单页静态可执行蹦床表、显式槽位释放与禁止跨 JIT 重入的硬边界，疏漏即演变为 `too many callbacks` 或不可恢复的 `bad callback` 进程崩溃。

## 导读 · 先给结论

[LJT-15](./15-ffi-ctype-cdata-cparser.md) 拆解了 FFI 的静态半壁江山——`ffi.cdef` 解析器、`CTState->tab` 类型描述表与 `GCcdata` 布局。类型系统落地之后，运行时仍需回答四个核心问题：符号名怎样映射为机器地址并避开重复 `dlsym`、不同 CPU 架构的 ABI 寄存与栈槽如何对齐、Trace JIT 如何消除 `CCallState` 与封箱、以及为何方向反转（C 调 Lua）后整套性能模型骤然翻面。

对照官方 LuaJIT 2.1（commit `b82d612fe6`）与 OpenResty `openresty/luajit2`（`v2.1-20261117`）一手源码及 `calc/16.py` 复算结果，核心结论如下：

- **冷热分离的符号缓存**：`src/lj_clib.c` 以 16 B `CLibrary`（嵌于 48 B `GCudata`，共 64 B）管理 `dlopen`/`dlsym` 与 `cl->cache`；冷路径一次 `dlsym` 封为 24 B `GCcdata` 入表，热路径 `recff_clib_index` 发射 `IR_KGC` 经 `lj_opt_fold.c` 折成编译期常量，循环内零 `dlsym`、零查表。
- **解释器通用打包器覆盖三平台 ABI，但自带固定清零税**：`src/lj_ccall.h` 与 `src/lj_ccall.c` 在 C 栈构造 `CCallState`（System V AMD64 占 448 B、Windows x64 占 368 B、ARM64 AAPCS64 占 400 B），每调固定 `memset` 96–176 B 寄存数组并经 `lj_vm_ffi_call` 装载硬件寄存器；三平台共享 31 槽（248 B）溢出栈区，按值结构体在八字节拆分、HFA 浮点聚合与隐藏指针拷贝间差异悬殊。
- **JIT `IR_CALLXS` 直发原生调用，同时守四道回退门禁**：`src/lj_crecord.c` 将标量与指针串为 `IR_CARG` 树并生成 `IR_CALLXS`，后端在 ±2 GiB（x86-64）或 ±128 MiB（ARM64）跳距内直发 `call rel32`/`bl`，把 10 ns C 函数的单次桥接从 Lua/C API 的约 95 ns 压至约 4 ns（整趟提速 7.50 倍），配合 `IR_CNEWI` 下沉零堆分配；按值结构体/复数/向量、参数数达 32、`ffi.errno(val)` 写操作及黑名单函数均中止回退。
- **C Callback 为单页静态有限资源，GC 永不自动回收**：`src/lj_ccallback.c` 一次性 `mmap` `LJ_PAGESIZE * LJ_NUM_CBPAGE` 字节并 `mprotect` 锁为 `PROT_READ|PROT_EXEC`，永不扩容；默认单页在 x86-64 GC64 仅容 896 槽、开 Intel CET IBT（`ENDBR64`）腰斩至 448 槽，ARM64 16 KiB 页容 2,044 槽（开 BTI 降为 1,362 槽）。闭包强引用在 `cts->miscmap`，漏调 `cb:free()` 即抛 `too many callbacks`。
- **C 回调不可跨 JIT 重入，亦不可跨边界挂起**：`lj_ccallback_enter` 检到 `tvref(g->jit_base)` 非空时直接 `g->panic(L)` + `exit(EXIT_FAILURE)` 报 `bad callback`；自动黑名单存在「预热期未触发回调」盲区，防线是对包裹函数一次性调用 `jit.off(wrapper)`，热路径则优先用 Pull 迭代器彻底取代 Push 回调。

![跨语言演进：从C API封箱到JIT直呼与回调红线](assets/16-ffi-ccall-callbacks-jit-inlining/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | 符号解析与缓存：`ffi.C`、`ffi.load`、`dlopen`/GNU ld 脚本与 `dlclose` 风险 | `lj_clib.h`、`lj_clib.c`、`lib_ffi.c` | `fig-02` |
| 第 2 章 | 解释器通用 ABI 打包：`CCallState`、三平台调用约定、`ccall_classify_struct` 与蹦床 | `lj_ccall.h`、`lj_ccall.c`、`vm_x64.dasc`、`vm_arm64.dasc` | `fig-03`、`fig-04` |
| 第 3 章 | JIT 内联：`recff_clib_index`、`IR_CALLXS`/`IR_CARG`、常量折叠、Sinking 与回退 | `lj_crecord.c`、`lj_opt_fold.c`、`lj_asm_x86.h`、`lj_asm_arm64.h` | `fig-05`、`fig-06` |
| 第 4 章 | C Callback：静态蹦床页容量、槽位泄漏、`jit_base` 崩溃与黑名单盲区 | `lj_ccallback.h`、`lj_ccallback.c`、`lib_ffi.c`、`lj_cconv.c` | `fig-07`、`fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 16 Worker 网关热路径改造示意算例 | `lua-resty-openssl#25`、`neovim#14487`/`LuaJIT#699`、`LuaJIT#1357/#1455` | `fig-09` |
| 第 6 章 | 12 条 FFI C 调用、ABI 对齐与 C Callback 生产治理 Runbook 清单 | 符号缓存、`-jv` 核验、CET/ARM64 槽位、`jit.off(fn)` 门禁 | 12 条检查项 |

---

## 1. 符号加载与命名空间缓存：ffi.C、ffi.load 与 lj_clib.c

执行 `ffi.C.memcpy` 或 `lib.EVP_DigestUpdate` 时，虚拟机首要解决的课题是把字符串名字解析为进程地址空间内的真实 C 符号，且避免在高频循环里反复陷入动态链接器。LuaJIT 将这套职责收敛在 434 行的 `src/lj_clib.c` 与 29 行的 `src/lj_clib.h` 中 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_clib.h) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_clib.c)。

### 1.1 `CLibrary` 布局、`ffi.C` 默认命名空间与多平台加载器

`ffi.C` 与 `ffi.load()` 返回值均是挂有 `ffi_clib` 元表的 `userdata`，底层封装 `struct CLibrary`（`src/lj_clib.h:14-20`）：

```c
/* LuaJIT/src/lj_clib.h:14-20 */
#define CLNS_INDEX  ((1u<<CT_FUNC)|(1u<<CT_EXTERN)|(1u<<CT_CONSTVAL))

typedef struct CLibrary {
  void *handle;     /* 动态链接器不透明句柄（dlopen / HMODULE / CLIB_DEFHANDLE） */
  GCtab *cache;     /* 已解析符号缓存表，锚定于 ud->env 防 GC 误收 */
} CLibrary;
```

`clib_new()`（`src/lj_clib.c:399-410`）先建空哈希表 `t`，再调 `lj_udata_new(L, sizeof(CLibrary), t)` 将其挂作 `ud->env`，标记 `ud->udtype = UDTYPE_FFI_CLIB` 并绑上 `ffi_clib` 元表 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_ffi.c)。在 LP64 + GC64 下，`sizeof(CLibrary) = 16 B`，连同 48 B `GCudata` 头共占 64 B，`cl->cache` 借 `ud->env` 天然接入 GC 标记链。

各 OS 下 `ffi.C` 的默认句柄 `CLIB_DEFHANDLE` 与 `ffi.load` 行为对照如下 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_clib.c) [[22]](https://man7.org/linux/man-pages/man3/dlopen.3.html) [[23]](https://man7.org/linux/man-pages/man3/dlsym.3.html)：

| 运行平台 | `CLIB_DEFHANDLE` | `ffi.C` 检索范围 | `ffi.load(name, global)` 行为 |
|---|---|---|---|
| Linux (`LJ_TARGET_DLOPEN`) | `RTLD_DEFAULT`（通常为 `NULL`） | 主程序导出符号（需 `-Wl,-E`）及 `RTLD_GLOBAL` 共享库 | 补 `lib` 前缀与 `.so`；默认 `RTLD_LAZY \| RTLD_LOCAL`，第二参为真切 `RTLD_GLOBAL` |
| macOS / BSD | `RTLD_DEFAULT`（`(void *)-2`） | 主程序与全局 dylib / so 符号空间 | 补 `lib` 与 `.dylib`（BSD 为 `.so`）；含 `/` 路径跳过补缀 |
| Windows (`LJ_TARGET_WINDOWS`) | `(void *)-1` 哨兵 | 按序延迟初始化 6 槽 `clib_def_handle[]`：EXE、DLL、CRT（`&_fmode`）、`kernel32`、`user32`、`gdi32` | 无 `/`、`\`、`.` 时补 `.dll`，`LoadLibraryExA` 前后保存/恢复 `GetLastError()` |

POSIX 路径还内置了 `clib_resolve_lds()`（`src/lj_clib.c:95-132`）应对 Linux 发行版常见障碍：Debian/Ubuntu/RHEL 上的 `/usr/lib/.../libc.so` 往往是 `/* GNU ld script` 文本脚本而非 ELF，`dlopen` 会失败并返回带路径的 `dlerror()`。`clib_loadlib()` 截出路径扫描 `GROUP(...)` 或 `INPUT(...)` 中的真实 `.so` 名（如 `libc.so.6`）重试一次 `dlopen`，使 `ffi.load("c")` 在各发行版下稳定工作。

OpenResty 线上若出现 `ffi.C` 报 `undefined symbol`，常见根因是自定义编译 Nginx 时遗漏 `-Wl,-E`（`-rdynamic`）或错误 `strip` 了 `.dynsym`，导致 `ngx_http_lua_ffi_*` 未进入全局动态符号表。

### 1.2 `lj_clib_index` 缓存链路、符号重定向与 `dlclose` 悬空陷阱

Lua 访问 `cl[name]` 进入元方法 `ffi_clib___index`（`src/lib_ffi.c:373-391`），再由 `lj_clib_index()`（`src/lj_clib.c:342-394`）执行冷热分流：

```c
/* LuaJIT/src/lj_clib.c:342-394 精简主干 */
TValue *lj_clib_index(lua_State *L, CLibrary *cl, GCstr *name)
{
  TValue *tv = lj_tab_setstr(L, cl->cache, name);
  if (LJ_UNLIKELY(tvisnil(tv))) {
    CTState *cts = ctype_cts(L);
    CType *ct;
    CTypeID id = lj_ctype_getname(cts, &ct, name, CLNS_INDEX);
    if (!id) lj_err_callerv(L, LJ_ERR_FFI_NODECL, strdata(name));
    if (ctype_isconstval(ct->info)) {
      ... /* 枚举/const 整数直接填 TValue，零 dlsym */
    } else {
      const char *sym = clib_extsym(cts, ct, name);   /* 支持 __asm__ 重定向 */
      void *p = clib_getsym(cl, sym);
      if (!p) clib_error(L, "cannot resolve symbol " LUA_QS ": %s", sym);
      GCcdata *cd = lj_cdata_new(cts, id, CTSIZE_PTR); /* 16 B 头 + 8 B 指针 = 24 B */
      *(void **)cdataptr(cd) = p;
      setcdataV(L, tv, cd);
      lj_gc_anybarriert(L, cl->cache);
    }
  }
  return tv;
}
```

四项源码细节直接关乎生产正确性：

1. **命名空间隔离与 `CTA_REDIR` 重定向**：`CLNS_INDEX` 仅匹配 `CT_FUNC`、`CT_EXTERN`、`CT_CONSTVAL`，不与同名 `struct` 冲突。声明带有 `asm("real_sym")` 时，`clib_extsym()` 读取 `ct->sib` 上的 `CTA_REDIR` 属性改查真实符号名 [[17]](https://luajit.org/ext_ffi_api.html)；32 位 Windows 查符号失败后还按 `@sym@N` / `_sym@N` 重试 `fastcall`/`stdcall` 修饰名。
2. **函数与外部变量的差异化读取**：对 `CT_FUNC`，`ffi_clib___index` 直接返回缓存里的 24 B `GCcdata`（GC64 下 `lj_alloc` 占 32 B 槽）；对 `CT_EXTERN`，缓存保存全局变量地址，每次读由 `ffi_clib___index` 解引用转换，每次写由 `ffi_clib___newindex` 校验无 `CTF_CONST` 后直写原地址，保证与 C 侧状态即时同步。
3. **热路径零查表**：函数 `GCcdata` 写入 `cl->cache` 后，解释器仅剩单次字符串哈希查找；进入 Trace 录制后，`recff_clib_index()` 将其提升为常量 `IR_KGC`，后续折叠成机器码立即数。
4. **`ffi_clib___gc` 的 `dlclose` 悬空风险**：`CLibrary` 挂有 `__gc` 终结器 `ffi_clib___gc`（`src/lib_ffi.c:418-424`），当 `ffi.load()` 返回的句柄失去引用被回收时，自动执行 `dlclose(cl->handle)`（`CLIB_DEFHANDLE` 跳过）。若写下 `local fn = ffi.load("foo").bar` 而丢弃库句柄，GC 触发 `dlclose` 卸载 `.so` 代码段后，`fn` 以及 Trace 中已折叠进机器码的常量地址全部变为悬空指针，下次调用即 `SIGSEGV`。工程实践需要将 `ffi.load()` 句柄锚定在模块级 `local` upvalue 中。

![ffi.C符号解析：冷路径dlsym缓存与热路径常量折叠](assets/16-ffi-ccall-callbacks-jit-inlining/fig-02.svg)

---

## 2. 解释器通用 ABI 打包器：CCallState、三平台调用约定与按值结构体分类

未达热度阈值或命中 JIT 回退条件时，`cd(...)` 经 `ffi_meta___call` 进入 `lj_ccall_func(L, cd)`（`src/lj_ccall.c:1225-1261`）[[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccall.c)。LuaJIT 不依赖外部 `libffi`，仅靠约 1,260 行 C 代码与每架构 40–55 行 DynASM 汇编实现全平台 ABI 调用。

### 2.1 `CCallState` 布局与三平台硬件寄存器契约

解释器调用分两段完成：先由 `ccall_set_args()` 在当前 C 栈上把实参按目标 ABI 排进 `CCallState cc`，再交由手写汇编蹦床 `lj_vm_ffi_call(&cc)` 一次性装载物理寄存器与溢出栈、执行间接 `call`/`blr`，返回后再将结果寄存回写 `cc` 供 `ccall_get_results()` 转为 `TValue` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccall.h)：

```c
/* LuaJIT/src/lj_ccall.h:161-189 */
#define CCALL_NUM_STACK     31
#define CCALL_SIZE_STACK    (CCALL_NUM_STACK * CTSIZE_PTR)  /* 64 位下 248 B */

typedef LJ_ALIGN(CCALL_ALIGN_CALLSTATE) struct CCallState {
  void (*func)(void);       /* 目标 C 函数地址 */
  uint32_t spadj;           /* 蹦床向下调整的栈字节数 */
  uint8_t nsp;              /* 拷贝到原生栈的字节数 */
  uint8_t retref;           /* 返回值是否通过隐藏指针按引用写回 */
#if LJ_TARGET_X64
  uint8_t ngpr;             /* 已用 GPR 参数计数 */
  uint8_t nfpr;             /* 已用 FPR 参数计数（SysV 变参传入 %al） */
#elif LJ_TARGET_ARM64
  void *retp;               /* 大结构体返回地址，由蹦床装入 x8 */
#endif
  FPRArg fpr[CCALL_NUM_FPR];/* 浮点/向量寄存槽 */
  GPRArg gpr[CCALL_NUM_GPR];/* 整数/指针寄存槽 */
  GPRArg stack[CCALL_NUM_STACK]; /* 溢出栈槽（固定 31 槽） */
} CCallState;
```

按 `calc/16.py` 对齐核算三大 64 位平台的 `CCallState` 几何参数 [[18]](https://gitlab.com/x86-psABIs/x86-64-ABI) [[19]](https://github.com/ARM-software/abi-aa/blob/main/aapcs64/aapcs64.rst) [[21]](https://learn.microsoft.com/en-us/cpp/build/x64-calling-convention)：

| 维度 | System V AMD64（Linux/macOS x64） | Windows x64（LLP64） | ARM64 AAPCS64（Linux/macOS） |
|---|---|---|---|
| 整数参数寄存器（`CCALL_NARG_GPR`） | 6 个：`rdi, rsi, rdx, rcx, r8, r9` | 4 个：`rcx, rdx, r8, r9`（按位互斥） | 8 个：`x0 .. x7` |
| 浮点参数寄存器（`CCALL_NARG_FPR`） | 8 个：`xmm0 .. xmm7`（每槽 16 B） | 4 个：`xmm0 .. xmm3`（每槽 16 B） | 8 个：`d0 .. d7`（每槽 8 B） |
| 返回寄存器（`NRET_GPR / NRET_FPR`） | 2 GPR（`rax, rdx`）/ 2 FPR（`xmm0, xmm1`） | 1 GPR（`rax`）/ 1 FPR（`xmm0`） | 2 GPR（`x0, x1`）/ 4 FPR（`d0..d3`）+ `x8` |
| `sizeof(CCallState)`（含对齐） | 448 B（对齐 16 B，头 16+fpr 128+gpr 48+stk 248+pad 8） | 368 B（对齐 16 B，头 16+fpr 64+gpr 32+stk 248+pad 8） | 400 B（对齐 8 B，头 24+fpr 64+gpr 64+stk 248） |
| 每次调用固定 `memset` 清零 | 176 B（`gpr` 48 + `fpr` 128） | 96 B（`gpr` 32 + `fpr` 64） | 128 B（`gpr` 64 + `fpr` 64） |
| 溢出栈上限与最大标量参 | 31 槽（248 B）；解释器最多 45 参 | 31 槽（248 B）；解释器最多 35 参 | 31 槽（248 B）；解释器最多 47 参 |
| `SPS_FREE / EXTRA` 与零栈参 `spadj` | `1 / 0`；`spadj = 8 B` | `1 / 4`；`spadj = 40 B`（含 32 B shadow） | `0 / 0`；`spadj = 0 B` |

`ccall_set_args()` 开头调用 `memset` 清零 `cc->gpr` 与 `cc->fpr`（`src/lj_ccall.c:989-992`），避免 `ffi.cdef` 漏写参数时被调 C 函数读到栈垃圾引发不可复现崩溃；这份 96–176 B 的防御性清零也是解释器路径难以消除的固定成本。

对比 OpenResty `openresty/luajit2`（`v2.1-20261117`）与上游 `LuaJIT/LuaJIT`（`b82d612fe6`）：两仓在 x86-64 与 ARM64 上的 FFI 调用代码完全一致，OpenResty 的差异仅在于为 PPC64 ELFv2 与 s390x 增补了 ABI 宏与蹦床分支 [[14]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ccall.h)。

![CCallState内存剖面：三平台ABI寄存与栈槽](assets/16-ffi-ccall-callbacks-jit-inlining/fig-03.svg)

### 2.2 `ccall_classify_struct`：三平台按值结构体分类规则与暗礁

按值传递或返回 C 结构体是跨平台 ABI 差异最剧烈的区域，`src/lj_ccall.c` 为三套主流 64 位架构分别实现了独立分类器：

**1. System V AMD64（`src/lj_ccall.c:629-731`）：八字节拆分与 `INT` 优先**

不超过 16 B 的结构体按偏移切为两个 8 B 单元 `rcl[0]`/`rcl[1]`，递归遍历字段与定长数组：

```c
/* LuaJIT/src/lj_ccall.c:630-654 精简逻辑 */
#define CCALL_RCL_INT  1
#define CCALL_RCL_SSE  2
#define CCALL_RCL_MEM  4

static void ccall_classify_ct(CTState *cts, CType *ct, int *rcl, CTSize ofs)
{
  if (ctype_isarray(ct->info)) {
    for (eofs = 0; eofs < asz; eofs += esz)
      ccall_classify_ct(cts, cct, rcl, ofs + eofs);
  } else if (ctype_isstruct(ct->info)) {
    ccall_classify_struct(cts, ct, rcl, ofs);
  } else {
    int cl = ctype_isfp(ct->info) ? CCALL_RCL_SSE : CCALL_RCL_INT;
    if ((ofs & (ct->size - 1))) cl = CCALL_RCL_MEM; /* 非自然对齐归内存类 */
    rcl[(ofs >= 8)] |= cl;
  }
}
```

- **合并优先级与非对齐退栈**：尺寸 `> 16 B` 或存在非对齐字段（如 `packed struct { char c; int i; }` 中 `i` 偏移为 1）直接归 `CCALL_RCL_MEM` 压栈（返回走隐藏首参 `rdi`）。同一 8 B 内混有整数与浮点（`struct { int a; float b; }`）时，`INT` 压过 `SSE`，整块进 1 个 GPR。
- **跨八字节裂变与原子溢出**：`struct { int a; double b; }`（16 B）拆成 `rcl[0]=INT`、`rcl[1]=SSE`，分入 1 GPR 与 1 XMM；若剩余 GPR 或 XMM 任一类不足，`ccall_struct_reg()` 不消费寄存器并回退，整块 16 B 原子转放 `cc->stack[]` 并按字段对齐。

**2. ARM64 AAPCS64（`src/lj_ccall.c:782-857`）：HFA 同质浮点聚合与 `x8` 独立返回**

- **HFA 识别**：通过 `while (ctype_isarray(sct->info))` 递归剥离一维与多维数组（遇零长数组即 `goto noth` 排除 HFA）；当全部成员为同宽浮点（全 `float` 4 B 或全 `double` 8 B）且总数 `n <= 4` 时，即便总尺寸达 32 B（`struct { double a[4]; }`），仍直接拆入连续 `s0..s3` 或 `d0..d3`。因 `cc->fpr[]` 槽宽为 8 B，`float` HFA 在 `lj_ccall.c:1159-1163` 倒序铺入各槽低 32 位，返回时再于 `CCALL_HANDLE_STRUCTRET2` 拼回紧凑布局。
- **非 HFA 与隐式拷贝**：尺寸 `<= 16 B` 进 1–2 GPR（Linux ELF 自然对齐 `> 8 B` 时对齐偶数 GPR 对）；`> 16 B` 并非压栈，而是调用 `lj_cdata_new(cts, did, sz)` 分配临时 `GCcdata` 副本并把地址传入单个 GPR（引入额外堆分配与 `gcsteps++`）。大结构体按值返回时由 `cc->retp` 装入专用寄存器 `x8`，不占 `x0` [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)。
- **Apple ARM64 偏离（`CCALL_PACK_STACKARG = 1`）**：macOS/iOS ARM64 栈上固定标量参数按自然宽度紧凑打包（1/2/4 B），而所有可变参（`isva == 1`）一律不进寄存器、全部落入 8 B 对齐栈槽 [[20]](https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms)。

**3. Windows x64（`src/lj_ccall.c:99-134`）：1/2/4/8 B 白名单与严格位置槽**

Windows x64 仅允许尺寸恰好为 1、2、4、8 B 的结构体按值进单个 GPR，其余尺寸（包括 5 B、12 B、16 B）一律通过 `lj_cdata_new` 拷贝临时副本按指针传递或经隐藏首参 `rcx` 返回；前 4 参位置严格互斥共用 `ngpr`，可变参前 4 槽须在 GPR 与 XMM 双向镜像。

![三平台按值结构体分类：八字节、HFA与隐藏引用](assets/16-ffi-ccall-callbacks-jit-inlining/fig-04.svg)

### 2.3 汇编蹦床 `lj_vm_ffi_call`、栈对齐算式与可变参推断

`ccall_set_args()` 末尾按如下算式计算汇编蹦床的栈调整字节数 `cc->spadj`（`src/lj_ccall.c:1176-1180`）：

$$
\text{spadj} = (\text{SPS\_FREE} + \text{SPS\_EXTRA}) \times 8 + \begin{cases} 0, & \text{nsp} \le 8 \cdot \text{SPS\_FREE} \\ \lceil (\text{nsp} - 8 \cdot \text{SPS\_FREE}) / 16 \rceil \times 16, & \text{nsp} > 8 \cdot \text{SPS\_FREE} \end{cases}
$$

在 System V AMD64（`SPS_FREE=1`, `SPS_EXTRA=0`）下，进入 `lj_vm_ffi_call`（`src/vm_x64.dasc:2864-2919`）时返回地址 8 B 加序言 `push rbp; push rbx` 16 B 使 `rsp` 距 16 B 边界差 8 B；因此 `nsp = 0` 或 `8` 时 `spadj` 均为 8 B（顺带免费提供 1 个栈槽），`nsp = 16` 或 `24` 时 `spadj = 24 B` [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)。Windows x64 叠加 32 B shadow space，零栈参 `spadj = 40 B`。装载寄存前，x64 蹦床的 `movzx eax, byte CCSTATE->nfpr` 同时完成「按需跳过 `xmm` 加载」与「按 SysV ABI 置可变参浮点计数 `%al`」两件事。

`vm_x64.dasc:2919` 与 `vm_arm64.dasc:2370` 均注有硬约束：`vm_ffi_call` 须位于目标文件末尾。因其运行期动态 `sub rsp, rax` 变长建栈，`buildvm` 需为其单独生成基于帧指针 `rbp`/`fp` 的 `.eh_frame` / Mach-O 展开表项，保证 C++ 异常或回调错误展开能安全穿越蹦床。

可变参推断由 `lj_ccall_ctid_vararg()`（`src/lj_ccall.c:942-967`）承担：Lua `number` 与 `float` `cdata` 均提升为 `double`，字符串转 `const char *`，数组衰变指针，布尔转 `bool`，其余转 `void *`；传整型给 `printf("%d", ...)` 需显式 `ffi.new("int", v)`，否则默认按 `double` 进 XMM 导致读错；按值传结构体给变参则被衰变为指针并留注 NYI [[16]](https://luajit.org/ext_ffi_semantics.html)。

---

## 3. JIT 内联录制：IR_CALLXS、常量地址折叠、Allocation Sinking 与回退边界

高频网关请求难以承受每次调用 176 B `CCallState` 清零与 `CType` 链表遍历。LuaJIT 通过 `src/lj_crecord.c`、在线折叠 `src/lj_opt_fold.c` 与后端汇编器协同，将符合条件的 FFI C 调用压榨为原生机器码直呼 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c) [[15]](https://luajit.org/ext_ffi.html)。

### 3.1 从 `ffi.C.foo(x)` 到单条 `call rel32`：四步折叠全链路

以热循环调用 `ffi.C.crc32(acc, buf, len)` 为例，Trace 录制历经四步：

1. **符号常量化（`recff_clib_index`，`src/lj_crecord.c:1632-1674`）**：检查 `cl->cache` 命中（未命中则抛 `LJ_TRERR_NOCACHE` 回退解释器执行一次 `dlsym` 填表，下轮重录即命中），对动态键发射 `IR_EQ` 守卫（字面量键直接被 FOLD 消除），将缓存中的 24 B `GCcdata` 发射为常量 `IR_KGC`。外部变量 `CT_EXTERN` 则直接折成指针常量并生成 `IR_XLOAD`/`IR_XSTORE`。
2. **函数地址折叠与黑名单校验（`crec_call`，`src/lj_crecord.c:1266-1335`）**：校验 `CTypeID` 守卫（常量 `IR_KGC` 由 `fload_cdata_typeid_kgc` 零指令折掉）；将函数指针右移 2 位并与 `U64x(800000000, 00000000)` 按位或后作为非正规双精度数键查 `cts->miscmap` 黑名单（源码该宏高位误多写 1 个零致 64 位左移归零，但 `ptr >> 2` 作为极小正非正规 `double` 仍不会与 `cts->miscmap` 中整数回调槽号及负 `-CTypeID` 键冲突），命中则抛 `LJ_TRERR_BLACKL`；随后发射 `IR_FLOAD(IRFL_CDATA_PTR)`，触发 `src/lj_opt_fold.c:2344` 的 `fload_cdata_int64_kgc` 规则，当场读取不可变函数指针并折叠为编译期常量 `IR_KINT64` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。
3. **参数拆箱与 `IR_CARG`/`IR_CALLXS`（`crec_call_args`，`src/lj_crecord.c:1123-1241`）**：经 `crec_ct_tv()` 直接把实参转为原生 SSA 标量，彻底跳过 `lua_State` 虚拟栈与 `CCallState`。Lua 字符串转 `const char *` 时刻意用 `IR_ADD(str, sizeof(GCstr))` 而非 `STRREF`（源码注释防与 `SNEW` 折叠丢失尾部 `\0`）；来自前序 `IR_CNEWI` 的 64 位整数或指针实参经 `fload_cdata_ptr_int64_cnew` 直接拿到裸寄存值；所有参数串成左倾二叉树 `IR_CARG`，收口为 `IR_CALLXS`（变参及 x86 非 `cdecl` 另把 `CTypeID` 绑在 `op2` 的 `IR_CARG` 中）。
4. **后端机器码发射（`asm_callx` / `asm_gencall`）**：x86-64 下 `asm_callx_func()`（`src/lj_asm_x86.h:737-786`）用 `jmprel_ok` 校验常量目标地址在 ±2 GiB 范围内时，直发 5 字节 `call rel32`（`0xe8`）；若动态库经 ASLR 映射超出 ±2 GiB，则将地址提升到非易失寄存（`RSET_GPR & ~RSET_SCRATCH`）经 LICM 外提到循环头，循环体内只剩 2–3 字节 `call r12` [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)。ARM64（`src/lj_asm_arm64.h:541-560`）在 ±128 MiB（26 位字偏移）内直发 4 字节 `bl`，超距装入 `x8..x30` 发 `blr`/`blraaz` [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)。`asm_gencall()` 通过 Register Hint 直接把上游计算结果排入 ABI 参数寄存（`rdi..r9`/`xmm0..7` 或 `x0..x7`/`d0..d7`），SysV 变参自动补发 `mov al, nfpr`，Windows x64 变参以 `movd`/`movq` 镜像。

![IR_CALLXS链路：折叠地址直发call rel32](assets/16-ffi-ccall-callbacks-jit-inlining/fig-05.svg)

### 3.2 返回值零封箱、Allocation Sinking 与 `IR_CALLXS` 别名屏障

返回 `int32_t`、`double` 或 `void` 时零堆对象分配；返回 `int64_t`/`uint64_t`、指针或枚举时，`crec_call` 发射 `IR_CNEWI` 保持语义等价，但后续拆箱由 `fload_cdata_ptr_int64_cnew` 直接穿透，且只要该对象未逃出 Trace，Allocation Sinking（[LJT-10](./10-allocation-sinking-snapshot-exit.md)）就会完全消除堆分配，仅在 Side Exit 时由 `lj_snap_restore` 按需补造。

同时需留意 `IR_CALLXS` 带来的两项优化器边界：
- **传入指针标记逃逸（`src/lj_opt_sink.c:122-126`）**：`case IR_CALLXS:` 标记参数树 `ir->op1` 指向的分配对象为已逃逸。循环内 `ffi.new("struct T")` 后传给 C 函数无法下沉，热路径宜将复用出参缓冲提到循环外或池化。
- **别名分析硬屏障（`src/lj_opt_mem.c:865, 926`）**：`lj_opt_fwd_xload` 与 `lj_opt_dse_xstore` 均把搜索下界截断在 `J->chain[IR_CALLXS]`，防止 JIT 跨未知副作用的 C 调用误转发或消除 C 内存读写。

### 3.3 四类 JIT 回退边界、`ffi.errno()` 陷阱与跨路径成本对比

对照 `src/lj_crecord.c:1157-1335` 与 `1688-1694`，四类情况会中止录制并退回 `lj_ccall_func`：

1. **按值结构体、复数、向量或 > 8 B 标量**：`crec_call_args` 与 `crec_call` 仅放行 `CT_NUM`（≤ 8 B）、`CT_PTR`、`CT_ENUM` 与 `void`，其余一律抛 `LJ_TRERR_NYICALL`。增加 3 行薄 C 包装改为指针出参即可解锁 JIT。
2. **参数个数触顶 `CCI_NARGS_MAX = 32`**：JIT 参数数组上限固定为 32（Apple ARM64 变参还多占 1 槽哨兵），超限报 `LJ_TRERR_NYICALL`。
3. **`ffi.errno()` 读可录、写必 NYI 与易失覆写**：无参读 `ffi.errno()` 发射 `IRCALL_lj_vm_errno`（带 `CCI_NOFPRCLOBBER` 可录制），带参写 `ffi.errno(0)` 在 `recff_ffi_errno` 第 1691–1692 行直接抛 `LJ_TRERR_NYICALL` 打断外层 Trace。且 `errno` 为线程全局易失值，任何日志、表扩容或 `lj_alloc` `mmap` 都可能改写，读 `ffi.errno()` 需紧贴 C 调用失败判定后的第一行 [[16]](https://luajit.org/ext_ffi_semantics.html)。
4. **命中回调黑名单或 `bool` 非 Lua 调用帧**：黑名单抛 `LJ_TRERR_BLACKL`；`bool` 返回调用 `crec_snap_caller` 预造 `false` 快照，当 `J->framedepth <= 0` 时保守报 `LJ_TRERR_NYICALL`。

![FFI热路径决策：哪些C调用能进JIT、哪些必回退](assets/16-ffi-ccall-callbacks-jit-inlining/fig-06.svg)

下表由 `calc/16.py` 解析式桥接开销模型算得（3.0 GHz x86-64 单核，10 ns C 函数体，执行 1,000,000 次）：

| 调用路径 | 单次桥接开销 | 单次总耗时 | 100 万次总耗时 | 100 万次堆分配 | 相对 FFI JIT |
|---|---|---|---|---|---|
| Lua/C API（`lua_CFunction` 全量 NYI + 虚拟栈） | 95.0 ns | 105.0 ns | 105.0 ms | 0.00 MiB | 7.50× |
| FFI 解释器（`lj_ccall_func` + 176 B `memset`） | 68.0 ns | 78.0 ns | 78.0 ms | 0.00 MiB | 5.57× |
| FFI 解释器（返回 64 位整数/指针封箱 32 B chunk） | 82.0 ns | 92.0 ns | 92.0 ms | 30.52 MiB | 6.57× |
| FFI JIT `IR_CALLXS` + Sinking（直发 `call rel32`） | 4.0 ns | 14.0 ns | 14.0 ms | 0.00 MiB | 1.00× |
| FFI C Callback 单次往返（含拉黑调用方 C 函数） | 140.0 ns | 150.0 ns | 150.0 ms | 0.00 MiB | 10.71× |

OpenResty `lua-resty-core` 全面转向 FFI 的核心收益不仅是削去约 91 ns 单次桥接税，更在于消除 `lua_CFunction` 的 NYI 传染，让外层请求处理逻辑整段留驻 JIT Trace。

---

## 4. C Callback 静态蹦床机制、槽位泄漏与不可恢复重入红线

反向由 C 回调 Lua 时，C 库只握有一枚标准 8 B 裸函数指针，不携带 `global_State *` 与 Lua 闭包。`src/lj_ccallback.c`（839 行）以静态可执行机器码蹦床页填补这一鸿沟，代价是刚性槽位上限、手动资源回收与严苛的重入约束 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.h) [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.c)。

### 4.1 `CALLBACK_MCODE_SIZE` 静态页表与跨架构槽位算式

首次经 `ffi.cast("cb_t", fn)` 或函数指针实参隐式转换调用 `lj_ccallback_new()`（由 `src/lj_cconv.c:630` 触发）时，`callback_mcode_new(cts)`（`src/lj_ccallback.c:298-338`）一次性映射一块固定大小内存：

```c
/* LuaJIT/src/lj_def.h:74 & src/lj_ccallback.c:26 */
#define LJ_NUM_CBPAGE       1
#define CALLBACK_MCODE_SIZE (LJ_PAGESIZE * LJ_NUM_CBPAGE)
```

POSIX 路径先以 `PROT_READ|PROT_WRITE` 映射（macOS Hardened Runtime 启用 `LUAJIT_ENABLE_OSX_HRT` 时附 `MAP_JIT` 与 `pthread_jit_write_protect_np`），由 `callback_mcode_init()` 一次性写入全部跳转桩，刷新指令缓存后以 `mprotect(..., PROT_READ|PROT_EXEC)` 永久锁死 W^X，运行期绝不扩页，至 VM 销毁才 `munmap`。

为了在单页内塞入最多槽位，两大主力架构采用不同编码：

- **x86-64 分组短跳（`src/lj_ccallback.c:35-60, 126-166`）**：页首 8 B（`HEAD = 8`）存放 `lj_vm_ffi_callback` 地址，后续按 128 B 划组。标准配置下每槽仅 4 B（`mov al, slot_lo` 2 B + `jmp short` 2 B），每组 32 槽共享 19 B 组尾（净增 `GROUP = -2 + 1 + 2 + 10 + 6 = 17 B`，装入 `ah`、`rbp = &g` 并 `jmp [rip - ofs]`），组步长 145 B。4,096 B 单页排 $`\lfloor (4096 - 8) / 145 \rfloor = 28`$ 组，恰好 $`28 \times 32 = 896`$ 槽（余 28 B）。启用 Intel CET IBT（`LJ_ABI_BRANCH_TRACK = 1`）后，每槽前置 4 B `ENDBR64` 使单槽翻倍为 8 B、每组缩为 16 槽，总容量腰斩至 448 槽。
- **ARM64 公共头直跳（`src/lj_ccallback.c:65-101, 190-211`）**：页首 32 B 公共头加载 `x11 = target`、`x10 = g` 并 `br`/`braaz x11`，每槽仅 8 B（`movz w9, #slot; b page`）。`src/lj_arch.h:304` 设 ARM64 `LJ_PAGESIZE = 16384`，容量达 $`(16384 - 32) / 8 = 2{,}044`$ 槽（0 B 浪费）；启用 BTI（`bti c`）后 12 B/槽，降为 1,362 槽。Apple ARM64e 另经 `lj_ptr_sign`/`lj_ptr_strip` 完成 PAC 指针签验。

下表由 `calc/16.py` 镜像源码宏公式算得：

| 目标架构与构建配置 | 回调页（B） | 公共头（B） | 单槽（B） | `CALLBACK_MAX_SLOT` | 相对标准 x64 GC64 |
|---|---|---|---|---|---|
| x86-64 GC64（默认 `LJ_NUM_CBPAGE=1`） | 4,096 | 8 | 4（32 槽/组，步长 145 B） | 896 | 1.00×（基线） |
| x86-64 非 GC64（`LJ_GC64=0`） | 4,096 | 8 | 4（32 槽/组，步长 140 B） | 928 | +3.6% |
| x86-64 GC64 + Intel CET IBT（`ENDBR64`） | 4,096 | 8 | 8（16 槽/组，步长 145 B） | 448 | -50.0% |
| x86-64 GC64（重编 `LJ_NUM_CBPAGE=2`） | 8,192 | 8 | 4（56 组 × 32 槽） | 1,792 | 2.00× |
| x86-64 GC64（重编 `LJ_NUM_CBPAGE=4`） | 16,384 | 8 | 4（112 组 × 32 槽） | 3,584 | 4.00× |
| ARM64 Linux / macOS（`LJ_PAGESIZE=16384`） | 16,384 | 32 | 8（`movz` + `b`） | 2,044 | 2.28× |
| ARM64 + BTI（`LJ_ABI_BRANCH_TRACK=1`） | 16,384 | 32 | 12（`bti c` + `movz` + `b`） | 1,362 | 1.52×（较无 BTI -33.37%） |

签名层面，`callback_checkfunc()`（`src/lj_ccallback.c:793-823`）禁用可变参、按值结构体/复数/向量与 > 8 B 标量，并限制参数数至多为 `LUA_MINSTACK - 4 = 16` 个。

![回调蹦床页：x64分组896槽与ARM64直跳2044槽](assets/16-ffi-ccall-callbacks-jit-inlining/fig-07.svg)

### 4.2 槽位泄漏真相：GC 永不回收与 `:free()` / `:set()`

`callback_slot_new()`（`src/lj_ccallback.c:769-790`）从 `cts->cb.topid` 起扫描 `cts->cb.cbid[top] == 0`，写入 `CTypeID` 并推进 `topid`；若 `top >= CALLBACK_MAX_SLOT`，即抛 `LJ_ERR_FFI_CBACKOV`（`too many callbacks`）。随后 `lj_ccallback_new()` 将 Lua 闭包强引用存入 `cts->miscmap[slot]`。

GC 无法回收回调的根本原因是可见性断裂：GC 看不到 C 全局表、事件循环或 `SSL_CTX` 是否仍持有那枚 8 B 裸指针，擅自复用槽位会导致 C 侧触发旧指针时跳转到错误闭包。因此 LuaJIT 将 `ffi_callback` 元表挂在 `cts->miscmap[""]` 下（`src/lib_ffi.c:848-850`），提供两个显式管理原语 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_ffi.c)：

- **`cb:free()`（`src/lib_ffi.c:432-460`）**：经 `lj_ccallback_ptr2slot()` 逆算并回验槽号，将 `cts->miscmap[slot]` 置 `nil`、`cts->cb.cbid[slot]` 清零，并将 `cts->cb.topid` 回拨至 `min(slot, topid)` 供下一次 $`O(1)`$ 复用。
- **`cb:set(new_fn)`（`src/lib_ffi.c:462-466`）**：原地改写 `cts->miscmap[slot]` 并补写屏障，以固定 1 槽零泄漏切换回调逻辑。

直接把匿名函数传入 C 函数会绕过 Lua 变量，调用方根本拿不到调用 `:free()` 的句柄，每调一次永久泄漏 1 槽；规范做法是先 `local cb = ffi.cast("cb_t", fn)` 显式持有（长命复用，短命在 `pcall` 清理分支调 `cb:free()`）。

### 4.3 运行期往返、`jit_base` 致命崩溃、自动黑名单盲区与 `yield` 红线

C 侧触发回调后，执行流沿 `trampoline -> lj_vm_ffi_callback -> lj_ccallback_enter -> 解释器 -> cont_ffi_callback -> lj_ccallback_leave -> C` 往返：汇编先将全部参数寄存与原生栈指针转储到 168 B 的 `CTState->cb`，再进入核心守卫 `lj_ccallback_enter()`（`src/lj_ccallback.c:720-741`）：

```c
/* LuaJIT/src/lj_ccallback.c:720-741 */
lua_State * LJ_FASTCALL lj_ccallback_enter(CTState *cts, void *cf)
{
  lua_State *L = cts->L;
  global_State *g = cts->g;
  if (tvref(g->jit_base)) {
    setstrV(L, L->top++, lj_err_str(L, LJ_ERR_FFI_BADCBACK));
    if (g->panic) g->panic(L);
    exit(EXIT_FAILURE);
  }
  lj_trace_abort(g);  /* 绝不跨 C 回调录制 Trace */
  setgcref(g->cur_L, obj2gco(L));
  cframe_prev(cf) = L->cframe;
  setcframe_L(cf, L);
  cframe_errfunc(cf) = -1;
  cframe_nres(cf) = 0;
  L->cframe = cf;
  callback_conv_args(cts, L);
  return L;
}
```

这段源码钉死了生产使用 C Callback 的四条硬红线：

- **红线 1（JIT 重入即死）**：执行 JIT 机器码期间 `g->jit_base` 非空，Lua 栈值活在寄存器中尚未物化，连 `pcall` 都无法安全展开。命中此条件时 `lj_ccallback_enter()` 直接推入 `"bad callback"`、调用 `g->panic(L)` 并 `exit(EXIT_FAILURE)` 终止进程。
- **红线 2（自动黑名单存在静默预热盲区）**：`lj_ccall_func`（`src/lj_ccall.c:1240-1246`）调用前设 `cts->cb.slot = ~0u`，若回调执行则 `lj_ccallback_leave` 将其清零，返回后写入 `cts->miscmap` 拉黑。但若前 56 次调用恰好未触发回调，C 函数便逃过黑名单被编成 `IR_CALLXS`，等到第 10,000 次请求真正回调时直接撞上红线 1 进程暴毙。可靠防线是对调用该 C 函数的薄 Lua 包装执行一次 `jit.off(wrapper)` [[27]](https://github.com/LuaJIT/LuaJIT/issues/699)。
- **红线 3（不可跨回调 `yield` 或 Cosocket）**：`L->cframe = cf` 未置位最低位 `CFRAME_RESUME`（1），且栈上压入 `LJ_CONT_FFI_CALLBACK`；在回调内调 `coroutine.yield`、`ngx.sleep` 或 Cosocket 会被 `cframe_canyield` 拦截并抛 `attempt to yield across C-call boundary`。
- **红线 4（单线程独占与返回值高位清零）**：`CTState->cb` 为单 VM 单例且无锁，C 侧不可在后台 pthread 并发调 Lua 回调。另需留意 x86-64 返回 ≤ 32 位整数或 `bool` 时，2026-07 commit `859ad934bc` 在 `callback_conv_result`（`src/lj_ccallback.c:707-711`）补齐 64 位零扩展，修复了旧版 `gpr[0]` 高 32 位残留垃圾的问题。

![C回调重入状态机：逃逸黑名单触发jit_base崩溃](assets/16-ffi-ccall-callbacks-jit-inlining/fig-08.svg)

---

## 5. 典型故障与公开事故：回调耗尽、黑名单逃逸崩溃与跨平台 ABI 错位

以下三起公开事故分别对应 C 回调槽位泄漏、黑名单逃逸 `bad callback` 与跨平台按值结构体/变参 ABI 错位，末尾再以一则可复算示意算例汇总多 Worker 网关的收益核算。

### 5.1 【公开事故】Kong 网关与 lua-resty-openssl：TLS 配置热更新触发 passphrase_cb 回调槽位耗尽（2021）

- **事发背景与现象**：`fffonion/lua-resty-openssl` 是 OpenResty 与 Kong Gateway 的核心 TLS/加解密 FFI 库。2021 年上半年，生产中频繁下发含大量口令保护 PEM 私钥路由配置的 Kong 用户陆续遭遇 Worker 报 `too many callbacks`，导致后续依赖 FFI 回调的 TLS 校验与私钥解析全部失败 [[24]](https://github.com/fffonion/lua-resty-openssl/commit/e8aec4e3ceb4419e373938f9ad4b592efa43acfc) [[25]](https://github.com/fffonion/lua-resty-openssl/commit/f91202c57b826d935d831ec452d2b90fc33277fa)。
- **根因定位**：排查锁定两处泄漏。第一处（PR `#25` / commit `e8aec4e3`，2021-06-28）：`lib/resty/openssl/pkey.lua` 的 `load_pem_der(txt, opts, funcs)` 遍历多个 OpenSSL 解析函数探测密钥格式，循环体内每轮遇 `opts.passphrase_cb` 都重新执行 `passphrase_cb = ffi_cast("pem_password_cb", ...)` 覆盖旧变量，退出时仅释放最后一轮句柄，前面失败迭代的回调槽位全部滞留 `cts->cb.cbid[]` 与 `cts->miscmap`，迅速打满 x86-64 单页 896 槽（CET 下仅 448 槽）。第二处（commit `f91202c5`，2021-03-24）：早先 `include/pem.lua` 与 `include/ssl.lua` 使用 `typedef int cb();` 搭配 `ffi.cast("cb*", fn)` 声明风格，部分签名组合在参数传递时触发隐式回调转换，即使外层调 `:free()` 仍溢出。
- **修复与启示**：`e8aec4e3` 改为 `passphrase_cb = passphrase_cb or ffi_cast("pem_password_cb", ...)` 并在 PR `#26` 补齐超千次循环回归测试；`f91202c5` 统一改为 `typedef int (*cb)(...);` 函数指针风格并补全 `ssl` 校验回调释放函数。单页 896 槽容错空间狭窄，任何藏在重试循环或早退分支里的 `ffi.cast` 在高频配置热更下都会迅速击穿进程。

### 5.2 【公开事故】Neovim libxdiff FFI 集成：无差异热路径逃过黑名单引发 bad callback 进程崩溃（2021）

- **事发背景与现象**：2021 年 5 月，Neovim 0.5 开发期多名用户在日常编辑中遭遇随机进程闪退，终端仅输出 `PANIC: unprotected error in call to Lua API (bad callback)`（`neovim/neovim#14487`），极难稳定复现且无常规 Lua 栈追踪 [[26]](https://github.com/neovim/neovim/issues/14487)。
- **根因定位**：插件经 FFI 调用 `libxdiff` 的 `xdl_diff` 并在 `xdemitconf_t.hunk_func` 挂载 `ffi.cast('xdl_emit_hunk_consume_func_t', ...)` 回调 [[27]](https://github.com/LuaJIT/LuaJIT/issues/699)。当两份缓冲区无差异时，`xdl_diff` 全程不调用 `hunk_func`，`lj_ccall_func` 看到 `cts->cb.slot == ~0u` 未将其拉黑；刷新循环超过 `HOTLOOP = 56` 后 `xdl_diff` 被编入 Trace 成为 `IR_CALLXS`。随后用户修改文本产生真实差异，JIT 帧内首次回调 `hunk_func` 撞上 `tvref(g->jit_base) != NULL`，`lj_ccallback_enter` 直接执行 `g->panic(L)` + `exit(EXIT_FAILURE)` 终止整个 Neovim 进程。
- **修复与 Mike Pall 定调**：作者最初打算在调用前后成对开关全局 `jit.off()`/`jit.on()`。Mike Pall 在 `LuaJIT#699` 明确否定：全局开关 JIT 代价极高，仅限调试；正确做法是对包裹 `xdl_diff` 的薄 Lua 函数一次性调用 `jit.off(run_diff_xdl)`，并在模块顶层一次性创建并复用 `hunk_func` 与 `mmbuffer_t`/`xdemitconf_t` 结构体。重构后随机 `bad callback` 闪退彻底消除。

### 5.3 【公开事故】Apple Silicon ARM64 与 x86-64 按值结构体及栈上变参 ABI 错位（LuaJIT#1357 / #1455 / Neovim#39994，2025–2026）

- **ARM64 定长浮点数组结构体 HFA 误判（`LuaJIT#1357`，2025-04）**：Apple M4（macOS 15.4）上向 C 函数按值传递仅含 `double a[N]` 的结构体加尾随输出指针时，$`N \le 4`$（8–32 B）导致 C 函数写飞内存，$`N \ge 5`$ 反倒正常 [[28]](https://github.com/LuaJIT/LuaJIT/issues/1357)。根因是旧版 ARM64 `ccall_classify_struct()` 未展开结构体内部数组，把 `double[1..4]` 误判为非 HFA（挤占 `x0`/`x1` 把尾随指针错移一位），而 C 编译器按 AAPCS64 从 `d0..d{N-1}` 读数组、从 `x0` 读指针；`N >= 5` 超出 HFA 4 元上限双方都走引用才侥幸吻合。Mike Pall 于当日以 commit `c262976486` 修复。
- **Tarantool 暴露 5 类按值结构体偏差（`LuaJIT#1455`，2026-04–05）**：Tarantool 工程师（`Buristan`/`skaplun`）提交回归套件与 5 组补丁，集中修补 x86-64 16 B 对齐小结构体溢栈漏对齐、ARM64 复合类型自然对齐、packed 非对齐结构体强制走栈、零宽位域对齐 GCC 12.1+/Clang，以及 ARM64 多维数组 HFA（`struct { float x[2][2]; }`）与含零长数组排除 HFA 等五类错位，由 commit `5b2e51db2c` 合入 [[29]](https://github.com/LuaJIT/LuaJIT/issues/1455)。
- **macOS ARM64 栈上变参 1 字符回归击穿 Neovim CI（2026-05–06）**：跟进修补 macOS ARM64 `enum` 栈打包（`b925b3e3fc`）时，`src/lj_ccall.c:1094` 误写成 `isva = ctype_isstruct(d->info);`，将变参基础标量的 `isva` 清零，按 4 B 紧凑打包而非 Apple ABI 规定的 8 B 对齐，致使 Neovim PR `#39994` 的 macOS CI 上 `ffi.C.sprintf(str, "%1$*3$.*2$ld", 1234567LL, i(5), i(-9))` 直接 `SIGSEGV`，最终由 1 字符补丁 `a2bde60819`（`isva |= ctype_isstruct(d->info);`）修复 [[30]](https://github.com/LuaJIT/LuaJIT/commit/a2bde60819d83e6f75130ac2c93ee4b3c7615800)。

三起连续故障共同指向同一工程准则：按值结构体与复杂可变参是跨平台 ABI 最脆弱的边界，生产 C 导出接口坚持「标量 + 指针出参」既解锁 `IR_CALLXS` 又规避平台漂移。

### 5.4 【示意】16 Worker OpenResty 网关跨语言热路径改造与回调泄漏算例

以下为按机制构造的示意场景，数字为算例（全部计算由 `calc/16.py` 复现）。

设 16 vCPU 边缘网关运行 16 个 OpenResty Worker（x86-64 GC64，单页 896 槽；开 Intel CET IBT 为 448 槽），承载 160,000 req/s（每 Worker 10,000 req/s）。每请求执行 30 次高频头解析/摘要/前缀树 C 调用（单次 C 逻辑 600 ns，共 18,000 ns）加 1 次 12 项规则匹配（每项 C 工作 80 ns）；其中 1% 请求命中一条未调 `:free()` 的匿名 Push 回调（每 Worker 100 次/s 槽位泄漏）。三套演进方案核算如下：

| 演进方案 | 单请求耗时 | 单 Worker CPU 占比 | 16 Worker 核数 | 回调槽位与崩溃窗口 | JIT 状态 | 相对方案 A |
|---|---|---|---|---|---|---|
| 方案 A（现状）：Lua/C API + 匿名 Push 回调 | 52.69 us | 52.69%（526.90 ms/s） | 8.43 核 | 100 槽/s 泄漏：x64 8.96 s 耗尽（CET 4.48 s、ARM64 20.44 s） | 全路径 NYI | 基线 |
| 方案 B（止血）：FFI `IR_CALLXS` + 模块级复用回调 + `jit.off(wrapper)` | 26.58 us | 26.58%（265.80 ms/s） | 4.25 核 | 固定 1 槽，0 泄漏、0 `bad callback` | 30 次热调进 JIT，仅 wrapper 留解释器 | -49.6%（省 4.18 核） |
| 方案 C（彻底）：FFI `IR_CALLXS` + Pull 迭代器（零回调 + Sinking） | 23.33 us | 23.33%（233.28 ms/s） | 3.73 核 | 0 槽（不映射回调页） | 全链路 JIT 零堆分配 | -55.7%（省 4.70 核） |

![三套跨语言方案对比：消除泄漏并省55.7%热路径CPU](assets/16-ffi-ccall-callbacks-jit-inlining/fig-09.svg)

方案 B 把 30 次高频调用迁至 FFI `IR_CALLXS` 并以模块级 1 槽加 `jit.off(wrapper)` 止血，即消除 8.96 s 槽位耗尽与 `bad callback` 风险并节省 49.6% CPU（4.18 核）；方案 C 再为 C 匹配引擎补上薄 Pull 游标接口，消除每项 140 ns 回调往返，单请求再降 3.25 us，整节点压至 3.73 核（累计省 55.7%、释放 4.70 核），并彻底远离静态回调页映射。

---

## 6. 生产排障与 FFI 跨语言治理 Runbook（12 条检查项）

- [ ] **模块级锚定 `ffi.load()` 句柄，防 `dlclose` 悬空指针**：审计全仓 `ffi.load(...)`，确认返回的 `CLibrary` 用户数据保存在模块级 `local` 变量，杜绝 `local fn = ffi.load("x").foo` 式丢弃句柄写法，避免 GC 调 `ffi_clib___gc` 卸载 `.so` 后致机器码常量地址 `SIGSEGV`。
- [ ] **核查主程序 `.dynsym` 导出与 `ffi.C` 可见性**：遇到 `undefined symbol` 时执行 `nm -D <binary> | grep <sym>` 或 `readelf -Ws`；自定义编译 OpenResty/C 宿主需带 `-Wl,-E`（Linux）或导出符号清单（macOS），避免破坏性 `strip` 删空动态符号表。
- [ ] **用 `luajit -jv` 扫清热路径 FFI 中止**：压测挂载 `-jv` 或 `jit.v`，重点排查 `NYI: unsupported C function type`（`LJ_TRERR_NYICALL`）、`NYI: unsupported C type conversion`、`symbol not in cache`（`LJ_TRERR_NOCACHE`）与 `blacklisted`（`LJ_TRERR_BLACKL`）。
- [ ] **将按值传/返结构体、复数或超 32 参的接口改为指针出参**：对热路径中按值传递或返回 `struct` 的 C 函数增加薄 C 包装转为 `const T *in, T *out`，同步解锁 `IR_CALLXS` 并规避 SysV/AAPCS64/Win x64 ABI 差异。
- [ ] **剔除热路径 `ffi.errno(val)` 写调用，紧贴系统调用读 `ffi.errno()`**：检索 `ffi.errno(`，移除循环内带参清零（触发 `LJ_TRERR_NYICALL`）；读 `ffi.errno()` 置于 C 调用判错后的第一行，中间不插日志、表操作或任何可能触发 `mmap`/GC 的逻辑。
- [ ] **外提热循环内传给 C 函数的 `ffi.new` 临时缓冲**：`IR_CALLXS` 在 `lj_opt_sink.c` 标记传入指针逃逸致无法下沉；对出参缓冲改用模块级复用（单线程无 yield 区间）或缓冲池，并用 `jit.dump` 确认无残余 `IR_CNEW`。
- [ ] **审计可变参整型提升与 Apple ARM64 基线补丁**：检查所有 `...` 声明的调用点，确认 `%d`/`%u`/`%ld` 实参已显式转 `int`/`int64_t` `cdata`；macOS ARM64 环境核验 LuaJIT 基线含 `c262976486`（`#1357`）、`5b2e51db2c`（`#1455`）与 `a2bde60819`（栈上变参修复）。
- [ ] **清查隐式回调与 `ffi.cast` 泄漏，规范回调 `typedef` 写法**：检索所有函数指针参数与 `ffi.cast`，清除直接传匿名 Lua 函数的写法；统一采用 `typedef ret (*cb_t)(...);`，长命回调模块级复用（动态切逻辑用 `cb:set(fn)`），短命回调在 `pcall` 清理路径调 `cb:free()`。
- [ ] **按架构与 CET/BTI 核算回调槽位水位线**：核实单页上限（x86-64 GC64 896 槽、CET 448 槽、ARM64 2,044 槽、BTI 1,362 槽），设定常驻回调不超过上限 50% 的容量门禁；扩容仅能改 `LJ_NUM_CBPAGE` 重编二进制，无法运行期动态扩页。
- [ ] **对可能触发回调的 C 调用外层包装一次性执行 `jit.off(wrapper)`**：不依赖自动黑名单处理偶发回调（0 hunk diff、错误分支 TLS 回调），也绝不在业务热路径反复开关全局 `jit.off()`/`jit.on()`；模块加载时对薄包装函数调一次 `jit.off(wrapper)` 封堵 `bad callback`。
- [ ] **守住 C 回调内「零 yield、零 Cosocket、单线程调用」边界**：代码评审拦截回调闭包内的 `coroutine.yield`、`ngx.sleep`、`ngx.socket.*` 与子请求调用，并核实 C 侧绝不将回调指针交予后台 OS 线程并发调用。
- [ ] **优先将高频 Push 回调重构为 Pull 游标接口**：当 `jit.p` 采样显示显著耗时落于 `lj_ccallback_enter`/`lj_vm_ffi_callback` 时，在 C 侧封装 `init`/`next`/`destroy` 状态机，由 Lua 在 JIT Trace 内主动拉取结果，同步清零槽位风险与回调往返税。

---

## 延伸阅读

- [LJT-15｜FFI C 解析器、CType 描述表、CData 布局与原生结构体直访](./15-ffi-ctype-cdata-cparser.md)：回溯 `CTState->tab` 位域编码、`GCcdata` 布局与 `ffi.cdef` 解析细节。
- [LJT-10｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)：深入 `lj_opt_sink.c` 消除 `IR_CNEWI` 临时封箱与 `IR_CALLXS` 逃逸判定。
- [LJT-11｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md)：理解 `jmprel_ok` 跳距探测、Register Hint 与 W^X 权限切换。
- [LJT-12｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md)：对照完整 `LJ_TRERR_*` 中止原因表与 `jit.v` 诊断手法。
- [LJT-20｜lua-resty-core FFI 化重构、ngx.re PCRE2 JIT 与零拷贝缓冲](./20-openresty-lua-resty-core-ffi.md)：看 OpenResty 如何借 `IR_CALLXS` 将 `ngx.*` 全链路 JIT 化。
- 兄弟书对照：[《Nginx 运维与开发实战》](https://zyaochen.github.io/nginx-devops/)、[《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)、[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)、[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)、[《SRE-Runtime》](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] Mike Pall (LuaJIT). src/lj_ccall.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccall.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccall.h)

[2] Mike Pall (LuaJIT). src/lj_ccall.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccall.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccall.c)

[3] Mike Pall (LuaJIT). src/lj_ccallback.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.h)

[4] Mike Pall (LuaJIT). src/lj_ccallback.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.c)

[5] Mike Pall (LuaJIT). src/lj_clib.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_clib.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_clib.h)

[6] Mike Pall (LuaJIT). src/lj_clib.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_clib.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_clib.c)

[7] Mike Pall (LuaJIT). src/lj_crecord.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_crecord.c)

[8] Mike Pall (LuaJIT). src/lib_ffi.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_ffi.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_ffi.c)

[9] Mike Pall (LuaJIT). src/vm_x64.dasc (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)

[10] Mike Pall (LuaJIT). src/vm_arm64.dasc (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)

[11] Mike Pall (LuaJIT). src/lj_asm_x86.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[12] Mike Pall (LuaJIT). src/lj_asm_arm64.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)

[13] Mike Pall (LuaJIT). src/lj_opt_fold.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)

[14] OpenResty. openresty/luajit2 src/lj_ccall.h (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ccall.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ccall.h)

[15] Mike Pall (LuaJIT). FFI Library Documentation (2026) [https://luajit.org/ext_ffi.html](https://luajit.org/ext_ffi.html)

[16] Mike Pall (LuaJIT). FFI Semantics — Calling Conventions, Conversions and Callbacks (2026) [https://luajit.org/ext_ffi_semantics.html](https://luajit.org/ext_ffi_semantics.html)

[17] Mike Pall (LuaJIT). FFI API Functions (2026) [https://luajit.org/ext_ffi_api.html](https://luajit.org/ext_ffi_api.html)

[18] H. J. Lu, Michael Matz, Milind Girkar, Jan Hubička, Andreas Jaeger, Mark Mitchell. System V Application Binary Interface AMD64 Architecture Processor Supplement (2026) [https://gitlab.com/x86-psABIs/x86-64-ABI](https://gitlab.com/x86-psABIs/x86-64-ABI)

[19] Arm Limited. Procedure Call Standard for the Arm 64-bit Architecture (AAPCS64) (2026) [https://github.com/ARM-software/abi-aa/blob/main/aapcs64/aapcs64.rst](https://github.com/ARM-software/abi-aa/blob/main/aapcs64/aapcs64.rst)

[20] Apple Inc. Writing ARM64 code for Apple platforms (2026) [https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms](https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms)

[21] Microsoft Learn. x64 calling convention (2026) [https://learn.microsoft.com/en-us/cpp/build/x64-calling-convention](https://learn.microsoft.com/en-us/cpp/build/x64-calling-convention)

[22] Linux man-pages project. dlopen(3) — Linux manual page (2026) [https://man7.org/linux/man-pages/man3/dlopen.3.html](https://man7.org/linux/man-pages/man3/dlopen.3.html)

[23] Linux man-pages project. dlsym(3) — Linux manual page (2026) [https://man7.org/linux/man-pages/man3/dlsym.3.html](https://man7.org/linux/man-pages/man3/dlsym.3.html)

[24] fffonion (lua-resty-openssl). Commit e8aec4e3: fix(pkey) avoid callbacks overflow when setting passphrase_cb (2021) [https://github.com/fffonion/lua-resty-openssl/commit/e8aec4e3ceb4419e373938f9ad4b592efa43acfc](https://github.com/fffonion/lua-resty-openssl/commit/e8aec4e3ceb4419e373938f9ad4b592efa43acfc)

[25] fffonion (lua-resty-openssl). Commit f91202c5: fix(*) redefine callback functions to a style FFI will not overflow (2021) [https://github.com/fffonion/lua-resty-openssl/commit/f91202c57b826d935d831ec452d2b90fc33277fa](https://github.com/fffonion/lua-resty-openssl/commit/f91202c57b826d935d831ec452d2b90fc33277fa)

[26] Neovim Community. Neovim Issue #14487: PANIC: unprotected error in call to Lua API (bad callback) (2021) [https://github.com/neovim/neovim/issues/14487](https://github.com/neovim/neovim/issues/14487)

[27] Mike Pall et al. LuaJIT Issue #699: Question: Usage of jit.off() for FFI Lua callbacks (2021) [https://github.com/LuaJIT/LuaJIT/issues/699](https://github.com/LuaJIT/LuaJIT/issues/699)

[28] AnthonyK213, Mike Pall. LuaJIT Issue #1357: ffi passed wrong arguments on ARM64 (2025) [https://github.com/LuaJIT/LuaJIT/issues/1357](https://github.com/LuaJIT/LuaJIT/issues/1357)

[29] Sergey Kaplun (Tarantool), Mike Pall. LuaJIT Issue #1455: FFI inconsistencies of pass-by-value structures for x86_64 and ARM64 arches (2026) [https://github.com/LuaJIT/LuaJIT/issues/1455](https://github.com/LuaJIT/LuaJIT/issues/1455)

[30] Mike Pall (LuaJIT). Commit a2bde60819: FFI/MacOS: Fix calling convention for on-stack varargs (2026) [https://github.com/LuaJIT/LuaJIT/commit/a2bde60819d83e6f75130ac2c93ee4b3c7615800](https://github.com/LuaJIT/LuaJIT/commit/a2bde60819d83e6f75130ac2c93ee4b3c7615800)

---

上一篇：[LJT-15｜FFI 跨语言与 C 类型系统｜FFI C 解析器、CType 描述表、CData 布局与原生结构体直访](./15-ffi-ctype-cdata-cparser.md) · [目录](./README.md) · 下一篇：[LJT-17｜OpenResty 生产运行时与线上诊断｜OpenResty Worker 单 LuaJIT VM、Nginx 阶段钩子与 ngx.ctx 隔离](./17-openresty-worker-vm-lifecycle.md)
