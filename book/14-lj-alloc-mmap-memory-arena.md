# LJT-14｜垃圾回收与内存分配器｜lj_alloc（dlmalloc 变体）、低 2 GiB mmap 约束与 GC64 内存治理

> 垃圾回收器决定对象何时在语义上死亡，内存分配器决定物理页何时回到操作系统。LuaJIT 2.1 为了把 64 位 `TValue` 压在 8 字节内，内置了 1,485 行定制版 `dlmalloc`（`src/lj_alloc.c`），以每虚拟机独占 `malloc_state` 换取零锁分配与受控的低位虚拟地址空间；也正是这份与页表之间的底层契约，衍生出非 GC64 的 2 GiB 寻址墙、ARM64 的 `mremap` 越界崩溃、隐藏段头偏移漏释放，以及 `collectgarbage("count")` 回落后进程 RSS 仍居高不下的线上迷局。

## 导读 · 先给结论

排查 LuaJIT 与 OpenResty 线上内存告警时，最常见的误区是把 GC 逻辑计数当成操作系统常驻内存（RSS）。[LJT-13](./13-incremental-tricolor-gc-barriers.md) 拆解了增量三色标记清除 GC 的清扫节拍；对象经 `lj_mem_free` 穿过 `g->allocf` 后，物理页是滞留空闲池、被碎片钉死还是立刻 `munmap` 退页，完全取决于分配器与内核虚拟内存子系统。

对照官方 LuaJIT 2.1（commit `b82d612fe6`）、OpenResty `openresty/luajit2`（`v2.1-20261117`）与 `lua-nginx-module`（`v0.10.31`）源码，核心结论如下：

- **每 VM 独占的精简 `dlmalloc` 变体**：`src/lj_alloc.c` 源于 Doug Lea `dlmalloc pre-2.8.4`，剔除全局锁与 `sbrk`，用 872 B `malloc_state`（LP64，含头占 880 B）管理 32 槽 `smallbin`（64 位有效 28 槽，32–248 B）、32 槽按位 Trie `treebin`（256 B 至 12 MiB 以上）、`dv`/`top` 缓存块与 8 B 边界标记，固定 `MALLOC_ALIGNMENT = 8`。
- **非 GC64 x86-64 强制自带分配器**：`!LJ_GC64` 下 `checkptr31` 将全堆锁在低 2 GiB（`LJ_ALLOC_MBITS = 31`），系统 `malloc` 无法保证区间；Linux `MAP_32BIT` 实给仅低 1 GiB，撞墙后永久回退 30 轮线性（步长 16 MiB）加 PRNG 随机的 `mmap_probe` 探测。
- **RSS 与 `collectgarbage("count")` 背离根源**：`collectgarbage("count")` 只读 `g->gc.total`，看不见 `lj_alloc` 空闲池、JIT `lj_mcode.c` 独立 `mmap`（OpenResty `maxmcode` 默认 40 MiB）、C/FFI 堆与 Nginx 池；非直映段须整段归空并过 255 计数扫段或 `topsize > 2 MiB` 触发 `alloc_trim` 才退页，单个 32 B 对象可钉死整段 128 KiB（4,096 倍放大）。
- **GC64 解锁 `SYSMALLOC` 与 `lua_newstate`，但 47 位红线仍在**：`LJ_GC64=1` 扩至 128 TiB（放大 65,536 倍），允许 `-DLUAJIT_USE_SYSMALLOC` 切入 glibc / `jemalloc` 及自定义 `lua_Alloc`；但 `checkptr47` 仍守低 47 位，ARM64 48 位 VA 曾因 `mremap(MREMAP_MAYMOVE)` 越界崩溃（`LuaJIT#671`），x86-64 LA57 亦需切换前核验。
- **隐藏段头偏移与 8 字节对齐暗礁**：`add_segment` 在旧段余量 72–88 B 时将段头前移越过 64 B `TOP_FOOT_SIZE`，曾致 `release_unused_segments` 永久跳过全空段（`9b5e837ac2` 修复）；`lj_alloc` 固定 8 B 对齐，在 `lua_newuserdata` 上 placement-new 16 B 对齐 C++17 对象会触发 `movaps` `SIGBUS`。

![分配器四代演进：从低2GiB硬墙到GC64自由选型](assets/14-lj-alloc-mmap-memory-arena/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | 定制 `dlmalloc` 内核：`mstate`、`smallbin`/`treebin` 与边界标记 | `lj_alloc.c`、`lj_alloc.h` | `fig-02`、`fig-03` |
| 第 2 章 | 低 2 GiB 与低 47 位约束、`MAP_32BIT` 1 GiB 墙与 `mmap_probe` | `lj_alloc.c`、`lj_def.h`、`lj_mcode.c`、`lj_arch.h` | `fig-04`、`fig-05` |
| 第 3 章 | `g->gc.total` 盲区、128 KiB 段滞留与 `alloc_trim` 归还机制 | `lj_gc.c`、`lj_alloc.c`、`lj_mcode.c`、`openresty/luajit2` | `fig-06`、`fig-07` |
| 第 4 章 | `LJ_GC64` + `LUAJIT_USE_SYSMALLOC`、`jemalloc` 与 `lua_newstate` 协议 | `lib_aux.c`、`lj_state.c`、`lj_api.c`、`Makefile` | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 32 Worker 网关 RSS 治理示意算例 | `LuaJIT#671`、`#1157/#1179`、`#1161`/`pdns#13766` | `fig-09` |
| 第 6 章 | 12 条多 Worker 内存诊断与分配器治理 Runbook 清单 | RSS 归因、段释放核验、GC64/`jemalloc` 切换门禁 | 12 条检查项 |

---

## 1. 定制 dlmalloc 内核：每 VM 独立 mstate、双层分桶与边界标记

脚本虚拟机的内存分配面临两个互相拉扯的目标：热路径指令要短，返回指针还要遵守虚拟机的地址位宽契约。LuaJIT 在 `src/lj_alloc.c`（1,485 行，OpenResty `openresty/luajit2` `v2.1-20261117` 逐字节沿用）中对 Doug Lea `dlmalloc pre-2.8.4` 做了面向单线程 VM 的深度裁剪 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c) [[14]](https://gee.cs.oswego.edu/dl/html/malloc.html)。

### 1.1 为什么 LuaJIT 不直接用系统 malloc：零锁、8 字节紧凑与地址契约

通用 C 分配器（glibc `ptmalloc2`、`jemalloc`、Windows `HeapAlloc`）面向任意多线程程序，自带三项固定税：互斥锁或 TLS tcache 查找、`sbrk`/`mmap` 混合堆兼容，以及 16 B 强制对齐。LuaJIT 的执行模型与这三点逐一错位：

1. **严格单线程所有权**：一个 `global_State` 同一时刻只由单 OS 线程驱动。OpenResty 每个 Nginx Worker 在 `ngx_http_lua_util.c:235` 调 `luaL_newstate()` 创建私有 VM，进程间零共享 Lua 堆 [[13]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)。`lj_alloc.c` 删尽原版锁宏与原子操作，整套 `malloc_state` 零锁运行。
2. **8 字节对齐与低元数据税**：`TValue`（8 B）、`GCstr` 头（24 B）、`Node`（24 B）、`GCtab`（64 B）均按 8 B 对齐。`lj_alloc.c:39` 将 `MALLOC_ALIGNMENT` 钉为 `8U`，单块净开销仅 8 B（`CHUNK_OVERHEAD = sizeof(size_t)`），避免 glibc 16 B 对齐在 24/40/56 B 小请求上额外浪费 8 B。
3. **强制虚拟地址窗口**：非 GC64 x86-64 要求全堆落于低 2 GiB，GC64 要求落于低 47 位（128 TiB）。系统 `malloc` 不承诺地址区间，内置 `lj_alloc` 直接接管 `mmap` / `VirtualAlloc` 实现源头守卫 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/Makefile)。

裁剪后，`src/lj_alloc.h` 仅暴露 4 个受 `#ifndef LUAJIT_USE_SYSMALLOC` 门控的内部符号：`lj_alloc_create`、`lj_alloc_setprng`、`lj_alloc_destroy` 与 `lj_alloc_f` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.h)。同时，`src/lj_alloc.c:41-44` 重调了 4 个关键系统阈值：

