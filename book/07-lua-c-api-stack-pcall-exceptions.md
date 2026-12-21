# LJT-07｜字节码与 DynASM 解释器｜Lua/C API 虚拟栈、pcall/xpcall 错误传播与零开销异常展开

> 当 C/C++ 宿主嵌入 LuaJIT，或 OpenResty Worker 在单线程事件循环中并发调度数万条请求协程时，跨语言传值、受保护调用、错误回卷与非阻塞挂起全部汇聚于同一套契约：由 `lua_State` 连续 `TValue` 数组承载的虚拟栈，以及由 `L->cframe` 串起的原生 C 栈帧链。标准 PUC-Rio Lua 5.1 每次进入 `lua_pcall` 都执行 `setjmp` 保存 200 B `jmp_buf`，抛出错误时以 `longjmp` 直接跳过中间 C++ 栈帧导致局部对象析构遗漏；LuaJIT 2.1 用低 3 位帧头标记、`CFRAME` 双链协同与基于 DWARF2 `_Unwind_RaiseException` / Windows `RtlUnwindEx` 的零开销外部异常展开，消除保护帧建立成本，在 POSIX 与 Windows x64/ARM64 上实现 Lua `pcall` 与 C++ 异常双向互操作，并借 1 比特 `CFRAME_RESUME` 撑起 OpenResty Cosocket 非阻塞协程调度。

## 导读 · 先给结论

脚本引擎与宿主语言的边界同时承受性能与正确性约束：一侧是受 GC 托管的寄存器虚拟机，另一侧是遵循硬件 ABI（System V AMD64、Win64、AAPCS64）的原生 C/C++ 栈。混合栈深处抛出 Lua 错误、C++ 异常或 `lua_yield` 挂起请求时，虚拟机须在不破坏 callee-save 寄存器、不跳过 C++ RAII 析构、且不产生 GC 悬空指针的前提下完成回卷。

对照官方 LuaJIT 2.1（`b82d612fe6`）、OpenResty `openresty/luajit2`（`v2.1-20261117`）与 `lua-nginx-module`（`v0.10.31`）源码，核心结论如下：

- **虚拟栈四段隔离与无表类型直译**：`lua_State` 以连续 8 B `TValue` 槽承载虚拟栈，`LJ_FR2=1`（GC64）初始物理分配 49 槽（392 B，含 `LJ_STACK_START=40`、1 哨兵槽与 `LJ_STACK_EXTRA=8` 槽），逻辑上限 `LUAI_MAXSTACK=65,500` 槽（511.72 KiB）；C 函数单帧上限 `LUAI_MAXCSTACK=8,000` 槽，距伪索引起点 `LUA_REGISTRYINDEX=-10000` 留有 1,999 槽隔离带。`lua_type` 凭 64 位魔数 `U64x(75a06,98042110)` 单条移位译出全部 `LUA_T*`。
- **`LJ_FR2` 双槽帧头与低 3 位八态标记**：GC64 下 `LJ_FR2=1` 将普通帧头扩至 2 槽（16 B）、续体帧扩至 4 槽（32 B）；借 `BCIns` 4 B 对齐与 `TValue` 8 B 对齐空出的低 3 位，`lj_frame.h` 编码 `FRAME_LUA` 至 `FRAME_PCALLH` 共 8 种帧类，取消独立 `CallInfo` 数组。
- **零建立开销保护帧与双链步进**：Lua 侧 `pcall`/`xpcall` 作为汇编 Fast Function 复用当前 `CFRAME`，写 `16+FRAME_PCALL`（22）或 `24+FRAME_PCALL`（30）直跳，无异常热路径约 2.5 ns（比 Lua 5.1 `setjmp` 快 8.0 倍），JIT 下经 `recff_pcall`/`recff_xpcall` 完全内联（0.00 ms）。出错时 `lj_err_run` 调 `finderrfunc` 同步步进虚拟栈与 `L->cframe`，先置 `LUA_ERRERR` 跑完 `errfunc` 再展开。
- **`LJ_UNWIND_EXT` 双向 C++ 互操作与 `LJ_UNWIND_JIT`**：主流平台默认外部展开（x86-64 POSIX `CFRAME_SIZE=80 B`，较 `LJ_NO_UNWIND` 省 16 B）。抛错时以 `LUAJIT2\0` 类码经 `_Unwind_RaiseException` 两阶段展开：C++ 对象正常析构，C++ 异常被 `pcall` 捕为「C++ exception」，MCode 段首 60 B FDE 模板则令 Trace 内 OOM 借 `lj_trace_unwind` 退回 Side Exit。
- **1 比特 `CFRAME_RESUME` 划定协程挂起红线**：16 B 对齐的 `L->cframe` 借 bit 0 标记当前帧是否由 `lj_vm_resume` 建立。跨越 Lua 帧与 `FF_pcall`/`FF_xpcall`/`FF_tostring` 保位允许挂起；一旦经 `lua_call`/`lua_pcall`、`string.format`、`require`、`table.sort` 或 FFI Callback 重入，新 `CFRAME` 清零 bit 0，后续 `lua_yield` 立抛 `attempt to yield across C-call boundary`。

