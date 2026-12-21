# LJT-13｜垃圾回收与内存分配器｜增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动

> LuaJIT 2.1 以手写 DynASM 汇编解释器与 Trace JIT 著称，但其垃圾回收内核沿袭 Lua 5.1 的非移动式增量三色标记清除架构。在单线程事件循环承载数千并发连接的 OpenResty、Kong 或 Apache APISIX 网关进程中，该状态机平日以微秒级步进隐身运转；一旦黑色常驻大表在热路径遭高频改写涌入 `grayagain`，或弱表与 `ffi.gc` 终结器链膨胀，便会在不可中断的 `GCSatomic` 阶段集中爆发毫秒乃至数十毫秒停顿，抬高整条 Worker 事件循环的 P99 尾延迟。本文依据官方 LuaJIT 2.1（`b82d612fe6`）与 `openresty/luajit2`（`v2.1-20261117`）源码，剖析对象颜色位图、六态状态机、表后向与非表前向双轨写屏障、`setpause`/`setstepmul` 步进动力学、弱表与终结器陷阱，以及 LuaJIT 3.0 New GC 在 2.1 分支搁置的工程成因。

## 导读 · 先给结论

从堆分配经 `lj_gc_check()` 越过 `gc.threshold`，到 `lj_gc_step()` 按预算驱动 `gc_onestep()` 走完六态循环，LuaJIT 2.1 把吞吐与停顿控制压缩在约九百行 C 代码与数十条内联汇编指令中 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c) [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)。上游与 OpenResty `luajit2` 的 `src/lj_gc.c` 逐字节一致 [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_gc.c)，核心结论如下：

- **单字节 `marked` 编码双白、黑、弱表、终结器与固定位**：`GCHeader` 1 字节 `marked` 表达 `WHITE0`/`WHITE1`/`BLACK`/灰（低三位全 0）及按类型复用标志 `0x08`/`0x10`；常规对象挂 `gc.root`（`GCudata` 置于 `mainthread->nextgc` 后段）与独立 `str.tab[]`，沿六态流转，除 `GCSatomic` 外均可分片 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c)。
- **写屏障双轨分化且 JIT 编译期折叠冗余**：`GCtab` 走后向 `lj_gc_barrierback()`（`lj_gc_anybarriert` 只测 `isblack(t)` 兼顾死键复活），退灰进 `grayagain`；非表与封闭 Upvalue 走前向 `lj_gc_barrierf()` / `lj_gc_barrieruv()`，传播期标子、清扫期洗白父。x86-64 解释器仅 4 条指令内联 `barrierback` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)，JIT `FOLD` 合并同表 `IR_TBAR` 并丢弃新建白表屏障 [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。
- **步进预算存在 `1024 / 100 = 10` 截断，JIT 遇原子/终结阶段强退**：`lim = 10 * stepmul`，默认 `200/200` 推进比 1.953 倍，`stepmul = 100` 仅 0.977 倍（需 `>= 103` 追平），`stepmul = 0` 置 `LJ_MAX_MEM` 退化纯 STW；`asm_gc_check()` 遇 `GCSatomic`/`GCSfinalize` 强制 Side Exit [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)。
- **`GCSatomic` 是尾延迟毛刺头号源头，先隔离数据再调参数**：示意网关将 8 张 131,072 槽（单张 3.00 MiB）热表改为只读快照与堆外后，单次原子停顿从 29.38 ms 降至 0.268 ms（-99.09%）；`120/400` 把 200 MiB 存活集堆峰从 528.0 MiB 压至 304.0 MiB。
- **高频 `ffi.gc` 存不缩容正反馈 OOM，3.0 New GC 已剥离出 2.1**：`#1247` 删去周期尾重哈希后，`#1350` 暴露其持续抬高 `estimate`/`threshold` 致堆涨至 3.06 GiB 被 OOM 击杀 [[24]](https://github.com/LuaJIT/LuaJIT/issues/1247) [[25]](https://github.com/LuaJIT/LuaJIT/issues/1350)；四色分代 Arena 新 GC（`#38`）已在 `#1092` 划归现代 64 位 v3.0 [[18]](https://github.com/LuaJIT/LuaJIT/issues/38) [[19]](https://github.com/LuaJIT/LuaJIT/issues/1092)。

![增量三色标记清除GC从分配步进到原子停顿的全链路](assets/13-incremental-tricolor-gc-barriers/fig-01.svg)

| 小节 | 核心议题 | 关键源码 | 配图 |
|---|---|---|---|
| 1. 颜色位图与六态状态机 | `marked` 8 位复用、双白真值表、六条链表、六态流转与 `fullgc` | `lj_gc.h`、`lj_gc.c`、`lj_obj.h`、`lj_udata.c` | `fig-02`、`fig-03` |
| 2. 前/后向写屏障与 JIT 折叠 | `barrierback` vs `barrierf`/`barrieruv`、死键权衡、x64/ARM64 汇编与 `FOLD` | `lj_gc.h`、`lj_gc.c`、`vm_x64.dasc`、`lj_opt_fold.c` | `fig-04`、`fig-05` |
| 3. 步进动力学与原子停顿 | `lim = 10*stepmul`、`debt`、`lua_gc` 接口、`asm_gc_check` 与 `atomic()` | `lj_gc.c`、`lj_api.c`、`lj_asm_x86.h`、`lj_asm_arm64.h` | `fig-06`、`fig-07` |
| 4. 弱表、终结器与 3.0 New GC | 弱表三遍代价、`GCROOT_FFI_FIN` 位掩码魔法、`vmthread` 与 New GC 搁置 | `lj_gc.c`、`lj_cdata.c`、`lj_ctype.c`、`LuaJIT#38/#1092` | `fig-08` |
| 5. 事故复盘与网关算例 | Cloudflare Bot Management、`#1247/#1350`、`#1405/#1506` + 200 MiB 网关算例 | Cloudflare Blog、`LuaJIT#1247/#1350/#1405/#1506` | `fig-09` |
| 6. 生产排障与调优 Runbook | 12 条 `jit.p`、`lj-gc-state`、热表隔离、终结器治理与参数灰度清单 | `lua_gc`、`jit/p.lua`、`orxray`、`gdb` | 12 条检查项 |

---

## 1. 对象颜色位图、六条链表与六态增量状态机

LuaJIT 2.1 采用非移动式（non-moving）标记清除策略：对象经 `lj_mem_newgco()` 分配后地址永不搬迁，既满足 Lua/C API 向 C 模块暴露裸指针的契约，也允许 Trace JIT 把常量 `GCobj *` 直接写入原生指令流而无需读屏障。整套收集器建立在 1 字节 `marked` 位图与 6 条侵入式单链表之上。

### 1.1 `GCHeader.marked` 单字节 8 位复用与双白位真值表

`src/lj_obj.h:63` 为全虚拟机九类可回收对象（`GCstr`、`GCupval`、`lua_State`、`GCproto`、`GCfunc`、`GCtrace`、`GCcdata`、`GCtab`、`GCudata`）统一定义 `GCHeader`：`GCRef nextgc`（GC64 占 8 B，32 位占 4 B）、1 字节 `marked`、1 字节 `gct`（存 `~LJ_T*` 取反值）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。`src/lj_gc.h:17-46` 展开全部位运算 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)：

```c
/* LuaJIT/src/lj_gc.h:17-46 (b82d612fe6) */
#define LJ_GC_WHITE0    0x01
#define LJ_GC_WHITE1    0x02
#define LJ_GC_BLACK     0x04
#define LJ_GC_FINALIZED 0x08
#define LJ_GC_WEAKKEY   0x08
#define LJ_GC_WEAKVAL   0x10
#define LJ_GC_CDATA_FIN 0x10
#define LJ_GC_FIXED     0x20
#define LJ_GC_SFIXED    0x40

#define LJ_GC_WHITES    (LJ_GC_WHITE0 | LJ_GC_WHITE1)
#define LJ_GC_COLORS    (LJ_GC_WHITES | LJ_GC_BLACK)
#define LJ_GC_WEAK      (LJ_GC_WEAKKEY | LJ_GC_WEAKVAL)

#define iswhite(x)      ((x)->gch.marked & LJ_GC_WHITES)
#define isblack(x)      ((x)->gch.marked & LJ_GC_BLACK)
#define isgray(x)       (!((x)->gch.marked & (LJ_GC_BLACK|LJ_GC_WHITES)))
#define otherwhite(g)   (g->gc.currentwhite ^ LJ_GC_WHITES)
#define isdead(g, v)    ((v)->gch.marked & otherwhite(g) & LJ_GC_WHITES)
```

这 8 个比特藏着四项紧致编码：

1. **低三位全 0 即灰**：`WHITE0`/`WHITE1`/`BLACK` 占 bit 0–2，灰态无独立位，`white2gray`/`gray2black`/`black2gray` 皆为单字节按位运算。
2. **bit 3、bit 4 按类型复用，bit 7 供变长 CData**：`0x08` 在表为 `WEAKKEY`、在 `GCudata`/`GCcdata` 为 `FINALIZED`；`0x10` 在表为 `WEAKVAL`、在 `GCcdata` 为 `CDATA_FIN`；`0x80`（`lj_cdata.c:46`）标识前挂 8 B `GCcdataVar` 的变长/高对齐 CData [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c)。
3. **双白位隔离清扫期新建对象**：`atomic()` 末尾以 `currentwhite = otherwhite(g)` 翻转当前白（如 `WHITE0 → WHITE1`）；此后新建对象标新白，清扫仅释放旧白并将活对象洗成新白。
4. **`FIXED` 与 `SFIXED` 统一正常清扫与关机**：`lua_newstate()`（`src/lj_state.c:279-282`）置主线程 `WHITE0 | FIXED | SFIXED` 与 `currentwhite = WHITE0 | FIXED` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)。`gc_sweep()` 与 `gc_sweepstr()` 仅用 `((o->gch.marked ^ LJ_GC_WHITES) & ow)`（`ow = otherwhite(g)`）即可同时覆盖正常清扫（如 `ow = 0x21`）与 `lua_close()` 关机（`lj_gc_freeall()` 置 `ow = SFIXED = 0x40`）：

