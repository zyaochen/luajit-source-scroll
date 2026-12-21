# LJT-21｜OpenResty 生产运行时与线上诊断｜openresty/luajit2 增强分支与云原生网关（Kong/APISIX）热路径实践

> `lua-resty-core` 用 FFI 补齐了 `ngx.*` 的 JIT 录制短板，但面对万级动态路由、百余插件与数万并发协程的云原生网关，上游 LuaJIT 2.1 的保守配额（1,000 条 Trace、2 MiB 机器码、60 Upvalue）与缺失协程扩展槽/线程重置原语的现实，仍会诱发 MCode 反复刷新与每请求建表。`openresty/luajit2` 在持续同步上游的同时补齐四项 `table.*` 扩展、`thread.exdata` / `exdata2`、`lua_resetthread` 与 4 至 20 倍配额扩容；Kong 与 APISIX 在其上叠加 `tablepool`、C/Rust FFI 路由与 L1 `resty.lrucache` 无锁读，并划清「LuaJIT 胶水 + 原生热内核」与「多线程 Rust 重构」的真实工程边界。

## 导读 · 先给结论

[LJT-20](./20-openresty-lua-resty-core-ffi.md) 拆解了 `lua-resty-core` 如何借 182 个裸 FFI ABI、PCRE2 JIT 与零拷贝缓冲将单次 Nginx 交互焊回原生机器码。决定大型 API 网关单机上限与尾延迟的还有两层约束：虚拟机分支本身的配额与宿主嵌入接口，以及网关热路径的路由结构、对象池、热加载与多 Worker 隔离代价。对照上游 `LuaJIT/LuaJIT`（`b82d612fe6`）、`openresty/luajit2`（`v2.1-20261117`）、`lua-nginx-module`（`v0.10.31`）与 Kong/APISIX/Pingora 一手源码及 `calc/21.py`，核心结论如下：

- **`openresty/luajit2` 面向大型网关扩容核心阈值**：`maxtrace` 扩至 8,000（8 倍）、`maxrecord` 扩至 16,000（4 倍）、`maxmcode` 扩至 40,960 KiB（20 倍）、`LJ_MAX_UPVAL` 扩至 120（2 倍）、循环展开 IR 差值扩至 100（4.17 倍），默认启用 `-g` 并保留 `saved_jit_base` 与 `jit.prngstate`；SSE4.2 CRC32 字符串哈希在 CVE-2024-39702 后已于 `lj_str_hash.c:303` 用 `if (0)` 关停回归上游抗碰撞策略。
- **`thread.exdata` 与 `lua_resetthread` 消除协程建表税**：GC64 下 `lua_State` 尾部仅增 16 B（96 B → 112 B，偏移 96 存 `r`、104 存 `coctx`），配 1,024 槽协程回收池（496.0 KiB/Worker），稳态跳过每请求 656 B 协程/栈/私有 `_G`/元表分配，并以 `IR_LREF` + `IR_FLOAD` + `IR_CNEWI` 编译为单条加载指令。
- **`table.*` 专属扩展自带编译器契约**：上游 2.1 已含 `table.new`/`clear`，分支独占 `clone`/`isarray`/`nkeys`/`isempty` 并均可 JIT；`isarray`/`isempty` 发布尔 Guard（多态会 Side Exit），无 Guard 的 `nkeys`/`clone` 靠 `lj_opt_mem.c:379-381` DSE 屏障防 `IR_HSTORE` 被误删（`#147` / PR `#148`）。
- **网关热路径由对象池、FFI 路由与 L1 无锁读组成**：`tablepool` 以 200 槽复用 + `table.clear` 压平分配率（50,000 req/s 均表省 68.66 MiB/s），借 20,000 次归还冲刷防 96.06 KiB 异常表毒化（200 槽最坏 18.76 MiB）；路由演进至 APISIX C `rax.c` FFI 与 Kong Rust `atc-router` 增量引擎（重载 P99 从 1.5 s 压至 0.1 s，快 15 倍）。
- **混合下沉与原生重构各有前提**：16 Worker 80,000 req/s 示意算例中，优化后单请求分配从 3,600 B 降至 120 B（30 倍）、CPU 从 125.00 us 降至 31.10 us（4.02 倍）；但 64 核下 85 MiB/Worker 副本达 5.31 GiB、连接池达 40,960 槽且不可跨进程借用，驱动 Cloudflare 以 Rust 多线程 Pingora 降低约 70% CPU 与 67% 内存。

![OpenResty 分支增强与网关热路径演进路线](assets/21-openresty-luajit2-extensions-kong-apisix/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | `openresty/luajit2` 配额、`table.*`、`exdata`、`resetthread` 与哈希差异 | `lj_jit.h`、`lib_table.c`、`lj_ffrecord.c`、`lj_obj.h`、`lj_api.c` | `fig-02`、`fig-03` |
| 第 2 章 | `tablepool` 防毒化、三代路由引擎（Lua / C `rax` / Rust `atc`）与红线 | `tablepool.lua`、`radixtree.lua`、`cdefs.lua`、`atc.lua` | `fig-04`、`fig-05` |
| 第 3 章 | L1 `lrucache` + L2 `shdict` 无锁读、原子换根与多 Worker 拓扑代价 | `kong/cache/init.lua`、`apisix/core/lrucache.lua`、`radixtree_uri.lua` | `fig-06`、`fig-07` |
| 第 4 章 | LuaJIT 边界、FFI 下沉与 Rust Pingora 原生重构量化取舍 | Cloudflare Pingora、Kong `atc-router`、OpenResty 治理 | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 16 Worker 网关改造示意算例 | `luajit2#147/#148`、`radixtree#136/#160`、`apisix#7042`、`calc/21.py` | `fig-09` |
| 第 6 章 | 12 条分支增强、对象池、FFI 路由与多 Worker 治理 Runbook | 运行时核验、DSE/Yield 审计、缓存键规范 | 12 条检查项 |

---

## 1. `openresty/luajit2` 与上游 `LuaJIT/LuaJIT` 分叉图谱：面向网关的虚拟机补丁

`openresty/luajit2` 的 `README.md` 将其定位为持续同步上游 `v2.1` 的官方维护分支而非独立分叉 [[1]](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)。对照 `LuaJIT` `b82d612fe6` 与 `openresty/luajit2` `v2.1-20261117` 的 `src/` 差异，网关生产改动集中在五处：JIT 配额与诊断、`table.*` 扩展、`exdata` 槽、`lua_resetthread` 与字符串哈希。

![openresty/luajit2 与上游 LuaJIT 关键差异对照](assets/21-openresty-luajit2-extensions-kong-apisix/fig-02.svg)

### 1.1 JIT 默认配额扩容、120 个 Upvalue 与调试符号

上游 `src/lj_jit.h:109-128` 保留了面向嵌入式与通用脚本的保守配额 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)：`maxtrace = 1000`、`maxrecord = 4000`、`maxmcode = 2048` KiB（2 MiB）、`minstitch = 0`。大型网关承载数百个插件与数千条函数调用链，跑满配额便触发 `lj_trace_flushall` 清空机器码区并引发 QPS 锯齿抖动（[LJT-12](./12-nyis-trace-aborts-jit-tuning.md)）。`openresty/luajit2` 在 `src/lj_jit.h:109-129` [[9]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)、`src/lj_record.c:650` 与 `src/lj_def.h:69` [[12]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_def.h) 放宽了六项核心阈值：

