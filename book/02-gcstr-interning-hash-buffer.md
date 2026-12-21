# LJT-02｜值表示、容器与内存布局｜GCstr 字符串驻留、哈希抗碰撞（SipHash）与 string.buffer 零拷贝

> LuaJIT 字符串子系统建立在一条贯穿虚拟机全局性能模型的取舍之上：每一个 Lua 字符串在诞生瞬间都被纳入全局哈希表 `g->str.tab` 驻留去重，从而将运行期判等压成单条指针比较指令；代价是不可信长串与循环拼接会直接冲击驻留表、哈希链与三色 GC。官方 LuaJIT 2.1（基线提交 `b82d612fe6`）并未采用外界常误传的 SipHash，而是通过「OS 熵源 64 位种子 + 常数时间 `hash_sparse` + 碰撞链超 32 自动升档 `hash_dense` + 随机重播种 `StrID`」四层联动抵御 HashDoS，并以 `string.buffer`（`SBufExt`）将可变字节流、FFI 零拷贝 I/O 与二进制序列化移出驻留热路径。

## 导读 · 先给结论

在动态语言虚拟机里，字符串同时承担两类迥异负载：一类是低基数、高频判等的标识符（表字段名、模块符号、HTTP Header 键），另一类是高吞吐、阅后即焚的字节流（请求体、日志行、序列化帧）。全局驻留把前者优化到极限，却把创建成本和抗碰撞压力全部集中到 `lj_str_new` 单一入口。

精读官方 LuaJIT 2.1（commit `b82d612fe6`）与 OpenResty `luajit2`（tag `v2.1-20261117`）源码，可以锁定四条核心结论：

- **紧凑对齐的物理布局**：在 GC64 模式下，`GCstr` 头部恰好占 24 B（零结构体填充），载荷紧随其后并按 `((len + 4) & ~3)` 向上取 4 B 倍数，分配时预先清零末尾 4 B 对齐字。该布局同时满足 C 风格 `\0` 终结约定与 `lj_str_cmp` 每次读 4 B 越界至 `len + 3` 的内存安全。
- **源码事实纠偏（非 SipHash 路线）**：尽管行业讨论 HashDoS 时常以 SipHash 作为参照坐标，官方 LuaJIT 2.1 源码中并不存在 SipHash。Mike Pall 在 `LuaJIT#168` 明确界定密码学哈希为核心数据结构的非目标，并于 2020 年提交 `ff34b48ddd` 落地双层密钥化 ARX：常态走常数时间 `hash_sparse`，仅在单桶碰撞链超过 `LJ_STR_MAXCOLL`（32）时借桶头指针 bit 0 标记按需升档至线性 `hash_dense`，同时让 `GCtab` 查表改用独立随机化的 `StrID`（`s->sid`），彻底隔离驻留表与表键碰撞。
- **OpenResty 分支的历史教训**：`openresty/luajit2` 曾以 Intel SSE4.2 硬件 CRC32 指令替换上游哈希，先后在 2019 年暴露长串步长漏扫（`openresty/luajit2#60`）与 2024 年暴露 HashDoS 漏洞（CVE-2024-39702），最终经提交 `dc397b66e6` 在初始化函数中以 `if (0)` 彻底禁用该优化，回归上游双层 ARX。
- **用 `string.buffer` 解耦可变字节流**：循环 `..` 拼接 1,000 段 64 B 数据会制造 999 个中间死串、累计分配 30.57 MiB 堆内存与写入 61.10 MiB 字节。LuaJIT 2.1 的 `string.buffer` 基于 72 B `SBufExt` 提供可变 FIFO、写时复制（COW）、FFI `reserve`/`commit`/`ref`/`skip` 零拷贝 I/O、自定义字典序列化与全线 JIT 录制，使热路径得以绕开中间 `GCstr` 驻留。

![LuaJIT 字符串演进：双层抗碰撞与零拷贝缓冲](assets/02-gcstr-interning-hash-buffer/fig-01.svg)

| 章节 | 核心主题 | 关键源码与产物 |
|---|---|---|
| 第 1 章 | `GCstr` 24 B 头布局、4 B 对齐清零、全局驻留表与增量 GC 清扫/复活 | `lj_obj.h`、`lj_str.h`、`lj_str.c`、`lj_gc.c`、`fig-02`/`fig-03` |
| 第 2 章 | 抗 HashDoS 源码真相：`hash_sparse` / `hash_dense`、PRNG、`StrID` 与 SipHash/CRC32 对照 | `lj_str.c`、`lj_prng.c`、`lj_arch.h`、`lj_tab.h`、`lj_str_hash.c`、`fig-04`/`fig-05` |
| 第 3 章 | `..` 循环拼接 $`O(N^2)`$ 驻留风暴、JIT `IRBUFHDR_APPEND` 边界与 `SBuf`/`SBufExt` 指针机 | `lj_meta.c`、`lj_record.c`、`lj_opt_fold.c`、`lj_buf.h`/`c`、`fig-06`/`fig-07` |
| 第 4 章 | `string.buffer` 实战：FFI 零拷贝读写、`lj_serialize` 字典编码与全线 JIT 录制 | `lib_buffer.c`、`lj_serialize.c`、`lj_ffrecord.c`、`fig-08` |
| 第 5 章 | 3 起公开事故（CVE-2024-39702、`luajit2#60`、`LuaJIT#872`）+ 1 起 16 Worker 网关算例 | OpenResty/LuaJIT 一手通告与 Issue、`calc/02.py`、`fig-09` |
| 第 6 章 | 12 条面向生产网关与 LuaJIT 服务的排障与治理 Runbook 检查清单 | 版本基线、安全标志、复用规范、采样定位与监控口径 |

---

## 1. GCstr 内存布局与全局驻留表：为什么 LuaJIT 字符串比较只要一条指针相等指令

紧接前一篇拆解过的 64 位 `TValue` NaN 装箱结构，一个类型为 `LJ_TSTR` 的 `TValue` 既不内联字符内容也不携带长度，其低 47 位（GC64 模式下）仅存放指向堆上 `GCstr` 结构体的指针 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。搞清 `GCstr` 每个字节的用途及全局驻留表的增删改查，是看懂后续哈希防御与缓冲优化的前提。

### 1.1 GCstr 24 字节头部（GC64）与 4 字节对齐尾字清零

打开 `src/lj_obj.h` 第 302–318 行，`GCstr` 头部在内存里没有任何填充空洞 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* src/lj_obj.h:302-317 */
typedef uint32_t StrHash;	/* String hash value. */
typedef uint32_t StrID;		/* String ID. */