| 对象状态 | `marked` 位模式 | `marked ^ 0x03` | 正常清扫 `& 0x21` | 正常动作 | 关机清扫 `& 0x40` | 关机动作 |
|---|---|---|---|---|---|---|
| 旧白（死对象） | `0x01` (`WHITE0`) | `0x02` | `0x00`（假） | `gc_freefunc` 释放 | `0x00`（假） | 释放 |
| 新白（清扫期新建） | `0x02` (`WHITE1`) | `0x01` | `0x01`（真） | 保活洗成 `WHITE1` | `0x00`（假） | 释放 |
| 黑色（已标记存活） | `0x04` (`BLACK`) | `0x07` | `0x01`（真） | 保活洗成 `WHITE1` | `0x00`（假） | 释放 |
| 固定对象（OOM 错误串） | `0x21` (`WHITE0\|FIXED`) | `0x22` | `0x20`（真） | 保留 `FIXED` 洗白 | `0x00`（假） | 关机释放 |
| 主线程 `mainthread` | `0x61` (`WHITE0\|FIXED\|SFIXED`) | `0x62` | `0x20`（真） | 免死 | `0x40`（真） | 留至 `close_state` 销毁 |

### 1.2 六条 GC 链表拓扑与 `gc_mark()` 类型分流

`src/lj_obj.h:594-619` 的 `GCState` 靠 `nextgc` 与 `gclist` 维护六条逻辑队列 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

- **`gc.root`（主分配链）**：`lj_mem_newgco()` 以 `O(1)` 头插常规对象；唯独 `lj_udata_new()`（`src/lj_udata.c:25-27`）将新 `GCudata` 插在 `mainthread(g)->nextgc` 之后 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c)。因主线程永不摘链，`gc.root` 自然分成「普通对象」与「纯 `GCudata`」两段，使 `lj_gc_separateudata()` 仅扫描 $`O(n_{\text{udata}})`$。
- **`str.tab[]`（独立驻留哈希链）**：全部 `GCstr` 挂在全局驻留桶链中，由 `GCSsweepstring` 逐桶清扫。`gc_sweepstr()`（`src/lj_gc.c:431-454`）先以 `u & ~(uintptr_t)1` 剥离桶指针最低位的二次哈希算法标记，扫完再 `gcrefu(q) | (u & 1)` 原样写回 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。
- **`gc.gray`（增量传播栈）**：常规可遍历容器变灰后头插于此，每次 `GCSpropagate` 弹出一个。
- **`gc.grayagain`（原子重扫链）**：收纳触发后向屏障的黑色 `GCtab` 与全部 `lua_State` 协程（协程永不转黑，免除栈写屏障）。
- **`gc.weak`（弱表链）**：收纳全部 `__mode` 弱表，留待 `GCSatomic` 二次传播与擦除。
- **`gc.mmudata`（循环终结链）**：`gc.mmudata` 指向队尾、`gcnext(mmudata)` 即队头，FIFO 派发 `GCudata` 与复活 `GCcdata` 终结器。

![GCHeader单字节位域复用与六条GC链表挂载剖面](assets/13-incremental-tricolor-gc-barriers/fig-02.svg)

`gc_mark()`（`src/lj_gc.c:58-90`）按对象类型做四路分流 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)：

```c
/* LuaJIT/src/lj_gc.c:58-90 (b82d612fe6) */
static void gc_mark(global_State *g, GCobj *o)
{
  int gct = o->gch.gct;
  white2gray(o);
  if (LJ_UNLIKELY(gct == ~LJ_TUDATA)) {
    GCtab *mt = tabref(gco2ud(o)->metatable);
    gray2black(o);  /* Userdata are never gray. */
    if (mt) gc_markobj(g, mt);
    gc_markobj(g, tabref(gco2ud(o)->env));
    if (LJ_HASBUFFER && gco2ud(o)->udtype == UDTYPE_BUFFER) {
      SBufExt *sbx = (SBufExt *)uddata(gco2ud(o));
      if (sbufiscow(sbx) && gcref(sbx->cowref)) gc_markobj(g, gcref(sbx->cowref));
      if (gcref(sbx->dict_str)) gc_markobj(g, gcref(sbx->dict_str));
      if (gcref(sbx->dict_mt))  gc_markobj(g, gcref(sbx->dict_mt));
    }
  } else if (LJ_UNLIKELY(gct == ~LJ_TUPVAL)) {
    GCupval *uv = gco2uv(o);
    gc_marktv(g, uvval(uv));
    if (uv->closed) gray2black(o);  /* Closed upvalues are never gray. */
  } else if (gct != ~LJ_TSTR && gct != ~LJ_TCDATA) {
    setgcrefr(o->gch.gclist, g->gc.gray);
    setgcref(g->gc.gray, o);
  }
}
```

叶对象 `GCstr` 与 `GCcdata` 仅清白位即完成标记、不入队；`GCudata`（含 LuaJIT 2.1 `string.buffer` `UDTYPE_BUFFER` 的 `cowref`/`dict_str`/`dict_mt` 引用）与封闭 `GCupval` 原地标完固定子引用即直转黑；开放 `GCupval` 保持灰态由 `atomic()` 的 `gc_mark_uv()` 沿 `g->uvhead` 复核。真正入 `gc.gray` 的五类容器由 `propagatemark()`（`src/lj_gc.c:324-364`）逐个弹出并返回字节估值（GC64 口径经 `calc/13.py` 核验）：