| 参数 / 宏 | 上游 LuaJIT 2.1 | `openresty/luajit2` | 倍率 | 源码落点与生产意义 |
|---|---|---|---|---|
| `maxtrace` | 1,000 | 8,000 | 8.00x | `lj_jit.h:110`，容纳多插件、多路由分支的 Trace 树 |
| `maxrecord` | 4,000 | 16,000 | 4.00x | `lj_jit.h:111`，降低深层插件内联触发 `TRACEOV` 概率 |
| `minstitch` | 0 | 3 | — | `lj_jit.h:115`，阻止 0–2 条 IR 的碎片轨迹强行 Stitch |
| `maxmcode` | 2,048 KiB（2 MiB） | 40,960 KiB（40 MiB） | 20.00x | `lj_jit.h:129`，配合 64 KiB `sizemcode` 避免反复清空 |
| `LJ_MAX_UPVAL` | 60 | 120 | 2.00x | `lj_def.h:69`，支撑模块顶部局部缓存大量 `require` 引用 |
| 循环展开 IR 差值 | 24 | 100 | 4.17x | `lj_record.c:650`，减少中等循环体触发 `LUNROLL` 中止 |

`LJ_MAX_UPVAL` 翻倍至 120 直接服务于热路径顶层局部化缓存规范。Kong 的 `kong/router/traditional.lua` 与 APISIX 的 `lib/resty/radixtree.lua` 顶部均缓存了数十个函数与模块引用以规避 `_G` 查表；上游 60 个上限常迫使开发者把单文件拆成多层 `do ... end` 嵌套，而 `GCproto.sizeuv` 为 `uint8_t`（上限 255），扩至 120 不改变字节码格式。

分支同时补齐四项诊断与测试原语：默认在 `src/Makefile:58` 开启 `CCDEBUG= -g` 供 SystemTap / OpenResty XRay / eBPF 解析 `global_State` 与 `GCtrace`（[LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)）；在 `src/lj_obj.h:665` 增加 `MRef saved_jit_base` [[6]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h) 并于 `lj_err.c:790` 抛错清零前转存，保障异常栈回溯；在 `jit_State` 拆分独立 `PRNGState prng`（`lj_jit.h:521`）并经 `lib_jit.c:151-209` 暴露 `jit.prngstate([state])` 读写 8×32 位状态数组 [[10]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_jit.c)，让 CI 可固定种子复现 JIT 回归；新增 `luajit -bL` 行号反汇编、`luajit -bl` 常量表输出与 `-DLUA_USE_TRACE_LOGS` 内存环形日志。需要留意合并窗口差：以本地 `v2.1-20261117` 对照 11 天后的上游 `b82d612fe6`，上游 `table.foreach()` 黑名单保护（`LuaJIT#1545`）与定长 VLA 下沉修复（`LuaJIT#1547`）尚未合入该 tag，升级基线需同步追踪上游公告。

### 1.2 `table` 扩展族的 C 实现、JIT 录制与 DSE 语义陷阱

上游 LuaJIT 2.1 已内置 `table.new` 与 `table.clear`（[LJT-03](./03-gctab-array-hash-brent.md)）；真正属于 `openresty/luajit2` 独占的是 `src/lib_table.c:172-211` 新增的四项按需加载快函数——`table.clone`、`table.isarray`、`table.nkeys` 与 `table.isempty` [[2]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c)，全部通过 `lj_lib_prereg` 预注册以防污染标准 `table` 全局表。

`src/lj_tab.c:696-776` 直接遍历 `GCtab` 的 `array` 段（`asize`）与 `node` 段（`hmask + 1`），跳过 Lua 迭代协议 [[3]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c)：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_tab.c:696-776 节选 */
GCtab * LJ_FASTCALL lj_tab_clone(lua_State *L, const GCtab *src)
{
  return lj_tab_dup_helper(L, src, 1);  /* 保留子表引用，不按模板表抹 nil */
}
int LJ_FASTCALL lj_tab_isarray(const GCtab *src)
{
  Node *node = noderef(src->node);
  for (ptrdiff_t i = (ptrdiff_t)src->hmask; i >= 0; i--)
    if (!tvisnil(&node[i].val)) {
      cTValue *o = &node[i].key;
      if (LJ_UNLIKELY(tvisint(o))) continue;
      if (LJ_UNLIKELY(tvisnum(o)) && LJ_LIKELY(rint((double)numberVnum(o)) == numberVnum(o))) continue;
      return 0;
    }
  return 1;
}
MSize LJ_FASTCALL lj_tab_nkeys(const GCtab *t)
{
  MSize i, cnt = 0, narr = (MSize)t->asize;
  cTValue *e = tvref(t->array);
  for (i = 0; i < narr; i++) if (LJ_LIKELY(!tvisnil(&e[i]))) cnt++;
  if (t->hmask <= 0) return cnt;
  Node *node = noderef(t->node);
  for (i = 0; i <= (MSize)t->hmask; i++) if (LJ_LIKELY(!tvisnil(&node[i].val))) cnt++;
  return cnt;
}
```

这段实现对应三条工程边界：

1. **`table.isarray` 仅扫哈希段且放行稀疏整数键**：`lj_tab_isarray` 不检查 `array` 段，只校验哈希段内所有非 `nil` 值的键是否为整数（含 `rint((double)n) == n`），空表 `{}` 与稀疏表 `{[1000] = "x"}` 均返回 `true`。JSON 编码器判定密集数组时还需结合 `#t == table.nkeys(t)`。
2. **`table.clone` 与模板表哨兵分道**：2025 年上游曾用表值作为 `BC_TDUP` 模板表的 `nil` 占位哨兵，导致 `table.clone` 误抹子表字段（[LJT-03](./03-gctab-array-hash-brent.md)）；因此 `lj_tab_dup_helper(L, kt, is_tab_clone)` 用 `is_tab_clone == 1` 隔离浅拷贝路径，保留全部子表引用并重定位哈希碰撞链偏移。
3. **JIT 录制分化出带 Guard 与无 Guard 两类契约**：查看 `src/lj_ffrecord.c:1559-1598` [[4]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c)：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_ffrecord.c:1559-1598 节选 */
static void LJ_FASTCALL recff_table_clone(jit_State *J, RecordFFData *rd)
{ J->base[0] = lj_ir_call(J, IRCALL_lj_tab_clone, J->base[0]); UNUSED(rd); }

static void LJ_FASTCALL recff_table_isarray(jit_State *J, RecordFFData *rd)
{
  TRef src = J->base[0];
  if (LJ_LIKELY(tref_istab(src))) {
    TRef trres = lj_ir_call(J, IRCALL_lj_tab_isarray, src);
    int isarr = lj_tab_isarray(tabV(&rd->argv[0]));
    emitir(isarr ? IRTGI(IR_NE) : IRTGI(IR_EQ), trres, lj_ir_kint(J, 0));
    J->base[0] = isarr ? TREF_TRUE : TREF_FALSE;
  }
}

static void LJ_FASTCALL recff_table_nkeys(jit_State *J, RecordFFData *rd)
{ if (LJ_LIKELY(tref_istab(J->base[0]))) J->base[0] = lj_ir_call(J, IRCALL_lj_tab_nkeys, J->base[0]); }
```

`recff_table_isarray` 与 `recff_table_isempty` 为将 C 返回的整型 `0/1` 折叠成 `TREF_TRUE` / `TREF_FALSE`，依据录制实参发射一条带 `IRT_GUARD` 的 `IR_NE` 或 `IR_EQ`；公共工具函数若在同一调用点交替传入空表与非空表，会高频触发该 Guard 的 Side Exit。反之，`table.nkeys`（`IR_CALLL`）与 `table.clone`（`IR_CALLS`）不发 Guard，导致早期死存储消除遍 `lj_opt_dse_ahstore` 误把跨过二者的前序 `IR_HSTORE` 判作冗余并抹成 `NOP`，直至 PR `#148` 在 `src/lj_opt_mem.c:379-381` 显式加入两项拦截条件才封堵该缺陷 [[5]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c)。

### 1.3 `thread.exdata` / `exdata2` 与 `lua_resetthread`：消除协程建表与全局查找