typedef struct GCstr {
  GCHeader;           /* GCRef nextgc; uint8_t marked; uint8_t gct; */
  uint8_t reserved;   /* Used by lexer for fast lookup of reserved words. */
  uint8_t hashalg;    /* Hash algorithm (0=sparse, 1=dense). */
  StrID sid;          /* Interned string ID (used by GCtab hashstr). */
  StrHash hash;       /* Hash of string (used by str.tab interning). */
  MSize len;          /* Size of string in bytes. */
} GCstr;
#define strdata(s)    ((const char *)((s)+1))
```

在默认启用的 `LJ_GC64 = 1` 模式下，`GCRef` 为 8 B 真实指针，整个 `GCstr` 头部恰好占 24 B（在早期 `!LJ_GC64` 模式下 `GCRef` 为 4 B，头部占 20 B）。各字段偏移与职责如下：

- **偏移 0..7（`nextgc`，8 B）**：链表指针。`GCstr` 不挂在普通 GC 对象的 `g->gc.root` 链上，而是直接复用 `nextgc` 挂入全局哈希表 `g->str.tab[bucket]` 的单向碰撞链，哈希查找与 GC 清扫共用同一根指针。
- **偏移 8..9（`marked`、`gct`，各 1 B）**：三色标记位与对象类型标签 `~LJ_TSTR`。字符串不引用任何其他 GC 对象，标记阶段无需入灰队列，清零白位即可直接置黑。
- **偏移 10..11（`reserved`、`hashalg`，各 1 B）**：`reserved` 保存词法保留字编号（启动时为 `function`、`local` 等关键字预驻留并赋值，词法分析直接单字节查表）；`hashalg` 标记该串当前使用主哈希（0）还是二级密哈希（1）。
- **偏移 12..15（`sid`，4 B）**：独立随机化的 `StrID`。`GCtab` 散列字符串键时读取 `s->sid` 而非 `s->hash`，将表键散列与驻留表散列彻底解耦。
- **偏移 16..19（`hash`，4 B）**：驻留表 32 位哈希值，碰撞链遍历时先用整数相等快速过滤，未命中即跳过 `memcmp`。
- **偏移 20..23（`len`，4 B）**：无符号 32 位字节长度，支持二进制透明内嵌 `\0`，上限锁定为 `LJ_MAX_STR = LJ_MAX_MEM32 = 0x7fffff00`（2,147,483,392 B，略低于 2 GiB） [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)。

字符载荷紧贴头部位于 `(const char *)(s + 1)`，一次 64 B 缓存行加载即可同时把头部元数据与前 40 B 短字符串带进 L1 缓存。总分配字节由 `src/lj_str.h:29` 的宏决定 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.h)：

```c
/* src/lj_str.h:29 & src/lj_str.c:300-301 */
#define lj_str_size(len)  (sizeof(GCstr) + (((len)+4) & ~(MSize)3))
*(uint32_t *)(strdatawr(s)+(len & ~(MSize)3)) = 0;  /* 清零尾字兼保 \0 终结 */
memcpy(strdatawr(s), str, len);
```

公式写作 `((len) + 4) & ~3` 具有明确的微架构意图：当 `len = 3` 时载荷区占 4 B、末尾留 1 B 零字节；当 `len = 4` 时 `(4 + 4) & ~3 = 8`，额外留出整整 4 B 零填充。配合 `src/lj_str.c:19-39` 的有序比较函数 `lj_str_cmp` 即可看清全貌 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c)：

```c
/* src/lj_str.c:19-39 */
int32_t LJ_FASTCALL lj_str_cmp(GCstr *a, GCstr *b)
{
  MSize i, n = a->len > b->len ? b->len : a->len;
  for (i = 0; i < n; i += 4) {
    /* Note: innocuous access up to end of string + 3. */
    uint32_t va = *(const uint32_t *)(strdata(a)+i);
    uint32_t vb = *(const uint32_t *)(strdata(b)+i);
    if (va != vb) {
#if LJ_LE
      va = lj_bswap(va); vb = lj_bswap(vb);
#endif
      i -= n;
      if ((int32_t)i >= -3) {
        va >>= 32+(i<<3); vb >>= 32+(i<<3);
        if (va == vb) break;
      }
      return va < vb ? -1 : 1;
    }
  }
  return (int32_t)(a->len - b->len);
}
```

`lj_str_alloc` 在 `memcpy` 前先将偏移 `len & ~3` 处的 4 B 对齐字清零，一举完成两件事：一是确保 `strdata(s)[len] == '\0'` 满足 C API `lua_tolstring` 约定；二是允许 `lj_str_cmp` 每次直接以 `uint32_t` 读取 4 B（在小端机上用 `bswap` 转大端序后做无符号整数比较），即使末轮读到 `len + 3` 也完全落在已分配且清零的对象内存内，不会触发越界访问或读入未初始化垃圾（OpenResty `luajit2` 在 `LUAJIT_USE_VALGRIND` 宏下额外提供了逐字节循环以消除 Valgrind 告警）。

![GCstr 头部占 24 B 且按 4 B 对齐清零](assets/02-gcstr-interning-hash-buffer/fig-02.svg)

按 `calc/02.py` 精确复算不同长度字符串在 GC64（24 B 头）与非 GC64（20 B 头）下的堆字节占用：

| 字符串长度 `len` | 载荷对齐区 `((len+4)&~3)` | 尾部零字节数 | GC64 总占用（24 B 头） | GC64 相对载荷倍率 | 非 GC64 总占用（20 B 头） |
|---:|---:|---:|---:|---:|---:|
| 1 B | 4 B | 3 B | 28 B | 28.00 倍 | 24 B |
| 3 B | 4 B | 1 B | 28 B | 9.33 倍 | 24 B |
| 4 B | 8 B | 4 B | 32 B | 8.00 倍 | 28 B |
| 7 B | 8 B | 1 B | 32 B | 4.57 倍 | 28 B |
| 8 B | 12 B | 4 B | 36 B | 4.50 倍 | 32 B |
| 12 B | 16 B | 4 B | 40 B | 3.33 倍 | 36 B |
| 16 B | 20 B | 4 B | 44 B | 2.75 倍 | 40 B |
| 32 B | 36 B | 4 B | 60 B | 1.88 倍 | 56 B |
| 64 B | 68 B | 4 B | 92 B | 1.44 倍 | 88 B |
| 128 B | 132 B | 4 B | 156 B | 1.22 倍 | 152 B |
| 527 B | 528 B | 1 B | 552 B | 1.05 倍 | 548 B |
| 1,024 B | 1,028 B | 4 B | 1,052 B | 1.03 倍 | 1,048 B |

可见极短字符串的头部开销比例很高：单字节串总占 28 B（载荷的 28.00 倍），4 B 短串占 32 B（8.00 倍）；仅长度 0 的空字符串 `""` 享受零堆分配特例——`global_State` 静态内嵌了 `GCstr strempty` 与紧随其后的 `uint8_t stremptyz`（`src/lj_obj.h:639-640`），`lj_str_new` 遇到空串直接返回 `&g->strempty`。

### 1.2 全局驻留表 StrInternState 与 O(1) 指针相等判等

全部非空字符串由 `global_State.str`（`StrInternState`，GC64 下占 32 B）统一管理 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)：

```c
/* src/lj_obj.h:622-632 */
typedef struct StrInternState {
  GCRef *tab;           /* String hash table anchors. */
  MSize mask;           /* String hash mask (buckets - 1). */
  MSize num;            /* Number of strings in hash table. */
  StrID id;             /* Next string ID. */
  uint8_t idreseed;     /* String ID reseed counter. */
  uint8_t second;       /* Secondary hashing active flag. */
  uint8_t unused1, unused2;
  LJ_ALIGN(8) uint64_t seed;  /* Per-VM random 64-bit seed. */
} StrInternState;
```

无论是代码字面量、`lua_pushlstring`、cosocket `receive` 返回的报文，还是 `string.sub` 切出的子串，全部汇聚到唯一入口 `lj_str_new(lua_State *L, const char *str, size_t lenx)` [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c)：

1. **长度守卫与空串短路**：用无符号下溢判断 `if (lenx - 1 < LJ_MAX_STR - 1)` 将 `lenx == 0`（返回 `&g->strempty`）与 `lenx >= LJ_MAX_STR`（抛 `LJ_ERR_STROV`）踢出热路径。
2. **定位哈希桶**：计算 `hash_sparse(g->str.seed, str, len)` 并索引 `g->str.tab[hash & g->str.mask]`；若桶头指针最低位 bit 0 为 1，则切入二级密哈希重定位（见后文双层哈希机制）。
3. **链表查重与复活**：沿 `gcnext(o)` 遍历，先比对 `sx->hash == hash && sx->len == len`，再调 `memcmp`。命中即返回已有 `GCstr *`（若恰好处于待清扫旧白态则就地 `flipwhite(o)` 复活）。
4. **未命中分配与 100% 负载扩容**：进入 `lj_str_alloc` 分配 `lj_str_size(len)` 字节并头插入桶；当 `g->str.num++ > g->str.mask`（负载因子突破 100%）时调用 `lj_str_resize(L, (g->str.mask << 1) + 1)` 将桶数翻倍。

桶数组初始下限为 `LJ_MIN_STRTAB = 256`，宏上限为 `LJ_MAX_STRTAB = 1 << 26`（67,108,864）；因 `src/lj_str.c:136` 使用 `newmask >= LJ_MAX_STRTAB - 1` 守卫，实际可扩容到的最大桶数为 $`2^{25}`$（33,554,432 桶） [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c) [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)。按 `calc/02.py` 复算仅桶数组本身在不同驻留规模下的内存开销：

| 驻留桶数 `mask + 1` | GC64 桶数组占用（8 B/桶） | 非 GC64 桶数组占用（4 B/桶） | GC 缩容触发阈值（`num <= mask >> 2`） |
|---:|---:|---:|---:|
| 256（初始下限） | 2.0 KiB | 1.0 KiB | 不再缩容（`mask <= 511`） |
| 65,536（64 K） | 512.0 KiB（0.50 MiB） | 256.0 KiB（0.25 MiB） | 16,383 串 |
| 1,048,576（1 M） | 8,192.0 KiB（8.00 MiB） | 4,096.0 KiB（4.00 MiB） | 262,143 串 |
| 33,554,432（实测扩容上限 $`2^{25}`$） | 262,144.0 KiB（256.00 MiB） | 131,072.0 KiB（128.00 MiB） | 8,388,607 串 |

全局唯一性让两类核心操作极快：同一虚拟机内不存在内容相同却地址不同的两份 `GCstr`，因此 `s1 == s2` 在解释器与 JIT 机器码中恒为单条 64 位寄存器比较（$`O(1)`$）；`GCtab` 查找字符串键时直接读 `key->sid & t->hmask` 并比对指针地址，完全免除字节扫描。硬币的另一面则是把比较成本前置为创建成本——任何只读一次的长响应体或临时拼串进入 Lua 字符串域，都会为驻留表和 GC 买单。

### 1.3 字符串在增量 GC 中的生命周期：GCSsweepstring、复活与弱表特例

由于 `GCstr` 挂在 `g->str.tab` 而非 `g->gc.root`，LuaJIT 增量三色 GC 为字符串单辟了 `GCSsweepstring` 状态（`src/lj_gc.c:677-688`） [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)。在 `GCSatomic` 翻转 `currentwhite` 后，未达标字符串全部成为旧白（dead white）；此后每次增量步进清扫单个哈希桶 `gc_sweepstr(g, &g->str.tab[g->gc.sweepstr++])`：

```c
/* src/lj_gc.c:431-454 (精简核心逻辑) */
static void gc_sweepstr(global_State *g, GCRef *chain)
{
  int ow = otherwhite(g);
  uintptr_t u = gcrefu(*chain);
  GCRef q, *p = &q;
  GCobj *o;
  setgcrefp(q, (u & ~(uintptr_t)1));
  while ((o = gcref(*p)) != NULL) {
    if (((o->gch.marked ^ LJ_GC_WHITES) & ow)) {
      makewhite(g, o);       /* 存活：翻回当前白 */
      p = &o->gch.nextgc;
    } else {
      setgcrefr(*p, o->gch.nextgc);
      lj_str_free(g, gco2str(o));  /* 死亡：脱链释放 */
    }
  }
  setgcrefp(*chain, (gcrefu(q) | (u & 1)));  /* 保留 bit 0 二级哈希标记 */
}
```

这里有三个直接影响线上内存与稳定性的细节 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c) [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)：

1. **清扫窗口期旧白复活**：`sweepstr` 尚未扫到的桶里可能残留已不可达的旧白串。若业务恰好新建同内容字符串命中该节点，`lj_str_new` 立即执行 `if (isdead(g, o)) flipwhite(o)` 原地复活，确保全局唯一性不被增量清扫打破。
2. **弱表永不弱清除字符串**：`src/lj_gc.c:457-463` 的 `gc_mayclear` 对 `tvisstr(o)` 直接调用 `gc_mark_str(strV(o))` 并返回 0——Lua 将字符串按值语义对待，绝不从 `__mode = "k"` / `"v"` / `"kv"` 弱表中自动清理字符串。把高基数动态字符串塞进弱表当缓存，实质上等价于无界强引用内存泄漏。
3. **25%–100% 滞回缩容与清扫期禁扩容**：全量清扫完进入 `GCSsweep` 尾部时，仅当 `g->str.num <= (g->str.mask >> 2) && g->str.mask > 511`（负载低于 25% 且桶数大于 512）才把桶数组减半；而在 `GCSsweepstring` 期间 `lj_str_resize` 直接返回拒绝换表，防止清扫游标 `sweepstr` 错乱。

![驻留表条目经复活、清扫与缩容维持全局唯一性](assets/02-gcstr-interning-hash-buffer/fig-03.svg)

---

## 2. 哈希抗碰撞演进：源码真相——为什么 LuaJIT 2.1 没有用 SipHash，而选择双层 ARX 与随机 StrID

社区里常流传「LuaJIT 2.1 用 SipHash-1-3 或 SipHash-2-4 防御 HashDoS」的说法，这其实是把 CPython（PEP 456）和 Rust `HashMap` 的演进路线张冠李戴到了 LuaJIT 身上 [[30]](https://peps.python.org/pep-0456/)。核对官方 `LuaJIT/src/lj_str.c`（commit `b82d612fe6`），源码中并不存在 SipHash 的 4×64 位状态机与 SipRound 轮函数。弄清 Mike Pall 拒绝 SipHash 的理由，以及 LuaJIT 2.1 真正落地的双层抗碰撞架构，才能准确评估网关安全边界。

### 2.1 从 28C3 HashDoS、PEP 456（SipHash）到 LuaJIT#168 的设计分叉

2011 年底 28C3 与 `oCERT-2011-003` 披露 HashDoS 后，2012 年的实测证实 Lua 5.1、5.2.0 与 LuaJIT 2.0.0-beta9 均存在同类脆弱性：LuaJIT 2.0 的无种子稀疏哈希仅采样常数个位置，长度 15–17 B 以上的字符串只需变动未采样字节即可离线制造数百万同哈希碰撞键。主流运行时随后分叉为两条路线：

- **密码学 PRF 路线（CPython PEP 456 / Rust）**：以 128 位随机密钥驱动 SipHash-2-4（后演进至 SipHash-1-3）逐 8 B 压缩完整输入 [[30]](https://peps.python.org/pep-0456/)。理论抗碰撞强度高，但哈希耗时恒为 $`O(\text{len})`$，且在短串与无 SIMD 的 32 位平台上带来固定轮次成本。
- **LuaJIT 自适应双层 ARX 路线**：2016 年 5 月，社区在 `LuaJIT#168` 与 Sokolov Yura（`funny-falcon`）提交的 PR `#174`（`Smart string hashing`）中辩论是否引入 SipHash [[18]](https://github.com/LuaJIT/LuaJIT/issues/168) [[19]](https://github.com/LuaJIT/LuaJIT/pull/174)。Mike Pall 在 `#168` 明确表态：密码学安全哈希是 LuaJIT 核心数据结构的非目标——把驻留表默认从常数时间稀疏哈希切为线性强哈希会明显拖慢常态负载，而弱化版密码学哈希仍可被绕过。四年后的 2020 年 6 月 23 日，Mike Pall 吸收 `#174` 的自适应切换思想，合入提交 `ff34b48ddd`（`Redesign and harden string interning. Up to 40% faster on hash-intensive benchmarks.`），重写了整个驻留表与散列体系 [[20]](https://github.com/LuaJIT/LuaJIT/commit/ff34b48ddd)。

