# LJT-18｜OpenResty 生产运行时与线上诊断｜ngx.thread 轻线程、Cosocket 非阻塞 epoll 调度与连接池保活

> 单线程事件驱动的 Nginx Worker 内，传统 C 回调会撕裂业务逻辑，同步阻塞调用则会卡死整颗 OS 线程。OpenResty 以三层机制弥合了同步写法与非阻塞并发：`ngx.thread` 以 720 B 协程上下文受事件循环直驱，Cosocket 将 `NGX_AGAIN` 自动译为 `epoll` 注册、定时器挂载与 `lua_yield(L, 0)` 让出，`setkeepalive` 连接池在每 Worker 私有注册表内复用热连接并支持 `backlog` 排队。其硬边界同样清晰：多轻线程共享请求态竞态、TCP 全双工与 UDP 单槽差异、跨 Worker 池不共享的乘数放大，以及非可让出阶段对 Cosocket 与 `ngx.sleep` 的静态封锁。

## 导读 · 先给结论

[LJT-17](./17-openresty-worker-vm-lifecycle.md) 拆解了 OpenResty Worker 的多进程单 VM 骨架与 `ngx.ctx` 隔离。当单请求需并发扇出多路下游、维持全双工连接或在同步阶段做异步上报时，吞吐与尾延迟取决于 `lua-nginx-module` 的轻线程调度器、Cosocket 引擎与连接池状态机。

对照 `openresty/lua-nginx-module` `v0.10.31`（commit `4b21d8f5fd`）、`openresty/luajit2` `v2.1-20261117` 源码与 `calc/18.py` 复算结果，核心结论如下：

- **轻线程以 720 B 换取事件循环直驱并发**：GC64 协程占 496 B（112 B `lua_State` + 48 槽 384 B 初始栈），叠加 LP64 224 B `ngx_http_lua_co_ctx_t` 共 720 B，仅为 Linux 8 MiB `pthread` 栈的 1/11,650.8；`spawn` 将父协程入队 `posted_threads` 后先跑子线程，父未等先入 `ZOMBIE`；`lua_resetthread` 缓存（默认 1,024 槽，496.0 KiB）仅复用入口 `entry_co_ctx`。
- **Cosocket 用 `EAGAIN` + `lua_yield(L, 0)` 守住吞吐**：遇 `NGX_AGAIN` 挂接读写事件与超时定时器让出，`epoll` 就绪后经 `ngx_http_lua_socket_tcp_handler` 唤醒 `ngx_http_lua_run_thread` 执行 `lua_resume`。20 ms RTT、250 us CPU 下，16 Worker 非阻塞上限达 64,000 req/s，阻塞 C 调用则塌至 790.1 req/s（81.0 倍）；TCP 分离 `read_co_ctx`/`write_co_ctx` 支持双轻线程全双工（4 帧 15 ms RTT 从 60 ms 降至约 18 ms），UDP 单槽报 `socket busy`。
- **连接池按 Worker 隔离，需平衡 `TIME_WAIT` 与上游配额**：`ngx_http_lua_socket_pool_t` 单次 `lua_newuserdata` 分配头、对齐键与 `pool_size` 个 216 B 槽位（默认 30 槽占 6,599 B），以 LIFO 复用 `cache`。无保活时单节点 10,000 req/s 在 60 s 积压 600,000 条 `TIME_WAIT`（21.3 倍于 28,232 临时端口）并耗 12.00 核 TLS 1.3 CPU；99.5% 复用可压至 3,000 条与 0.06 核。跨 Worker 隔离使 10 节点 × 16 Worker × `pool_size = 100` 达 16,000 连接，需按 Little 定律收敛并防范 `v0.10.31` `backlog` 丢唤醒与抢占溢出（PR `#2542`/`#2544`）。
- **19 位掩码上下文仅 11 个可让出，高频卸荷忌逐请求建定时器**：`NGX_HTTP_LUA_CONTEXT_YIELDABLE` 涵盖 11 个协程阶段；其余 8 个同步阶段及 Master `init_by_lua*` 走 `lua_pcall`，禁调 Cosocket 与 `ngx.sleep`。低频控制面可用 `ngx.timer.at(0, ...)`，高频日志应走 Worker 环缓 + 单 `ngx.timer.every` / `resty.semaphore` 批冲刷，避开默认 256 运行 / 1,024 排队限额。
- **并发共享态与协议边界主导线上事故**：父子轻线程并发 `ngx.req.read_body()` 覆写 `ctx->downstream` 致 `SIGSEGV`（`#2449`）；TLS 1.3 `NewSessionTicket` 曾致 `setkeepalive()` 误报 `connection in dubious state`（PR `#2356`）；`backlog` 单计数器竞态在单 Worker `pool_size = 100, backlog = 500` 下飙至 310–536 连接，2026-11 PR `#2544` 以所有权直接移交收口。

