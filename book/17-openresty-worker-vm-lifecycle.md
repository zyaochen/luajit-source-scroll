# LJT-17｜OpenResty 生产运行时与线上诊断｜OpenResty Worker 单 LuaJIT VM、Nginx 阶段钩子与 ngx.ctx 隔离

> 传统脚本服务器依赖多进程或多线程，用独立地址空间与 2 MiB 线程栈换取请求隔离；OpenResty 走了相反的路线：每个 Nginx Worker 仅常驻一台 LuaJIT 虚拟机，所有并发请求与后台定时器在同一个 `global_State` 内以 496 B 协程协作轮转，并经 `lua_resetthread` 复用 1,024 条入口协程。这种设计把单核吞吐推高两个数量级，也把四道硬边界推到生产台前：Master 预热后的 Copy-on-Write 物理页会被 LuaJIT 首轮 GC 的就地标记写拆成 N 份私有内存，19 个 Nginx 生命周期钩子在能否挂起 I/O 上截然二分，`lua_code_cache off` 会把整台 VM 的重建与销毁塞进热路径，而请求隔离容器 `ngx.ctx` 在 `ngx.exec` 与 `error_page` 内部重定向时会随 `r->ctx` 一并清零。

## 导读 · 先给结论

从 [LJT-01](./01-tvalue-nan-tagging-gc64.md) 到 [LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md)，全书拆解了 LuaJIT 2.1 在单进程内的值表示、GC、分配器、Trace JIT 与 FFI 机制。嵌入 Nginx 构成 OpenResty 运行时后，工程焦点转为四个问题：Master 预热与 `fork()` 后的物理内存如何演化、单 Worker 单 VM 怎样用百字节协程承载万级并发、19 个阶段钩子与 `lua_code_cache` 如何划定执行边界，以及 `ngx.ctx`、全局表与 `ngx.timer` 的隔离防线在哪里失效。

对照 `openresty/lua-nginx-module` `v0.10.31`（commit `4b21d8f5fd`）、`openresty/luajit2` `v2.1-20261117`（commit `2769af8852`）、`openresty/lua-resty-core` 及 `calc/17.py` 复算结果，核心结论如下：

- **Master 预建 VM 只省冷启动编译，不构成长期 CoW 内存节省**：`ngx_http_lua_init` 在 Master 配置后置阶段建 `lmcf->lua`，待全部 `lua_shared_dict` 就绪后运行 `init_by_lua*` 并强制 `LUA_GCCOLLECT`。但 `GCHeader.marked`（1 B）内嵌于每个 `GCobj`，Worker 首轮增量 GC 就地改写触发 4 KiB 缺页拷贝：预载 20 MiB（5,120 页、约 327,680 个对象）在 8 Worker 下膨胀至 160 MiB、16 Worker 达 320 MiB，`SIGHUP` 双代切换峰值 640 MiB；缓存辅助进程（`NGX_PROCESS_HELPER`）则在 `init_worker` 入口立即销毁 VM。
- **单 Worker 单 VM 靠 496 B 协程与 `lua_resetthread` 池达成高并发**：LP64 + GC64 下 `openresty/luajit2` 的 `sizeof(lua_State)` 为 112 B（较上游 96 B 多尾部 16 B `exdata`/`exdata2`，O(1) 直达 `r` 与 `co_ctx`），初始栈 48 槽占 384 B，单协程 496 B（含 `lj_alloc` 块头 512 B，仅为 2 MiB OS 线程栈的 1/4,096）。默认 1,024 槽协程池仅耗 536 KiB/Worker。
- **19 个 `NGX_HTTP_LUA_CONTEXT_*` 上下文按能否挂起一分为二**：11 个可挂起上下文运行于独立协程 `lua_resume`，允许 cosocket 与 `ngx.sleep`；其余 8 个在主 `L` 同步 `lua_pcall`，禁止挂起。`rewrite`/`access`/`precontent` 首次请求 `memmove` 自移至阶段尾，`log_by_lua*` 居 `NGX_HTTP_LOG_PHASE` index 0 并每 1,000 请求调 glibc `malloc_trim(1)`。
- **`lua_code_cache` 开关决定单次 `lua_rawgeti` 还是每请求重建整台 VM**：开启时，`OPENRESTY_LUAJIT` 跳过闭包工厂以 37 B MD5 键（`nhli_`/`nhlf_`）直存 chunk 闭包，热路径缩为单次 `lua_rawgeti`；关闭时每请求新建 `lua_State`、重跑 `init_by_lua*` 并销毁 MCode，吞吐跌百倍且暴露 VM 错位（PR `#2531`）与权限拒绝（Kong `#8230`）。
- **`ngx.ctx`、全局写守卫与定时器双配额构成隔离三重脆弱面**：`ngx.ctx` 实为注册表 `ngx_lua_ctx_tables` 槽位，随 `r->pool`（SSL 为 `c->pool`）释放；`ngx.exec`、`error_page` 与 `ngx.req.set_uri(uri, true)` 清零 `r->ctx` 使新 location 读到空表。`_G` 写守卫仅拦新增键、对 `package.loaded` 失明；`ngx.timer.at` 撞上 `lua_max_running_timers`（默认 256）静默丢弃回调，并与 `worker_connections` 共享连接槽位。