### 2.2 源码精读：hash_sparse、hash_dense 与 LJ_STR_MAXCOLL = 32 的单桶切档

`src/lj_str.c` 第 76–122 行定义了两个同属 ARX（Add-Rotate-XOR）家族的密钥化哈希函数，旋转常数全部取自 Bob Jenkins `lookup3` [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c)：

```c
/* src/lj_str.c:76-122 */
static StrHash hash_sparse(uint64_t seed, const char *str, MSize len)
{
  StrHash a, b, h = len ^ (StrHash)seed;
  if (len >= 4) {  /* 采样头、尾、中点、四分位 4 处 32 位字 */
    a = lj_getu32(str);
    h ^= lj_getu32(str+len-4);
    b = lj_getu32(str+(len>>1)-2);
    h ^= b; h -= lj_rol(b, 14);
    b += lj_getu32(str+(len>>2)-1);
  } else {
    a = *(const uint8_t *)str;
    h ^= *(const uint8_t *)(str+len-1);
    b = *(const uint8_t *)(str+(len>>1));
    h ^= b; h -= lj_rol(b, 14);
  }
  a ^= h; a -= lj_rol(h, 11);
  b ^= a; b -= lj_rol(a, 25);
  h ^= b; h -= lj_rol(b, 16);
  return h;
}

#if LUAJIT_SECURITY_STRHASH
static LJ_NOINLINE StrHash hash_dense(uint64_t seed, StrHash h,
                                      const char *str, MSize len)
{
  StrHash b = lj_bswap(lj_rol(h ^ (StrHash)(seed >> 32), 4));
  if (len > 12) {
    StrHash a = (StrHash)seed;
    const char *pe = str+len-12, *p = pe, *q = str;
    do {
      a += lj_getu32(p); b += lj_getu32(p+4); h += lj_getu32(p+8);
      p = q; q += 12;
      h ^= b; h -= lj_rol(b, 14);
      a ^= h; a -= lj_rol(h, 11);
      b ^= a; b -= lj_rol(a, 25);
    } while (p < pe);
    h ^= b; h -= lj_rol(b, 16);
    a ^= h; a -= lj_rol(h, 4);
    b ^= a; b -= lj_rol(a, 14);
  }
  return b;
}
#endif
```

这套双层机制由四步状态转换严密咬合 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c)：