![异常处理四代演进：从setjmp到DWARF2零开销展开](assets/07-lua-c-api-stack-pcall-exceptions/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | Lua/C API 虚拟栈布局、`index2adr` 伪索引、栈原语成本与 `LJ_FR2` 双槽帧头八态标记 | `lj_api.c`、`lua.h`、`luaconf.h`、`lj_state.c`、`lj_frame.h` | `fig-02`、`fig-03` |
| 第 2 章 | `CFRAME` 跨架构布局、四大 VM 入口、`FF_pcall`/`xpcall` 快路径与 `finderrfunc` 急救 | `vm_x64.dasc`、`vm_arm64.dasc`、`lj_vm.h`、`lj_err.c`、`lj_ffrecord.c` | `fig-04`、`fig-05` |
| 第 3 章 | `LJ_UNWIND_EXT`（DWARF2 / SEH）两阶段展开、C++ 互操作、`LJ_UNWIND_JIT` 与 `WRAPCFUNC` | `lj_err.c`、`lj_err.h`、`lj_arch.h`、`lj_trace.c`、`lj_dispatch.c`、`Makefile` | `fig-06`、`fig-07` |
| 第 4 章 | `CFRAME_RESUME` 与 `lua_yield` 跨 C 边界、Hook 伪帧、JIT 限制与 OpenResty 扩展 | `lj_api.c`、`lib_base.c`、`lj_ccallback.c`、`openresty/luajit2`、`lua-nginx-module` | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起网关高频 `pcall(error)` 控制流反模式算例与异常状态机 | `LuaJIT#601`（CVE-2020-15890）、`LuaJIT#698`/`#757`、`lua-nginx-module#1447` | `fig-09` |
| 第 6 章 | 12 条 C API 栈治理、异常互操作、编译工具链与协程边界排障 Runbook 清单 | `-funwind-tables`、compact unwind、`lua_checkstack`、Cosocket 边界巡检 | 12 条检查项 |

---

## 1. Lua/C API 虚拟栈、伪索引与 `LJ_FR2` 双槽帧头契约

与向 C 暴露对象句柄的 V8 `HandleScope` 或 CPython `PyObject *` 不同，Lua 家族把跨语言传值收敛为一根连续虚拟栈：C 代码只凭整数下标读写当前帧的 `TValue` 槽。GC 扫描 C 侧根集只需线性遍历 `[L->stack, L->top)`，免去引用计数与句柄表，同时也将栈预检、伪索引隔离、写屏障与帧头演进压缩进极紧凑的热路径。

### 1.1 `lua_State` 虚拟栈四段布局与 `resizestack` 搬迁

在 `src/lj_obj.h:692-706` 中，每个协程（`lua_State`）用四个指针加一项容量字段刻画整根虚拟栈：`stack`（数组首地址）、`base`（当前帧 0 号槽，对应 API 索引 1）、`top`（首个空闲槽）、`maxstack`（安全上限哨兵）与 `stacksize`（物理总槽数）[[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)。`TValue` 恒为 8 B，各边界常量在 `LJ_FR2=0` 与 `LJ_FR2=1` 下的精确配额如下（`calc/07.py` 核验）[[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h) [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)：

| 常量宏 | 源码位置 | `LJ_FR2=0` 槽数（字节） | `LJ_FR2=1` 槽数（字节） | 工程语义 |
|---|---|---|---|---|
| `LUA_MINSTACK` | `src/lua.h:88` | 20 槽（160 B） | 20 槽（160 B） | 进入 C 函数（`BC_FUNCC`）自动保证的最低可用空闲槽 |
| `LJ_STACK_START` | `src/lj_state.c:38` | 40 槽（320 B） | 40 槽（320 B） | 新建协程初始可用槽；物理分配加 `1 + LJ_STACK_EXTRA`（46 槽 368 B / 49 槽 392 B） |
| `LJ_STACK_EXTRA` | `src/lj_def.h:72` | 5 槽（40 B） | 8 槽（64 B） | `maxstack` 之外的元方法/续体无检写缓冲区（`5 + 3*LJ_FR2`） |
| `LJ_STACK_ERREX` | `src/lj_state.c:40` | 41 槽（328 B） | 41 槽（328 B） | 栈溢出后留给错误消息（1 槽）与 `errfunc`（`2*LUA_MINSTACK`）的急救余量 |
| `LUAI_MAXCSTACK` | `src/luaconf.h:92` | 8,000 槽（62.50 KiB） | 8,000 槽（62.50 KiB） | 单次 `lua_checkstack` 允许 C 函数申请的最高栈深 |
| `LUAI_MAXSTACK` | `src/luaconf.h:91` | 65,500 槽（511.72 KiB） | 65,500 槽（511.72 KiB） | 逻辑上限；物理峰值 `LJ_STACK_MAXEX` 为 65,506 槽（FR1）或 65,509 槽（FR2，524,072 B） |

`LJ_STACK_EXTRA` 保障元方法慢路径指针稳定：`lj_meta_tset` 等分发器往 `L->top` 之上写入续体与实参时暂不扩容，防 `L->stack` 搬迁使调用方持有的 `TValue *` 悬空，把扩容推迟到目标函数头字节码（`BC_FUNCF`/`BC_FUNCV`/`BC_FUNCC`）。`LJ_FR2=1` 下帧头与续体各增 1 槽再加非函数 `__call` 挪位，保护区由 5 槽扩至 8 槽（64 B）。

容量不足时，`resizestack()`（`src/lj_state.c:63-87`）对 `L->stack` 执行 `lj_mem_realloc`，将新旧基址字节差 `delta` 回加到 `L->base`、`L->top`、旧栈区间内的 `G(L)->jit_base` 与 `L->openupval` 全部开放 Upvalue 的 `uv->v`，并把新增尾部槽清为 `nil`。需留意 `lua_checkstack`（`src/lj_api.c:102-115`）超限或 OOM 仅弹错误返回 0；只有 `luaL_checkstack` 才调 `lj_err_callerv(L, LJ_ERR_STKOVM, msg)` 阻断越界 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)。

![虚拟栈四段寻址：正负索引与四类伪索引精确映射](assets/07-lua-c-api-stack-pcall-exceptions/fig-02.svg)

### 1.2 `index2adr` 伪索引路由、`copy_slot` 写屏障与 `lua_type` 位图直译

全部读取型 C API 统一经 `src/lj_api.c:34-62` 的 `index2adr(lua_State *L, int idx)` 将整数索引译为 `TValue *`：

```c
/* LuaJIT/src/lj_api.c:34-62 */
static TValue *index2adr(lua_State *L, int idx)
{
  if (idx > 0) {
    TValue *o = L->base + (idx - 1);
    return o < L->top ? o : niltv(L);
  } else if (idx > LUA_REGISTRYINDEX) {
    lj_checkapi(idx != 0 && -idx <= L->top - L->base,
                "bad stack slot %d", idx);
    return L->top + idx;
  } else if (idx == LUA_GLOBALSINDEX) {
    TValue *o = &G(L)->tmptv;
    settabV(L, o, tabref(L->env));
    return o;
  } else if (idx == LUA_REGISTRYINDEX) {
    return registry(L);
  } else {
    GCfunc *fn = curr_func(L);
    lj_checkapi(fn->c.gct == ~LJ_TFUNC && !isluafunc(fn),
                "calling frame is not a C function");
    if (idx == LUA_ENVIRONINDEX) {
      TValue *o = &G(L)->tmptv;
      settabV(L, o, tabref(fn->c.env));
      return o;
    } else {
      idx = LUA_GLOBALSINDEX - idx;
      return idx <= fn->c.nupvalues ? &fn->c.upvalue[idx-1] : niltv(L);
    }
  }
}
```

四处底层语义划定 C 扩展的安全边界：

1. **正索引宽容越界，负索引无检读穿**：正索引 `o >= L->top` 时返回全局只读哨兵 `niltv(L)`（`&G(L)->nilnode.val`），`lua_type` 判为 `LUA_TNONE`（-1）以区别于显式 `nil`（`LUA_TNIL=0`）。负索引（`-9999..0`）在未启用 `-DLUA_USE_APICHECK` 的发布版中无界检查，传入 0 或超深负值会直接读穿帧头。
2. **四类伪索引与 1,999 槽安全隔离带**：`src/lua.h:36-39` 锚定 `LUA_REGISTRYINDEX=-10000`（共享注册表 `&G(L)->registrytv`）、`LUA_ENVIRONINDEX=-10001`（当前 C 闭包环境表 `fn->c.env`，仅 C 帧合法）、`LUA_GLOBALSINDEX=-10002`（线程全局表 `L->env`）及 `lua_upvalueindex(i) = -10002 - i`（1 基索引 `fn->c.upvalue[i-1]`，最多 255 项即 `-10003..-10257`）[[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lua.h)。单 C 帧栈深上限为 `LUAI_MAXCSTACK=8,000`，距 `-10000` 保留 1,999 槽空档，合法负索引永不与伪索引冲突。
3. **`G(L)->tmptv` 复写陷阱与 `copy_slot` 写屏障**：`L->env` 与 `fn->c.env` 以 `GCRef` 存放，`index2adr` 借唯一临时槽 `&G(L)->tmptv` 现场装箱，连续取两者指针会互相覆盖。写入路径 `copy_slot`（`src/lj_api.c:181-200`，供 `lua_replace`/`lua_copy` 调用）则直接改写底层 `GCRef`：改 `L->env` 因线程永不标黑标 `NOBARRIER`；改 `fn->c.env` 或 C Upvalue（`idx < LUA_GLOBALSINDEX`）立即补发 `lj_gc_barrier(L, curr_func(L), f)` 防止三色 GC 漏标。
4. **`lua_type` 单条 64 位位图直译**：`lua_remove`/`lua_insert` 与 `lua_pcall` 的 `errfunc` 槽号拒收伪索引，走 `index2adr_stack()`（`src/lj_api.c:71-87`）。`lua_type()`（222–243 行）排除数值、非 GC64 轻用户数据与 `niltv` 后，将取反标签 `t = ~itype(o)`（0..12）右移 `4 * t` 位作用在魔数 `U64x(75a06,98042110)` 上按 `0xF` 掩码，零查表译为全部外部类型码（`calc/07.py` 核验：0→`LUA_TNIL`，1/2→`LUA_TBOOLEAN`，3→`LUA_TLIGHTUSERDATA`，4→`LUA_TSTRING`，6→`LUA_TTHREAD`，8→`LUA_TFUNCTION`，10→`LUA_TCDATA`，11→`LUA_TTABLE`，12→`LUA_TUSERDATA`）。

### 1.3 栈操作原语复杂度与 `api_call_base` 的 `LJ_FR2` 挪槽成本

`src/lj_api.c:123-219` 中各原语成本分化明显：`lua_gettop`、缩栈 `lua_settop`、`lua_pushvalue`、`lua_replace`、`lua_copy` 均为 $`O(1)`$；拉高栈顶的 `lua_settop` 需 $`O(idx - \text{top})`$ 补 `nil`；`lua_remove`/`lua_insert` 线性搬移 `p..top`（$`O(\text{top} - p)`$），深栈底部高频插删会引发成片拷贝；`lua_xmove(L, to, n)` 同 `global_State` 跨协程搬运 $`O(n)`$ 槽。更隐蔽的是 `api_call_base(L, nargs)`（`src/lj_api.c:1100-1107`）：C 调用方按 Lua 5.1 协议紧挨 `func` 压入 `nargs` 个实参，未给 `LJ_FR2=1` 双槽帧头的 `base-1` 留空，因此每次 `lua_call`/`lua_pcall` 或首次 `lua_resume` 都要把 `nargs` 个实参高移 1 槽并补 `nil`——这是 GC64 下传统 C API 自带的 $`O(\text{nargs})`$ 隐性税，也是热路径首选 FFI 的深层原因之一。

### 1.4 `LJ_FR2` 双槽帧头、续体帧与低 3 位八态标记

PUC-Rio Lua 5.1 另辟平行 `CallInfo` 数组存放调用元数据 [[24]](https://www.lua.org/source/5.1/ldo.c.html)；LuaJIT 废除独立 `CallInfo` 表，把帧头直接内联到虚拟栈 `base` 低地址侧 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h)。非 GC64（`LJ_FR2=0`）下 32 位 `GCRef` 与 32 位 `MRef` 挤入单槽 8 B，普通帧头 1 槽（8 B）、续体帧 2 槽（16 B）。进入 GC64（`src/lj_arch.h:604` 绑定 `LJ_FR2=1`）[[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)，64 位 `func` 与 `PC` 无法共存一槽：`base-2` 存 `func`、`base-1` 存 `PC/delta|ft`，普通帧头扩至 2 槽（16 B），带 `[cont, PC]` 的续体帧扩至 4 槽（32 B）。按 `calc/07.py` 核算，100 层递归（每帧 4 局部变量）在 `LJ_FR2=0` 占 4,000 B，在 `LJ_FR2=1` 占 4,800 B（+20.0%）。

![LJ_FR2双槽帧头与八种低三位帧标记位图](assets/07-lua-c-api-stack-pcall-exceptions/fig-03.svg)

`base-1` 靠两条硬件对齐复用低 3 位：`BCIns` 4 B 对齐使合法 `PC` 低 2 位恒 0b00；`TValue` 8 B 对齐使字节差 `delta` 低 3 位恒 0b000。结合 `FRAME_TYPE=3`、`FRAME_P=4`、`FRAME_TYPEP=7`，`src/lj_frame.h:14-30, 75-111` 定义了全部 8 种帧类：

| 编码值（二进制） | 枚举名 | `base-1` 载荷 | `frame_prev()` 回溯公式 | 典型产生路径 |
|---|---|---|---|---|
| 0（0b000） | `FRAME_LUA` | 调用方 `PC` | `f - (1 + LJ_FR2 + bc_a(pc[-1]))` | 常规 Lua → Lua 调用（`BC_CALL`/`BC_CALLM`） |
| 1（0b001） | `FRAME_C` | `delta \| 1` | `(char *)f - (ftsz & ~7)` | C API 非保护调用 `lua_call`（`lj_vm_call`） |
| 2（0b010） | `FRAME_CONT` | `delta \| 2` | `(char *)f - (ftsz & ~7)` | 元方法续体、`lj_cont_hook`、`lj_cont_stitch`、`LJ_CONT_FFI_CALLBACK` |
| 3（0b011） | `FRAME_VARG` | `delta \| 3` | `(char *)f - (ftsz & ~7)` | 变参 Lua 函数在形参前插入的实参边界帧 |
| 4（0b100） | `FRAME_LUAP` | 调用方 `PC`（`PC % 8 == 4`） | `f - (1 + LJ_FR2 + bc_a(pc[-1]))` | 常规 Lua → Lua 调用中 `PC` 落在 4 B 奇数对齐地址（bit 2 自然为 1）的普通 Lua 帧 |
| 5（0b101） | `FRAME_CP` | `delta \| 5` | `(char *)f - (ftsz & ~7)` | `lua_pcall`/`lua_cpcall`、`lj_vm_resume`、`__gc` 终结器 |
| 6（0b110） | `FRAME_PCALL` | `delta \| 6` | `(char *)f - (ftsz & ~7)` | 汇编 Fast Function `pcall`/`xpcall`（无活动 Hook） |
| 7（0b111） | `FRAME_PCALLH` | `delta \| 7` | `(char *)f - (ftsz & ~7)` | 汇编 Fast Function `pcall`/`xpcall`（`HOOK_ACTIVE` 已置位） |

`frame_prevl(f)` 不另存 `delta`，直接倒读调用点指令 `frame_pc(f)[-1]` 的操作数 `A` 退回 `1 + LJ_FR2 + bc_a(pc[-1])` 槽；`FRAME_CONT` 在 `base-4` 存 `src/lj_vm.h:108-114` 的 7 个汇编续体或保留枚举 `LJ_CONT_TAILCALL=0` / `LJ_CONT_FFI_CALLBACK=1`（`->cont_dispatch` 单条 `cmp RA, 1; jbe` 区分）[[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h)；`frame_ispcall(f)` 凭 `(ftsz & 6) == FRAME_PCALL` 一次匹配 `FRAME_PCALL` 与 `FRAME_PCALLH`，顺带记住进入 `pcall` 前外层是否处于 Hook 回调。

---

## 2. `CFRAME` 双链协同、`pcall`/`xpcall` 保护帧与 `finderrfunc` 回溯

每当 C 代码经 `lua_call`、`lua_pcall`、`lua_cpcall` 或 `lua_resume` 步入汇编解释器，入口宏 `saveregs` 都在原生硬件栈上压入锚点帧 `CFRAME` 并串成 `L->cframe` 单向链。LuaJIT 异常传播与协程挂起的正确性，系于原生 `L->cframe` 链与虚拟栈 `L->base-1` 链的严格配对与同步步进。

### 2.1 跨架构 `CFRAME` 布局与低 2 位指针复用

`src/lj_frame.h:118-296` 与各架构 `vm_*.dasc` 锁死了 `CFRAME` 尺寸及槽位偏移 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc) [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)：

| 架构与展开模式 | `CFRAME_SIZE` | `CFRAME_SIZE_JIT` | `PREV` / `PC` / `L` / `ERRF` / `NRES`（B） | 硬件寄存器保存构成（`calc/07.py` 核验） |
|---|---|---|---|---|
| x86-64 POSIX（`!LJ_NO_UNWIND`，默认 EXT） | 80 B | 96 B | 32 / 24 / 16 / 12 / 8 | 4 GPR（`rbp,rbx,r15,r14`）32 B + 40 B 局域 + 8 B 返回址；JIT 增存 `r12,r13`（+16 B） |
| x86-64 POSIX（`LJ_NO_UNWIND`，`-DLUAJIT_NO_UNWIND`） | 96 B | 112 B | 32 / 24 / 16 / 12 / 8 | 6 GPR（全量 callee-save，多压 `r12,r13`）48 B + 40 B + 8 B |
| x86-64 Win64（GC64，SEH） | 80 B | 256 B | 104 / 96 / 88 / 84 / 80 | 复用调用方 32 B 影子区存 `PREV..NRES`；JIT 增存 9×16 B XMM + 4 GPR（+176 B） |
| ARM64 AAPCS64（POSIX/macOS） | 208 B | 208 B | 0 / 8 / 16 / 36 / 40 | `fp/lr` 16 B + `x19..x28` 80 B + `d8..d15` 64 B + 48 B 局域 |
| x86-32 POSIX / Win32 | 48 B / 64 B | 48 B / 64 B | POSIX 52/24/48/60/56；Win32 68/24/64/76/72 | Win32 偏移 36 B 增设 `CFRAME_OFS_SEH` 链入 `fs:[0]` |

每座 `CFRAME` 保存五项状态：`cframe_prev(cf)` 链向外层旧帧；`cframe_L(cf)` 供外部展开器仅凭 `CFA`/`sp` 反查回 `lua_State *`；`cframe_pc(cf)` 暂存跨 C 调用字节码 `PC`；`cframe_errfunc(cf)` 存错误处理器在虚拟栈的字节偏移（0 为无处理器，-1 表示继承外层处理器，见 `gc_call_finalizer`）[[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)；`cframe_nres(cf)` 存 `nresults+1`（`LUA_MULTRET` 为 0），若为负值则标识一座尚未建虚拟函数帧的无帧 `lua_cpcall` 保护窗，`-nres` 即进入前的 `savestack(L, L->top)`。

因硬件 C 栈 16 B 对齐，`CFRAME` 地址最低 4 位恒 0。`src/lj_frame.h:275-294` 复用低 2 位：bit 0 为 `CFRAME_RESUME`（1，仅 `lj_vm_resume` 置位）；bit 1 为 `CFRAME_UNWIND_FF`（2，仅 `err_unwind` 命中 `FRAME_PCALL`/`FRAME_PCALLH` 时临时标记，指示落回 `lj_vm_unwind_ff_eh`）；解引用前统一经 `cframe_raw(cf)` 抹去低 2 位。

![双栈链耦合结构：Lua虚拟栈与CFRAME原生链协同](assets/07-lua-c-api-stack-pcall-exceptions/fig-04.svg)

### 2.2 四大 VM 汇编入口：`vm_call`、`vm_pcall`、`vm_cpcall` 与 `vm_resume`

全部 C 进入 LuaJIT 的通道收束于 `src/lj_vm.h:12-17` 与 `src/vm_x64.dasc:575-683` 的四个汇编入口 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h)：

1. **`lj_vm_call(L, base, nres1)`**：压 `CFRAME` 并写 `L->cframe = rsp`（bit 0 = 0），帧标记设 `FRAME_C`（1），正常返回经 `->vm_return` 搬移结果、按 `SAVE_NRES` 补 `nil` 或截断并摘除 `CFRAME`；遇错不拦截，由展开器穿透。
2. **`lj_vm_pcall(L, base, nres1, ef)`**：复用 `lj_vm_call`，仅将帧类型改写为 `FRAME_CP`（5）并把 `ef` 写入 `SAVE_ERRF`。零 `setjmp` 建立成本；若返回非零错误码，`lua_pcall`（`src/lj_api.c:1120-1138`）以 `hook_restore(g, oldh)` 还原钩子状态。
3. **`lj_vm_cpcall(L, func, ud, cp)`**：专为在无虚拟帧时保护可能 OOM 或抛错的 C 回调（如 `lua_open`、`lj_state_cpgrowstack`、`lua_loadx` 或 `recff_xpcall_cp`）而设。入口将 `-savestack(L, L->top)` 存入 `SAVE_NRES` 后调 `cp(L, func, ud)`；若 `cp` 抛错，`err_unwind` 凭 `nres < 0` 且 `frame < restorestack(L, -nres)` 截住错误并回滚栈顶；若公开 `lua_cpcall` 的 `cpcall()` 建完 C 闭包、装箱 `ud` 并把 `cframe_nres` 改写为 `1+0` 后返回新 `base`，则转入 `FRAME_CP` 执行。
4. **`lj_vm_resume(L, base, nres1, ef)`**：唯一将 `lea KBASE, [rsp+CFRAME_RESUME]`（bit 0 = 1）写入 `L->cframe` 的入口，且将 `SAVE_CFRAME` 清零截断与外层 C 栈的联系（协程内未捕获错仅终止自身，不击穿调用方）。首次启动走 `FRAME_CP`；从 `LUA_YIELD` 恢复时清零 `L->status`，将新参当作挂起返回值直跳 `->BC_RET_Z` 或 `->vm_return` 续跑。

### 2.3 `FF_pcall`/`FF_xpcall` 汇编快路径与 JIT 内联录制

Lua 侧调用 `pcall(f, ...)` 或 `xpcall(f, errf, ...)` 时，若像 Lua 5.1 进 C 函数再调 `lua_pcall`，既要付出 C 帧切换与 `setjmp` 税，还会因新建 C 帧丧失跨 `pcall` 挂起的能力。LuaJIT 在 `src/lib_base.c:356-362` 将两者注册为 `LJLIB_ASM(pcall) LJLIB_REC(.)` 与 `LJLIB_ASM_(xpcall) LJLIB_REC(.)`，在 `src/vm_x64.dasc:1523-1556` 中完全停留在现有 `CFRAME` 内建保护帧 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_base.c)：

```text
/* LuaJIT/src/vm_x64.dasc:1523-1556 (LJ_FR2=1 快路径摘要) */
.ffunc_1 pcall:
  检查 BASE + nargs*8 <= L->maxstack（不足才回退 ->fff_fallback 扩容）
  RA = BASE + 16;  RD = nargs - 1;  PC = 16 + FRAME_PCALL      // delta=16 B, ftsz=22
  PC += (g->hookmask >> HOOK_ACTIVE_SHIFT) & 1                 // Hook 激活时升为 FRAME_PCALLH (23)
  将 [BASE .. BASE+nargs*8-8] 整体高移 1 槽留出 base-1，jmp ->vm_call_dispatch

.ffunc_2 xpcall:
  校验 [BASE+8] (errf) 为 LJ_TFUNC；原地交换 [BASE](f) 与 [BASE+8](errf)
  RA = BASE + 24;  RD = nargs - 2;  PC = 24 + FRAME_PCALL      // delta=24 B, ftsz=30
  复用 Hook 标志累加与参数上移逻辑，jmp ->vm_call_dispatch
```

`xpcall` 交换 `f` 与 `errf` 后，`errf` 恰好停在被调帧下方 `frame_prevd(frame)+1`（`BASE+0`）。无异常返回时，`->vm_returnp`（`src/vm_x64.dasc:397-415`）检测到 `FRAME_P` 置位，单条减法退回外层帧并在返回值最前压入 `true`，零 C 栈切换、零 `setjmp`，按 `calc/07.py` 模型仅约 2.5 ns（较 Lua 5.1 `setjmp` 20.0 ns 快 8.0 倍）。进入 Trace JIT 后，`recff_pcall` 与 `recff_xpcall`（`src/lj_ffrecord.c:528-575`）直接将被保护调用内联进 Trace，仅设 `J->needsnap = 1` 保障快照；其中 `recff_xpcall` 为防内联 `lj_record_call` 因 NYI 抛错中止录制而留下颠倒的虚拟栈，以 `lj_vm_cpcall(J->L, NULL, J, recff_xpcall_cp)` 包裹并在返回后无条件复原 `rd->argv[0..1]` [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)。

![pcall与xpcall无异常热路径与双趟错误展开时序](assets/07-lua-c-api-stack-pcall-exceptions/fig-05.svg)

### 2.4 `lj_err_run`、`finderrfunc` 双链步进与 OOM / 栈溢出急救

运行时错误统一汇聚至 `lj_err_run()`（`src/lj_err.c:887-908`，声明于 `src/lj_err.h:27`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.c) [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.h)：

1. **第一趟回溯 `finderrfunc(L)`（`src/lj_err.c:836-884`）**：若不在 Trace 上，从 `frame = L->base - 1` 与 `cf = L->cframe` 同步回溯寻找最近非继承错误处理器。遇无帧 `cframe`（`cframe_nres < 0` 且 `frame < restorestack(L, -nres)`）取非负 `cframe_errfunc` 或外退 `cf`；遇 `FRAME_LUA`/`FRAME_LUAP` 仅退虚拟帧；遇 `FRAME_C` 或 `LJ_CONT_FFI_CALLBACK` 双链同退；遇 `FRAME_CP` 时，若 `cframe_canyield(cf)` 返回 0，若 `cframe_errfunc >= 0` 返回该偏移，若为 -1（继承态，如 `gc_call_finalizer`）则双链同退 `cf = cframe_prev(cf); frame = frame_prevd(frame)`（2020 年 7 月前漏掉前半句酿成 `LuaJIT#601`）；遇 `FRAME_PCALL`/`FRAME_PCALLH` 检查上一帧 `ffid == FF_xpcall` 决定返回 `savestack(L, frame_prevd(frame)+1)` 或 0。
2. **执行 `errfunc` 与重入截断**：找到非零 `ef` 后，展开栈帧前调 `lj_state_checkstack(L, LUA_MINSTACK * 2)` 预留 40 槽并中止录制；若 `!tvisfunc(errfunc)` 或 `L->status == LUA_ERRERR`，立抛 `LUA_ERRERR`（`"error in error handling"`）斩断递归；否则置 `L->status = LUA_ERRERR`，经 `lj_vm_call(L, top, 1+1)` 执行错误处理器替换栈顶错误对象。
3. **第二趟展开 `lj_err_throw(L, LUA_ERRRUN)`**：复位 `L->status = LUA_OK`，销毁中间帧、经 `unwindstack()` 关闭开放 Upvalue（`lj_func_closeuv`）、搬移错误对象并 `lj_state_relimitstack(L)` 收回上限。命中 `FRAME_PCALL`/`FRAME_PCALLH` 落入 `->vm_unwind_ff_eh`（前置 `false` 续跑）；命中 `FRAME_CP` 落入 `->vm_unwind_c_eh` 将错误码交还给 C。

针对三类极端故障，`src/lj_err.c` 另设急救路径：`lj_err_mem`（813–833 行）跳过 `errfunc` 防二次分配，在 `lua_open` 阶段（`L->status == LUA_ERRERR+1`）直走 `lj_vm_unwind_c`，若 Lua 帧越 `maxstack` 则暂换线程伪帧 `LJ_TTHREAD` 护 GC；`lj_err_stkov`（911–917 行）先检 `LUA_ERRERR` 再凭 `LJ_STACK_ERREX=41` 槽供 `xpcall` 打印堆栈；`lj_err_optype_call`（993–1009 行）则在调用非函数值时于 `o` 处插线程伪帧，防 `debug.traceback` 误报调用方。

---

## 3. 零开销异常展开：`LJ_UNWIND_EXT`（DWARF2 / SEH）与 C++ 双向互操作

在纯 C 宿主中，Lua 5.1 的 `setjmp`/`longjmp` 逻辑尚可自洽；嵌入 C++ 宿主后，`longjmp` 双向击穿资源契约：Lua 抛错穿越 C++ 帧跳过 `std::lock_guard`/`std::unique_ptr` 析构引发死锁与泄漏；反向 C++ 抛异常穿越缺展开表的解释器帧会跳过 `pcall` 甚至触发 `std::terminate()`。LuaJIT 2.1 对接操作系统表驱动异常展开 ABI 解决这一难题 [[23]](https://luajit.org/extensions.html)。

### 3.1 构建期探测与 `LJ_UNWIND_EXT` / `LJ_UNWIND_JIT` 宏推导

`src/Makefile:325-343` 在编译期将极简 C 片段喂给 `$(TARGET_CC) -c`，用 `grep` 检测产物是否默认生成 `.eh_frame`（ELF）或 `__unwind_info`（Mach-O）；只要命中且非 `LJ_NO_UNWIND` 平台（iOS、PS3/4/5），即自动追加 `-DLUAJIT_UNWIND_EXTERNAL` [[20]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/Makefile)。随后 `src/lj_arch.h:717-727` 推导：

```c
/* LuaJIT/src/lj_arch.h:717-727 */
#if !LJ_NO_UNWIND && !defined(LUAJIT_UNWIND_INTERNAL) && \
    (LJ_ABI_WIN || (defined(LUAJIT_UNWIND_EXTERNAL) && (defined(__GNUC__) || defined(__clang__))))
#define LJ_UNWIND_EXT   1
#else
#define LJ_UNWIND_EXT   0
#endif

#if LJ_UNWIND_EXT && LJ_HASJIT && !LJ_TARGET_ARM && !(LJ_ABI_WIN && LJ_TARGET_X86)
#define LJ_UNWIND_JIT   1
#else
#define LJ_UNWIND_JIT   0
#endif
```

因此 Linux x86-64/ARM64、macOS x86-64/ARM64 与 Windows x64/ARM64 默认同开 `LJ_UNWIND_EXT=1` 与 `LJ_UNWIND_JIT=1`；仅传 `-DLUAJIT_NO_UNWIND`（x86-64 禁用外部展开必须走此宏，单独传 `-DLUAJIT_UNWIND_INTERNAL` 会在 `src/lj_err.c:492` 触发编译期 `#error`）、在非 x64 目标传 `-DLUAJIT_UNWIND_INTERNAL`，或面向无展开表嵌入式目标才退回内部展开（INT）。在 `!LJ_NO_UNWIND` 启用外部展开时，展开器按 `.eh_frame` 恢复中间帧 callee-save 寄存器，x86-64 POSIX `saveregs` 不必再存 `r12`/`r13`，`CFRAME_SIZE` 从 `LJ_NO_UNWIND` 下的 96 B 缩至 80 B（每次入 VM 省 16 B）。

### 3.2 POSIX/macOS DWARF2 两阶段展开：`lj_err_unwind_dwarf` 全链路

构建期 `emit_asm_debug()`（`src/vm_x64.dasc:5000-5038`）为汇编解释器手工发射 `.eh_frame`：CIE 携带 `"zPR"`，以 PC 相对编码（`0x1b`）把性格函数指向 `lj_err_unwind_dwarf`；FDE 覆盖 `.Lbegin` 至 `lj_vm_ffi_call`，声明 CFA 偏移 `CFRAME_SIZE`（80 B）及 `rbp`/`rbx`/`r15`/`r14` 槽位，并为 `lj_vm_ffi_call` 单独发射 `.LSFDE3`（CFA 为 `rbp+16`）。

抛错时，`err_raise_ext()`（`src/lj_err.c:747-759`）填充线程局部静态对象 `static_uex`（零堆分配，保障 OOM 可抛），写入 64 位异常类码 `LJ_UEXCLASS_MAKE(errcode)`（高 56 位 `0x4c55414a49543200ULL` 即 `"LUAJIT2\0"`，低 8 位为 `errcode`）与 `global_State *g`，再调 `_Unwind_RaiseException(&static_uex.ex)` 进入 Itanium ABI 两阶段展开：

1. **Phase 1（`_UA_SEARCH_PHASE`，只读查表不改栈）**：展开器由内向外逐帧回调性格函数。经 C++ 帧时，`__gxx_personality_v0` 若仅见析构返 `_URC_CONTINUE_UNWIND`，见 `catch (...)` 则捕获 Lua 错误返 `_URC_HANDLER_FOUND`。经 LuaJIT 帧时，`lj_err_unwind_dwarf()`（`src/lj_err.c:437-497`）由 `_Unwind_GetCFA(ctx)` 取 `cf` 与 `L = cframe_L(cf)`，试探 `err_unwind(L, cf, 0)`：无保护 `FRAME_C` 返 `_URC_CONTINUE_UNWIND`；命中保护帧且类码非 `LUAJIT2\0`（C++ 异常），向栈顶压入 `"C++ exception"`（`LJ_ERR_ERRCPP`）并返 `_URC_HANDLER_FOUND`。
2. **Phase 2（`_UA_CLEANUP_PHASE`，真实清理与着陆）**：展开器重扫至目标保护帧。沿途 C++ 帧按逆序执行全部 RAII 析构；穿越的 `FRAME_C` 由 `err_unwind(L, cf, errcode)` 清虚拟栈并关 Upvalue；抵达保护帧时，若为 C++ 异常先调 `_Unwind_DeleteException(uex)` 防泄漏，再经 `_Unwind_SetGR`/`_Unwind_SetIP` 设着陆点为 `lj_vm_unwind_ff_eh` 或 `lj_vm_unwind_c_eh`，返 `_URC_INSTALL_CONTEXT` 跳转。

若中间任意 C 函数缺 `.eh_frame`，`_Unwind_RaiseException` 直接返回触发 `G(L)->panic(L)` 与 `exit(EXIT_FAILURE)`。另有两处细节：`src/lj_err.c:477-485` 留 `lj_vm_unwind_rethrow` 绕开旧 RHEL 5.5 `libgcc` 缺陷，`-DLUA_USE_ASSERT` 下 `lj_err_verify()`（504–514 行）用 `_Unwind_Find_FDE` 校验 `lj_err_throw` 的 FDE；且因直调 `_Unwind_RaiseException` 而非 `__cxa_throw`，C++ 析构内 `std::uncaught_exceptions()` 不计入 Lua 展开。

![DWARF2两阶段展开：C++析构与Lua pcall双向互操作](assets/07-lua-c-api-stack-pcall-exceptions/fig-06.svg)

### 3.3 Windows SEH、ARM32 `.ARM.extab`、`LJ_UNWIND_JIT` 与 `WRAPCFUNC`

- **Windows SEH（`src/lj_err.c:207-390`）**：`lj_err_unwind_win()` 以 `LJ_EXCODE = 0xe24c4a00` 标识 LuaJIT 异常，显式捕获 MSVC 异常 `0xe06d7363` 与 MinGW GCC 异常 `0x20474343`（先调 `__DestructExceptionObject(rec, 1)` 再压 `"C++ exception"`），放行访问违例等硬件异常。Win64/WinARM64 将异常记录伪装为 `STATUS_LONGJUMP` 交 `RtlUnwindEx` 驱动 MSVC 析构（`EH_TARGET_UNWIND` 阶段清零 `ExceptionCode`）；ARM32 经 `.ARM.extab` 与 `lj_err_unwind_arm()` 展开（无 `__register_frame` 故 `LJ_UNWIND_JIT=0`）。
- **`LJ_UNWIND_JIT`（MCode 动态 60 B FDE 与 Side Exit 回退）**：Trace JIT 机器码内调用 C 辅助函数（如 `lj_tab_new`）若 OOM，栈顶位于动态 `mmap` MCode 段且状态散落在寄存器与下沉对象中。`lj_err_register_mcode()`（`src/lj_err.c:557-635`，声明于 `src/lj_err.h:46`）在每段 MCode 首部写入 60 B `err_frame_jit_template`（32 B CIE + 24 B FDE + 4 B 终止字；32 位 48 B），填入 `err_unwind_jit`（ARM64e PAC 重签名）并调 `__register_frame()` 注册（Win64 由 `err_unwind_win_jit` 靠缺 `.pdata` 识别 MCode）。抛错时 `err_unwind_jit` 经 `lj_trace_unwind()`（`src/lj_trace.c:983-1015`）在 `T->snap[mid].mcofs` 上最右二分查找定位快照与 Side Exit 蹦床 `stub`，设 `G2J(g)->exitcode = errcode` 并跳转 `stub`；Side Exit 跑完 `lj_snap_restore` 物化全部槽位后，于 `->vm_exit_interp` 切回解释器 `CFRAME` 并调 `lj_err_trace()` 重抛 [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。但 `err_unwind_jit()` 注明 `/* NYI: FFI C++ exception interoperability. */`，FFI 直调 C++ 接口须以 `extern "C"` + `try/catch` 截断异常。
- **INT 模式与 `LUAJIT_MODE_WRAPCFUNC`**：关闭 `LJ_UNWIND_EXT` 的受限平台上，宿主可经 `luaJIT_setmode(L, -1, LUAJIT_MODE_WRAPCFUNC | LUAJIT_MODE_ON)`（`src/lj_dispatch.c:307-322`）挂接 `g->wrapf` 蹦床，将 `g->bc_cfunc_ext` 从 `BC_FUNCC` 切为 `BC_FUNCCW`（`src/vm_x64.dasc:4913`），以 `try/catch` 把 C++ 异常转为 `lua_error` [[19]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)。它仅单向捕获 C++ 异常，无法在 INT 模式下触发外层 C++ 析构。

![三种异常展开机制在开销、C++互操作与JIT支持上的对照](assets/07-lua-c-api-stack-pcall-exceptions/fig-07.svg)

---

## 4. `lua_yield` 跨 C 边界约束、Hook 挂起与 JIT 录制限制

LuaJIT 官网将其虚拟机称作「完全可恢复虚拟机（Fully Resumable VM）」：相较 Lua 5.1 禁止跨 `pcall`/`xpcall`/元方法/迭代器挂起，LuaJIT 2.1 在纯虚拟栈与 Fast Function 场景下全部支持 `coroutine.yield()`。但跨越原生 C 栈重入边界时，挂起依然受阻。

### 4.1 1 比特 `CFRAME_RESUME` 与 `attempt to yield across C-call boundary`

PUC-Rio Lua 5.1 在 `ldo.c` 靠 `L->nCcalls > L->baseCcalls` 拦截跨 C 挂起；LuaJIT 2.1 在 `src/lj_api.c:1183-1227` 将判定浓缩为单比特 `cframe_canyield(L->cframe)`（`(intptr_t)cf & CFRAME_RESUME`）：

```c
/* LuaJIT/src/lj_api.c:1183-1227（节选） */
LUA_API int lua_isyieldable(lua_State *L)
{
  return cframe_canyield(L->cframe);
}

LUA_API int lua_yield(lua_State *L, int nresults)
{
  void *cf = L->cframe;
  global_State *g = G(L);
  if (cframe_canyield(cf)) {
    cf = cframe_raw(cf);
    if (!hook_active(g)) {  /* Regular yield: move results down if needed. */
      cTValue *f = L->top - nresults;
      if (f > L->base) {
        TValue *t = L->base;
        while (--nresults >= 0) copyTV(L, t++, f++);
        L->top = t;
      }
      L->cframe = NULL;
      L->status = LUA_YIELD;
      return -1;
    } else { ... }
  }
  lj_err_msg(L, LJ_ERR_CYIELD);
  return 0;  /* unreachable */
}
```

追踪 `L->cframe` 写入点即可分辨挂起成败：

1. **保位路径（`bit0 == 1`）**：`lj_vm_resume` 写 `rsp | CFRAME_RESUME`。纯 Lua 调用、元方法（`FRAME_CONT`）、`FF_pcall`/`FF_xpcall`（`FRAME_PCALL`）以及 `FF_tostring`（有 `__tostring` 时由 `src/lib_base.c:335` 返 `FFH_TAILCALL` 原地尾调）均不建新 `CFRAME`，bit 0 恒为 1 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_base.c)。
2. **尾返回 `lua_yield`（OpenResty Cosocket 基石）**：Lua 调 C 函数（如 `ngx_http_lua_socket_tcp.c` 的 `receive`）时，`BC_FUNCC` 仅普通 `call KBASE` 不建新 `CFRAME`；遇 `NGX_AGAIN` 时尾返回 `return lua_yield(L, 0)` [[22]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.c)。`lua_yield` 置 `L->cframe = NULL`、`L->status = LUA_YIELD` 返 `-1`；`BC_FUNCC` 进 `->vm_returnc` 后 `add RDd, 1` 触发 `jz ->vm_unwind_yield`（`src/vm_x64.dasc:411-412, 489-491`），以 `LUA_YIELD` 直退 `lj_vm_resume` 把控制权交回 Nginx `epoll`。Lua 侧 `coroutine.yield()` 更经 `->ff_coroutine_yield`（1703–1715 行）零 C 调用直退。
3. **清零路径（`bit0 == 0`）**：凡中途经 C 重入 Lua——包括 C 调 `lua_call`/`lua_pcall`/`lua_cpcall`、内部以 `lua_call` 回调的 `LJLIB_CF` 标准库（`require`、`dofile`、`string.format` `%s` 调 `__tostring`、`table.sort` 比较器、`string.gsub` 回调）以及 FFI Callback——新压入的 `CFRAME` 均清零 bit 0 [[17]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_strfmt.c) [[18]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.c)。中间 C 栈帧局部变量无法脱离当前 OS 线程冻结，内层 `lua_yield` 即抛 `LJ_ERR_CYIELD`（`"attempt to yield across C-call boundary"`）。针对 Lua 5.2+ 的 `lua_pcallk` 续体请求，LuaJIT 在 `LuaJIT#48` 关闭为 `wontfix` [[30]](https://github.com/LuaJIT/LuaJIT/issues/48)。

![协程能否跨边界挂起：按CFRAME_RESUME位逐级判定](assets/07-lua-c-api-stack-pcall-exceptions/fig-08.svg)

### 4.2 调试钩子伪帧、JIT 录制约束与 OpenResty 生产扩展

- **Hook 内挂起伪帧（`src/lj_api.c:1204-1223`）**：在 `hook_active(g) == 1` 的调试钩子内调用 `lua_yield` 时无法尾返回 `-1`，LuaJIT 在栈顶现场拼装 `lj_cont_hook` + `cframe_pc(cf)-1` + `obj2gco(L)` + `FRAME_CONT` 伪续体帧，主动调 `lj_err_throw(L, LUA_YIELD)` 借异常展开退回 `lj_vm_resume`；下次 `lua_resume` 经 `lj_cont_hook` 续跑被中断的字节码。
- **JIT 录制与 FFI Callback 双重边界**：`coroutine_yield`/`coroutine_resume`/`coroutine_wrap_aux` 均无 `LJLIB_REC`，录制期统统落入 `recff_nyi()`（`src/lj_ffrecord.c:162-189`）——达 `minstitch` 门槛且位于非 `*M` 普通 Lua 帧时走 `lj_cont_stitch` 拼接，否则中止退回解释器。高频 Cosocket 需批量读写缓冲以防热循环不断撞上 NYI 拼接墙。同时 `src/lj_ccallback.c:591-602` 为 FFI Callback 压入 `LJ_CONT_FFI_CALLBACK` 续体与新 `CFRAME`（`err_unwind` 视作 `unwind_c` 硬边界），既不可挂起也不可录制 [[18]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.c)。
- **OpenResty `openresty/luajit2` 的 `lj_api.c` 增强**：`v2.1-20261117` 相对上游新增两组生产 API [[21]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)：`lua_setexdata`/`lua_getexdata`（及 `exdata2`）在 `lua_State` 上直挂 `ngx_http_request_t *`，让 `lua-resty-core` 彻底告别 `LUA_GLOBALSINDEX` 查表；`lua_resetthread(L, th)` 在请求结束后复位 `status`/`cframe`、关残余 Upvalue 并保留虚拟栈数组供协程池复用，削减短请求反复分配 392 B 初始栈的 GC 压力。

---

## 5. 典型故障与公开事故：双链错位、紧凑展开表失配与 C 边界挂起崩溃

虚拟栈与异常展开代码体量虽小，却掌管全虚拟机安全底线。以下三起公开事故分别击中「双链步进失步」「外部展开表 ABI 失配」与「`CFRAME_RESUME` 被隐式 C 调用清零」三条断层；随后的示意算例量化线上把 `pcall(error)` 当常规控制流的 CPU 坍塌。

### 5.1 【公开事故】`finderrfunc` 越过继承态 `FRAME_CP` 漏退 `cframe` 致 `lj_err_run` 越界段错误（LuaJIT `#601` / CVE-2020-15890，2020）

- **事发背景与现象**：2020 年 7 月，研究者提交 5 行脚本（`LuaJIT#601` / CVE-2020-15890）：以 `newproxy(true)` 注册 `__gc` 终结器，内调 `load(function() collectgarbage() () end)` 并循环造代理。ASan 构建的 LuaJIT 2.1（`384d6d56f4`）在 `lj_err.c` 的 `lj_err_run` 触发 `AddressSanitizer: SEGV` 只读越界崩溃 [[25]](https://github.com/LuaJIT/LuaJIT/issues/601)。
- **根因链条**：`gc_call_finalizer()`（`src/lj_gc.c:522`）用 `lj_vm_pcall(VL, top, 1+0, -1)` 压入 `ef=-1`（继承外层错误处理器）的 `FRAME_CP` 与 `CFRAME`。终结器内 `load(fn)` 经 `lj_vm_cpcall` → `reader_func` → `lua_call` 对 `nil` 调用触发 `finderrfunc`。2020 年 7 月前 `case FRAME_CP:` 遇 `cframe_errfunc(cf) < 0` 时只退虚拟帧 `frame = frame_prevd(frame)`，漏掉 `cf = cframe_prev(cf);` [[26]](https://github.com/LuaJIT/LuaJIT/commit/53f82e6e2e858a0a62fd1a2ff47e9866693382e6)，双链错位导致 `restorestack(L, ef)` 越界解引用。
- **处置与启示**：Mike Pall 于 2020 年 7 月 12 日提交 `53f82e6e2e`（见基线 `src/lj_err.c:870`）补回 `cf = cframe_prev(cf);`，并重申 `newproxy` 与 userdata `__gc` 不属不可信沙箱接口。每越过一座 C/CP 帧同步推进 `cframe_prev` 是双栈链模型的结构守恒。

### 5.2 【公开事故】Apple Silicon ARM64 macOS 紧凑展开表失配致 `pcall` 全线 `PANIC` 崩溃（LuaJIT `#698` / PR `#757`，2021）

- **事发背景与现象**：2021 年 5 月，Apple Silicon（M1 ARM64 macOS）默认构建的 LuaJIT 2.1（自 `d4a554d6` 起）执行 `pcall(require, 'any-non-exist-module')` 时错误未被捕获，进程直接输出 `PANIC: unprotected error in call to Lua API` 退出（`LuaJIT#698`）[[27]](https://github.com/LuaJIT/LuaJIT/issues/698)。
- **根因链条**：`src/Makefile` 在 Darwin 默认开 `-DLUAJIT_UNWIND_EXTERNAL`，但彼时 `src/vm_arm64.dasc` 仅支持 ELF `.eh_frame`，未给 Mach-O 发射展开表；`libunwind` 找不到 `_lj_err_unwind_dwarf` 直接退回 `panic` + `exit(1)`。补写 Mach-O `__eh_frame` 又撞上 Apple Compact Unwind（`__LD,__compact_unwind`）严苛契约，链接器报 `could not create compact unwind for _lj_BC_ISLT` 与 `Undefined symbols: "ltmp0"`——因其要求 `fp`（`x29`）指向旧 `fp`、CFA 为 `fp+16`、callee-save 成对连续压栈，且性格函数引用须用 `@GOT-.` 而非 `@GOTPCREL` [[28]](https://github.com/LuaJIT/LuaJIT/pull/757)。
- **处置与启示**：社区 2021 年 9 月先临时关闭 ARM64 macOS 外部展开，10 月经 PR `#757` 重构 `stp_unwind`、`fp+16` CFA 与 `@GOT-.` 编码后恢复默认外部展开。任何自研构建脚本或静态库只要破坏 `.eh_frame` 或漏掉 `-funwind-tables`，都会把普通 `pcall` 变成致命 `PANIC`。

### 5.3 【公开事故】OpenResty `string.format` 隐式触发 `__tostring` 内 Cosocket 挂起报错（`openresty/lua-nginx-module#1447`，2019）

- **事发背景与现象**：2019 年 1 月，OpenResty 开发者在 `ngx.timer` 协程中为对象实现 `__tostring` 并在内部经 `lua-resty-http` 调 Cosocket `receive()`。显式 `tostring(self)` 后拼进 `string.format` 正常；直接传给 `('%s'):format(self)` 立抛 `attempt to yield across C-call boundary`（堆栈直指 `[C]: in function 'receive'`）[[29]](https://github.com/openresty/lua-nginx-module/issues/1447)。
- **根因链条**：章亦春（`agentzh`）在 Issue 中点破分叉：显式 `tostring(self)` 走汇编 Fast Function `LJLIB_ASM(tostring)`（`src/lib_base.c:328-336`），返 `FFH_TAILCALL` 留原 `CFRAME` 尾调 `__tostring`，`CFRAME_RESUME` 完好；`string.format` 是 `LJLIB_CF(string_format)`，在 `lj_strfmt_putarg()`（`src/lj_strfmt.c:434`）经 `lua_call(L, 1, 1)` 重入虚拟机，新 `CFRAME` 清零 bit 0，内层 `receive()` 遇 `NGX_AGAIN` 调 `lua_yield` 即抛 `LJ_ERR_CYIELD`。
- **处置与启示**：短期规避是在 `string.format` 前显式 `tostring(obj)`；长期纪律是不把 Cosocket、`ngx.sleep` 等非阻塞 I/O 放进 `__tostring`、`table.sort`、`string.gsub`、`require` 顶层或 C 回调。测试期若回包极快未触 `NGX_AGAIN`，缺陷会潜伏至生产网络抖动首次挂起才引爆。

### 5.4 【示意】高频 API 网关误把 `pcall(error)` 当参数校验控制流的 CPU 坍塌算例

以下为按机制构造的示意场景，数字为算例，不涉及任何真实公司或线上服务。

![错误处理器重入与异常展开状态机及故障逃逸路径](assets/07-lua-c-api-stack-pcall-exceptions/fig-09.svg)

设想单核每秒处理 100,000 次请求的边缘网关 Worker，其中 30% 属非法参数或鉴权拒绝（每秒 30,000 次失败）。若入口以 `pcall` 或 `xpcall(..., debug.traceback)` 包裹校验并在失败时调 `error({ code = 400 })`，对照 `return nil, err`，按 `calc/07.py` 模型（Linux x86-64 `LJ_UNWIND_EXT=1`：浅层 DWARF2 展开 3.0 μs/次；5 层混合栈叠加 `xpcall` 8.5 μs/次；JIT Trace 内 `return nil, err` 3.0 ns/次）核算如下：

| 校验失败控制流设计 | 单次失败耗时 | 每秒 30,000 次纯展开 CPU | 占单核比例 | 相对基线放大 | 对 Trace JIT 的次生影响 |
|---|---|---|---|---|---|
| `pcall` + `error()`（浅层 DWARF2 展开） | 3.0 μs | 90.0 ms/s | 9.0% | 1,000× | 每次 `lj_err_throw` 触发 `lj_trace_abort` 与 Side Exit |
| `xpcall` + `debug.traceback`（深层混合栈） | 8.5 μs | 255.0 ms/s | 25.5% | 2,833× | 叠加 `finderrfunc` 全栈扫描与 traceback 字符串分配 |
| `return nil, err`（常规多返回值） | 3.0 ns | 0.09 ms/s | 0.009% | 1×（基线） | 分支留在 JIT Trace 内，零栈展开、零额外分配 |

同步对照 1,000,000 次无异常受保护调用（`calc/07.py`）：Lua 5.1 写 200 B `jmp_buf`（20.0 ns/次）耗 20.00 ms；LuaJIT `FF_pcall`（2.5 ns/次）仅 2.50 ms（快 8.0 倍）；JIT 内联 `recff_pcall` 趋近 0.00 ms。零开销异常不抛错时不花钱，但把成本成百上千倍压在抛出瞬间：高频网关中 `pcall`/`xpcall` 用于隔离低概率意外崩溃，参数错、限流、缓存未命中等预期失败一律走 `return nil, err`。

---

## 6. Lua/C API 栈安全与零开销异常治理 Runbook（12 条可核验清单）

- [ ] **自编译或交叉编译 LuaJIT 后跑异常展开冒烟测试**：执行 `luajit -e "print(select(2, load('OK')):match('OK'))"`（`src/lj_err.c:76`），确认输出 `OK` 而非 `PANIC`，验证 `LJ_UNWIND_EXT` 与 `.eh_frame`/SEH 贯通。
- [ ] **审计链接进 LuaJIT 的全部 C 扩展均带展开表**：Linux 用 `readelf -S <lib.so> | grep eh_frame`、macOS 用 `otool -l <lib.dylib> | grep __unwind_info` 核验；可能回调 Lua 或透传错误的 C 编译参数均含 `-funwind-tables`（或 `-fexceptions`），不混入 `-fno-asynchronous-unwind-tables`。
- [ ] **CI 保留 `-DLUA_USE_ASSERT -DLUA_USE_APICHECK` 跑集成测试**：借启动期 `lj_err_verify()` 校验 `lj_err_throw` 的 FDE，并在测试期拦截负索引越界、Lua 帧读 `LUA_ENVIRONINDEX` 及误写 `niltv`。
- [ ] **隔离 FFI 调用的 C++ 库异常边界**：鉴于 `err_unwind_jit()` 尚不支持 FFI Trace 上 C++ 异常互操作，暴露给 `ffi.C`/`ffi.load` 的 C++ 函数均套 `extern "C"` 并以 `try/catch` 转错误码返回。
- [ ] **INT 模式下明确 `LUAJIT_MODE_WRAPCFUNC` 单向边界**：在 `-DLUAJIT_NO_UNWIND`（x86-64）或 `-DLUAJIT_UNWIND_INTERNAL`（非 x64）关闭外部展开时，C++ 宿主可挂 `WRAPCFUNC` 捕 C++ 异常转 Lua 错误，但调 `lua_call`/`lua_error` 前须手动释放局部锁与句柄。
- [ ] **核查 C 扩展循环压栈前的 `luaL_checkstack` 预检**：单次压栈超 `LUA_MINSTACK`（20）槽前调 `luaL_checkstack(L, n, "reason")`，且不在可能触发 `resizestack` 的 API 后解引用旧槽指针。
- [ ] **审查 `LUA_GLOBALSINDEX`、`LUA_ENVIRONINDEX` 与 C Upvalue 读写**：不同时缓存两次 `index2adr` 对前两者的指针（共用 `G(L)->tmptv` 会互覆）；写闭包环境或 C Upvalue 走 `lua_replace`/`lua_copy` 确保触发 `lj_gc_barrier`。
- [ ] **巡检热路径 `pcall(error)` 控制流反模式**：结合 `jit.v` 与火焰图检索 `_Unwind_RaiseException`/`lj_err_run` 热点，将参数错、限流、未命中等高频失败改写为 `return nil, err`。
- [ ] **审计 OpenResty 隐式 C 边界非阻塞 I/O**：逐项排查 `require` 顶层、`__tostring`（可能被 `string.format` 触发）、`table.sort`、`string.gsub` 与 FFI Callback，确保不含 Cosocket、`ngx.sleep` 或 `coroutine.yield`。
- [ ] **公共协程 SDK 挂起点前置 `coroutine.isyieldable()` 探针**：调用 LuaJIT 2.1 内建 `coroutine.isyieldable()`（直读 `cframe_canyield`），遇 `CFRAME_RESUME == 0` 提前报错并带调用链上下文。
- [ ] **核验基线已含 CVE-2020-15890（`53f82e6e2e`）与 ARM64 macOS PR `#757`**：确认 `finderrfunc` 的 `case FRAME_CP:` 含 `cf = cframe_prev(cf);`，并在 Apple Silicon 链接日志中确认无 `could not create compact unwind` 告警。
- [ ] **高并发 OpenResty 网关启用 `lua_resetthread` 与 `thread.exdata`**：升级 `openresty/luajit2` 与 `lua-resty-core`，借 `lua_getexdata` 直读 `ngx_http_request_t *` 替代 `LUA_GLOBALSINDEX`，并借 `lua_resetthread` 复用协程虚拟栈降低 GC 分配。

---

## 延伸阅读

- **本系列前后衔接**：上一篇 [LJT-06｜DynASM 汇编解释器：寄存器约定、快速分发与内建 Fast Function](./06-dynasm-assembly-interpreter.md) 拆解了 `vm_x64.dasc`/`vm_arm64.dasc` 固定寄存器与 57 条汇编 Fast Function；下一篇 [LJT-08｜Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树](./08-trace-jit-hotcount-recording.md) 将继续沿着 `lj_ffrecord_func` 与 `recff_pcall` 进入 Trace 录制；[LJT-10｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md) 补全 `err_unwind_jit` 跳至 Side Exit 后的 `lj_snap_restore` 物化细节；[LJT-18｜ngx.thread 轻线程、Cosocket 非阻塞 epoll 调度与连接池保活](./18-openresty-light-threads-cosocket.md) 则将 `CFRAME_RESUME` 与 `return lua_yield(L, 0)` 接入 Nginx 事件循环。
- **兄弟书对照**：[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/) 对比展示了 CPython C API 引用计数模型与 `_PyInterpreterFrame` 异常表；[《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/) 剖析了 Rust `panic=unwind` 同样基于 DWARF2 `.eh_frame` 执行 RAII `Drop` 析构与 `catch_unwind`；[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/) 展示了 Go 如何用可扩容协程栈与 `defer`/`panic`/`recover` 避开系统 C 栈展开器。

---

## 参考文献

[1] Mike Pall. `src/lj_api.c` — Lua/C API 虚拟栈、`index2adr` 与 `lua_yield` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)

[2] Mike Pall. `src/lj_frame.h` — `LJ_FR2` 双槽帧头、帧标记与 `CFRAME_*` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_frame.h)

[3] Mike Pall. `src/lj_err.c` — `err_unwind`、`finderrfunc` 与 DWARF2/SEH 展开 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.c)

[4] Mike Pall. `src/lj_err.h` — 异常处理与 MCode 展开表接口 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_err.h)

[5] Mike Pall. `src/lj_vm.h` — 汇编 VM 入口与续体声明 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_vm.h)

[6] Mike Pall. `src/vm_x64.dasc` — x86-64 `CFRAME`、`FF_pcall`/`yield` 与 `.eh_frame` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)

[7] Mike Pall. `src/vm_arm64.dasc` — ARM64 `CFRAME_SPACE=208` 与 macOS Compact Unwind (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)

[8] PUC-Rio / Mike Pall. `src/lua.h` — 伪索引、线程状态码与 `LUA_MINSTACK` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lua.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lua.h)

[9] Mike Pall. `src/luaconf.h` — `LUAI_MAXSTACK` 与 `LUAI_MAXCSTACK` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h)

[10] Mike Pall. `src/lj_arch.h` — `LJ_FR2`、`LJ_UNWIND_EXT` 与 `LJ_UNWIND_JIT` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)

