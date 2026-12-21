# LJT-03｜值表示、容器与内存布局｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展

> Lua 用唯一容器 `table` 承载数组、字典、对象与模块。LuaJIT 2.1 在 `GCtab` 内部将其切为连续 `TValue` 数组段与开放寻址 `Node` 哈希段，以 64 B 缓存行对齐表头和小数组贴尾共置压低访存延迟，用 Brent 变异散列将满载最长链削减过半，并以超过 25% 密度的动态分界替代 Lua 5.1 的 50% 门槛；在 OpenResty 生产网关中，这套结构与 `table.new`、`table.clear`、`table.clone`、`table.nkeys`、`table.isempty`、`table.isarray` 以及 `lua-tablepool` 共同决定高并发热路径的内存带宽与 GC 停顿。

## 导读 · 先给结论

逐行核对 `src/lj_tab.c`、`src/lj_obj.h`、`src/lib_table.c` 与 `openresty/luajit2` 后，关于 `GCtab` 直接影响线上性能与正确性的核心结论有四条：

- **表头占满 64 B 缓存行，小数组共置分水岭是 `table.new(15, 0)` 而非 16**：`LJ_GC64=1` 下 `GCtab` 为 64 B、`Node` 为 24 B；`LJ_MAX_COLOSIZE` 为 16，但 `lj_tab_new_ah` 对非零 `a` 执行 `a + 1`，因此 `table.new(15, 0)` 触发单次 192 B 共置分配，而 `table.new(16, 0)` 退回 64 B 表头加 136 B 数组两次分配 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h) [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)。
- **数组段扩张门槛是超过 25% 密度，而非 Lua 5.1 的 50%**：`bestasize` 用 `2 * sum > (1u << b)` 决定是否分配 `sz = (2u << b) + 1`；因数组槽 8 B 仅为哈希节点 24 B 的三分之一，513 键散落在 1..2048（25.05%）时数组占 16,456 B，比纯哈希 24,640 B 省 33.2%，并开放 JIT `IR_AREF` 优化 [[1]](https://www.lua.org/doc/jucs05.pdf) [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)。
- **Brent 变异与死键保留共同撑起查表速度，但也埋下重链与轮转代价**：1,024 槽满载 50 轮模拟中，Brent 挪移将平均跳数从 1.716 降至 1.495、最长链从 18 压至 8；为稳住 `IR_HREFK`，`t[k] = nil` 只清 `val` 不抹 `key`，导致删插不同键耗尽 `freetop` 触发 `rehashtab`，并曾在地址复用时诱发伪复活成环 [[3]](https://maths-people.anu.edu.au/~brent/pub/pub013.html) [[23]](https://github.com/LuaJIT/LuaJIT/issues/494)。
- **OpenResty 表扩展均可 JIT 编译，但复杂度与语义各异**：`table.new` 仅在常量参数且 $`a < 32767`$ 时发可下沉 `IR_TNEW`；`table.clear` 不缩容且不清元表，误用于膨胀池表会打满写带宽；`table.isarray` 只扫哈希段，不检 `nil` 空洞，对负整数与 0 键仍返回 `true` [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c) [[15]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c) [[20]](https://github.com/openresty/lua-tablepool/blob/master/README.md)。

![从纯哈希字典到混合双段与 OpenResty 复用池](assets/03-gctab-array-hash-brent/fig-01.svg)

全文按「内存布局 → 散列与三态不变量 → 动态分界与长度算子 → 扩展库与池化工程 → 公开事故与排障清单」展开，导航如下：

| 模块 | 解决的核心问题 | 关键源码与产物 |
|---|---|---|
| 第 1 章：对象头与共置布局 | `GCtab` 64 B / `Node` 24 B 如何对齐缓存行，`colo` 何时共置与分离，容量硬上限在哪 | `src/lj_obj.h`, `src/lj_def.h`, `src/lj_tab.c` |
| 第 2 章：哈希路由与 Brent 散列 | 多类型键如何混淆，Brent 如何压缩碰撞链，死键保留与伪复活重链为何凶险 | `src/lj_tab.h`, `src/lj_tab.c` (`lj_tab_newkey`) |
| 第 3 章：动态分界、`#t` 与 JIT | 25% 密度线如何推导，空洞为何让 `#t` 骤变，`IR_AREF`/`IR_HREFK`/`IR_TNEW` 如何联动 | `src/lj_tab.c` (`rehashtab`, `lj_tab_len`), `src/lj_record.c` |
| 第 4 章：OpenResty 扩展与池化 | `table.new`/`clear`/`clone`/`nkeys`/`isempty`/`isarray` 源码成本与 `lua-tablepool` 边界 | `src/lib_table.c`, `openresty/luajit2`, `lua-tablepool` |
| 第 5 章：典型故障与公开事故 | 3 起一线公开事故（`#494` 成环、`table.clone` 回归、`lua-resty-lock#31` 溢出）与 1 起带宽放大示意 | `LuaJIT#494`, `luajit2@ba1626825f`, `lua-resty-lock#31` |
| 第 6 章：生产排障与调优 Runbook | 面向高 QPS 网关的 12 条可核验巡检与改造动作 | 12 项自检清单 |

---

## 1. GCtab 与 Node 内存布局：64 B 缓存行、24 B 节点与小数组共置

Lua 4.0 时期所有表都是单一哈希字典。Lua 5.0 首次将表拆为「数组段 + 哈希段」混合结构，使连续整数下标直接按偏移访存 [[1]](https://www.lua.org/doc/jucs05.pdf)。LuaJIT 2.1 在此基础上，围绕 64 B 缓存行、8 B NaN 装箱 `TValue` 与 Trace JIT 定址需求，重新打磨了对象头、哈希节点与分配策略。

### 1.1 GCtab 结构体逐字节解剖：64 B 单缓存行与 nilnode 哨兵

官方 LuaJIT 2.1 `src/lj_obj.h` 第 499–512 行定义了 `GCtab` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
typedef struct GCtab {
  GCHeader;             /* GCRef nextgc; uint8_t marked; uint8_t gct; */
  uint8_t nomm;         /* Negative cache for fast metamethods. */
  int8_t colo;          /* Array colocation. */
  MRef array;           /* Array part. */
  GCRef gclist;
  GCRef metatable;      /* Must be at same offset in GCudata. */
  MRef node;            /* Hash part. */
  uint32_t asize;       /* Size of array part (keys [0, asize-1]). */
  uint32_t hmask;       /* Hash part mask (size of hash part - 1). */
#if LJ_GC64
  MRef freetop;         /* Top of free elements. */
#endif
} GCtab;
```

自 2019 年 12 月起，x86-64 与 ARM64 默认开启 `LJ_GC64=1`，`GCRef` 与 `MRef` 均为 8 B 指针（非 GC64 为 4 B）。逐字节核对两种模式的偏移：

| 字段 | 类型 | `LJ_GC64=1` 偏移与长度 | `LJ_GC64=0` 偏移与长度 | 职责说明 |
|---|---|---|---|---|
| `nextgc` | `GCRef` | 0..7（8 B） | 0..3（4 B） | 全局 GC 单链表指针 |
| `marked` / `gct` | `uint8_t` × 2 | 8..9（2 B） | 4..5（2 B） | 三色标记位与类型 `~LJ_TTAB` |
| `nomm` | `uint8_t` | 10（1 B） | 6（1 B） | 快速元方法负向缓存位图 |
| `colo` | `int8_t` | 11（1 B） | 7（1 B） | 共置数组槽数（0 分离、正共置、负曾共置已分离） |
| 对齐填充 | padding | 12..15（4 B） | 0 B | 满足 8 B `array` 指针自然对齐 |
| `array` | `MRef` | 16..23（8 B） | 8..11（4 B） | 连续 `TValue[asize]` 数组段 |
| `gclist` | `GCRef` | 24..31（8 B） | 12..15（4 B） | GC 灰色链表或弱表链表指针 |
| `metatable` | `GCRef` | 32..39（8 B） | 16..19（4 B） | 元表指针，与 `GCudata->metatable` 同偏移 |
| `node` | `MRef` | 40..47（8 B） | 20..23（4 B） | `Node[hmask + 1]` 哈希段，空时指 `G(L)->nilnode` |
| `asize` | `uint32_t` | 48..51（4 B） | 24..27（4 B） | 数组槽数，合法下标 `[0, asize - 1]` |
| `hmask` | `uint32_t` | 52..55（4 B） | 28..31（4 B） | 哈希掩码（桶数减 1），0 表示空哈希段 |
| `freetop` | `MRef` | 56..63（8 B） | 存放在 `node[0].freetop` | 哈希段空闲槽逆向游标 |
| 合计 | — | 64 B（1 条缓存行） | 32 B（0.5 条缓存行） | GC64 下表头恰好对齐 64 B 缓存行 |

这份排布落定了三处硬件级优化：

- **热字段同居一条缓存行**：查表所需的 `array`、`metatable`、`node`、`asize`、`hmask` 全落在偏移 16..55 内，一次缓存行加载即可拿齐双段元数据。
- **`metatable` 跨类型同偏移**：与 `GCudata->metatable` 共享偏移，汇编解释器与 JIT 元方法查表路径无需按对象类型分支即可统一取元表。
- **`G(L)->nilnode` 消除判空分支**：空哈希段（`hbits == 0`）时 `t->hmask` 为 0，`t->node` 指向全局哨兵 `G(L)->nilnode`（其 `key`/`val` 为 `nil`，`next` 为 `NULL`）。任何查表路径都可无条件计算 `&noderef(t->node)[hash & t->hmask]`：`hash & 0` 恒命中 `nilnode` 并自然结束，热路径零空指针检查 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)。

![GC64 表头占满 64 字节缓存行且小数组贴尾共置](assets/03-gctab-array-hash-brent/fig-02.svg)

### 1.2 Node 24 B 定长设计：为什么非 GC64 与 GC64 等大

`src/lj_obj.h` 第 488–497 行定义了哈希节点 `Node` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
typedef struct Node {
  TValue val;           /* Value object. Must be first field. */
  TValue key;           /* Key object. */
  MRef next;            /* Hash chain. */
#if !LJ_GC64
  MRef freetop;         /* Top of free elements (stored in t->node[0]). */
#endif
} Node;
LJ_STATIC_ASSERT(offsetof(Node, val) == 0);
```

两项约束决定了 `Node` 的紧凑性：

1. **`offsetof(Node, val) == 0` 使 `Node*` 与 `TValue*` 同址**：查表命中后直接返回 `&n->val` 无需加偏移；JIT 常量键特化 `IR_HREFK` 计算相对字节距 `hslot` 时，可直接除以 24 还原槽位索引 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)。
2. **`freetop` 跨模式迁徙保住 24 B 定长**：`LJ_GC64=0` 时 `val`（8 B）+ `key`（8 B）+ `next`（4 B）为 20 B，8 B 对齐原本会浪费 4 B 尾填充；Mike Pall 将仅在 `t->node[0]` 使用的 4 B `freetop` 塞入该空隙。切到 `LJ_GC64=1` 后，8 B `next` 填满偏移 16..23，`Node` 仍为 24 B，8 B `freetop` 迁入 `GCtab` 偏移 56..63。

由此得到决定双段成本的关键比例：数组单槽 8 B，哈希单槽 24 B，单位槽位恰为 1:3。

### 1.3 `colo` 小数组共置优化：`table.new(15, 0)` 与 `table.new(16, 0)` 的分水岭

面对坐标、头部二元组等大量短数组，分两次向分配器申请 `GCtab` 和 `TValue[]` 会导致堆头翻倍和跨页缓存未命中。`src/lj_def.h` 定义了 `LJ_MAX_COLOSIZE = 16` [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)，`newtab` 在 `0 < asize <= 16` 时通过单次 `lj_mem_newgco(L, sizetabcolo(asize))` 把数组直接贴在 64 B 表头尾部，`t->colo` 记为 `asize`，`t->array` 指向 `(char *)t + 64` [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)。

容易忽略的边界在 `lj_tab_new_ah(L, a, h)`（即 `table.new(a, h)` 与 `lua_createtable` 的底层）：因 Lua 惯用 1-based 下标而数组段包含 0 号槽，非零 `a` 会被传为 `asize = a + 1`：

- `table.new(15, 0)`：`asize = 16 <= 16`，触发共置，单次分配 64 + 128 = 192 B（3 条缓存行），`colo = 16`。
- `table.new(16, 0)`：`asize = 17 > 16`，失去共置，拆为 64 B 表头与 136 B 数组两次独立分配（净载荷 200 B，外加两份分配器头与额外指针跳转）。

当共置表在运行期扩缩容时，`lj_tab_resize`（第 241–280 行）与 `lj_tab_free`（第 216–226 行）借 `t->colo` 的符号位协同管理生命周期：

- **扩容分离**：`asize > oldasize` 且 `t->colo > 0` 时，新分配独立 `TValue[asize]` 拷走旧元素，并执行 `t->colo |= 0x80` 翻成负数（低 7 位留存原共置槽数）；表头后的旧尾字节留待表释放时一并回收。
- **逻辑缩容**：`asize < oldasize` 时改小 `t->asize` 并将溢出槽迁入哈希段，仅当 `t->colo <= 0` 时才对 `t->array` 执行物理 `lj_mem_realloc`，避免把表内偏移指针交给分配器。
- **精准释放**：`lj_tab_free` 仅在 `t->colo <= 0` 时释放独立数组，若 `t->colo != 0` 则按 `sizetabcolo((uint32_t)t->colo & 0x7f)` 归还共置总字节数，保证 `g->gc.total` 精确无误。

### 1.4 硬容量上限与表对象的后向写屏障

`src/lj_def.h` 第 59–62 行锁死了双段硬上限，越界即抛出 `table overflow`（`LJ_ERR_TABOV`）[[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)：

- **数组段上限**：`LJ_MAX_ABITS = 28`，`LJ_MAX_ASIZE = (1 << 27) + 1 = 134,217,729` 槽（下标 0..134,217,728），最大 1,073,741,832 B（约 1.000 GiB）。
- **哈希段上限**：`LJ_MAX_HBITS = 26`，最多 $`2^{26} = 67,108,864`$ 个 `Node`（`hmask = 67,108,863`），最大 1,610,612,736 B（1.500 GiB）。
- **最小非空哈希段**：`hsize2hbits(s)` 对 `s = 1` 返回 `hbits = 1`（2 个 `Node`，48 B）而非 1 槽，因为 `hmask == 0` 已被保留作 `nilnode` 空表哨兵 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.h)。

2026 年 5 月的 commit `8f421c81ec` 将 `lj_tab_new_ah` 参数改为 `uint32_t`（保留 C API `lua_createtable` 的 `int` 签名并在调用处显式强转），杜绝传入负长度时的有符号溢出未定义行为，直接交由上限检查报错。

在增量三色 GC 中，表是高频批量写入的容器。`src/lj_gc.h` 第 80–102 行为表采用后向写屏障（Backward Barrier）`lj_gc_barrierback`：一旦黑色表被写入，不逐个把白色子对象标灰，而是把表自身退回灰色挂入 `g->gc.grayagain`，同一 GC 周期内的后续写入见 `isblack(t)` 为假便直接跳过，待原子阶段再重扫一次 [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)。此外，因为向死键槽写入新值可能隐式复活旧键指针，表写入屏障需同时覆盖键与值，解释器与 `lj_tab_newkey` 统一执行极轻量的 `lj_gc_anybarriert(L, t)` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。

---

## 2. 哈希段查找与 Brent 变异散列：链长压缩、三态节点与伪复活困境

不同于外部拉链（为每个碰撞节点单独 `malloc`）或线性探测（高负载聚簇急剧退化），LuaJIT 哈希段采用合并链式开放寻址（Coalesced Chaining）叠加 Brent 变异：所有碰撞节点紧凑存于连续 `Node[]` 内，插入时遇到占坑的外来节点即刻将其挪走，把主位归还真正属于该桶的键 [[3]](https://maths-people.anu.edu.au/~brent/pub/pub013.html) [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)。

### 2.1 多类型键哈希路由：字符串直取 `sid`、浮点抹符号位与 `hashrot`

`src/lj_tab.h` 与 `src/lj_tab.c` 的 `hashkey` 为四类合法键提供零分配哈希路由 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.h)：

```c
#define HASH_ROT1   14
#define HASH_ROT2   5
#define HASH_ROT3   13

static LJ_AINLINE uint32_t hashrot(uint32_t lo, uint32_t hi)
{
  lo ^= hi; hi = lj_rol(hi, HASH_ROT1);
  lo -= hi; hi = lj_rol(hi, HASH_ROT2);
  hi ^= lo; hi -= lj_rol(lo, HASH_ROT3);
  return hi;
}

#define hashstr(t, s)   hashmask(t, (s)->sid)
#define hashnum(t, o)   hashlohi((t), (o)->u32.lo, ((o)->u32.hi << 1))
#define hashgcref(t, r) hashlohi((t), (uint32_t)gcrefu(r), (uint32_t)(gcrefu(r) >> 32))
```

各类型键的处理细节如下：

1. **字符串键（`hashstr`）**：得益于全局驻留（参见 [LJT-02](./02-gcstr-interning-hash-buffer.md)），`GCstr` 创建时已算好 `s->sid`；查表直接按 `s->sid & t->hmask` 定位主位，相等比较退化为单条指针比对 `strV(&n->key) == key`。
2. **数值键（`hashnum`）**：IEEE 754 中 `-0.0` 与 `+0.0` 仅差最高符号位，但 Lua 语义规定二者为同一键。`hashnum` 把高 32 位左移 1 位 `((o)->u32.hi << 1)` 抹去符号位，使 `-0.0` 与 `+0.0` 产出同一哈希；`lj_tab_newkey` 落盘前再通过 `if (tvismzero(&n->key)) n->key.u64 = 0` 将 `-0.0` 归一为 `+0.0`。哈希段数值键恒以 `lua_Number`（double）存放，即使在 `LJ_DUALNUM` 平台也会先将 `int32_t` 转浮点再哈希。
3. **布尔键与引用键（`hashgcref`）**：布尔值直接映射到 0/1 槽；表、函数、userdata 与 lightuserdata 指针经暴力调参选定的 `hashrot`（14/5/13 循环左移加异或减法）充分雪崩混淆，避免堆地址低位对齐造成的桶聚簇。
4. **非法键防护**：`lj_tab_set` 拒绝 `nil`（`LJ_ERR_NILIDX`）与 `NaN`（`LJ_ERR_NANIDX`）；`lj_tab_get` 遇此二者不抛错，直接返回 `niltv(L)`。

### 2.2 `lj_tab_newkey` 与 Brent 变异：挪移非主位占坑节点

写新键时进入 `src/lj_tab.c` 第 436–509 行的 `lj_tab_newkey` [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)：

```c
TValue *lj_tab_newkey(lua_State *L, GCtab *t, cTValue *key)
{
  Node *n = hashkey(t, key);
  if (!tvisnil(&n->val) || t->hmask == 0) {
    Node *nodebase = noderef(t->node);
    Node *collide, *freenode = getfreetop(t, nodebase);
    do {
      if (freenode == nodebase) {      /* 无空闲节点则整表重算 */
        rehashtab(L, t, key);
        return lj_tab_set(L, t, key);
      }
    } while (!tvisnil(&(--freenode)->key));
    setfreetop(t, nodebase, freenode);
    collide = hashkey(t, &n->key);
    if (collide != n) {                /* 占坑者非本槽主位：Brent 挪移 */
      while (noderef(collide->next) != n)
        collide = nextnode(collide);
      setmref(collide->next, freenode);
      freenode->val = n->val;
      freenode->key = n->key;
      freenode->next = n->next;
      setmref(n->next, NULL);
      setnilV(&n->val);
      /* 随后检查并重链伪复活键（详见节点三态分析） */
    } else {                           /* 占坑者确为主位：新键头插挂链 */
      setmrefr(freenode->next, n->next);
      setmref(n->next, freenode);
      n = freenode;
    }
  }
  n->key.u64 = key->u64;
  if (LJ_UNLIKELY(tvismzero(&n->key))) n->key.u64 = 0;
  lj_gc_anybarriert(L, t);
  return &n->val;
}
```

四条分支覆盖全部插入路径：

1. **主位空闲**：`t->hmask > 0` 且 `tvisnil(&n->val)`（涵盖 Free 与 Dead 两种节点），直接写入 `n->key`、执行写屏障并返回 `&n->val`。
2. **向低地址倒扫 `freetop`**：`freetop` 初始位于 `&node[hmask + 1]`，向左寻找第一个 `key == nil` 的空闲槽；退到 `nodebase` 仍无空槽时调用 `rehashtab` 重建并重试。
3. **占坑者属于本主位（`collide == n`）**：不移动主位节点，把 `freenode` 头插到 `n->next` 处存放新键。
4. **占坑者为外来碰撞节点（`collide != n`，Brent 变异）**：沿 `collide` 链找到 `n` 的前驱，把占坑者整体搬至 `freenode` 并更新前驱 `next`，清空主位 `n` 后交由新键独占。此举打破两条不同哈希链的物理黏连，确保任何曾经存在过的桶，其主位槽内一定住着属于该桶的键。

![Brent 挪移占坑非主位节点把满载最长链压低一半](assets/03-gctab-array-hash-brent/fig-03.svg)

用 `calc/03.py` 在 1,024 槽哈希段上以 50% 至 100% 负载因子各运行 50 轮随机哈希仿真，定量对比启用 Brent 非主位挪移与朴素合并链式（不挪移占坑者）：

| 负载因子（键数 / 1,024） | Brent 平均跳数 | Brent 主位直中率 | Brent 最长链 | 朴素平均跳数 | 朴素主位直中率 | 朴素最长链 | Brent 平均挪移数 |
|---|---|---|---|---|---|---|---|
| 50.0%（512 键） | 1.251 | 78.7% | 6 | 1.299 | 75.0% | 8 | 19 |
| 75.0%（768 键） | 1.377 | 70.3% | 7 | 1.490 | 62.4% | 9 | 60 |
| 87.5%（896 键） | 1.435 | 66.8% | 9 | 1.597 | 56.3% | 11 | 94 |
| 95.0%（973 键） | 1.472 | 64.9% | 8 | 1.670 | 52.6% | 15 | 119 |
| 100.0%（1,024 键） | 1.495 | 63.5% | 8 | 1.716 | 50.1% | 18 | 137 |

即便负载打满到 100%（LuaJIT 允许 `freetop` 用尽最后一槽才扩容，无需在 70% 提前翻倍），Brent 变异仍保住 63.5% 的键一步命中主位，平均仅 1.495 跳，最坏链长从 18 压低至 8（降幅 55.6%），而整张表构建期间平均仅发生 137 次节点搬移 [[3]](https://maths-people.anu.edu.au/~brent/pub/pub013.html)。

### 2.3 节点三态（Free / Alive / Dead）、死键轮转与伪复活困境

观察 `lj_tab_newkey` 可见一处关键差异：寻找冲突空槽查的是 `tvisnil(&(--freenode)->key)`，而判断主位可写查的是 `tvisnil(&n->val)`。这源自 LuaJIT 哈希节点的严格三态模型 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) [[23]](https://github.com/LuaJIT/LuaJIT/issues/494)：

- **Free（空闲态）**：`key == nil` 且 `val == nil`，唯一可被 `freetop` 倒扫分配的状态。
- **Alive（活跃态）**：`key != nil` 且 `val != nil`，参与查找、`pairs` 遍历以及 GC `gc_traverse_tab` 强引用标记 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。
- **Dead（死键态）**：`key != nil` 且 `val == nil`。执行 `t[k] = nil` 删键时只清 `val`，刻意保留 `n->key` 与链表结构不动。

`src/lj_obj.h` 第 132–146 行点破了保留死键的动机：只要不摧毁死键，某个字段在 `nil` 与非 `nil` 间反复切换并穿插 GC 时，其物理节点偏移保持不变，JIT 编译出的常量键查找 `IR_HREFK` 就不会退化，且能安全地把 `HREF`/`HREFK` 提升到 GC 步进之外 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。

这一取舍带来两项需要开发者在设计阶段就看清的副作用：

1. **死键轮转诱发高频 `rehashtab`**：假设一张 16 槽滑窗缓存表始终只维持 2 个活跃键，但每来一条新请求就插入新键并删除旧键。因旧槽变为 Dead（`key != nil`），`freetop` 倒扫永远不会复用这些 Dead 槽，每插入 14 个新键就会耗尽 `freetop` 触发一次 `rehashtab`。虽然 `counthash` 只统计活跃键从而避免内存泄漏，但持续的周期性 `rehash` 会拖慢热路径。
2. **GC 地址复用导致「伪复活（Pseudo-Resurrection）」**：Dead 节点的 `val` 为 `nil`，GC 遍历 `gc_traverse_tab` 时会跳过标记其 `key` [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。当旧字符串 `s1` 被 GC 回收释放后，其悬空地址仍留在 Dead 槽的 `n->key` 里；若后续分配器恰好将同一地址分给哈希值完全不同的新驻留字符串 `s2`，而 `t[s2] = v` 的查表链恰好途经该 Dead 槽，指针相等 `strV(&n->key) == s2` 就会意外命中并让 `s2` 复活在一条主位根本不属于 `s2->sid` 的陌生链上 [[24]](https://github.com/LuaJIT/LuaJIT/commit/046129dbdda5261c1b17469a2895a113d14c070a)。一旦后续 Brent 挪移拆动链头，就需要 `src/lj_tab.c` 第 463–496 行的双层重链逻辑把误挂的伪复活节点归位——而正是这层重链的边界疏漏，酿成了后文剖析的 `#494` 死循环事故。

![哈希节点三态与伪复活键重链决定查表不变量](assets/03-gctab-array-hash-brent/fig-04.svg)

---

## 3. 双段动态分界与 `#t` 二分长度：25% 密度线、扩容代价与空洞陷阱

表在运行期持续吸纳或删除键值时，`rehashtab` 负责在连续数组与哈希段之间寻找内存与速度的平衡点，而 `#t` 则负责在 $`O(\log N)`$ 时间内给出序列长度边界。两段代码合计不足 150 行，却埋着 LuaJIT 最常被误判的性能与语义陷阱。

### 3.1 `rehashtab` 与 `bestasize`：为什么 LuaJIT 的分界线是超过 25% 而非 50%

当 `freenode == nodebase` 时，`rehashtab(L, t, ek)` 统计数组段、哈希段及待插键 `ek` 中所有落在 `[0, LJ_MAX_ASIZE - 1]` 的整数键，按对数区间计入 `uint32_t bins[28]`，再调用 `bestasize` 确定新数组长度 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)：

```c
static uint32_t countint(cTValue *key, uint32_t *bins)
{
  if (tvisnum(key)) {
    int64_t i64; int32_t k;
    if (lj_num2int_cond(numV(key), i64, k, (uint32_t)i64 < LJ_MAX_ASIZE)) {
      bins[(k > 2 ? lj_fls((uint32_t)(k-1)) : 0)]++;
      return 1;
    }
  }
  return 0;
}

static uint32_t bestasize(uint32_t bins[], uint32_t *narray)
{
  uint32_t b, sum, na = 0, sz = 0, nn = *narray;
  for (b = 0, sum = 0; 2*nn > (1u<<b) && sum != nn; b++)
    if (bins[b] > 0 && 2*(sum += bins[b]) > (1u<<b)) {
      sz = (2u<<b)+1;
      na = sum;
    }
  *narray = sz;
  return na;
}
```

核对位运算可得与二手资料截然不同的真实门槛：

- `bins[0]` 统计 `{0, 1, 2}`（0 号键也计入 `bins[0]`）；对 $`b \ge 1`$，`bins[b]` 统计 $`(2^b, 2^{b+1}]`$。
- 桶 `b` 对应的候选数组长度为 `sz = (2u << b) + 1`（即 $`2^{b+1} + 1`$ 槽），而准入条件为 `2 * sum > (1u << b)`，等价于：

$$
\text{sum} > 2^{b-1} = \frac{1}{4} \cdot 2^{b+1}
$$

PUC-Rio Lua 5.1 要求区间 $`[1, 2^i]`$ 占用率严格超过 50% 才分配 $`2^i`$ 数组 [[1]](https://www.lua.org/doc/jucs05.pdf)，而 LuaJIT 2.1 只要求 $`[0, 2^{b+1}]`$ 占用率严格超过 25% 就分配 $`2^{b+1} + 1`$ 数组。原因就在 8 B `TValue` 与 24 B `Node` 的三倍差价里，用 `calc/03.py` 复算边界一目了然：

- **513 键分布于 1..2048（密度 25.05%）**：`b = 10` 时 `2 * 513 > 1024` 成立，LuaJIT 分配 `asize = 2,049`、`hsize = 0`，总内存 16,456 B（32.08 B/键）。若改用纯哈希（`hbits = 10`，1,024 槽），总内存达 24,640 B（48.03 B/键）——数组在刚过 25% 线时仍比纯哈希省 33.2% 内存（哈希反超 49.7%），还免去了哈希计算与链表寻址。
- **512 键分布于 1..2048（密度恰好 25.00%）**：`2 * 512` 不大于 1024，判定失败，退回 `asize = 3`（24 B）加 `hsize = 512`（12,288 B），合计 12,376 B（24.17 B/键）。一字之差便触发 511 个键整体跨段迁移。
- **稀疏表 `{[1] = v, [100000] = v}`**：循环在 `b = 2` 提前退出，落定 `asize = 3` 加 `hsize = 2`，总占仅 136 B，彻底避免按最大下标分配 800 KiB 连续数组。

![数组 8 字节与哈希 24 字节的 3 倍差决定分界阈值](assets/03-gctab-array-hash-brent/fig-05.svg)

从空表 `{}` 顺序写入时的动态扩容代价同样不容小觑（`calc/03.py` 精确追踪）：

- **顺序插 `t[1]..t[1024]`**：`asize` 经历 `0 → 3 → 5 → 9 → 17 → 33 → 65 → 129 → 257 → 513 → 1,025`，共 10 次 `rehashtab` 与 10 次 `lj_mem_realloc`，累计数组分配 16,448 B（最终 8,200 B）。改用 `table.new(1024, 0)` 后一次分配 8,200 B，零扩容。
- **顺序插 100 个字符串键**：`hsize` 经历 `0 → 2 → 4 → 8 → 16 → 32 → 64 → 128`，共 7 次 `rehashtab`，累计分配 254 个 `Node`（6,096 B）与 126 次旧键重插。改用 `table.new(0, 100)` 只需 128 个 `Node`（3,072 B），临时周转减半且重插归零。

### 3.2 `#t` 二分长度算子：快慢路径、提示校验与 `nil` 空洞悬崖

Lua 5.1 手册 2.5.5 节将 `#t` 定义为任意满足 `t[n] ~= nil` 且 `t[n+1] == nil` 的整数边界；当数组含有 `nil` 空洞时，标准不承诺返回哪一处边界 [[2]](https://www.lua.org/manual/5.1/manual.html)。LuaJIT 在 `src/lj_tab.c` 第 630–686 行提供三层求值路径 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)：

```c
MSize LJ_FASTCALL lj_tab_len(GCtab *t)
{
  size_t hi = (size_t)t->asize;
  if (hi) hi--;
  if (hi > 0 && LJ_LIKELY(tvisnil(arrayslot(t, hi)))) {
    size_t lo = 0;
    while (hi - lo > 1) {
      size_t mid = (lo+hi) >> 1;
      if (tvisnil(arrayslot(t, mid))) hi = mid; else lo = mid;
    }
    return (MSize)lo;
  }
  return t->hmask ? tab_len_slow(t, hi) : (MSize)hi;
}
```

- **数组快路径（`lj_tab_len`）**：增长中数组的尾槽 `array[asize - 1]` 通常为 `nil`，直接在 `[0, asize - 1]` 内做纯数组二分（`asize = 1,025` 仅需 10 步，`asize = 1,048,577` 仅需 20 步）；若尾槽非 `nil` 且 `hmask == 0`，`O(1)` 返回 `asize - 1`。
- **混合慢路径（`tab_len_slow`）**：若尾槽非 `nil` 且存在哈希段，以 `hi += hi` 指数倍增探测上界（每次调用 `lj_tab_getint`），撞见第一个 `nil` 后再在 `[lo, hi]` 二分；仅当 `hi > 0x7fffffff - 2` 才退回线性扫描。
- **JIT 提示校验（`lj_tab_len_hint`）**：JIT 录制循环内 `#t` 发射 `IR_ALEN` 时传入前次长度作 `hint`，两步判断 `!tvisnil(tv) && tvisnil(tv+1)` 命中即 `O(1)` 返回。

二分机制在空洞面前极度敏感。用 `calc/03.py` 追踪 `asize = 9` 的三组对照：

- **表 A** `{10, 20, nil, 40, nil, 60, 70, nil}`：`lo = 0, hi = 8` → `mid = 4`（40）→ `mid = 6`（60）→ `mid = 7`（70）→ 返回 `#t = 7`，越过 3、5 两处空洞。
- **表 B（仅执行 `t[4] = nil`）**：`mid = 4` 命中 `nil` → 区间折叠至 `[0, 4]` → `mid = 2`（20）→ `mid = 3`（`nil`）→ 返回 `#t = 2`。删去单个中间槽，下游 `for i = 1, #t` 与 `table.concat` 立马截断丢失下标 6 与 7。
- **表 C（慢路径）**：`asize = 5` 全满且哈希段含 `{[5]=5, [6]=6, [8]=8}`，`tab_len_slow(t, 4)` 倍增试探 `hi = 5`（非空）→ `hi = 10`（`nil`），在 `[5, 10]` 二分得到 `#t = 6`，同样静默漏掉下标 8。

![清零单个中间键让二分长度从 7 骤降至 2](assets/03-gctab-array-hash-brent/fig-06.svg)

工程解法只有两条：用非 `nil` 哨兵（OpenResty 下为 `ngx.null`）填补空位，或在容器内显式维护长度字段 `n`（仿照 `table.pack` 的 `t.n` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_table.c)），不再对稀疏列表调用 `#t`。

### 3.3 GCtab 与 Trace JIT 的双向耦合：AREF、HREFK、遍历与 Table Bump 教训

`src/lj_record.c` 第 1455–1690 行把表访存直接编译为四类特化 SSA IR [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)：

1. **数组下标快路径（`IR_AREF` + `ABC`）**：整数键 $`k < \text{asize}`$ 时发射 `FLOAD(ASIZE)`、`ABC` 边界检查与 `FLOAD(ARRAY) + AREF`，经循环优化（LICM）外提后循环内退化为单条偏移访存。若对非空数组表混用无法证明为整数的动态浮点键，第 1481 行直接抛出 `LJ_TRERR_NYITMIX` 中止录制。
2. **常量哈希键特化（`IR_HREFK`）**：访问 `ctx.user_id` 这类常量键时，录制器记下节点下标 `hslot / 24`（不超过 65,535），发射 `HMASK` 守卫与 `IR_HREFK(node, kslot)`，运行时完全跳过哈希与拉链，直达固定槽核对一次键指针即读写值。
3. **动态键与新建槽位（`IR_HREF` / `IR_NEWREF`）**：变量键走 `IR_HREF` 通用查找；写入新键走 `IR_NEWREF` 调用 `lj_tab_newkey` 并接 `IR_TBAR` 表写屏障。
4. **`pairs` 遍历线性化**：`lj_tab_next` 将双段拼成连续索引空间 `[0 .. asize - 1]`（数组）与 `[asize .. asize + hmask]`（哈希），现代 LuaJIT 2.1 用 `BC_ISNEXT`/`BC_ITERN` 特化 `pairs` 循环，已可直接被 Trace JIT 编译 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)。
5. **`LUAJIT_ENABLE_TABLE_BUMP` 的教训（Issue `#606`）**：`src/lj_record.c` 第 1334 行的 `rec_idx_bump` 原意是自动撑大频繁扩容的 `TNEW`/`TDUP` 初始容量，但就地扩充 `TDUP` 模板表会让其他已编译 Trace 中被 `lj_opt_fwd_hrefk` 摘掉守卫的硬编码 `HREFK` 偏移失效 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)，因此默认构建维持关闭，热路径仍需由业务代码通过 `table.new` 主动声明容量。

---

## 4. `table.new`、`table.clear`、OpenResty `table.*` 扩展与 `tablepool` 复用工程

在单请求仅数毫秒的 OpenResty 网关里，减少表扩容与保证热路径可 JIT 编译同等重要。LuaJIT 上游与 `openresty/luajit2` 共同构建了六大可编译表扩展原语，加上 `lua-tablepool` 形成完整的对象生命周期工具链。

### 4.1 上游原语 `table.new` 与 `table.clear`：下沉门槛与 `HREFK` 别名坑

LuaJIT 2.1 在 `src/lib_table.c` 预注册了 `table.new` 与 `table.clear` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_table.c) [[14]](https://luajit.org/extensions.html)。`src/lj_ffrecord.c` 第 1531–1556 行揭示了两道隐性门槛 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)：

```c
static void LJ_FASTCALL recff_table_new(jit_State *J, RecordFFData *rd)
{
  TRef tra = lj_opt_narrow_toint(J, J->base[0]);
  TRef trh = lj_opt_narrow_toint(J, J->base[1]);
  if (tref_isk(tra) && tref_isk(trh)) {
    int32_t a = IR(tref_ref(tra))->i;
    if (a < 0x7fff) {
      uint32_t hbits = hsize2hbits(IR(tref_ref(trh))->i);
      a = a > 0 ? a+1 : 0;
      J->base[0] = emitir(IRTG(IR_TNEW, IRT_TAB), (uint32_t)a, hbits);
      return;
    }
  }
  J->base[0] = lj_ir_call(J, IRCALL_lj_tab_new_ah, tra, trh);
}
```

第一，仅当 `a`、`h` 均为编译期常量且 $`a < 32767`$（`0x7fff`）时，`table.new` 才发出可参与 Allocation Sinking（分配下沉，见 [LJT-10](./10-allocation-sinking-snapshot-exit.md)）的 `IR_TNEW`；若参数为运行期变量或 $`a \ge 32767`$，则退回无法下沉的 C 调用 `IRCALL_lj_tab_new_ah`。

第二，`table.clear(t)` 保留 `asize`/`hmask`、重置 `freetop` 并清零所有槽位，但既不缩容也不清除 `metatable`。2022 年 1 月的 LuaJIT Issue `#792` 还暴露过一条经典编译器别名缺陷：循环里把模板表 `tab = {a = i}` 放入外层数组 `hh = {tab, {a = 1}}` 后执行 `table.clear(hh[w])` 再读 `tab.a`，JIT 因 `lj_opt_fwd_hrefk` 和 `fwd_ahload` 未检查跨 `IRCALL_lj_tab_clear` 的别名冲突，错误地把清空前的旧值 1000 折叠转发过来，并把随后的回写消除成 `nil` [[29]](https://github.com/LuaJIT/LuaJIT/issues/792)。Mike Pall 在 commit `d5a237eae0` 中补入 `fwd_aa_tab_clear` 别名校验修复了该问题 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c) [[30]](https://github.com/LuaJIT/LuaJIT/commit/d5a237eae03d2ad346f82390836371a952e9a286)。

此外，标准 `table.insert` 只有两参数尾插可被 JIT 录制（展开为 `IR_ALEN + 1` 加写槽），三参数中间插入 `table.insert(t, pos, v)` 直接调用 `recff_nyiu` 中止 Trace，而 `table.sort` 与 `table.maxn` 同样无录制器 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)。热循环尾插优先采用显式索引 `n = n + 1; t[n] = v`，同时省下二分求长开销。

### 4.2 `openresty/luajit2` 四大表扩展逐函数拆源码

`openresty/luajit2`（基线 `v2.1-20261117`）新增了四个可 JIT 编译的扩展函数 [[16]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c) [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)，直接核对 `src/lj_tab.c` 与 `src/lj_ffrecord.c` 的真实逻辑 [[15]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c) [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c)：

1. **`table.clone(src)`（`lj_tab_dup_helper(L, src, 1)`）**：复用模板表批量拷贝器，按原 `asize`/`hbits` 分配目标表；数组段在 `asize < 64` 时循环逐槽复制、达到 64 槽以上走 `memcpy`；哈希段按槽位直拷并用指针差 `d` 一次性重定位 `freetop` 与所有 `next` 链指针，无需重新哈希。OpenResty 实测在 `edgelang-fan` 编译器中取得 7% 整体提速 [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)。边界是仅浅拷贝、不复制 `metatable`，且忠实继承源表已经撑大的冗余容量。
2. **`table.nkeys(t)`（`lj_tab_nkeys`）**：全量扫描 `array[0..asize-1]` 与 `node[0..hmask]` 计数非 `nil` 槽，复杂度严格为 $`O(\text{asize} + \text{hmask})`$，不可当作 `O(1)` 元数据反复放进热循环。
3. **`table.isempty(t)`（`lj_tab_isempty`）**：同序扫描但遇首个非 `nil` 槽立即短路返回 `false`；非空密集表几乎恒为 `O(1)`，空表则扫完全容量。JIT 录制为 `IRCALL` 加布尔特化守卫，可直接驱动死分支消除。
4. **`table.isarray(t)`（`lj_tab_isarray`）**：最容易按字面误解的扩展函数，源码仅 20 行 [[15]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c)：

```c
int LJ_FASTCALL lj_tab_isarray(const GCtab *src)
{
  Node *node = noderef(src->node);
  for (ptrdiff_t i = (ptrdiff_t)src->hmask; i >= 0; i--)
    if (!tvisnil(&node[i].val)) {
      cTValue *o = &node[i].key;
      if (LJ_UNLIKELY(tvisint(o))) continue;
      if (LJ_UNLIKELY(tvisnum(o))) {
        lua_Number n = numberVnum(o);
        if (LJ_LIKELY(rint((double) n) == n)) continue;
      }
      return 0;
    }
  return 1;
}
```

可见三个隐藏语义：不扫描数组段，复杂度仅为 $`O(\text{hmask} + 1)`$；空表 `{}` 与带 `nil` 空洞的稀疏整数表均返回 `true`；哈希段内只要所有键满足 `rint(n) == n`，即便出现负整数 `[-5]`、零 `[0]` 或超大整数键同样返回 `true`。若业务需要严格 1..N 连续数组（如 JSON 编码），需联合核验 `#t == table.nkeys(t)` 与 `t[0] == nil`。

![OpenResty 扩展函数全部可编译但扫描复杂度迥异](assets/03-gctab-array-hash-brent/fig-07.svg)

### 4.3 `lua-tablepool` 复用池：源码护栏、历史缺陷与 100,000 QPS 成本核算

OpenResty 网关每请求都会创建上下文表（如 APISIX 的 `api_ctx`）。`openresty/lua-tablepool` 用 75 行 Lua 实现了按 Worker 共享的小表回收池 [[19]](https://github.com/openresty/lua-tablepool/blob/master/lib/tablepool.lua)：

```lua
local max_pool_size = 200
function _M.release(tag, obj, noclear)
    if not obj then error("object empty", 2) end
    local pool = pools[tag]
    ...
    local cnt = pool.c + 1
    if cnt >= 20000 then           -- 每 20,000 次归还整池重置
        pool = newtab(4, 1); pools[tag] = pool
        pool.c = 0; pool[0] = 0
        return
    end
    pool.c = cnt
    local len = pool[0] + 1
    if len > max_pool_size then return end
    if not noclear then
        setmetatable(obj, nil)
        cleartab(obj)
    end
    pool[len] = obj; pool[0] = len
end
```

这套极简实现经历了三步关键加固：

- **容量封顶与周期重置**：每池上限 `max_pool_size = 200`（`pool[0]` 存栈顶长度避免 `#pool` 二分），超限直接交 GC；每 20,000 次 `release` 重建池子，驱逐长期滞留的异常膨胀表。
- **v0.02 补清 `metatable`（commit `cc0c6822b6`，2021 年 4 月）**：早期只调用 `cleartab(obj)`，遗漏 `table.clear` 不摘元表的特性，导致带 `__index` 代理元表的池化表被下一请求领走后出现跨请求数据污染；`doujiang24` 补加 `setmetatable(obj, nil)` 堵住该漏洞 [[21]](https://github.com/openresty/lua-tablepool/commit/cc0c6822b6f9c86543d6f54d6abc75e3be67259f)。
- **v0.03 延迟清槽（commit `bdcae6fa8f`，2023 年 6 月）**：把 `setmetatable` 与 `cleartab` 移至 `len > max_pool_size` 判满之后，省去对丢弃表的无效清零 [[22]](https://github.com/openresty/lua-tablepool/commit/bdcae6fa8f23f7db0d6bc13e1238652d939c2e4b)。

按 `calc/03.py` 核算一台 **100,000 req/s、8 Worker（每 Worker 12,500 req/s）** 网关的每请求 16 键上下文表开销：

| 方案 | 单请求分配字节 | 单请求扩容 / 重插 | 每 Worker 分配速率 | 8 Worker 总速率 | 常驻开销与主要代价 |
|---|---|---|---|---|---|
| 朴素空表 `{}` | 784 B（64 + 30×24） | 4 次扩容 / 14 次重插 | 9.80 MB/s | 78.40 MB/s | 高频 `rehash` 与 GC 扫描 |
| `table.new(0, 16)` | 448 B（64 + 16×24） | 0 次扩容 / 0 次重插 | 5.60 MB/s | 44.80 MB/s | 分配字节省 42.9%，零扩容 |
| `lua-tablepool`（cap=200） | 稳态近似 0 B | 0 次扩容 / 0 次重插 | 每 1.6 s 重置 1 次池 | 极低 | 常驻 87.5 KiB/Worker，归还清 16 槽（384 B） |

`lua-tablepool` 官方文档特别警示：不要池化需要清理的数百上千槽大表，并在 C 级火焰图中紧盯 `lj_tab_clear` 帧 [[20]](https://github.com/openresty/lua-tablepool/blob/master/README.md)。一张 4,096 槽哈希表每次 `release` 会由 `clearhpart` 写穿 98,304 B（96.0 KiB），超过 32 KiB L1d 缓存 3 倍，清槽代价高于直接交由 GC 回收。

![按表规模与生命周期选择新建预分配或池化复用](assets/03-gctab-array-hash-brent/fig-08.svg)

---

## 5. 典型故障与公开事故：哈希成环、浅拷贝失真与表溢出

三起一手公开事故分别击中哈希段 Brent 重链、OpenResty 扩展与上游不变量耦合、以及扩容重入 GC 三道命门；第四则按机制构造的示意算例定量呈现大表池化的写带宽放大。

### 5.1 【公开事故】LuaJIT / OpenResty：`lj_tab_newkey` 伪复活键重链成环导致表查找死循环

- **组织 / 项目**：LuaJIT 上游与 OpenResty 社区（`LuaJIT/LuaJIT#494`，2019 年）[[23]](https://github.com/LuaJIT/LuaJIT/issues/494)
- **现象**：2019 年 4 月 24 日，Julien Desgats（`jdesgats`）报告表查找偶发无限死循环、CPU 占满 100%。GDB 现场显示哈希段 `Node.next` 形成 3 节点环或单节点自环，`lj_tab_getstr` 的链表遍历永不返回。
- **根因链条**：
  1. 2018 年 2 月 27 日，Mike Pall 提交 `046129dbdd` 修复「伪复活字符串键」在 Brent 挪移后的重链丢失，追加内层循环把所有非主位字符串键挂回各自真实主位 `mn` 之后 [[24]](https://github.com/LuaJIT/LuaJIT/commit/046129dbdda5261c1b17469a2895a113d14c070a)。
  2. 但该提交只校验了 `if (mn != freenode)`，遗漏了 `mn == nn`（节点自身已在主位）的情形。一旦命中 `mn == nn`，执行 `nn->next = mn->next; setmref(mn->next, nn)` 直接令 `nn->next` 指向 `nn` 自身，当场造出自环。
  3. Peter Cawley（`corsix`）形式化了三态节点不变量并证明冲突可波及非字符串键；社区中间提出的扩展补丁在 2019 年 9 月 1 日被章亦春（`agentzh`）反馈在 OpenResty 生产环境触发键丢失，回滚后恢复 [[23]](https://github.com/LuaJIT/LuaJIT/issues/494)。
- **修复与启示**：2019 年 12 月 8 日，Mike Pall 提交 `de48d00094` 将字符串专用判据泛化为 `hashkey(t, &nn->key)`，并把内层条件收紧为 `if (mn != freenode && mn != nn)`，彻底消除了成环与丢键缺陷 [[25]](https://github.com/LuaJIT/LuaJIT/commit/de48d000941f58a8d4d816e9d227de8a4f3c9de6)。长期运行且频繁删插短命字符串键的服务若停留在 2019 年底前的 2.1 快照，仍暴露在该风险中。

### 5.2 【公开事故】OpenResty `luajit2`：上游模板表 `nil` 哨兵改写导致 `table.clone` 静默抹除子表

- **组织 / 项目**：OpenResty（`openresty/luajit2`，2025 年，commit `ba1626825f`）[[27]](https://github.com/openresty/luajit2/commit/ba1626825f981b58065f96010739c62209b54c42)
- **现象**：2025 年 3 月中旬 `openresty/luajit2` 同步上游 `v2.1` 后，调用 `table.clone(t)` 浅拷贝嵌套表时，哈希段中凡是值为子表的字段（如 `{ k = { a = 1, b = 2 } }`）在副本 `t1` 中被静默清成 `nil`，直到下游访问 `t1.k.a` 才抛出空值索引异常。
- **根因链条**：
  1. 上游 LuaJIT 的常量模板表（`BC_TDUP`）只含基本类型，绝不含嵌套子表。为在编译期保住 `{ a = x, b = nil }` 的占位键，解析器把值设为模板表自身 `settabV(L, v, t)` 当作 `nil` 哨兵。
  2. 2025 年 3 月 11 日，上游提交 `538a82133a` 将自引用表值哨兵留到运行期，并在 `lj_tab_dup` 复制哈希段时增加 `if (tvistab(&n->val)) setnilV(&n->val);` [[26]](https://github.com/LuaJIT/LuaJIT/commit/538a82133ad6fddfd0ca64de167c4aca3bc1a2da)。在上游语境下 `lj_tab_dup` 仅服务于模板表，该假设成立。
  3. 但 `openresty/luajit2` 的 `table.clone` 直接复用 `lj_tab_dup` 拷贝运行期任意用户表，同步上游后这行哨兵清理逻辑立即把所有用户表的子表字段抹成了 `nil`。
- **修复与启示**：2025 年 4 月 13 日，`lijunlong` 提交 `ba1626825f` 拆出 `lj_tab_dup_helper(L, kt, is_tab_clone)`，改为 `if (!is_tab_clone && tvistab(&n->val)) setnilV(&n->val);` 并补齐 `t/table-clone.t` 解释器与 JIT 双路测试 [[27]](https://github.com/openresty/luajit2/commit/ba1626825f981b58065f96010739c62209b54c42)。下游分支复用上游内部原语时，对输入域不变量的隐式依赖往往在跨版本合并时爆发。

### 5.3 【公开事故】Kong / OpenResty `lua-resty-lock`：高 GC 压力下 `memo` 扩容重入触发 `table overflow`

- **组织 / 项目**：Kong / OpenResty（`openresty/lua-resty-lock#31`，2022 年）[[28]](https://github.com/openresty/lua-resty-lock/issues/31)
- **现象**：2022 年 7 月 28 日，Kong 团队 `fffonion` 报告生产环境高并发创建与释放 `lua-resty-lock` 对象时，内部引用表 `memo` 持续泄漏键位，最终撞破表上限报 `table overflow`。复现脚本通过 `table.nkeys(memo)` 实测录得每秒高达 10,000 键的泄漏：第 1 秒 `keys: 22301, used: 10001, unused: 0, leak: 12300`，2 秒后达 `keys: 46141, used: 10001, unused: 0, leak: 36140` [[28]](https://github.com/openresty/lua-resty-lock/issues/31)。
- **根因链条**：
  1. `lua-resty-lock` 用全局表 `memo` 与 `memo[0]`（`FREE_LIST_REF`）维护下标自由链表：`ref_obj` 弹出空闲下标（空则取 `#memo + 1`）并写 `memo[ref] = key`；锁对象被 FFI `__gc` 终结器回收时调用 `unref_obj` 把下标插回 `memo[0]`。
  2. 高 GC 压力下，`memo` 扩容经 `lj_mem_realloc` 推高 `g->gc.total` 越过 `gc.threshold`（注意 `lj_mem_realloc` 与 `lj_tab_newkey` 本身并不直接调用 `lj_gc_step`，而是在随后的 `lj_gc_check` 分配检查点或 JIT `asm_gccheck` 处唤醒增量 GC 并执行待终结锁对象的 `gc_lock`）。
  3. Issue 原文推测调用路径中若被增量 GC 触发 `gc_lock` 重入 `unref_obj` 改写 `memo[0]` 链头，外层持有的旧 `ref` 续写即会打断自由链表，使成批下标沦为孤岛、`#memo + 1` 单调膨胀直至 `table overflow`。

![高 GC 压力下 memo 扩容触发终结器重入打断链表](assets/03-gctab-array-hash-brent/fig-09.svg)

- **处置与启示**：Issue 对比了两条思路——改用 `newproxy` 替代 `memo`（lock/unlock 吞吐下降约 20%）或减少 `shdict` 引用注册频次以压低重入概率 [[28]](https://github.com/openresty/lua-resty-lock/issues/31)。底层教训清晰：LuaJIT 里 `GCtab` 扩容虽仅推高 `g->gc.total`、由后续分配检查点（如建表、拼串或 `ffi.new`）真正触发 `lj_gc_step`，但只要业务路径中存在任何 GC 检查点，凡会被 `__gc` 终结器触碰的全局表，其外部读写都需要按可重入的原子顺序编排。

### 5.4 【示意】网关突发批量请求撑大复用池引发的 `clearhpart` 带宽放大

以下为按机制构造的示意场景，数字为算例（由 `calc/03.py` 复算）。

设某 API 网关单 Worker 稳态吞吐为 15,000 req/s，通过 `lua-tablepool` 池化响应汇聚表 `resp_agg`（`tablepool.fetch("resp_agg", 0, 16)`）。常规请求仅写 12–16 个字段，正常哈希容量为 16 个 `Node`（384 B）。某批后台聚合查询单次写入 5,000 个键，将哈希段 `rehashtab` 撑至 8,192 个 `Node`（196,608 B = 192.0 KiB）。请求结束后照常 `release` 归还：

- 由于 `table.clear` 永不缩容，192.0 KiB 膨胀表带着 `hmask = 8191` 留在 LIFO 池顶，立即被下一个普通请求领走。
- 若 200 张池槽在到达 20,000 次重置门槛前全被批量请求撑大，单 Worker 驻留空壳内存达 200 × (64 + 196,608) = 39,334,400 B（37.51 MiB）。
- 每个普通 16 键请求归还时，`clearhpart` 都要清零全部 8,192 个 `Node`（写 192.0 KiB，为正常 384 B 的 512 倍）。在 15,000 req/s 下，单 Worker 仅清表即产生 2.75 GiB/s 无效写带宽（正常为 5.49 MiB/s），冲刷 L1d/L2 缓存并让 C 级火焰图上的 `lj_tab_clear` 占比飙升。

对应解法是在归还前按写入键数设闸门：超过预设小表上限（如 64 键）的表直接丢弃交由 GC，绝不放回复用池。

---

## 6. 生产排障与调优 Runbook

面向高并发 LuaJIT 与 OpenResty 生产服务，围绕 `GCtab` 落地以下 12 条可核验动作：

- [ ] **核对热路径小表的 `table.new(a, h)` 共置边界**：固定 1–15 元素的数组将 `a` 控制在 15 以内（`asize <= 16`，单次 192 B 共置分配），避免无意写成 `table.new(16, 0)` 平白多出一次堆分配与指针跳转。
- [ ] **确认 `table.new` 参数为编译期常量且 $`a < 32767`$**：检查 `jit.dump` 确认热点建表发出 `TNEW` 而非 `CALL lj_tab_new_ah`；运行期变量尺寸可按常见档位拆成少量常量分支以解锁分配下沉。
- [ ] **消除空表动态扩容与 `NEWREF` 风暴**：用 `luajit -jv` 或 `jit.dump` 检索热循环中的 `NEWREF` 与 `lj_tab_resize`；已知字段规模的上下文表与序列化表统一用 `table.new(narr, nrec)` 省去 4–10 次扩容。
- [ ] **杜绝对带 `nil` 空洞的数组使用 `#t` 或 `ipairs`**：在 OpenResty 中用 `ngx.null` 占位，或显式维护长度字段 `n`；代码评审重点拦截 `t[i] = nil` 之后紧跟 `#t`、`table.concat` 或 `table.sort` 的路径。
- [ ] **隔离半稀疏整数键表的 25% 密度抖动**：以大跨度业务 ID（雪花 ID、时间戳）作键时，避免混入低位连续键引发数组段在 25% 临界线来回搬迁；统一规划为字符串键或纯哈希段。
- [ ] **排查高频删插不同键引发的死键轮转 `rehash`**：若火焰图中 `rehashtab` 热点高企但业务表 `table.nkeys` 很小，说明 Dead 槽正持续耗尽 `freetop`；滑窗集合改用定长环形数组、双表交替 `table.clear` 或 `resty.lrucache`。
- [ ] **基线核验 LuaJIT 与 `openresty/luajit2` 关键补丁**：确认线上版本包含 `de48d00094`（`#494` 伪复活成环修复）、`d5a237eae0`（`#792` `HREFK` 跨 `table.clear` 修复）及 `openresty/luajit2` 的 `ba1626825f`（`table.clone` 抹除子表修复）。
- [ ] **校核 `table.nkeys` 与 `table.isarray` 的语义及复杂度**：不将 $`O(\text{asize} + \text{hmask})`$ 的 `table.nkeys` 放进遍历循环条件；需要严格 1..N JSON 数组语义时，将 `table.isarray(t)` 与 `#t == table.nkeys(t)` 及 `t[0] == nil` 联合判定。
- [ ] **清理热路径中的三参数 `table.insert` 与 `table.sort` NYI**：用 `jit.v` 排查 `NYI: FastFunc table.insert`；尾插改用显式游标 `n = n + 1; t[n] = v`，同时免去 `IR_ALEN` 二分。
- [ ] **在 C 级 On-CPU 火焰图中紧盯 `lj_tab_clear`**：一旦 `lj_tab_clear` 挤进热点前十，立即审计对应 `tablepool` `tag` 是否被突发批量请求撑大，对大表路径增设「超阈值直接丢弃不入池」守卫。
- [ ] **核验 `lua-tablepool` 版本与释放后零引用纪律**：确认版本不低于 v0.02（含 `cc0c6822b6` 清元表）并优先采用 v0.03（`bdcae6fa8f` 延迟清槽）；调用 `tablepool.release` 后不再在闭包、定时器或 `ngx.ctx` 子字段保留旧引用。
- [ ] **防范 `table overflow` 与终结器重入污染全局表**：监控模块级常驻表的 `table.nkeys` 趋势，百万级以上容器迁往 FFI `cdata` 数组或 `ngx.shared.DICT`；会被 `ffi.gc` 终结器修改的模块级管理表，不把未提交的链表中间态暴露在可能触发 GC 扩容的赋值语句两侧。

---

## 延伸阅读

- **本卷前后衔接**：回顾 64 位 `TValue` NaN 装箱与 `GCHeader` 请读 [LJT-01｜TValue NaN 装箱、GCobj 公共头与 GC64](./01-tvalue-nan-tagging-gc64.md)；回顾 `GCstr->sid` 与双层 ARX 抗碰撞请读 [LJT-02｜GCstr 字符串驻留、哈希抗碰撞与 string.buffer](./02-gcstr-interning-hash-buffer.md)；继续跟踪 `nomm` 负向缓存与元表查表机制请读 [LJT-04｜Proto、闭包 Upvalue 逃逸、Metatable 缓存与协程栈帧](./04-closures-upvalues-metatables-coroutines.md)。
- **JIT、GC 与 OpenResty 深化**：深入 `IR_TNEW` 分配下沉请见 [LJT-10｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)；深入 `lj_gc_barrierback` 后向写屏障与弱表清理请见 [LJT-13｜增量三色标记清除 GC、前/后向写屏障与 GC 抖动](./13-incremental-tricolor-gc-barriers.md)；深入 `openresty/luajit2` 全量补丁与云原生网关热路径请见 [LJT-21｜openresty/luajit2 增强分支与云原生网关热路径实践](./21-openresty-luajit2-extensions-kong-apisix.md)。
- **跨语言容器对照**：对比 Nginx 共享内存 slab 请见 [Nginx 运维与开发实战](https://zyaochen.github.io/nginx-devops/)；对比 Go 哈希表请见 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)；对比 CPython 紧凑字典请见 [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)。

---

## 参考文献

[1] Ierusalimschy et al. The Implementation of Lua 5.0 (2005) [https://www.lua.org/doc/jucs05.pdf](https://www.lua.org/doc/jucs05.pdf)

[2] Lua.org. Lua 5.1 Reference Manual: Length Operator (2006) [https://www.lua.org/manual/5.1/manual.html](https://www.lua.org/manual/5.1/manual.html)

[3] R. P. Brent. Reducing the retrieval time of scatter storage techniques (1973) [https://maths-people.anu.edu.au/~brent/pub/pub013.html](https://maths-people.anu.edu.au/~brent/pub/pub013.html)

[4] LuaJIT. src/lj_obj.h: GCtab & Node (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[5] LuaJIT. src/lj_def.h: table limits (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[6] LuaJIT. src/lj_tab.h: hash macros (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.h)

[7] LuaJIT. src/lj_tab.c: table core (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.c)

[8] LuaJIT. src/lib_table.c: table library (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_table.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_table.c)

[9] LuaJIT. src/lj_record.c: table IR recording (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[10] LuaJIT. src/lj_ffrecord.c: table fast functions (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)

[11] LuaJIT. src/lj_gc.c: gc_traverse_tab (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)

[12] LuaJIT. src/lj_gc.h: lj_gc_barrierback (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.h)

[13] LuaJIT. src/lj_opt_mem.c: HREFK forwarding (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_mem.c)

[14] LuaJIT. LuaJIT Extensions: table.new & table.clear (2026) [https://luajit.org/extensions.html](https://luajit.org/extensions.html)

[15] OpenResty. luajit2 src/lj_tab.c (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_tab.c)

[16] OpenResty. luajit2 src/lib_table.c (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_table.c)

[17] OpenResty. luajit2 src/lj_ffrecord.c (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c)

[18] OpenResty. luajit2 README: New Lua APIs (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md](https://github.com/openresty/luajit2/blob/v2.1-20261117/README.md)

[19] OpenResty. lua-tablepool lib/tablepool.lua (2023) [https://github.com/openresty/lua-tablepool/blob/master/lib/tablepool.lua](https://github.com/openresty/lua-tablepool/blob/master/lib/tablepool.lua)

[20] OpenResty. lua-tablepool README (2021) [https://github.com/openresty/lua-tablepool/blob/master/README.md](https://github.com/openresty/lua-tablepool/blob/master/README.md)

[21] doujiang24. lua-tablepool: clear metatable fix (2021) [https://github.com/openresty/lua-tablepool/commit/cc0c6822b6f9c86543d6f54d6abc75e3be67259f](https://github.com/openresty/lua-tablepool/commit/cc0c6822b6f9c86543d6f54d6abc75e3be67259f)

[22] Chrono. lua-tablepool: deferred cleartab (2023) [https://github.com/openresty/lua-tablepool/commit/bdcae6fa8f23f7db0d6bc13e1238652d939c2e4b](https://github.com/openresty/lua-tablepool/commit/bdcae6fa8f23f7db0d6bc13e1238652d939c2e4b)

[23] LuaJIT. Issue #494: Infinite loop on table lookup (2019) [https://github.com/LuaJIT/LuaJIT/issues/494](https://github.com/LuaJIT/LuaJIT/issues/494)

[24] Mike Pall. Commit 046129dbdd: Fix rechaining of pseudo-resurrected string keys (2018) [https://github.com/LuaJIT/LuaJIT/commit/046129dbdda5261c1b17469a2895a113d14c070a](https://github.com/LuaJIT/LuaJIT/commit/046129dbdda5261c1b17469a2895a113d14c070a)

[25] Mike Pall. Commit de48d00094: Fix hash table chaining (again) (2019) [https://github.com/LuaJIT/LuaJIT/commit/de48d000941f58a8d4d816e9d227de8a4f3c9de6](https://github.com/LuaJIT/LuaJIT/commit/de48d000941f58a8d4d816e9d227de8a4f3c9de6)

[26] Mike Pall. Commit 538a82133a: nil value markers in template tables (2025) [https://github.com/LuaJIT/LuaJIT/commit/538a82133ad6fddfd0ca64de167c4aca3bc1a2da](https://github.com/LuaJIT/LuaJIT/commit/538a82133ad6fddfd0ca64de167c4aca3bc1a2da)

[27] lijunlong. luajit2 commit ba1626825f: table.clone bugfix (2025) [https://github.com/openresty/luajit2/commit/ba1626825f981b58065f96010739c62209b54c42](https://github.com/openresty/luajit2/commit/ba1626825f981b58065f96010739c62209b54c42)

[28] fffonion. lua-resty-lock Issue #31: memory leak under high GC pressure (2022) [https://github.com/openresty/lua-resty-lock/issues/31](https://github.com/openresty/lua-resty-lock/issues/31)

[29] XmiliaH. LuaJIT Issue #792: Problem of HREFK with table.clear (2022) [https://github.com/LuaJIT/LuaJIT/issues/792](https://github.com/LuaJIT/LuaJIT/issues/792)

[30] Mike Pall. Commit d5a237eae0: Fix HREFK forwarding vs. table.clear() (2022) [https://github.com/LuaJIT/LuaJIT/commit/d5a237eae03d2ad346f82390836371a952e9a286](https://github.com/LuaJIT/LuaJIT/commit/d5a237eae03d2ad346f82390836371a952e9a286)

---

上一篇：[LJT-02｜值表示、容器与内存布局｜GCstr 字符串驻留、哈希抗碰撞（SipHash）与 string.buffer 零拷贝](./02-gcstr-interning-hash-buffer.md) · [目录](./README.md) · 下一篇：[LJT-04｜值表示、容器与内存布局｜Proto、闭包 Upvalue 逃逸、Metatable 缓存与协程栈帧](./04-closures-upvalues-metatables-coroutines.md)