![同步写法跑非阻塞：轻线程、Cosocket与连接池演进](assets/18-openresty-light-threads-cosocket/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | `ngx.thread` 轻线程：布局、`spawn`/`wait`/`kill`、五态机与协程透传边界 | `common.h`、`uthread.c`、`coroutine.c`、`util.c`、`lj_api.c` | `fig-02`、`fig-03` |
| 第 2 章 | Cosocket 非阻塞 `epoll`：建连、读写唤醒、全双工、UDP 单槽与 `sleep`/`semaphore` | `socket_tcp.{h,c}`、`socket_udp.h`、`sleep.c`、`semaphore.c` | `fig-04`、`fig-05` |
| 第 3 章 | 连接池 `setkeepalive`：`socket_pool_t`、`backlog`、清理与跨 Worker 放大 | `socket_tcp.{h,c}`、`ngx_http_lua_module.c` | `fig-06`、`fig-07` |
| 第 4 章 | 不可 yield 边界：19 上下文、`lua_pcall`、`ngx.timer.at(0)` 与批冲刷 | `util.h`、`timer.c`、`module.c` | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 8 节点 16 Worker 网关治理示意算例 | `#2449`、`#2356`、`#2542/#2544`、`calc/18.py` | `fig-09` |
| 第 6 章 | 12 条轻线程、Cosocket 与连接池生产治理 Runbook 清单 | 竞态护栏、池容量公式、定时器监控 | 12 条检查项 |

---

## 1. ngx.thread 轻线程调度模型：entry_co_ctx、五态迁移与原生协程边界

Nginx 采用每核单进程非阻塞事件循环，单 Worker 任意时刻只执行一段代码。OpenResty 在 LuaJIT 协程（`lua_State`）之上构建了由 Nginx 事件循环直驱的协作式轻线程调度器，让单请求以同步风格并发访问多路下游 [[1]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_common.h) [[3]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_uthread.c) [[16]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/README.markdown)。

### 1.1 `ngx_http_lua_ctx_t`、`ngx_http_lua_co_ctx_t` 布局与内存成本

每条进入可让出阶段的请求在 `r->pool` 上分配 `ngx_http_lua_ctx_t`（`src/ngx_http_lua_common.h:628-746`），其轻线程状态枚举与 `ngx_http_lua_co_ctx_t` 核心字段如下：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_common.h:535-626 节选 */
typedef enum {
    NGX_HTTP_LUA_CO_RUNNING   = 0, /* 运行中或等待 I/O 事件 */
    NGX_HTTP_LUA_CO_SUSPENDED = 1, /* 新建或 coroutine.yield 挂起 */
    NGX_HTTP_LUA_CO_NORMAL    = 2, /* coroutine.resume 切入子协程 */
    NGX_HTTP_LUA_CO_DEAD      = 3, /* 已终止且回收 */
    NGX_HTTP_LUA_CO_ZOMBIE    = 4, /* 子轻线程先完，待父 wait */
} ngx_http_lua_co_status_t;

struct ngx_http_lua_co_ctx_s {
    void                           *data;       /* Cosocket / 信号量 / r */
    lua_State                      *co;         /* LuaJIT 协程 */
    ngx_http_lua_co_ctx_t          *parent_co_ctx;
    ngx_http_lua_posted_thread_t   *zombie_child_threads;
    ngx_http_cleanup_pt             cleanup;    /* 异步操作取消回调 */
    ngx_event_t                     sleep;      /* ngx.sleep / semaphore 定时器 */
    ngx_queue_t                     sem_wait_queue;
    int                             co_ref;     /* 注册表引用防 GC */
    unsigned                        waited_by_parent:1, co_status:3,
                                    is_uthread:1, thread_spawn_yielded:1,
                                    is_wrap:1, propagate_error:1;
};
```

四处底层实现决定了轻线程的开销边界：

1. **内嵌入口槽与 `exdata2` 常数时间查表**：入口轻线程内嵌为 `ctx->entry_co_ctx`；用户协程从 `ctx->user_co_ctx`（每块 4 槽 `ngx_list_t`）取槽 [[6]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)。`openresty/luajit2` 在 `lua_State` 尾部扩展 `exdata`/`exdata2`（`src/lj_api.c:1344-1352`）[[15]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)，由 `ngx_http_lua_attach_co_ctx_to_L()` 挂载 `coctx` 指针，令事件唤醒与 `wait`/`kill` 的上下文查找从链表遍历降为 $`O(1)`$ [[5]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h)。
2. **单轻线程总占 720 B**：LP64 + GC64 下，`lua_State` 为 112 B，`lj_state_new()` 初始化 $`2 \times 20 + (5 + 3) = 48`$ 槽 `TValue` 栈（384 B），合 496 B；加 LP64 下 224 B `ngx_http_lua_co_ctx_t`（含 104 B `ngx_event_t`），单条轻线程仅 720 B（`calc/18.py`），比 8 MiB Linux `pthread` 栈轻 11,650.8 倍。`posted_threads` 与 `zombie_child_threads` 节点各占 16 B。
3. **注册表锚定防 GC**：LuaJIT GC 不可见 C 侧 `coctx->co` 裸指针，创建函数经 `luaL_ref()` 将轻线程锚定在注册表 `ngx_http_lua_coroutines_key` 下并记录 `co_ref`，确保 `epoll` 挂起期不被增量 GC 误清。
4. **`lua_resetthread` 缓存只回收入口轻线程**：`lua_resetthread(L, th)`（`src/lj_api.c:1188-1216`）重置协程栈并关闭开放 upvalue，默认 `lua_thread_cache_max_entries = 1024`（满载 496.0 KiB）[[13]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)。但 `ngx_http_lua_del_thread()`（`src/ngx_http_lua_util.c:462-484`）仅在 `coctx->co == ctx->entry_co_ctx.co` 时回收入缓存，`spawn` 出的子轻线程退出时走 `luaL_unref()` 交 GC 回收，高 QPS 下仍需节制派生数。

### 1.2 `ngx.thread.spawn`、`wait`、`kill` 与 `posted_threads` 就绪链表

`src/ngx_http_lua_uthread.c` 定义了三条核心原语：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_uthread.c:69-100 精简 */
ngx_http_lua_coroutine_create_helper(L, r, ctx, &coctx, &co_ref);
if (n > 1) { lua_replace(L, 1); lua_xmove(L, coctx->co, n - 1); }
coctx->co_ref = co_ref; coctx->is_uthread = 1; ctx->uthreads++;
coctx->co_status = NGX_HTTP_LUA_CO_RUNNING;
ctx->co_op = NGX_HTTP_LUA_USER_THREAD_RESUME;

ctx->cur_co_ctx->thread_spawn_yielded = 1;
ngx_http_lua_post_thread(r, ctx, ctx->cur_co_ctx); /* 父排入 posted_threads */
coctx->parent_co_ctx = ctx->cur_co_ctx;
ctx->cur_co_ctx = coctx;                           /* 立刻切换至子线程 */
ngx_http_lua_attach_co_ctx_to_L(coctx->co, coctx);
return lua_yield(L, 1);                            /* 栈顶留存子线程句柄 */
```

- **抢先执行（`spawn`）**：父协程尾插 `ctx->posted_threads` 并携句柄 `lua_yield(L, 1)`，外层 `ngx_http_lua_run_thread()` 见 `USER_THREAD_RESUME` 立即同循环 `lua_resume()` 子线程；子线程首次 I/O 让出或结束返回 `NGX_AGAIN` 后，`ngx_http_lua_run_posted_threads()` 弹出父协程并由 `thread_spawn_yielded == 1` 置 `nrets = 1` 交还句柄。
- **竞速等待与 Issue `#1439` 陷阱（`wait`）**：`ngx_http_lua_uthread_wait()`（`lines 105-199`）校验目标均为直系 `is_uthread`；遇 `ZOMBIE` 立刻 `lua_xmove` 返回值、`del_thread` 回收并同步返回；全为 `DEAD` 返 `nil, "already waited or killed"`；否则对每个活子线程置 `waited_by_parent = 1` 并 `lua_yield(L, 0)`。按 Issue `#1439` [[22]](https://github.com/openresty/lua-nginx-module/issues/1439)，`wait(t1, t2)` 在 `t1` 先完唤醒父协程时不会清零 `t2->waited_by_parent`——若父协程转而调 `ngx.sleep(3)` 或 Cosocket 读，`t2` 结束时调度器会强行 `xmove` 其返回值提前唤醒父协程（`sleep(3)` 仅 0.147 s 便返回 `t2` 结果）。多路 `wait` 拿到首个结果后，应对剩余线程继续 `wait` 或 `ngx.thread.kill()`。
- **取消与护栏（`kill`）**：`ngx_http_lua_uthread_kill()`（`lines 203-275`）拦截非用户线程（`not user thread`）、非直系父协程（`killer not parent`）、含未决子请求（`pending_subreqs > 0` 返 `pending subrequests`）及已终止线程（`ZOMBIE` 清理后返 `already terminated`，`DEAD` 返 `already waited or killed`）；对活子线程先调 `ngx_http_lua_cleanup_pending_operation()` 撤除定时器/信号量/Cosocket 回调再摘除引用。

### 1.3 `ngx_http_lua_run_thread` 调度心脏与五态状态机

阶段入口、`epoll` 就绪、`ngx.sleep` 与信号量唤醒全部汇入 `ngx_http_lua_run_thread()`（`src/ngx_http_lua_util.c:1120-1713`）：

```text
ngx_http_lua_run_thread(vm, r, ctx, nrets):
  if cur_co_ctx->thread_spawn_yielded: thread_spawn_yielded = 0; nrets = 1
  for (;;):
      rv = lua_resume(orig_coctx->co, nrets)
      case LUA_YIELD:
        if uri_changed / exited / exec_uri -> 跳转或终结
        NOP                -> cur_co_ctx = NULL; return NGX_AGAIN      // I/O 挂起
        USER_THREAD_RESUME -> nrets = top(cur) - 1; continue           // 抢先子线程
        USER_CORO_RESUME   -> xmove(parent -> child); continue         // 切入子协程
        USER_CORO_YIELD    -> 轻线程有 posted 则 post(cur)+NGX_AGAIN；协程 xmove 回父
      case 0 (正常结束):
        cleanup_pending_operation(cur); co_status = DEAD; 清理 zombie 子链表
        entry: del_thread(entry); uthreads > 0 ? NGX_AGAIN : goto done
        uthread: 父活且 waited_by_parent -> xmove 并 continue 唤醒父
                 父活未 wait -> push true, 入 parent->zombie_child_threads, 置 ZOMBIE
                 父已死 -> del_thread, uthreads--, 全完 -> goto done
      case LUA_ERR*:
        uthread 且父活 -> 经 waited_by_parent 或 ZOMBIE 返 false, err；entry -> 500
```

![轻线程五态迁移：从挂起调度到僵尸态回收](assets/18-openresty-light-threads-cosocket/fig-02.svg)

对照 `fig-02` 有三条核心语义：第一，入口轻线程正常结束但 `ctx->uthreads > 0` 时请求不截断，返回 `NGX_AGAIN` 等全部子线程退出再发 `last_buf` [[2]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_uthread.h)，唯入口报错或 `ngx.exit()` 调 `finalize_threads()` 强清子线程；第二，长连接循环里只 `spawn` 不 `wait` 会令 `ZOMBIE` 线性堆积；第三，`ngx_http_lua_run_posted_threads()`（`lines 3242-3290`）每轮校验 `c->destroyed || c->requests != nreqs`，防连接关闭或 keepalive 切请求后误调残留队列。

### 1.4 轻线程与 OpenResty 封装 `coroutine.*`、原生 `coroutine._*` 的透传边界

`src/ngx_http_lua_coroutine.c:286-393` 将 LuaJIT 原生协程备份至 `coroutine._*`，OpenResty C 实现置于 `coroutine.__*`，运行时查 `thread.exdata`：存在请求 `r` 且上下文不是 `header_filter`（`0x020`）或 `body_filter`（`0x040`）时走 OpenResty 实现，否则回退原生协程 [[4]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_coroutine.c)。原生 `coroutine.resume` 直接压在父协程 C 栈帧下，子协程调 Cosocket 会因无法穿透回 Nginx 事件循环且跨 C 帧触发 `attempt to yield across C-call boundary`（见 [LJT-07](./07-lua-c-api-stack-pcall-exceptions.md)）。OpenResty 封装版将协程平铺建在根 VM 上，父调 `resume` 时置 `USER_CORO_RESUME`、标父 `NORMAL` 并 `lua_yield` 交由 `run_thread()` 代为 `lua_resume(child)`。

![轻线程与原生协程对照：事件唤醒与栈缓存差异](assets/18-openresty-light-threads-cosocket/fig-03.svg)

如 `fig-03` 所示，封装 `coroutine.*`（`is_uthread = 0`）虽能透传 Cosocket 让出，仍属父驱动子的串行接力；只有 `ngx.thread.spawn`（`is_uthread = 1`）具备独立事件调度地位，能与父线程并发重叠多路网络 RTT。

---

## 2. Cosocket 非阻塞 epoll 调度：从 EAGAIN 让出到全双工读写分离

Cosocket 是 `lua-resty-redis`、`lua-resty-mysql`、`lua-resty-http` 与 `lua-resty-websocket` 的底层引擎。`src/ngx_http_lua_socket_tcp.c` 围绕三条主线展开：非阻塞建连与 DNS、遇 `NGX_AGAIN` 挂 `epoll` 与定时器让出唤醒、以及读写双协程分离的全双工模型 [[7]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.h) [[8]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.c)。

### 2.1 `ngx.socket.tcp()` 对象布局与非阻塞建连链路

`ngx.socket.tcp()`（`lines 472-503`）先以 `NGX_HTTP_LUA_CONTEXT_YIELDABLE` 验阶段，再建 7 数组槽 + 1 哈希槽 Lua 表并绑 `tcp_socket_metatable_key`：下标 1 存 `ngx_http_lua_socket_tcp_upstream_t` userdata，下标 2/4/5 存三项超时（默认 60,000 ms），下标 3 存连接池键名，下标 6/7/8 存 TLS 证书、私钥与 `bind()` 地址。`sock:connect(host, port, opts)` 依次经过四步：

1. **优先查池**：存在 `u->socket_pool` 时先调 `get_keepalive_peer()` 摘热连接，命中即零系统调用同步返回 `1`。
2. **异步 DNS**：非 IP 且非 `unix:` 时走 Nginx `ngx_resolve_name()` 异步查 `resolver`（不调阻塞 `getaddrinfo()`），挂清理回调后 `lua_yield(L, 0)`。
3. **非阻塞建连（`EINPROGRESS`）**：`ngx_event_connect_peer(&u->peer)` 发起 `O_NONBLOCK` `connect(2)` [[18]](https://man7.org/linux/man-pages/man2/connect.2.html)。遇 `NGX_AGAIN`，`resolve_retval_handler()`（`lines 1600-1695`）设读写事件回调为 `ngx_http_lua_socket_tcp_handler`、`u->write_event_handler = connected_handler`，挂 `connect_timeout` 定时器，置 `u->conn_waiting = 1` 并让出。
4. **握手核验与清事件**：写就绪进 `connected_handler()`（`lines 4100-4160`），经 `getsockopt(SO_ERROR)` 验连后立刻调 `ngx_handle_write_event`/`read_event` 摘除活跃事件，防水平触发空转。

### 2.2 非阻塞读写与 `epoll` 事件唤醒全链路

`receive*()` 与 `send()` 遵循「乐观尝试 → `NGX_AGAIN` 挂 `epoll` 与定时器让出 → 就绪恢复协程」闭环 [[17]](https://man7.org/linux/man-pages/man7/epoll.7.html)：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_socket_tcp.c:2893-3146 读路径精简 */
for ( ;; ) {
    size = b->last - b->pos;
    if ((size || u->eof) && u->input_filter(u->input_filter_ctx, size) == NGX_OK) {
        ngx_http_lua_socket_handle_read_success(r, u);
        return NGX_OK;
    }
    if (rev->active && !rev->ready) { rc = NGX_AGAIN; break; }
    n = c->recv(c, b->last, size);
    if (n == NGX_AGAIN) { rc = NGX_AGAIN; break; }
    if (n == 0) { u->eof = 1; continue; }
    if (n == NGX_ERROR) { return NGX_ERROR; } /* 触发 handle_read_error */
    b->last += n;
}
ngx_handle_read_event(rev, 0);
if (rev->active) { ngx_add_timer(rev, u->read_timeout); }
return rc; /* 返回 NGX_AGAIN 后记 read_co_ctx、置 read_waiting=1 并 lua_yield(L, 0) */
```

上游数据抵达后，`epoll_wait()` 按四步恢复当初让出的轻线程：① `ngx_http_lua_socket_tcp_handler(ev)`（`lines 3658-3688`）经 `ev->data` → `u` → `r` 分发至读/写 handler 并跑 `ngx_http_run_posted_requests(c)`；② `read_handler`/`send_handler` 删定时器并继续搬运；③ `handle_read_success`/`write_success` 清等待位与 `cleanup`、将 `ctx->cur_co_ctx` 切回 `read_co_ctx`/`write_co_ctx` 并触发 `r->write_event_handler(r)`；④ `resume_helper()`（`lines 6420-6515`）压入返回值并经 `ngx_http_lua_run_thread()` 执行 `lua_resume`。

![Cosocket异步时序：EAGAIN让出到epoll恢复](assets/18-openresty-light-threads-cosocket/fig-04.svg)

按 16 Worker、单请求 CPU $`T_{\text{cpu}} = 0.25\text{ ms}`$、上游 RTT $`T_{\text{io}} = 20\text{ ms}`$ 核算（`calc/18.py` 第 2 节）：非阻塞 Cosocket 单 Worker CPU 上限 4,000 req/s，16 Worker 达 64,000 req/s；2,000 req/s/Worker（50.0% CPU）下仅同时挂起 $`2,000 \times 0.02025 = 40.50`$ 个协程（不足 30 KiB）。若误用 `io.popen()` 或同步阻塞 C 驱动，OS 线程每请求被卡 20.25 ms，16 Worker 上限跌至 790.1 req/s——81.0 倍塌陷。另需留意：`v0.10.31` 中 `receiveuntil` 迭代器 userdata 与 `u` 双向互引，但 `finalize_read_part()`（`lines 4215-4218`）漏清 `u->input_filter_ctx`，读报错后迭代器被 GC 再调 `close()` 会触发 8 B heap-use-after-free，该缺陷已由 2026-09 PR `#2525` 修复 [[27]](https://github.com/openresty/lua-nginx-module/pull/2525)。

### 2.3 全双工并发读写：`read_co_ctx` 与 `write_co_ctx` 分离及 `socket busy` 护栏

`ngx_http_lua_socket_tcp_upstream_t`（`socket_tcp.h:87-158`）彻底拆分读槽位（`read_co_ctx`、`read_waiting`、`read_event_handler`）与写/建连槽位（`write_co_ctx`、`write_waiting`、`conn_waiting`、`write_event_handler`）。各方法入口的 `check_busy` 宏（`socket_tcp.c:191-220`）校验矩阵如下：

| 操作方法 | 检查 `conn_waiting` | 检查 `read_waiting` | 检查 `write_waiting` | 冲突返回值 |
|---|---|---|---|---|
| `sock:receive*()` | 检查 | 检查 | 不检查 | `nil, "socket busy connecting"` / `"socket busy reading"` |
| `sock:send()` | 检查 | 不检查 | 检查 | `nil, "socket busy connecting"` / `"socket busy writing"` |
| `connect()` / `setkeepalive()` / `close()` | 检查 | 检查 | 检查 | 任一置位即返对应 `"socket busy ..."` |

因此同请求内 Reader 与 Writer 双轻线程同时一读一写完全合法——4 帧 15 ms RTT 串行需 60 ms，双轻线程全双工可压至约 18 ms（提速 3.33 倍，`calc/18.py`）。三条红线需守住：① 双线程同时 `send()` 或同时 `receive()` 会报 `socket busy`，多生产者发包应经 `resty.semaphore` 串行给唯一 Writer；② `src/ngx_http_lua_socket_udp.h:58-60` 中 UDP 仅有单指针 `co_ctx` 与单比特 `waiting:1` [[9]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_udp.h)，并发读写直接报 `socket busy`（Issue `#1852`）[[23]](https://github.com/openresty/lua-nginx-module/issues/1852)；③ Cosocket 强绑定请求（`u->request != r` 抛 `bad request`），不可存入模块全局表跨请求共享。Worker 退出 `lua_close()` 期，2026-05 并入 `v0.10.31` 的 PR `#2497`（`lines 6162, 6187`）在 `ngx_terminate || ngx_exiting` 时跳过 `ngx_del_timer()`，消除 `__gc` 踩踏定时器红黑树的 `SIGSEGV` [[26]](https://github.com/openresty/lua-nginx-module/pull/2497)。

![TCP上游双工布局：读写协程分离与UDP单槽对比](assets/18-openresty-light-threads-cosocket/fig-05.svg)

### 2.4 `ngx.sleep` 与 `resty.semaphore`：无 Socket 场景的事件循环让出

- **`ngx.sleep(sec)`（`src/ngx_http_lua_sleep.c`）**：复用 `coctx->sleep` 定时器让出；`ngx.sleep(0)` 在启用 `HAVE_POSTED_DELAYED_EVENTS_PATCH` 时直入 `ngx_posted_delayed_events` 推迟至下轮 `epoll_wait` 后执行，免红黑树开销 [[10]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_sleep.c)。
- **`ngx.semaphore`（`src/ngx_http_lua_semaphore.c`）**：块分配器 `ngx_http_lua_sema_mm_t` 按每块 4,095 项整块分配（LP64 每项 152 B + 24 B 头 = 607.9 KiB，`calc/18.py`），借 `epoch` 半载防抖归还；`post(n)` 将唤醒事件投递进 `ngx_posted_events` 异步 FIFO 恢复，不在调用栈内重入 `lua_resume`，故可在 `log_by_lua*` 中安全 `post(1)` 通知后台定时器 [[11]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_semaphore.c)。

---

## 3. 连接池 setkeepalive、backlog 排队与跨 Worker 隔离放大

新建 TCP 连接需付 1 RTT 三次握手，TLS 1.3 另耗握手 RTT 与非对称密钥 CPU，主动关闭方在 Linux 留存 60 s `TIME_WAIT`。OpenResty 连接池把空闲 `ngx_connection_t` 托管于每 Worker 私有注册表，实现纳秒级复用。

### 3.1 `ngx_http_lua_socket_pool_t` 布局与 `setkeepalive` / `get_keepalive_peer`

`ngx_http_lua_socket_tcp_create_socket_pool()`（`socket_tcp.c:507-582`）单次 `lua_newuserdata(L, size)` 连续分配头、8 B 对齐键与 `pool_size` 个 216 B `ngx_http_lua_socket_pool_item_t`（含 128 B `sockaddr_storage` 与 32 B `host`）：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_socket_tcp.c:521-524 & 570 */
key_len = ngx_align(key.len + 1, sizeof(void *));
size = sizeof(ngx_http_lua_socket_pool_t) - 1 + key_len
       + sizeof(ngx_http_lua_socket_pool_item_t) * pool_size;
sp = lua_newuserdata(L, size);
items = (ngx_http_lua_socket_pool_item_t *) (sp->key + key_len);
```

以 `key = "10.0.0.12:6379"`（`key_len = 16 B`）计，默认 `lua_socket_pool_size = 30` 占 6,599 B（6.44 KiB），`pool_size = 100` 占 21,719 B（21.21 KiB）（`calc/18.py`）。

![连接池单块布局：cache与free双链表及backlog队列](assets/18-openresty-light-threads-cosocket/fig-06.svg)

`setkeepalive(max_idle_timeout, pool_size)`（`lines 5620-5890`）与 `get_keepalive_peer()`（`lines 5894-5975`）执行三条策略：

1. **六道入池校验**：先验参数类型防中途抛错；已关或 `pending_eof` 返 `closed`；读写/建连中返 `socket busy`；读缓冲非空返 `unread data in buffer` 防脏帧串流；曾报错/超时返 `invalid connection`；Worker 退出期直接关连返 `1` 不阻塞重启。
2. **LIFO 复用与队尾淘汰**：入池有空槽即头插 `cache`，池满则关闭 `cache` 队尾最老连接腾槽；借出从 `cache` 队头摘最新热连接并递增 `u->reused`（供 `getreusedtimes()` 判是否需鉴权或握手），让冷连接自然超时收缩。
3. **归还即探活**：挂 `idle = 1`、默认 60,000 ms 超时定时器与 `keepalive_rev_handler` 后，第 5868 行立刻检查 `c->read->ready`，可读则当场执行 `keepalive_close_handler()`，异常即关连返 `nil, "connection in dubious state"`。

### 3.2 `backlog` 排队机制、空闲连接清理与池键隔离

池满行为取决于 `connect()` 的 `backlog` 选项（PR `#1270`）[[24]](https://github.com/openresty/lua-nginx-module/pull/1270)：
- **未设 `backlog`（`-1`）**：`pool_size` 仅限空闲缓存数，不限活跃连接；突发 500 并发建出 500 条连接，归还时淘汰关闭 470 条，冲击后端并引发 `TIME_WAIT` 尖峰。
- **配置 `backlog >= 0`**：`pool_size` 成为活跃 + 空闲总连接硬上限。`tcp_connect_helper()`（`lines 616-709`）未命中 `cache` 时递增 `spool->connections`：超 `size + backlog` 立即返 `too many waiting connect operations`；介于 `(size, size + backlog]` 之间则挂 `connect_timeout` 定时器入 `wait_connect_op` 并 `lua_yield(L, 0)`，槽位归还时由 `resume_conn_op()` 唤醒。

空闲期遇 Worker 退出、空闲超时或对端 `FIN`/`RST`，均进 `keepalive_close_handler()`（`lines 5987-6058`）经 `c->recv(c, buf, 1)` 判 `NGX_AGAIN` 留连或关闭退槽；`connections == 0` 时调用 `free_pool()` 从注册表释放整块 userdata。

默认池键仅拼 `host:port`（`lines 1137-1141`）。同一上游 `ip:port` 若混跑多 SNI、mTLS、租户鉴权或 HTTP/2（gRPC）与 HTTP/1.1，会引发跨协议污染——Kong Issue `#10757`（2023）中混合 gRPC 与 HTTP/1.1 即报 `no connection data found for keepalive http2 connection` 与间歇 `502` [[30]](https://github.com/Kong/kong/issues/10757)，应通过 `opts.pool` 显式编入全部隔离维度。

### 3.3 跨 Worker 独立池的乘数放大与 `TIME_WAIT` / FD 耗尽

每 Worker 独立持池消除锁竞争，也带来两重乘数风险（`calc/18.py` 第 3 节）：

![跨Worker池隔离拓扑：多进程乘数放大与端口耗尽](assets/18-openresty-light-threads-cosocket/fig-07.svg)

集群面向单一上游的总连接上限按乘数扩张，单 Worker 容量应按 Little 定律与突发倍数 $`k_{\text{burst}} \in [2, 3]`$ 反向核定：

$$
C_{\text{max}} = N_{\text{nodes}} \times W_{\text{workers}} \times \text{pool\_size}, \qquad
\text{pool\_size}_{\text{worker}} = \left\lceil \lambda_{\text{worker}} \cdot \bar{T}_{\text{io}} \cdot k_{\text{burst}} \right\rceil
$$

10 节点 × 16 Worker × `pool_size = 100` 即达 16,000 条连接，直接击穿 Redis 默认 `maxclients = 10000`。另一端，Linux 默认临时端口 `32768–60999` 仅 28,232 个，配 60 s `TIME_WAIT`，单节点对单一上游短连上限约 470.5 conn/s。单节点 10,000 req/s 若无保活，60 s 内积压 600,000 条 `TIME_WAIT`（21.3 倍于临时端口）并吞噬 12.00 核 TLS 1.3 握手 CPU（按 1.2 ms/次计）；99.5% 复用将新建连接压至 50 条/s，`TIME_WAIT` 锐减 200 倍至 3,000 条（占端口 10.6%），TLS CPU 降至 0.06 核。`setkeepalive` 空闲超时设得比上游短 5–10 s，还可避开「刚摘连接、上游刚发 `FIN`」的竞态 `closed`。

---

## 4. 不可 yield 阶段边界与异步卸荷模式

`API disabled in the context of log_by_lua*`（或 `header_filter`/`body_filter`/`balancer`/`init_worker`）源于 Nginx 同步回调模型与 LuaJIT 协程栈的双重约束。

### 4.1 19 个位掩码上下文的分水岭：`lua_resume` 协程阶段 vs `lua_pcall` 同步阶段

`src/ngx_http_lua_common.h:157-175` 定义了 19 个 `NGX_HTTP_LUA_CONTEXT_*` 位掩码，`src/ngx_http_lua_util.h:35-45` 将其中允许让出的 11 个锁定为 `NGX_HTTP_LUA_CONTEXT_YIELDABLE`；另加配置解析期运行在 Master、不设上下文位的 `init_by_lua*`：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_util.h:35-45 */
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

| 阶段类别 | 包含上下文 | C 层调用方式 | 允许 / 禁用 Cosocket 与 `ngx.sleep` 根因 |
|---|---|---|---|
| 可 yield 协程阶段（11 位） | `server_rewrite`、`rewrite`、`access`、`precontent`、`content`、`ngx.timer`、`ssl_client_hello`、`ssl_cert`、`ssl_sess_fetch`、`proxy_ssl_cert`、`proxy_ssl_verify` | 请求独立协程 + `ngx_http_lua_run_thread()`（`lua_resume`） | Nginx 阶段与 OpenSSL 异步握手钩子均支持返回 `NGX_DONE`/`NGX_AGAIN` 后经事件循环恢复 |
| 不可 yield 同步阶段（8 位） | `init_worker`、`exit_worker`、`set`、`header_filter`、`body_filter`、`log`、`balancer`、`ssl_session_store` | 主 VM `L` 直接 `lua_pcall(L, ...)` | 无请求协程或 Nginx filter/`get_peer`/日志收尾要求同步返回，不支持中途挂起 |
| Master 解析期（无位掩码） | `init_by_lua*` | 主 VM `L` 直接 `lua_pcall` | 处于 Master 解析阶段，尚无 Worker 事件循环 |

`src/ngx_http_lua_common.h:291-310` 注释印证了这一契约：正因 `body_filter_by_lua*` 与 `set_by_lua*` 绝不让出也绝不重入，`lmcf->body_filter_chain`、`setby_args` 直接存放于全局唯一 `ngx_http_lua_main_conf_t` 中。同理，`balancer_by_lua*` 挂接于 `ngx_http_upstream` 同步 `get_peer()`，仅适合微秒级读内存路由表，探测与刷新交后台定时器异步写入 Worker 内存或 `ngx.shared.DICT`。

### 4.2 `ngx.timer.at(0, ...)` 伪请求卸荷与高频批冲刷模式

在非可让出阶段（除 `exit_worker_by_lua*`）发起异步网络调用的标准桥梁是 `ngx.timer.at` / `ngx.timer.every`（`src/ngx_http_lua_timer.c`）[[12]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_timer.c)。`ngx_http_lua_timer_handler()`（`lines 514-680`；其中第 565、579 行分别分配无真实 FD `c->fd == -1` 的伪连接与伪请求）置 `ctx->context = NGX_HTTP_LUA_CONTEXT_TIMER`，再经 `run_thread()` 以完整轻线程语义运行 Cosocket、`ngx.sleep` 与 `ngx.thread.spawn`。

每条定时器均受默认上限约束（`ngx_http_lua_module.c:1218-1225`）：`lua_max_pending_timers = 1024`（超限返 `too many pending timers`）与 `lua_max_running_timers = 256`（超限丢弃并报 `[alert]`）。在 `log_by_lua*` 中逐请求调 `ngx.timer.at(0, send_log)` 时，单 Worker 187.5 req/s 遇下游抖动仅 1.37 s 即打满 256 运行槽、5.46 s 打爆 1,024 排队槽（`calc/18.py`），波及健康检查与配置同步。

![19阶段可yield边界与异步卸荷选型决策树](assets/18-openresty-light-threads-cosocket/fig-08.svg)

如 `fig-08` 所示，高频日志或埋点应采用「Worker 级有界环缓 + 单常驻消费者」：`log_by_lua*` 只向模块表追加记录并无阻塞 `sem:post(1)`，由 `init_worker_by_lua*` 启动的唯一 `ngx.timer.every(0.2, flush)` 或 `sem:wait(0.2)` 循环借复用 Cosocket 批量发包，满队即丢弃计数防内存反噬；确实无法异步化的重型同步 C 计算则交 `ngx.run_worker_thread`（默认 `lua_worker_thread_vm_pool_size = 10`）或 Unix Domain Socket sidecar 隔离。

---

## 5. 典型故障与公开事故：轻线程悬空崩溃、TLS 1.3 保活击穿与 backlog 溢出

### 5.1 【公开事故】OpenResty `lua-nginx-module`（`#2449`）：父子轻线程并发 `ngx.req.read_body()` 覆写 `ctx->downstream` 触发 `SIGSEGV`

2025 年 10 月，社区在 OpenResty 1.27.1.2（`ngx_lua 0.10.28`）上报告稳定复现的 Worker 崩溃（Issue `#2449`）[[20]](https://github.com/openresty/lua-nginx-module/issues/2449)。`access_by_lua*` 用 `ngx.thread.spawn(child_task)` 在子线程读请求体，父线程随后亦调 `ngx.req.read_body()` 并 `tcp:connect("127.0.0.1", 8090)`。上传 5 MiB POST 触发异步 I/O 中断时，Worker 在 `ngx_http_lua_socket_resolve_retval_handler()` 调 `cleanup_pending_operation(coctx)` 处因 `coctx == NULL` 触发 `SIGSEGV`。根因位于 `src/ngx_http_lua_req_body.c:133-146` [[14]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_req_body.c)：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_req_body.c:133-146 */
if (rc == NGX_AGAIN) {
    ctx->waiting_more_body = 1;
    ctx->downstream = coctx;       /* 单槽指针，无多轻线程并发保护 */
    ngx_http_lua_cleanup_pending_operation(coctx);
    coctx->cleanup = ngx_http_lua_req_body_cleanup;
    return lua_yield(L, 0);
}
```

`spawn` 抢先运行 `child_task` 遇 `NGX_AGAIN` 写入 `ctx->downstream = child_coctx` 让出；父协程恢复后再调 `read_body()` 并进 `tcp:connect()`，当 `child_task` 先完入 `ZOMBIE` 时 `run_thread()`（`ngx_http_lua_util.c:1424`）将 `ctx->cur_co_ctx` 置 `NULL`，父协程在错位恢复链中进入 `ngx_http_lua_socket_resolve_retval_handler()`（`ngx_http_lua_socket_tcp.c:1637`）取到 `coctx = NULL`，并在第 1675 行调用 `ngx_http_lua_cleanup_pending_operation(coctx)` 解引用崩溃。PR `#2451` 提出了在入口判 `ctx->waiting_more_body` 报错 `attempt to read request body in multiple threads` 的防护 [[21]](https://github.com/openresty/lua-nginx-module/pull/2451)。请求下游流（`read_body`、`req.socket`）属单所有者资源，应固定在入口轻线程读完一次后再以参数传给子线程。

### 5.2 【公开事故】OpenResty `lua-nginx-module`（PR `#2356`）：TLS 1.3 `NewSessionTicket` 触发 `connection in dubious state` 击穿保活

2024 年 9 月合并的 PR `#2356`（进入 `v0.10.28+`）修复了 TLS 1.3 上游连接池失效缺陷 [[25]](https://github.com/openresty/lua-nginx-module/pull/2356)。按 RFC 8446 第 4.6.1 节，TLS 1.3 服务端在 `Finished` 后异步发送 `NewSessionTicket` 控制报文 [[19]](https://datatracker.ietf.org/doc/html/rfc8446)；`sslhandshake()` 不消费延迟抵达的票据，首轮收发完后该控制帧使 `c->read->ready == 1`。早期版本在 `keepalive_close_handler()` 中用裸 socket `recv(..., MSG_PEEK)` 探测，绕过 OpenSSL 状态机将加密控制帧误判为未读明文，当场强关连接并向 `setkeepalive()` 返 `nil, "connection in dubious state"`，导致 `getreusedtimes()` 恒为 0、每次请求重做完整握手；`v0.10.27` 虽在 `MSG_PEEK` 后追加了 `c->ssl != NULL` 分支调用 `c->recv`，但仍存在 `c->recv` 返回 `NGX_ERROR`（`-1`）时误用陈旧 `ngx_socket_errno == NGX_EAGAIN` 的隐患。PR `#2356` 彻底移除 `MSG_PEEK`、直接调用 `n = c->recv(c, buf, 1)`（`v0.10.31` `socket_tcp.c:6022`）并补齐回归测试，借 `ngx_ssl_recv()` 隐式消化 SSL 控制帧后返 `NGX_AGAIN`，保活得以彻底收口。

### 5.3 【公开事故】OpenResty `lua-nginx-module`（PR `#2542` / `#2544`）：`backlog` 丢唤醒假超时与抢占空闲槽致连接飙至 536 条

2026 年 10–11 月，社区在 `backlog` 池压测中连续定位两起并发状态机缺陷，分别由 `perfgao`（PR `#2542`，2026-11-02 合并）[[28]](https://github.com/openresty/lua-nginx-module/pull/2542) 与 `AxisNow-Dev`（PR `#2544`，2026-11-05 合并）[[29]](https://github.com/openresty/lua-nginx-module/pull/2544) 推动修复，对照 `v0.10.31` `socket_tcp.c:4383-4566` 因果清晰：

- **同周期多槽释放丢唤醒（PR `#2542`）**：`v0.10.31` `resume_conn_op()` 只投递 `wait_connect_op` 队头，直到 `conn_op_resume_handler()` 执行才摘除队头。同一事件循环周期内连续释放两槽时，第二次仍投递同一队头被 `ngx_post_event()` 忽略，空槽无人认领且仍占 `connections`。最小用例 `pool_size = 2, backlog = 2` 稳定复现 `w2: timeout`；9 Worker、`pool_size = 100, backlog = 500`、300 并发 × 7 查询每轮均现完整超时（1 s 约 1 s 失败，3 s 约 3.45 s 失败）。
- **新 `connect()` 抢占空闲槽致溢出（PR `#2544`）**：`#2542` 后暴露出另一竞态——`setkeepalive()` 把空闲连接放回公共 `cache` 再异步投递唤醒事件；事件执行前新 `connect()` 先调 `get_keepalive_peer()` 抢走该连接，被唤醒者从 `cache` 扑空又因 `resuming = 1` 跳过 `backlog` 检查（第 620 行）直接新建连接，使总连接膨胀至 $`\text{pool\_size} + \text{backlog}`$。单 Worker `pool_size = 100, backlog = 500` 在 550 与 2,000 并发闭环压测下实测打开 310–536 条连接（上限的 3.10–5.36 倍，打 `#2542` 前亦可达 111 条）。

PR `#2544` 合并提交 `9661d95b`（采纳 PR 分支 `b965a88` 的直接移交设计）以双计数与所有权移交根治：`connections` 仅计已授槽位，`waiting` 单独计排队数；归还连接若有等待者，经 `release_slot()` 将连接直接绑定给等待者（`op->item` 与 `item->owner` 互指）并入 `posted_connect_op`，新 `connect()` 仅能读 `cache`，将连接数锁死在 `pool_size = 100`。

### 5.4 【示意】8 节点 16 Worker API 网关并发扇出、连接池收敛与审计卸荷治理算例

以下为按机制构造的示意场景，数字为算例（由 `calc/18.py` 第 4 节复算）。设想 8 节点 × 16 Worker（128 Worker）边缘网关承载 24,000 req/s（单节点 3,000 req/s，单 Worker 187.5 req/s），单请求调用 Auth（12 ms）、Profile（18 ms）、Inventory（22 ms）三路下游，并在 `log_by_lua*` 异步审计。

- **方案 A（基线写法）**：三路串行等待 $`12 + 18 + 22 = 52\text{ ms}`$；无保活单节点 9,000 新连/s 在 60 s 积压 540,000 条 `TIME_WAIT`（19.1 倍于 28,232 临时端口）；粗设 `pool_size = 200` 且无 `backlog` 时全集群单上游达 $`128 \times 200 = 25,600`$ 连接；`log_by_lua*` 逐请求 `ngx.timer.at(0)` 在下游抖动时 1.37 s 满 256 运行槽、5.46 s 爆 1,024 排队槽。
- **方案 B（轻线程扇出 + Little 池化 + 批冲刷）**：三路 `ngx.thread.spawn` 并行扇出并 `wait`/异常 `kill`，下游等待压至 $`\max(12, 18, 22) = 22\text{ ms}`$（降 57.7%）；按最慢 22 ms 算单 Worker 稳态活跃连接 $`187.5 \times 0.022 = 4.125`$ 条，留 3 倍突发设 `pool_size = 16, backlog = 32`，全集群每上游上限降至 $`128 \times 16 = 2,048`$ 条（降 92.0%）；`setkeepalive(55000)` 达 99.5% 复用，单节点新建降至 45.0 条/s、总 `TIME_WAIT` 压至 2,700 条（每上游 900 条，占临时端口 3.2%）；审计改为 Worker 环缓 + 单 `ngx.timer.every(0.2, flush)`，单批均值 37.5 条、频次降 37.5 倍且恒占 1 运行槽。

![8节点网关治理对照：延迟降57.7%且连接降92.0%](assets/18-openresty-light-threads-cosocket/fig-09.svg)

---

## 6. 生产排障与轻线程/Cosocket 治理 Runbook（12 条检查项）

- [ ] **收口多路 `ngx.thread.wait(t1, t2, ...)` 竞速路径**：首个子线程返回后，立即对其余线程继续 `wait` 或 `kill()`，防 Issue `#1439` `waited_by_parent = 1` 残留误醒后续 `sleep`/Cosocket。
- [ ] **保持请求体与下游 socket 入口独占**：审计 `ngx.thread.spawn` 回调，确认 `ngx.req.read_body()` 与 `ngx.req.socket()` 只在入口轻线程执行一次后再传参，防 `#2449` 覆写 `ctx->downstream` 崩进程。
- [ ] **约束长连接子轻线程生命周期防 `ZOMBIE` 堆积**：WebSocket/SSE 循环内每次 `spawn` 匹配 `wait` 或 `kill`，监控 `r->pool` 与请求内协程数。
- [ ] **清除热路径同步阻塞 C 调用与无 `resolver` 域名连接**：用 eBPF off-CPU 火焰图（[LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)）排查停在 `read`/`connect`/`getaddrinfo`/`wait4` 的调用栈，全量切换 Cosocket 并配高可用 `resolver`。
- [ ] **为全双工 TCP 写通道加单 Writer 串行保护**：多生产者写同一 TCP Cosocket 时经 `resty.semaphore` 串行给唯一 Writer 防 `socket busy writing`；不对 UDP 做并发读写（Issue `#1852`）。
- [ ] **守住 Cosocket 单请求生命周期**：禁止将 `ngx.socket.tcp()` 存入模块级 `local` 跨请求复用，防 `bad request` 抛错；长连接仅走 `setkeepalive()`。
- [ ] **按 Little 定律核定 `pool_size`/`backlog` 并核验补丁基线**：上线前核算 $`N_{\text{nodes}} \times W_{\text{workers}} \times \text{pool\_size}`$ 与上游 `maxclients`，配 `backlog` 限流并升级覆盖 PR `#2542`/`#2544`、`#2497`、`#2525` 修复。
- [ ] **将协议、SNI、mTLS 证书与鉴权态编入 `opts.pool`**：同 `ip:port` 混跑 HTTP/2 与 HTTP/1.1（Kong `#10757`）、多 SNI 或多库租户时显式指定隔离池键。
- [ ] **监控 `getreusedtimes()` 复用率与 `connection in dubious state`**：核心上游目标复用率 > 99%；TLS 1.3 报 `dubious state` 时核查 PR `#2356` 修复；池空闲超时比上游短 5–10 s。
- [ ] **异常与超时的 Cosocket 直接 `close()` 不归还池**：遇读超时或半截帧直接销毁，防 `unread data in buffer` 与脏帧串流下条请求。
- [ ] **监控 `ngx.timer.running_count()` 与 `pending_count()` 水位**：按默认 256 / 1,024 的 70% 设告警，揪出 `log_by_lua*` 逐请求 `ngx.timer.at(0)`。
- [ ] **高频非可 yield 阶段统一「有界环缓 + 单批冲刷」**：`log_by_lua*` 仅写本地表并 `sem:post(1)`，由 `init_worker_by_lua*` 单 `ngx.timer.every` 借复用 Cosocket 批发，配满队丢弃计数与 `premature` 刷盘。

---

## 延伸阅读

- [LJT-17｜OpenResty Worker 单 LuaJIT VM、Nginx 阶段钩子与 ngx.ctx 隔离](./17-openresty-worker-vm-lifecycle.md)：回顾 Worker 多进程隔离与阶段钩子顺序。
- [LJT-07｜Lua/C API 虚拟栈、pcall/xpcall 错误传播与零开销异常展开](./07-lua-c-api-stack-pcall-exceptions.md)：回溯 `CFRAME_RESUME` 与跨 C 边界不可让出的底层原因。
- [LJT-19｜ngx.shared.DICT 红黑树/LRU slab 锁与 worker 级 resty.lrucache](./19-openresty-shdict-lrucache-locks.md)：看 `balancer_by_lua*` 如何零阻塞读取后台刷新的共享路由。
- [LJT-20｜lua-resty-core FFI 化重构、ngx.re PCRE2 JIT 与零拷贝缓冲](./20-openresty-lua-resty-core-ffi.md)：了解 `resty.semaphore` 等 FFI 化原语如何压低边界开销。
- [LJT-22｜jit.v / jit.dump、lj_profile 采样、OpenResty XRay/eBPF 火焰图与排障](./22-jit-v-dump-profile-systemtap-ebpf.md)：掌握 Worker 阻塞与 off-CPU 火焰图诊断手法。
- 兄弟书对照：[《Nginx 运维与开发实战》](https://zyaochen.github.io/nginx-devops/)、[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)、[《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)、[《Erlang 源码长卷》](https://zyaochen.github.io/erlang-source-scroll/)、[《SRE-Runtime》](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] OpenResty (Yichun Zhang et al.). lua-nginx-module src/ngx_http_lua_common.h (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_common.h](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_common.h)

[2] OpenResty. lua-nginx-module src/ngx_http_lua_uthread.h (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_uthread.h](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_uthread.h)

[3] OpenResty. lua-nginx-module src/ngx_http_lua_uthread.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_uthread.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_uthread.c)

[4] OpenResty. lua-nginx-module src/ngx_http_lua_coroutine.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_coroutine.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_coroutine.c)

[5] OpenResty. lua-nginx-module src/ngx_http_lua_util.h (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.h)

[6] OpenResty. lua-nginx-module src/ngx_http_lua_util.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)

[7] OpenResty. lua-nginx-module src/ngx_http_lua_socket_tcp.h (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.h](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.h)

[8] OpenResty. lua-nginx-module src/ngx_http_lua_socket_tcp.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_tcp.c)

[9] OpenResty. lua-nginx-module src/ngx_http_lua_socket_udp.h (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_udp.h](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_socket_udp.h)

[10] OpenResty. lua-nginx-module src/ngx_http_lua_sleep.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_sleep.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_sleep.c)

[11] OpenResty. lua-nginx-module src/ngx_http_lua_semaphore.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_semaphore.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_semaphore.c)

[12] OpenResty. lua-nginx-module src/ngx_http_lua_timer.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_timer.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_timer.c)

[13] OpenResty. lua-nginx-module src/ngx_http_lua_module.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)

[14] OpenResty. lua-nginx-module src/ngx_http_lua_req_body.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_req_body.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_req_body.c)

[15] OpenResty. openresty/luajit2 src/lj_api.c (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_api.c)

[16] OpenResty. lua-nginx-module Official Reference Documentation (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/README.markdown](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/README.markdown)

[17] Linux man-pages project. epoll(7) — Linux manual page (2026) [https://man7.org/linux/man-pages/man7/epoll.7.html](https://man7.org/linux/man-pages/man7/epoll.7.html)

[18] Linux man-pages project. connect(2) — Linux manual page (2026) [https://man7.org/linux/man-pages/man2/connect.2.html](https://man7.org/linux/man-pages/man2/connect.2.html)

[19] E. Rescorla (IETF). RFC 8446: The Transport Layer Security (TLS) Protocol Version 1.3 (2018) [https://datatracker.ietf.org/doc/html/rfc8446](https://datatracker.ietf.org/doc/html/rfc8446)

[20] Masterlvng. lua-nginx-module Issue #2449: Nginx may crash, when reading request body in ngx.thread.spawn (2025) [https://github.com/openresty/lua-nginx-module/issues/2449](https://github.com/openresty/lua-nginx-module/issues/2449)

[21] zhuizhuhaomeng. lua-nginx-module PR #2451: bugfix: nginx crashed when reading request body in multiple light threads (2025) [https://github.com/openresty/lua-nginx-module/pull/2451](https://github.com/openresty/lua-nginx-module/pull/2451)

[22] youjujun. lua-nginx-module Issue #1439: return unexpected error when ngx.thread.wait() with multiple ngx.thread (2018) [https://github.com/openresty/lua-nginx-module/issues/1439](https://github.com/openresty/lua-nginx-module/issues/1439)

[23] jprjr. lua-nginx-module Issue #1852: UDP - sockets not duplex in threads (2021) [https://github.com/openresty/lua-nginx-module/issues/1852](https://github.com/openresty/lua-nginx-module/issues/1852)

[24] spacewander. lua-nginx-module PR #1270: feature: added queue to connection pool (2019) [https://github.com/openresty/lua-nginx-module/pull/1270](https://github.com/openresty/lua-nginx-module/pull/1270)

[25] OpenResty. lua-nginx-module PR #2356: bugfix: setkeepalive failure on TLSv1.3 (2024) [https://github.com/openresty/lua-nginx-module/pull/2356](https://github.com/openresty/lua-nginx-module/pull/2356)

[26] OpenResty. lua-nginx-module PR #2497: bugfix: prevent SIGSEGV in event timer rbtree during worker shutdown (2026) [https://github.com/openresty/lua-nginx-module/pull/2497](https://github.com/openresty/lua-nginx-module/pull/2497)

[27] OpenResty. lua-nginx-module PR #2525: bugfix: heap-use-after-free in tcp_finalize after receiveuntil iterator GC (2026) [https://github.com/openresty/lua-nginx-module/pull/2525](https://github.com/openresty/lua-nginx-module/pull/2525)

[28] perfgao. lua-nginx-module PR #2542: bugfix: queued connects were not resumed when several pool slots were freed in the same cycle (2026) [https://github.com/openresty/lua-nginx-module/pull/2542](https://github.com/openresty/lua-nginx-module/pull/2542)

[29] AxisNow. lua-nginx-module PR #2544: bugfix: new connects took the idle connection handed to a queued connect, which then went past the pool size (2026) [https://github.com/openresty/lua-nginx-module/pull/2544](https://github.com/openresty/lua-nginx-module/pull/2544)

[30] LeszekBlazewski. Kong Issue #10757: keepalive issue when mixing http2 (grpc) and http1.1 routing to the same upstream ip:port (2023) [https://github.com/Kong/kong/issues/10757](https://github.com/Kong/kong/issues/10757)

---

上一篇：[LJT-17｜OpenResty 生产运行时与线上诊断｜OpenResty Worker 单 LuaJIT VM、Nginx 阶段钩子与 ngx.ctx 隔离](./17-openresty-worker-vm-lifecycle.md) · [目录](./README.md) · 下一篇：[LJT-19｜OpenResty 生产运行时与线上诊断｜ngx.shared.DICT 红黑树/LRU slab 锁与 worker 级 resty.lrucache](./19-openresty-shdict-lrucache-locks.md)