[11] Mike Pall. `src/lj_state.c` — 虚拟栈常量与 `resizestack` 搬迁 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)

[12] Mike Pall. `src/lj_def.h` — `LJ_STACK_EXTRA = 5 + 3*LJ_FR2` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[13] Mike Pall. `src/lib_base.c` — `pcall`/`xpcall`/`tostring`/`coroutine.yield` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_base.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_base.c)

[14] Mike Pall. `src/lj_ffrecord.c` — `recff_pcall`/`xpcall` 与 `recff_nyi` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)

[15] Mike Pall. `src/lj_trace.c` — `lj_trace_unwind` MCode 二分映射 Side Exit (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[16] Mike Pall. `src/lj_gc.c` — `gc_call_finalizer` 以 `ef=-1` 调用 `__gc` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)

[17] Mike Pall. `src/lj_strfmt.c` — `lj_strfmt_putarg` 经 `lua_call` 调 `__tostring` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_strfmt.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_strfmt.c)

[18] Mike Pall. `src/lj_ccallback.c` — `LJ_CONT_FFI_CALLBACK` 续体与 C 回调边界 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ccallback.c)

[19] Mike Pall. `src/lj_dispatch.c` — `LUAJIT_MODE_WRAPCFUNC` 切换 `BC_FUNCCW` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)