| 宏常数 | `lj_alloc.c` 取值 | 原版 `dlmalloc 2.8.x` 常见默认值 | 工程意图与对 RSS 的影响 |
|---|---|---|---|
| `DEFAULT_GRANULARITY` | 128 KiB（131,072 B） | 64 KiB | 减半 `mmap` 频次、提高段连续度；单块钉死整段成本翻倍 |
| `DEFAULT_MMAP_THRESHOLD` | 128 KiB（131,072 B） | 256 KiB | ≥128 KiB 大块直走独立 `mmap`，释放即 `munmap` 退页 |
| `DEFAULT_TRIM_THRESHOLD` | 2 MiB（2,097,152 B） | 2 MiB | `top` 荒野区合并超过 2 MiB 才触发 `alloc_trim` 收缩顶段 |
| `MAX_RELEASE_CHECK_RATE` | 255 | 4095 | 空闲段扫描周期缩短约 16 倍，加快全空段归还 OS |

将 `DEFAULT_GRANULARITY` 与 `DEFAULT_MMAP_THRESHOLD` 对齐在 128 KiB 构成对称边界：小于 128 KiB 走段内切分（按 128 KiB 整倍批发），达到或超过 128 KiB 且现有桶无法承接时直走 `direct_alloc` 独立映射。

### 1.2 `malloc_state` 与初始 128 KiB 段剖面

`luaL_newstate()` 启动 VM 时，`lj_state.c:263-267` 识别哨兵 `LJ_ALLOCF_INTERNAL`（`1237 << 4`），调 `lj_alloc_create(&prng)` 申请首个 128 KiB 段，并将 `struct malloc_state` 作为永久在用块直接嵌在首段头部（`src/lj_alloc.c:1226-1249`）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)：

```c
/* LuaJIT/src/lj_alloc.c:530-543 */
struct malloc_state {
  binmap_t   smallmap, treemap;          /* 8 B: 小块/树桶 32 位非空位图 */
  size_t     dvsize, topsize;            /* 16 B: dv 与 top 荒野区字节数 */
  mchunkptr  dv, top;                    /* 16 B: dv 与 top 指针 */
  size_t     trim_check, release_checks; /* 16 B: 收缩阈值与扫段倒计数 */
  mchunkptr  smallbins[(NSMALLBINS+1)*2];/* 528 B: 32 组循环哨兵头 */
  tbinptr    treebins[NTREEBINS];        /* 256 B: 32 棵按位 Trie 根 */
  msegment   seg;                        /* 24 B: 首段记录（链表头） */
  PRNGState  *prng;                      /* 8 B: 指向 global_State->prng */
};
```

按 LP64（`sizeof(size_t) = 8`）逐项核算（经 C 编译器与 `calc/14.py` 校验）：前 8 字段 56 B + `smallbins[66]` 528 B（多 2 槽用于将 `&smallbins[i<<1]` 强转为 `mchunkptr` 复用 `fd`/`bk` 偏移）+ `treebins[32]` 256 B + `seg` 24 B + `prng` 8 B = 872 B，含 8 B 块头占 880 B；段尾留 `TOP_FOOT_SIZE = 64 B`；故初始 `top` 净容量为 $`131{,}072 - 880 - 64 = 130{,}128\text{ B}`$（127.08 KiB）。创建时 `GG_State` 尚未分配，`lj_alloc_create` 暂借栈上 `prng`，就绪后由 `lj_state.c:290` 调 `lj_alloc_setprng` 重绑至常驻 `g->prng`。

![单VM独立mstate布局与Chunk边界标记剖面](assets/14-lj-alloc-mmap-memory-arena/fig-02.svg)

单个内存块在「在用」「空闲小块」「空闲树块」三态下就地复用物理内存（`src/lj_alloc.c:392-397`、`488-498`）：

```c
/* LuaJIT/src/lj_alloc.c:392-397, 488-498 */
struct malloc_chunk {
  size_t prev_foot, head;        /* prev_foot 前块在用时被前块载荷复用；head 存 sz|C|P */
  struct malloc_chunk *fd, *bk;  /* 仅空闲时有效：双向循环链 */
};
struct malloc_tree_chunk {
  size_t prev_foot, head;
  struct malloc_tree_chunk *fd, *bk, *child[2], *parent;
  bindex_t index;                /* 所属 treebin 0..31，共 64 B */
};
```

所有块尺寸为 8 的倍数，`head` 最低两位存 `PINUSE_BIT`（前块在用）与 `CINUSE_BIT`（本块在用），尺寸为 `head & ~3`。块 `p` 在用时，载荷向后借用下一块 `next->prev_foot`，故净开销仅 8 B；释放时载荷区就地改写为 `fd`/`bk`（小块 ≥32 B）或 64 B 树节点（大块 ≥256 B），写 `next->prev_foot = psize` 并清 `next` 的 `PINUSE_BIT`，支撑 $`O(1)`$ 双向合并。

### 1.3 32 槽 `smallbin` 与 32 槽按位 Trie `treebin` 的精确分桶数学

`lj_alloc` 用 32 位位图 `smallmap`、`treemap` 配合硬件位扫描 `lj_ffs`/`lj_fls` 消除空桶遍历。小块层（`NSMALLBINS = 32`、`SMALLBIN_SHIFT = 3`）每槽精确对应 $`S = 8i`$ 字节，经 `request2size` 折算为 $`\max(\text{MIN\_CHUNK\_SIZE},\, (\text{req} + \text{CHUNK\_OVERHEAD} + 7) \mathbin{\&} \sim 7)`$。LP64 下 `MIN_CHUNK_SIZE = 32 B`（`MIN_SMALL_INDEX = 4`），0..3 号槽恒空，活跃小桶 28 槽（索引 4..31，块 32..248 B，请求 1..240 B）；ILP32 下活跃小桶 30 槽（索引 2..31，请求 1..244 B）：

| 平台模型 | `sizeof(size_t)` | `MIN_CHUNK_SIZE` | `MIN_REQUEST` | `MAX_SMALL_REQUEST` | 活跃 `smallbin` 槽 | `sizeof(malloc_state)` | 初始段 `topsize` |
|---|---|---|---|---|---|---|---|
| LP64（x86-64 / ARM64） | 8 B | 32 B | 23 B（≤24 B 归 32 B） | 240 B（块 248 B） | 28 槽（idx 4..31） | 872 B（块 880 B） | 130,128 B（127.08 KiB） |
| ILP32（x86 / ARM32） | 4 B | 16 B | 11 B（≤12 B 归 16 B） | 244 B（块 248 B） | 30 槽（idx 2..31） | 440 B（块 448 B） | 130,592 B（127.53 KiB） |

块尺寸 $`S \ge 256\text{ B}`$（`MIN_LARGE_SIZE = 1 << 8`）进入 32 槽 `treebin`，每槽维护一棵按位数字搜索树（Bitwise Trie），按尺寸二进制高位逐位走 `child[0]`/`child[1]`，同尺寸块挂在 `fd`/`bk` 环上（非代表节点 `parent = 0`，摘链零旋转）。槽号由 `compute_tree_index(S, I)`（`614-625`）算出：令 $`X = \lfloor S / 256 \rfloor`$，$`X > \text{0xFFFF}`$ 归 31 号槽，否则 $`K = \lfloor \log_2 X \rfloor`$：

$$
I(S) = 2K + \left(\left\lfloor \frac{S}{2^{K+7}} \right\rfloor \bmod 2\right), \quad S_{\min}(I) = 2^{\lfloor I/2 \rfloor + 8} + (I \bmod 2) \cdot 2^{\lfloor I/2 \rfloor + 7}
$$

相邻两槽把每个 2 的幂区间一分为二，经 `calc/14.py` 断言验证的代表区间如下：

| `treebin` 索引 | 块尺寸闭区间 `[min, max]` | 区间宽度 | 典型 LuaJIT 对象 |
|---|---|---|---|
| `treebin[0]` / `[1]` | 256..383 B / 384..511 B | 128 B | 小型 `GCtab`（16 槽 `Node` = 384 B）、中等 `GCstr` |
| `treebin[2]` / `[4]` | 512..767 B / 1,024..1,535 B | 256 / 512 B | 协程栈、1 KiB JSON 字符串、32–64 槽表 |
| `treebin[16]` / `[17]` | 65,536..98,303 B / 98,304..131,071 B | 32 KiB | 64 KiB `string.buffer`、128 KiB 阈值前最后档 |
| `treebin[30]` / `[31]` | 8..12 MiB - 1 / ≥12 MiB | 4 MiB / ∞ | 巨型合并空闲块（`X > 0xFFFF` ≥16 MiB 同归 31 槽） |