在 `lua-nginx-module` `v0.10.31` 的 `src/ngx_http_lua_util.h:386-426` 与 `src/ngx_http_lua_util.c:404-419` 中，非 `OPENRESTY_LUAJIT` 路径付出了三笔沉重代价 [[14]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h) [[15]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)：每条请求协程在 `ngx_http_lua_new_thread` 都要新建一张私有全局环境表与一张挂 `__index = 主线程 _G` 的元表来存放 `__ngx_req`；每次调用 `ngx_http_lua_get_req(L)` 或 `resty.core.base.get_request()`（`getfenv(0).__ngx_req` [[17]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua)）都要走全局表哈希查找；查找轻线程上下文 `ngx_http_lua_get_co_ctx`（`ngx_http_lua_util.c:3168-3204`）还要对 `ctx->user_co_ctx` 做 $`O(n)`$ 链表扫描。

`openresty/luajit2` 在 `src/lj_obj.h:707-708` 的 `struct lua_State` 尾部追加 `void *exdata` 与 `void *exdata2` [[6]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h)。按 GC64（`LJ_GC64 = 1`、`LJ_FR2 = 1`）精确核算（`calc/21.py`）：上游 `sizeof(lua_State)` 为 96 B，追加偏移 96 B 的 `exdata` 与偏移 104 B 的 `exdata2` 后仅增 16 B 至 112 B。子协程经 `lua_newthread` 出生时自动继承父协程双槽（`lj_state.c:379-380`），宿主经 `lua_setexdata(L, r)` 与 `lua_setexdata2(L, coctx)` 直接绑定，使 `ngx_http_lua_get_req` 与 `ngx_http_lua_get_co_ctx` 均退化为单次 $`O(1)`$ 指针读取。

![lua_State 扩展槽位与 thread.exdata 零查找剖面](assets/21-openresty-luajit2-extensions-kong-apisix/fig-03.svg)

Lua 侧调用 `thread.exdata()`（`src/lib_base.c:687-707` [[7]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_base.c) 与 `src/lj_ffrecord.c:1603-1627` [[4]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c)）的录制路径同样精炼：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_ffrecord.c:1603-1614 */
void LJ_FASTCALL recff_thread_exdata(jit_State *J, RecordFFData *rd)
{
  TRef tr = J->base[0];
  if (!tr) {
    TRef trl = emitir(IRT(IR_LREF, IRT_THREAD), 0, 0);
    TRef trp = emitir(IRT(IR_FLOAD, IRT_PTR), trl, IRFL_THREAD_EXDATA);
    TRef trid = lj_ir_kint(J, CTID_P_VOID);
    J->base[0] = emitir(IRTG(IR_CNEWI, IRT_CDATA), trid, trp);
    return;
  }
  recff_nyiu(J, rd);  /* setter 仅在宿主初始化触发，故意不录制 */
}
```

读取 `exdata()` 仅发射 `IR_LREF` → `IR_FLOAD(IRFL_THREAD_EXDATA)` → `IR_CNEWI(CTID_P_VOID, trp)` 三条 IR；配合 `lj_crecord.c` 参数解箱与 Allocation Sinking（[LJT-10](./10-allocation-sinking-snapshot-exit.md)），临时 `cdata` 被彻底下沉消除，落到原生机器码就是一条直读 `[L + 96]` 的加载指令，且可在循环内被 LICM 外提。

第二块底座是 `lua_resetthread(lua_State *L, lua_State *th)`（`src/lj_api.c:1188-1216`，宏 `HAVE_LUA_RESETTHREAD`）[[8]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_api.c:1188-1216 节选 */
LUA_API void lua_resetthread(lua_State *L, lua_State *th)
{
  th->dummy_ffid = FF_C; th->status = LUA_OK; th->cframe = NULL;
  setmrefr(th->glref, L->glref); setgcrefr(th->env, L->env);
  TValue *st = tvref(th->stack);
  if (st != NULL) {
    lj_state_relimitstack(th);
    TValue *stend = st + th->stacksize;
    st += 1 + LJ_FR2;
    th->base = th->top = st;
    lj_func_closeuv(L, st);  /* 关闭开放 Upvalue 阻断悬挂引用 */
    while (st < stend) setnilV(st++);
  }
  th->exdata = L->exdata; th->exdata2 = L->exdata2;
}
```

配合 `lua-nginx-module` 默认的 `lua_thread_cache_max_entries = 1024`（`ngx_http_lua_module.c:1194`）[[16]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)，`ngx_http_lua_new_thread` / `free_thread` 借双向链表实现 $`O(1)`$ 借还。按 GC64 布局核算：非 OpenResty 旧路径单请求需分配 `lua_State`（96 B）+ 初始 48 槽栈（`40 + 8` 槽 × 8 B = 384 B）+ 私有 `_G` 与元表（2 × 88 B = 176 B）共 656 B（5,000 req/s 造 3.13 MiB/s 垃圾并伴随 `luaL_ref`/`unref`）；而 1,024 槽协程池常规栈仅常驻 496.0 KiB/Worker（与 [LJT-18](./18-openresty-light-threads-cosocket.md) 一致），稳态命中分配 0 B。需留意 `README.md:279-280` 边界：重置只清槽不缩深栈 [[1]](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)，偶发深递归撑大的栈每次归还都会遍历清零直至 GC 触发 `lj_state_shrinkstack`。启动期 `ngx_http_lua_module.c:998-1026` 会强检 `OPENRESTY_LUAJIT`、`HAVE_LUA_RESETTHREAD` 与 `HAVE_LUA_EXDATA2`，误链上游 `libluajit.so` 即输出 `ALERT` 告警 [[16]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)。

### 1.4 字符串哈希的 SSE4.2 试探与回归上游抗碰撞策略

`openresty/luajit2` 早期在 `src/lj_init.c` 注册 `__attribute__((constructor))` 构造器 `lj_init_cpuflags`，借 `lj_vm_cpuid` 探测 `JIT_F_SSE4_2` 后调用 `str_hash_init_sse42()`，将 `lj_str.c` 的函数指针 `hash_sparse` / `hash_dense` 换为 `lj_str_hash.c` 的硬件 `_mm_crc32_u64` / `_mm_crc32_u32` 实现。但 CRC32 属线性校验而非抗碰撞强混合哈希，公网网关面临不可信头部与查询参数输入时，在 2019 年（`luajit2#60`）与 2024 年（Kong 披露的 CVE-2024-39702，见 [LJT-02](./02-gcstr-interning-hash-buffer.md)）先后暴露 HashDoS 退化风险。

本地 `v2.1-20261117` 的 `src/lj_str_hash.c:301-310` 记录了 2024-06-26（commit `dc397b66e6`）的务实收口 [[11]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c)：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_str_hash.c:301-310 */
void str_hash_init_sse42(void)
{
  if (0) { hash_sparse = hash_sparse_sse42;
#if LUAJIT_SECURITY_STRHASH
           hash_dense = hash_dense_sse42;
#endif
           str_hash_init_random(); }
}
```

以 `if (0)` 关停硬件 CRC32 后，运行时直接回归上游 `lj_str.c` 的带密钥稀疏 ARX `hash_sparse_def` 与碰撞升级稠密哈希 `hash_dense_def`。尽管 `README.md` 仍残存旧版 SSE4.2 段落，实际产物已完全切回抗碰撞路径，审计运行时行为以生效 C 源码为准。

---

## 2. 云原生网关热路径核心构件：对象池与 FFI 路由引擎

补齐虚拟机底座后，Kong 与 APISIX 在热路径集中攻克高频临时表 GC 与万级路由匹配两大热点。

### 2.1 `tablepool` 对象池：`table.clear` 压平分配率与两万次防毒化冲刷

LuaJIT 的 `table.clear(t)`（`lj_tab_clear`）只将 `array` 与 `node` 槽位置 `nil` 并清元方法缓存，完整保留已分配的底层数组与哈希内存块（[LJT-03](./03-gctab-array-hash-brent.md)）。`openresty/lua-tablepool`（`lib/tablepool.lua` 全文件 77 行）借此压平 GC 分配率，同时用定期全池冲刷化解内存毒化（Pool Poisoning）[[18]](https://github.com/openresty/lua-tablepool/blob/master/lib/tablepool.lua)：

```lua
-- openresty/lua-tablepool lib/tablepool.lua 核心逻辑节选
local newtab, cleartab, setmetatable = require "table.new", require "table.clear", setmetatable
local max_pool_size, pools = 200, newtab(0, 4)
function _M.fetch(tag, narr, nrec)
    local pool = pools[tag]
    if not pool then pool = newtab(4, 1); pools[tag] = pool; pool.c = 0; pool[0] = 0
    elseif pool[0] > 0 then
        local len = pool[0]; local obj = pool[len]
        pool[len] = nil; pool[0] = len - 1; return obj
    end
    return newtab(narr, nrec)