| 容器类型 | 遍历子引用范围 | 转黑或回队列 | `propagatemark()` 字节估值公式 | GC64 典型单对象估值 |
|---|---|---|---|---|
| `GCtab` | `metatable`、非弱值数组段、非弱键/值哈希段 | 弱表 `black2gray` 进 `weak`；普通表转黑 | `64 + 8*asize + 24*(hmask+1)` | 空表 64 B；64 槽 1,600 B；131,072 槽 3.00 MiB |
| `GCfunc` | `env`、`GCproto` 及 `nupvalues` 个 Upvalue | 转黑 | `sizeLfunc(n)` / `sizeCfunc(n)` | 2 个 Upvalue 的 Lua 闭包 56 B |
| `GCproto` | `chunkname`、`sizekgc` 常量、根 Trace 链 `pt->trace` | 转黑 | `pt->sizept` | 典型函数约 1–4 KiB |
| `lua_State` | 栈底至 `top`、`env`、帧链隐藏函数并收缩冗余栈 | 永不转黑，`black2gray` 进 `grayagain` | `96 + 8*stacksize` | 初始 48 槽协程 480 B（头 96 B + 栈 384 B） |
| `GCtrace` | `T->nk..REF_TRUE` 中 `IR_KGC`、`link`/`next*`、`startpt` | 转黑 | 对齐 `sizeof(GCtrace)` + IR + Snap | 典型热 Trace 约 1–8 KiB |

由于 `propagatemark()` 以整个对象为不可切分原子单位，一张 131,072 槽（约 10 万键）哈希表估值达 3,145,792 B（3.00 MiB）——相当于默认 `stepmul = 200` 单步预算（2,000 B）的 1,572.9 倍，即便在增量 `GCSpropagate` 阶段出队时也会一次性透支千倍预算。

### 1.3 六态状态机流转、协程缩栈与 `lj_gc_fullgc()` 双轮代价

`src/lj_gc.h:12-14` 锁定六态枚举顺序，`gc_onestep()`（`src/lj_gc.c:661-725`）驱动全周期 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)：

1. **`GCSpause`（0）**：`gc_mark_start()` 清空三队列、标记五大根（`mainthread`、环境表、`vmthread`、`registrytv`、全量 `gcroot[]`），切入 `GCSpropagate`（代价 0）。
2. **`GCSpropagate`（1）**：每次弹 1 个灰对象调 `propagatemark()`；遍历协程时经 `gc_traverse_frames()` 与 `lj_state_shrinkstack()` 收缩冗余栈，`GCSatomic` 重扫时清零 `th->top` 以上残槽。`gray` 清空后切入 `GCSatomic`。
3. **`GCSatomic`（2）**：若 `tvref(g->jit_base)` 非空则返 `LJ_MAX_MEM` 促退解释器；退回后不可中断跑完 `atomic()`、翻转 `currentwhite` 并切入 `GCSsweepstring`。
4. **`GCSsweepstring`（3）**：每步清 1 条 `str.tab[sweepstr++]`，扣减 `estimate`，固定代价 `GCSWEEPCOST = 10`；越 `str.mask` 切入 `GCSsweep`。
5. **`GCSsweep`（4）**：每步扫 `GCSWEEPMAX = 40` 个主链对象（遇线程顺扫 `openupval`），释放旧白并洗白活对象，固定代价 400。抵链尾时若 `str.num <= (str.mask >> 2)` 且 `str.mask > LJ_MIN_STRTAB * 2 - 1`（511）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h) 则半缩字符串表；`mmudata` 非空进 `GCSfinalize`，为空直跳 `GCSpause` 并清零 `debt`。
6. **`GCSfinalize`（5）**：拦截 `jit_base`，每次摘 1 个 `mmudata` 跑 `gc_finalize()`，固定代价 `GCFINALIZECOST = 100`；清空后回 `GCSpause`。

![六态增量三色GC状态机流转与双白翻转不变量守卫](assets/13-incremental-tricolor-gc-barriers/fig-03.svg)

手动 `collectgarbage("collect")` 进入 `lj_gc_fullgc()`（`src/lj_gc.c:781-803`）若撞上标记半途（`state <= GCSatomic`），会先清空三标记链、快进到 `GCSsweepstring` 用未翻转的 `currentwhite` 把全堆先「保活洗白」扫一遍，再从 `GCSpause` 跑一整轮完整 GC——热路径手动 Full GC 往往背负双倍 STW 代价。

---

## 2. 前向与后向写屏障：表为何向后退，以及 JIT 如何折叠屏障

增量标记的安全底线是强三色不变量：黑色对象绝不能直接指向白色对象。维护该不变量有前向（把白子对象推灰）与后向（把黑父对象退灰重扫）两条路线，LuaJIT 2.1 按容器写入频次拆成双轨。

### 2.1 `GCtab` 后向写屏障与「表不删死键」的底层权衡

Lua 程序九成以上堆写落在 `GCtab` 上。若表用前向屏障，连续 1,000 次覆写 `t.req_id = tmp_str` 不仅每写双查两对象 `marked`，更会把早已被覆写的 999 个短命字符串全部标活制造海量漂浮垃圾。`src/lj_gc.h:81-101` 因此为表配备内联后向屏障 `lj_gc_barrierback()` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)：

```c
/* LuaJIT/src/lj_gc.h:81-101 (b82d612fe6) */
static LJ_AINLINE void lj_gc_barrierback(global_State *g, GCtab *t)
{
  GCobj *o = obj2gco(t);
  black2gray(o);
  setgcrefr(t->gclist, g->gc.grayagain);
  setgcref(g->gc.grayagain, o);
}

#define lj_gc_anybarriert(L, t)  \
  { if (LJ_UNLIKELY(isblack(obj2gco(t)))) lj_gc_barrierback(G(L), (t)); }
#define lj_gc_barriert(L, t, tv) \
  { if (tviswhite(tv) && isblack(obj2gco(t))) \
      lj_gc_barrierback(G(L), (t)); }
```

该设计包含两项关键取舍：

- **单次熔断与 `grayagain` 防乒乓**：黑表首次被写时清黑位并头插 `grayagain`（不插 `gray` 以防下步立刻扫黑陷入乒乓）；同周期后续写入测 `isblack(t)` 全为假，直到 `GCSatomic` 按最新快照重扫，期间被覆写的短命值当轮直接回收。
- **为何普遍使用不查值色的 `lj_gc_anybarriert`**：`src/lj_obj.h:114-146` 阐明了原因 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。与 Lua 5.1 标记 `LUA_TDEADKEY` 不同，LuaJIT 在 `t[k] = nil` 时保留 `Node->key` 原引用，仅清 `Node->val`，以保持哈希槽地址恒定、允许 JIT 将 `IR_HREF`/`IR_HREFK` 跨 GC 步进做 LICM（仅在 `IR_NEWREF` 扩容时清理死键）。代价是死键隐式复活：黑表删掉 `t[k_obj] = nil` 使 `k_obj` 变白后，若再写纯整数 `t[k_obj] = 42` 会隐式激活白色 `k_obj`。只测 `isblack(t)` 的 `lj_gc_anybarriert`（亦用于 `lj_tab_newkey()` `src/lj_tab.c:506` [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)）既堵住键复活，又把热路径压成单条位测试。

![黑色热表写入后向拉回grayagain与前向标灰时序](assets/13-incremental-tricolor-gc-barriers/fig-05.svg)

后向屏障的反转点同样尖锐：小表高频写极省，但十万槽级的黑色常驻表在 `GCSpropagate` 期哪怕只被改写 1 个统计字段，整张 3.00 MiB 大表就会退灰入 `grayagain`，强迫 `GCSatomic` 阻塞事件循环重扫全部 131,072 个 `Node`。

### 2.2 非表对象前向屏障、`lj_gc_barrieruv` 与八条 `NOBARRIER` 豁免

`GCfunc`、`GCudata`、封闭 `GCupval` 与 `GCtrace` 极少改写字段，统一采用前向屏障 `lj_gc_barrierf()`（`src/lj_gc.c:808-832`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)：

```c
/* LuaJIT/src/lj_gc.c:808-832 (b82d612fe6) */
void lj_gc_barrierf(global_State *g, GCobj *o, GCobj *v)
{
  if (g->gc.state == GCSpropagate || g->gc.state == GCSatomic)
    gc_mark(g, v);     /* 传播期向前推进前沿 */
  else
    makewhite(g, o);   /* 清扫期提前洗白黑父对象，免后续屏障 */
}

void LJ_FASTCALL lj_gc_barrieruv(global_State *g, TValue *tv)
{
#define TV2MARKED(x) \
  (*((uint8_t *)(x) - offsetof(GCupval, tv) + offsetof(GCupval, marked)))
  if (g->gc.state == GCSpropagate || g->gc.state == GCSatomic)
    gc_mark(g, gcV(tv));
  else
    TV2MARKED(tv) = (TV2MARKED(tv) & (uint8_t)~LJ_GC_COLORS) | curwhite(g);
#undef TV2MARKED
}
```