1. **常态 $`O(1)`$ 快路径 `hash_sparse`**：用 64 位随机种子低 32 位与 `len` 异或起手；当 `len >= 4` 时仅采样首、尾、中点、四分位 4 处非对齐 `uint32_t`（至多 16 B）。长度不超过 16 B 的常见标识符几乎全字节覆盖，而 1 MiB 长报文依然只需固定十几条指令。
2. **按需 $`O(\text{len})`$ 密哈希 `hash_dense`**：以 `LJ_NOINLINE` 隔离在冷路径中，先混入种子高 32 位与稀疏结果 `h`，对 `len > 12` 的串从尾部 12 B 起步、按 12 B 步长线性扫描完整载荷，将每一字节都折叠进 `(a, b, h)` 三个 32 位状态字。
3. **碰撞超 32 链与桶头 bit 0 标记**：`lj_str_new` 遍历单桶时每过一节点 `coll++`（同 `hash` 且同 `len` 但内容不匹配再额外 `coll++` 双倍记罚）。一旦 `coll > LJ_STR_MAXCOLL`（32），即刻进入 `lj_str_rehash_chain`：利用 `GCstr` 至少 4 B/8 B 对齐、桶头指针最低位恒为 0 的事实，往原桶写入 `(void *)((uintptr_t)1)` 并置 `g->str.second = 1`，将该链全部存活串改用 `hash_dense` 重算并置 `s->hashalg = 1` 重新挂桶。此后仅命中 bit 0 为 1 的桶才会执行二次哈希，其余低碰撞桶零额外开销。
4. **并发清扫与扩容自动回退**：若触发 `lj_str_rehash_chain` 时 GC 正处于 `GCSsweepstring`，函数会在重链循环内同步释放死串、翻白活串，维持 GC 颜色不变式；而当后续触发 `lj_str_resize` 且 `g->str.second` 为真时，会先统计新桶主链长——主链长回落至不超过 32 的桶自动清除 bit 0 并将串还原回 `hashalg = 0`，避免一次短暂碰撞永久拖累后续吞吐。

![单桶碰撞超 32 链触发位 0 标记切至密哈希](assets/02-gcstr-interning-hash-buffer/fig-04.svg)

### 2.3 安全拼图后半块：Tausworthe-223 PRNG、系统熵源与 StrID 表键解耦

单靠驻留表双层哈希还不够：若 `GCtab` 直接拿 `s->hash` 索引槽位，攻击者仍可能借 `pairs()` 遍历顺序推测哈希值或发动表级碰撞。`src/lj_arch.h:748-776` 默认将四项 VM 安全开关全部设为 1，形成从 OS 熵源到表槽位的完整防御链 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)：

- **`LUAJIT_SECURITY_PRNG = 1`**：`src/lj_prng.c` 的 `lj_prng_seed_secure` 启动时向操作系统索取 256 位真随机熵——Linux 优先调用 `syscall(SYS_getrandom, ...)`，macOS/BSD 走 `getentropy()`，Windows 走 `BCryptGenRandom` / `RtlGenRandom`，POSIX 兜底读 `/dev/urandom`（若容器/chroot 既无 syscall 又缺 `/dev/urandom` 则建 VM 失败）——用于播种周期为 $`2^{223}`$ 的 Tausworthe-223 组合 LFSR 伪随机数生成器 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_prng.c)。
- **`LUAJIT_SECURITY_STRHASH = 1`**：开启 `hash_sparse` + `hash_dense` 双层机制（设为 0 则退化为纯稀疏哈希）。
- **`LUAJIT_SECURITY_STRID = 1`**：控制 `GCstr.sid` 生成频率——`0` 为纯线性自增；`1`（默认，`STRID_RESEED_INTERVAL = 8`）每新建随机个（小于 255 个）字符串就从 TW223 PRNG 重新播种 `g->str.id` 与倒计时；`2` 缩短至小于 15 个；`3` 为每个字符串单独抽取随机 32 位 `sid`。
- **`LUAJIT_SECURITY_MCODE = 1`**：启用 JIT 机器码页 `RW^X` 写执行互斥。

`src/lj_tab.h:42` 一行宏点破了 `StrID` 的威力 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.h)：

```c
/* src/lj_tab.h:42 */
#define hashstr(t, s)		hashmask(t, (s)->sid)
```

`GCtab` 查字符串键完全不碰 `s->hash`，直接取 `s->sid & t->hmask`。即使攻击者在驻留表侧制造了局部碰撞或试图反推 `pairs(t)` 顺序，拿到的也只是与字符内容无关的随机 `sid`，既不能反推 `g->str.seed` 也无法把碰撞传导到业务表。这同时解释了为何 LuaJIT 2.1 下 `pairs()` 遍历顺序跨进程变化（OpenResty `luajit2` 在 `src/lj_str.c` 提供了仅供单测构建的 `LUAJIT_TEST_FIXED_ORDER` 宏，把 `s->sid = hash` 固定住，源码注释明确告诫不可用于生产）。

### 2.4 五条哈希路线横向对照与定量碰撞放大测算

借助 `calc/02.py` 对 `LJ_STR_MAXCOLL = 32` 与碰撞放大效应做精确复算：

- **常态误触概率近乎为零**：在 100% 负载因子（$`\lambda = 1.0`$）的均匀散列假设下，单桶链长服从 $`\text{Poisson}(1)`$ 分布，链长超过 32 的尾概率仅为：
  $$P(X > 32) = \sum_{k=33}^{\infty} \frac{e^{-1}}{k!} \approx 4.365 \times 10^{-38}$$
  常规业务在整个进程生命周期内几乎不会误触发 `hash_dense`。
- **无密哈希时的最坏碰撞放大**：若 $`N`$ 个恶意构造串撞入同一桶，累计链节点比对次数为 $`N(N - 1)/2`$。当 $`N = 2,000`$ 时需 1,999,000 次比对（放大 999.5 倍；按 527 B 前缀相同报文算，最坏触发 1,053,473,000 B 即约 0.98 GiB 的 `memcmp` 扫描）；当 $`N = 10,000`$ 时飙升至 49,995,000 次比对（放大 4,999.5 倍）。
- **启用 `hash_dense` 后的收敛上界**：同一碰撞桶累计最多 $`32 \times 33 / 2 = 528`$ 次链比对后，第 33 个碰撞串即刻触发 `lj_str_rehash_chain` 打散整条链，截断二次方恶化。

![双层 ARX、SipHash 与 CRC32 路线对照](assets/02-gcstr-interning-hash-buffer/fig-05.svg)

OpenResty `luajit2` 曾试图在 `src/lj_str_hash.c` 用 Intel SSE4.2 `_mm_crc32_u64` 硬件指令替代上游哈希，并对 `>= 128 B` 长串借助 `getpid()`/`time(NULL)` 生成的 `random_pos[32][2]` 做分块采样 [[25]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c)。然而该分支先后因 `hash_128_above` 步长漏扫（`openresty/luajit2#60`）与 CRC32 弱抗碰撞性（CVE-2024-39702）爆雷，最终在 2024 年 6 月经提交 `dc397b66e6` 直接以 `if (0)` 禁用，全线回退至上游双层 ARX [[26]](https://github.com/openresty/luajit2/commit/dc397b66e6)。

---

## 3. 字符串拼接的 $`O(N^2)`$ 驻留风暴与 SBuf / SBufExt 内核机制

堵住哈希碰撞后，线上字符串性能的第二大痛点来自高频动态拼装。看清 `..` 操作符在解释器与 Trace JIT 中的真实行为边界，再对比 `SBufExt` 指针机，就能彻底理解为何热循环拼串会拖垮延迟与吞吐。

### 3.1 `..` 操作符背后发生了什么：lj_meta_cat、tmpbuf 与 JIT IRBUFHDR_APPEND 边界

单行多段拼接 `a .. b .. c .. d` 编译为单条 `BC_CAT` 指令，解释器进入 `src/lj_meta.c:313` 的 `lj_meta_cat`：先扫描连续操作数累加总长度 `tlen`，重置全局临时缓冲 `&G(L)->tmpbuf` 并一次 `lj_buf_more`，顺序拷完后再调用一次 `lj_str_new` 驻留最终结果 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.c)。因此单表达式连续 `..` 仅驻留 1 次。

真正酿成 $`O(N^2)`$ 灾难的是跨迭代循环拼接 `for i = 1, N do s = s .. chunks[i] end`。解释器在每轮迭代都要把已累积的 `s` 与新段 `chunks[i]` 拷进 `tmpbuf`，再分配并驻留全新 `GCstr`，上一轮刚造的大串立刻沦为垃圾。

