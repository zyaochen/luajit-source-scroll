# LJT-19｜OpenResty 生产运行时与线上诊断｜ngx.shared.DICT 红黑树/LRU slab 锁与 worker 级 resty.lrucache

> Nginx 多 Worker 通过进程隔离换取零锁事件循环，但也阻断了原生 Lua 表的跨进程共享。OpenResty 以两层介质分担这一矛盾：`ngx.shared.DICT` 在 `mmap` 共享区内以侵入式红黑树、LRU 链表与 4 KiB Slab 存储标量和字节串，由单把 `shpool->mutex` 串行保护；Worker 私有 `resty.lrucache` 与 `pureffi` 则在单进程 LuaJIT 堆内直接缓存 Lua 对象，热读零锁、零拷贝、零解码。生产吞吐与尾延迟上限，取决于把 99% 以上只读热流量留在 Worker L1，按体积拆分共享区规避 Slab 碎片与 `get_keys(0)` 全扫冻结，并以 `lua-resty-lock` 与有界失效广播收敛回源和一致性竞态。

## 导读 · 先给结论

[LJT-17](./17-openresty-worker-vm-lifecycle.md) 与 [LJT-18](./18-openresty-light-threads-cosocket.md) 拆解了 OpenResty 每 Worker 单 LuaJIT VM、轻线程与 Cosocket 调度。当 16 核乃至 36 核网关需要在进程间共享限流计数、路由配置与令牌缓存时，性能拐点转由共享内存 Slab 布局、`ngx_shmtx_t` 锁争用、跨边界字符串拷贝与两级缓存一致性决定。

对照 `lua-nginx-module` `v0.10.31`（commit `4b21d8f5fd`）、`nginx` `release-1.31.10`、`lua-resty-core` `v0.1.32`、`lua-resty-lrucache` `v0.15`、`lua-resty-lock` `v0.10`、`lua-resty-mlcache` 2.8.0 源码及 `calc/19.py` 复算结果，核心结论如下：

- **68 B 侵入式节点头叠加 2 的幂 Slab 造就三条容量悬崖**：LP64 下 `ngx_rbtree_node_t` 截至 `color` 占 32 B，`ngx_http_lua_shdict_node_t` 截至 `data` 占 36 B，合计 68 B 固定头；1 B 键配 8 B 浮点值（77 B）即落入 128 B 槽（浪费 39.84%）。越过 128 B、2,048 B、4,096 B 时多 1 B 便令占用翻倍；4,000 B 策略加 32 B 键达 4,100 B，被迫申请 8,192 B 双连续页（浪费 49.95%）。混存大小对象会在剩 18.0 MiB 零散单页时仍报 `no memory`，而 `free_space()` 仅返 `shpool->pfree * 4096`，无法感知页连续性。
- **全区仅一把 `shpool->mutex` 串行保护，读写与全扫共撞单核天花板**：`ngx_shmtx_lock` 默认 `spin = 2048` 经历 11 轮 2,047 次 `PAUSE`，Skylake+ 上先耗约 81.9 us 再进 `sem_wait()`；临界区 2.0 us 即把全节点总吞吐封顶在 500,000 ops/s。热路径调用 `get_keys(0)` 在单锁内做 `O(2n)` 扫描并逐键驻留 Lua 字符串，50,000 键持锁约 10.0 ms，80,000 req/s 网关单次抓取阻塞约 800 个请求；读超 4,096 B 默认 `str_buf_size` 的值还会在锁内触发 C `malloc()`。
- **Worker 级 `resty.lrucache` 换取零锁热读，`pureffi` 消除哈希墓碑并省半数元数据**：标准版用 32 B FFI 节点配 3 张 Lua 哈希表，10,000 槽元数据占 1,464.8 KiB（150.0 B/条），淘汰写 `nil` 留墓碑；`pureffi` 用 40 B FFI 节点、桶数组与 2 张纯数组物理删除，10,000 槽仅占 675.1 KiB（69.1 B/条，省 2.17 倍），但仅限字符串键。两者均按 Worker 数复制：16 Worker 各存 10,000 条 1 KiB 对象共占 179.14 MiB，为单份 `shdict`（19.53 MiB）的 9.17 倍。
- **三级缓存加非阻塞锁收敛千路回源，高核广播迁向 UNIX Socket**：100,000 req/s 读 4 KiB JSON 时，纯 `shdict` 需 100,000 次锁/s 与 390.6 MiB/s GCstr 拷贝；前置 99.5% 命中率 L1 后锁降 200 倍至 500 次/s、拷贝压至 1.95 MiB/s。`lua-resty-lock` 以 `shdict:add()` 加 `ngx.sleep` 指数退避（5 s 超时 18 次探锁，较 1 ms 轮询少 277.8 倍）把 1,000 路回源压成 1 次，并在 `c99d6d78` 引入唯一令牌与 `compare_expire` 防止过期持锁者误删后继锁。36 核高频事件广播下，Kong 切至 UNIX Socket 后 RPS 升 54.0%、P99 降 28.1%。
- **线上事故聚焦锁争用、双键写序竞态、IPC 空洞与 C 层并发缺陷**：除 Kong 36 核锁争用、APISIX 双键 `#version` 写序致单 Worker 僵死超 5.5 小时与 `mlcache` IPC 空洞拖慢恢复 100 倍（`#130`）外，`v0.10.31` 源码亦存在 `shdict:incr()` 先插树再拷键致 CRC32 碰撞幽灵键（`#2571` / PR `#2573`）与 List 解锁后读 `sd->value_len`（PR `#2556`）两类隐患。