以 `S = 1,200 B`（`0b100_1011_0000`）为例：$`X = 4, K = 2`$ 落入 `treebin[4]`；`leftshift_for_tree_index(4) = 55` 将分辨位顶到 bit 63 逐位下潜，遇同尺寸节点挂入 `fd`/`bk` 环。`unlink_large_chunk`（`767-811`）优先从同尺寸环顶替，独苗则提拔最深叶节点接管子树，64 KiB 以内树高不超过 12 层。

### 1.4 六级快慢路径：`dv`、`top`、边界标记双向合并与 `direct_alloc`

单次 `lj_alloc_malloc`（`src/lj_alloc.c:1269-1350`）沿六级路径逐层降级：

![lj_alloc单次分配六级快慢路径决策树](assets/14-lj-alloc-mmap-memory-arena/fig-03.svg)

1. **路径 1：精确或 +8 B 零余料 `smallbin` 命中（`1274-1289`）**。`nsize <= 240 B` 时检测 `(smallmap >> idx) & 0x3U`，命中则无分支 `idx += ~smallbits & 1` 摘取 `idx` 或大 8 B 的 `idx + 1` 首块（8 B 无法分裂），零分裂、不扰动 `dv`。
2. **路径 2：`dv`（Designated Victim）局部性顺切（`1324-1339`）**。`nb <= dvsize` 时从 `dv` 前端切走 `nb`，余量 ≥32 B 留作新 `dv`，否则整块吸纳。同请求连续创建的小对象落入同一批 L1 缓存行，释放时亦能成片合并。
3. **路径 3：更大 `smallbin` 或 `tmalloc_small` 切分并换 `dv`（`1290-1314`）**。用 `lj_ffs` 取最小可用高号小桶（或经 `tmalloc_small` 取最低 `treebin` 最左叶），切余交 `replace_dv` 接任 `dv`，旧 `dv` 退回小桶。
4. **路径 4：`tmalloc_large` 按位 Trie 最佳适配（`1130-1191`）**。对 >240 B 请求按位下潜并用 `rst` 记最深未走右子树，断链后沿 `rst`（或更高非空桶）最左子链定位最小上界 `v`；仅当 `v` 比 `dv` 更紧致时切分 `v`，否则落回路径 2。
5. **路径 5：`top` 切割与 `alloc_sys` 128 KiB 扩段（`983-1040`）**。依次切 `top` 或按 128 KiB 整倍 `CALL_MMAP`。拿回 `tbase` 后先尝试向后追加延长 `top`（`tbase == sp->base + sp->size`）或经 `prepend_alloc` 向前拼接（`sp->base == tbase + tsize`）；均不连续时调 `add_segment`（`935-979`）在旧段末尾写入隐藏 `malloc_segment` 节点与 `FENCEPOST_HEAD` 尾哨兵，新段挂表头。
6. **路径 6：`direct_alloc` 独立 `mmap`（`825-843`）**。`alloc_sys` 入口凡 `nb >= 128 KiB` 先调 `direct_alloc` 按页对齐独立映射，打 `IS_DIRECT_BIT` 且清 `PINUSE_BIT`，释放时直接 `CALL_MUNMAP` 立还内核。

对称地，`lj_alloc_free`（`1352-1421`）靠 `PINUSE_BIT` 与 `CINUSE_BIT` 完成 $`O(1)`$ 双向合并：

| 物理前驱（`!pinuse`） | 物理后继（`!cinuse`） | `lj_alloc_free` 动作 | 退还 OS 触发点 |
|---|---|---|---|
| `IS_DIRECT_BIT` | — | 直接 `CALL_MUNMAP` 返回 | 立即归还内核 |
| 在用 | 在用 | 写 `next->prev_foot`、清 `PINUSE_BIT`，插小桶/树桶 | 插树桶递减 `release_checks` |
| 空闲（非 `dv` / `dv`） | `top` | 摘前驱（或清 `dv`）并入 `m->top` | `topsize > trim_check` 调 `alloc_trim` |
| `dv` | 在用 | 原地累加 `fm->dvsize`，零摘链 | 否 |
| 任意 | 普通空闲块或 `dv` | 合并后继；非 `dv` 插回小桶/树桶 | 插树桶递减 `release_checks`，归零扫段 |

`lj_alloc_realloc`（`1423-1471`）含三条快路径：直映块走 `direct_resize`（缩容差 ≤64 KiB 即 `DEFAULT_GRANULARITY >> 1` 时保留防抖，否则调 `CALL_MREMAP`）；普通块缩容余量 ≥32 B 原地切尾；普通块紧邻 `top` 且 `oldsize + topsize > nb` 无拷贝吞并 `top`；其余回退 `malloc + memcpy + free`。`lj_alloc_f` 外层直接忽略 `osize`，一切以 `chunksize(p)` 为准。

---

## 2. 指针宽度决定的虚拟地址牢笼：低 2 GiB、`MAP_32BIT` 与 47 位探测

内部切分之外，`lj_alloc` 与内核页表之间的地址范围契约，才是决定非 GC64 无法使用系统分配器的根本约束。

### 2.1 从 `TValue` 位宽到 `checkptrGC`：为什么非 GC64 x86-64 被锁死低 2 GiB

[LJT-01](./01-tvalue-nan-tagging-gc64.md) 拆解了 8 B `TValue` 的两代位域：`!LJ_GC64` 下 `GCRef` 宽 32 位，`LJ_GC64` 下低 47 位为指针、高 17 位为静默 NaN 与类型标签 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。对应守卫宏定义在 `src/lj_def.h:107-110` [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)：

```c
/* LuaJIT/src/lj_def.h:107-110 */
#define checkptr31(x)	(((uint64_t)(uintptr_t)(x) >> 31) == 0)
#define checkptr32(x)	((uintptr_t)(x) == (uint32_t)(uintptr_t)(x))
#define checkptr47(x)	(((uint64_t)(uintptr_t)(x) >> 47) == 0)
#define checkptrGC(x)	(LJ_GC64 ? checkptr47((x)) : LJ_64 ? checkptr31((x)) : 1)
```

x86-64 非 GC64 守卫 `checkptr31`（2 GiB）而非 `checkptr32`（4 GiB），源于两重约束：一是 x86-64 指令中的 32 位立即数与 `[reg + disp32]` 位移按有符号扩展，bit 31 为 1 会被扩展为高地址；二是 2026 年 2 月 `LuaJIT#1430`（commit `eff4006837`）证实 `-DLUAJIT_DISABLE_JIT -DLUAJIT_DISABLE_GC64` 纯解释器同样依赖低 2 GiB 假设，故 `lj_alloc.c:103-105` 将 `LJ_ALLOC_MBITS = 31` 覆盖全部非 GC64 x64 构建。启动时 `lj_state.c:271` 校验 `checkptrGC(GG)`，运行期 `lj_gc.c:877`、`890` 在 `-DLUA_USE_ASSERT` 下逐次核验 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。

![非GC64低2GiB与GC64低47位地址边界对照](assets/14-lj-alloc-mmap-memory-arena/fig-05.svg)

各 64 位模式与内核 VA 上限对比（`calc/14.py` 核验）：

| 运行模式 / 内核虚拟地址空间 | 有效位宽 | 上限容量 | 相对 2 GiB 倍数 | `lj_alloc.c` 映射策略 |
|---|---|---|---|---|
| x86-64 `!LJ_GC64` + Linux `MAP_32BIT` | 30 位（实给） | 1 GiB | 0.5× | 先试 `MAP_32BIT`，失败切 `mmap_probe` |
| x86-64 `!LJ_GC64`（`LJ_ALLOC_MBITS=31`） | 31 位 | 2 GiB | 1× | POSIX `mmap_probe`；Win64 `NtAllocateVirtualMemory(zbits=1)` |
| 其他 64 位 `!LJ_GC64`（`LJ_ALLOC_MBITS=32`） | 32 位 | 4 GiB | 2× | `mmap_probe` 探测低 4 GiB |
| `LJ_GC64=1`（x86-64 / ARM64 / MIPS64） | 47 位 | 128 TiB | 65,536× | `mmap_probe` 守卫低 47 位（ARM64 禁 `mremap` 搬移） |
| ARM64 Linux 48 位 VA 内核 | 48 位 | 256 TiB | 131,072× | `128..256 TiB` 高半区违反 `checkptr47` |
| x86-64 Linux 5 级页表（LA57） | 56 位用户 VA | 65,536 TiB | 33,554,432× | 默认低 47 位优先，高 hint 或低区满时可能越界 |