即便进入 Trace JIT，`src/lj_record.c:2134-2139` 会把每次 `BC_CAT` 录制成 `IR_BUFHDR(IRBUFHDR_RESET)` + `IR_BUFPUT` 链 + `IR_BUFSTR` [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)。虽然 `src/lj_opt_fold.c:589-603` 提供了一条专门融合连续拼接的 `bufput_bufstr` 规则，但成立条件极为苛刻 [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)：

```c
/* src/lj_opt_fold.c:594-603 */
if (fleft->o == IR_BUFHDR && fleft->op2 == IRBUFHDR_RESET &&
    fleft->prev == hdr && fleft->op1 == IR(hdr)->op1 &&
    !(irt_isphi(fright->t) && IR(hdr)->prev) &&
    (!LJ_HASBUFFER || J->chain[IR_CALLA] < hdr)) {
  IR(fins->op1)->op2 = IRBUFHDR_APPEND;  /* 仅满足全部条件才就地追加 */
  IR(fins->op1)->op1 = fright->op1;
  return fins->op1;
}
```

只要循环体里的 `s` 作为跨迭代循环 PHI 变量持有、且夹杂任何动用 `tmpbuf` 的操作（如 `string.format`、`tostring`、`table.concat`）或产生 `IR_CALLA` 分配与 Side Exit，上述融合条件就会瞬间失效，JIT 退回每轮完整拷贝旧串加全局驻留的 $`O(N^2)`$ 路径。

### 3.2 SBuf（32 B）与 SBufExt（72 B）指针机：低 3 位状态、1/8 slack 紧缩与 COW

2021 年 Mike Pall 将 VM 内部 32 B `SBuf`（`w, e, b, L`）扩展为 72 B 的 `SBufExt`，并通过 `require("string.buffer")` 向 Lua 与 FFI 开放 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.h) [[17]](https://luajit.org/ext_buffer.html)：

```c
/* src/lj_buf.h:23-45 */
typedef struct SBufExt {
  SBufHeader;              /* char *w, *e, *b; MRef L;  (offset 0..31) */
  union {
    GCRef cowref;          /* Copy-on-write object anchor. */
    MRef bsb;              /* Borrowed string buffer. */
  };                       /* offset 32..39 */
  char *r;                 /* Read pointer. offset 40..47 */
  GCRef dict_str;          /* String dictionary table. offset 48..55 */
  GCRef dict_mt;           /* Metatable dictionary table. offset 56..63 */
  int depth;               /* Remaining recursion depth. offset 64..67 (+4 pad) */
} SBufExt;                 /* GC64 下 sizeof(SBufExt) = 72 B */
#define SBUF_FLAG_EXT     1
#define SBUF_FLAG_COW     2
#define SBUF_FLAG_BORROW  4
```

每个 `buffer.new()` 对象由 `GCudata`（GC64 下 48 B，`udtype = UDTYPE_BUFFER`）加 72 B `SBufExt` 组成，壳体共 120 B。它的四项核心机制构成了零拷贝基石 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.h) [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.c) [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_buffer.c)：

1. **低 3 位状态编码与基线 `b82d612fe6` 修复**：利用 `lua_State *` 8 B 对齐特性，将 `EXT`（1）、`COW`（2）、`BORROW`（4）压入 `sb->L` 低 3 位。本篇基线最新提交 `b82d612fe6`（2026-11-28）专门在 `buffer_method_put` 调用 `__tostring` 元方法后补上 `setsbufXL_(sbx, L)` 重绑动作，防止元方法跨协程切换后 `sbx->L` 悬垂 [[24]](https://github.com/LuaJIT/LuaJIT/commit/b82d612fe6)。
2. **三区间 FIFO 与 1/8 slack 紧缩阈值**：`SBufExt` 划分 `[b, r)` 已消费区（`slack`）、`[r, w)` 有效数据区（`len`）和 `[w, e)` 可写余量（`left`）。读空（`r == w`）时立即归零 `r = w = b`；写入不足时，`lj_buf_more2`（`src/lj_buf.c:60-88`）检查 `sbufxslack(sbx) < (sbufsz(sbx) >> 3)`——只要头部空闲区小于容量的 1/8，就拒绝频繁 `memmove` 紧缩，转而走 `buf_grow` 从 `LJ_MIN_SBUF = 32 B` 起倍增扩容（上限 `LJ_MAX_BUF = 0x7fffff00`），避免满载流式消费退化为二次方搬运 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h) [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.c)。
3. **写时复制（COW）零拷贝挂载**：`buf:set(str)` 或 `buf:set(cdata, len)` 释放原有堆块后，将 `b = r = p`、`w = e = p + len` 直接指向外部内存，置 `SBUF_FLAG_COW` 并以 `sbx->cowref` 加写屏障 `lj_gc_objbarrier` 锚定原对象（`src/lj_gc.c:69-77` 在标记 `UDTYPE_BUFFER` 时主动标活 `cowref`/`dict_str`/`dict_mt`）。只要只读消费就零拷贝；一旦写入，`buf_grow` 才分配新块、拷贝数据并清除 COW 标志。
4. **复用 `reset()` vs 归还 `free()`**：`buf:reset()` 仅回拨指针（COW 态则解绑 `cowref`），保留底层堆块供下次免 `realloc` 复用；仅当偶发超大峰值需要立即归还内存时才调用 `buf:free()`。

![SBufExt 以三指针与低三位标志支撑零拷贝复用](assets/02-gcstr-interning-hash-buffer/fig-06.svg)

### 3.3 定量对照：循环 `..`、单表达式拼接、table.concat 与 string.buffer

设定标准算例：将 $`N = 1,000`$ 段各 $`L = 64\text{ B}`$ 的报文拼装为 64,000 B（62.50 KiB，最终 `GCstr` 占 64,028 B）。以下全部数值由 `calc/02.py` 按源码逻辑复算：

- **循环 `s = s .. chunk`**：经历 1,000 轮驻留（999 个中间死串），`GCstr` 堆分配总额达 32,060,000 B（30.57 MiB，最终载荷的 500.9 倍），`tmpbuf` 加 `GCstr` 累计内存写入 64,064,000 B（61.10 MiB）。
- **`table.concat(t)`**（`lj_buf_puttab`）：仅最终驻留 1 次（64,028 B）；冷态 `tmpbuf` 从 32 B 经 11 次倍增至 65,536 B（额外 `realloc` 拷贝 65,472 B），冷态写入 193,472 B、热态写入 128,000 B，另需维护千元素 Lua 数组表。
- **复用 `string.buffer` + `buf:get()`**：复用 120 B 壳体与预热堆块，末尾一次性物化 1 个 `GCstr`（64,028 B），热态写入 128,000 B（相对循环 `..` 减少 500.5 倍写入），省去中间数组表。
- **复用 `string.buffer` + FFI `buf:ref()` 直发**：下游对接 C/FFI 写入接口时全程不物化 Lua 字符串，驻留次数 0 次、`GCstr` 分配 0 B、总写入仅 64,000 B（相对循环 `..` 减少 1,001.0 倍写入）。

![循环拼接、table.concat 与缓冲复用成本对照](assets/02-gcstr-interning-hash-buffer/fig-07.svg)

---

## 4. string.buffer 高级实战：FFI 零拷贝 I/O、自定义字典序列化与 JIT 录制

`string.buffer` 将原生 C 内存视图、高速对象序列化与全线 JIT 录制整合在同一 72 B `SBufExt` 之上，构成了 LuaJIT 2.1 高吞吐数据面的核心工具集 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_buffer.c) [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c) [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)。

### 4.1 FFI 零拷贝读写协议：reserve/commit、ref/skip 与指针安全边界