end
function _M.release(tag, obj, noclear)
    ...
    local cnt = pool.c + 1
    if cnt >= 20000 then pool = newtab(4, 1); pools[tag] = pool; pool.c = 0; pool[0] = 0; return end
    pool.c = cnt; local len = pool[0] + 1
    if len > max_pool_size then return end
    if not noclear then setmetatable(obj, nil); cleartab(obj) end
    pool[len] = obj; pool[0] = len
end
```

这段精炼代码有四处生产设计：以 `pool[0]` 显式维护栈深（将 `fetch`/`release` 编成 `IR_ALOAD` / `IR_ASTORE`，避开 `#t` 退化为 `lj_tab_len` 二分）；归还前先 `setmetatable(obj, nil)` 再 `table.clear(obj)`，阻断跨请求元表泄漏；以 `max_pool_size = 200` 封顶突发积压；以及最关键的 `pool.c >= 20000` 整池冲刷防毒化。按 `calc/21.py` 核算：每请求借用 5 张均表（4 数组 + 8 哈希槽 = 288 B，单请求 1,440 B）在 50,000 req/s 下若不池化持续分配 68.66 MiB/s；但若畸形请求把单表撑大至 4,096 哈希槽（98,368 B，96.06 KiB），`table.clear` 不缩容，200 槽全毒化可达 18.76 MiB。每 20,000 次归还（单 Worker 5,000 req/s 约 4.0 s）丢弃旧池重建空池（源码以 `newtab(4, 1)` 原地换新），用极低均摊成本封顶异常大表驻留时间。

![tablepool 借还复用与两万次防毒化冲刷状态机](assets/21-openresty-luajit2-extensions-kong-apisix/fig-04.svg)

Kong（`kong/pdk/tracing.lua` 的 `KONG_SPAN` 池）与 APISIX（`apisix/core.lua`、`lua-resty-radixtree`）均深度复用该模式，使用时需守住两条底线：不将借出表逃逸至 `ngx.timer` 等异步回调（防跨请求 Use-After-Release），不把同一对象重复 `release` 两次（防双指针并发写穿）。

### 2.2 路由匹配三代演进：纯 Lua 表、C Radix Tree（APISIX）与 Rust ATC（Kong）

API 网关入口第一跳需在微秒级从数千至数万条规则中按优先级匹配目标路由，过去十年清晰经历了三代架构演进。

![三种网关路由引擎架构与热路径成本横向对照](assets/21-openresty-luajit2-extensions-kong-apisix/fig-05.svg)