[20] Mike Pall. `src/Makefile` — 工具链 `.eh_frame`/`__unwind_info` 自动探测 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/Makefile](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/Makefile)

[21] OpenResty. `openresty/luajit2` `src/lj_api.c` — `lua_resetthread` 与 `exdata` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)

[22] OpenResty. `lua-nginx-module` `src/ngx_http_lua_socket_tcp.c` — Cosocket `lua_yield` (`v0.10.31`, 2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.c)

[23] Mike Pall. LuaJIT Extensions — C++ Exception Interoperability & Resumable VM (2026) [https://luajit.org/extensions.html](https://luajit.org/extensions.html)

[24] PUC-Rio. Lua 5.1.5 `src/ldo.c` — `luaD_rawrunprotected` 与 `lua_yield` (2012) [https://www.lua.org/source/5.1/ldo.c.html](https://www.lua.org/source/5.1/ldo.c.html)

[25] LuaJIT Issue `#601`. Segmentation fault in `lj_err_run` / CVE-2020-15890 (2020) [https://github.com/LuaJIT/LuaJIT/issues/601](https://github.com/LuaJIT/LuaJIT/issues/601)

[26] Mike Pall. Commit `53f82e6e2e` — Fix frame traversal for `__gc` handler frames (2020) [https://github.com/LuaJIT/LuaJIT/commit/53f82e6e2e858a0a62fd1a2ff47e9866693382e6](https://github.com/LuaJIT/LuaJIT/commit/53f82e6e2e858a0a62fd1a2ff47e9866693382e6)

[27] LuaJIT Issue `#698`. `pcall` may panic on arm osx since commit `d4a554d` (2021) [https://github.com/LuaJIT/LuaJIT/issues/698](https://github.com/LuaJIT/LuaJIT/issues/698)

[28] LuaJIT PR `#757`. ARM64: Fix external unwinding and compact unwind info on OSX (2021) [https://github.com/LuaJIT/LuaJIT/pull/757](https://github.com/LuaJIT/LuaJIT/pull/757)

[29] OpenResty `lua-nginx-module` Issue `#1447`. `__tostring` breaks `string.format` (`attempt to yield across C-call boundary`) (2019) [https://github.com/openresty/lua-nginx-module/issues/1447](https://github.com/openresty/lua-nginx-module/issues/1447)

[30] LuaJIT Issue `#48`. Support yielding over `pcall` from C API (`lua_pcallk`) (2015–2022) [https://github.com/LuaJIT/LuaJIT/issues/48](https://github.com/LuaJIT/LuaJIT/issues/48)

---

上一篇：[LJT-06｜字节码与 DynASM 解释器｜DynASM 汇编解释器：寄存器约定、快速分发与内建 Fast Function](./06-dynasm-assembly-interpreter.md) · [目录](./README.md) · 下一篇：[LJT-08｜Trace JIT 编译与机器码生成｜Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树](./08-trace-jit-hotcount-recording.md)