![跨进程缓存演进：从单锁共享字典到三级协同缓存](assets/19-openresty-shdict-lrucache-locks/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | `ngx.shared.DICT` 侵入式节点、红黑树与 `incr` 写序缺陷、4 KiB Slab 分级与 30 轮强驱逐 | `ngx_http_lua_shdict.{h,c}`、`directive.c`、`ngx_rbtree.h`、`ngx_slab.{h,c}` | `fig-02`、`fig-05` |
| 第 2 章 | `ngx_shmtx_t` 两阶段退避、单锁封顶、List 解后读、`get_keys(0)` 冻结与 FFI 拷贝放大 | `ngx_shmtx.{h,c}`、`ngx_http_lua_shdict.c`、`resty/core/{shdict,base}.lua` | `fig-03`、`fig-04` |
| 第 3 章 | Worker 级 `resty.lrucache` 与 `pureffi` 架构、哈希墓碑、元数据开销与 16 Worker 复制倍率 | `resty/lrucache.lua`、`resty/lrucache/pureffi.lua`、`calc/19.py` | `fig-06` |
| 第 4 章 | `lua-resty-lock` 指数退避与所有权令牌、`mlcache` 三级协同、IPC 与 UNIX Socket 选型树 | `resty/lock.lua`、`resty/mlcache.lua`、`resty/mlcache/ipc.lua` | `fig-07`、`fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 16 Worker 80,000 req/s 网关混区碎片与全扫治理示意算例 | Kong 2022、`apisix#14149/#14167`、`mlcache#130`、`calc/19.py` | `fig-09` |
| 第 6 章 | 12 条共享字典分区、Slab 监控、Worker 缓存与跨进程锁生产治理 Runbook 清单 | 分区基线、容量审计、失效协议、线上诊断 | 12 条检查项 |

---

## 1. `ngx.shared.DICT` 内存底座：红黑树、LRU 链表与 Nginx Slab 分配器

Nginx Master 在 `fork()` 派生 Worker 之前通过 `mmap(MAP_SHARED | MAP_ANON)` 申请连续共享虚拟地址段，并在段首初始化 `ngx_slab_pool_t` [[6]](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_slab.h) [[22]](https://blog.openresty.com/en/how-or-alloc-mem/)。各 Worker 继承同一映射，得以直接解引用彼此写入的指针，`ngx.shared.DICT` 正构建在这块原生共享内存区之上 [[1]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.h) [[4]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/README.markdown)。

### 1.1 共享区初始化与 68 B 侵入式节点布局

声明 `lua_shared_dict <name> <size>;` 时，`ngx_http_lua_shared_dict`（`src/ngx_http_lua_directive.c:115-162`）校验配置体积，拒绝小于等于 8,191 B 的区域（最小合法体积 8,192 B，即两个 4 KiB 页），并注册回调 `ngx_http_lua_shdict_init_zone` [[3]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_directive.c)。初始化回调（`src/ngx_http_lua_shdict.c:69-121`）在 `nginx -s reload` 且同名同大小旧区 `octx` 存在时直接复用原 `octx->sh` 与 `octx->shpool`（热重载不丢数据）；全新创建时从 `shpool` 申请 80 B 的 `ngx_http_lua_shdict_shctx_t`（落入 128 B Slab 槽），初始化空红黑树与空 `lru_queue`，并置 `shpool->log_nomem = 0` 以屏蔽分配失败噪音日志，交由上层 30 轮强驱逐处理 [[2]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c)。

对照 `ngx_rbtree.h` 与 `ngx_http_lua_shdict.h` 可还原每个 KV 节点的精确字节布局 [[1]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.h) [[5]](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_rbtree.h)：

```c
/* nginx release-1.31.10 src/core/ngx_rbtree.h:20-29 */
struct ngx_rbtree_node_s {
    ngx_rbtree_key_t       key;     /* 8 B: CRC32 哈希 */
    ngx_rbtree_node_t     *left, *right, *parent;  /* 24 B */
    u_char                 color;   /* offset = 32 B */
    u_char                 data;
};

/* lua-nginx-module v0.10.31 src/ngx_http_lua_shdict.h:14-38 */
typedef struct {
    u_char                 color;       /* 与 ngx_rbtree_node_t.color 重合 (+0) */
    uint8_t                value_type;  /* NIL/BOOL/NUM/STR/LIST (+1) */
    u_short                key_len;     /* 上限 65,535 B (+2..3) */
    uint32_t               value_len;   /* 字节长或 List 元素数 (+4..7) */
    uint64_t               expires;     /* 绝对毫秒时间戳，0 为永不过期 (+8..15) */
    ngx_queue_t            queue;       /* 侵入式 LRU 双向链 16 B (+16..31) */
    uint32_t               user_flags;  /* 32 位用户标志 (+32..35) */
    u_char                 data[1];     /* 载荷起点 (+36): key || value */
} ngx_http_lua_shdict_node_t;

typedef struct {
    ngx_rbtree_t           rbtree;      /* 24 B */
    ngx_rbtree_node_t      sentinel;    /* 40 B */
    ngx_queue_t            lru_queue;   /* 16 B, sizeof = 80 B */
} ngx_http_lua_shdict_shctx_t;
```

`ngx_http_lua_shdict_node_t` 从 `color` 字段起侵入式覆盖 `ngx_rbtree_node_t` 尾部。分配单节点时（`src/ngx_http_lua_shdict.c:1500-1505`），申请长度为 `offsetof(ngx_rbtree_node_t, color) + offsetof(ngx_http_lua_shdict_node_t, data) + key_len + str_value_len`。LP64 下两段偏移分别为 32 B 与 36 B，合计 68 B 固定头；柔性数组 `data[]` 紧接原始键字节与原始值字节（`SHDICT_TNUMBER` 存 8 B `double`，`SHDICT_TBOOLEAN` 存 1 B `u_char`）。访问节点仅需一次强转 `sd = (ngx_http_lua_shdict_node_t *) &node->color`，删除时减 32 B 还原 `node`，省去二次堆分配。

对于队列接口 `lpush`/`rpush`/`lpop`/`rpop`/`llen`，红黑树中的 `SHDICT_TLIST` 头节点在 `sd->data + key_len` 后按 `NGX_ALIGNMENT`（8 B）对齐嵌入 16 B `ngx_queue_t` 哨兵头（`ngx_http_lua_shdict.c:61-66`），每次压入元素单独申请 `ngx_http_lua_shdict_list_node_t`（`ngx_http_lua_shdict.h:26-31`，`offsetof(..., data) = 21 B`，再拼载荷长度）；弹出最后一个元素时头节点一并摘树释放。

| 偏移区间（LP64） | 字段 | 长度 | 语义 |
|---|---|---|---|
| `0..7 B` | `ngx_rbtree_node_t.key` | 8 B | 32 位 `ngx_crc32_short(key, key_len)` 哈希 |
| `8..31 B` | `left` / `right` / `parent` | 24 B | 红黑树三叉指针，`O(log N)` 查找删除 |
| `32..35 B` | `color` / `value_type` / `key_len` | 4 B | 红黑颜色、类型枚举（0/1/3/4/5）、16 位键长 |
| `36..39 B` | `value_len` | 4 B | 标量字节长或 List 元素个数 |
| `40..47 B` | `expires` | 8 B | 毫秒绝对过期时刻，0 表示永不过期 |
| `48..63 B` | `queue`（`prev` / `next`） | 16 B | LRU 双向链表，头新尾旧 |
| `64..67 B` | `user_flags` | 4 B | 32 位无符号用户透传标志 |
| `68..68+k+v-1 B` | `data[]` | `k + v` B | 连续拼接键字节与值字节 |

![共享字典节点以68字节固定头拼接变长键值落入页块](assets/19-openresty-shdict-lrucache-locks/fig-02.svg)

### 1.2 CRC32 红黑树索引与 `shdict:incr()` 碰撞幽灵键缺陷

共享字典采用红黑树取代动态哈希表，避免了在持锁状态下搬迁数十兆连续桶数组 [[5]](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_rbtree.h)。所有接口先算 32 位 `ngx_crc32_short(key, key_len)` 作树主键 `node->key`；`ngx_http_lua_shdict_lookup()`（`src/ngx_http_lua_shdict.c:165-231`）先比整数哈希，仅碰撞时再调 `ngx_memn2cmp(kdata, sd->data, klen, sd->key_len)` 做长度优先的二级比较 [[2]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c)。命中未过期节点后，函数随即执行 `ngx_queue_remove` 与 `ngx_queue_insert_head` 将节点移至 LRU 队头（第 219–220 行）——纯读操作也会改写共享内存链表指针，使常规读写锁难以直接套用。已过期节点返回 `NGX_DONE` 交由上层处置（`get()` 返 `nil`，`get_stale()` 返陈旧值，`set()` 尝试等长复用）。

红黑树插入回调 `ngx_http_lua_shdict_rbtree_insert_value`（第 124–162 行）要求调用 `ngx_rbtree_insert()` 前已填妥 `sd->data` 键字节。`ngx_http_lua_ffi_shdict_store()` 严格遵循先拷键（第 1561 行）再插树（第 1564 行），但 `v0.10.31` 的 `ngx_http_lua_ffi_shdict_incr()` 带 `init` 建键路径写反了顺序（第 1883–1914 行）：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_shdict.c:1883-1914 (Issue #2571) */
    sd = (ngx_http_lua_shdict_node_t *) &node->color;
    node->key = hash;
    sd->key_len = (u_short) key_len;
    sd->value_len = (uint32_t) sizeof(double);

    ngx_rbtree_insert(&ctx->sh->rbtree, node);           /* 行 1891: 先插树，sd->data 尚为脏内存 */
    ngx_queue_insert_head(&ctx->sh->lru_queue, &sd->queue);
setvalue:
    ...
    p = ngx_copy(sd->data, key, key_len);                /* 行 1911: 插树后才拷入真实键字节 */
    ngx_memcpy(p, (double *) &num, sizeof(double));
```

当新建键 `K2` 与已有键 `K1` 发生 CRC32 碰撞时，第 1891 行 `ngx_memn2cmp` 对比的是未初始化的 Slab 脏字节。若脏字节相对 `K1` 的比较方向与真实 `K2` 相反，`K2` 便落入错误子树；随后第 1911 行写入真实键字节，树序已被永久破坏。此后 `get(K2)` 永远沿正确方向走偏并返回 `nil`，树内残留无法读取也无法删除的「幽灵键」，重复 `incr(K2, 1, 0)` 更会不断追加孤儿节点。2026 年 12 月 Issue `#2571` 曝光该缺陷，同日社区提交 PR `#2573` 提出将 `ngx_copy` 移至 `ngx_rbtree_insert()` 之前的修复方案（截至 2026 年 12 月尚未合并）[[26]](https://github.com/openresty/lua-nginx-module/issues/2571) [[27]](https://github.com/openresty/lua-nginx-module/pull/2573)。

### 1.3 Nginx `ngx_slab_pool_t` 9 档页内分级与容量悬崖

共享字典的全部内存切分委托给 Nginx `ngx_slab_alloc_locked()` / `ngx_slab_free_locked()` [[7]](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_slab.c)。在 Linux LP64（4 KiB 页）下，`min_size = 8 B`（`min_shift = 3`），`exact_size = 4096 / 64 = 64 B`（`shift = 6`），页内最大槽 `ngx_slab_max_size = 2,048 B`（`shift = 11`）。小于等于 2,048 B 的请求按 2 的幂向上取整落入 9 档单页切分；超过 2,048 B 则按整 4 KiB 页倍数向连续空闲页链申请：

| 档位（`shift`） | 槽尺寸 | 单页总槽数 | 页内位图占槽 | 单页可用槽 | 页利用率 | 类别与位图存放位置 |
|---|---|---|---|---|---|---|
| 3 | 8 B | 512 | 8 | 504 | 98.4% | `NGX_SLAB_SMALL`（页首借 8 槽作位图） |
| 4 | 16 B | 256 | 2 | 254 | 99.2% | `NGX_SLAB_SMALL`（页首借 2 槽作位图） |
| 5 | 32 B | 128 | 1 | 127 | 99.2% | `NGX_SLAB_SMALL`（页首借 1 槽作位图） |
| 6 | 64 B | 64 | 0 | 64 | 100.0% | `NGX_SLAB_EXACT`（`page->slab` 64 位直作位图） |
| 7 | 128 B | 32 | 0 | 32 | 100.0% | `NGX_SLAB_BIG`（`page->slab` 高 32 位存位图） |
| 8 | 256 B | 16 | 0 | 16 | 100.0% | `NGX_SLAB_BIG`（`page->slab` 高 32 位存位图） |
| 9 | 512 B | 8 | 0 | 8 | 100.0% | `NGX_SLAB_BIG`（`page->slab` 高 32 位存位图） |
| 10 | 1,024 B | 4 | 0 | 4 | 100.0% | `NGX_SLAB_BIG`（`page->slab` 高 32 位存位图） |
| 11 | 2,048 B | 2 | 0 | 2 | 100.0% | `NGX_SLAB_BIG`（`page->slab` 高 32 位存位图） |

叠加 68 B 固定节点头后，业务键值撞上三条陡峭的容量悬崖（`calc/19.py` 实算）：

| 业务载荷样例 | 原始请求 `68 + k + v` | 实际 Slab 分配 | 对齐浪费 | 有效载荷比 | 工程含义 |
|---|---|---|---|---|---|
| 1 B 键 + 8 B `double` | 77 B | 128 B | 51 B（39.84%） | 7.03% | 最小 KV 亦越过 64 B 线，起跳即 128 B |
| 16 B 键 + 44 B 值 | 128 B | 128 B | 0 B（0.00%） | 46.88% | 128 B 满载上限，单页严密装 32 条 |
| 16 B 键 + 45 B 值 | 129 B | 256 B | 127 B（49.61%） | 23.83% | 多 1 B 触发悬崖，整区容量直接腰斩 |
| 32 B 键 + 1,948 B 值 | 2,048 B | 2,048 B | 0 B（0.00%） | 96.68% | 2,048 B 上限，单页存 2 条 |
| 32 B 键 + 1,949 B 值 | 2,049 B | 4,096 B | 2,047 B（49.98%） | 48.36% | 多 1 B 跃升整页分配，每条独占 4 KiB |
| 32 B 键 + 4,000 B 值 | 4,100 B | 8,192 B | 4,092 B（49.95%） | 49.22% | 越过 4,096 B，强制要求 2 张物理相邻空闲页 |

对 64 MiB（67,108,864 B）共享区，扣除 `ngx_slab_pool_t`、`slots`、`stats` 约 696 B 及每页 24 B 的 `ngx_slab_page_t` 数组，实际可用数据页数约为：

$$N_{\text{pages}} = \left\lfloor \frac{67{,}108{,}864 - 696}{4{,}096 + 24} \right\rfloor = 16{,}288 \text{ 页} \approx 63.62\text{ MiB}$$

元数据仅约 384.0 KiB（0.59%）。纯 128 B 槽至多容纳 521,216 条，滑入 256 B 槽立降为 260,608 条，落入整页则封顶 16,288 条。另需留意 Linux 按需分页特性：共享区页仅在首次写脏时分配物理页框计入 RSS，释放回 Slab 空闲链后 Nginx 不会调用 `madvise(MADV_DONTNEED)` 归还 OS，物理 RSS 永久停在历史高水位 [[21]](https://blog.openresty.com/en/how-nginx-shm-consume-ram/)。

### 1.4 惰性清理、30 轮强制淘汰与碎片伪满悖论

共享字典没有后台回收线程，清理逻辑集中在 `ngx_http_lua_shdict_expire(ctx, n)`（`src/ngx_http_lua_shdict.c:235-305`） [[2]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c)：

- **常规操作惰性捎带（`n = 1`）**：读写入口调用 `expire(ctx, 1)`，`while (n < 3)` 最多检查并删除 LRU 队尾 0–2 个过期节点。一旦队尾停着一个 `expires == 0`（永不过期）冷键，第 268 行直接返回，其前面大量已过期短 TTL 键便永远无法被惰性清理。
- **原地复用与 30 轮强制淘汰（`n = 0`）**：`ffi_shdict_store()`（第 1422–1454 行）对命中且新旧 `value_len` 严格相等的非 List 键直接原地覆写。需新分配却返回 `NULL` 时，`safe_set`/`safe_add`（带 `NGX_HTTP_LUA_SHDICT_SAFE_STORE`）立刻返 `no memory`；普通 `set`/`add`/`incr` 则进入最多 30 轮循环（第 1521–1532、1862–1873 行），每轮调 `expire(ctx, 0)` 强制删除 1 个 LRU 队尾活节点并顺带清理最多 2 个过期节点（合计 30–90 节点），并置 `forcible = 1` [[10]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/shdict.lua)。
- **半空页不跨档与 `free_space()` 盲区**：Nginx Slab 页一旦切给 128 B 档，只要页内尚余 1 个活键就绝不归还 `shpool->free` 空闲页链；而超 4 KiB 分配又要求空闲页物理相邻 [[20]](https://blog.openresty.com/en/nginx-shm-frag/)。同区混存 128 B 键与 4,100 B 双页对象时，30 轮强驱逐删掉 30–90 个小键往往只在不同 128 B 页各抠出零星槽位，凑不出 2 张相邻整页。更隐蔽的是，`free_space()`（第 2089–2101 行）仅返回 `ctx->shpool->pfree * ngx_pagesize`——既不含半空槽也不校验相邻性，导致监控显示剩 18.0 MiB 空闲页，写入 4,100 B 大对象仍报 `no memory`。

![写入内存不足先试三十轮强驱逐再向调用方报无内存](assets/19-openresty-shdict-lrucache-locks/fig-05.svg)

---

## 2. `ngx_shmtx_t` 全局互斥锁争用、全量键扫描冻结与拷贝序列化开销

共享内存的并发访问由 `ngx_slab_pool_t` 头部唯一一把互斥锁 `shpool->mutex` 串行化，它决定了跨进程读写的绝对吞吐天花板与长临界区爆炸半径 [[8]](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_shmtx.h) [[9]](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_shmtx.c)。

### 2.1 `ngx_shmtx_lock` 两阶段退避、临界区封顶与读写锁取舍

`ngx_shmtx_create()` 在支持原子操作与 POSIX 信号量的 Linux 上设 `mtx->spin = 2048`。`ngx_shmtx_lock()` 抢锁走两阶段退避：首步尝试 CAS 将 `*mtx->lock` 由 0 置为本进程 `ngx_pid`；若失败且多核，则以 `n = 1, 2, 4, ..., 1024` 展开 11 轮指数自旋，累计执行 $`2^{11} - 1 = 2{,}047`$ 次 `ngx_cpu_pause()`；11 轮仍未得手时原子递增 `*mtx->wait` 并调用 `sem_wait(&mtx->sem)` 进入内核休眠（无信号量构建则退回 `ngx_sched_yield()` 忙等）。解锁时仅当 `*mtx->wait > 0` 才调用 `sem_post()` 唤醒一个等待者 [[9]](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_shmtx.c)。

微架构差异令这段自旋窗口在现代硬件上颇具分量：早年 Haswell 单次 `PAUSE` 约 5 ns，2,047 次仅 10.2 us；Skylake 及后续 x86-64 把 `PAUSE` 拉长至约 40 ns，11 轮自旋在坠入 `sem_wait()` 前会先空烧约 81.9 us CPU。更根本的是阿姆达尔串行上限 $`\text{OPS}_{\max} = 1 / T_{\text{cs}}`$（跨全部 Worker 合计，`calc/19.py` 实算）：

| 平均单次临界区 $`T_{\text{cs}}`$ | 典型操作形态 | 全节点总吞吐上限 | 竞争表现 |
|---|---|---|---|
| 0.5 us | 小树 `get`/`incr` 命中 L2/L3 缓存 | 2,000,000 ops/s | 轻度自旋即获锁 |
| 2.0 us | 大树检索 + LRU 更新 + 1 KiB 拷贝 | 500,000 ops/s | 16+ 核高频读进入自旋爬坡 |
| 10.0 us | 超 4 KiB 持锁 `malloc()` 或跨页分配 | 100,000 ops/s | 频繁耗尽 81.9 us 坠入 `sem_wait` |
| 50.0 us | 30 轮强制淘汰或大 List 销毁 | 20,000 ops/s | 尾延迟尖刺外溢至整机 |

2018 年 `lua-nginx-module` PR `#1287` 曾尝试用 Nginx `ngx_rwlock` 替换单互斥锁 [[24]](https://github.com/openresty/lua-nginx-module/pull/1287)，最终因两处硬伤未获合入：一方面 `get()` 需修改 LRU 队列，无法无痛降级为纯读锁；另一方面 `ngx_rwlock` 缺少 POSIX 信号量休眠回退，写者在大树持锁期间会让所有读 Worker 在 `sched_yield` 中打满整机 CPU。

![全局互斥锁经2047次自旋停顿后坠入信号量阻塞](assets/19-openresty-shdict-lrucache-locks/fig-03.svg)

### 2.2 List 解后读缺陷（PR `#2556`）与 `flush_all` 锁期权衡

单锁契约要求共享节点字段的一切读取完结于解锁前。本地 `v0.10.31` 源码的 List 方法存在三处解锁后读 `sd->value_len` 的竞态：`ngx_http_lua_shdict_push_helper`（第 972–974 行）、`ngx_http_lua_shdict_pop_helper`（第 1079–1083 行异常分支）与 `ngx_http_lua_shdict_llen`（第 1243–1245 行）均在 `ngx_shmtx_unlock()` 之后直接解引用 `sd->value_len`。若微秒窗口内另一 Worker 删除该键并被 Slab 复用，便会读到脏长度。2026 年 11 月合入的 PR `#2556` 将三处长度全部在锁内快照至栈局部变量后解锁，关闭了该竞态 [[25]](https://github.com/openresty/lua-nginx-module/pull/2556)。

同样值得留意的是 `flush_all()`（第 1922–1945 行）：它只持锁遍历 `lru_queue` 把所有节点 `sd->expires` 置为 1（逻辑过期），最后仅调一次 `expire(ctx, 0)` 释放 1–3 个节点便解锁。这种折中规避了大字典全量摘树的漫长锁期，但不会立刻拉高 `free_space()`；物理回收宜由定时器分批调用带上限参数的 `flush_expired(1000)`，避免无参全清一次锁死整区。

### 2.3 `get_keys(0)` 的 `O(2n)` 双遍扫描与持锁分配风暴

`shdict:get_keys(max_count)`（`src/ngx_http_lua_shdict.c:492-582`）是共享字典最危险的锁冻结源头 [[2]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c) [[4]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/README.markdown)。函数在 `shpool->mutex` 锁内完整执行两遍 `lru_queue` 倒序遍历：第 1 遍统计未过期键数 `total`（约 25 ns/节点），紧接着持锁调用 `lua_createtable(L, total, 0)` 分配数组段，第 2 遍逐键调用 `lua_pushlstring()`（SipHash + 驻留表探测 + 拷贝，约 175 ns/键）并填表，甚至可能在持锁期内触发 LuaJIT 增量 GC 步进（[LJT-13](./13-incremental-tricolor-gc-barriers.md)）。默认上限 `attempts = 1024` 尚可控，一旦 `/metrics` 等监控接口传入 0 触发全量扫描，按 `calc/19.py` 保守模型在 80,000 req/s（16 Worker）网关上引发的冻结如下：

| 活跃键数 | 第 1 遍扫描 | 第 2 遍建表驻留 | 单次持锁时长 | 80,000 req/s 积压请求 |
|---|---|---|---|---|
| 1,024（默认） | 0.03 ms | 0.18 ms | 约 0.20 ms | 约 16 |
| 10,000 | 0.25 ms | 1.75 ms | 约 2.00 ms | 约 160 |
| 50,000 | 1.25 ms | 8.75 ms | 约 10.00 ms | 约 800 |
| 200,000 | 5.00 ms | 35.00 ms | 约 40.00 ms | 约 3,200 |

Worker 0 持锁 10.0 ms 期间，其余 15 个 Worker 访问同区会在 81.9 us 自旋后进入 `sem_wait()` 休眠，连同进程内不访问该共享区的其他连接与心跳一并停摆。

![热路径调用全量键扫描持锁10毫秒冻结十六个进程](assets/19-openresty-shdict-lrucache-locks/fig-04.svg)

### 2.4 FFI 读路径拷贝、4,096 B `malloc()` 门槛与序列化放大

高频直读 `shdict` 还隐含两道成本墙。首先，`lua-resty-core` 的 `resty/core/shdict.lua` 默认借用 `resty.core.base` 中 4,096 B 的进程级复用缓冲 `str_buf_size` [[11]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua)。一旦值长超过 4,096 B，`ngx_http_lua_ffi_shdict_get()`（第 1626–1639 行）会在尚未释放 `shpool->mutex` 时调用标准 C `malloc(value.len)` 临时分配内存，解锁后再由 Lua 侧构造 `GCstr` 并 `C.free()` [[10]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/shdict.lua)，把堆分配抖动直接引入跨进程锁内。

其次，共享内存只能存字节串与标量，无法保存 Lua `table`。以 100,000 req/s 直读 4 KiB JSON 策略为例（`calc/19.py`）：纯 `shdict` 路径每秒承受 100,000 次跨进程全局锁、向 LuaJIT 堆灌入 390.6 MiB/s 短命 `GCstr` 并执行十万次 `cjson.decode()`；前置 99.5% 命中率的 Worker L1 `lrucache` 后，锁频次骤降 200 倍至 500 次/s，拷贝速率压至 1.95 MiB/s，99.5% 热读零锁零解码直取 Lua 表引用。

---

## 3. Worker 级无锁缓存：`resty.lrucache` 与 `resty.lrucache.pureffi` 源码解剖

单线程事件循环的 Nginx Worker 内，只要两次表访问间不含 `ngx.sleep` 或 Cosocket 让出，本进程缓存天然无并发竞态、零锁开销 [[14]](https://github.com/openresty/lua-resty-lrucache/blob/v0.15/README.markdown)。`lua-resty-lrucache` `v0.15` 提供通用 `resty.lrucache` 与纯 FFI 哈希版 `resty.lrucache.pureffi`。

### 3.1 `resty.lrucache`：32 B FFI 链表加三张 Lua 哈希表

标准 `resty.lrucache` 在 FFI 堆上一次性分配 `size + 1` 个 32 B `lrucache_queue_t`（8 B `double expire` + 16 B `prev/next` + 4 B `user_flags` + 4 B 填充）作 `free_queue` 及 1 个 `cache_queue` 哨兵，并以 `table.new(0, size)` 预建三张 Lua 哈希表：`hasht`（`key -> val`，直存任意 Lua 表或 `cdata`）、`key2node`（`key -> node`）与 `node2key`（`node -> key`，供队尾淘汰反查键） [[12]](https://github.com/openresty/lua-resty-lrucache/blob/v0.15/lib/resty/lrucache.lua)。`get(key)` 遇到期节点时不立即销毁，而是把过期值作为第二返回值 `stale_obj` 交回供业务在上游故障时降级保活；`flush_all()` 则调用 `table.clear()` 原地清空三张表且保留底层哈希容量（[LJT-03](./03-gctab-array-hash-brent.md)）。

### 3.2 `resty.lrucache.pureffi`：消灭 Lua 哈希表墓碑

在 LuaJIT `GCtab` 中执行 `tab[old_key] = nil` 仅清空值槽而不物理摘除键，高频淘汰会让三张哈希表滞留大量墓碑直至触发昂贵的 `lj_tab_rehash()` [[13]](https://github.com/openresty/lua-resty-lrucache/blob/v0.15/lib/resty/lrucache/pureffi.lua)。`resty.lrucache.pureffi` 为此用 FFI 自建开放链哈希表，把 Lua 表降级为两张永不重哈希的纯数组：

```c
/* lua-resty-lrucache v0.15 lib/resty/lrucache/pureffi.lua:152-176 */
typedef struct lrucache_pureffi_queue_s lrucache_pureffi_queue_t;
struct lrucache_pureffi_queue_s {
    int                        id;          /* 恒定槽号 1..size，0 为哨兵 */
    int                        conflict;    /* 同桶冲突单链下一节点 id */
    uint32_t                   user_flags;  /* 4 B (+ 4 B 填充) */
    double                     expire;      /* 8 B */
    lrucache_pureffi_queue_t  *prev, *next; /* 16 B, sizeof = 40 B */
};
```

`pureffi.new(size, load_factor)`（默认 `load_factor = 0.5`）构造四块定长结构：`size + 2` 个 40 B 节点、2 的幂整型桶数组 `bucket_v`（$`\text{bucket\_sz} = \text{next\_pow2}(\lceil \text{size} / 0.5 \rceil)`$，每桶 4 B）、以及两张 `table.new(size, 0)` 纯数组 `key_v`/`val_v`（以 `id` 为下标，GC64 每槽仅 8 B）。利用 LuaJIT 字符串驻留保证等值串同地址（[LJT-02](./02-gcstr-interning-hash-buffer.md)），`pureffi` 直接对键的 `const char *` 指针做查表 CRC32 落桶，删除时即时从 `conflict` 链物理摘除节点，零墓碑、零重哈希、对 Trace JIT 友好；其限制是仅支持字符串键 [[13]](https://github.com/openresty/lua-resty-lrucache/blob/v0.15/lib/resty/lrucache/pureffi.lua)。

### 3.3 元数据字节数与 16 Worker 复制倍率对照

按 LuaJIT GC64 表结构（64 B 头 + 24 B/哈希槽或 8 B/数组槽）经 `calc/19.py` 精确复算，两者的纯元数据开销对照如下：

| 容量 `size` | 标准 `lrucache`（队列 + 3 哈希表） | 标准单条 | `pureffi`（队列 + 桶 + 2 数组） | `pureffi` 单条 | 节省倍率 |
|---|---|---|---|---|---|
| 1,000 | 31.3 + 72.2 = 103.5 KiB | 106.0 B | 39.1 + 8.0 + 15.8 = 62.9 KiB | 64.4 B | 1.65 倍 |
| 10,000 | 312.6 + 1,152.2 = 1,464.8 KiB | 150.0 B | 390.7 + 128.0 + 156.4 = 675.1 KiB | 69.1 B | 2.17 倍 |
| 100,000 | 3,125.1 + 9,216.2 = 12,341.2 KiB | 126.4 B | 3,906.3 + 1,024.0 + 1,562.6 = 6,493.0 KiB | 66.5 B | 1.90 倍 |

Worker 私有缓存的真正约束在于进程数乘数 $`W`$。对 16 Worker 网关缓存 10,000 条 1 KiB 解码对象（`calc/19.py`）：单 Worker L1 占 11.20 MiB，16 进程合计占 179.14 MiB；若改存单份共享 L2 `shdict`（单条 1,124 B 落入 2,048 B 槽），整机仅占 19.53 MiB，比 16 份 L1 小 9.17 倍。叠加 LuaJIT 堆 GC 扫描与旧非 GC64 低 2 GiB 约束（[LJT-01](./01-tvalue-nan-tagging-gc64.md)、[LJT-14](./14-lj-alloc-mmap-memory-arena.md)），最优配比是将承担 95%–99.5% 流量的 Top 热工作集放入 L1，把百万级长尾温数据留在 L2 `shdict`。

![共享字典与两种Worker私有缓存的四维开销对照](assets/19-openresty-shdict-lrucache-locks/fig-06.svg)

---

## 4. 防缓存击穿与三级协同缓存：`lua-resty-lock`、`lua-resty-mlcache` 与跨 Worker 失效通道

当热点键冷启动或集中过期引发 L1 与 L2 双未命中，跨全部 Worker 的数百上千路并发会瞬间击穿后端 L3。OpenResty 以「非阻塞互斥锁 + 三级缓存 + 跨进程失效广播」收口这一问题。

### 4.1 `lua-resty-lock` 非阻塞指数退避与 `compare_expire` 所有权令牌

`lua-resty-lock`（`v0.10`）基于 `shdict:add()` 原子抢占与 `ngx.sleep()` 协程让出构建跨 Worker 协作锁，全程不阻塞 Nginx `epoll` 循环 [[15]](https://github.com/openresty/lua-resty-lock/blob/v0.10/lib/resty/lock.lua)。默认参数为租约 `exptime = 30 s`、等锁上限 `timeout = 5 s`、初步 `step = 0.001 s`（1 ms）、倍率 `ratio = 2`、步长封顶 `max_step = 0.5 s`（500 ms）。`dict:add()` 首次成功即返回 0；遇 `exists` 则按 `step = min(max(0.001, step * ratio), rem_timeout, max_step)` 休眠重试。

展开默认 5 s 超时的完整退避序列（`calc/19.py`，单位 ms）：

```text
[1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 64.0, 128.0, 256.0,
 500.0, 500.0, 500.0, 500.0, 500.0, 500.0, 500.0, 500.0, 489.0] -> 共 18 轮退避重探 (含首次共 19 次 add, 5,000.0 ms)
```

较 1 ms 固定轮询（5,000 次探锁），指数退避将锁区轰击量压低 277.8 倍。以 1,000 路并发同时未命中、L3 RTT 为 40 ms 为例：无锁时 1,000 次直打 L3；加锁后仅首请求查 1 次 L3，其余 999 路在 `1 + 2 + 4 + 8 + 16 + 32 = 63 ms` 内经 6 次探锁全部苏醒，双检 L2 命中后回填本地 L1。同时 FFI `cdata` 的 `__gc` 终结器会在异常漏解时兜底释放锁（旧版全局 `memo` 终结器重入溢出事故见 [LJT-03](./03-gctab-array-hash-brent.md)）。

针对租约锁的经典竞态——Worker A 持锁超时（超过 30 s）被 Worker B 接管后，A 延迟返回调用旧版无条件 `dict:delete()` 误删 B 的新锁——2026 年 11 月 commit `c99d6d78` 引入了 `worker_pid:now:seq` 唯一令牌，解锁、续期与 `__gc` 兜底全数改走原子 `dict:compare_expire()`，并在解锁失败返回前清除本地所有权标记，从根源阻断过期持锁者破坏后继锁 [[16]](https://github.com/openresty/lua-resty-lock/commit/c99d6d785da18cc3ed62477a652b459599d17ed6)。

### 4.2 `lua-resty-mlcache` 2.8.0 三级协同与隔离配置

`lua-resty-mlcache` 2.8.0 把多级缓存、双检锁、负缓存与降级保活封装为标准流水线 [[17]](https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/lib/resty/mlcache.lua) [[19]](https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/README.md)：
- **L1 命中**：查本 Worker `resty.lrucache` 零锁直返对象，负命中以哨兵按 `neg_ttl` 拦截穿透；
- **L2 命中**：查 `shdict` 并经 `string.buffer`（[LJT-02](./02-gcstr-interning-hash-buffer.md)）或 `cjson` 解码后按剩余 TTL 回填 L1；
- **L3 受锁回源**：对独立锁区 `shm_locks` 加 `resty.lock`，获锁后双检 L2，仍未命中才调回调查 L3 并以 `shm_set_tries = 3` 重试写回 L2；若回调失败或等锁超时且 L1 存有陈旧值，按 `resurrect_ttl` 短期保活防雪崩。

```lua
-- 推荐三区隔离配置（数据、互斥锁、IPC 分别独立共享区与 shpool->mutex）
-- lua_shared_dict policy_l2   64m;
-- lua_shared_dict policy_lock  4m;
-- lua_shared_dict policy_ipc   8m;
local mlcache = require "resty.mlcache"
local cache = assert(mlcache.new("route_policy", "policy_l2", {
    lru_size = 10000, ttl = 300, neg_ttl = 30, resurrect_ttl = 15,
    shm_locks = "policy_lock", ipc_shm = "policy_ipc", shm_set_tries = 3,
}))
```

![三级缓存叠加非阻塞互斥锁把千路回源收敛为单次查询](assets/19-openresty-shdict-lrucache-locks/fig-07.svg)

### 4.3 跨 Worker 失效广播与介质选型决策树

单点变更写入 L2 后，其余 $`W - 1`$ 个 Worker 的 L1 需经跨进程广播主动失效。`resty.mlcache.ipc` 在共享区中以 `dict:incr(INDEX_KEY, 1, 0)` 分配单调序号再 `dict:set(idx, event)` 写入事件（遇强淘汰记 `FORCIBLE_KEY`），各 Worker 调用 `cache:update()` 驱动 `poll(0.3)`（`POLL_SLEEP_RATIO = 2`）追赶游标；2.8.0 新增有界跳洞 `MAX_HOLE_SCAN = 1000` 应对 `no memory` 留洞 [[18]](https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/lib/resty/mlcache/ipc.lua)。当宿主机达到 36 核以上且事件速率逼近每秒万级时，共享内存轮询本身会成为 `shpool->mutex` 热点，宜切换至 Kong 3.0 推出的 UNIX Domain Socket 代理 `lua-resty-events` [[23]](https://konghq.com/blog/engineering/nginx-openresty-event-handling-strategy-for-cpu-efficiency)。

综合前述边界，工程落地按四步选型：
1. **判跨进程共享需求**：限流令牌桶、全局配额与互斥锁需落共享区；允许秒级独立视图则走 Worker 私有缓存。
2. **私有缓存按淘汰率选型**：键全为字符串且高淘汰选 `pureffi`（69.1 B/条、零墓碑），否则用标准 `resty.lrucache`。
3. **共享数据按读频与载荷分层**：单键读超 1,000 req/s 或值为复杂表时采用 `mlcache`（L1 扛 99.5% 流量 + `resty.lock` 收敛回源）；低频写多读少或纯原子计数则直用按体积拆区的 `ngx.shared.DICT`（单值控在 3,996 B 以内避双页）。
4. **按核数与变更速率选失效通道**：中低频走独立 `ipc_shm`；36 核或每秒万级事件切 UNIX Socket 通道。

![缓存介质与失效通道选型树：按读写频次与体积分流](assets/19-openresty-shdict-lrucache-locks/fig-08.svg)

---

## 5. 典型故障与公开事故：锁争用、双键写序竞态、IPC 索引空洞与混区碎片

以下三起公开工程事件与一起按机制构造的定量治理算例，分别对应全局锁饱和、双键写序撕裂、IPC 序列空洞与混区 Slab 碎片四类高频生产失稳。

### 5.1 【公开事故】Kong Gateway 36 核 `shdict` 事件锁争用与迁移 UNIX Socket 通道（2022）

- **背景与现象**：Kong 早期以 `lua-resty-worker-events` 在 `ngx.shared.DICT` 上轮询分发路由变更、健康检查与缓存失效事件。2022 年 8 月 30 日，Kong 团队（Chrono Law）公开 36 核 AWS `c4.8xlarge`（OpenResty 1.21.4.1）高密事件复盘：当事件脉冲达到每 0.1 s 10,000 条时，整机 CPU 飙升至 70%–90%，代理吞吐受锁压制且 P99 延迟突破 1.3 s [[23]](https://konghq.com/blog/engineering/nginx-openresty-event-handling-strategy-for-cpu-efficiency)。
- **源码级根因**：36 个 Worker 同时在单块共享区执行 `incr`/`set` 写事件与高频轮询 `get`，全部汇流至同一把 `shpool->mutex`。高争用下大量 Worker 先空耗 2,047 次 `PAUSE`（约 81.9 us），继而反复触发 `sem_wait()` / `sem_post()` 陷入内核切换，将代理算力耗尽在锁竞争与缓存行乒乓上。
- **修复与实测对比**：Kong 重构出基于 UNIX Domain Socket 的 `lua-resty-events`（单 Broker Worker 经 `epoll` 长连接推送，零共享内存锁）。同环境 10,000 事件 / 0.1 s 对照数据（`calc/19.py` 复算）如下：

| 36 核 `c4.8xlarge` 指标（10,000 事件 / 0.1 s） | `lua-resty-worker-events`（`shdict`） | `lua-resty-events`（UNIX Socket） | 变化幅度 |
|---|---|---|---|
| 吞吐（RPS） | 262,086.92 | 403,709.14 | +54.0% |
| P99 延迟 | 1,310 ms | 942.29 ms | 下降 28.1% |
| 整机 CPU 利用率 | 70%–90% | 约 50% | 降低 20–40 个百分点 |

- **机制启示**：`ngx.shared.DICT` 适合低频共享态、原子计数与慢路径 L2，不适合充当高核数每秒十万级事件总线。

### 5.2 【公开事故】Apache APISIX Kubernetes 发现双键 `safe_set` 写序竞态致单 Worker `lrucache` 锁死陈旧 Pod IP（`#14149` / PR `#14167`，2026）

- **背景与现象**：2026 年 11 月 3 日，Apache APISIX Issue `#14149` 披露：启用 Kubernetes 经典 Endpoints 发现后，后端滚动发布或缩容会令同一 APISIX Pod 内某单个 Nginx Worker 永久卡在旧 Pod IP 上，其余 Worker 则正常 [[29]](https://github.com/apache/apisix/issues/14149)。约 $`1 / \text{worker\_count}`$ 的请求持续打向已销毁或被复用的旧 IP，触发 499 超时或 404。报告方在生产环境不同服务上命中 4 次，最长僵死超 5.5 小时，直至人工删除后端 Pod 才触发新版本恢复。
- **源码级根因**：`shdict` 仅保证单次调用原子，无跨键事务。APISIX 3.10.0（`init.lua`）及 3.18 / 3.19（`core.lua`）更新 Endpoints 时拆成两次独立 `safe_set()`，且先写版本号键 `<svc>#version`（JSON 的 CRC32），再写内容键 `<svc>`：

```lua
-- Apache APISIX Issue #14149 写序竞态窗口（两次独立 safe_set）
_, err = handle.endpoint_dict:safe_set(endpoint_key .. "#version", endpoint_version)
-- <<< 竞态窗口: 另一 Worker 读到新版本 V_new != 本地 V_old，随后读 <svc> 拿到旧内容 Content_old，
--     将 {Content_old, V_new} 存入本进程 lrucache，此后版本恒相等，永久僵死！
_, err = handle.endpoint_dict:safe_set(endpoint_key, endpoint_content)
```

受害 Worker 缓存下「旧内容 + 新版本」组合后，后续请求比对 `lrucache` 版本与 `<svc>#version` 恒为一致，便永远不再重读内容键。
- **修复与启示**：2026 年 11 月 6 日合入的 PR `#14167` 移除 `#version` 双键校验，改为每服务单键写入 `shdict` 并由 Worker `lrucache` 按短 TTL 刷新 [[30]](https://github.com/apache/apisix/pull/14167)。凡需版本号校验的状态，宜将版本号与载荷打包进同一个键单次原子写入，避免跨键读写撕裂。

### 5.3 【公开事故】`lua-resty-mlcache` 共享内存 IPC 索引空洞拖慢失效广播百倍（`#130`，2026）

- **背景与现象**：2026 年 9 月 7 日，`lua-resty-mlcache` Issue `#130` 披露：当共享内存 IPC 区耗尽报 `failed to insert event in shm: no memory` 时，每条 HTTP 请求里调用 `cache:update()` 的 Worker 会持续陷入 `could not poll ipc events: timeout`，请求叠加 300 ms 延迟且在清空共享内存前无法自行追平 [[28]](https://github.com/thibaultcha/lua-resty-mlcache/issues/130)。
- **源码级根因**：`ipc.lua` 的 `broadcast()` 先调 `dict:incr(INDEX_KEY, 1, 0)` 消耗序号 `idx`，再调 `dict:set(idx, event)` 写入事件体。当 `set()` 因 `no memory` 失败时，函数在写 `FORCIBLE_KEY` 前即退出，序号 `idx` 永久留洞。2.8.0 之前，已越过索引 0 的在线 Worker 调用 `poll()` 遇到空洞会耗尽整整 0.3 s 超时才把 `self.idx` 推进 1 格；百余甚至数千连续空洞叠加持续写入，令消费者永久落后。
- **修复与定量收益**：2.8.0 引入有界跳洞扫描 `MAX_HOLE_SCAN = 1000`，单轮超时后向前扫描最多 1,000 格直达下一个存活事件。按 `calc/19.py` 复算 100 个连续空洞模型：

| 恢复版本（100 连续空洞，`timeout = 0.3 s`） | 追平所需 `poll()` 次数 | 累计烧毁超时 | 恢复加速 |
|---|---|---|---|
| 2.8.0 之前（每调步进 1 格） | 101 次 | 30.0 s | 1 倍 |
| 2.8.0（`MAX_HOLE_SCAN = 1000`） | 2 次 | 0.3 s | 100 倍 |

- **机制启示**：IPC 需独享共享区并预留冗余，同时把 `cache:update()` 迁至 `ngx.timer.every` 后台周期轮询，隔离数据面尾延迟。

### 5.4 【示意】16 Worker 80,000 req/s 网关单区混存碎片与全扫冻结治理算例

以下为按机制构造的示意场景，数字为算例，全部算式与输出见 `calc/19.py` 第 5 节。

设一台 16 Worker 网关（单进程 5,000 req/s，总计 80,000 req/s）在单块 64 MiB `lua_shared_dict`（可用约 16,288 页、63.62 MiB）内混存两类对象且未配 L1：
- **限流计数**：40,000 键，32 B 键 + 8 B `double`，原始 `68 + 32 + 8 = 108 B` 落入 128 B 槽，理论占 1,250 页（4.88 MiB）；
- **路由策略 JSON**：目标 10,000 条，32 B 键 + 4,000 B 值，原始 4,100 B 越过 4,096 B 线被迫升为 8,192 B（2 张物理连续空闲页，浪费 4,092 B 即 49.95%，满容需 20,000 页即 78.125 MiB）；
- **监控采集**：Worker 15 每 15 s 在 `/metrics` 内对 50,000 键调用 `get_keys(0)`。

稳态后三类瓶颈叠加：其一，128 B 半空页与双页块交错，残留 4,608 张孤立单页时 `free_space()` 仍报 18.0 MiB，新写 4,100 B 策略却因凑不出相邻双页在 30 轮强驱逐后仍报 `no memory`；其二，`get_keys(0)` 每次持锁约 10.0 ms（第 1 遍 1.25 ms + 第 2 遍 8.75 ms），阻滞约 800 个在途请求；其三，80,000 req/s 直读策略每秒触发 80,000 次全局锁与 305.2 MiB/s `GCstr` 拷贝。

实施四步改造：按体积拆分 `rl_dict`（16 MiB 纯 128 B 槽）、`policy_l2`（64 MiB）与 `ipc_dict`（8 MiB）；将策略 JSON 瘦身至 3,800 B（原始 3,900 B 落入单页 4,096 B，省 50% 内存、取消双页连续约束且避开持锁 `malloc()`）；前置 10,000 槽 L1 `resty.lrucache`（99.5% 命中）；拔除 `/metrics` 中的 `get_keys(0)`。改造前后定量对照如下：

| 治理维度（16 Worker，80,000 req/s） | 治理前（单 64 MiB 混存） | 治理后（拆三区 + 3,800 B + L1 99.5%） | 改善幅度 |
|---|---|---|---|
| 单条策略 Slab 分配 | 8,192 B（需双连续页） | 4,096 B（单页，零相邻要求） | 内存减半、消除碎片 |
| 策略读全局锁频次 | 80,000 次/s | 400 次/s | 降低 200 倍 |
| LuaJIT `GCstr` 拷贝率 | 305.2 MiB/s | 1.45 MiB/s | 降低 210.5 倍 |
| 监控抓取引发全节点冻结 | 约 10.0 ms（约 800 请求） | 0 ms | 消除周期性 P99 毛刺 |

![单区混存撕裂页块与分区分层后的十六进程锁流向](assets/19-openresty-shdict-lrucache-locks/fig-09.svg)

---

## 6. 共享字典、Worker 缓存与跨进程锁生产治理 Runbook 清单

- [ ] **按载荷体积与 TTL 物理拆分 `lua_shared_dict`**：将 128 B 限流计数、1–4 KiB 策略缓存、`resty.lock` 锁键与 `mlcache` IPC 分入不同共享区，隔离 `shpool->mutex` 并防止小槽半空页割裂大对象连续页。
- [ ] **用 `68 + key_len + value_len` 审计 Slab 悬崖并压进单页**：让小键落入 128 B（`key + val <= 60 B`）、大对象落入 2,048 B 或 4,096 B（`key + val <= 4,028 B`），既避开双连续页碎片，也避免超 4,096 B `str_buf_size` 触发锁内 `malloc()`。
- [ ] **在 CI 静态拦截 `get_keys(0)` 与无参 `flush_expired(0)`**：热路径与 `/metrics` 禁止无界扫描大字典；后台物理清理通过单 Worker `ngx.timer.every` 配合小批量 `flush_expired(500)` 分摊锁期。
- [ ] **隔离永不过期冷键（`exptime == 0`）与短 TTL 热键**：避免 `expire(ctx, 1)` 在队尾遇 `expires == 0` 提前中止惰性回收，静态配置宜独立分区或统一设有限 TTL。
- [ ] **监控 `forcible` 与 `no memory` 而非只盯 `free_space()`**：为 `set`/`safe_set` 的 `forcible == true` 与分配错误率建独立告警，不以 `free_space()` 整页数代替碎片健康度判断。
- [ ] **按物理高水位线核算容器内存配额**：共享内存按需分页写脏后不归还 OS，容器 limit 需覆盖全部 `lua_shared_dict` 总和、$`W \times \text{单 Worker L1 内存}`$ 与 LuaJIT 堆峰值，防 cgroup OOM Kill。
- [ ] **热路径只读对象前置 Worker 级 L1 缓存**：凡单键读超 1,000 req/s 或值为需反序列化对象，接入 `resty.lrucache` 或 `mlcache` 并将 L1 命中率稳定在 95%–99.5% 以上，削减 20–200 倍跨进程锁与 `GCstr` 压力。
- [ ] **高淘汰纯字符串场景切换 `resty.lrucache.pureffi`**：每秒数千次以上新旧键替换的字符串缓存改用 `pureffi`，物理摘除哈希链消除墓碑膨胀，并把 10,000 槽元数据由 1,464.8 KiB 压至 675.1 KiB。
- [ ] **消除跨两个 `shdict` 键的无锁版本校验**：杜绝先写 `<key>#version` 再写 `<key>` 的非原子写序（复现 APISIX `#14149`）；版本号与载荷需打包进单键原子写入，或改用单键加短 TTL 刷新。
- [ ] **升级 `lua-resty-lock` 至含 `c99d6d78` 令牌校验版本并守双检流程**：锁键独享小共享区避免被淘汰，遵循「抢锁前查 L2 → 获锁双检 L2 → 查 L3 回填 → 异常必解锁」，并为慢上游配置合理 `exptime` 与 `resurrect_ttl`。
- [ ] **升级 `lua-resty-mlcache` 至 2.8.0+ 并将 `update()` 迁入后台定时器**：借 `MAX_HOLE_SCAN = 1000` 避免 IPC 空洞卡死，由 `ngx.timer.every`（50–200 ms）驱动轮询隔离数据面延迟；36 核万事件以上高频广播迁移至 `lua-resty-events`（UNIX Socket）。
- [ ] **核对 `lua-nginx-module` 并发补丁与 `ngx_shmtx_lock` 采样基线**：确认线上构建已合入 PR `#2556`（List 解后读修复），并跟踪未合并的 PR `#2573`（`shdict:incr` 建树写序修复）进展；多核 CPU 飙升而吞吐停滞时，用 `perf` / eBPF 火焰图核查 `ngx_shmtx_lock` 与 `sem_wait` 占比（[LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)）。

---

## 延伸阅读

- **本系列联动**：Worker 单 VM 模型见 [LJT-17](./17-openresty-worker-vm-lifecycle.md)；轻线程与 `ngx.sleep` 调度见 [LJT-18](./18-openresty-light-threads-cosocket.md)；`lua-resty-core` FFI 与 `str_buf_size` 复用缓冲见 [LJT-20](./20-openresty-lua-resty-core-ffi.md)；`openresty/luajit2` 表扩展与网关热路径见 [LJT-21](./21-openresty-luajit2-extensions-kong-apisix.md)；混合栈剖析 `ngx_shmtx_lock` 热点见 [LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)。
- **LuaJIT 底层基座**：`GCstr` 驻留与 `string.buffer` 见 [LJT-02](./02-gcstr-interning-hash-buffer.md)；`GCtab` 墓碑与重哈希见 [LJT-03](./03-gctab-array-hash-brent.md)；增量 GC 抖动见 [LJT-13](./13-incremental-tricolor-gc-barriers.md)；GC64 突破低 2 GiB 限制见 [LJT-14](./14-lj-alloc-mmap-memory-arena.md)。
- **兄弟书扩展**：Nginx 1.31.10 `ngx_slab` 与共享区底层见 [Nginx 运维与开发实战（nginx-devops）](https://zyaochen.github.io/nginx-devops/)；跨语言锁争用与容器水位治理见 [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] OpenResty. lua-nginx-module src/ngx_http_lua_shdict.h (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.h](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.h)

[2] OpenResty. lua-nginx-module src/ngx_http_lua_shdict.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c)

[3] OpenResty. lua-nginx-module src/ngx_http_lua_directive.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_directive.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_directive.c)

[4] OpenResty. lua-nginx-module Official Reference Documentation (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/README.markdown](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/README.markdown)

[5] Nginx. nginx src/core/ngx_rbtree.h (release-1.31.10) (2026) [https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_rbtree.h](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_rbtree.h)

[6] Nginx. nginx src/core/ngx_slab.h (release-1.31.10) (2026) [https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_slab.h](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_slab.h)

[7] Nginx. nginx src/core/ngx_slab.c (release-1.31.10) (2026) [https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_slab.c](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_slab.c)

[8] Nginx. nginx src/core/ngx_shmtx.h (release-1.31.10) (2026) [https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_shmtx.h](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_shmtx.h)

[9] Nginx. nginx src/core/ngx_shmtx.c (release-1.31.10) (2026) [https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_shmtx.c](https://github.com/nginx/nginx/blob/release-1.31.10/src/core/ngx_shmtx.c)

[10] OpenResty. lua-resty-core lib/resty/core/shdict.lua (v0.1.32) (2026) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/shdict.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/shdict.lua)

[11] OpenResty. lua-resty-core lib/resty/core/base.lua (v0.1.32) (2026) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua)

[12] OpenResty. lua-resty-lrucache lib/resty/lrucache.lua (v0.15) (2025) [https://github.com/openresty/lua-resty-lrucache/blob/v0.15/lib/resty/lrucache.lua](https://github.com/openresty/lua-resty-lrucache/blob/v0.15/lib/resty/lrucache.lua)

[13] OpenResty. lua-resty-lrucache lib/resty/lrucache/pureffi.lua (v0.15) (2025) [https://github.com/openresty/lua-resty-lrucache/blob/v0.15/lib/resty/lrucache/pureffi.lua](https://github.com/openresty/lua-resty-lrucache/blob/v0.15/lib/resty/lrucache/pureffi.lua)

[14] OpenResty. lua-resty-lrucache Official Documentation (v0.15) (2025) [https://github.com/openresty/lua-resty-lrucache/blob/v0.15/README.markdown](https://github.com/openresty/lua-resty-lrucache/blob/v0.15/README.markdown)

[15] OpenResty. lua-resty-lock lib/resty/lock.lua (v0.10) (2026) [https://github.com/openresty/lua-resty-lock/blob/v0.10/lib/resty/lock.lua](https://github.com/openresty/lua-resty-lock/blob/v0.10/lib/resty/lock.lua)

[16] lijunlong (OpenResty). lua-resty-lock commit c99d6d78: prevent expired owners from changing successor locks (2026) [https://github.com/openresty/lua-resty-lock/commit/c99d6d785da18cc3ed62477a652b459599d17ed6](https://github.com/openresty/lua-resty-lock/commit/c99d6d785da18cc3ed62477a652b459599d17ed6)

[17] Thibault Charbonnier. lua-resty-mlcache lib/resty/mlcache.lua (2.8.0) (2026) [https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/lib/resty/mlcache.lua](https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/lib/resty/mlcache.lua)

[18] Thibault Charbonnier. lua-resty-mlcache lib/resty/mlcache/ipc.lua (2.8.0) (2026) [https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/lib/resty/mlcache/ipc.lua](https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/lib/resty/mlcache/ipc.lua)

[19] Thibault Charbonnier. lua-resty-mlcache Official Documentation (2.8.0) (2026) [https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/README.md](https://github.com/thibaultcha/lua-resty-mlcache/blob/2.8.0/README.md)

[20] Yichun Zhang. How to Fix Memory Fragmentation in Nginx Shared Memory Zones (2020) [https://blog.openresty.com/en/nginx-shm-frag/](https://blog.openresty.com/en/nginx-shm-frag/)

[21] Yichun Zhang. How OpenResty and Nginx Shared Memory Zones Consume RAM (2020) [https://blog.openresty.com/en/how-nginx-shm-consume-ram/](https://blog.openresty.com/en/how-nginx-shm-consume-ram/)

[22] Yichun Zhang. Nginx Memory Usage Explained (2020) [https://blog.openresty.com/en/how-or-alloc-mem/](https://blog.openresty.com/en/how-or-alloc-mem/)

[23] Chrono Law (Kong). NGINX & OpenResty Event Handling Strategy for CPU Efficiency (2022) [https://konghq.com/blog/engineering/nginx-openresty-event-handling-strategy-for-cpu-efficiency](https://konghq.com/blog/engineering/nginx-openresty-event-handling-strategy-for-cpu-efficiency)

[24] p0pr0ck5. lua-nginx-module PR #1287: optimize: implement rwlock around shared dictionary access (2018) [https://github.com/openresty/lua-nginx-module/pull/1287](https://github.com/openresty/lua-nginx-module/pull/1287)

[25] zhuizhuhaomeng. lua-nginx-module PR #2556: Shared-dictionary list methods read nodes after releasing the mutex (2026) [https://github.com/openresty/lua-nginx-module/pull/2556](https://github.com/openresty/lua-nginx-module/pull/2556)

[26] lgang06. lua-nginx-module Issue #2571: shdict:incr() can create an unreadable key after a CRC32 collision (2026) [https://github.com/openresty/lua-nginx-module/issues/2571](https://github.com/openresty/lua-nginx-module/issues/2571)

[27] quatrecentdouze. lua-nginx-module PR #2573: bugfix: shdict:incr() with init after crc32 collision (2026) [https://github.com/openresty/lua-nginx-module/pull/2573](https://github.com/openresty/lua-nginx-module/pull/2573)

[28] TheophileDiot. lua-resty-mlcache Issue #130: poll() only steps over one lost event per call (2026) [https://github.com/thibaultcha/lua-resty-mlcache/issues/130](https://github.com/thibaultcha/lua-resty-mlcache/issues/130)

[29] hahait. Apache APISIX Issue #14149: kubernetes discovery write-order race in shared dict (2026) [https://github.com/apache/apisix/issues/14149](https://github.com/apache/apisix/issues/14149)

[30] moonming. Apache APISIX PR #14167: refresh kubernetes endpoint cache by ttl instead of version key (2026) [https://github.com/apache/apisix/pull/14167](https://github.com/apache/apisix/pull/14167)

---

上一篇：[LJT-18｜OpenResty 生产运行时与线上诊断｜ngx.thread 轻线程、Cosocket 非阻塞 epoll 调度与连接池保活](./18-openresty-light-threads-cosocket.md) · [目录](./README.md) · 下一篇：[LJT-20｜OpenResty 生产运行时与线上诊断｜lua-resty-core FFI 化重构、ngx.re PCRE2 JIT 与零拷贝缓冲](./20-openresty-lua-resty-core-ffi.md)