### 2.2 Linux `MAP_32BIT` 的 1 GiB 隐形墙与 `mmap_probe` 三十轮探测

早年 LuaJIT 2.0 依赖 Linux `MAP_32BIT`（`mmap(2)` 手册称前 2 GiB [[16]](https://man7.org/linux/man-pages/man2/mmap.2.html)），但内核实际仅放行约 1 GiB，使非 GC64 OpenResty Worker 常在 700–900 MiB 抛出 `not enough memory` [[19]](https://blog.openresty.com/en/luajit-gc64-mode/)。2016 年 4 月 18 日，Mike Pall 以 commit `0c6fdc1039` 重写块映射器（`src/lj_alloc.c:228-310`）[[20]](https://github.com/LuaJIT/LuaJIT/commit/0c6fdc1039a3a4450d366fba7af4b29de73f0dc6)：

```c
/* LuaJIT/src/lj_alloc.c:228-274 (节选) */
#define LJ_ALLOC_MMAP_PROBE_MAX     30
#define LJ_ALLOC_MMAP_PROBE_LINEAR  5
#define LJ_ALLOC_MMAP_PROBE_LOWER   ((uintptr_t)0x4000)

static void *mmap_probe(PRNGState *rs, size_t size)
{
  static uintptr_t hint_addr = 0;
  int olderr = errno, retry;
  for (retry = 0; retry < LJ_ALLOC_MMAP_PROBE_MAX; retry++) {
    void *p = mmap((void *)hint_addr, size, MMAP_PROT, MMAP_FLAGS_PROBE, -1, 0);
    uintptr_t addr = (uintptr_t)p;
    if ((addr >> LJ_ALLOC_MBITS) == 0 && addr >= LJ_ALLOC_MMAP_PROBE_LOWER &&
        ((addr + size) >> LJ_ALLOC_MBITS) == 0) {
      hint_addr = addr + size;
      errno = olderr;
      return p;
    }
    if (p != MFAIL) munmap(p, size);
    else if (errno == ENOMEM) return MFAIL;
    if (hint_addr) {
      if (retry < LJ_ALLOC_MMAP_PROBE_LINEAR) {
        hint_addr += 0x1000000;  /* 步进 16 MiB */
        if (((hint_addr + size) >> LJ_ALLOC_MBITS) != 0) hint_addr = 0;
        continue;
      } else if (retry == LJ_ALLOC_MMAP_PROBE_LINEAR) {
        hint_addr = 0;           /* 第 6 轮清 hint 取内核 ASLR 空洞 */
        continue;
      }
    }
    do {
      hint_addr = lj_prng_u64(rs) & (((uintptr_t)1 << LJ_ALLOC_MBITS) - LJ_PAGESIZE);
    } while (hint_addr < LJ_ALLOC_MMAP_PROBE_LOWER);
  }
  errno = olderr;
  return MFAIL;
}
```

![mmap_probe三十轮探测与1GiB墙回退](assets/14-lj-alloc-mmap-memory-arena/fig-04.svg)

这套状态机有五项关键细节：
1. **单向回退棘轮**：`mmap_map32` 先试 `MAP_32BIT`，撞 1 GiB 墙失败即永久置 `static int fallback = 1`，后续请求全部切入 `mmap_probe` 榨满 2 GiB。
2. **连续性优先与 30 轮节拍**：命中后推进 `hint_addr = addr + size` 促成段合并；已有 `hint_addr` 遇阻后，前 5 次失败（`retry = 0..4`）按 16 MiB（`0x1000000`）线性跨越 80 MiB，第 6 次失败（`retry = 5`）置零 `hint_addr` 令第 7 轮（`retry = 6`）做一次无提示 ASLR 探测，若仍越界再于第 8..30 轮（23 轮）用安全播种的 `lj_prng_u64` 随机试探，越界即 `munmap` 丢弃。
3. **首尾双端校验**：2018 年 commit `646148e747` 补齐 `((addr + size) >> LJ_ALLOC_MBITS) == 0`，杜绝段首合规而段尾越界 [[21]](https://github.com/LuaJIT/LuaJIT/commit/646148e747759f0af3b47f9bd287cedd7e174631)。
4. **低区禁入与 `ENOMEM` 早停**：拒绝低于 `0x4000`（16 KiB）的零页附近地址，遇 `ENOMEM` 立刻退出；2026 年 10 月 commit `3f549af5e9`（`#1525`）在 DragonFlyBSD 上去除 `MAP_TRYFIXED`，防止并发建 VM 撞到同一 `hint_addr` 误报 `ENOMEM`。
5. **跨平台变体**：Win64 非 GC64 调 `ntdll.dll` `NtAllocateVirtualMemory(NTAVM_ZEROBITS = 1)` 锁低 2 GiB，直映块加 `MEM_TOP_DOWN`；FreeBSD < 10 非 GC64 将 `RLIMIT_DATA` 压至 64 KiB 防数据段侵占低 2 GiB。

### 2.3 ARM64 48 位 VA、`mremap` 搬移越界与 MCode 独立映射

未开 LA57 的 x86-64 Linux 用户 VA 天然仅 47 位（128 TiB），而 ARM64 Linux 默认开放 48 位用户 VA（256 TiB）且自顶向下分配。`mmap_probe` 守住了新段映射，但 `direct_resize` 扩容直映块调用 `mremap(..., MREMAP_MAYMOVE)` 时，内核无法原地扩展便会忽略地址提示把块搬进 48 位高半区 [[17]](https://man7.org/linux/man-pages/man2/mremap.2.html) [[24]](https://github.com/LuaJIT/LuaJIT/issues/671)。2021 年 commit `67dbec82f4` 在 `src/lj_alloc.c:368-372` 对 ARM64 强制 `CALL_MREMAP_NOMOVE` [[25]](https://github.com/LuaJIT/LuaJIT/commit/67dbec82f4f05a416a78a560a726553beaa7a223)：

```c
/* LuaJIT/src/lj_alloc.c:366-372 */
#define CALL_MREMAP_NOMOVE	0
#define CALL_MREMAP_MAYMOVE	1
#if LJ_64 && (!LJ_GC64 || LJ_TARGET_ARM64)
#define CALL_MREMAP_MV		CALL_MREMAP_NOMOVE
#else
#define CALL_MREMAP_MV		CALL_MREMAP_MAYMOVE
#endif
```

同时，`src/lj_arch.h:304` 将 ARM64 的 `LJ_PAGESIZE` 定义为 16384（16 KiB），x86-64 为 4096（4 KiB）[[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)，使 ARM64 下 `direct_alloc` 与 `mmap_probe` 均按 16 KiB 对齐。除托管堆外，`src/lj_mcode.c` 独立维护绕过 `g->allocf` 的 JIT 机器码映射 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c)：服从 W^X 权限切换（macOS 走 `MAP_JIT`）与 `LJ_TARGET_JUMPRANGE` 相对跳距（x86-64 ±2 GiB、ARM64 ±128 MiB），按 `sizemcode`（64 KiB）在 `lj_vm_exit_handler` 附近探测（见 [LJT-11](./11-linear-scan-regalloc-mcode.md)）。

---

## 3. 空闲池滞留与 RSS 谜题：为什么 `collectgarbage("count")` 回落后内存仍居高不下

线上脉冲过后即使跑完 Full GC，`collectgarbage("count")` 回落而容器 RSS 纹丝不动，根源落在统计口径四块割裂与 `lj_alloc` 的整段归还门槛。

### 3.1 四块独立内存与 `g->gc.total` 统计盲区

在 `src/lj_gc.c:869-897` 中，`lj_mem_realloc` 与 `lj_mem_newgco` 仅通过 `g->gc.total = (g->gc.total - osz) + nsz` 维护标量计数 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)，`collectgarbage("count")` 返回 `g->gc.total / 1024.0`（KiB）[[15]](https://www.lua.org/manual/5.1/manual.html)。而单个 OpenResty Worker 的 OS RSS 是四块独立映射之和：

![单Worker四块独立内存与GC计数盲区拓扑](assets/14-lj-alloc-mmap-memory-arena/fig-07.svg)

1. **`lj_alloc` 匿名段（Lua 活跃堆 + 空闲池）**：GC 释放对象时 `g->gc.total` 立刻下降，但未 `munmap` 的字节只从活跃堆移入 `smallbin`/`treebin`/`dv`/`top`，RSS 零下降 [[23]](https://github.com/LuaJIT/LuaJIT/issues/539)。
2. **JIT MCode 映射**：`lj_mcode.c` 直接 `mmap` `r-xp` 页，不计入 `g->gc.total`。上游默认 `maxmcode = 2048` KiB（2 MiB），OpenResty `openresty/luajit2`（`src/lj_jit.h:129`）调高 20 倍至 40960 KiB（40 MiB）[[12]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)，32 Worker 满载可达 1.25 GiB。
3. **C 运行时堆（glibc / `jemalloc`）**：FFI `C.malloc`、OpenSSL 证书与会话、PCRE2 正则（`ngx.re`）均落于此。16–24 B 小 `cdata` 配 `ffi.gc` 托管数 KiB C 结构时，`g->gc.total` 几乎不动，GC 迟迟不触发，C 堆持续上涨。
4. **Nginx 内存池与 `shdict`**：每请求 `ngx_pool_t` 与缺页映射进页表的 `ngx.shared.DICT`（整机核算看 `Pss` 而非重复计入共享页的 `Rss`，见 [LJT-19](./19-openresty-shdict-lrucache-locks.md)）。

线上可用只读 `awk` 从 `/proc/<worker_pid>/smaps` 一键拆清四块归属：

```bash
awk '
  /^[0-9a-f]+-[0-9a-f]+ / {
    perm=$2; path=($6=="" ? "[anon]" : $6);
    if (path=="[anon]" && perm=="r-xp") cat="jit_mcode";
    else if (path=="[heap]") cat="c_brk_heap";
    else if (path ~ /^\/dev\/zero/) cat="nginx_shdict";
    else if (path=="[anon]" && perm=="rw-p") cat="anon_rw_ljalloc_or_c";
    else cat="libs_and_other";
  }
  /^Rss:/ { rss[cat]+=$2 } /^Pss:/ { pss[cat]+=$2 }
  END { for (c in rss) printf "%-24s RSS=%8d KiB  PSS=%8d KiB\n", c, rss[c], pss[c] }
' /proc/<worker_pid>/smaps
```

### 3.2 128 KiB 段生命周期：`alloc_trim`、`release_unused_segments` 与 4,096 倍钉死放大

`src/lj_alloc.c` 不含 `madvise(MADV_DONTNEED)` 页级打洞，物理页回归内核只有三条通道：

![段四态流转：128KiB映射到残存对象钉死RSS](assets/14-lj-alloc-mmap-memory-arena/fig-06.svg)

- **通道 A：直映大块释放即还（`nb >= 128 KiB`）**。`direct_alloc` 块释放即 `CALL_MUNMAP`；4 KiB 页下 128 KiB 请求对齐 132 KiB，1 MiB 对齐 1,028 KiB；仅 `direct_resize` 缩容差 ≤64 KiB 时保留防抖。
- **通道 B：顶段收缩 `alloc_trim(m, 0)`（`1087-1125`）**。并入 `top` 且 `topsize > trim_check`（初始 2 MiB）时，按 128 KiB 整倍裁尾（至少留 1 段）并先检 `!has_segment_link(m, sp)`，优先 `CALL_MREMAP(..., CALL_MREMAP_NOMOVE)` 否则 `CALL_MUNMAP`。若释放 0 字节且 `topsize > trim_check`，置 `trim_check = MAX_SIZE_T` 暂停自动收缩。
- **通道 C：非顶段整段回收 `release_unused_segments(m)`（`1045-1085`）**。除首段外须同时满足首块空闲且尾端等于 `(char *)mem2chunk(sp)`，且 `release_checks`（初值 255，仅释 ≥256 B 大块入 `treebin` 时递减）归零触发扫段并重置为 `max(nsegs, 255)`。

由此产生两项效应：127 KiB 进普通段受碎片牵连，129 KiB 跨 `DEFAULT_MMAP_THRESHOLD` 直映立还；单 32 B 存活块可钉死整段 128 KiB，最坏放大倍率为：

$$
\text{Pinning Amplification} = \frac{\text{DEFAULT\_GRANULARITY}}{\text{MIN\_CHUNK\_SIZE}} = \frac{131{,}072\text{ B}}{32\text{ B}} = 4{,}096\times
$$

Mike Pall 在 `LuaJIT#539` 指出该惰性释放属于分配器吞吐与碎片间的权衡。

### 3.3 隐藏段头偏移与延迟归还：JIT 分配模式如何放大段碎片

两类放大器进一步锁死 RSS：一是突发流量触发新 Trace 编译时，长命 `GCtrace`、IR 与快照数组穿插落入峰值新开段，退峰后将已空业务段钉死（`LuaJIT#1157` 中 `jit.off()` 归回 384 KiB 而开 JIT 滞留 100,288 KiB）；二是 commit `9b5e837ac2`（2024-04-18）前，旧段切换余量 72–88 B 时隐藏段头前移越过 64 B `TOP_FOOT_SIZE`，导致旧版 `release_unused_segments` 对 100% 全空段永久跳过。

---

## 4. GC64 解锁后的分配器自由选型：`SYSMALLOC`、`jemalloc` 与自定义 `lua_Alloc`

`LJ_GC64=1` 已是 LuaJIT 2.1 在 x86-64 与 ARM64 上的默认构建（`lj_arch.h:216-217`、OpenResty `1.15.8.1+` 默认开启），解除低 2 GiB 封锁并释放了系统分配器与自定义 `lua_Alloc` 选型空间。

### 4.1 四种分配方案横向对照：零锁延迟 vs 页级 RSS 回收

![四种LuaJIT分配方案在延迟与RSS间横向对照](assets/14-lj-alloc-mmap-memory-arena/fig-08.svg)

选型抓主矛盾：吞吐优先且对象可池化保留 `lj_alloc` 配 `tablepool` / `string.buffer`；x86-64 多 Worker 突发后 RSS 高挂评估 `SYSMALLOC + jemalloc`；ASan/Valgrind 审计用 `SYSMALLOC + glibc`；多租户硬配额走 GC64 `lua_newstate`。

### 4.2 `LUAJIT_USE_SYSMALLOC` 切换 glibc / `jemalloc` 的工程收益与 LA57 风险边界

仅设 `LD_PRELOAD=libjemalloc.so.2` 而不重编 LuaJIT，对 LuaJIT 空闲池零作用——默认 `lj_alloc.c` 直接调 `mmap`/`munmap` 绕过 `libc`。切换需编译传 `XCFLAGS="-DLUAJIT_USE_SYSMALLOC"`（`src/lib_aux.c:334-356`）[[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_aux.c)：

```c
/* LuaJIT/src/lib_aux.c:334-355 */
#ifdef LUAJIT_USE_SYSMALLOC
#if LJ_64 && !LJ_GC64 && !defined(LUAJIT_USE_VALGRIND)
#error "Must use builtin allocator for 64 bit target"
#endif
static void *mem_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
  (void)ud; (void)osize;
  if (nsize == 0) { free(ptr); return NULL; }
  return realloc(ptr, nsize);
}
LUALIB_API lua_State *luaL_newstate(void) {
  lua_State *L = lua_newstate(mem_alloc, NULL);
```

切换至 `LJ_GC64 + LUAJIT_USE_SYSMALLOC + jemalloc` 带来三项收益：按 Size Class 分级隔离 Slab、定时页级 `madvise(MADV_DONTNEED)` 退页（`jemalloc(3)` 默认 `opt.dirty_decay_ms = 10000`、`opt.muzzy_decay_ms = 0`，单线程 Worker 宜设 `MALLOC_CONF="narenas:2,dirty_decay_ms:5000,muzzy_decay_ms:0"`）[[18]](https://jemalloc.net/jemalloc.3.html)，以及 16 B 对齐（令 GC64 下 48 B `GCudata` 载荷自然 16 B 对齐）。

上线前须过三道门禁（呼应 `LuaJIT#414` 警示 [[22]](https://github.com/LuaJIT/LuaJIT/issues/414)）：
- **47 位虚拟地址边界**：`jemalloc` / glibc 调裸 `mmap(NULL, ...)`。ARM64 48 位 VA 内核下极易返回 `>= 2^47` 指针击穿 `checkptr47`，故 ARM64 48 位 VA 保留内置 `lj_alloc`；x86-64 LA57（56 位用户 VA）默认低 47 位优先，低区满时仍有越界风险，切换前须在 `-DLUA_USE_ASSERT` 下压测回归。
- **延迟回归评估**：跨 PLT 调 `libjemalloc` 与 16 B 填充可能拉高微分配 P99 延迟，宜配 `jit.p`（见 [LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)）实测对比。
- **非 GC64 编译硬拦截**：`lib_aux.c:336` 对 `!LJ_GC64` 64 位目标直接 `#error`（`LUAJIT_USE_VALGRIND` 除外）。

### 4.3 `lua_newstate` 与 `lua_setallocf` 协议：多租户硬配额与沙箱治理

Lua 5.1 分配回调 `typedef void *(*lua_Alloc)(void *ud, void *ptr, size_t osize, size_t nsize)` 要求四条不变量：`nsize == 0` 释放返 `NULL`；`ptr == NULL` 分配 `nsize`；`ptr != NULL` 缩放保 `min(osize, nsize)` 且失败不损原块；缩容不失败，非空返回值过 `checkptrGC(p)`。非 GC64 64 位下 `lib_aux.c:391-398` 禁用 `lua_newstate`；GC64 全面开放，可写 16 行硬配额分配器：

```c
/* GC64 宿主示例：带硬配额与 47 位守卫的自定义 lua_Alloc */
typedef struct { size_t used, limit; } QuotaCtx;

static void *quota_alloc(void *ud, void *ptr, size_t osize, size_t nsize)
{
  QuotaCtx *ctx = (QuotaCtx *)ud;
  size_t old_sz = (ptr != NULL) ? osize : 0;
  if (nsize == 0) { if (ptr) { ctx->used -= old_sz; free(ptr); } return NULL; }
  if (nsize > old_sz && (nsize - old_sz) > (ctx->limit - ctx->used)) return NULL;
  void *np = malloc(nsize);
  if (!np || ((uintptr_t)np >> 47) != 0) {
    free(np);
    if (ptr && nsize <= old_sz) { ctx->used -= (old_sz - nsize); return ptr; }
    return NULL;
  }
  if (ptr) { memcpy(np, ptr, nsize < old_sz ? nsize : old_sz); free(ptr); }
  ctx->used = (ctx->used - old_sz) + nsize;
  return np;
}
```

若宿主沿用 `luaL_newstate()` 并经 `lua_getallocf` / `lua_setallocf`（`lj_api.c:1290-1302`）套统计钩子 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)，须守两条红线：一是仅作转发装饰，不可把 `lj_alloc` 堆中途切给 glibc `free`；二是 `lua_close(L)` 前调 `lua_setallocf(L, orig_f, orig_d)` 恢复原指针——`lj_state.c:239` 仅当 `g->allocf == lj_alloc_f` 时才执行 `lj_alloc_destroy(g->allocd)`，漏恢复会导致整套 `mstate` 匿名段永久泄漏。

---

## 5. 典型故障与公开事故：越界搬移、幽灵段头与对齐崩溃

以下三起公开事故与一起 32 Worker 网关示意算例，逐一印证 `mremap` 47 位越界、隐藏段头 80 B 偏移、8 字节对齐 `SIGBUS` 及多 Worker 空闲池放大四类失效边界。

![ARM64越界mremap与隐藏段头偏移双故障触发链](assets/14-lj-alloc-mmap-memory-arena/fig-09.svg)

### 5.1 【公开事故】Neovim / LuaRocks / LuaJIT ARM64：`mremap(MREMAP_MAYMOVE)` 将 1 MiB 块搬出 47 位边界崩溃（`LuaJIT#671`，2021）

- **背景与现象**：2021 年 1–3 月，Linux/ARM64 下编译 Neovim 并经 LuaRocks 安装 `mpack` 时（`neovim/neovim#13760`、`LuaJIT/LuaJIT#671`），LuaRocks 对约 1 MiB Lua 主清单调 `loadstring()`，带 `-DLUA_USE_ASSERT` 的内置 LuaJIT 断言崩溃 [[24]](https://github.com/LuaJIT/LuaJIT/issues/671)：

```text
LuaJIT ASSERT lj_gc.c:863: lj_mem_realloc: allocated memory address 0xffffb7a0b010 outside required range
```

- **源码级根因**：`calc/14.py` 验算 `0xffffb7a0b010` 占满 48 位（`addr >> 47 == 1`），高出 128 TiB 上限 128.00 TiB。1 MiB 缓冲首次经 `mmap_probe` 落于低 47 位，扩容进 `direct_resize`（`lj_alloc.c:858`）时旧版 `lj_alloc.c:368` 对 ARM64 GC64 传 `MREMAP_MAYMOVE`；原地扩张受阻，48 位 VA 内核忽略地址提示直接搬至 `0xffffb7a0b010`。Release 构建下高位被 `LJ_GCVMASK` 静默截断演变为随机段错误。
- **修复与启示**：2021 年 3 月 10 日（报告后 3 小时内），Mike Pall 合入 commit `67dbec82f4`，改 `lj_alloc.c:368` 为 `#if LJ_64 && (!LJ_GC64 || LJ_TARGET_ARM64)` 强制 `CALL_MREMAP_NOMOVE`，扩容失败安全退回 `mmap_probe` + `memcpy` + `free`。

### 5.2 【公开事故】LuaJIT / OpenResty：`add_segment` 隐藏段头 80 B 偏移致 `release_unused_segments` 漏释近百 MiB（`LuaJIT#1157` / `#1179`，2024）

- **背景与现象**：2024 年 2 月，用户在 Windows 11 与 CentOS 7 上用 LuaJIT v2.1 循环建 100,000 个嵌套表后置空并跑 10 轮 `collectgarbage("collect")`（`LuaJIT#1157`），实测三组指标悬殊 [[26]](https://github.com/LuaJIT/LuaJIT/issues/1157)：

| 测试阶段 | 进程 RSS / 工作集 | `collectgarbage("count")` | `lj_alloc` 实持 `mmap` |
|---|---|---|---|
| 启动基线 | 57,952 KiB（56.6 MiB） | 97 KiB | 128 KiB |
| 10 万嵌套表峰值 | 379,228 KiB（370.3 MiB） | 287,066 KiB（280.3 MiB） | 316,992 KiB（309.6 MiB） |
| 置空 + 10 轮 Full GC（JIT 开） | 162,792 KiB（159.0 MiB） | 101 KiB | 100,288 KiB（97.9 MiB） |
| 置空 + 10 轮 Full GC（`jit.off()`） | 62,508 KiB（61.0 MiB） | 97 KiB | 384 KiB |

活跃堆跌至 101 KiB，而 `lj_alloc` 仍死捏 100,288 KiB（97.9 MiB，为活跃堆 993.0 倍、峰值 31.6%），单个未释大块近 80 MiB。次月 Jinji Zeng（`LuaJIT#1179`）定位段尾 16 B 偏移缺陷 [[27]](https://github.com/LuaJIT/LuaJIT/issues/1179)。

- **源码级根因**：LP64 下复算 `add_segment()`（`lj_alloc.c:940-946`，`calc/14.py`）：常规隐藏段头 `asp = old_end - 64`，但第 945 行防碎缝保护 `csp = (asp < old_top + MIN_CHUNK_SIZE) ? old_top : asp` 在旧段余量 72/80/88 B 时将段头前移：

| `old_end - old_top` | `csp` 实际落点 | 旧条件 `p + psize >= old_end - 64` | 修复后 `== (char *)mem2chunk(sp)` |
|---|---|---|---|
| 64 B / 96 B | `old_end - 64 B` | 成立（释放） | 成立（释放） |
| 72 B / 80 B / 88 B | `old_end - 72/80/88 B` | 失败（永久滞留） | 成立（释放） |

  全段释放合并后单块尾端 `base + size - 80` 严格小于旧条件 `base + size - 64`，整段永不 `munmap`。
- **修复与启示**：2024 年 4 月 18 日，Mike Pall 以单行 commit `9b5e837ac2`（同时关闭 `#1157`/`#1179`）改判 `(char *)p + psize == (char *)mem2chunk(sp)` [[28]](https://github.com/LuaJIT/LuaJIT/commit/9b5e837ac2dfdc0638830c048a47ca9378c504d3)，合入 OpenResty `luajit2` `v2.1-20240815`（OpenResty 1.27.1.1）。

### 5.3 【公开事故】PowerDNS `dnsdist` / FreeBSD 14：`lj_alloc` 8 字节对齐与 C++17 `movaps` 触发 `SIGBUS`（`LuaJIT#1161` / `pdns#13766`，2024）

- **背景与现象**：2024 年 2 月，PowerDNS `dnsdist` 在 FreeBSD `stable/14`（LLVM `libc++ 17`）初始化 `ServerPolicies` 时于内联 `std::basic_string` 拷贝构造处触发 `SIGBUS`（`PowerDNS/pdns#13766`、`LuaJIT/LuaJIT#1161`）[[29]](https://github.com/LuaJIT/LuaJIT/issues/1161) [[30]](https://github.com/PowerDNS/pdns/issues/13766)：

```text
frame #0: dnsdist`ServerPolicy::ServerPolicy(ServerPolicy const&) [inlined]
  std::__1::basic_string<char, ...>::basic_string(this="", __str="roundrobin") at string:899:20
stop reason = signal SIGBUS: object-specific hardware error
```

- **源码级根因**：`ServerPolicy` 含 `std::function`（`aligned_storage<24ul, 16ul>`），故 `alignof(ServerPolicy) = 16`。`dnsdist` 在 `lua_newuserdata()` 上 placement `new`，编译器发射 SSE `movaps` 指令。但 `lj_alloc` 固定 `MALLOC_ALIGNMENT = 8`：GC64 下 `sizeof(GCudata) = 48 B`（16 的倍数），`chunk2mem(p)` 半数落于 `8 mod 16` 触发 `SIGBUS`；非 GC64 下 `sizeof(GCudata) = 24 B`（`8 mod 16`），连 16 B 系统分配器也 100% 失配，切 `-DLUAJIT_USE_SYSMALLOC` 又撞 `lib_aux.c:336` 编译错误。
- **修复与启示**：Mike Pall 明确 Lua/LuaJIT ABI 仅保 8 B 对齐；PowerDNS 经 PR `#13771`（`dnsdist 1.9.0`）改为 userdata 仅存指针、高对齐对象由 C++ `operator new` 独立分配并配 `__gc` 析构。C++/Rust 绑定层宜对 placement-new 类型加 `static_assert(alignof(T) <= 8)`。

### 5.4 【示意】32 Worker OpenResty 网关峰值后空闲池钉死触发 8 GiB Pod OOM 与三套治理算例

以下为按机制构造的示意场景，数字为算例（全部计算由 `calc/14.py` 复现）。

设 32 vCPU / 8,192 MiB（8 GiB）限额 Kubernetes Pod 运行 32 个 OpenResty Worker（每 Worker 单 GC64 VM）：每 Worker 固定 Nginx + C 堆基线 28.0 MiB，活跃 MCode 18.0 MiB（低于 40 MiB 上限）；Lua 活跃堆稳态 48.0 MiB（384 个 128 KiB 段），3 分钟脉冲升至 260.0 MiB（2,080 段），退峰 Full GC 后 1,350 个扩出段各残存至少 1 个长命小对象，合计 1,734 段被钉死。脉冲后 5 分钟三套方案的整 Pod RSS 如下：

| 治理方案 | 每 Worker Lua 堆 RSS | 空闲池占比 | 每 Worker 总 RSS | 32 Worker Pod 总 RSS | 占 8 GiB 限额 | 相对方案 A 变化 |
|---|---|---|---|---|---|---|
| 方案 A（现状）：默认 `lj_alloc`，无池化，1,734 段钉死 | 216.75 MiB（活跃 48.0 + 空闲 168.75） | 77.9% | 262.75 MiB | 8,408.0 MiB | 102.6%（OOMKill，超 216.0 MiB） | 基线 |
| 方案 B：`LJ_GC64` + `SYSMALLOC` + `jemalloc`（`dirty_decay_ms=5000`） | 60.00 MiB（1.25× 活跃集） | 20.0% | 106.00 MiB | 3,392.0 MiB | 41.4%（安全） | -5,016.0 MiB（-59.7%） |
| 方案 C：保留 `lj_alloc` + `tablepool` / `string.buffer` 复用（留 560 段） | 70.00 MiB（活跃 48.0 + 空闲 22.0） | 31.4% | 116.00 MiB | 3,712.0 MiB | 45.3%（安全） | -4,696.0 MiB（-55.9%） |

全 Pod 32 个 VM 的 `collectgarbage("count")` 之和仅 1.50 GiB，但 32 倍乘法把单 Worker 168.75 MiB 空闲池放大成 5.27 GiB 物理页占坑顶爆 8 GiB 限额。方案 B 零业务改动压低 59.7% RSS（前提为低 47 位安全 x86-64 内核与延迟压测通过）；方案 C 守住 `lj_alloc` 零锁与 47 位护栏同样压低 55.9% RSS，更适配 ARM64 48 位 VA 与延迟敏感热路径。

---

## 6. 生产排障与多 Worker 内存治理 Runbook（12 条检查项）

- [ ] **核对 `LJ_GC64` 与 `LUAJIT_USE_SYSMALLOC` 构建态**：执行 `luajit -e 'print(require("ffi").abi("gc64"))'` 并查 `openresty -V`；x86-64 返回 `false` 时，2 GiB 以内 `not enough memory` 优先归因为低 31 位寻址墙，升级默认 GC64 后再调优。
- [ ] **确认上游 `9b5e837ac2` 段释放补丁已落库**：核查基线晚于 2024-04-18（OpenResty `luajit2 >= v2.1-20240815` / OpenResty `>= 1.27.1.1`），确认 `release_unused_segments` 已改判 `== (char *)mem2chunk(sp)`，排除 72–88 B 段头偏移漏释放。
- [ ] **先按四块内存做 `/proc/<pid>/smaps` 归因，再调 GC 参数**：对比 `collectgarbage("count")`、匿名 `r-xp`（MCode，OpenResty 上限 40 MiB）、`[heap]`/匿名 `rw-p` 与 `/dev/zero` 共享段（看 `Pss`），避免误用 `gcstepmul` 治 MCode 或 C 堆。
- [ ] **用单 Worker 灰度 Full GC 区分真泄漏与空闲池滞留**：在单台灰度 Worker 触发 `collectgarbage("collect")`，若 `collectgarbage("count")` 归位而匿名 `rw-p` RSS 不动，即可定性为段级滞留或 C 堆钉死，停止在 Lua 代码里盲查引用泄漏。
- [ ] **排查小 `cdata` 钉死大 C 堆的隐蔽放大**：`collectgarbage("count")` 低位而 C `[heap]` 攀升时，重点审计 `lua_regex_cache_max_entries`、OpenSSL 证书缓存与 `ffi.gc` 托管的大块 `C.malloc`，收紧上限或显式释放。
- [ ] **核实 `LD_PRELOAD=libjemalloc.so` 是否接管 LuaJIT 堆**：执行 `nm -D libluajit*.so | grep lj_alloc_f`；存在 `lj_alloc_f` 说明未带 `-DLUAJIT_USE_SYSMALLOC` 编译，`LD_PRELOAD` 对 LuaJIT 空闲池零作用。
- [ ] **切换 `LUAJIT_USE_SYSMALLOC` 前先过 47 位 VA 门禁**：查 `lscpu | grep -iE 'address sizes|la57'` 与 `/proc/self/maps`；ARM64 48 位 VA 内核保留 `lj_alloc` 守 `checkptr47`，x86-64 确认默认映射落于低 47 位并在 `-DLUA_USE_ASSERT` 下全量压测。
- [ ] **为 `SYSMALLOC + jemalloc` 配置单 Worker 低 arena 与页衰减**：设 `MALLOC_CONF="narenas:2,dirty_decay_ms:5000,muzzy_decay_ms:0"` 抑制多 arena 开销并将脏页 `madvise` 周期压至 5 秒，同步监测 P99 延迟与 `minor page fault`。
- [ ] **保留 `lj_alloc` 时以对象池与阈值规避削平 128 KiB 扩段**：热路径复用 `table.new`/`table.clear`、`resty.tablepool` 与 `string.buffer`；100–127 KiB 大缓冲复池或扩至 ≥128 KiB 走 `direct_alloc` 释放即 `munmap`，避开 `DEFAULT_MMAP_THRESHOLD` 边缘碎片。
- [ ] **审计 ARM64 Linux 的 `mremap` 修复与 16 KiB 页粒开销**：确认含 commit `67dbec82f4`（`CALL_MREMAP_NOMOVE`）防 48 位搬移越界，并按 ARM64 `LJ_PAGESIZE = 16384` 核算 `direct_alloc` 页对齐开销。
- [ ] **封堵 C++/Rust 宿主 `lua_newuserdata` 16 字节对齐陷阱**：在 placement-new 绑定层加 `static_assert(alignof(T) <= 8)`；对含 `std::function`、`alignas(16)` 或 SIMD 的类型改为 userdata 存 8 B 指针、堆外分配配 `__gc` 析构。
- [ ] **核验自定义 `lua_Alloc` 与 `lua_setallocf` 的配额与销毁安全**：多租户沙箱在 GC64 下优先走 `lua_newstate` 并校验 `((uintptr_t)np >> 47) == 0`；若对 `luaL_newstate()` 套装饰器，内层转发原 `orig_f` 并在 `lua_close(L)` 前调 `lua_setallocf(L, orig_f, orig_d)` 恢复，确保 `close_state` 执行 `lj_alloc_destroy` 释放全部段。

---

## 延伸阅读

- [LJT-01｜TValue NaN 装箱、GCobj 公共头与 GC64 突破 2 GiB 限制](./01-tvalue-nan-tagging-gc64.md)：从 64 位位域契约追本溯源 31 位与 47 位指针边界。
- [LJT-11｜逆向线性扫描寄存器分配、x86-64/ARM64 汇编生成与 MCode 内存](./11-linear-scan-regalloc-mcode.md)：深入 `lj_mcode.c` 相对跳距探测与 W^X 权限切换。
- [LJT-13｜增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动](./13-incremental-tricolor-gc-barriers.md)：承接上层三色清扫节拍，串通对象从分配到归还 OS 全链路。
- [LJT-17｜OpenResty Worker 单 LuaJIT VM、Nginx 阶段钩子与 ngx.ctx 隔离](./17-openresty-worker-vm-lifecycle.md) 与 [LJT-19｜ngx.shared.DICT 红黑树/LRU slab 锁与 worker 级 resty.lrucache](./19-openresty-shdict-lrucache-locks.md)：多 Worker 私有堆与共享内存 slab 协同治理。
- [LJT-22｜jit.v / jit.dump、lj_profile 采样、OpenResty XRay/eBPF 火焰图与排障](./22-jit-v-dump-profile-systemtap-ebpf.md)：生产环境联合 `jit.p`、SystemTap 与 eBPF 定位分配热点。
- 兄弟书对照：[《Nginx 运维与开发实战》](https://zyaochen.github.io/nginx-devops/)、[《SRE-Runtime》](https://zyaochen.github.io/sre-runtime/)、[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)、[《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)。

---

## 参考文献

[1] Mike Pall (LuaJIT). src/lj_alloc.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.c)

[2] Mike Pall (LuaJIT). src/lj_alloc.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_alloc.h)

[3] Mike Pall (LuaJIT). src/lj_gc.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)

[4] Mike Pall (LuaJIT). src/lj_mcode.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_mcode.c)

[5] Mike Pall (LuaJIT). src/lj_arch.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)

[6] Mike Pall (LuaJIT). src/lj_def.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[7] Mike Pall (LuaJIT). src/lj_state.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_state.c)

[8] Mike Pall (LuaJIT). src/lib_aux.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_aux.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_aux.c)

[9] Mike Pall (LuaJIT). src/lj_api.c (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_api.c)

[10] Mike Pall (LuaJIT). src/lj_obj.h (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[11] Mike Pall (LuaJIT). src/Makefile (LuaJIT v2.1 commit b82d612fe6) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/Makefile](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/Makefile)

[12] OpenResty. openresty/luajit2 src/lj_jit.h (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)

[13] OpenResty. lua-nginx-module src/ngx_http_lua_util.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)

[14] Doug Lea. A Memory Allocator (dlmalloc design paper) (2000) [https://gee.cs.oswego.edu/dl/html/malloc.html](https://gee.cs.oswego.edu/dl/html/malloc.html)

[15] Roberto Ierusalimschy, Luiz Henrique de Figueiredo, Waldemar Celes. Lua 5.1 Reference Manual (2006) [https://www.lua.org/manual/5.1/manual.html](https://www.lua.org/manual/5.1/manual.html)

[16] Linux man-pages project. mmap(2) — Linux manual page (2026) [https://man7.org/linux/man-pages/man2/mmap.2.html](https://man7.org/linux/man-pages/man2/mmap.2.html)

[17] Linux man-pages project. mremap(2) — Linux manual page (2026) [https://man7.org/linux/man-pages/man2/mremap.2.html](https://man7.org/linux/man-pages/man2/mremap.2.html)

[18] Jason Evans et al. jemalloc(3) — general purpose memory allocation functions (2026) [https://jemalloc.net/jemalloc.3.html](https://jemalloc.net/jemalloc.3.html)

[19] Yichun Zhang (OpenResty Official Blog). LuaJIT GC64 Mode: Removing the 2GB Memory Limit (2019) [https://blog.openresty.com/en/luajit-gc64-mode/](https://blog.openresty.com/en/luajit-gc64-mode/)

[20] Mike Pall (LuaJIT). Commit 0c6fdc1039: Rewrite memory block allocator (2016) [https://github.com/LuaJIT/LuaJIT/commit/0c6fdc1039a3a4450d366fba7af4b29de73f0dc6](https://github.com/LuaJIT/LuaJIT/commit/0c6fdc1039a3a4450d366fba7af4b29de73f0dc6)

[21] Mike Pall (LuaJIT). Commit 646148e747: Fix memory probing allocator to check for valid end address, too (2018) [https://github.com/LuaJIT/LuaJIT/commit/646148e747759f0af3b47f9bd287cedd7e174631](https://github.com/LuaJIT/LuaJIT/commit/646148e747759f0af3b47f9bd287cedd7e174631)

[22] Mike Pall et al. LuaJIT Issue #414: Build with JEMALLOC on x86_64 (2018) [https://github.com/LuaJIT/LuaJIT/issues/414](https://github.com/LuaJIT/LuaJIT/issues/414)

[23] Mike Pall et al. LuaJIT Issue #539: collectgarbage won't recycle some memory on 2.1.0 beta3 (2019) [https://github.com/LuaJIT/LuaJIT/issues/539](https://github.com/LuaJIT/LuaJIT/issues/539)

[24] Raymond W. Ko, Mike Pall. LuaJIT Issue #671: Linux/ARM64 memory reallocation failure (2021) [https://github.com/LuaJIT/LuaJIT/issues/671](https://github.com/LuaJIT/LuaJIT/issues/671)

[25] Mike Pall (LuaJIT). Commit 67dbec82f4: Linux/ARM64: Make mremap() non-moving due to VA space woes (2021) [https://github.com/LuaJIT/LuaJIT/commit/67dbec82f4f05a416a78a560a726553beaa7a223](https://github.com/LuaJIT/LuaJIT/commit/67dbec82f4f05a416a78a560a726553beaa7a223)

[26] LuaJIT Community. LuaJIT Issue #1157: Luajit memory not really release (2024) [https://github.com/LuaJIT/LuaJIT/issues/1157](https://github.com/LuaJIT/LuaJIT/issues/1157)

[27] Jinji Zeng. LuaJIT Issue #1179: free segment not release memory (2024) [https://github.com/LuaJIT/LuaJIT/issues/1179](https://github.com/LuaJIT/LuaJIT/issues/1179)

[28] Mike Pall (LuaJIT). Commit 9b5e837ac2: Fix segment release check in internal memory allocator (2024) [https://github.com/LuaJIT/LuaJIT/commit/9b5e837ac2dfdc0638830c048a47ca9378c504d3](https://github.com/LuaJIT/LuaJIT/commit/9b5e837ac2dfdc0638830c048a47ca9378c504d3)

[29] Otto Moerbeek, Mike Pall. LuaJIT Issue #1161: luajit default allocator does not respect alignment requirements in all cases (2024) [https://github.com/LuaJIT/LuaJIT/issues/1161](https://github.com/LuaJIT/LuaJIT/issues/1161)

[30] PowerDNS Team. PowerDNS Issue #13766: dnsdist: init of ServerPolicies crashes on FreeBSD stable/14 (2024) [https://github.com/PowerDNS/pdns/issues/13766](https://github.com/PowerDNS/pdns/issues/13766)

---

上一篇：[LJT-13｜垃圾回收与内存分配器｜增量三色标记清除 GC、前/后向写屏障、gcstepmul 与 GC 抖动](./13-incremental-tricolor-gc-barriers.md) · [目录](./README.md) · 下一篇：[LJT-15｜FFI 跨语言与 C 类型系统｜FFI C 解析器、CType 描述表、CData 布局与原生结构体直访](./15-ffi-ctype-cdata-cparser.md)