通过 `lib_buffer.c:184-238` 提供的四枚 FFI 方法，C 的 `read`/`write` 可直接读写 `SBufExt` 堆块，无需经 `ffi.string` 绕道全局驻留表 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_buffer.c) [[17]](https://luajit.org/ext_buffer.html)：

```lua
local ffi, buffer = require("ffi"), require("string.buffer")
local C, io_buf = ffi.C, buffer.new(65536)

local function pump_fd_zero_copy(in_fd, out_fd)
  io_buf:reset()
  while true do
    local ptr, left = io_buf:reserve(65536)   -- 暴露 sbx->w 与剩余可写字节
    local n = C.read(in_fd, ptr, left)
    if n == 0 then break end
    if n < 0 then error("read failed") end
    io_buf:commit(n)                          -- 仅推进 sbx->w += n
  end
  while true do
    local ptr, len = io_buf:ref()             -- 暴露 sbx->r 与待读字节
    if len == 0 then break end
    local n = C.write(out_fd, ptr, len)
    if n < 0 then error("write failed") end
    io_buf:skip(n)                            -- 推进 sbx->r += n，读空归零
  end
end
```

工程落地时需守住三条底层内存安全边界 [[17]](https://luajit.org/ext_buffer.html)：

1. **缓冲数据无隐式 `\0` 终结**：`buf:ref()` 返回的 `uint8_t *` 末尾不补零字节，C 侧只可按返回的 `len` 界限读写，不可传给 `strlen` 或 `%s` 等零终结接口。
2. **禁止跨写操作缓存裸指针**：任何 `put`/`reserve`/`encode` 触发 `buf_grow` 或 `memmove` 紧缩后，旧 `ptr` 即悬垂失效；每次 `reserve`→`commit` 与 `ref`→`skip` 均保持紧邻配对。
3. **`buf:set(cdata, len)` 的指针算术锚定陷阱**：`buf:set(arr, len)` 会将 `arr` 本身写入 `sbx->cowref` 由 GC 保活；若写成 `buf:set(arr + offset, len)`，指针算术产生的新裸指针对象无法反向保活原数组 `arr`，一旦 `arr` 被回收即酿成悬垂读。安全写法是直接调用 `buf:set(arr, len):skip(offset)`。

### 4.2 内置二进制序列化引擎：lj_serialize.c 的 U124 与双向字典优化

面向多 Worker `ngx.shared.DICT` 共享内存或跨进程传输 Lua 对象时，`src/lj_serialize.c` 提供了编码速率可达约 1 GiB/s 的 8 位二进制序列化器（仅用于 LuaJIT 内部生态，非跨语言公开格式） [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c) [[17]](https://luajit.org/ext_buffer.html)：

- **紧凑标签与 `U124` 变长整数**：`0x00..0x02` 表示 `nil`/`false`/`true`，`0x03..0x05` 表示空指针与 32/64 位 `lightuserdata`，`0x06`/`0x07` 表示 `int32`/`double`（解码端强制用 `if (!tvisnum(o)) setnanV(o)` 拦截非规范 NaN），`0x08..0x0d` 区分空表/哈希/0 基与 1 基数组/混合表，`0x0e`/`0x0f` 分别标记元表字典与字符串字典索引，`0x10..0x12` 原生支持 FFI `int64`/`uint64`/`complex`，`0x20 + len` 编码字符串。`U124` 将小于 224（`0xe0`）的整数压进 1 B（长度小于 192 B 的字符串连标签带长度仅占 1 B），224..8,159 占 2 B，更大数值占 5 B。递归深度由 `LJ_SERIALIZE_DEPTH = 100` 守卫，遇循环引用或超深嵌套即抛 `LJ_ERR_BUFFER_DEPTH`。
- **双向字典免拷贝且免驻留**：传入 `buffer.new({ dict = keys, metatable = mts })` 时，`lj_serialize_dict_prep_str`/`mt` 首次将纯数组原地扩成数组+哈希双向表（之后保持只读）。编码端对哈希键内联查找 `dict_str`（源码注释实测比调用 `lj_tab_getstr` 快 30%），命中后仅写 2 B（`0x0f` + 索引）；解码端读到 `SER_TAG_DICT_STR` 直接从 `dict_str` 数组槽 `copyTV` 复用已有 `GCstr *`，连一次 `lj_str_new` 都不触发。

按 `calc/02.py` 测算一条 8 字段 API 网关路由记录（键：`request_id`、`upstream_addr`、`client_ip`、`http_host`、`status_code`、`latency_ms`、`route_name`、`tenant_id`，含 6 个字符串值与 2 个整数值）：未配字典时 8 个键占 89 B、总长 191 B；启用 `dict` 后键区缩至 16 B（降幅 82.0%）、总长降至 118 B（每条省 73 B，降幅 38.2%），解码端同时省去 8 次键驻留。实践上编码缓冲 `buf_enc` 与解码缓冲 `buf_dec` 需分离维护（可共享同一 `options`），防止 `buf_dec:set(str)` 释放写缓冲堆块；字典演进仅向末尾追加新键，废弃槽位显式置 `false` 以保向后兼容 [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c) [[17]](https://luajit.org/ext_buffer.html)。

![缓冲序列化与 FFI 读写绕开中间 GCstr 驻留](assets/02-gcstr-interning-hash-buffer/fig-08.svg)

### 4.3 全线 JIT 录制与 lj_serialize_peektype 类型特化

核对 `src/lib_buffer.c` 与 `src/lj_ffrecord.c:1242-1484`，除慢路径 `buffer.new`、`buf:free` 及终结器 `__gc` 外，其余全部 16 个方法与函数均带 `LJLIB_REC(.)` 录制器 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_buffer.c) [[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)：

- **`#buf`、`skip`、`commit`、`ref` 零 C 调用**：完全内联为 SSA IR 指针算术，例如 `recff_buffer_method_commit` 仅发射 `IRFL_SBUF_W`/`E` 加载、`IR_ULE` 越界守卫与 `IR_ADD` 回写，在 x86-64/ARM64 上落为数条原生指令。
- **`put`/`putf` 与常量折叠联动**：连续传入多个常量字面量会在录制期经 `lj_opt_fold.c` 合并为单条常量 `IR_KGC` 写入 [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)。
- **`decode` 返回类型特化**：Trace JIT 需要在录制期锁定返回值 `IRType`，为此 `src/lj_serialize.c:511-536` 提供 `lj_serialize_peektype(sbx)` 预读首字节标签并映射为精确 `IRType`（`IRT_TAB`/`IRT_STR`/`IRT_NUM` 等），插入类型守卫后，后续表字段访问可直接留在同一条机器码 Trace 内执行 [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c)。

---

## 5. 典型故障与公开事故：哈希碰撞、步长漏扫与缓冲区 GC 滞后

前面已拆清 `GCstr` 驻留表、双层抗碰撞哈希与 `SBufExt` 缓冲区的源码机理。下面以三起可核验的真实公开事故加一则按源码公式构造的网关容量算例，还原这些底层机制在生产环境中的失效形态。

### 5.1 【公开事故】OpenResty luajit2 SSE4.2 CRC32 哈希 HashDoS 漏洞（CVE-2024-39702，2024）

- **影响范围与披露**：OpenResty 1.19.3.1 至 1.25.3.1（仅限 `openresty/luajit2` 分支 `src/lj_str_hash.c`，官方上游 `LuaJIT/LuaJIT` 不受影响）。编号 CVE-2024-39702 / GHSA-6px8-752j-c2vv，归类 CWE-407，CVSS 3.1 评分 5.9（`AV:N/AC:H/PR:N/UI:N/S:U/C:N/I:N/A:H`），由 Kong Inc. 的 Zhongwei Yao 披露，OpenResty 于 2024 年 7 月 19 日随 1.25.3.2 安全版本公开 [[28]](https://openresty.org/en/ann-1025003002.html) [[29]](https://github.com/advisories/GHSA-6px8-752j-c2vv)。
- **故障机理**：代理 HTTP 请求时，URI、Header、Query 参数等外部字符串均经 `lj_str_new` 进入全局驻留表。`openresty/luajit2` 在 x86-64 SSE4.2 平台启用的硬件 CRC32 字符串哈希缺乏强抗碰撞保证，远端未认证攻击者可发送少量构造请求使大量字符串落入同一碰撞链，把驻留查找从 $`O(1)`$ 拖垮至 $`O(n)`$，耗尽 Worker CPU 造成拒绝服务 [[25]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c) [[29]](https://github.com/advisories/GHSA-6px8-752j-c2vv)。
- **修复与启示**：OpenResty 于 2024 年 6 月 26 日通过提交 `dc397b66e6` 在 `str_hash_init_sse42()` 外层写入 `if (0)` 直接禁用该优化，使 1.25.3.2 / 1.21.4.4 / 1.19.9.2 / 1.27.1.1 全线回退到上游双层 ARX [[26]](https://github.com/openresty/luajit2/commit/dc397b66e6)。未经对抗性测试的微基准哈希替代方案，在面向公网的网关场景下极易演化为高倍率 CPU 放大器。

### 5.2 【公开事故】OpenResty luajit2#60 长报文采样步长缺陷致 CPU 100% 与吞吐暴跌（2019）

- **追踪与现象**：2019 年 6 月 13 日用户 `stone-wind` 在 `openresty/luajit2#60` 报告：使用 cosocket `sock:receive(len)` 接收长度固定为 527 B、仅后半段 36 B 不同的相似报文时，全局驻留表发生密集哈希碰撞，单 Worker CPU 打满至 100%，整条链路吞吐跌至仅 200 msg/s [[27]](https://github.com/openresty/luajit2/issues/60)。
- **源码根因**：定位到 `openresty/luajit2/src/lj_str_hash.c:235-254` 的 `hash_128_above`（原 `lj_str_hash_x64.h`） [[25]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c)：
  ```c
  /* openresty/luajit2/src/lj_str_hash.c:245-254 */
  /* loop over 14 chunks, 2 chunks at a time */
  for (i = 0, chunk_ptr = str; i < (chunk_num / 2 - 1);
       chunk_ptr += chunk_sz, i++) {
    v = *cast_uint64p(chunk_ptr + pos1);
    h1 = lj_crc32_u64(h1, v);
    v = *cast_uint64p(chunk_ptr + chunk_sz + pos2);
    h2 = lj_crc32_u64(h2, v);
  }
  ```
  循环声明每轮跨越 2 个分块、共跑 7 轮，但递增写成了 `chunk_ptr += chunk_sz` 而非 `2 * chunk_sz`，导致采样几乎全部重叠在报文前半段，后半段中段变化的 36 B 成为哈希盲区。结合 `calc/02.py` 估算，仅 2,000 条 527 B 碰撞报文就可引发 1,999,000 次链节点比对与最高 0.98 GiB 的 `memcmp` 扫描——即使面对完全正常的非恶意业务流量，稀疏采样漏扫也能自发引爆 HashDoS 级雪崩。

### 5.3 【公开事故】LuaJIT string.buffer 缺失 GC 步进与 Userdata 估算偏差致 OOM（LuaJIT#872，2022）

- **追踪与现象**：2022 年 7 月 21 日 `capr` 在官方 `LuaJIT/LuaJIT#872` 报告：处理 HTTP/SMTP/DIMSE 二进制流时，循环执行 `buffer.new():reserve(65536)` 会迅速触发进程 OOM，即便每个缓冲区离开循环体即无引用；同等体量的 `ffi.new("char[?]", 65536)` 却能被 GC 正常回收，用户被迫到处手写 `buf:free()` 救急 [[21]](https://github.com/LuaJIT/LuaJIT/issues/872)。
- **双根因与修复**：Mike Pall 于 2022 年 7 月 28 日连发两笔补丁修复（OpenResty 自 `luajit2 v2.1-20220915` 起合入）：一是提交 `9c3df68a1e` 补齐 `lib_buffer.c` 方法缺失的 `lj_gc_check(L)` 步进触发点 [[22]](https://github.com/LuaJIT/LuaJIT/commit/9c3df68a1e)；二是提交 `a7d0265480` 修复 Lua 5.1 沿袭的 userdata 附着托管内存 GC 估算偏差——此前 GC 仅看到 120 B 的 `GCudata` 壳体而低估了背后的 64 KiB 堆数组，致使回收节奏滞后于分配 [[23]](https://github.com/LuaJIT/LuaJIT/commit/a7d0265480)。
- **工程边界**：即使运行在已修复版本上，`buffer.new()` 仍属慢路径分配，应当在模块级或连接级长期复用并调用 `reset()`；且 Mike Pall 在 `#872` 明确指出，该估算修复仅适用于使用 LuaJIT 托管分配器的 `string.buffer`，外部 `malloc`/`mmap` 挂载在 `userdata`/`cdata` 上仍不可被 Lua GC 感知 [[21]](https://github.com/LuaJIT/LuaJIT/issues/872)。

### 5.4 【示意】16 Worker API 网关审计报文拼装：从 204.5 MiB/s 驻留风暴到 9.9 MiB/s 缓冲复用

以下为按机制构造的示意场景，数字为算例（全部由 `calc/02.py` 依据 `GCstr` 与 `SBufExt` 源码公式精确算出，不代表任何真实线上事件）。

设某 16 核边缘 API 网关运行 16 个 OpenResty Worker，单 Worker 处理 4,000 req/s（整机 64,000 req/s）。每请求在 `log_by_lua` 阶段将 40 段各 64 B 的路由与追踪字段拼成一条 2,560 B 审计日志：

1. **反模式（循环 `line = line .. field`）**：单请求驻留 40 次（39 个中间死串），分配 `GCstr` 53,600 B、写入 104,960 B。放大到单 Worker 达 160,000 次驻留/秒、204.5 MiB/s 短命 `GCstr` 分配速率；整机 16 Worker 高达 3.19 GiB/s，迫使 `g->str.tab` 频繁扩容并拉高 `GCSsweepstring` 尾延迟。
2. **改造一（模块级复用 `string.buffer` + 出口 `buf:get()`）**：单请求驻留降至 1 次、分配降至 2,588 B、写入 5,120 B；单 Worker 分配速率压至 9.9 MiB/s（降幅 20.7 倍），整机降至 0.15 GiB/s。
3. **改造二（日志落盘走 FFI `C.write` + `buf:ref()`）**：单请求驻留降至 0 次、`GCstr` 分配 0 B、写入 2,560 B（较循环 `..` 减少 41.0 倍写入），审计拼装对驻留表与 GC 的扰动归零。

将上述机制与安全红线收束为一张生产选型决策树：

![线上字符串选型四问：隔离驻留风暴与哈希退化](assets/02-gcstr-interning-hash-buffer/fig-09.svg)

---

## 6. 生产排障与治理 Runbook（12 条可执行检查清单）

- [ ] **核验运行时版本避开 CVE-2024-39702 与 `LuaJIT#872`**：执行 `openresty -V` 或 `luajit -v`，确认 OpenResty 不低于 `1.25.3.2`（或 `1.21.4.4` / `1.19.9.2` / `1.27.1.1+`），对应 `luajit2` 已包含 `dc397b66e6` 与 `9c3df68a1e`/`a7d0265480` 修复。
- [ ] **审计构建期四项 `LUAJIT_SECURITY_*` 标志**：运行 `luajit -e 'for _,k in ipairs({"prng","strhash","strid","mcode"}) do print(k, jit.security(k)) end'`，核对四项均不低于 1，排除误带 `-DLUAJIT_SECURITY_STRHASH=0` 或 `-DLUAJIT_TEST_FIXED_ORDER=1` 的测试构建流入线上。
- [ ] **核查精简容器与 chroot 的熵源可用性**：上线前确认容器内核开放 `getrandom(2)` 或挂载可读 `/dev/urandom`，避免 `lj_prng_seed_secure` 返回 0 导致建 VM 失败。
- [ ] **清查热路径循环 `..` 拼接**：对 `access`/`content`/`body_filter`/`log` 及内层循环做静态扫描，将 `s = s .. x` 累加模式改写为模块级复用 `string.buffer`（老版本兼容路径用预分配 `table.new` + `table.concat`）。
- [ ] **复用 `string.buffer` 并治理偶发超大峰值**：模块级持有一个 `buffer.new(init_sz)`，每请求入口调用 `buf:reset()`；若偶发处理多 MiB 报文导致堆块超阈值，处理完调用一次 `buf:free()` 归还内存，避免常驻膨胀。
- [ ] **分离序列化编码缓冲与解码缓冲**：分别持有 `buf_enc` 与 `buf_dec`（共享静态 `options`），防止解码端 `buf:set(str)` 释放写缓冲堆块触发高频 `malloc`/`free`。
- [ ] **冻结字典表并按只追加规则升级**：传入 `buffer.new({ dict = ..., metatable = ... })` 的数组创建后保持只读；版本演进仅向末尾追加新键，废弃槽位置为 `false` 以防灰度混部解码错位。
- [ ] **逐处审计 FFI `ref`/`reserve`/`set` 内存边界**：核对四项——不假定 `\0` 终结、不跨写入缓存旧 `uint8_t *`、`commit(n)` 校验 `0 <= n <= left`、`buf:set()` 传原始 `ffi.new` 数组而非 `arr + offset` 算术指针。
- [ ] **排查弱表误装动态字符串作缓存**：检查含 `__mode = "k"`/`"v"`/`"kv"` 的表，凡依赖弱引用自动回收高基数字符串的逻辑均改为有界 LRU（如 `resty.lrucache`），规避 `gc_mayclear` 永不弱清字符串造成的内存泄漏。
- [ ] **建立 `lj_str_new` 与 `gc_sweepstr` 火焰图分诊路径**：遇 Worker 高 CPU 低 QPS 时抓 C 栈火焰图——热点在 `lj_str_new` → `memcmp`/`hash_dense`/`lj_str_rehash_chain` 指向长相似串或 HashDoS 碰撞；热点在 `gc_sweepstr` → `lj_str_free` 指向短命字符串分配风暴。
- [ ] **对公网不可信长报文设定入口上限与非驻留边界**：网关/WAF 对单字段与请求体设硬上限，避免兆字节级不可信字节流反复切分驻留进 `g->str.tab`，转发与校验尽量停留在缓冲或 FFI 零拷贝层。
- [ ] **用 `jit.v` 验证 `string.buffer` 热路径未退回解释器**：压测环境开启 `jit.v` 确认 `put`/`putf`/`get`/`reserve`/`commit`/`ref`/`encode`/`decode` 均稳定录进原生 Trace；若发生 NYI 中断，排查是否向 `buf:put()` 传入带复杂 `__tostring` 元方法的自定义表。

---

## 延伸阅读

- **本书关联章节**：回看 [LJT-01｜TValue NaN 装箱、GCobj 公共头与 GC64 突破 2 GiB 限制](./01-tvalue-nan-tagging-gc64.md) 巩固 47 位 `GCRef` 指针编码；续读 [LJT-03｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md) 追踪 `s->sid` 进入 `hashstr` 后的表节点布局；关于 `GCSsweepstring` 在三色 GC 状态机中的步进节奏与 `string.buffer` 在 OpenResty 中的落地，分别见 [LJT-13｜增量三色标记清除 GC](./13-incremental-tricolor-gc-barriers.md) 与 [LJT-20｜lua-resty-core FFI 化重构](./20-openresty-lua-resty-core-ffi.md)。
- **兄弟书跨语言对照**：对比其他语言运行时的字符串内存表示与 HashDoS 防御，可互跳阅读 [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（CPython 3.15 紧凑字符串与 PEP 456 SipHash-1-3）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（`String`/`&str` 非驻留切片与 `HashMap` 默认 SipHash-1-3）、[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（只读二元组与 AES-NI 运行时哈希）及 [Nginx 运维与开发实战](https://zyaochen.github.io/nginx-devops/)（`ngx_str_t` 与连接缓冲池）。

---

## 参考文献

[1] LuaJIT. src/lj_obj.h — GCstr, GCudata, StrInternState, SBuf and global_State definitions (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[2] LuaJIT. src/lj_str.h — lj_str_size(len) alignment macro and string interning declarations (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.h)

[3] LuaJIT. src/lj_str.c — lj_str_cmp, hash_sparse, hash_dense, lj_str_resize, lj_str_rehash_chain and lj_str_new (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_str.c)

[4] LuaJIT. src/lj_prng.c — Tausworthe-223 PRNG and OS entropy seeding lj_prng_seed_secure (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_prng.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_prng.c)

[5] LuaJIT. src/lj_arch.h — LUAJIT_SECURITY_PRNG, STRHASH, STRID and MCODE default build flags (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_arch.h)

[6] LuaJIT. src/lj_def.h — VM limits LJ_MAX_STR, LJ_MAX_BUF, LJ_MIN_STRTAB, LJ_MAX_STRTAB and LJ_MIN_SBUF (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[7] LuaJIT. src/lj_gc.c — GCSsweepstring, gc_sweepstr, gc_mayclear string weak-table rule and UDTYPE_BUFFER marking (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_gc.c)

[8] LuaJIT. src/lj_tab.h — hashstr(t, s) indexing by StrID s->sid (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_tab.h)

[9] LuaJIT. src/lj_buf.h — SBufExt layout and SBUF_FLAG_EXT/COW/BORROW low-bit flags (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.h)

[10] LuaJIT. src/lj_buf.c — buf_grow, lj_buf_more2 1/8 slack compaction threshold and lj_buf_puttab (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_buf.c)

[11] LuaJIT. src/lib_buffer.c — string.buffer library methods and FFI zero-copy API (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_buffer.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lib_buffer.c)

[12] LuaJIT. src/lj_serialize.c — Binary serializer tags, U124 encoding, dict_str/dict_mt preparation and lj_serialize_peektype (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_serialize.c)

[13] LuaJIT. src/lj_meta.c — lj_meta_cat string concatenation via G(L)->tmpbuf (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_meta.c)

[14] LuaJIT. src/lj_record.c — Recording BC_CAT into IR_BUFHDR, IR_BUFPUT and IR_BUFSTR (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[15] LuaJIT. src/lj_opt_fold.c — bufput_bufstr IRBUFHDR_APPEND fusion and constant string folding rules (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_opt_fold.c)

[16] LuaJIT. src/lj_ffrecord.c — Fast-function JIT recording for string.buffer methods (commit b82d612fe6, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)

[17] Mike Pall. String Buffer Library Official Documentation (2021–2026) [https://luajit.org/ext_buffer.html](https://luajit.org/ext_buffer.html)

[18] Mike Pall. LuaJIT Issue #168 — String hashing discussion and cryptographic hashing non-goal (2016–2020) [https://github.com/LuaJIT/LuaJIT/issues/168](https://github.com/LuaJIT/LuaJIT/issues/168)

[19] Sokolov Yura (funny-falcon). LuaJIT PR #174 — Smart string hashing (2016) [https://github.com/LuaJIT/LuaJIT/pull/174](https://github.com/LuaJIT/LuaJIT/pull/174)

[20] Mike Pall. LuaJIT Commit ff34b48ddd — Redesign and harden string interning (2020) [https://github.com/LuaJIT/LuaJIT/commit/ff34b48ddd](https://github.com/LuaJIT/LuaJIT/commit/ff34b48ddd)

[21] capr & Mike Pall. LuaJIT Issue #872 — string.buffer: gc not keeping up with allocations (2022) [https://github.com/LuaJIT/LuaJIT/issues/872](https://github.com/LuaJIT/LuaJIT/issues/872)

[22] Mike Pall. LuaJIT Commit 9c3df68a1e — Add missing GC steps to string buffer methods (2022) [https://github.com/LuaJIT/LuaJIT/commit/9c3df68a1e](https://github.com/LuaJIT/LuaJIT/commit/9c3df68a1e)

[23] Mike Pall. LuaJIT Commit a7d0265480 — Improve GC estimation for userdata with attached managed memory (2022) [https://github.com/LuaJIT/LuaJIT/commit/a7d0265480](https://github.com/LuaJIT/LuaJIT/commit/a7d0265480)

[24] Mike Pall. LuaJIT Commit b82d612fe6 — Reset buf->L after __tostring metamethod call (2026) [https://github.com/LuaJIT/LuaJIT/commit/b82d612fe6](https://github.com/LuaJIT/LuaJIT/commit/b82d612fe6)

[25] OpenResty. openresty/luajit2 src/lj_str_hash.c — SSE4.2 CRC32 string hash implementation and disable guard (tag v2.1-20261117, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_str_hash.c)

[26] OpenResty. openresty/luajit2 Commit dc397b66e6 — disable hash computation optimization because of the possibility of severe degradation (2024) [https://github.com/openresty/luajit2/commit/dc397b66e6](https://github.com/openresty/luajit2/commit/dc397b66e6)

[27] stone-wind. openresty/luajit2 Issue #60 — lj_str_new hash conflict is serious when length larger than 128 (2019) [https://github.com/openresty/luajit2/issues/60](https://github.com/openresty/luajit2/issues/60)

[28] OpenResty. OpenResty 1.25.3.2 Released — CVE-2024-39702 Security Announcement (2024) [https://openresty.org/en/ann-1025003002.html](https://openresty.org/en/ann-1025003002.html)

[29] GitHub Advisory Database. GHSA-6px8-752j-c2vv / CVE-2024-39702 — OpenResty lj_str_hash.c HashDoS Advisory (2024) [https://github.com/advisories/GHSA-6px8-752j-c2vv](https://github.com/advisories/GHSA-6px8-752j-c2vv)

[30] Christian Heimes. PEP 456 — Secure and interchangeable hash algorithm (SipHash in CPython, 2013) [https://peps.python.org/pep-0456/](https://peps.python.org/pep-0456/)

---

上一篇：[LJT-01｜值表示、容器与内存布局｜TValue NaN 装箱、GCobj 公共头与 GC64 突破 2 GiB 限制](./01-tvalue-nan-tagging-gc64.md) · [目录](./README.md) · 下一篇：[LJT-03｜值表示、容器与内存布局｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)