传播期调用 `gc_mark(g, v)` 标灰新值、黑父保持黑；清扫期三色不变量已无须维系，反而提前 `makewhite(g, o)` 洗白父对象以省去后续重复触发。封闭 Upvalue 专属的 `lj_gc_barrieruv()` 直接接收 `&uv->tv`，清扫期用 `TV2MARKED` 负偏移原地改 `marked`；开放 Upvalue 离开作用域关闭时，`lj_gc_closeuv()`（`src/lj_gc.c:835-855`）拷贝栈值进 `uv->tv`、挂入 `gc.root`，若原为灰态则在传播期转黑并补调 `lj_gc_barrierf()`、清扫期直接洗白；新 Trace 挂接原型时经 `lj_gc_barriertrace()` 补标。

`src/lj_obj.h:100-110` 明确列出 8 条 `NOBARRIER` 豁免（源码每处省略皆标注释审计）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：源非 GC 对象/`NULL`；目标为 `global_State` 根；目标为 `lua_State` 字段；目标为 Lua 栈槽；目标为开放 Upvalue；目标为刚新建白对象且期间无 GC 步进；自引用；目标已持有该对象。由此，绝大多数寄存器与局部槽赋值零写屏障成本。

![后向表屏障与前向对象屏障及豁免规则四路对照](assets/13-incremental-tricolor-gc-barriers/fig-04.svg)

### 2.3 汇编解释器与 JIT 后端落地：`barrierback`、`asm_tbar` 与 `FOLD` 消屏障

x86-64 DynASM 解释器 `src/vm_x64.dasc:378-383` 对表写先做 `test byte TAB:RB->marked, LJ_GC_BLACK`，偶发命中才执行 4 条指令的 `barrierback` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)：

```asm
; LuaJIT/src/vm_x64.dasc:378-383 (b82d612fe6)
.macro barrierback, tab, reg
  and byte tab->marked, (uint8_t)~LJ_GC_BLACK   ; black2gray(tab)
  mov reg, [DISPATCH+DISPATCH_GL(gc.grayagain)]
  mov [DISPATCH+DISPATCH_GL(gc.grayagain)], tab
  mov tab->gclist, reg
.endmacro
```

在 Trace JIT 中，`src/lj_record.c:1680-1681,1862` 仅对可能复活键或写 GC 值的表存储发 `IR_TBAR`，对封闭 Upvalue 存储发 `IR_OBAR` [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)。在线 `FOLD` 优化器 `src/lj_opt_fold.c:2443-2461` 实施两级消除 [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)：

```c
/* LuaJIT/src/lj_opt_fold.c:2443-2461 (b82d612fe6) */
LJFOLD(TBAR any)
LJFOLD(OBAR any any)
LJFOLDF(barrier_tab)
{
  TRef tr = lj_opt_cse(J);
  if (gcstep_barrier(J, tref_ref(tr))) return EMITFOLD;
  return tr;
}

LJFOLD(TBAR TNEW)
LJFOLD(TBAR TDUP)
LJFOLDF(barrier_tnew_tdup)
{
  if (fins->op1 < J->chain[IR_LOOP]) return NEXTFOLD;
  return DROPFOLD;
}
```

无 GC 步进阻隔的同表连续写经 `barrier_tab` CSE 只留 1 条 `IR_TBAR`（死存储消除 `lj_opt_dse_ustore` 同步摘除冗余 `IR_OBAR`）；循环内新建 `IR_TNEW`/`IR_TDUP` 必为白色，`barrier_tnew_tdup` 直接 `DROPFOLD` 删屏障，从而避免 `src/lj_opt_sink.c:89` 将其标记为逃逸，解锁 Allocation Sinking 零堆分配。后端发射时，x86-64 `asm_tbar()`（`src/lj_asm_x86.h:1929-1942`）生成 6 条内联指令零函数调用 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)；ARM64 `asm_tbar()`（`src/lj_asm_arm64.h:1299-1314`）刻意把 `STRx [tab, #gclist]` 置于中间防止窥孔器误拼 `LDP`/`STP` [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)。

---

## 3. 步进公式、`setpause`/`setstepmul` 与 `GCSatomic` 尾延迟抖动

### 3.1 `lj_gc_step()` 步进动力学：债务、`1024/100` 截断与 `lua_gc` 控制面

`src/lj_gc.c:32-35` 与 `src/luaconf.h:93-94` 定义默认调度常量：`GCSTEPSIZE = 1024` B、`GCSWEEPMAX = 40`、`GCSWEEPCOST = 10`、`GCFINALIZECOST = 100`、`LUAI_GCPAUSE = 200`、`LUAI_GCMUL = 200` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h)。启动时 `cpluaopen()` 置 `threshold = 4 * total` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)，此后 `total >= threshold` 触发 `lj_gc_step()`（`src/lj_gc.c:728-757`）：

```c
/* LuaJIT/src/lj_gc.c:728-757 (b82d612fe6) */
int LJ_FASTCALL lj_gc_step(lua_State *L)
{
  global_State *g = G(L);
  GCSize lim;
  int32_t ostate = g->vmstate;
  setvmstate(g, GC);
  lim = (GCSTEPSIZE/100) * g->gc.stepmul;
  if (lim == 0) lim = LJ_MAX_MEM;
  if (g->gc.total > g->gc.threshold)
    g->gc.debt += g->gc.total - g->gc.threshold;
  do {
    lim -= (GCSize)gc_onestep(L);
    if (g->gc.state == GCSpause) {
      g->gc.threshold = (g->gc.estimate/100) * g->gc.pause;
      g->vmstate = ostate;
      return 1;
    }
  } while (sizeof(lim) == 8 ? ((int64_t)lim > 0) : ((int32_t)lim > 0));
  if (g->gc.debt < GCSTEPSIZE) {
    g->gc.threshold = g->gc.total + GCSTEPSIZE;
    g->vmstate = ostate;
    return -1;
  } else {
    g->gc.debt -= GCSTEPSIZE;
    g->gc.threshold = g->gc.total;
    g->vmstate = ostate;
    return 0;
  }
}
```

这里有五条决定线上行为的硬机制（经 `calc/13.py` 复算）：

1. **`1024 / 100 = 10` 整数截断**：每步预算为 $`\text{lim} = \lfloor \text{GCSTEPSIZE} / 100 \rfloor \times \text{stepmul} = 10 \times \text{stepmul}`$，每分配 1,024 B 换取的推进比为 $`r = (10 \times \text{stepmul}) / 1024`$。默认 `stepmul = 200` 得 `lim = 2,000` B（$`r = 1.9531\times`$，单步容 5 批 `GCSsweep` 200 对象、200 条字符串链或 20 个终结器）；`stepmul = 100` 仅 `1,000 < 1,024`（$`r = 0.9766\times`$），追平分配需 `stepmul >= 103`。
2. **`stepmul = 0` 退化为纯 STW**：`if (lim == 0) lim = LJ_MAX_MEM;`（GC64 为 $`2^{47}`$ B [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)），单次跑穿全周期；暂停收集需用 `collectgarbage("stop")`（置 `threshold = LJ_MAX_MEM`）。
3. **无符号减法与有符号判停**：`gc_onestep()` 在 JIT 遇 `GCSatomic`/`GCSfinalize` 返 `LJ_MAX_MEM`，令无符号 `lim` 下溢为负有符号值并立即跳出循环。
4. **`gc.debt` 分摊大块突发分配**：越限字节计入 `debt`，每步最多偿还 1,024 B 并设 `threshold = total`（返回 0），直至 `debt < 1024` 才前推 `threshold = total + 1024`（返回 -1）。
5. **`lua_gc()`（`src/lj_api.c:1243-1288`）控制语义**：`LUA_GCRESTART` 传 `data == -1` 时按 `(total/100)*pause` 重算门槛，否则置 `threshold = total`；`LUA_GCSTEP` 按 `data << 10` 压低门槛循环步进；`LUA_GCCOUNT`/`COUNTB` 返回 `total >> 10` 与 `total & 0x3ff` [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)。