第一代为纯 Lua 表索引叠加线性候选扫描（Kong 2.x `kong/router/traditional.lua`）。先按 Host 与静态前缀分桶，再逐条比对方法、头部与加挂 `(*LIMIT_MATCH=10000)` 前缀的 `ngx.re.find` 正则，外层配 `resty.lrucache` 缓存热点路径。规则数百条且路径稳定时足够轻快；但在万级规则、高基数 URL（如 `/orders/<uuid>/items`）穿透 LRU 时，$`O(N)`$ 扫描与变更期整树全量重建会推高尾延迟——Kong 3.0 实测旧版路由配置重载 P99 高达 1.5 s [[29]](https://konghq.com/blog/product-releases/kong-gateway-3-0)。

第二代为 C 压缩前缀树经 FFI 下沉（Apache APISIX `api7/lua-resty-radixtree`），复用 Redis `src/rax.c` 编译成 `librestyradixtree.so`，在 `lib/resty/radixtree.lua` 声明 `radix_tree_new` / `insert` / `remove` / `search` / `prev` / `up` / `stop` 与 `memcmp` 裸符号 [[19]](https://github.com/api7/lua-resty-radixtree/blob/master/lib/resty/radixtree.lua)。路径查找收敛至长度 $`O(K)`$，HTTP 方法集用 `bit.lshift` 压成位图经 `bit.band` 判定，后缀比对直调 `C.memcmp` 免去 `string.sub` 临时串，并配合 `table.clone`、`tablepool` 与 `resty.lrucache`。但把有状态 C 迭代器 `raxIterator` 挂在共享路由实例上，遇可 `yield` 协程易引发跨请求串台 [[27]](https://github.com/api7/lua-resty-radixtree/pull/160)。

第三代为 Rust 表达式引擎经 `cbindgen` FFI 下沉与增量更新（Kong 3.x `Kong/atc-router`）。Kong 3.0 起以 Rust 编写 `libatc_router.so` / `.dylib`，用 `cbindgen -l c` 生成 `lib/resty/router/cdefs.lua` [[20]](https://github.com/Kong/atc-router/blob/main/lib/resty/router/cdefs.lua)：

```c
/* Kong/atc-router lib/resty/router/cdefs.lua 节选 */
bool router_add_matcher(struct Router *router, uintptr_t priority, const int8_t *uuid,
                        const int8_t *atc, uint8_t *errbuf, uintptr_t *errbuf_len);
bool router_remove_matcher(struct Router *router, uintptr_t priority, const int8_t *uuid);
bool router_enable_prefilter(struct Router *router, const uint8_t *field, uint8_t *errbuf, uintptr_t *errbuf_len);
bool router_execute(const struct Router *router, struct Context *context);
bool context_add_value(struct Context *context, const int8_t *field, const struct CValue *value, uint8_t *errbuf, uintptr_t *errbuf_len);
void context_reset(struct Context *context);
```

Lua 绑定层 `router.lua` 复用 `resty.core.base` 4,096 B `get_string_buf` 接收 Rust 错误串，仅按 `router_get_fields` 填充当前路由实际引用的字段到复用 `Context`，并借 `router_enable_prefilter` 按 `http.path` 预剪枝。`router.lua:24-39` 还将 `ffi.gc` 终结器包成捕获 `clib` 的 Lua 闭包而非直传 `clib.router_free`，防止测试或热重载卸载环境时 `clib` 先于 `router` 被 GC 回收导致 `dlclose` 空页崩溃。

### 2.3 路由与插件链热路径编码红线：为何拒绝 `pairs()`、高频 `cjson` 与缺 `jo` 正则

插件编排链里的四类高频反模式会迅速拖垮单 Worker 吞吐：

1. **热路径滥用 `pairs()` / `next()`**：现代 LuaJIT 2.1 对纯表 `pairs()` 已借 `BC_ITERN` 支持 JIT（[LJT-12](./12-nyis-trace-aborts-jit-tuning.md)），但循环体反复中止会被 `blacklist_pc()` 退化为解释态 `BC_ITERC`，且遍历步数随哈希槽容量 `hmask + 1`（含空洞）增长。网关在加载期将插件与规则展平为密集数组，热路径只跑 `for i = 1, n do`。
2. **每请求反复 `cjson.decode` / `encode`**：`lua-cjson` 属传统 `lua_CFunction`（`BC_FUNCC`），既撕裂热 Trace（[LJT-20](./20-openresty-lua-resty-core-ffi.md)），又在堆上递归建 `GCtab` / `GCstr` 树。静态策略应在加载或 L1 填充期一次解码，跨 Worker 序列化改用可 JIT 的 `string.buffer.encode` / `decode`（`kong/cache/init.lua:2` [[22]](https://github.com/Kong/kong/blob/master/kong/cache/init.lua)）。
3. **循环 `..` 拼接与高频 `table.concat`**：循环 `..` 造 $`O(N^2)`$ 拷贝与短命驻留串（[LJT-02](./02-gcstr-interning-hash-buffer.md)）；热路径拼键复用 `tablepool` 或 `string.buffer`，响应体走 `ngx.print(chunks)`。
4. **`ngx.re` 遗漏 `jo` 与缺回溯上限**：缺 `o` 逐请求建 512 B 池重编（慢 150 倍），缺 `j` 放弃 PCRE2 JIT；不可信规则配 `lua_regex_match_limit` 或 `(*LIMIT_MATCH=...)` 防回溯锁死事件循环（[LJT-20](./20-openresty-lua-resty-core-ffi.md)）。

---

## 3. 配置热加载、两级缓存与无锁读架构

云原生网关须在每秒数万请求下实时消化配置变更，目标是将 99% 以上读请求留在 Worker 私有内存内零锁零反序列化完成。

### 3.1 L1 `resty.lrucache` + L2 `shdict` 协同：Kong `mlcache` 与 APISIX `core.lrucache`

[LJT-19](./19-openresty-shdict-lrucache-locks.md) 剖析了 `ngx.shared.DICT` 的红黑树、slab 与自旋锁争用。Kong 与 APISIX 均采用「L1 Worker 私有 `resty.lrucache` + L2 `shdict` + `resty.lock`」分层：

- **Kong `kong/cache/init.lua`（`resty.mlcache`）**：按单条 1,024 B、单 Worker 500 MiB 预算设 `LRU_SIZE = 5e5`（500,000 条精确折合 488.28 MiB，`calc/21.py`）[[22]](https://github.com/Kong/kong/blob/master/kong/cache/init.lua)；独立 `shm_name .. "_miss"` 词典隔离负向缓存；L2 序列化采用 `string.buffer.encode`，借 `worker_events` 与 `cluster_events` 广播精准失效各 Worker 本地 L1。
- **Apache APISIX `apisix/core/lrucache.lua`（版本戳 + 异步陈旧兜底）**：每次读取比对 `obj.ver == version` 自动感知配置推进 [[23]](https://github.com/apache/apisix/blob/master/apisix/core/lrucache.lua)；条目过期且开启 `refresh_stale` 时立刻返回 `stale_obj` 零等待，后台定时器加 `lrucache-lock` 上的 `resty.lock` 异步刷新；源码第 57–74 行将 `stale_obj_pool`、`refreshing_pool` 等 6 张全局登记表设为弱键表（`__mode = "k"`）防旧 `lru_obj` 泄漏（全局默认 1,024 槽 / 3,600 s，插件 8 槽 / 300 s）。

![L1 lrucache 无锁读与路由版本热切换时序](assets/21-openresty-luajit2-extensions-kong-apisix/fig-06.svg)

### 3.2 单线程 Worker 内的无锁原子换根与增量重构

单线程协作式事件循环附带一项天然红利：只要两行 Lua 语句之间不发生 `yield`，它们对本 Worker 内所有并发协程就是天然原子的。APISIX 的 `apisix/http/router/radixtree_uri.lua` 利用这一特性在模块顶部维护 `uri_router` 与 `cached_router_version`：稳态请求只做两次整型比较便直调 C 路由树；版本递增时，首条请求在旁路重建新树，再用一条赋值语句原子替换 `uri_router`，旧树由 `ffi.gc` 回收。

但万级路由下频繁全量重建会制造单 Worker CPU 尖峰。Kong 3.x 在 `kong/router/atc.lua` 落地了增量重构与协作让出（Cooperative Yield）[[21]](https://github.com/Kong/kong/blob/master/kong/router/atc.lua)：

```lua
-- Kong/kong kong/router/atc.lua:206-278 节选
local function new_from_previous(routes, get_exp_and_priority, old_router)
  if old_router.rebuilding then return nil, "concurrent incremental router rebuild" end
  old_router.rebuilding = true
  for _, r in ipairs(routes) do
    local old_route = old_routes[route_id]; route.seen = true
    if not old_route then add_atc_matcher(inst, route, route_id, get_exp_and_priority, false)
    elseif route_updated_at >= updated_at or route_updated_at ~= old_route.updated_at then
      add_atc_matcher(inst, route, route_id, get_exp_and_priority, true)
    end
    yield(true, phase)  -- 周期让出 CPU，防大循环饿死同 Worker 在途请求
  end
  for id, r in pairs(old_routes) do
    if r.seen then r.seen = nil else assert(inst:remove_matcher(id)) end
  end
end
```

这套设计按 `route.updated_at` 与 `seen` 标记仅增量增删变更规则，使万级路由变更 P99 从 1.5 s 压至 0.1 s（15.0 倍改善）[[29]](https://konghq.com/blog/product-releases/kong-gateway-3-0)；循环内调用 `yield(true, phase)` 定期交还 `epoll` 循环，入口以 `old_router.rebuilding` 守卫阻断让出窗口期的并发重入破坏。

### 3.3 多 Worker 隔离拓扑的隐藏代价：缓存复制、连接池碎片与上游同步风暴

单线程无锁读的代价体现在 32–64 核大机上的多进程副本放大。LuaJIT VM 非线程安全，每个 Worker 独享完整堆、L1 `lrucache`、路由树与 Cosocket 上游保活连接池，进程间仅经 `shdict` 锁与事件总线通信。

![多 Worker 进程内存隔离与跨进程共享总线拓扑](assets/21-openresty-luajit2-extensions-kong-apisix/fig-07.svg)

按 `calc/21.py` 核算多核扩容成本（设单 Worker 私有 L1 与路由树占 85 MiB，10 个上游后端每 Worker 设 64 条最大空闲连接）：

| Worker 进程数 | L1 + 路由树总 RSS 占用 | 最大空闲上游连接池总槽位 | 同步与复用特征 |
|---|---|---|---|
| 8 Worker | 0.66 GiB | 5,120 槽 | 轻量，事件广播与重建尖峰温和 |
| 16 Worker | 1.33 GiB | 10,240 槽 | 中型网关常规甜点区 |
| 32 Worker | 2.66 GiB | 20,480 槽 | 大配置变更时 32 进程同步重建触发 CPU 尖峰 |
| 64 Worker | 5.31 GiB | 40,960 槽 | 低频后端连接池高度碎片化，复用率明显下滑 |

同一份几十 MiB 的业务数据在 64 核进程组里会被复制 64 份，配置更新时 64 个 Worker 同步触发重建惊群；更突出的是连接池碎片化——Worker 0 握有某上游的热 TLS 连接，但经 `SO_REUSEPORT` 派发到 Worker 17 的新请求无法跨进程借用，被迫重走 TCP + TLS 握手。这也是许多生产集群在 64 核宿主机上宁可拆分为多个 8–16 核独立网关容器的物理原因。

---

## 4. LuaJIT 生态的现实边界与混合演进：胶水层与原生内核的分工

评估 OpenResty / LuaJIT 的工程去留需要剥离语言情绪，只看定量边界。

### 4.1 哪些负载留在 LuaJIT 依然极具性价比，哪些负载适合下沉

LuaJIT 2.1 + OpenResty 的稳固优势区集中在三类负载：声明式插件编排（鉴权、灰度、头改写、限流计费）、免编译重启的动态策略与脚本热更，以及 Nginx 成熟的协议栈。其四个结构性天花板同样客观：多进程连接池与共享内存碎片；非移动式增量 GC 与 C↔Lua 串拷贝税（读每个 HTTP 头都要拷入 LuaJIT 堆驻留 `GCstr` 再由 GC 回收 [[30]](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)，参见 [LJT-13](./13-incremental-tricolor-gc-barriers.md)）；Trace JIT 悬崖（单处 `BC_FNEW` 曾致 Kong 3.6 跌约 10% RPS，见 [LJT-12](./12-nyis-trace-aborts-jit-tuning.md)）；以及密码学、压缩、复杂表达式与二进制解析等重 CPU 内核不及 C/Rust。

### 4.2 混合演进（Kong `atc-router`）与原生重构（Cloudflare Pingora）的量化对照

业界针对上述天花板形成了两条均经大规模验证的演进路线：

- **路线 A：混合演进——「LuaJIT 胶水 + C/Rust FFI 热内核」**。APISIX（`lua-resty-radixtree`）与 Kong 3.x（`Kong/atc-router`）保留存量插件与运维基建，只将路由、IP CIDR、TLS 解析等热点下沉为 C/Rust 共享库（Kong 仅换路由器即将万级重载 P99 从 1.5 s 压至 0.1 s [[29]](https://konghq.com/blog/product-releases/kong-gateway-3-0)）。但跨 FFI 打包 `CValue` 仍有封箱税，且原生微优化也会回归：`atc-router` `v1.7.0`（2024-11）合入 PR `#246` 将嵌套 `Box` 改为线性 `CirProgram`，集成进 Kong 后却出现性能回归，Kong 先经 `Kong/kong#13950` 回滚，待 `atc-router` PR `#284` 撤回发 `v1.7.1` 才重入。
- **路线 B：多线程原生重构——Cloudflare Pingora**。面对日均超 1 trillion 请求的边缘网络，Cloudflare 以 Rust + Tokio 重写核心代理 Pingora（2024 年开源），按 2022 年同等生产流量实测 [[30]](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)：

| 对比维度 | 原 Nginx / OpenResty 架构 | Rust 多线程 Pingora | 根因归属 |
|---|---|---|---|
| 生产 CPU 消耗 | 基准（100%） | 下降约 70% | 消除 C↔Lua 串拷贝与 GC，多线程工作窃取均衡多核 |
| 生产内存消耗 | 基准（100%） | 下降约 67% | 进程内多线程共享内存，消除 N 份 Worker 状态复制 |
| 中位 / P95 TTFB | 基准 | 分别降低 5 ms / 80 ms | 全局共享连接池削减新建连接与 TLS 握手 |
| 典型大客户源站连接复用率 | 87.1% | 99.92%（新建连接降约 160 倍） | 跨核线程共享温连接（`calc/21.py` 验算 161.25 倍），全网日省 434 年握手耗时 |

这份数据建立在明确前提之上：Pingora 是编译型 Rust 网络库框架而非可脚本热更的即用服务器，且 80 ms P95 收益高度依赖 Cloudflare 跨海量源站的全局连接池碎片场景。对后端源站仅十余个、强依赖 OpenResty 插件生态的常规企业网关，盲目重写往往得不偿失。

![云原生网关热路径选型：胶水、FFI 下沉与原生重构](assets/21-openresty-luajit2-extensions-kong-apisix/fig-08.svg)

### 4.3 OpenResty 存量网关的渐进治理路线

存量网关按收益风险比可分四步治理：第一步对齐底座（`openresty/luajit2` + GC64 + 1,024 槽协程池 + 扩容 `maxtrace`/`maxmcode`）；第二步清分配率与 JIT 覆盖（清理 `BC_FUNCC`/`BC_FNEW`/缺 `jo` 正则，热点表入 `tablepool`）；第三步仅当火焰图实证单一模块占 Worker CPU 25% 以上时抽为 C/Rust FFI 库并守跨 `yield` 隔离；第四步仅当多进程连接池碎片、数十 GiB 副本缓存或 GC 尾延迟成为可量化主因且具备 Rust 团队时再规划向多线程原生代理迁移。

---

## 5. 典型故障与公开事故：扩展优化漏洞、FFI 跨协程串台与缓存键泄漏

### 5.1 【公开事故】OpenResty `luajit2`（`#147` / PR `#148`，2022）：`table.nkeys` 与 `table.clone` 缺 DSE 屏障致 `IR_HSTORE` 被静默消除

2022 年 2 月，社区贡献者 `XmiliaH` 在 `openresty/luajit2#147` 报告热循环先将哈希键置 `nil`、再调 `table.nkeys(t)` / `table.clone(t)`、随即覆写同键时，解释器输出 `0 nil`，JIT 却错得 `1 99999` [[24]](https://github.com/openresty/luajit2/issues/147)：

```lua
local clone, nkeys = require "table.clone", require "table.nkeys"
local c, n; local t = { idx = 0 }
for i = 1, 100000 do
    t.idx = nil; n = nkeys(t); c = clone(t); t.idx = i
end
print(n, c.idx)  -- 解释器: 0 nil；修复前 JIT: 1 99999
```

- **根因链路**：`src/lj_opt_mem.c:352-394` 的死存储消除 `lj_opt_dse_ahstore` 在两次同键 `IR_HSTORE` 间倒扫 IR，见无 `IRT_GUARD` 与 `IR_ALEN` 便将前序 `t.idx = nil` 抹为 `NOP`。`nkeys`（`IR_CALLL`）与 `clone`（`IR_CALLS`）不发 Guard 又未入屏障判断，致前序删键在录制第 57 轮后被静默消除。
- **修复与启示**：2022 年 3 月 PR `#148`（`8cbb55b969`）在 `lj_opt_mem.c:379-381` 追加 `IRCALL_lj_tab_nkeys` / `clone` 拦截条件 [[25]](https://github.com/openresty/luajit2/pull/148) [[5]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c)。下游分支新增观测堆状态且无 Guard 的 `IRCALL` 均需同步核对别名分析、加载转发与 DSE。

### 5.2 【公开事故】Apache APISIX / `lua-resty-radixtree`（`#119` / PR `#136` 与 PR `#160`，2022–2026）：C 路由树未命中退化至 286 QPS 与共享迭代器跨协程串台

APISIX 底层 C FFI 路由库 `api7/lua-resty-radixtree` 先后暴露了两起极具代表性的边界事故：

- **性能退化事故（`#119` / PR `#136`，2022–2024）**：路径未精确命中时旧实现调 `radix_tree_prev()`（底层 `raxPrev`），按字典序扫描全部小于当前路径的节点，复杂度从树高 $`O(K)`$ 退化至全树 $`O(N)`$。2024 年 1 月 PR `#136` 在 100,000 条路由下实测：旧版执行 1,000 次未命中耗时 3.49 s（仅 286 QPS）；改用沿父节点直跳的 `radix_tree_up()` 后，同等 100,000 条路由匹配达 999,834 QPS（`calc/21.py` 核算速率差逾 3,496 倍），1,000 次未命中耗时低于毫秒计时粒度 [[26]](https://github.com/api7/lua-resty-radixtree/pull/136)。
- **跨协程串台事故（PR `#160`，2026 年 12 月）**：为省去按次建迭代器开销，每个 `radixtree` 实例缓存了共享 `rax` 迭代器 `self.tree_it` 与参数表 `self.args` [[27]](https://github.com/api7/lua-resty-radixtree/pull/160)。但当 `opts.vars` 传入惰性 `ngx.var` 包装表（触发读体 `yield`）或 `filter_fun` 调用 Cosocket 让出后，同 Worker 并发请求 B 立即复用同一实例覆写了 `self.tree_it` 与 `self.args`。请求 A 恢复执行时，游标错位致其跳过更精确的前缀路由错配到宽泛路由，且 `filter_fun` 收到请求 B 的分发参数。

![FFI 共享迭代器跨协程串台与 DSE 误删存储故障时序](assets/21-openresty-luajit2-extensions-kong-apisix/fig-09.svg)

PR `#160`（v2.9.3）改为先在无 `yield` 的紧凑循环里走完 `self.tree_it` 收集全部候选索引，再求值 `vars` 与 `filter_fun`，并按次构造分发参数表。凡挂在 Worker 单例或模块 `upvalue` 上的可变 C 状态，在其持有区间内只要可能触及用户回调或惰性元表，均应在让出前完成快照收集或改为调用私有。

### 5.3 【公开事故】Apache APISIX（`#7042`，2022）：`resty.lrucache` 以动态对象地址作键滞留 12.20 MiB 一致性哈希表致 Worker 涨至 1.2 GiB

2022 年 5 月，Apache APISIX 2.13.1 生产用户上报上游更新导致单 Worker 内存持续涨至约 1.2 GiB，并用 OpenResty XRay 捕获了堆分布 [[28]](https://github.com/apache/apisix/issues/7042)：

- **现象与复算**：采用 `chash` 且节点权重和 10,000 时，`resty.chash` 每单位权重建 160 个虚拟点，单环含 $`10{,}000 \times 160 = 1{,}600{,}000`$ 个 8 B 点结构，净占 12,800,000 B（约 12.21 MiB，工单原文记 12.20 MB，`calc/21.py`）。
- **根因链路**：2.x 为适配服务发现将 `lrucache` 键从稳定的 `upstream.id` 改为上游 Lua 表的运行时内存地址。每次 Admin API 修改上游均生成新表地址，旧 12.21 MiB 环被钉在未满额 LRU 队列中——100 次更新即滞留 1,220.70 MiB（1.19 GiB）死内存直至触及槽数上限。
- **修复与启示**：社区在 `lua-resty-balancer` 引入权重 GCD 压缩并探索 Maglev / AnchorHash；根源在于 `resty.lrucache` 按「条目个数」而非「字节大小」限额，将 10+ MiB 重型对象叠加漂移地址键入通用 LRU 极易引发 GiB 级泄漏。

### 5.4 【示意】16 Worker 云原生 API 网关热路径改造前后的量化复盘算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/21.py` 确定性复算），不指代任何真实公司。

设某 16 核网关跑 16 个 OpenResty Worker，承接 80,000 req/s（单 Worker 5,000 req/s）、2,000 条动态路由与 6 个高频插件。基线态误链上游 LuaJIT 2.1（缺 `exdata`/`lua_resetthread`），未用 `tablepool`，路由做纯 Lua 线性扫，插件链含 `pairs()`、每请求 `cjson.decode` 与无 `jo` 正则；目标态切至 `openresty/luajit2` + 1,024 槽协程池、5 张每请求临时表入 `tablepool`（99% 命中）、换装 FFI Radix/ATC 路由配 L1 `lrucache`（99.5% 命中）、插件链展平为数组并配 `jo` 正则。

| 指标维度 | 改造前（基线态） | 改造后（目标态） | 变化倍率 / 机制来源 |
|---|---|---|---|
| 单请求协程创建分配 | 656 B | 0 B | 省 `lua_State` 96 B + 48 槽栈 384 B + 私有 `_G`/MT 176 B |
| 单请求临时表分配（5 张均表） | 1,440 B | 14 B | `tablepool` 99% 命中（单表 4 数组 + 8 哈希槽 = 288 B） |
| 其余临时串/元数据分配 | 1,504 B | 106 B | 去每请求 `cjson`/正则捕获表与动态拼接 |
| 单请求总堆分配 | 3,600 B | 120 B | 降低 30.0 倍 |
| 单 Worker 分配速率（5,000 req/s） | 17.17 MiB/s | 0.57 MiB/s | 增量 GC 步进频次与写屏障负载同步塌缩 |
| 16 Worker 集群总分配速率 | 0.268 GiB/s | 0.0089 GiB/s | 整机内存带宽与缓存污染同步缓解 |
| 单请求 CPU：协程 + 取 `r` | 1.85 us | 0.18 us | `lua_resetthread` + `thread.exdata()` `IR_FLOAD` |
| 单请求 CPU：路由匹配 | 48.00 us | 1.90 us | 2,000 路由线性扫 → FFI 树 + L1 缓存命中 |
| 单请求 CPU：插件链 + 解析 | 34.50 us | 6.40 us | 预展平数组 + `jo` 正则 + 缓存只读表 |
| 单请求 CPU：GC 摊销 | 18.65 us | 0.62 us | 分配率降 30 倍直接摊薄三色标记清扫耗时 |
| 单请求 CPU：Nginx I/O 内核 | 22.00 us | 22.00 us | `epoll`/socket/HTTP 解析基础开销不变 |
| 单请求总 CPU 耗时 | 125.00 us | 31.10 us | 提速 4.02 倍（Nginx I/O 已占 70.7%） |
| 5,000 req/s 下单核利用率 | 62.50% | 15.55% | 留出充裕余量承接突发流量与热重载 |
| 16 Worker 纯 CPU 吞吐上限 | 128,000 req/s | 514,469 req/s | 硬件零扩容下支撑 4 倍峰值冗余 |

改造后 Nginx I/O 固定耗时（22.00 us）已占单请求总 CPU（31.10 us）的 70.7%。一旦 LuaJIT 热路径压缩至 10 us 以内，继续在 Lua 语法层微调的整机收益已不足 5%，进一步优化的焦点自然转向连接池复用率、TLS 卸载或多线程内核。

---

## 6. 生产治理与排障 Runbook

以下 12 条检查项可直接纳入 OpenResty / Kong / APISIX 网关上线验收与季度巡检清单：

- [ ] **核验运行时链接 `openresty/luajit2` 与三枚核心宏**：检查 `error.log` 无 `not OpenResty's` / `missing lua_resetthread` / `missing exdata2` 告警，`init_worker` 探针确认 `thread.exdata` 与 `table.nkeys` 可加载。
- [ ] **确认 GC64 与 JIT 配额基线**：核对 `ffi.abi("gc64") == true`，大网关保证 `maxtrace >= 8000`、`maxmcode >= 40960` KiB、`maxrecord >= 16000`，防范 `MCode` 全量刷新锯齿。
- [ ] **按并发水位校准 `lua_thread_cache_max_entries`**：默认 1,024 槽（496.0 KiB/Worker）；并发轻线程超 1,024 时调至 2,048–4,096，避免在复用协程深递归致大栈不缩。
- [ ] **审计 `table.isarray` / `table.isempty` 单态性**：排查公共函数在同一调用点交替传入真假两种表触发 Guard Side Exit；JSON 密集数组校验联合 `#t == table.nkeys(t)`。
- [ ] **核对 `openresty/luajit2` 补丁基线**：确认已含 PR `#148`（DSE 屏障）、`dc397b66e6`（关停 SSE4.2 防 CVE-2024-39702）与 `ba1626825f`（`table.clone` 模板哨兵修复），并追踪上游同步进度。
- [ ] **建立 `tablepool` 生命周期与标签隔离**：按请求阶段成对 `fetch`/`release`，杜绝表逃逸至 `ngx.timer` 与重复归还；小表与千键大表分拆独立 `tag`，观测 20,000 次冲刷后 RSS 稳态。
- [ ] **审计 FFI 共享句柄跨 `yield` 隔离**：凡挂在单例或 `upvalue` 的可变 C 结构体（迭代器、上下文缓冲），确保持有区间无惰性 `ngx.var`、Cosocket 或回调引发的 `yield`（参照 PR `#160`）。
- [ ] **压测万级路由未命中与重载耗时**：注入 10,000+ 路由与随机 404，度量未命中 QPS（防 `radix_tree_prev` 式 $`O(N)`$ 退化）与增量重载 P99（配协作 `yield`，目标 100 ms 级）。
- [ ] **对 `resty.lrucache` 实施键稳定性与字节预算双审**：禁用会随配置漂移的表内存地址作键；超 100 KiB 重型对象（如大权重 `chash` 环）独立小池或先做 GCD 压缩（参照 `apisix#7042`）。
- [ ] **建立热路径静态扫描与 CI JIT 门禁**：主路径跑 `jit.v` 与火焰图拦截 `BC_FUNCC`、`BC_FNEW`、缺 `jo` 正则与热路径 `cjson.decode`；偶发 JIT 缺陷借 `jit.prngstate` 固定种子编写回归用例。
- [ ] **核查 `ffi.gc` 终结器对动态库的闭包保活**：加载自定义 C/Rust `.so`/`.dylib` 挂载 `ffi.gc` 时，参照 `Kong/atc-router` 用 Lua 闭包捕获 `clib` 引用，防卸载阶段 `dlclose` 崩溃。
- [ ] **核算多 Worker 副本内存与连接池碎片**：统计单 Worker 的 L1 + 路由树 RSS 乘以 `worker_processes` 总占用与新建 TLS 占比；32–64 核优先评估拆 8–16 核容器，必要时再规划多线程原生代理迁移。

---

## 延伸阅读

- [LJT-02｜GCstr 字符串驻留、哈希抗碰撞与 string.buffer](./02-gcstr-interning-hash-buffer.md)：CVE-2024-39702、SSE4.2 CRC32 碰撞与 `string.buffer` 零拷贝序列化。
- [LJT-03｜GCtab 混合表与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)：`GCtab` 64 B 布局、24 B `Node` 与 `table.clear` 不缩容细节。
- [LJT-12｜NYI 字节码、Trace Abort 与 JIT 调优](./12-nyis-trace-aborts-jit-tuning.md)：`pairs()` 黑名单退化与 Kong 3.6 `BC_FNEW` 事故。
- [LJT-16｜FFI C 调用 ABI 与 JIT 内联](./16-ffi-ccall-callbacks-jit-inlining.md)：C/Rust FFI 内联原生指令与跨界封箱成本。
- [LJT-19｜ngx.shared.DICT 锁与 resty.lrucache](./19-openresty-shdict-lrucache-locks.md)：L1 无锁读与 L2 共享词典自旋锁模型。
- [LJT-20｜lua-resty-core FFI、PCRE2 JIT 与零拷贝缓冲](./20-openresty-lua-resty-core-ffi.md)：182 个裸 FFI ABI、4 KiB 复用缓冲与 PCRE2 护栏。
- [LJT-22｜jit.v / jit.dump、lj_profile 与 eBPF 排障](./22-jit-v-dump-profile-systemtap-ebpf.md)：`jit.v`、`jit.p`、SystemTap 与 eBPF 线上剖析工具链。
- [Nginx 运维与开发实战（nginx-devops）](https://zyaochen.github.io/nginx-devops/) 与 [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：对照 Nginx 多进程事件循环与 Rust 异步运行时权衡。

---

## 参考文献

[1] OpenResty. openresty/luajit2 README.md (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)

[2] OpenResty. openresty/luajit2 src/lib_table.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c)

[3] OpenResty. openresty/luajit2 src/lj_tab.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c)

[4] OpenResty. openresty/luajit2 src/lj_ffrecord.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c)

[5] OpenResty. openresty/luajit2 src/lj_opt_mem.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_opt_mem.c)

[6] OpenResty. openresty/luajit2 src/lj_obj.h (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h)

[7] OpenResty. openresty/luajit2 src/lib_base.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_base.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_base.c)

[8] OpenResty. openresty/luajit2 src/lj_api.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)

[9] OpenResty. openresty/luajit2 src/lj_jit.h (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)

[10] OpenResty. openresty/luajit2 src/lib_jit.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_jit.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_jit.c)

[11] OpenResty. openresty/luajit2 src/lj_str_hash.c (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c)

[12] OpenResty. openresty/luajit2 src/lj_def.h (v2.1-20261117) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_def.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_def.h)

[13] Mike Pall. LuaJIT/LuaJIT src/lj_jit.h (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)

[14] OpenResty. lua-nginx-module src/ngx_http_lua_util.h (v0.10.31) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h)

[15] OpenResty. lua-nginx-module src/ngx_http_lua_util.c (v0.10.31) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)

[16] OpenResty. lua-nginx-module src/ngx_http_lua_module.c (v0.10.31) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)

[17] OpenResty. lua-resty-core lib/resty/core/base.lua (v0.1.32) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua)

[18] OpenResty. lua-tablepool lib/tablepool.lua [https://github.com/openresty/lua-tablepool/blob/master/lib/tablepool.lua](https://github.com/openresty/lua-tablepool/blob/master/lib/tablepool.lua)

[19] API7 / Apache APISIX. lua-resty-radixtree lib/resty/radixtree.lua [https://github.com/api7/lua-resty-radixtree/blob/master/lib/resty/radixtree.lua](https://github.com/api7/lua-resty-radixtree/blob/master/lib/resty/radixtree.lua)

[20] Kong Inc. atc-router lib/resty/router/cdefs.lua [https://github.com/Kong/atc-router/blob/main/lib/resty/router/cdefs.lua](https://github.com/Kong/atc-router/blob/main/lib/resty/router/cdefs.lua)

[21] Kong Inc. kong/router/atc.lua [https://github.com/Kong/kong/blob/master/kong/router/atc.lua](https://github.com/Kong/kong/blob/master/kong/router/atc.lua)

[22] Kong Inc. kong/cache/init.lua [https://github.com/Kong/kong/blob/master/kong/cache/init.lua](https://github.com/Kong/kong/blob/master/kong/cache/init.lua)

[23] Apache APISIX. apisix/core/lrucache.lua [https://github.com/apache/apisix/blob/master/apisix/core/lrucache.lua](https://github.com/apache/apisix/blob/master/apisix/core/lrucache.lua)

[24] XmiliaH. openresty/luajit2#147: Invalid HSTORE elimination over nkeys and clone (2022) [https://github.com/openresty/luajit2/issues/147](https://github.com/openresty/luajit2/issues/147)

[25] XmiliaH. openresty/luajit2 PR #148: Do not eliminate HSTORE over nkeys and clone (2022) [https://github.com/openresty/luajit2/pull/148](https://github.com/openresty/luajit2/pull/148)

[26] API7. lua-resty-radixtree PR #136: perf: add rax_tree_up() to iterate the routes tree (2024) [https://github.com/api7/lua-resty-radixtree/pull/136](https://github.com/api7/lua-resty-radixtree/pull/136)

[27] API7. lua-resty-radixtree PR #160: fix: keep match state per call when route matching yields (2026) [https://github.com/api7/lua-resty-radixtree/pull/160](https://github.com/api7/lua-resty-radixtree/pull/160)

[28] Apache APISIX. apisix#7042: Obvious memory leak when the weight sum of all nodes in the upstream of the chash type is large (2022) [https://github.com/apache/apisix/issues/7042](https://github.com/apache/apisix/issues/7042)

[29] Kong Inc. Kong Gateway 3.0 Release Announcement (2022) [https://konghq.com/blog/product-releases/kong-gateway-3-0](https://konghq.com/blog/product-releases/kong-gateway-3-0)

[30] Yuchen Wu / Cloudflare. How we built Pingora, the proxy that connects Cloudflare to the Internet (2022) [https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)

---

上一篇：[LJT-20｜OpenResty 生产运行时与线上诊断｜lua-resty-core FFI 化重构、ngx.re PCRE2 JIT 与零拷贝缓冲](./20-openresty-lua-resty-core-ffi.md) · [目录](./README.md) · 下一篇：[LJT-22｜OpenResty 生产运行时与线上诊断｜jit.v / jit.dump、lj_profile 采样、OpenResty XRay/eBPF 火焰图与排障](./22-jit-v-dump-profile-systemtap-ebpf.md)