![OpenResty单VM多协程演进：高并发与隔离取舍](assets/17-openresty-worker-vm-lifecycle/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | Master `init_by_lua*`、`fork()` 与 GC 标记写引发的 CoW 页分裂 | `ngx_http_lua_module.c`、`api.c`、`lj_obj.h`、`lj_gc.h` | `fig-02`、`fig-03` |
| 第 2 章 | 单 Worker VM、`lua_State` 112 B 槽、注册表锚定与 `lua_resetthread` 池 | `ngx_http_lua_util.c/.h`、`lj_api.c`、`lj_state.c` | `fig-04` |
| 第 3 章 | 11 阶段注册、`memmove` 自后移、19 上下文边界与 `lua_code_cache` | `common.h`、`cache.c`、`clfactory.c`、`logby.c` | `fig-05`、`fig-06` |
| 第 4 章 | `ngx.ctx` 重定向清零、SSL 继承、全局表污染与 `ngx.timer` 双配额 | `ctx.c`、`resty/core/ctx.lua`、`timer.c`、`control.c` | `fig-07`、`fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 16-Worker 边缘网关容量核算示意 | `Kong#3193`/`#1057`、`apisix#14204`、`#2531`/`#8230` | `fig-09` |
| 第 6 章 | 12 条 VM 生命周期、阶段钩子、隔离与定时器生产 Runbook | CoW、代码缓存、重定向、`worker_connections` | 12 条检查项 |

---

## 1. Master 预热、fork() 与 LuaJIT GC 标记位撕裂 Copy-on-Write

很多 OpenResty 线上 OOM 复盘都始于同一个直觉误判：在 `init_by_lua_block` 里加载几十兆只读路由表，期待 Linux `fork()` 的 Copy-on-Write（CoW）让所有 Worker 永久共享同一份物理内存。把 VM 初始化链条与 LuaJIT GC 对象头布局对齐，就能看清 CoW 为何会在上线头几秒内失效。

### 1.1 `ngx_http_lua_init`：VM 诞生时机、`-t` 跳过与 `lua_shared_dict` 延迟门禁

Nginx 解析完 `http {}` 后触发各模块 `postconfiguration` 回调，`ngx_http_lua_module` 入口为 `ngx_http_lua_init`（`src/ngx_http_lua_module.c:840-1077`）[[2]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)。函数首段即设两道进程身份门禁：

```c
/* lua-nginx-module/src/ngx_http_lua_module.c:849-855 */
if (ngx_process == NGX_PROCESS_SIGNALLER || ngx_test_config) {
    return NGX_OK;
}
```

这两行判断解释了两条常见运维现象：`openresty -s reload` 等短命信号进程不拉起 LuaJIT VM；执行 `openresty -t` 校验配置时（`ngx_test_config == 1`），`init_by_lua*` 根本不会执行。因此 `-t` 仅能验证 Nginx 指令语法，无法暴露 `init_by_lua_block` 内的运行时报错或缺失 `require` 依赖。

完成阶段处理器注册后，`ngx_http_lua_init` 调用 `ngx_http_lua_init_vm(&lmcf->lua, NULL, ...)`（`src/ngx_http_lua_util.c:3921-4010`）[[4]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c) 在 Master 进程创建根 VM，依次完成：

1. **创建状态机与三张注册表锚点**：`ngx_http_lua_new_state` 调用 `luaL_newstate()` 与 `luaL_openlibs(L)`；随后 `ngx_http_lua_init_registry` 在 `LUA_REGISTRYINDEX` 建立 `coroutines_key`（32 槽）、`socket_pool_key`（8 槽）与 `code_cache_key`（8 槽）。所有 C 静态地址键先经 `ngx_http_lua_lightudata_mask`（`src/ngx_http_lua_common.h:182-186`）掩码至 47 位有效载荷 [[1]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_common.h)，避开 [LJT-01](./01-tvalue-nan-tagging-gc64.md) 所述的 47 位光指针上限。
2. **注入 `ngx` 命名空间与全局写守卫**：`ngx_http_lua_init_globals` 预分配 115 槽 `ngx` 表并写入 `package.loaded.ngx`，接着调用 `luaopen_ffi`、执行第三方 `preload_hooks`、加载 `resty.core`，最后通过 `ngx_http_lua_inject_global_write_guard` 挂载 `_G` 元表，并在 `cf->pool` 上注册 `ngx_http_lua_cleanup_vm`（记于 `lmcf->vm_cleanup`）。

VM 建好后，`init_by_lua*` 是否立即运行取决于 `lmcf->requires_shm`（`src/ngx_http_lua_module.c:1059-1071`）：只要配置里声明了任意 `lua_shared_dict`，由于 Nginx 此时尚未执行 `ngx_shm_alloc` 映射共享内存段，`init_handler` 会被推迟到 `ngx_http_lua_shared_memory_init`（`src/ngx_http_lua_api.c:195-211`）[[8]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_api.c)——每完成一个共享字典初始化递增 `lmcf->shm_zones_inited`，直到 `shm_zones_inited == shm_zones->nelts` 才在 Master 执行 `init_by_lua*`，保证脚本可安全预填全部共享字典。

无论是内联块还是外部文件（`src/ngx_http_lua_initby.c`）[[5]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_initby.c)，`init_by_lua*` 退出时都经 `ngx_http_lua_report`（`src/ngx_http_lua_util.c:4196-4215`）强制调用 `lua_gc(L, LUA_GCCOLLECT, 0)`，扫清配置解析临时对象并收拢存活页，准备 `fork()`。

### 1.2 `fork()`、Cache Helper 销毁与 `init_worker_by_lua*` / `exit_worker_by_lua*`

Master 完成周期初始化后 `fork()` 出业务 Worker（`NGX_PROCESS_WORKER`）、缓存管理/加载辅助进程（`NGX_PROCESS_HELPER`）以及可选的特权代理进程。子进程初始通过页表继承 `lmcf->lua`，随后执行 `ngx_http_lua_init_worker`（`src/ngx_http_lua_initworkerby.c:52-180`）[[6]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_initworkerby.c)：

```c
/* lua-nginx-module/src/ngx_http_lua_initworkerby.c:52-68 */
if (ngx_process == NGX_PROCESS_HELPER
    && !ngx_http_lua_is_privileged_agent())
{
    if (lmcf->vm_cleanup) {
        lmcf->vm_cleanup->handler(lmcf->vm_cleanup->data);
        lmcf->vm_cleanup->handler = NULL;
    }
    return NGX_OK;
}
```

非特权缓存辅助进程第一时间通过 `vm_cleanup` 销毁继承来的 VM，既释堆内存，也阻止误跑 `init_worker_by_lua*` 后台定时任务。业务 Worker 与特权代理则建 `fake_cycle`（Nginx ≥ 1.29.2 保留 `old_cycle`）、分配 `fd = -1` 假连接与假请求（日志、配置与定时器 API 统一依赖 `r`），置 `ctx->context = NGX_HTTP_LUA_CONTEXT_INIT_WORKER`，在主 `L` 同步运行 `init_worker_handler` 并再跑一次 `LUA_GCCOLLECT`；该上下文不可挂起，远程拉取惯例通过 `ngx.timer.at(0, ...)` 移交异步定时器。

`SIGHUP` 热加载或 `SIGQUIT` 退出进入 `exit_process` 时，`ngx_http_lua_exit_worker`（`src/ngx_http_lua_exitworkerby.c:22-90`）[[7]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_exitworkerby.c) 跳过辅助进程，在 `NGX_HTTP_LUA_CONTEXT_EXIT_WORKER` 假请求上下文同步执行退出钩子。该上下文显式屏蔽 `ngx.timer.at`，只适合无阻塞落标；若老代周期定时器漏查 `premature`，老代 Worker 将卡在 `shutting down`，拉长双倍内存窗口。

![Master建VM与fork页分裂：首轮GC即放大物理内存](assets/17-openresty-worker-vm-lifecycle/fig-02.svg)

### 1.3 为何 LuaJIT 首轮增量 GC 就会彻底拆裂 CoW 共享页

`openresty/luajit2` `v2.1-20261117` 中，所有受 GC 管理对象共享内联头部 `GCHeader`（`src/lj_obj.h:63`）[[22]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h)，三色标记字节 `marked`（1 B）直接嵌在对象偏移 +8 处，而 `src/lj_gc.h:17-44` 与 `src/lj_gc.c:38-39` 的全部状态翻转宏都是就地写操作 [[21]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_gc.h)：

```c
/* openresty/luajit2/src/lj_obj.h:63、src/lj_gc.h:17-44 & src/lj_gc.c:38-39 */
#define GCHeader  GCRef nextgc; uint8_t marked; uint8_t gct

#define LJ_GC_WHITE0    0x01
#define LJ_GC_WHITE1    0x02
#define LJ_GC_BLACK     0x04
#define LJ_GC_WHITES    (LJ_GC_WHITE0 | LJ_GC_WHITE1)

#define flipwhite(x)    ((x)->gch.marked ^= LJ_GC_WHITES)
#define black2gray(x)   ((x)->gch.marked &= (uint8_t)~LJ_GC_BLACK)
#define gray2black(x)   ((x)->gch.marked |= LJ_GC_BLACK)
#define white2gray(x)   ((x)->gch.marked &= (uint8_t)~LJ_GC_WHITES)
```

将其放入 Linux 虚拟内存机制，页分裂链条清晰可见（见 [LJT-13](./13-incremental-tricolor-gc-barriers.md)）：

1. **`fork()` 瞬间只读共享**：假设 `init_by_lua*` 预载 $`M = 20\text{ MiB}`$ Lua 堆对象，共占 $`P = 20 \times 1024^2 / 4096 = 5,120`$ 张 4 KiB 页；按平均 64 B/对象估算，每页密布约 64 个 `GCobj`，总计 327,680 个对象。此时所有 Worker 共享同一组物理页。
2. **首轮增量 GC 就地改写 `marked`**：请求分配迅速推高 `g->gc.total` 触发增量 GC。即便业务代码从未修改预载路由表，GC 在 `GCSpropagate` 阶段仍会经根集合遍历所有可达预载对象执行 `white2gray`/`gray2black`，在 `GCSsweep` 阶段再执行 `flipwhite`。
3. **4 KiB 页级写时复制放大**：内核按 4 KiB 粒度触发 CoW 缺页异常，一页里 64 个对象中任意 1 个被写 1 B，整页 4,096 B 即被拷贝为该 Worker 私有页。

记单个 Worker 首轮 GC 触碰预载页的比例为 $`\alpha \in [0, 1]`$，全量 $`W`$ 个 Worker 首轮 GC 后稳态 RSS 与 `SIGHUP` 热加载双代峰值满足：

$$
\text{RSS}_{\text{post-GC}} = W \cdot (\alpha M) + (1 - \alpha) M, \qquad
\text{RSS}_{\text{SIGHUP-peak}} = 2 W \cdot (\alpha M)
$$

因预载模块与路由表几乎全部可达，$`\alpha \to 1`$。`calc/17.py` 复算结果与 OpenResty 官方进程模型文章 [[24]](https://blog.openresty.com/en/openresty-worker-process/) 给出的预算完全一致：

| 预载 Lua 数据量 | Worker 数量 | 预载 4 KiB 页数 | `fork()` 瞬时理想 RSS | 首轮 GC 后总私有 RSS | `SIGHUP` 热加载双代峰值 |
|---|---|---|---|---|---|
| 20 MiB | 8 | 5,120 页 | 20 MiB | 160 MiB（8.0 倍，净增 140 MiB） | 320 MiB |
| 20 MiB | 16 | 5,120 页 | 20 MiB | 320 MiB（16.0 倍，净增 300 MiB） | 640 MiB |

![GCHeader标记位就地翻转触发4KiB物理页写时复制](assets/17-openresty-worker-vm-lifecycle/fig-03.svg)

这组公式直接改写了 OpenResty 静态大表的架构选型：公共 Lua 模块（数 MiB 字节码）留在 `init_by_lua*` 预载以消除冷启动编译；数十至数百 MiB 的跨 Worker 只读路由/规则大表迁入 `lua_shared_dict`（独立共享 slab 段，免 LuaJIT GC 扫描）或只读 mmap FFI 结构池，单 Worker 内再叠有界 `resty.lrucache` 缓存热点。验收共享效果时看 `/proc/<pid>/smaps_rollup` 的 `Pss` 与 `Private_Dirty`，而非单看 `top RES`。

---

## 2. 单 Worker 单 LuaJIT VM 拓扑：协程栈布局、注册表锚定与回收池

进入单个 Nginx Worker 内部，OpenResty 以「单 epoll 循环 + 单 LuaJIT VM + 每请求轻量协程」支撑高并发。省去线程锁与 2 MiB 线程栈的代价，是对 C 侧上下文直达、GC 根锚定与协程复用池的精密把控。

### 2.1 为何 `openresty/luajit2` 的 `lua_State` 是 112 B 而非上游的 96 B

在 LP64 + GC64（`LJ_GC64 = 1`、`LJ_FR2 = 1`）编译模式下，`openresty/luajit2/src/lj_obj.h:692-715` [[22]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h) 的 `struct lua_State` 字节布局如下：

```c
/* openresty/luajit2/src/lj_obj.h:692-715 (LP64 + LJ_GC64=1) */
struct lua_State {
  GCHeader;              /* +0..9:   nextgc(8) + marked(1) + gct(1) */
  uint8_t dummy_ffid;    /* +10:     1 B */
  uint8_t status;        /* +11:     1 B (+4 B 对齐填充至 +16) */
  MRef glref;            /* +16:     8 B -> 指向全局唯一的 global_State */
  GCRef gclist;          /* +24:     8 B -> GC 灰链表 */
  TValue *base;          /* +32:     8 B -> 当前帧基址 */
  TValue *top;           /* +40:     8 B -> 当前栈顶 */
  MRef maxstack;         /* +48:     8 B -> 栈上限 */
  MRef stack;            /* +56:     8 B -> 虚拟栈基址 */
  GCRef openupval;       /* +64:     8 B -> 开放 upvalue 链 */
  GCRef env;             /* +72:     8 B -> 协程环境表 */
  void *cframe;          /* +80:     8 B -> C 调用帧链 */
  MSize stacksize;       /* +88:     4 B (+4 B 填充至 +96) */
  void *exdata;          /* +96:     8 B [OpenResty] -> ngx_http_request_t* */
  void *exdata2;         /* +104:    8 B [OpenResty] -> ngx_http_lua_co_ctx_t* */
};                       /* 共 112 B（上游 LuaJIT GC64 为 96 B；32 位 GC 为 80 B） */
```

尾部 16 B 的 `exdata` 与 `exdata2` 是 OpenResty 维护自家 `luajit2` 分支最核心的改造之一（见 `src/ngx_http_lua_util.h:391-426`）[[3]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h)。无此扩展时，每次获取当前请求指针 `r` 需查全局表 `__ngx_req`，获取当前协程上下文 `co_ctx` 需线性扫描 `user_co_ctx` 链表；启用 `exdata`/`exdata2` 后，两者均坍缩为单条 O(1) 指针加载，且可直接被 `resty.core` FFI 路径 JIT 内联。

再算初始虚拟栈大小（`src/lj_state.c:38,173-179`，见 [LJT-04](./04-closures-upvalues-metatables-coroutines.md)）：

$$
N_{\text{slots}} = \text{LJ\_STACK\_START} + \text{LJ\_STACK\_EXTRA} = (2 \times 20) + (5 + 3 \times \text{LJ\_FR2})
$$

GC64 下 `LJ_FR2 = 1`，初始栈共 48 个 8 B `TValue` 槽，占 384 B。加上 112 B `lua_State`，单协程原始占用 496 B（含 `lj_alloc` 两次分配各 8 B 块头共 512 B），仅为 2 MiB OS 线程栈的 1/4,096。按 `calc/17.py` 核算，单 Worker 同时承载 10,000 条挂起等待上游 I/O 的并发请求时，协程仅耗 4.88 MiB，而 10,000 条 2 MiB OS 线程仅栈空间即达 19.53 GiB。

### 2.2 注册表四张锚定表与 `ngx_http_lua_new_thread` 的防 GC 误收链

Worker 内全部协程的 `glref` 均指向同一个 `global_State`，共享字符串驻留池、GC 堆、JIT MCode、`_G` 与 `LUA_REGISTRYINDEX`。当一条请求协程在 cosocket 处 `lua_yield` 挂起、C 栈弹回 `epoll_wait` 后，若无 GC 根强引用该 `lua_State`，增量 GC 会将其误扫回收，待 epoll 唤醒 `lua_resume` 即崩溃。

`ngx_http_lua_new_thread`（`src/ngx_http_lua_util.c:335-436`）[[4]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c) 优先从协程池取复用槽位，未命中时调 `lua_newthread(L)` 建协程，随即通过 `luaL_ref` 将其存入 `REGISTRY[coroutines_key]`，把返回的整型句柄记于 `co_ctx->co_ref` 作为 GC 根锚点，再写入 `exdata`/`exdata2`。除 `coroutines_key` 外，主 VM 注册表共锚定四张核心基础设施表：

| 注册表键 | 初始容量 | 锚定的运行时实体 | 释放与回收触发点 |
|---|---|---|---|
| `ngx_http_lua_coroutines_key` | 32 槽 | 活跃请求入口协程、轻线程、定时器协程与池内闲置协程 | 请求/定时器结束放回协程池，超上限则 `luaL_unref` |
| `ngx_http_lua_socket_pool_key` | 8 槽 | Cosocket 连接池分桶及活跃 socket 对象 | 空闲超时、池满淘汰或对端断开（详见 [LJT-18](./18-openresty-light-threads-cosocket.md)） |
| `ngx_http_lua_code_cache_key` | 8 槽 | `lua_code_cache on` 下全部已编译 chunk 闭包或工厂 | 常驻至 Worker 退出或 `SIGHUP` 周期销毁 |
| `ngx_lua_ctx_tables` | 动态数组 | 所有活跃请求与 TLS 连接的 `ngx.ctx` 表 | `r->pool` 或 `c->pool` 销毁时由 `ngx_http_lua_ngx_ctx_cleanup` 回收 |

![单Worker主VM、并发请求协程与注册表锚定拓扑](assets/17-openresty-worker-vm-lifecycle/fig-04.svg)

### 2.3 `lua_resetthread` 协程复用池与源码里一处隐蔽的死条件

面对每秒数万短请求，反复 `lua_newthread` + `luaL_unref` 会持续制造 GC 周转。OpenResty 在 `openresty/luajit2` 中新增 C API `lua_resetthread(lua_State *L, lua_State *th)`（`src/lj_api.c:1188-1216`）[[20]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)，将已结束的协程彻底擦净：

```c
/* openresty/luajit2/src/lj_api.c:1188-1216 核心步骤 */
LUA_API void lua_resetthread(lua_State *L, lua_State *th)
{
  TValue *stend, *st;
  th->dummy_ffid = FF_C;
  th->status = LUA_OK;
  setmrefr(th->glref, L->glref);
  setgcrefr(th->env, L->env);
  th->cframe = NULL;
  st = tvref(th->stack);
  if (st != NULL) {
    lj_state_relimitstack(th);               /* 先收缩曾暴涨的栈回安全水位 */
    stend = st + th->stacksize;
    st += 1 + LJ_FR2;                        /* 保留空栈 dummy 帧槽，定位新 base/top */
    th->base = th->top = st;
    lj_func_closeuv(L, st);                  /* 关闭开放 upvalue，防跨请求捕获 */
    while (st < stend) setnilV(st++);        /* 整段清空栈槽，切断旧请求对象引用 */
  }
  th->exdata = L->exdata;
  th->exdata2 = L->exdata2;
}
```

配合 `lua_thread_cache_max_entries`（默认 1,024，`src/ngx_http_lua_module.c:1194`），请求阶段结束调用 `ngx_http_lua_del_thread`（`src/ngx_http_lua_util.c:462-482`）时，若待回收的是入口协程且 `lmcf->free_lua_threads` 非空，即调 `lua_resetthread` 擦净后挂入 `lmcf->cached_lua_threads`，每项元数据 `ngx_http_lua_thread_ref_t` 占 32 B（`int ref` 4 B + 对齐 4 B + `lua_State*` 8 B + `ngx_queue_t` 16 B）。下条请求经 `ngx_http_lua_new_cached_thread` O(1) 弹出复用，零堆分配、零注册表修改。按 `calc/17.py` 核算，满载 1,024 条闲置入口协程仅占 536 KiB/Worker（节点数组 32 KiB + 协程 496 KiB + 注册表槽位 8 KiB）。

源码里还藏着一处值得留意的冷门细节：`src/ngx_http_lua_util.h:589-592` 的内联函数 `ngx_http_lua_free_thread`（用于定时器异常分支等路径）判断入池的条件写成了 `if (L == ctx->entry_co_ctx.co && L == lmcf->lua)` [[3]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h)。由于任何子协程指针都不可能等于主 VM `lmcf->lua`，该条件恒为假并自动退回 `luaL_unref` 交由 GC 回收；主干 HTTP 热路径全部走双参数 `ngx_http_lua_del_thread`，不受其影响。

---

## 3. Nginx 11 阶段钩子、可挂起边界与 `lua_code_cache` 热路径

Nginx 将 HTTP 请求拆分为 11 个有序阶段，`lua-nginx-module` 在各关键工位注入了 `*_by_lua*` 钩子。配置书写顺序与实际执行顺序背离、`API disabled in the context of ...` 报错以及 `lua_code_cache off` 吞吐崩塌，都源出三条底层机制。

### 3.1 Nginx 阶段注册、`memmove` 自后移与 `log_by_lua*` 抢占 index 0

Nginx 同阶段内各模块的执行顺序取决于编译链接顺序而非配置文件行序 [[25]](https://blog.openresty.com/en/openresty-execution-phases/)。`lua-nginx-module` 对阶段处理器数组做了两项方向相反的重排：

1. **`rewrite`/`access`/`precontent` 首次请求自后移**：若未在 `http {}` 设置 `*_no_postpone on`，`ngx_http_lua_rewrite_handler`（`src/ngx_http_lua_rewriteby.c:44-78`）[[12]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_rewriteby.c) 与 `ngx_http_lua_access_handler`（`src/ngx_http_lua_accessby.c:41-76`）[[13]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_accessby.c) 在收到首条请求时用 `memmove` 把自己挪到所属阶段末尾并回退 `r->phase_handler--` 返回 `NGX_DECLINED`：

```c
/* lua-nginx-module/src/ngx_http_lua_accessby.c:41-76 精简主干 */
if (!lmcf->postponed_to_access_phase_end) {
    lmcf->postponed_to_access_phase_end = 1;
    ph = cmcf->phase_engine.handlers;
    cur_ph = &ph[r->phase_handler];
    /* cur_ph->next 指向下一阶段首项，减 2 恰好停在 post_access 之前 */
    last_ph = &ph[cur_ph->next - 2];
    if (cur_ph < last_ph) {
        tmp = *cur_ph;
        ngx_memmove(cur_ph, cur_ph + 1, (last_ph - cur_ph) * sizeof(ngx_http_phase_handler_t));
        *last_ph = tmp;
        r->phase_handler--;
        return NGX_DECLINED;
    }
}
```

   `access_by_lua*` 精准停在 `cur_ph->next - 2`，既排在原生 `allow`/`deny` 与 `auth_basic` 之后，又位于汇总 `satisfy all/any` 裁决的 `post_access`（`next - 1`）之前。同理，`rewrite_by_lua*` 默认晚于原生 `set`/`rewrite` 执行，除非显式打开 `rewrite_by_lua_no_postpone on`。
2. **`log_by_lua*` 头插 index 0 与周期 `malloc_trim`**：`ngx_http_lua_init`（`src/ngx_http_lua_module.c:931-945`）将 `NGX_HTTP_LOG_PHASE` 原有处理器整体右移，把 `log_by_lua*` 插在 index 0，保证其永远早于 `ngx_http_log_module` 的 `access_log` 落盘，方便在日志阶段回写 `ngx.var` 指标。同时 `ngx_http_lua_log_handler`（`src/ngx_http_lua_logby.c:66-112`）[[15]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_logby.c) 每处理满 `lua_malloc_trim` 次请求（默认 1,000 次，`src/ngx_http_lua_module.c:1234`）便调用 glibc `malloc_trim(1)`。该调用只作用于 OpenSSL、PCRE 等使用的 glibc C 堆，对 LuaJIT 自主管理的 `lj_alloc` 内存段（见 [LJT-14](./14-lj-alloc-mmap-memory-arena.md)）毫无效果。

### 3.2 19 个 `NGX_HTTP_LUA_CONTEXT_*` 与可挂起 / 非挂起二分阵营

`src/ngx_http_lua_common.h:157-175` 以位掩码定义全部 19 个运行时上下文 [[1]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_common.h)，`src/ngx_http_lua_util.h:35-45` 的 `NGX_HTTP_LUA_CONTEXT_YIELDABLE` 将其严格一分为二 [[3]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h)：

```c
/* lua-nginx-module/src/ngx_http_lua_util.h:35-45 */
#define NGX_HTTP_LUA_CONTEXT_YIELDABLE (NGX_HTTP_LUA_CONTEXT_REWRITE         \
                                | NGX_HTTP_LUA_CONTEXT_SERVER_REWRITE        \
                                | NGX_HTTP_LUA_CONTEXT_ACCESS                \
                                | NGX_HTTP_LUA_CONTEXT_PRECONTENT            \
                                | NGX_HTTP_LUA_CONTEXT_CONTENT               \
                                | NGX_HTTP_LUA_CONTEXT_TIMER                 \
                                | NGX_HTTP_LUA_CONTEXT_PROXY_SSL_CERT        \
                                | NGX_HTTP_LUA_CONTEXT_PROXY_SSL_VERIFY      \
                                | NGX_HTTP_LUA_CONTEXT_SSL_CLIENT_HELLO      \
                                | NGX_HTTP_LUA_CONTEXT_SSL_CERT              \
                                | NGX_HTTP_LUA_CONTEXT_SSL_SESS_FETCH)
```

11 个可挂起上下文运行在独立协程上由 `lua_resume` 调度，其余 8 个上下文直接在主 VM `L` 上同步 `lua_pcall`，禁止 cosocket 与 `ngx.sleep` [[14]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_contentby.c) [[19]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_ssl_certby.c)：

| 阵营 | 上下文（`NGX_HTTP_LUA_CONTEXT_*`） | 执行载体 | 可 yield | 典型边界与工程注意 |
|---|---|---|---|---|
| 进程启停（2 个） | `INIT_WORKER`、`EXIT_WORKER` | 主 `L` 同步 `lua_pcall`（假请求） | 否 | `init_worker` 可用 `ngx.timer.at(0, ...)` 启动异步拉取；`exit_worker` 禁止建定时器 |
| HTTP 可挂起（5 个） | `SERVER_REWRITE`、`REWRITE`、`ACCESS`、`PRECONTENT`、`CONTENT` | 独立入口协程 `lua_resume` | 是 | 同 `location` 仅容单一内容源（`content_by_lua*` 与 `proxy_pass` 互斥） |
| 后台定时器（1 个） | `TIMER` | 独立协程 + 假连接（`fd = -1`） | 是 | 脱离原请求，不可访问原请求 `ngx.ctx`/`ngx.var`/`ngx.req` |
| TLS 握手（5 个） | `SSL_CLIENT_HELLO`、`SSL_CERT`、`SSL_SESS_FETCH`、`PROXY_SSL_CERT`、`PROXY_SSL_VERIFY` | 独立协程 + 假连接（`c->pool`） | 是 | 动态证书与 OCSP 装订；源码仍含 `TODO honor lua_code_cache off` |
| 同步回调过滤（6 个） | `SET`、`BALANCER`、`HEADER_FILTER`、`BODY_FILTER`、`LOG`、`SSL_SESS_STORE` | 主 `L` 同步 `lua_pcall` | 否 | 不可阻塞 I/O；`body_filter` 分段多次回调，需以 `ngx.arg[2]` 判 EOF |

后 8 个上下文同步跑在主 `L` 上，因 Nginx 过滤链、`get_peer` 与 OpenSSL `sess_new_cb` 均为同步 C 回调，不支持挂起延续；且绝不中途让出 CPU，源码可直接将 `lmcf->body_filter_chain` 与 `lmcf->setby_args` 挂在 `main_conf` 上免分配协程。代价是任意 50 ms 慢正则或同步 FFI 阻塞都会冻结全 Worker 连接。控制流 API（`src/ngx_http_lua_control.c`）[[17]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_control.c) 也受阶段制约：`ngx.exit(>=200)` 短路直奔响应与 `log_by_lua*`，`ngx.exit(0)` 仅退出当前阶段继续流转，`ngx.redirect` 发 30x 外部跳转，`ngx.exec` 挂起并触发清空 `r->ctx` 的内部重定向。

![OpenResty全生命周期阶段钩子与可挂起边界流转](assets/17-openresty-worker-vm-lifecycle/fig-05.svg)

### 3.3 `lua_code_cache on` 的去闭包工厂热路径与 `off` 的每请求重建代价

`src/ngx_http_lua_cache.c` [[9]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_cache.c) 与 `src/ngx_http_lua_clfactory.c` [[10]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_clfactory.c) 负责避免请求热路径重复读盘与编译。配置解析期按 `src/ngx_http_lua_common.h:137-154` 生成 37 B 定长缓存键：内联块为 `<tag>_nhli_<32-hex-MD5>`（含 `content_by_lua_` 前缀共 52 B），文件为 `nhlf_<32-hex-MD5>`。

默认 `lua_code_cache on` 时，传统模式（`!OPENRESTY_LUAJIT`）在源码外层套一层 `return function() ... end` 闭包工厂，热路径命中后需 `lua_pcall` 调工厂并 `lua_setfenv` 绑环境；而 `OPENRESTY_LUAJIT` 模式（`src/ngx_http_lua_clfactory.c:753,871`）跳过工厂包装，直接缓存 chunk 闭包本身，并把注册表数组槽位写回配置项的整型 `*ref`，热路径命中压缩为单次 O(1) 的 `lua_rawgeti(L, -1, *ref)`，零哈希、零 `pcall`、零临时闭包，使 JIT Trace 跨数百万请求稳定复用同一 `GCproto`。

一旦开启 `lua_code_cache off`，`ngx_http_lua_create_ctx`（`src/ngx_http_lua_util.h:312-354`）[[3]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h) 为每条真实请求（`r->connection->fd != -1`）从零重建整台 VM：

```c
/* lua-nginx-module/src/ngx_http_lua_util.h:312-354 */
if (!llcf->enable_code_cache && r->connection->fd != (ngx_socket_t) -1) {
    if (ngx_http_lua_init_vm(&L, lmcf->lua, cycle, r->pool, lmcf,
                             r->connection->log, &cln) != NGX_OK) {
        return NULL;
    }
    if (lmcf->init_handler) {
        lmcf->init_handler(r->connection->log, lmcf, L); /* 在 Worker 身份下重跑 init_by_lua* */
    }
    ctx->vm_state = cln->data;
}
```

每条请求都要经历 `luaL_newstate`、`openlibs`、`resty.core`、在降权 Worker 重跑 `init_by_lua*`、重读磁盘重编译全部 `require` 模块，并在结束时 `ngx_http_lua_cleanup_vm` 销毁整台 VM 及所有 MCode。`calc/17.py` 算例中，单请求 4.5 ms 对比缓存复用 0.045 ms，单核吞吐直降 100 倍（22,222.2 req/s 跌至 222.2 req/s），且 `ssl_certby.c` 仍留 `TODO honor lua_code_cache off`。

![代码缓存开关与去闭包工厂热路径代价对照](assets/17-openresty-worker-vm-lifecycle/fig-06.svg)

---

## 4. `ngx.ctx` 隔离机制、全局污染边界与 `ngx.timer` 独立配额

单 Worker 内数千条请求协程在同一 GC 堆上交错运行，请求隔离成败全系于三套边界：`ngx.ctx` 引用生命周期、`_G` 与 `package.loaded` 污染防线，以及 `ngx.timer` 脱离请求后的全局配额。

### 4.1 `ngx.ctx` 底层实现：`ngx_lua_ctx_tables`、JIT 快速路径与 SSL 元表继承

`ngx.ctx` 在 `openresty/lua-resty-core`（`lib/resty/core/ctx.lua`）[[23]](https://github.com/openresty/lua-resty-core/blob/master/lib/resty/core/ctx.lua) 与 `src/ngx_http_lua_ctx.c` [[11]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_ctx.c) 中实现为「注册表数组 + O(1) 空闲链 + 整型句柄 + 内存池清理」四方联动：

```lua
-- openresty/lua-resty-core/lib/resty/core/ctx.lua 核心路径精简
local ctxs = {}
registry.ngx_lua_ctx_tables = ctxs   -- 注册表锚定防 GC，同时由 upvalue 持有以利 JIT

local function get_ctx_table(r)
    local ref = C.ngx_http_lua_ffi_get_ctx_ref(r, in_ssl_phase, ssl_ctx_ref)
    if ref >= 0 then
        return ctxs[ref]             -- 热路径：FFI 读整数 + 数组索引，全程可 JIT
    end
    local ctx = new_tab(0, 4)
    if ssl_ctx_ref[0] >= 0 then
        setmetatable(ctx, ctxs[ssl_ctx_ref[0]])  -- 继承同 TLS 连接握手期 ngx.ctx
    end
    ref = ref_in_table(ctxs, ctx)    -- 下标 0 维护空闲槽位栈，O(1) 分配 ref
    C.ngx_http_lua_ffi_set_ctx_ref(r, ref)
    return ctx
end
```

`ngx_http_lua_ffi_set_ctx_ref`（`src/ngx_http_lua_ctx.c:116-166`）写入 `ctx->ctx_ref` 的同时，在 `r->pool` 上挂接 `ngx_http_lua_ngx_ctx_cleanup`，请求结束销毁 `r->pool` 时自动释放槽位回 `ctxs[0]` 空闲链。若首次写入发生在 TLS 握手阶段，清理回调改挂在长命的 `c->pool` 上并置 `ssl_ctx.__index = ssl_ctx`、`cctx->ctx_ref = ref`，使同一 Keep-Alive TLS 连接上的后续 HTTP 请求以元表 `__index` 透传读取握手期字段。

该继承机制隐含一条串单红线：HTTP 请求给 `ngx.ctx` 顶层标量赋值落在自身新表，互不干扰；但若 TLS 握手阶段写入了可变子表 `ngx.ctx.tags = {}`，后续 HTTP 请求修改 `ngx.ctx.tags.k = v` 会穿透到共享的父表子对象，污染同连接后续请求。TLS 握手期写入 `ngx.ctx` 的字段应严格保持只读不可变。

### 4.2 内部重定向、子请求与 `ngx.ctx` 清零链

`ctx_ref` 存于 `r->ctx[ngx_http_lua_module.ctx_index]`，凡清空 `r->ctx` 或重置 `ctx_ref = LUA_NOREF` 的路径都会立即切断当前请求与旧 `ngx.ctx` 的联系：

| 触发方式 | 底层源码路径 | 对 `ngx.ctx` 的实际效果 | 旧 `ngx.ctx` 表何时释放 |
|---|---|---|---|
| `ngx.exec("@named")` | `ngx_http_lua_handle_exec`（`src/ngx_http_lua_util.c:2375`）调用 `ngx_memzero(r->ctx, ...)` | 清零 `r->ctx`，目标 location 读到空表 | 仍挂原 `r->pool` cleanup，直至整条请求结束 |
| `ngx.exec("/uri")` 与 `error_page` | Nginx 核心 `ngx_http_internal_redirect` 执行 `ngx_memzero(r->ctx, ...)` | 清零 `r->ctx`，错误页与 `log_by_lua*` 读到空表 | 滞留于 `ngx_lua_ctx_tables` 直至 `r->pool` 销毁 |
| `ngx.req.set_uri(uri, true)` | `ngx_http_lua_handle_rewrite_jump`（`src/ngx_http_lua_util.c:2817`）重置 `ctx_ref = LUA_NOREF` | 重走 `find_config` 后拿到新空表 | 旧表滞留至 `r->pool` 销毁 |
| `ngx.location.capture` 子请求 | `ngx_http_lua_subrequest.c:612-637` 为子请求分配独立 `sr_ctx` | 默认完全隔离；仅显式传 `{ ctx = t }` 时共享表 `t` | 随各自请求池销毁 |

![ngx.ctx引用槽位分配、SSL继承与重定向清空](assets/17-openresty-worker-vm-lifecycle/fig-07.svg)

需看清两重后果：第一，重定向瞬间旧表并未释放，仍锚定在 `ngx_lua_ctx_tables` 直至整条请求 `r->pool` 销毁；第二，路由 ID 或租户元数据只存 `ngx.ctx` 时，上游超时触发 `error_page` 即致收尾 `log_by_lua*` 读到空表。跨重定向轻量标量落入 `http` 块预声明的 `ngx.var.<name>`（存于 `r->variables`，不随 `r->ctx` 清零）；搬运复杂表可用 `lua-resty-ctxdump`，但须封装确保 `stash` 与 `apply` 成对执行防模块表泄漏。

### 4.3 `_G` 全局写守卫的盲区与 `package.loaded` 跨请求污染

`ngx_http_lua_inject_global_write_guard`（`src/ngx_http_lua_util.c:882-925`）[[4]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c) 给 `_G` 挂了 `__newindex`，在非初始化阶段写入漏写 `local` 的全局变量时输出 `writing a global Lua variable` 告警。但它有两大盲区：

1. **只拦新增键，不拦覆写**：Lua `__newindex` 仅在键不存在时触发，一旦键在 `init_by_lua*` 或首条请求中写入过，后续百万次并发覆写不再打印任何告警。
2. **对 `package.loaded` 模块表与模块级 upvalue 完全失明**：`lua_code_cache on` 下，`require` 模块表永驻 `registry._LOADED`。把请求态写入模块顶层 `local` 变量或 `M.<field>`，跨越 cosocket `yield` 即发生串单：

```text
-- 反模式示意：auth_mod.lua 将请求态置于模块级 upvalue，跨 yield 即串单
local current_user     -- 整个 Worker 共享同一 upvalue 槽位
local M = {}

function M.handle()
    current_user = ngx.var.http_x_user    -- [T1] 请求 A 写入 "alice"
    local ok = redis_cli:get("quota")     -- [T2] 请求 A cosocket yield 挂起
                                          -- [T3] 请求 B 接管 Worker，覆写 current_user = "bob"
                                          -- [T4] 请求 A 收到回包恢复
    ngx.say("hello, ", current_user)      -- [T5] 请求 A 读到 "bob"，发生跨请求数据泄漏
end
```

若以 `request_id` 为键写入无界模块表且在异常或 `ngx.exit` 分支漏删，因 `package.loaded` 为永驻 GC 根，表会持续膨胀直至 OOM。Worker 内跨请求缓存统一采用有界容量加 TTL 的 `resty.lrucache`，跨 Worker 一致数据采用 `lua_shared_dict` 或 `mlcache` 两级缓存。

![OpenResty状态作用域选型与跨请求污染防线](assets/17-openresty-worker-vm-lifecycle/fig-08.svg)

### 4.4 `ngx.timer.at` 脱离请求、双配额限制与 `running_timers` 静默丢弃

`ngx.timer.at` 与 `ngx.timer.every`（`src/ngx_http_lua_timer.c`）[[16]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_timer.c) 脱离原请求运行，却与全 Worker 共享 VM 与连接槽位，受四道门禁约束：

1. **创建期配额（`lua_max_pending_timers`，默认 1,024）**：拒绝 `EXIT_WORKER`；超限时显式返回 `nil, "too many pending timers"` 供调用方降级。通过后建独立协程锚定于 `coroutines_key`，`lua_xmove` 搬移闭包与显式参数（不可访问原请求 `ngx.ctx`/`ngx.var`/`ngx.req`）。
2. **到期运行配额（`lua_max_running_timers`，默认 256）静默丢弃**：红黑树到期进入 `ngx_http_lua_timer_handler`（`src/ngx_http_lua_timer.c:556-563`），超限时格式化告警串并 `goto failed`（第 695–713 行统一打 `ALERT` 日志并销毁协程）：

```c
/* lua-nginx-module/src/ngx_http_lua_timer.c:556-563 精简主干 */
if (lmcf->running_timers >= lmcf->max_running_timers) {
    p = ngx_snprintf(errbuf, NGX_HTTP_LUA_TIMER_ERRBUF_SIZE - 1,
                     "%i lua_max_running_timers are not enough",
                     lmcf->max_running_timers);
    *p = '\0';
    errmsg = (const char *) errbuf;
    goto failed;  /* 跳至 695 行打 ALERT 日志并销毁协程，用户 Lua 回调一次都不会执行 */
}
```

   该配额由全 Worker 插件共享，单慢任务占满即连带静默丢弃健康定时器，且回调内扣减计数或释放锁的逻辑永不运行。
3. **假连接消耗 `worker_connections`**：通过双配额后，`ngx_http_lua_create_fake_connection` 从 `ngx_cycle->free_connections` 借走真实槽位（`fd = -1`）。盲目拉大 `lua_max_running_timers` 而未扩容 `worker_connections`，会在高峰期反挤前端客户端建连。
4. **哨兵连接与 `premature` 优雅退出**：`lmcf->watcher`（`fd = -2`）在优雅退出且业务请求排空时触发 `ngx_http_lua_abort_pending_timers`，以 `premature = true` 提前唤醒全部未到期定时器。周期回调首行检查 `if premature then return end`，防老代 Worker 卡死 `shutting down`。

---

## 5. 典型故障与公开事故：生命周期错位、配额雪崩与缓存误用

### 5.1 【公开事故】Kong Gateway `error_page` 内部重定向清空 `ngx.ctx` 致超时日志静默丢失（Kong `#3193` & `lua-nginx-module#1057`，2017–2018）

- **事故背景与影响**：2017–2018 年，多个 Kong Gateway 集群发现正常请求与上游 500 均可被 `file-log`/`http-log`/`datadog`/`statsd` 记录，唯独上游连接或读取超时（`502`/`504`）时，全部日志插件静默跳过、告警无波澜 [[27]](https://github.com/Kong/kong/issues/3193)。
- **一手根因拆解**：根因源自 `openresty/lua-nginx-module#1057` 记录的 Nginx 内部重定向语义 [[26]](https://github.com/openresty/lua-nginx-module/issues/1057)。`access_by_lua*` 将路由 `ngx.ctx.api` 及插件表写入 `ngx.ctx`；上游超时命中 `error_page 500 502 503 504 = @kong_error_handler` 后，`ngx_http_internal_redirect` 调用 `ngx_memzero(r->ctx, ...)` 清零上下文；进入 `log_by_lua*` 时 `ngx.ctx` 变为空表，Kong 见 `ngx.ctx.api == nil` 跳过全部日志插件，旧表则滞留于 `ngx_lua_ctx_tables` 直至 `r->pool` 销毁。
- **修复路径与工程教训**：Kong 经 PR `#3533` 及 PDK 重构避开关键超时路径的默认重定向，并借 `ngx.var` 保留路由标识。凡配置 `error_page`/`try_files`/`ngx.exec` 的网关，上线前均需注入 502/504 验证 `log_by_lua*`；使用 `lua-resty-ctxdump` 须封装成对 `stash`/`apply` 防泄漏。

### 5.2 【公开事故】Apache APISIX 慢日志后端打满 `lua_max_running_timers` 触发静默丢弃并永久锁死同 Worker 全部日志插件（`apache/apisix#14204`，2026）

- **事故背景与影响**：2026 年 11 月公开于 Apache APISIX 3.18.0/3.19.0 集群（`apache/apisix#14204`）[[28]](https://github.com/apache/apisix/issues/14204)。同一 Worker 并行慢 `http-logger`（3 s 超时、`batch_max_size = 1`）与健康 `udp-logger`；HTTP 收集端变慢后，不仅 `http-logger` 断流，同 Worker 健康 `udp-logger` 也永久停摆且恢复后无法自愈，直至 `reload` 或重启。
- **一手根因拆解**：日志插件共用 `batch-processor.lua`，每满一批累加 `pending_entries`（上限 8,192）并派发 `ngx.timer.at(0, flush_callback)`，依赖回调结束时扣减计数。APISIX 设 `lua_max_running_timers = 4096`，按利特尔法则与 `calc/17.py` 复算，3 s 超时加 `batch_max_size = 1` 的单 Worker 饱和线为：

$$
\text{RPS}_{\text{sat}} = \frac{4,096}{3\text{ s}} \times 1 \approx 1,365.3\text{ req/s}
$$

  单 Worker 达 1,400 req/s 时，在途定时器需求达 4,200 > 4,096，每秒 34.7 条撞上 `ngx_http_lua_timer.c:556-563` 跳转 `goto failed` 静默丢弃，`flush_callback` 永不执行。1,400 req/s 下 236.3 s（2,000 req/s 下仅 12.9 s）即永久钉死 8,192 上限，且 4,096 全 Worker 共享槽位被占满后连带挤死健康的 `udp-logger`。
- **修复路径与工程教训**：对应修复提案（`apache/apisix#14208`，截至 2026-12 仍处于 Open 状态）并非修改 `batch_max_size` 或改单消费者，而是记录每个已调度批次的时间戳并增设一条 Worker 级 `ngx.timer.every()` 周期清扫器（利用 `ngx.timer.every` 先续约下一次触发再校验 `max_running_timers` 的特性），将超期未启动的被弃批次补计为已丢弃并重建失落的缓冲定时器，使积压计数在压力消退后自动恢复；工程侧同时可将 `batch_max_size` 调大至 64（1,400 req/s 在途定时器降至 65.6 个、饱和线升至 87,381.3 req/s）或改用单长驻消费者定时器，绝不把共享计数扣减或锁释放唯一寄托在可能被静默丢弃的定时器回调上。

### 5.3 【公开事故】`lua_code_cache off` 触发 `server_rewrite_by_lua*` 错取全局 VM 500 崩溃与 Kong `nobody` 重跑 `init_by_lua` 权限拒绝（`lua-nginx-module#2531` 2026 & Kong `#8230` 2021）

- **事故背景与影响**：`lua_code_cache off` 在两起公开事故中分别暴露源码缺陷与降权身份冲突。2026 年 10 月 `openresty/lua-nginx-module` PR `#2531` [[29]](https://github.com/openresty/lua-nginx-module/pull/2531) 揭示 `server_rewrite_by_lua*` 关闭缓存访问 `ngx.ctx` 或挂起恢复直接报 500（`attempt to index field 'ctx' (a nil value)`）；`Kong/kong#8230` [[30]](https://github.com/Kong/kong/issues/8230) 配置 `nginx_http_lua_code_cache = off` 后每条请求报 500，日志先报 `failed to read config file: .../servroot/.kong_env: Permission denied`，随即触发 `init_by_lua error: .../kong/conf_loader/init.lua:...: attempt to index local 'file_conf' (a nil value)`。
- **一手根因拆解**：对照 `v0.10.31` 源码 `src/ngx_http_lua_server_rewriteby.c:40-58` [[18]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_server_rewriteby.c)：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_server_rewriteby.c:40-58 */
L = ngx_http_lua_get_lua_vm(r, NULL);   /* 缺陷：ctx 尚为 NULL，提前取回了全局 lmcf->lua */
...
ctx = ngx_http_get_module_ctx(r, ngx_http_lua_module);
if (ctx == NULL) {
    ctx = ngx_http_lua_create_ctx(r);   /* lua_code_cache off 在此新建请求专属 VM (ctx->vm_state) */
}
```

  关闭缓存后协程跑在全局 `L`，而 `resty.core` 与恢复回调读取新建的 `ctx->vm_state->vm`，注册表错位拿到 `nil`（PR `#2531` 将取 `L` 移至 `create_ctx` 之后修复）。Kong `#8230` 则是 `ngx_http_lua_create_ctx` 每请求在已降权的 `nobody` Worker 重跑 `init_by_lua*`，无权读取 root 专属 `0600` `.kong_env`。
- **修复路径与工程教训**：CI 门禁强制锁定 `lua_code_cache on`，开发热更统一走快速 `openresty -s reload` 或独立容器。

![三起OpenResty运行时公开事故根因与防线对照](assets/17-openresty-worker-vm-lifecycle/fig-09.svg)

### 5.4 【示意】16-Worker OpenResty 边缘网关的容量、缓存与定时器联合核算

> 以下为按机制构造的示意场景，数字为算例，全部计算可由 `calc/17.py` 一键复现。

设想一台 16 核边缘 API 网关节点部署 OpenResty（`worker_processes 16`、`worker_connections 8192`、`openresty/luajit2` GC64），上线前做四维核算：

1. **CoW 页分裂与 `SIGHUP` 核算**：若 `init_by_lua*` 预载 20 MiB 路由 Lua 表（5,120 页、约 327,680 个 `GCobj`），首轮 GC 后 16 Worker 私有 RSS 膨胀 16 倍至 320 MiB（净增 300 MiB），`SIGHUP` 双代 32 进程并存峰值达 640 MiB；改为 20 MiB 路由落 `lua_shared_dict` 加单 Worker 有界 `resty.lrucache` 后跨进程仅占单份。
2. **协程池与万级并发核算**：单 Worker 维持 10,000 条挂起长连接仅耗 4.88 MiB（每协程 512 B）；默认 1,024 槽协程池仅增 536 KiB/Worker（16 Worker 合计 8.38 MiB），覆盖短请求零分配复归。
3. **代码缓存 CPU 核算**：一条 1,000 req/s 调试路由（单 Worker 62.5 req/s）误开 `lua_code_cache off`，按单请求 4.5 ms 对比 0.045 ms 算，仅此路由便吃掉每核 28.12% CPU（单核极限 222.2 req/s）；恢复开启后仅占 0.28% CPU（单核极限 22,222.2 req/s，百倍差距）。
4. **定时器与 `worker_connections` 联动核算**：单 Worker 1,400 req/s 遇日志后端 3 s 超时，对照三档配置：
   - 默认 `lua_max_running_timers 256` 加 `batch_max_size = 1`：饱和线仅 85.3 req/s，100 req/s 在 558.5 s 内卡死 8,192 缓冲；
   - 拉大至 `4096` 仍用 `batch_max_size = 1`：1,400 req/s 需 4,200 并发，236.3 s 锁死（2,000 req/s 仅 12.9 s）；且扣除高峰 3,000 客户端与 1,500 上游连接后，`worker_connections 8192` 仅剩 3,692 槽（小于 4,096），定时器会先一步打爆连接池；
   - 改为 `batch_max_size = 64` 配单长驻消费者：1,400 req/s 仅 21.88 批/秒，3 s 超时在途仅 65.6 个、饱和线达 87,381.3 req/s，远离丢弃与连接池挤兑。

---

## 6. 生产治理与线上诊断 Runbook

下列 12 条检查项可直接纳入发布前 CI 门禁与线上应急排障：

- [ ] **CI 锁定 `lua_code_cache on` 并补真实启动冒烟**：扫描 `nginx.conf` 拦截 `lua_code_cache off`；因 `openresty -t` 跳过 `init_by_lua*`，沙盒拉起真实进程冒烟提前捕获初始化异常。
- [ ] **按 $`2 W \times M`$ 核算 `init_by_lua*` 内存并迁出静态大表**：抓 `/proc/<pid>/smaps_rollup` 核验 `Pss` 与 `Private_Dirty`；超数十 MiB 只读大表迁入 `lua_shared_dict` 或只读 mmap FFI 池，并留 `SIGHUP` 双代余量。
- [ ] **多 Worker 后台轮询加单实例门禁**：`init_worker_by_lua*` 外部拉取任务经 `ngx.worker.id() == 0` 或特权代理限单进程执行，借 `lua_shared_dict` 分发，免 N 倍放大上游压力。
- [ ] **确认 `HAVE_LUA_RESETTHREAD` 并按并发调优协程池**：核对 `openresty -V` 基于 `openresty/luajit2`；高并发短连接节点按每 1,024 槽 536 KiB 成本上调 `lua_thread_cache_max_entries`。
- [ ] **核对 `rewrite`/`access`/`log` 实际顺序与内容源唯一性**：确认 `memmove` 自后移符合鉴权先后；禁同 `location` 混写 `content_by_lua*` 与 `proxy_pass`；`log_by_lua*` 写入的 `ngx.var` 须在 `http` 块预声明。
- [ ] **审计 8 个非挂起同步上下文耗时与零阻塞**：采集 Worker 火焰图并查 `API disabled in the context of`；为 `filter`/`balancer`/`log` 设微秒级预算，防慢正则与无界 `body_filter` 拼接冻结循环。
- [ ] **区分 `malloc_trim` 与 `lj_alloc` 定位 RSS 增长**：对比 `collectgarbage("count")` 与 `/proc/<pid>/smaps`；仅 C 堆碎片明显时调 `lua_malloc_trim`（默认 1,000），Lua 堆增长直查 GC 根。
- [ ] **为内部重定向路由建 502/504 超时回归用例**：注入超时验证 `r->ctx` 清零后 `log_by_lua*` 仍可经 `ngx.var` 取路由与租户标识；用 `ctxdump` 强制封装成对 `stash`/`apply`。
- [ ] **TLS 握手期 `ngx.ctx` 实行只读不可变约束**：`ssl_*_by_lua*` 仅写入不可变标量，禁 HTTP 阶段修改经 `__index` 继承的嵌套子表防 Keep-Alive 串单。
- [ ] **`_G` 写守卫告警设为 P1 并静态扫描模块 upvalue**：零容忍 `writing a global Lua variable`；拦 `require` 模块顶层表请求期写操作，跨请求缓存改用有界 `resty.lrucache` 或 `lua_shared_dict`。
- [ ] **联立核算 `worker_connections` 与 `lua_max_running_timers`**：验证 `peak_client_conns + peak_upstream_conns + lua_max_running_timers < worker_connections` 并留 20% 余量；日志上报配 `batch_max_size`（64–256）或单长驻消费者。
- [ ] **监控定时器双配额与 `premature` 秒级退场**：接入 `running_count()`、`pending_count()` 与 `lua_max_running_timers are not enough` 告警；周期定时器首行 `if premature then return end`，绝不把计数扣减或锁释放唯一绑在定时器回调。

---

## 参考文献

[1] lua-nginx-module v0.10.31, `ngx_http_lua_common.h` — 缓存键、19 上下文与 47 位掩码 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_common.h)
[2] lua-nginx-module v0.10.31, `ngx_http_lua_module.c` — 阶段注册、`log` index 0 与默认配额 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)
[3] lua-nginx-module v0.10.31, `ngx_http_lua_util.h` — `YIELDABLE`、请求 VM 与 `exdata` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h)
[4] lua-nginx-module v0.10.31, `ngx_http_lua_util.c` — `init_vm`、协程池、写守卫与 `handle_exec` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)
[5] lua-nginx-module v0.10.31, `ngx_http_lua_initby.c` — `init_by_lua*` 加载与收尾 GC (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_initby.c)
[6] lua-nginx-module v0.10.31, `ngx_http_lua_initworkerby.c` — `HELPER` 销毁 VM 与假请求 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_initworkerby.c)
[7] lua-nginx-module v0.10.31, `ngx_http_lua_exitworkerby.c` — `exit_worker` 钩子上下文 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_exitworkerby.c)
[8] lua-nginx-module v0.10.31, `ngx_http_lua_api.c` — `shm` 就绪后延迟执行 `init_handler` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_api.c)
[9] lua-nginx-module v0.10.31, `ngx_http_lua_cache.c` — `code_cache_key` 与 `rawgeti` 快路径 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_cache.c)
[10] lua-nginx-module v0.10.31, `ngx_http_lua_clfactory.c` — 闭包工厂与 `OPENRESTY_LUAJIT` 直载 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_clfactory.c)
[11] lua-nginx-module v0.10.31, `ngx_http_lua_ctx.c` — `ngx.ctx` FFI、`r->pool`/`c->pool` 与 SSL 继承 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_ctx.c)
[12] lua-nginx-module v0.10.31, `ngx_http_lua_rewriteby.c` — `rewrite_by_lua*` 自后移 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_rewriteby.c)
[13] lua-nginx-module v0.10.31, `ngx_http_lua_accessby.c` — `access_by_lua*` 停于 `next - 2` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_accessby.c)
[14] lua-nginx-module v0.10.31, `ngx_http_lua_contentby.c` — `content_by_lua*` 入口协程调度 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_contentby.c)
[15] lua-nginx-module v0.10.31, `ngx_http_lua_logby.c` — `log_by_lua*` 同步调用与 `malloc_trim` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_logby.c)
[16] lua-nginx-module v0.10.31, `ngx_http_lua_timer.c` — 定时器双配额、`goto failed` 与 `watcher` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_timer.c)
[17] lua-nginx-module v0.10.31, `ngx_http_lua_control.c` — `ngx.exec`/`redirect`/`exit` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_control.c)
[18] lua-nginx-module v0.10.31, `ngx_http_lua_server_rewriteby.c` — `v0.10.31` VM 取序缺陷现场 (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_server_rewriteby.c)
[19] lua-nginx-module v0.10.31, `ngx_http_lua_ssl_certby.c` — SSL 钩子与 `TODO code_cache off` (https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_ssl_certby.c)
[20] openresty/luajit2 v2.1-20261117, `lj_api.c` — `lua_resetthread` 协程复归实现 (https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)
[21] openresty/luajit2 v2.1-20261117, `lj_gc.h` — `GCHeader.marked` 就地三色翻转宏 (https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_gc.h)
[22] openresty/luajit2 v2.1-20261117, `lj_obj.h` — `GCHeader` 与 GC64 112 B `lua_State` (https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_obj.h)
[23] openresty/lua-resty-core, `lib/resty/core/ctx.lua` — `ngx_lua_ctx_tables` 与 SSL 继承 (https://github.com/openresty/lua-resty-core/blob/master/lib/resty/core/ctx.lua)
[24] Yichun Zhang, *OpenResty Process Model* (2026) — GC 拆裂 CoW（8×20 MB）与 `SIGHUP` 换手 (https://blog.openresty.com/en/openresty-worker-process/)
[25] OpenResty Official Blog, *OpenResty Execution Phases* (2026) — 阶段执行顺序与限制 (https://blog.openresty.com/en/openresty-execution-phases/)
[26] lua-nginx-module Issue #1057 (2017) — *ngx.ctx dereferenced on internal redirect* (https://github.com/openresty/lua-nginx-module/issues/1057)
[27] Kong Issue #3193 (2018) — *Upstream timeout errors not logged by logging plugins* (https://github.com/Kong/kong/issues/3193)
[28] Apache APISIX Issue #14204 (2026) — *batch-processor wedges when running timers saturate* (https://github.com/apache/apisix/issues/14204)
[29] lua-nginx-module PR #2531 (2026) — *server_rewrite_by_lua* VM mismatch on code_cache off* (https://github.com/openresty/lua-nginx-module/pull/2531)
[30] Kong Issue #8230 (2021) — *lua_code_cache=off Permission denied on `.kong_env`* (https://github.com/Kong/kong/issues/8230)

---

上一篇：[LJT-16｜FFI 跨语言与 C 类型系统｜FFI C 调用 ABI、JIT 内联消除封箱与 C Callback 性能陷阱](./16-ffi-ccall-callbacks-jit-inlining.md) · [目录](./README.md) · 下一篇：[LJT-18｜OpenResty 生产运行时与线上诊断｜ngx.thread 轻线程、Cosocket 非阻塞 epoll 调度与连接池保活](./18-openresty-light-threads-cosocket.md)