### 3.2 JIT 侧 `asm_gc_check` 批处理步进与强制 Side Exit

JIT 汇编器 `src/lj_asm.c` 用 `as->gcsteps` 累计本段循环内的分配 IR（`TNEW`/`TDUP`/`SNEW`/`CNEW`/`CALLA`），仅在循环回边或出口前发一次 `asm_gc_check()`（`src/lj_asm_x86.h:2817-2846`、`src/lj_asm_arm64.h:1845-1869`）[[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h) [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)：热路径 3 指令比较 `gc.total < gc.threshold` 短跳绕过；越界时批调 `lj_gc_step_jit(g, as->gcsteps)` 同步 `L->base`/`L->top` 并循环偿债，最后返回 `(state == GCSatomic || state == GCSfinalize)` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。返回 1 即触发 Side Exit 经 Snapshot 物化寄存器与下沉表后回解释器跑 `atomic()` 或 `gc_finalize()`；x86-64 在 `lj_gc_step_jit` 超出 32 位相对跳转范围走间接调用时预置 `XI_NOP`（直接 `call rel32` 则直接按目标地址识别），ARM64 预置 `ARM64_NOPATCH_GC_CHECK`，防止 `lj_asm_patchexit()` 误补成 Side Trace（避免 `LuaJIT#622` 饿死 GC）。

![分配债务步进与JIT遇原子阶段强退引发尾延迟毛刺](assets/13-incremental-tricolor-gc-barriers/fig-06.svg)

### 3.3 `GCSatomic` 不可中断停顿五项开销与 `pause`/`stepmul` 量化矩阵

`atomic()`（`src/lj_gc.c:621-658`）是全周期唯一的不可中断黑盒 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)：

```c
/* LuaJIT/src/lj_gc.c:621-658 (b82d612fe6) */
static void atomic(global_State *g, lua_State *L)
{
  size_t udsize;
  gc_mark_uv(g);  gc_propagate_gray(g);             /* A. 开放 Upvalue */
  setgcrefr(g->gc.gray, g->gc.weak); setgcrefnull(g->gc.weak);
  gc_markobj(g, L);
#if LJ_HASFFI
  if (ctype_ctsG(g) && ctype_ctsG(g)->L) gc_markobj(g, ctype_ctsG(g)->L);
#endif
  gc_traverse_curtrace(g); gc_mark_gcroot(g); gc_propagate_gray(g); /* B. 弱表+根 */
  setgcrefr(g->gc.gray, g->gc.grayagain); setgcrefnull(g->gc.grayagain);
  gc_propagate_gray(g);                             /* C. grayagain 重扫 */
  udsize = lj_gc_separateudata(g, 0);
  gc_mark_mmudata(g); udsize += gc_propagate_gray(g); /* D. 终结器保活 */
  gc_clearweak(g, gcref(g->gc.weak));               /* E. 清理弱表+翻白 */
  lj_buf_shrink(L, &g->tmpbuf);
  g->gc.currentwhite = (uint8_t)otherwhite(g);
  g->strempty.marked = g->gc.currentwhite;
  setmref(g->gc.sweep, &g->gc.root);
  g->gc.estimate = g->gc.total - (GCSize)udsize;
}
```

线性推高网关尾延迟的是三项：阶段 C 重扫全部热写黑表与存活协程栈；阶段 B + E 对弱表做二次传播加逐槽擦除（含 `GCSpropagate` 合计三遍）；阶段 D 递归标记待终结 Userdata 可达子图。

以常驻存活集 $`L = 200\text{ MiB}`$、持续分配速率 $`R = 40\text{ MiB/s}`$、单周期等价工作量 $`W_{\text{cycle}} \approx 1.25\,L = 250\text{ MiB}`$ 为基准，经 `calc/13.py` 复算五组 `pause`/`stepmul` 配置：

| 配置名称 | `pause` / `stepmul` | 启动阈值 | 单步预算 `lim` | 推进比 $`r`$ | 收集期新增分配 | 稳态堆峰值 | 周期时长 | 适用画像 |
|---|---|---|---|---|---|---|---|---|
| 上游默认 | 200 / 200 | 400.0 MiB | 2,000 B | 1.953x | 128.0 MiB | 528.0 MiB | 8.20 s | 内存宽裕的批处理脚本 |
| 收紧休眠 | 150 / 200 | 300.0 MiB | 2,000 B | 1.953x | 128.0 MiB | 428.0 MiB | 5.70 s | 内存偏紧、保微秒单步 |
| 网关平衡 | 120 / 400 | 240.0 MiB | 4,000 B | 3.906x | 64.0 MiB | 304.0 MiB | 2.60 s | OpenResty/Kong 数据面起点 |
| 激进压峰 | 110 / 1000 | 220.0 MiB | 10,000 B | 9.766x | 25.6 MiB | 245.6 MiB | 1.14 s | Kong 控制面配置重载压峰 |
| 病态饥饿 | 200 / 50 | 400.0 MiB | 500 B | 0.488x | 512.0 MiB | 912.0 MiB | 17.80 s | 追赶慢于分配，堆逼近 OOM |

`120/400` 相比默认把堆峰值压低 42.4%（528.0 → 304.0 MiB）且单步预算仍可控在 4,000 B；但无论怎么调 `pause`/`stepmul`，都无法缩短 `GCSatomic` 的单次停顿，压缩原子毛刺只能靠削减 `grayagain`、弱表与终结器体积。

![面向高并发网关的GC参数调优与堆外隔离决策树](assets/13-incremental-tricolor-gc-barriers/fig-07.svg)

---

## 4. 弱表、`ffi.gc` 终结器链与 LuaJIT 3.0 New GC 搁置之谜

### 4.1 弱表三态陷阱：字符串豁免与无 Ephemeron 环漏

元表 `__mode` 含 `'k'` 置 `LJ_GC_WEAKKEY`、含 `'v'` 置 `LJ_GC_WEAKVAL`。对照 `gc_traverse_tab()` 与 `gc_mayclear()`（`src/lj_gc.c:174-222,457-470`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)，需警惕四项语义细节：

1. **字符串不能作弱引用**：`gc_mayclear()` 对 `tvisstr(o)` 调用 `gc_mark_str(strV(o))` 并返回 0——因字符串按不可变值语义处理，企图用 `__mode = "v"` 弱值表缓存字符串自动淘汰，结果只会永久保活直至 OOM；有界字符串缓存应使用 `resty.lrucache` 或 `ngx.shared.DICT`。
2. **三遍遍历成本**：`propagatemark()` 将弱表 `black2gray` 保持灰色，使其在 `GCSpropagate`、原子二次标记与 `gc_clearweak` 共扫三遍，其中两遍落在不可中断停顿内。
3. **无 Lua 5.2 Ephemeron 语义**：`__mode = "k"` 弱键表若值表强引用自身键（`cache[k] = { owner = k }`），值标记会反向标活键形成永久泄漏环。
4. **已终结 Userdata 键值不对称清理**：`gc_mayclear()` 仅当 `val == 1` 且 `isfinalized()` 时剔除，即立刻从弱值表抹除而保留在弱键表中，以便 `__gc` 回调自身还能查回关联状态。

### 4.2 双轨终结器：`GCudata`、`GCROOT_FFI_FIN` 位掩码魔法与独立 `vmthread`

LuaJIT 2.1 仅支持 `GCudata`（`__gc`）与 FFI `GCcdata`（`ffi.gc`）两类终结器，分别入队 `mmudata`：

- **`GCudata`（`GCSatomic` 分离）**：`lj_gc_separateudata(g, 0)` 扫 `mainthread->nextgc` 后段，摘出白色未终结且含 `MM_gc` 者入 `mmudata` 并经 `gc_mark_mmudata()` 保活子图；`GCSfinalize` 跑完 `__gc` 洗白挂回，至少跨两轮 GC 释放。
- **FFI `GCcdata`（`GCSsweep` 复活）**：为免每个 `GCcdata` 增元表字段 [[21]](https://github.com/LuaJIT/LuaJIT/issues/659)，`lj_ctype_initfin()`（`src/lj_ctype.c:650-659`）创建自元表弱键表锚定于 `g->gcroot[GCROOT_FFI_FIN]`（2024 年 `LuaJIT#1168` 提交 `f5affaa6c4` 将其升格为 GC 根消除堆 UAF [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.c) [[23]](https://github.com/LuaJIT/LuaJIT/issues/1168)）。`lj_cdata_setfin()`（`src/lj_cdata.c:87-104`）写入 `GCROOT_FFI_FIN[cd] = fin` 并置 `LJ_GC_CDATA_FIN` [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c)。`src/lj_gc.c:191-193` 遇 `GCROOT_FFI_FIN` 设 `weak = (int)(~0u & ~LJ_GC_WEAKVAL)`，一举实现不进 `gc.weak`（防 `gc_clearweak` 提前删回调）、仅标值 `fin` 不标键 `cd`、负返回值允许转黑。待 `GCSsweep` 遇旧白 `cd`，`lj_cdata_free()` 见 `LJ_GC_CDATA_FIN` 将其复活挂入 `mmudata`；`GCSfinalize` 取出清空回调后执行。

2025 年 11 月提交 `5c647754a6`（`#1403`）加固了 `gc_call_finalizer()`：终结器切至独立 `vmthread(g)` 经 `lj_vm_pcall()` 执行，事前中止录制 Trace、以 `hook_entergc()` 关钩子（防 `#512` 采样竞态）、置 `threshold = LJ_MAX_MEM` 冻结嵌套 GC；`lua_close()` 最多 10 轮迭代清理晚生对象 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)。使用 `ffi.gc()` 需避开两条暗礁：终结器闭包经 Upvalue 捕获 `cdata` 会通过 `GCROOT_FFI_FIN` 形成永生环直至关机（`LuaJIT#659`，回调应一律用形参 [[21]](https://github.com/LuaJIT/LuaJIT/issues/659)）；JIT `snap_usedef()` 只保留后续 IR 实读槽位，`local blob = ffi.new("int[2]"); local p = blob + 1` 后仅用 `p` 时触发 GC 会提前释放 `blob`（`LuaJIT#1167` [[22]](https://github.com/LuaJIT/LuaJIT/issues/1167) [[30]](https://luajit.org/ext_ffi_semantics.html)），需显式锚定至指针消费结束。

### 4.3 为什么 LuaJIT 2.1 放弃了早期规划的「New GC」

2012 年 Mike Pall 在 `wiki.luajit.org/New-Garbage-Collector` 提出下一代 GC 蓝图（`LuaJIT#38`），旨在取代大堆下缓存失效率过高的 Lua 5.1 链式收集器 [[18]](https://github.com/LuaJIT/LuaJIT/issues/38) [[20]](https://github.com/tarantool/tarantool/wiki/LuaJIT-3.0-new-Garbage-Collector)：以统一对齐 Arena + 16 B 单元取代独立分配器，把块/标记位图集中放在 Arena 头部令清扫零加载对象本体，将字符串/纯值 CData 隔离进不可遍历 Arena，并用四色增量算法加顺序存储缓冲（SSB）实现非移动式分代收集。

该方案在 2.1 长期搁置源于四重硬约束：（1）7 份 `vm_*.dasc` 汇编（x86/x64/ARM/ARM64/PPC/MIPS/MIPS64）与 5 份 `lj_asm_*.h` 后端在数百处硬编码了 `GCHeader`/`GCRef`/`marked` 与 `IR_TBAR`/`asm_gc_check`，换装等同重写 VM；（2）OpenResty/Kong/APISIX/Tarantool/Neovim 依赖 2.1 稳定 ABI 与多平台兼容；（3）2017–2018 年 Cloudflare 资助伦敦国王学院（KCL）Laurence Tratt 与 Thomas Fransham 确实推进了 New GC 原型，能够运行多数小程序与部分大程序，但尚未收口到可与现有 Lua GC 开展基准评测的程度 [[29]](https://blog.cloudflare.com/more-consistent-luajit-performance/)（同期外部 C 库 QCGC 接入 PyPy 验证），但补全 FFI/下沉/全架构 JIT 协同的工程量远超资助周期未能并入主干；（4）2023 年 `LuaJIT#1092` 正式将 New GC（`#38`）、分配器限额与辅助内存步进连同现代 64 位 ISA（x86-64-v3 / ARMv8 / RV64）、Lua 自举 VM 及统一 XI-SSA 一并划归 v3.0 [[19]](https://github.com/LuaJIT/LuaJIT/issues/1092)。

![Lua5.1链式GC到LuaJIT3.0新GC演进与搁置](assets/13-incremental-tricolor-gc-barriers/fig-08.svg)

对照 Go 1.26 Green Tea 并发三色 GC、Erlang BEAM 每进程私有分代堆与 HotSpot ZGC 并发搬迁，LuaJIT 2.1 的定位清晰可见：以 1 字节对象头、4 指令表屏障与零读屏障换取极致单线程原生算力，同时把控制堆内活集、避免热写大表与堆外化的职责留给架构设计。

---

## 5. 典型故障与公开事故：尾延迟毛刺、终结器正反馈 OOM 与 `GCSatomic` 根集漏标

### 5.1 【公开事故】Cloudflare Bot Management（2023）：边缘 4,600 万 RPS 下 LuaJIT 增量 GC 抖动与高尾延迟治理

- **事件与现场**：Cloudflare 工程博客（Alex Bocharov，2023-06-19）披露其全球边缘 Bot Management 特征链路重构复盘 [[28]](https://blog.cloudflare.com/scalable-machine-learning-at-cloudflare/)。边缘平均处理超 4,600 万 HTTP 请求/秒（峰值超 6,300 万请求/秒）；旧版 Lua（LuaJIT）模块每请求经 Unix 域套接字以 memcached 协议向本地 Go 特征平台（Gagarin）拉取特征，高峰期触发高尾延迟与超时。
- **根因**：Unix 域套接字 CPU 争用叠加 Lua 垃圾回收器抖动。高频 IPC 拉取与反序列化在单线程 LuaJIT 堆内制造短命字符串与临时表，推高分配债务并频密触发 `lj_gc_step()` 与不可中断 `GCSatomic`，冻结同事件循环的并发连接。
- **处置与收益**：Cloudflare 开源 Rust 无等待内存映射库 `mmap-sync`（结合 `rkyv` 零拷贝反序列化与原子活跃读者计数），构建零分配引擎 BLISS。上线后整体 HTTP 平均延迟降 12.5%、Bot Management 平均延迟降 55.93%；按 4,600 万 req/s 省 523 μs/req 核算（`calc/13.py`：24,058.0 CPU-天/天 ≈ 65.91 CPU-年/天），日省超 24,000 天处理时间 [[28]](https://blog.cloudflare.com/scalable-machine-learning-at-cloudflare/)。将大状态与高频特征下沉至零拷贝共享内存（`mmap` / `ngx.shared.DICT`）才是压低 P99 的治本路径。

### 5.2 【公开事故】Tarantool / LuaJIT（`#1247` 与 `#1350`，2024–2025）：`GCROOT_FFI_FIN` 弱键终结器表移除重哈希触发 `gc.estimate`/`threshold` 正反馈 OOM

- **事件与前半程（`#1247`）**：Tarantool 维护者 Sergey Kaplun 与 Sergey Bronnikov 在 2024–2025 年上报了两起关联 FFI 终结器事故 [[24]](https://github.com/LuaJIT/LuaJIT/issues/1247) [[25]](https://github.com/LuaJIT/LuaJIT/issues/1350)。2024 年 8 月前 `GCSfinalize` 结束前会调 `lj_tab_rehash()` 缩容 `GCROOT_FFI_FIN`；进程逼近内存上限且由 `lj_gc_step_jit()`/`lj_trace_exit()` 驱动时，`newhpart()` 抛 `LUA_ERRMEM`，因 `vmstate = ~LJ_VMST_GC` 被误当作 Trace 号传入 `lj_trace_unwind()` 引发崩溃。上游于 2024-08-19 提交 `fb22d0f80f` 删去周期尾重哈希。
- **后半程（`#1350`）与正反馈复算**：七个月后，Tarantool 复现脚本循环 1 亿次分配 24 B `ffi.new("uint8_t[8]")` 并绑定 `ffi.gc(obj, dec)`、每 350 万次丢弃表引用 [[25]](https://github.com/LuaJIT/LuaJIT/issues/1350)。`calc/13.py` 复算：首批将 `GCROOT_FFI_FIN` 扩至 $`2^{22}`$ 槽（96.00 MiB），丢弃后空壳不缩容全额计入 `gc.estimate`，`pause = 200` 令 `threshold` 骤抬 +192.00 MiB，放任下窗口堆积更多待终结对象迫使表继续倍增（$`2^{23} \to 2^{25}`$，仅哈希段即占 0.75 GiB）。
- **实测对比与教训**：带 `fb22d0f80f` 主干在第 9,200 万次迭代处未终结对象飙至 33,044,640 个、堆达 3.06 GiB 被 OOM Killer 击杀；回退重哈希后 1 亿次全程稳态仅 0.20–0.36 GiB（202 s 完结回落 0.11 GiB）。基线 `b82d612fe6` 下 `#1350` 仍开放；高频短命 FFI 资源应以显式 `free()` 或池化替代 `ffi.gc()`。

### 5.3 【公开事故】LuaJIT（`#1405` 与 `#1506`，2025–2026）：`GCSatomic` 漏标 `CTState->L` 致 `GCSsweepstring` 窗口期 FFI 回调触发 `store to dead GC object` 与 UAF 崩溃

- **事件与故障窗口**：2025 年 11 月 `LuaJIT#1405`（`@ZumiKua`）与 2026 年 8 月 `LuaJIT#1506`（zyxwvu Shi）揭露了双白位清扫窗口的根集漏标漏洞 [[26]](https://github.com/LuaJIT/LuaJIT/issues/1405) [[27]](https://github.com/LuaJIT/LuaJIT/issues/1506)。`CTState->L` 缓存最近执行 FFI 操作的 `lua_State *` 供 FFI Callback 重入：`#1405` 中短命协程释放后 `cts->L` 悬空致 UAF，上游在 `lj_state_free()`（`src/lj_state.c:386-387`）补上重置回 `mainthread(g)` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)。但 `#1506` 开启 `-DLUA_USE_ASSERT` 后，回调仍稳定在 `g->gc.state == 3`（`GCSsweepstring`）命中 `checklivetv: store to dead GC object`——因 `atomic()` 漏标 `cts->L`，翻转白位后协程已满足 `isdead(g, cts->L)`，却尚未步入 `GCSsweep` 调 `lj_state_free()`；在这段「逻辑已死、物理未释」窗口中回调借该死协程压栈写对象引发腐败。
- **修复与启示**：2026-08-18 提交 `71797fa75f` 在 `atomic()`（`src/lj_gc.c:632-635`）补标 `cts->L` 并在 `lj_ccallback_enter()` 加 `lua_assert(!isdead(g, obj2gco(L)))` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。压测环境常备 `-DLUA_USE_ASSERT` 构建可在静默 UAF 爆发前直接定位漏标对象与 `g->gc.state`。

### 5.4 【示意】单 Worker 网关 200 MiB 常驻路由缓存 + 40 MiB/s 短命分配：`GCSatomic` 停顿与三层隔离定量推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/13.py` 确定性复算）。

设某高并发 API 网关的单 Nginx Worker 运行在 GC64 模式，LuaJIT 堆常驻存活集 200 MiB（路由规则、鉴权策略与租户元数据），在 5,000 RPS 下每请求产生 8 KiB 短命对象，分配速率 $`R = 40\text{ MiB/s}`$。

改造前基线（默认 `200/200` + 热写大表）：热路径更新 8 张各 131,072 槽（单张 3.00 MiB）的黑色路由/指标表，另挂 50,000 个弱槽与 4,000 条并发轻线程（GC64 初始栈 48 槽）。默认每 8.20 s 一轮 GC，堆峰达 528.0 MiB；8 张表在 `GCSpropagate` 期各写一次即全部进 `grayagain`（1,048,576 个 `Node`，24.00 MiB）。取随机访存单 `Node` 中位 25 ns（18–35 ns）、单栈槽 10 ns 估算不可中断 `GCSatomic`：
- `grayagain` 重扫：$`1,048,576 \times 25\text{ ns} = 26.21\text{ ms}`$（18.87–36.70 ms）；
- `gc_clearweak` 50,000 槽：$`50,000 \times 25\text{ ns} = 1.25\text{ ms}`$（0.90–1.75 ms）；
- 4,000 协程栈重扫：$`4,000 \times 48 \times 10\text{ ns} = 1.92\text{ ms}`$；
- 合计单次 `GCSatomic` 停顿 29.38 ms（21.69–40.37 ms），每 8.2 s 冻结同 Worker 全部 4,000 路连接，击穿 P99 < 10 ms 目标。

改造后架构（三层隔离 + `120/400`）：高频计数与大路由迁入 `ngx.shared.DICT`/只读 mmap，大缓冲改显式 FFI 缓冲；L1 路由表改配置变更时整表重建、请求期只读的不可变快照（转黑后零 `barrierback`），热路径经 `tablepool` 复用小表（`grayagain` 收敛至 16 张 × 64 槽 = 1,024 `Node`、25.0 KiB），弱表缩至 2,000 槽、活跃协程收敛至 400 条；启用 `setpause(120)` 与 `setstepmul(400)`。复算结果：`grayagain` 0.026 ms、弱表 0.050 ms、协程 0.192 ms，单次 `GCSatomic` 降至 0.268 ms（降幅 99.09%），堆峰由 528.0 MiB 降至 304.0 MiB，周期 2.60 s 且步进平稳落于微秒级。

![单Worker网关内存三层隔离与GC故障域划分](assets/13-incremental-tricolor-gc-barriers/fig-09.svg)

---

## 6. 生产排障与调优 Runbook

按「分离堆与 RSS → 归因 `G` 状态与 `GCSatomic` → 隔离热表与终结器 → 灰度调步进」四步核查。

- [ ] **1. 分离 Lua 堆与 RSS**：比对 `collectgarbage("count")`（KiB）与 `VmRSS`；`count` 呈稳定锯齿而 RSS 居高时排查 `lj_alloc` 留池或 C 泄漏，勿盲调 GC 频率。
- [ ] **2. `jit.p` 采样看 `G` 状态占比**：短时开启 `jit.p` `v` 模式；`G` 占比持续超 10%–15% 时优先削减热路径临时分配（拼接串、内联闭包、短表）。
- [ ] **3. 采集 `GCState` 快照与队列长度**：用 `orxray analyzer run lj-gc-state -p <PID>`（或 Tarantool `misc.getmetrics()` / GDB `lj-gc`）查 `state`/`total`/`threshold`/`estimate`/`debt` 与 `grayagain`/`weak`/`mmudata`，核实毛刺是否命中 `GCSatomic`（状态 2）。
- [ ] **4. 拉取 GC 引用链排查泄漏**：`estimate` 单调爬升时用 `lj-gco-ref`（或遍历 `_G`/registry）定位 `GC roots → _LOADED → module → table`，给无界缓存加容量上限。
- [ ] **5. 拆除「热写黑色大表」**：清点超 10,000 槽长命模块表；凡热路径存在任意写入，立即把可变字段拆进独立小表或 `ngx.shared.DICT`，保大表只读。
- [ ] **6. 清理字符串弱表与弱键环**：检索 `__mode`，剔除用弱值表淘汰字符串的误用（`gc_mayclear` 强制标活）改用 `resty.lrucache`；消除 `__mode = "k"` 值端指回键的循环引用。
- [ ] **7. 剥离热路径 `ffi.gc()`**：请求级短命 FFI 缓冲改显式 `free()`（`pcall` 兜底）或对象池复用，规避 `#1350` 正反馈 OOM；保留的低频 `ffi.gc()` 核查不经 Upvalue 捕获 `cdata`（`#659`）。
- [ ] **8. 审计 FFI 派生裸指针 GC 锚定**：确认 `ffi.new()` 派生内部指针在消费完前其底层 `cdata` 仍被活跃容器或后续表达式引用，防 `snap_usedef` 提前裁剪（`#1167`）。
- [ ] **9. 清除热路径与高频定时器 Full GC**：移除请求链路和高频定时器里的 `collectgarbage()` / `collectgarbage("collect")`，防止半途洗白双倍扫描与长 STW。
- [ ] **10. 压降分配速率释放下沉红利**：针对 `lj-lua-newgco-size` 热点改用 `table.new`、`table.clear` + `tablepool`、`string.buffer` / `table.concat`，移除热循环内联闭包以配合 `barrier_tnew_tdup` 与 Allocation Sinking。
- [ ] **11. 单机灰度校准 `pause`/`stepmul`**：先在灰度节点 `init_worker_by_lua*` 试行 `setpause(120)` + `setstepmul(400)`（控制面重载可试 `110/1000`），同步观 P99/CPU/`count` 峰值；禁设 `stepmul = 0`（纯 STW）或 `< 103`（推进比 `< 1x`）。
- [ ] **12. 预发压测常备 `-DLUA_USE_ASSERT`**：升级 LuaJIT 或改 C 扩展/FFI 回调/终结器后，用开启断言的构建回放流量，提前拦截 `store to dead GC object` 与漏写屏障（如 `#1506`）。

---

## 延伸阅读

- **本系列衔接**：[LJT-03](./03-gctab-array-hash-brent.md)（`GCtab` 布局与 `tablepool`）、[LJT-10](./10-allocation-sinking-snapshot-exit.md)（Allocation Sinking 与 `barrier_tnew_tdup`）、[LJT-12](./12-nyis-trace-aborts-jit-tuning.md)（NYI 与分配热点）、[LJT-14](./14-lj-alloc-mmap-memory-arena.md)（`lj_alloc` 与 RSS 归还）、[LJT-19](./19-openresty-shdict-lrucache-locks.md)（`shdict` 与 `resty.lrucache`）、[LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)（`jit.p` 采样与火焰图）。
- **跨语言 GC 对照（兄弟书）**：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Green Tea 并发三色 GC）、[Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)（BEAM 每进程私有分代堆）、[Java 源码长卷](https://zyaochen.github.io/java-source-scroll/)（HotSpot G1/ZGC）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言运行时 GC 治理）。

---

## 参考文献

[1] Mike Pall. LuaJIT 2.1 `src/lj_gc.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)

[2] Mike Pall. LuaJIT 2.1 `src/lj_gc.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)

[3] Mike Pall. LuaJIT 2.1 `src/lj_obj.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[4] Mike Pall. LuaJIT 2.1 `src/lj_state.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)

[5] Mike Pall. LuaJIT 2.1 `src/lj_api.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)

[6] Mike Pall. LuaJIT 2.1 `src/luaconf.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/luaconf.h)

[7] Mike Pall. LuaJIT 2.1 `src/lj_def.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[8] Mike Pall. LuaJIT 2.1 `src/lj_udata.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_udata.c)

[9] Mike Pall. LuaJIT 2.1 `src/lj_cdata.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_cdata.c)

[10] Mike Pall. LuaJIT 2.1 `src/lj_ctype.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ctype.c)

[11] Mike Pall. LuaJIT 2.1 `src/lj_tab.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)

[12] Mike Pall. LuaJIT 2.1 `src/lj_record.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[13] Mike Pall. LuaJIT 2.1 `src/lj_asm_x86.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[14] Mike Pall. LuaJIT 2.1 `src/lj_asm_arm64.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)

[15] Mike Pall. LuaJIT 2.1 `src/vm_x64.dasc` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)

[16] Mike Pall. LuaJIT 2.1 `src/lj_opt_fold.c` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)

[17] OpenResty. `openresty/luajit2` `src/lj_gc.c` (`v2.1-20261117`) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_gc.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_gc.c)

[18] Mike Pall. LuaJIT Issue #38: New Garbage Collector (2015) [https://github.com/LuaJIT/LuaJIT/issues/38](https://github.com/LuaJIT/LuaJIT/issues/38)

[19] Mike Pall. LuaJIT Issue #1092: v3.0 Tracking Issue (2023) [https://github.com/LuaJIT/LuaJIT/issues/1092](https://github.com/LuaJIT/LuaJIT/issues/1092)

[20] Mike Pall (Tarantool Wiki Mirror). LuaJIT 3.0 New Garbage Collector Design Specification (2012) [https://github.com/tarantool/tarantool/wiki/LuaJIT-3.0-new-Garbage-Collector](https://github.com/tarantool/tarantool/wiki/LuaJIT-3.0-new-Garbage-Collector)

[21] Sergey Kaplun & Mike Pall. LuaJIT Issue #659: Difference between `ffi.gc()` and `__gc` metamethod behaviour (2021) [https://github.com/LuaJIT/LuaJIT/issues/659](https://github.com/LuaJIT/LuaJIT/issues/659)

[22] Peter Cawley & Mike Pall. LuaJIT Issue #1167: FFI and GC anchors (2024) [https://github.com/LuaJIT/LuaJIT/issues/1167](https://github.com/LuaJIT/LuaJIT/issues/1167)

[23] Sergey Bronnikov. LuaJIT Issue #1168: Heap-use-after-free in `lj_gc_finalize_cdata` on access to `CTState->finalizer` (2024) [https://github.com/LuaJIT/LuaJIT/issues/1168](https://github.com/LuaJIT/LuaJIT/issues/1168)

[24] Sergey Kaplun (Tarantool). LuaJIT Issue #1247: OOM errors during GC step raising in the context of a JIT trace (2024) [https://github.com/LuaJIT/LuaJIT/issues/1247](https://github.com/LuaJIT/LuaJIT/issues/1247)

[25] Sergey Kaplun (Tarantool). LuaJIT Issue #1350: Drawback of dropping the rehashing of the finalizer table (2025) [https://github.com/LuaJIT/LuaJIT/issues/1350](https://github.com/LuaJIT/LuaJIT/issues/1350)

[26] ZumiKua. LuaJIT Issue #1405: FFI callback crash due to `CTState->L` pointing to a freed `lua_State` (2025) [https://github.com/LuaJIT/LuaJIT/issues/1405](https://github.com/LuaJIT/LuaJIT/issues/1405)

[27] zyxwvu Shi & Mike Pall. LuaJIT Issue #1506: `store to dead GC object` in FFI callback (2026) [https://github.com/LuaJIT/LuaJIT/issues/1506](https://github.com/LuaJIT/LuaJIT/issues/1506)

[28] Alex Bocharov (Cloudflare). Every request, every microsecond: scalable machine learning at Cloudflare (2023) [https://blog.cloudflare.com/scalable-machine-learning-at-cloudflare/](https://blog.cloudflare.com/scalable-machine-learning-at-cloudflare/)

[29] Laurence Tratt (King's College London / Cloudflare Blog). More consistent LuaJIT performance (2018) [https://blog.cloudflare.com/more-consistent-luajit-performance/](https://blog.cloudflare.com/more-consistent-luajit-performance/)

[30] Mike Pall. LuaJIT FFI Semantics — Garbage Collection & Finalizers (2026) [https://luajit.org/ext_ffi_semantics.html](https://luajit.org/ext_ffi_semantics.html)

---

上一篇：[LJT-12｜Trace JIT 编译与机器码生成｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md) · [目录](./README.md) · 下一篇：[LJT-14｜垃圾回收与内存分配器｜lj_alloc（dlmalloc 变体）、低 2 GiB mmap 约束与 GC64 内存治理](./14-lj-alloc-mmap-memory-arena.md)
