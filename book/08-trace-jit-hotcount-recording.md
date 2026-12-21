# LJT-08｜Trace JIT 编译与机器码生成｜Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树

> 动态语言的即时编译长期面临两道难关：变量类型在编译期不可知，整函数优化被迫保留大量分发与封箱逻辑；函数粒度普遍偏小，静态内联启发式难以穿透多层抽象与元方法。LuaJIT 2.1 选择了精悍的 Trace JIT 路线——用紧贴跳表前方的 128 字节 64 槽哈希热度表零分支探测热循环与热调用，借动态跳表切入「先录后跑」的同步单步录制器，将跨函数真实路径拉直为带类型与表形状守卫的线性 SSA IR，把 Root Trace 原位打补丁为 `BC_JFORL`/`BC_JLOOP`/`BC_JFUNCF` 入口，再按出口热度将 Side Trace 嫁接成树、借续体帧跨越不可录制的 C 边界。这套架构以数万行 C 代码产出逼近手写 C 的机器码，也将分支发散、热度碰撞、补丁竞态与缓存刷表推至线上治理前线。

## 导读 · 先给结论

字节码经单趟解析生成并由 DynASM 汇编解释器执行之后，运行时如何在不拖慢冷路径的前提下捕捉热点、特化类型并拼接原生机器码，构成了 Trace JIT 内核的主线。对照官方 LuaJIT 2.1（commit `b82d612fe6`）与 OpenResty `openresty/luajit2`（tag `v2.1-20261117`）源码，核心结论如下：

- **线性单路径与自然循环优先（NLF）选区**：LuaJIT 放弃方法级多分支 CFG，只沿一次真实执行轨迹录制无内部合流的直线 IR，天然穿透跨函数调用与元方法完成内联；为避免普通 `if` 分支制造碎片短迹，仅允许循环回边（`BC_FORL`/`BC_LOOP`/`BC_ITERL`/`BC_ITERN`）与定参函数头（`BC_FUNCF`）点燃 Root Trace [[22]](http://lua-users.org/lists/lua-l/2009-11/msg00089.html) [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)。
- **128 字节 64 槽 `hotcount[]` 与借位点火**：`GG_State.hotcount[64]` 仅占 2 条 64 B L1d 缓存行，`GG_DISP2HOT = -128` 精准踩在 x86-64 `disp8` 下界 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h)。初值为 $`56 \times 2 - 1 = 111`$，热循环每趟减 2 在第 56 趟借位触发 `lj_trace_hot`，热调用每调减 1 在第 112 次下溢（重置为 112 后分别为 57 趟与 113 次）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c) [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。64 槽按 256 B 折叠，10 个活跃 PC 的生日碰撞概率达 52.32%，16 个达 87.10%，在 ASLR 下引入进程间预热方差。
- **`trace_state` 六态闭环与双跳表同步录制**：录制期 `lj_dispatch_update` 将动态跳表 0..95 覆写为 `lj_vm_record`、96..160 覆写为 `lj_vm_callhook`。每条字节码执行前先回调 `lj_record_ins` 读 `L->base` 实值发 `IR_SLOAD`/`IR_HREFK`/`IR_EQ`/`IR_UREFO` 守卫，再经 `GG_DISP2STATIC` 真执行，并以 6 种 `PostProc` 事后回填比较与元方法结果 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)。
- **原位 Patch、Side Trace 树与 Trace Stitching**：Root Trace 借 `lj_bc.h` 相邻断言原地改写为 `BC_JFORL`/`BC_JLOOP`/`BC_JITERL`/`BC_JFUNCF` 并写入 `traceno`；父出口累计退出达 `hotexit=10` 次后启动 Side Trace，由 `lj_asm_patchexit` 改写父机器码条件跳转成树；遇不可录制 C/NYI 函数时由 `recff_stitch` 插入 `lj_cont_stitch` 续体拼接后段 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c) [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)。
- **缓存触顶全量刷表与 OpenResty 放宽**：上游默认 `maxtrace=1000`、`maxrecord=4000`、`minstitch=0`、`maxmcode=2048` KiB，多态网关易触顶触发 `lj_trace_flushall()` 释放全部 MCode；OpenResty `luajit2` 默认放宽至 `maxtrace=8000`、`maxrecord=16000`、`minstitch=3`、`maxmcode=40960` KiB，根迹内循环单趟展开上限由 24 提至 100 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h) [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h) [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c)。

![Trace JIT五步引擎：从热度探测到侧枝嫁接的编译流水](assets/08-trace-jit-hotcount-recording/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | Method JIT 与 Trace JIT 六维取舍、NLF 选区与分支发散/预热抖动代价 | `lj_record.c`、`lj_jit.h`、Mike Pall 2009 公开信、Cloudflare/KCL 实测 | `fig-02` |
| 第 2 章 | 64 槽 128 B `hotcount[]` 布局、PC 折叠、56/112 借位点火与 `HotPenalty` 退避黑名单 | `lj_dispatch.h`、`lj_dispatch.c`、`vm_x64.dasc`、`vm_arm64.dasc`、`lj_trace.c` | `fig-03`、`fig-04` |
| 第 3 章 | `LJ_TRACE_*` 状态机、`lj_vm_record` 同步影子执行、`PostProc` 与五类 Guard 发射 | `lj_trace.c`、`lj_record.c`、`lj_record.h`、`lj_obj.h`、`lj_traceerr.h` | `fig-05`、`fig-06` |
| 第 4 章 | Root Trace 原位 Patch、Side Trace 树与 `patchexit`、Trace Stitching 续体及 `flushall` | `lj_trace.c`、`lj_ffrecord.c`、`lj_asm_x86.h`、`lj_asm_arm64.h`、`lj_bc.h` | `fig-07`、`fig-08` |
| 第 5 章 | 3 起上游真实公开事故（`#622`/`#1000`/`#1429`+`#1434`）+ 1 起多态路由刷表示意算例 | `LuaJIT#622`、`#1000/#1045`、`#1173`、`#1429/#1434`、`calc/08.py` | `fig-09` |
| 第 6 章 | 12 条 Trace 热度、录制、侧枝树、拼接与缓存刷表生产排障 Runbook 清单 | `jit.v`、`jit.dump`、`jit.opt.start`、`jit.attach` 巡检 | 12 条检查项 |

---

## 1. Method JIT 与 Trace JIT 的架构权衡

即时编译器的核心分岔在于编译单元的边界划分。HotSpot C2、V8 TurboFan 与 LuaJIT 2.1 面对的是同一对矛盾：动态语言缺少静态类型与逃逸约束，既要在毫秒级冷启动内生成原生码，又要尽量消除装箱、哈希查找与间接调用开销。

### 1.1 整函数控制流图 vs 线性单路径热轨迹

HotSpot C2（详见[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)）与 V8 TurboFan 等 Method JIT 以「整个方法或函数」为编译单元。编译器构建完整控制流图（CFG）并在汇聚块插入 Phi 节点，结合 Inline Cache（IC）类型反馈做投机优化，再按字节码体量与调用频次等启发式预算决定内联深度。为兼顾冷热分支、多态对象与去优化回退，Method JIT 通常配备多层编译管线、厚重的去优化表与图着色分配器，代码规模动辄数十万至数百万行 C++。

LuaJIT 2.1 走了单路径追踪路线。2009 年 11 月，Mike Pall 在 `lua-l` 公开信中将 LuaJIT 2.0 内核归纳为自然循环优先（NLF）选区、双缓存行哈希热度计数与借快照实现的副作用下沉 [[22]](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)。一条 Trace 仅记录运行时真实走过的一条直线指令序列——除尾部回环外不存在内部控制流合流，所有条件分支、类型假设、数组边界与函数身份检查一律化作单向 Guard：成立则直进，失败则从对应快照退出到解释器（Side Exit）[[23]](https://blog.cloudflare.com/luajit-hacking-getting-next-out-of-the-nyi-list/)。

![方法与轨迹JIT六维权衡：跨函数内联与分支发散代价](assets/08-trace-jit-hotcount-recording/fig-02.svg)

线性单路径赋予动态语言三项直接红利：

1. **天然跨函数、跨模块与跨元方法内联**：录制器跟随真实 PC 步进，遇 `BC_CALL`、`BC_CALLT` 或 `__index`/`__add`/`__eq` 元方法时，只需推移影子栈基址 `J->base` 并发射 `IR_EQ` 函数守卫，无需调用图或静态内联成本模型即可把被调函数与元方法摊平进同一条直线 IR（受 `callunroll=3` 与 `LJ_MAX_JSLOTS=250` 约束）[[16]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)。
2. **按执行瞬间实值做类型与结构特化**：录制器直接读取 `J->L->base[slot]` 中的 64 位 `TValue`。整型下标窄化为 32 位运算，稳定常量字符串键绑定固定哈希槽发 `IR_HREFK`，非大容器的不可变 upvalue 直接折叠为 IR 立即数，免去 Method JIT 为冷分支保留的通用装箱路径。
3. **无图节点指针的扁平编译器**：无内部合流使 SSA IR 可用双向定长数组表达（正索引指令、负索引常量，每条 `IRIns` 8 B），边录边做 FOLD 与 CSE，默认全部机器码预算仅 `maxmcode=2048` KiB，极度契合 Nginx 每 Worker 单 VM 与低内存驻留场景。

### 1.2 自然循环优先（NLF）区域选择：为何不在普通分支点火

早期二进制翻译器与学术界 Tracing JIT（如 NET「下一执行尾」或 LEI「最近执行迭代」）允许在任意高频分支起录，容易在脚本语言中切出头尾错位、无法闭合循环的碎片轨迹。LuaJIT 的 Natural-Loop First（NLF）策略在字节码层定下边界：普通 `BC_JMP` 绝不启动 Root Trace，只有循环指令（`BC_FORL`/`BC_LOOP`/`BC_ITERL`/`BC_ITERN`）与定参函数头（`BC_FUNCF`）携带热度计数。

循环根迹启动时，`rec_setup_root`（`src/lj_record.c:2794-2856`）计算循环体合法范围 `[J->bc_min, J->bc_min + J->bc_extent)` [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)：

- 栈深 `J->framedepth == 0` 时若 PC 越界，或回到 `startpc` 却正好离开循环（`LOOPEV_LEAVE`），立刻以 `LJ_TRERR_LLEAVE` 中止等待下次完整迭代重录；
- 外层根迹撞进未编译的内层循环时，默认以 `LJ_TRERR_LINNER` 让路，先让内层循环独自成迹，再由内层退出以 Side Trace 串回外层；
- 例外是低趟数短内循环：若内循环曾因 `LLEAVE`/`LINNER` 在 `J->penalty[]` 中累积到 $`2 \times \text{PENALTY\_MIN} = 144`$（`innerloopleft()`），说明它成不了独立根迹，外层根迹遂将其展开吸收——上游限制单趟增量不超过 24 条 IR（OpenResty `luajit2` 放宽至 100 条）且不超过 `loopunroll=15` [[19]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c)。

### 1.3 分支发散、多态路径与预热方差的固有代价

Trace JIT 依赖「少数偏向主路径」假设；一旦工作负载违背该假设，线性模型会付出两类代价：

1. **分支发散与 Trace Tree 组合爆炸**：若热循环含 8 个独立 50%/50% 分支，Method JIT 在同一函数内仅编译 8 条条件跳转；Trace JIT 首条根迹只覆盖 1/256 路径，其余组合化作高频 Guard 出口，每达 `hotexit=10` 便嫁接一条 Side Trace，迅速撞顶单根 `maxside=100` 或全局 `maxtrace=1000` 触发全量刷表。当年 Mozilla 用方法级 JägerMonkey/IonMonkey 替代 TraceMonkey，根因正源于此。
2. **冷热反转与进程间预热方差**：早期样本决定 Root Trace 的特化形状，启动期冷输入可能污染根迹。2018 年 12 月，Cloudflare 与伦敦国王学院 Laurence Tratt 团队发布的 1,500 独立进程 × 1,500 进程内迭代实验证实，LuaJIT 在小型数值循环上预热极快，但在多态复杂程序上存在明显稳态分叉——例如 `luacheck_parser` 稳态中位在第 244.0 趟（跨度 1.0–652.2 趟），`deltablue` 中位 84.0 趟（跨度 1.0–1,022.9 趟），`capnproto_encode` 中位 155.0 趟（跨度 52.8–280.6 趟）[[24]](https://blog.cloudflare.com/more-consistent-luajit-performance/)。

---

## 2. 64 槽哈希 `hotcount[]` 引擎：PC 折叠、热度阈值与退避黑名单

若把热点计数器挂在每个 `GCproto` 原型上，解释器每次循环回边都要多做 2–3 次指针追逐并污染几十个内存页的 L1d 缓存。LuaJIT 选择以 128 字节全局 64 槽哈希倒数表牺牲精确性换取缓存局部性 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h)。

### 2.1 128 字节双缓存行布局与 `GG_DISP2HOT = -128` 位算

在 `src/lj_dispatch.h:72-129` 中，`hotcount[64]` 嵌在 `GG_State` 里并紧贴指令跳表 `dispatch[]` 之前：

```c
/* LuaJIT/src/lj_dispatch.h:72-80, 100-108, 123-129 */
typedef uint16_t HotCount;
#define HOTCOUNT_SIZE           64
#define HOTCOUNT_PCMASK         ((HOTCOUNT_SIZE-1)*sizeof(HotCount)) /* 126 = 0x7e */
#define HOTCOUNT_LOOP           2
#define HOTCOUNT_CALL           1

typedef struct GG_State {
  lua_State L;
  global_State g;
#if LJ_HASJIT
  jit_State J;
  HotCount hotcount[HOTCOUNT_SIZE];    /* 64 * 2 B = 128 B */
#endif
  ASMFunction dispatch[GG_LEN_DISP];   /* DISPATCH 寄存器基址 */
  BCIns bcff[GG_NUM_ASMFF];
} GG_State;

#define GG_DISP2HOT     (GG_OFS(hotcount) - GG_OFS(dispatch)) /* == -128 */
#define hotcount_get(gg, pc) \
  (gg)->hotcount[(u32ptr(pc)>>2) & (HOTCOUNT_SIZE-1)]
#define hotcount_set(gg, pc, val) \
  (hotcount_get((gg), (pc)) = (HotCount)(val))
```

按 `calc/08.py` 复算，该布局有三重硬件考量：整张表占 `64 × 2 = 128` B（恰好 2 条 64 B L1d 缓存行），无论加载多少 Lua 模块都不会扩表；`GG_DISP2HOT = -128` 刚好落入 x86-64 带符号 8 位位移（`[-128, 127]`）下界，使 `sub word [DISPATCH+reg-128], 2` 省下 3 B 指令长度；因为 32 位 `BCIns` 必然 4 B 对齐，C 宏的 `(pc >> 2) & 63` 再乘 `sizeof(HotCount) = 2` 在 `src/vm_x64.dasc:332-346` 中化简为右移 1 位并按 `0x7e` 掩码（同时消去最低位并保留低 6 位偶数偏移）[[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)：

```text
// LuaJIT/src/vm_x64.dasc:332-346
.macro hotloop, reg
  mov reg, PCd                              // 取已超前 +1 的指令指针低 32 位
  shr reg, 1                                // (PC >> 2) << 1
  and reg, HOTCOUNT_PCMASK                  // 掩码 0x7e -> [0, 126] 偶数偏移
  sub word [DISPATCH+reg+GG_DISP2HOT], 2    // 无符号 16 位减 HOTCOUNT_LOOP(2)
  jb ->vm_hotloop                           // 借位 (CF=1) 才跳慢路径
.endmacro

.macro hotcall, reg
  mov reg, PCd
  shr reg, 1
  and reg, HOTCOUNT_PCMASK
  sub word [DISPATCH+reg+GG_DISP2HOT], 1    // 无符号 16 位减 HOTCOUNT_CALL(1)
  jb ->vm_hotcall
.endmacro
```

ARM64 后端（`src/vm_arm64.dasc:330-337`）采用等价的 `hotcheck` 无符号减法配合 `blo`（Branch if Lower）借位分流 [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)。热路径仅 5 条指令、零显式 `cmp`，且 `jb`/`blo` 为前向不跳转，贴合硬件分支预测。

![128字节热度表剖面：PC折叠如何以借位下溢点燃录制](assets/08-trace-jit-hotcount-recording/fig-03.svg)

### 2.2 `hotloop=56`、56/57 趟与 112/113 次调用的精确边界

`src/lj_jit.h:116` 的 `JIT_PARAMDEF` 中只暴露了 `hotloop = 56`，没有单独的 `hotcall` 参数——LuaJIT 用同一初值配两种递减步长（循环减 2、调用减 1），使热调用门槛天然为热循环的 2 倍 [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)。更微妙的是「初始化」与「触发后重置」存在 1 个单位差值：`lj_dispatch_init_hotcount`（`src/lj_dispatch.c:89`）填入 $`56 \times 2 - 1 = 111`$ [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)，而 `lj_trace_hot`（`src/lj_trace.c:791`）重置时填入 $`56 \times 2 = 112`$ [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。按 `calc/08.py` 精确模拟 16 位无符号借位：

| 场景 | 初始/重置槽值 | 每次步长 | 倒数前 1 拍余值 | 借位下溢点火拍 |
|---|---|---|---|---|
| 首次热循环（`BC_FORL`/`LOOP`/`ITERL`/`ITERN`） | 111 | `HOTCOUNT_LOOP = 2` | 第 55 趟后余 1 | 第 56 趟（`1 - 2` 置 `CF=1`） |
| 重置后热循环 | 112 | `HOTCOUNT_LOOP = 2` | 第 56 趟后余 0 | 第 57 趟（`0 - 2` 置 `CF=1`） |
| 首次热调用（`BC_FUNCF`） | 111 | `HOTCOUNT_CALL = 1` | 第 111 次后余 0 | 第 112 次（`0 - 1` 置 `CF=1`） |
| 重置后热调用 | 112 | `HOTCOUNT_CALL = 1` | 第 112 次后余 0 | 第 113 次（`0 - 1` 置 `CF=1`） |

另外两处源码细节常在排障中被忽视：

1. **可变参函数 `BC_FUNCV` 不做 `hotcall` 计数**：`vm_x64.dasc:4800-4806` 中仅 `BC_FUNCF` 执行 `hotcall`，`BC_FUNCV` 旁标注 `/* NYI: compiled vararg functions. */` 直接穿透到 `BC_IFUNCV`，`lj_record.c:2747` 对 `BC_JFUNCV` 直接断言不可达。因此 `function f(...)` 若内部无热循环，无法自发成为函数根迹，只能等待外层热循环将其内联。
2. **`vm_hotloop` 与 `vm_hotcall` 双路汇流及 `pc - 1` 偏移**：热循环由 `->vm_hotloop`（`vm_x64.dasc:2323-2339`）直调 `lj_trace_hot(J, PC)`；热调用经 `->vm_hotcall`（`vm_x64.dasc:2348-2374`）对 4 B 对齐的 `PC` 置入最低位 `or PC, 1` 后调用 `lj_dispatch_call(L, PC)`。`lj_dispatch_call`（`lj_dispatch.c:487-525`）检测 `(pc & 1)` 清位转调 `lj_trace_hot`，并在录制已激活时返回非计数静态入口 `BC_IFUNCF` 防止重入。由于 `ins_next` 已把 `PC` 预推进 1 条指令，`lj_trace_hot` 先用超前 `pc` 重置热度槽，再传 `pc - 1` 给 `lj_trace_ins` 指向真实热字节码；反过来 `penalty_pc` 写入惩罚槽时特意用 `pc + 1` 对齐哈希槽位。

![热度下溢点火时序：热循环与热调用如何切入单步录制](assets/08-trace-jit-hotcount-recording/fig-04.svg)

### 2.3 哈希碰撞、ASLR 非确定性与 `HotPenalty` 指数退避

64 槽表按 $`64 \times 4 = 256`$ B 周期折叠，任意地址差为 256 B 整数倍的两条热字节码共享同槽。依据生日碰撞公式（`calc/08.py`）：

$$
P(\text{collision} \mid k, 64) = 1 - \prod_{i=0}^{k-1} \frac{64 - i}{64}
$$

当活跃热点 PC 数 $`k = 4, 8, 10, 12, 16, 24, 32`$ 时，碰撞概率依次为 9.11%、36.60%、52.32%、66.69%、87.10%、99.30% 与 99.99%。由于哈希直接取自堆上 `GCproto` 字节码的虚拟地址，ASLR 会让同一脚本在两次进程启动间产生不同碰撞组合，可能把冷函数提前推入录制器；NLF 虽用 `LLEAVE` 滤掉多数误报，但一旦录成劣质根迹便构成进程间预热方差的底层诱因 [[24]](https://blog.cloudflare.com/more-consistent-luajit-performance/)。

为防止反复 Abort 的热字节码拖垮解释器，`jit_State` 维护了 64 槽轮转惩罚缓存 `HotPenalty penalty[64]`（`src/lj_jit.h:303-313`，`src/lj_trace.c:380-419`）：

- **首次失败与指数翻倍**：首次写入 `PENALTY_MIN = 72`（$`36 \times 2`$）；后续每次再命中同一 `pc` 执行 $`\text{val}' = 2 \times \text{val} + (\text{prng} \mathbin{\&} \text{0xf})`$（`PENALTY_RNDBITS = 4`，附加 `[0, 15]` 随机抖动防共振；OpenResty `luajit2` 在 `J->prng` 独立维护该 PRNG 状态以隔离全局随机流 [[17]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h) [[18]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_trace.c)）。
- **10 轮退避后永久拉黑**：按 `calc/08.py` 验算，无论每轮随机项为 0（`72..36864 → 73728`）还是 15（`72..44529 → 89073`），都在整整 10 次惩罚、第 11 次 Abort 时跨越 `PENALTY_MAX = 60000` 触发 `blacklist_pc()`。满载惩罚下循环最高隔 30,001 趟探测一次（0.0033%）、调用隔 60,001 次（0.0017%），与 `lj_dispatch.h:71` 注释的 0.0015%（$`1/65536`$）一致。
- **原位黑名单改写**：`blacklist_pc()` 借 `lj_bc.h` 相邻断言把 `BC_FORL`/`ITERL`/`LOOP`/`FUNCF` 改写为不计数的 `BC_IFORL`/`IITERL`/`ILOOP`/`IFUNCF` 并置 `PROTO_ILOOP`；对 `BC_ITERN` 则同步将前方 `BC_ISNEXT` 退化为 `BC_JMP`、自身退化为 `BC_ITERC`（不可去特化的 `table.foreach` 置 `PROTO_NOJIT`）。

---

## 3. `LJ_TRACE_*` 状态机与 `lj_record_ins` 单步字节码录制

热度下溢触发后，整条编译流水线由 `src/lj_trace.c` 的状态机调度，字节码到类型特化 SSA IR 的翻译由 `src/lj_record.c` 与 `src/lj_record.h` 完成 [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.h) [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.h)。

### 3.1 `trace_state` 六态闭环与双跳表同步影子执行

`src/lj_jit.h:144-153` 定义了编译器状态枚举（`LJ_TRACE_ACTIVE = 0x10` 为活跃位，供 `lj_trace_abort(g)` 以 `state &= ~LJ_TRACE_ACTIVE` 异步中断）：

```c
/* LuaJIT/src/lj_jit.h:144-153 */
typedef enum {
  LJ_TRACE_IDLE,        /* 0x00: 空闲态 */
  LJ_TRACE_ACTIVE = 0x10,
  LJ_TRACE_RECORD,      /* 0x11: 单步录制中 */
  LJ_TRACE_RECORD_1ST,  /* 0x12: START 后立即录第 1 条（专用于 BC_ITERN） */
  LJ_TRACE_START,       /* 0x13: 分配 traceno、初始化快照 #0 */
  LJ_TRACE_END,         /* 0x14: OPT 阶段（DCE -> LOOP -> SPLIT -> SINK） */
  LJ_TRACE_ASM,         /* 0x15: 逆向汇编 + trace_stop 原位补丁 */
  LJ_TRACE_ERR          /* 0x16: 中止清理 + HotPenalty 写入 */
} TraceState;
```

整个生命周期沿 `IDLE → START → RECORD → END(OPT) → ASM(PATCH) → IDLE` 流转，且 `lj_trace_ins` 将 `trace_state` 包在 `lj_vm_cpcall` 保护帧里循环调用（`lj_trace.c:781-782`）：任何深层 `lj_trace_err(J, e)` 抛出都会转入 `LJ_TRACE_ERR` 完成回滚，绝不外泄为 Lua 异常 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。

![Trace状态机闭环：录制优化汇编补丁与指数退避流转](assets/08-trace-jit-hotcount-recording/fig-05.svg)

状态机内部含三条特殊回环：一是 `BC_ITERN` 在 `rec_setup_root` 中置 `LJ_TRACE_RECORD_1ST`，在同一次回调内穿透 `case` 立即录制首条 `ITERN`；二是 `LJ_TRACE_END` 执行 `lj_opt_loop`（Loop Peeling，详见 [LJT-09](./09-ssa-ir-opt-fold-cse-loop.md)）若遇类型不稳定，清零 `link` 并退回 `LJ_TRACE_RECORD` 继续展开录制（上限 `instunroll=4`）；三是 `trace_abort` 遇 `LJ_TRERR_MCODELM` 时切回 `LJ_TRACE_ASM` 换新 64 KiB MCode 区重试，遇 `LJ_TRERR_DOWNREC` 则由 `trace_downrec` 在 `BC_RET*` 处就地重启下递归根迹。

为了让解释器在录制期逐条通知编译器而在空闲态零判断开销，`LJ_TRACE_START` 尾部调用 `lj_dispatch_update`（`lj_dispatch.c:115-206`）点亮 `DISPMODE_REC | DISPMODE_INS | DISPMODE_CALL`：将动态跳表 `0..95` 覆写为 `lj_vm_record`、`96..160` 覆写为 `lj_vm_callhook`，同时把静态跳表副本中的热循环指令降级为 `BC_IFORL`/`BC_ILOOP` 等非计数版 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)。随后解释器进入「先录后跑」节拍（`vm_x64.dasc:2266-2315`）：`ins_next` 命中 `->vm_record` → 校验无 `HOOK_VMEVENT` → 调 `lj_dispatch_ins` → `lj_trace_ins(J, pc-1)` → `lj_record_ins(J)` 发射 IR → 返回汇编经 `jmp [DISPATCH+OP*8+GG_DISP2STATIC]` 真跑静态解释器 → 下一条指令再次命中 `->vm_record`。编译结束或 Abort 时再由 `lj_dispatch_update` 用一次 `memcpy` 还原动态跳表。

![单步录制协同：执行前发Guard与PostProc事后回填](assets/08-trace-jit-hotcount-recording/fig-06.svg)

### 3.2 `lj_record_ins`、影子栈 `J->slot[250]` 与 6 种 `PostProc`

录制发生在字节码执行前，是因为执行后目标寄存器常被覆写（如 `ADD A, A, B` 或 `CALL` 推进 `L->base`）。执行前 `J->L->base` 保留全部真实输入 `TValue`，`lj_record_ins` 可将其拷贝进 `src/lj_record.h:14-27` 定义的 `RecordIndex` 上下文（含 `tabv`/`keyv`/`valv`/`mobjv` 实值与对应 `TRef` 引用以及 `idxchain` 层数）供索引查找与元方法模拟复用 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.h) [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)。

录制器以平行影子栈 `TRef J->slot[LJ_MAX_JSLOTS + LJ_STACK_EXTRA]`（`LJ_MAX_JSLOTS = 250`）映射虚拟栈，GC64（`LJ_FR2 = 1`）下初始 `J->baseslot = 2`（0 号槽存闭包、1 号槽存帧标记）。槽位按需懒加载：首次被读时 `getslot(J, s)` 调用 `sload(J, s)`，读出真实类型并发射带 `IRSLOAD_TYPECHECK` 的守卫指令 `IR_SLOAD`：

```c
/* LuaJIT/src/lj_record.c:201-212 */
static TRef sload(jit_State *J, int32_t slot)
{
  IRType t = itype2irt(&J->L->base[slot]);
  TRef ref = emitir_raw(IRTG(IR_SLOAD, t), (int32_t)J->baseslot+slot,
                        IRSLOAD_TYPECHECK);
  if (irtype_ispri(t)) ref = TREF_PRI(t);
  J->base[slot] = ref;
  return ref;
}
#define getslot(J, s)   (J->base[(s)] ? J->base[(s)] : sload(J, (int32_t)(s)))
```

对少数需等解释器跑完慢路径或比较元方法才能确定真假/常量的指令，`lj_record_ins` 头部（`lj_record.c:2231-2277`）先消费上一步登记的 6 种 `PostProc`（`src/lj_jit.h:156-164`）：`LJ_POST_FIXCOMP` 依 `g->tmptv2` 真假修正比较快照 PC 并视需要翻转守卫；`LJ_POST_FIXGUARD`/`FIXGUARDSNAP` 翻转并提交待发守卫（后者微调快照布尔项）；`LJ_POST_FIXBOOL` 将乐观写入的 `TREF_TRUE` 回改为 `TREF_FALSE`；`LJ_POST_FIXCONST` 把栈结果常量化；`LJ_POST_FFRETRY` 抑制重试 Fast Function 的二次录制。凡有可见副作用的指令均置 `J->needsnap = 1`，在下一条字节码前自动拍下快照。

### 3.3 五类高频 Guard 发射与循环/递归展开解剖

Trace JIT 的语义正确性完全由 Guard 保证，核心守卫集中在五类路径：

1. **槽位类型与比较快照反向修补（`IR_SLOAD` 与 `rec_comp_fixup`）**：除 `sload` 的类型守卫外，比较字节码（`BC_ISLT`..`BC_ISNEP`，后必紧跟 `BC_JMP`）先由 `rec_comp_prep` 建立快照（避免与 GC 快照 `#0` 合并），按当前实值翻转比较算符确保守卫在热路径为真，再由 `rec_comp_fixup`（`lj_record.c:2200-2218`）把快照恢复地址直接改写为相反分支的目标 PC——未来 Guard 失败退出时，解释器或 Side Trace 直接从相反分支起跑，无需重判比较。
2. **表形状、数组边界与哈希常量槽（`rec_idx_key` 与 `lj_record_idx`）**：数组键 `k < t->asize` 经 `rec_idx_abc` 发射 `IR_ABC` 守卫，若命中数值循环标量演化缓存 `J->scev` 且 `stop + ofs < asize`，直接对循环不变量 `J->scev.stop` 设守卫，使后续 LICM 将越界检查彻底外提到循环头外；越界数字键发 `IR_ULE(asize, ikey)` 后转哈希段（非整型动态浮点键要求 `t->asize == 0`，否则报 `LJ_TRERR_NYITMIX`）。哈希段空时守卫 `hmask == 0`；对常量键（如 `t.status`）且槽号 ≤ 65,535 时先设回滚点 `rbref`、守卫 `IR_EQ(hmask, t->hmask)`，再用 `IR_HREFK` 将键锁定在固定 `Node` 偏移实现 O(1) 直访（若 Load Forwarding 消除了读操作，则 `lj_ir_rollback` 撤销多余的 `hmask` 守卫）。写入新键发 `IR_NEWREF`，并在开启 `LUAJIT_ENABLE_TABLE_BUMP` 时借 `J->rbchash` 反向增大 `BC_TNEW`/`BC_TDUP` 预分配容量并抛 `LJ_TRERR_RETRY`（设 `hotcount=1` 立即重录），消灭热循环动态扩容。
3. **元表与负向缓存守卫（`lj_record_mm_lookup`）**：普通表与 userdata 守卫 `IRFL_TAB_META == NULL` 或 `!= NULL`，存在元表则递归调 `lj_record_idx` 展平最多 `LJ_MAX_IDXCHAIN = 100` 层 `__index` 链；内建 `clib`/`string.buffer` 与 FFI `cdata` 按不可变元表常量化；凡写入可能命中快速元方法名的字符串键（`!nommstr`），同步发射 `IR_FSTORE` 清零 `IRFL_TAB_NOMM`。
4. **函数身份、`PROTO_CLC_POLY=3` 多态阈值与 Upvalue 别名（`rec_call_specialize` 与 `rec_upvalue`）**：`GCproto->flags` 高 3 位记录闭包创建次数（`PROTO_CLCOUNT = 0x20`，`PROTO_CLC_POLY = 3 * 0x20 = 0x60` [[15]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)）：

```c
/* LuaJIT/src/lj_record.c:797-809, 825-829 */
static TRef rec_call_specialize(jit_State *J, GCfunc *fn, TRef tr)
{
  TRef kfunc;
  if (isluafunc(fn)) {
    GCproto *pt = funcproto(fn);
    if (pt->flags >= PROTO_CLC_POLY) {  /* >= 3 个闭包：降级为原型字节码地址守卫 */
      TRef trpt = emitir(IRT(IR_FLOAD, IRT_PGC), tr, IRFL_FUNC_PC);
      emitir(IRTG(IR_EQ, IRT_PGC), trpt, lj_ir_kptr(J, proto_bc(pt)));
      (void)lj_ir_kgc(J, obj2gco(pt), IRT_PROTO);
      return tr;
    }
  }
  kfunc = lj_ir_kfunc(J, fn);
  emitir(IRTG(IR_EQ, IRT_FUNC), tr, kfunc);  /* 单态：守卫闭包指针本身 */
  return kfunc;
}
```

前 2 个闭包锁死 `GCfunc*` 以便 `rec_upvalue_constify` 折叠不可变上值（排除表、userdata、协程及大于 16 B 或带终结器的 `cdata` 防止内存滞留）；创建达 3 个后改守 `IRFL_FUNC_PC == proto_bc(pt)` 实现同原型多闭包共享轨迹。开放态上值（`IR_UREFO`）按是否在影子栈区间内发精确偏移相等或 `IR_UGT` 非别名守卫；关闭态上值发 `IR_UREFC` 并在写 GC 对象时补 `IR_OBAR` 屏障。

5. **数值循环、`pairs` 特化与三类递归**：`rec_for_check` 为变量步长发方向守卫并排除 NaN/0（防 `LJ_TRERR_GFAIL`），对 32 位整型窄化循环在头前发可外提溢出检查（`IR_ADDOV` 配 `IR_USE`）；`rec_isnext`/`rec_itern` 守卫 `FF_next` 并用 `IRCALL_lj_vm_next` 驱动双段遍历；递归调用在同原型深达 `recunroll=2` 时分别收尾为 `LJ_TRLINK_TAILREC`/`UPREC`/`DOWNREC`（非根迹调用深度触顶 `callunroll=3` 报 `LJ_TRERR_CUNROLL`，低帧返回发 `IR_RETF(pt, pc)`）。每条指令末尾统一检查 `maxrecord`（4,000 / OpenResty 16,000）与 `maxirconst`（500），超限即报 `LJ_TRERR_TRACEOV`。

---

## 4. Root Trace 原位 Patch、Side Trace 树、Trace Stitching 与缓存刷表

当录制抵达循环回边、已编译入口或不可录制 C 边界时，单条直线 IR 通过原位补丁、侧枝嫁接与续体拼接接入全机执行网络。

### 4.1 Root Trace 字节码原位改写与入口跳转

`trace_stop()`（`src/lj_trace.c:504-572`）借助 `src/lj_bc.h:229-235` 四条静态断言锁死的相邻偏移，直接原位覆写 `GCproto` 字节码，免去外部哈希查找 [[14]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)：

| 原始热字节码（`startins`） | `trace_stop` 改写后指令 | D 字段写入内容 | 连带动作与链表挂载 |
|---|---|---|---|
| `BC_FORL` | `BC_JFORL`（`+2`） | `traceno` | 同步将配对 `BC_FORI` 改写为 `BC_JFORI`；挂入 `pt->trace` 链表 |
| `BC_LOOP` | `BC_JLOOP`（`+2`） | `traceno` | 解释器命中即跳 `mcode`；挂入 `pt->trace` 链表 |
| `BC_ITERL` | `BC_JITERL`（`+2`） | `traceno` | 原位替换；挂入 `pt->trace` 链表 |
| `BC_FUNCF` | `BC_JFUNCF`（`+2`） | `traceno` | 栈检后直跳函数根迹；挂入 `pt->trace` 链表 |
| `BC_ITERN` / `BC_RET*` | `BC_JLOOP`（全指令覆写） | `A=snap[0].nslots, D=traceno` | `pairs` 与下递归借 `BC_JLOOP` 进入；挂入 `pt->trace` 链表 |

连带改写 `BC_FORI → BC_JFORI` 让后续进入数值循环在第 1 趟就由 `vm_x64.dasc:4601-4605` 读出 `traceno` 直落 `=>BC_JLOOP`。`BC_JLOOP`（`vm_x64.dasc:4749-4783`）查 `J->trace[RD]->mcode`，同步 `g->jit_base` 与 `g->tmpbuf.L`，压栈保存机器码专用 callee-save 寄存器（POSIX x64 为 `r12`/`r13`，Win64 含 `r12..r15` 与 `xmm6..xmm15`），随即 `jmp RD` 直入机器码。`trace_save()` 将 `GCtrace`、IR、快照头与映射压缩拷入一块紧凑堆内存（默认 LP64 GC64 下 `sizeof(GCtrace)` 为 120 B 且天然 8 B 对齐，120 IR + 24 K + 18 快照 + 140 映射的典型 Trace 仅 2,048 B，1,000 条 2,000.0 KiB，8,000 条 15.63 MiB）。

### 4.2 Side Trace 成长、`lj_asm_patchexit` 与 Trace Tree 止损

Guard 失败跳入出口桩并经 `lj_vm_exit_handler` 回调 `lj_trace_exit`（`src/lj_trace.c:891-979`）。`lj_snap_restore` 还原虚拟栈与被下沉对象（详见 [LJT-10](./10-allocation-sinking-snapshot-exit.md)）后：若为异常展开或 `HOOK_PROFILE` 直接退回解释器；若 GC 处于 `GCSatomic`/`GCSfinalize` 则推进 `lj_gc_step(L)` 且不计侧出口热度；否则调用 `trace_hotside`（`lj_trace.c:804-816`）：

```c
/* LuaJIT/src/lj_trace.c:804-816 */
static void trace_hotside(jit_State *J, const BCIns *pc)
{
  SnapShot *snap = &traceref(J, J->parent)->snap[J->exitno];
  if (!(J2G(J)->hookmask & (HOOK_GC|HOOK_VMEVENT)) &&
      isluafunc(curr_func(J->L)) &&
      snap->count != SNAPCOUNT_DONE &&
      ++snap->count >= J->param[JIT_P_hotexit]) {
    lj_assertJ(J->state == LJ_TRACE_IDLE, "hot side exit while recording");
    J->state = LJ_TRACE_START;
    lj_trace_ins(J, pc);
  }
}
```

同一出口累计达 `hotexit=10` 后，录制器以 `J->parent`/`J->exitno` 启动 Side Trace，`lj_record_setup` 置 `startins = BC_JMP` 并调 `lj_snap_replay` 继承父快照的 SSA 类型与寄存器状态。侧枝遇到已编译循环时由 `rec_loop_jit` 以 `LJ_TRLINK_ROOT` 尾跳汇回根迹；仅当 `exitno == 0` 且 `T->snap[0].nent == 0` 时保留 `J->startpc` 允许侧枝独立成环。

侧枝汇编完毕进入 `trace_stop` 的 `case BC_JMP:`（`lj_trace.c:533-550`）：

1. **原位机器码嫁接 `lj_asm_patchexit`**：x86-64（`src/lj_asm_x86.h:3127-3164`）临时放开 MCode 页写权限，越过头部 `vmstate` 与栈检查后借 `asm_x86_inslen` 逐条扫描父机器码，把所有指向 `exitstub_addr(J, exitno)` 的长条件跳转（`0f 8x rel32`）与尾跳改写为子迹相对位移，同时识别 `call lj_gc_step_jit` 后的 `pgc` 出口并跳过 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)；ARM64（`src/lj_asm_arm64.h:2047-2100`）扫描 `b.cc`/`b`/`cbz`/`tbz`（跳过前一条为 `ARM64_NOPATCH_GC_CHECK` 的 GC 退出）并改写长跳出口桩，再 `lj_mcode_sync` 刷指令缓存恢复 `W^X` [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)。
2. **封口挂链与双阀止损**：嫁接后将父快照置 `SNAPCOUNT_DONE = 255`，父根迹 `root->nchild++` 并头插 `root->nextside`。若某出口屡录屡败，当 `root->nchild >= maxside`（100）或 `snap->count >= hotexit + tryside = 14`（尝试 `10..13` 四次）时，`lj_record_setup` 在 `sidecheck:` 直接以 `LJ_TRLINK_INTERP` 终止并封口，将该出口永久交回解释器止损。

![Trace链接决策：回环、侧枝嫁接与跨C拼接分流](assets/08-trace-jit-hotcount-recording/fig-07.svg)

### 4.3 Trace Stitching：跨越不可录制 C / NYI 边界的续体拼接

LuaJIT 2.1 引入由 Cloudflare 赞助开发的 Trace Stitching，避免单次未录制 C/FF 调用作废整条热轨迹。在 `src/lj_ffrecord.c:109-188` 中，`recff_nyi` 通过四重校验后触发 `recff_stitch` [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)：前段 IR 数不少于 `minstitch + REF_BASE`（不足报 `LJ_TRERR_TRACEUV`；上游 `minstitch=0`，OpenResty 设 `3` 过滤碎片）；处于嵌套 Lua 帧（`J->framedepth > 0 && frame_islua`）；调用后非 `*M` 变参指令；且非 `error`/`debug.sethook`/`jit.flush`。

`recff_stitch` 在虚拟栈与影子栈的 C 帧下方插入 `lj_cont_stitch` 续体帧与前段 Trace 常量 `J->ktrace`，以 `LJ_TRLINK_STITCH` 结束前段 `#4` 并还原 Lua 栈。运行期 C 函数返回命中 `->cont_stitch`（`vm_x64.dasc:2376-2427`）：

```text
// LuaJIT/src/vm_x64.dasc:2403-2421
test TRACE:ITYPE, TRACE:ITYPE        // 取出栈上前段 Trace #4
jz ->cont_nop
movzx RBd, word TRACE:ITYPE->traceno // RB = #4.traceno
movzx RDd, word TRACE:ITYPE->link    // RD = #4.link
cmp RDd, RBd
je ->cont_nop                        // 自链 = 已拉黑，退解释器
test RDd, RDd
jne =>BC_JLOOP                       // 已有后段 #5，直接跳入 #5->mcode

mov [DISPATCH+DISPATCH_J(exitno)], RB
call extern lj_dispatch_stitch       // 首次返回：触发 lj_trace_stitch 录后段
jmp ->cont_nop
```

后段 `#5` 成功时 `trace_stop` 回填 `#4->link = 5` 实现后续零停顿衔接；失败则 `trace_abort` 置 `#4->link = #4->traceno` 自链拉黑。但若在 `pcall` 内部调用触发拼接的 C 函数，后段拼接迹从 `framedepth = 0` 重起、失去外层 `pcall` 帧感知，返回跨过 `pcall` 时会在 `lj_record_ret`（`lj_record.c:933-934`）报 `LJ_TRERR_NYIRETL`（NYI: return to lower frame）。

### 4.4 `maxtrace=1000` 全量刷表 `lj_trace_flushall()` 与 OpenResty 基线演进

`trace_findfree`（`lj_trace.c:61-79`）无空槽且触顶 `maxtrace`（或汇编报 `LJ_TRERR_MCODEAL` 触顶 `maxmcode`）时，上游不做 LRU 局部淘汰，直接调用 `lj_trace_flushall(L)`（`lj_trace.c:276-303`）：守卫非 `HOOK_GC` → 倒序反补全部 Root Trace 字节码并置 `T->traceno = T->link = 0`（断绝 `cont_stitch` 悬垂跳转）→ 清零 `J->penalty[64]` → `lj_mcode_free` 释放全部 MCode 页与 `exitstubgroup[16]` → 发送 `"flush"` VM 事件。刷表不会还原已被 `blacklist_pc` 改写为 `BC_ILOOP` 等的黑名单字节码，也不会主动重洗 `hotcount[]`。

![Trace Tree拓扑：根链、侧枝树、拼接与刷表域](assets/08-trace-jit-hotcount-recording/fig-08.svg)

上游默认值在现代多插件网关下极易反复刷表。对照两仓真实源码 diff，OpenResty `luajit2` 调整了五项核心基线：

| JIT 参数 / 源码常量 | 官方 LuaJIT 2.1 (`b82d612fe6`) | OpenResty `luajit2` (`v2.1-20261117`) | 调整倍率与工程动机 |
|---|---|---|---|
| `maxtrace` | 1,000 | 8,000 | 8.00×，消除多路由多插件周期性 `flushall` |
| `maxrecord` | 4,000 | 16,000 | 4.00×，防止深层内联请求链触顶 `TRACEOV` |
| `minstitch` | 0 | 3 | 0 → 3，拦截 0–2 条 IR 的碎片轨迹拼接 |
| `maxmcode` | 2,048 KiB（2 MiB） | 40,960 KiB（40 MiB） | 20.00×，匹配 8,000 条 Trace 原生码驻留 |
| 根迹展开内循环 IR 上限（`lj_record.c:650`） | 24 | 100 | 4.17×，允许外层热循环展开稍大短内循环 |
| JIT 退避 PRNG（`lj_jit.h:521`） | 复用 `g->prng` | 独立 `J->prng` | 隔离退避抖动与全局运行时随机数状态 |

8,000 条满载约占 15.63 MiB 元数据与 11–40 MiB MCode（受 x64 32 位跳转距离约束，见 [LJT-11](./11-linear-scan-regalloc-mcode.md)），容器内存紧张或高 Worker 密度场景可结合 `jit.v` 实测稳态 Trace 数按需收敛。

---

## 5. 典型故障与公开事故：Trace Stitching 饿死 GC、侧枝补丁活锁与回调重入

热度计数、原位补丁、侧枝嫁接与 Trace Stitching 在边界交叉耦合时，会诱发极难凭直觉复现的线上事故。以下拆解三起真实上游公开事故与一起按机制构造的多态刷表示意算例。

![四类Trace失效对比：触发链、源码缺口与修复边界](assets/08-trace-jit-hotcount-recording/fig-09.svg)

### 5.1 【公开事故】LuaJIT `#622`（2020）：Trace Stitching 成环与 `lj_asm_patchexit` 误补 GC 出口致无界内存泄漏

2020 年 9 月，`LuaJIT/LuaJIT#622` 报告了一起二十余行纯 Lua 即可复现的无界内存暴涨故障：死循环反复递归深拷贝单字段小表 `{F = function() end}`，内部用 `pairs` 与 `table.insert`/`table.remove` [[25]](https://github.com/LuaJIT/LuaJIT/issues/622)。

- **现象对比**：标准 Lua 5.1、LuaJIT 2.0.5 与 `luajit -joff` 内存稳定在 0.032–0.066 MiB；开启 LuaJIT 2.1 JIT 后内存飙升至 192 MiB 以上直至 `PANIC: not enough memory`，且仅生成寥寥数条 Trace、无全局变量泄漏。
- **根因（Mike Pall 剖析）**：`table.insert`/`table.remove` 触发 Trace Stitching 使多条 Trace 在机器码层首尾成环；带分配的 Trace 照常调用 `lj_gc_step_jit` 推进增量标记，但原子阶段 `GCSatomic` 无法在机器码内同步未物化对象，`asm_gc_check` 在返回值非零时故意从 exit 0 退回解释器。由于 exit 0 同时是头部常规守卫出口，常规退出满 10 次生成一条不回解释器的 Side Trace 后，旧版 `lj_asm_patchexit` 把跳往 exit 0 的全部条件跳转——连同 `asm_gc_check` 的 `jnz`——一并改嫁给了 Side Trace，导致 GC 永远卡死在 `GCSatomic` 门前无法回收临时表。
- **修复**：2020 年 9 月 27 日全架构合入 GC 出口豁免：x86-64（`lj_asm_x86.h:2830-2831, 3153-3160`）识别 `lj_gc_step_jit` 调用后的 `pgc` 跳转并跳过；ARM64（`lj_asm_arm64.h:2076-2077`）检测 `ARM64_NOPATCH_GC_CHECK` 跳过短跳与长跳桩补丁。

### 5.2 【公开事故】嵌入式 MIPSel / LuaJIT `#1000`（2023）：`BC_ITERN` 改写 `BC_JLOOP` 与侧枝补丁静默失配致 `pairs` 100% CPU 活锁

2023 年 5 月，32 位 MIPS（MIPSel）嵌入式项目升级 LuaJIT 2.1 后，生产程序在 `pairs()` 遍历表时随机卡死、单核 CPU 100% 满载（`LuaJIT#1000`，后与 `#1045` 联修）[[26]](https://github.com/LuaJIT/LuaJIT/issues/1000) [[27]](https://github.com/LuaJIT/LuaJIT/issues/1045)。

- **根因链条（`@corsix` 与 Mike Pall 定位）**：特化后的 `BC_ITERN` 被 `trace_stop` 覆写为 `BC_JLOOP`，且因首条即录（`LJ_TRACE_RECORD_1ST`），出口 1 还原给解释器的重启地址仍是这条 `BC_JLOOP` 本身。在旧版 MIPS 后端 `lj_asm_mips.h` 中，当父出口到子 Trace 超出短跳距离且 spare jump slot 用罄时，`lj_asm_patchexit` 静默跳过补丁直接返回，而父快照却已封口为 `SNAPCOUNT_DONE = 255`。结果 CPU 陷入零进展活锁：父 Trace 出口 1 退出 → 解释器落在 `BC_JLOOP` → 立即重进同一父 Trace → 再次出口 1 退出，单核 100% 空转。
- **修复**：2023 年 8 月 13 日，除修补 MIPS 长跳必挂外，Mike Pall 在通用 `lj_trace_exit`（`lj_trace.c:962-973`）加入强制前向进展机制：退出目标为 `BC_JLOOP` 且底层 `startins` 是 `BC_ITERN` 或 `BC_RET*` 时，非录制态返回魔数 `-17` 强制 `lj_vm_exit_interp` 按原始字节码静态执行一拍，录制态则借 `J->patchpc`/`trace_pendpatch` 临时反补一拍；同步根除了两天前报告的 `#1045`（退出至 JIT 化 `BC_RET*` 遇 `jit.flush()` 钩子触发 UAF）。

### 5.3 【公开事故】Tarantool / LuaJIT `#1429` 与 `#1434`（2026）：VM 事件回调触发 Trace Stitching 重入击穿录制帧链

2026 年 1–2 月，Tarantool 运行时团队 Sergey Kaplun（`@Buristan`）在 `LuaJIT#1429` 与 `#1434` 披露了 `jit.attach(cb, "trace")` 监控回调与 Trace Stitching/Side Trace 重入引发的状态损坏 [[29]](https://github.com/LuaJIT/LuaJIT/issues/1429) [[30]](https://github.com/LuaJIT/LuaJIT/issues/1434)。

- **事故机理**：在 `#1429` 中，自定义 `"trace"` VM 事件回调内部执行了另一段尾部带 Trace Stitching 的已编译函数；外层启动 Side Trace 进入回调后，内部函数返回命中 `->cont_stitch`，旧版 `lj_dispatch_stitch` 未检查 `HOOK_VMEVENT`，在事件回调嵌套帧上强启拼接录制，击穿帧链触发 `LuaJIT ASSERT lj_snap.c:140: snapshot_framelinks: broken frame chain`。随后 `#1434` 进一步证实，即使回调内仅发生普通 Side Exit，也会在 `trace_start` 期间污染录制语义并触发 `Trace/breakpoint trap`。
- **修复与同类边界对照**：2026 年 2 月 11 日提交 `ab834de` 联修两案，在 C 侧全部入口（`lj_dispatch_stitch`、`lj_dispatch_call`、`lj_trace_hot`、`trace_hotside`、`lj_trace_stitch`）统一守卫 `!(g->hookmask & HOOK_VMEVENT)`。作为同类拼接边界对照，同由 Tarantool 报告的 `LuaJIT#1173`（2024 年 3 月，提交 `302366a` [[28]](https://github.com/LuaJIT/LuaJIT/issues/1173)）指出：GC64（`baseslot = 2`）下拼接/侧枝返回到用满 249 局部槽的低帧时，`2 + 249 = 251 > LJ_MAX_JSLOTS(250)` 触发 `rec_check_slots: slot overflow`，修复即在 `lj_record.c:998` 增补 `1 + pt->framesize >= LJ_MAX_JSLOTS` 检查。

### 5.4 【示意】多态路由分支发散触发 `maxtrace=1000` 全量刷表与热身锯齿算例

以下为按机制构造的示意场景，数字为算例（全部计算由 `calc/08.py` 复算）：设单 Worker 边缘 API 网关承接 20,000 req/s，部署 40 条核心路由，每条路由含 4 种鉴权模式 × 7 种请求头/字段形状 = 28 条变体，总热路径 $`40 \times 28 = 1,120`$ 条。进程沿用上游默认参数（`maxtrace=1000`、`maxmcode=2048` KiB、`hotloop=56`、`hotexit=10`），微观参数设为：单迹均值 MCode 1,400 B、编译耗 CPU 0.35 ms；稳态机器码请求 32 μs（单核理论上限 31,250 req/s），解释/侧退出请求 115 μs（单笔多耗 83 μs）；每 18 秒流量轮动产出第 1,001 条路径触发刷表。

1. **`maxtrace` 先于 `maxmcode` 触顶**：1,000 条 Trace 仅占 MCode 1,367.2 KiB（全量 1,120 条也仅 1,531.2 KiB < 2,048 KiB），故第 1,001 条直接因 `trace_findfree() == 0` 触发 `lj_trace_flushall()`。
2. **每 18 秒周期隐性开销**：同步重编 1,000 条 Trace 耗 350.0 ms（若刷表后第 1 秒集中编 400 条，单秒即有 140.0 ms 事件循环被编译器抢占，拉高 P99）；重热期 40 条根迹退解释 $`40 \times 56 = 2,240`$ 次、960 条侧枝退解释 $`960 \times 10 = 9,600`$ 次，合计 11,840 笔请求多耗 982.72 ms。周期总附加开销 1,332.72 ms（对比正常业务 CPU 11,520.0 ms，CPU 膨胀 +11.57%），单核极限吞吐由 31,250 req/s 跌至 28,009 req/s（下降 10.37%）。
3. **收敛治理**：切至 OpenResty 基线（`maxtrace=8000`、`maxmcode=40960`、`minstitch=3`），入口归一化可选字段形状并复用路由闭包，稳态总 Trace 收敛在 300 条内，18 秒锯齿与首秒 140.0 ms 卡顿消失。

---

## 6. Trace JIT 热度、录制与侧枝树生产排障 Runbook

以下 12 条检查项覆盖 Trace JIT 热度触发、单步录制、侧枝树、拼接与缓存刷表的全链路诊断（线上观测工具深度用法详见 [LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md)）：

- [ ] **核查 `jit.v` 是否存在 `flush` 风暴**：用 `luajit -jv` 或 `require("jit.v").on(path)` 采样 5 分钟，统计 `[TRACE flush]` 频次；稳态下若仍周期性刷表，优先比对活跃 Trace 数与 `maxtrace`/`maxmcode` [[20]](https://luajit.org/running.html)。
- [ ] **对齐网关 `jit.opt.start` 生产基线**：使用上游默认值的多路由服务可在初始化阶段显式配置 `jit.opt.start("maxtrace=8000", "maxrecord=16000", "minstitch=3", "maxmcode=40960")`，并按容器内存配额复核总 MCode 占用 [[21]](https://luajit.org/ext_jit.html)。
- [ ] **巡检单根侧枝膨胀（`maxside` 与 `-> interpreter` 止损）**：在 `jit.v` 中统计同一父根的 `start <parent>/<exit>` 数量与 `-> interpreter` 行；单根超 20–30 条侧枝或触发 `maxside=100`/`tryside=4` 止损，宜将高熵多路 `if/elseif` 改为查表分发或按类型分桶。
- [ ] **排查热路径可变参函数 `BC_FUNCV` 漏触发**：确认无内嵌循环的高频纯函数为定参定义（`BC_FUNCF`），避免写成 `function handle(...)` 因缺失 `hotcall` 长期停留在解释器。
- [ ] **审计工厂闭包与 `PROTO_CLC_POLY=3` 单态污染**：将热请求路径中动态创建的无状态闭包提升为模块级常量函数，或改以显式参数传上下文，避免早期 Root Trace 锁死单个闭包导致持续 `IR_EQ(func)` 退出与 upvalue 滞留。
- [ ] **排查 `blacklisted` 与高频 `LLEAVE`/`LINNER` 中止**：在 `jit.v` 检索 `LJ_TRERR_BLACKL`（11 次 Abort 拉黑）及 `LLEAVE`/`LINNER`；若外层循环因低趟数内循环反复报 `LINNER`，评估内循环体量及是否采用放宽内循环 IR 阈值（100 条）的 `openresty/luajit2` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h)。
- [ ] **审查 `pcall` 边界内的 Trace Stitching**：在 `jit.dump("+b")` 定位同时出现 `-> stitch` 与 `NYI: return to lower frame`（`LJ_TRERR_NYIRETL`）的调用栈；将不可录制 C API 移出 `pcall` 热循环或改走 FFI（见 [LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md) 与 [LJT-20](./20-openresty-lua-resty-core-ffi.md)）。
- [ ] **核对 GC64 大函数 `framesize` 与 `LJ_MAX_JSLOTS=250` 余量**：用 `luajit -bl` 检查热点函数 `framesize`，避免单函数堆叠超 200 局部变量逼近 GC64 `2 + framesize < 250` 红线，并核实运行时已含 `#1173` 修复 `302366a`。
- [ ] **隔离自定义 `jit.attach` VM 事件回调**：线上挂接 `jit.attach(cb, "trace"|"record"|"texit")` 时保持探针极简、不调复杂业务函数，并确认 `libluajit` 已合入 2026 年 `ab834de`（`#1429`/`#1434`）的 `HOOK_VMEVENT` C 侧守卫。
- [ ] **用多进程样本识别 `hotcount[64]` 碰撞与预热方差**：性能回归按 Cloudflare/KCL 方法运行多组独立子进程；遇异常慢进程时比对 `jit.v` 根迹集合，核查 ASLR 与 256 B `hotcount` 碰撞是否引发不同稳态。
- [ ] **核验运行时已含 `#622` 与 `#1000` 补丁**：对长驻 OpenResty/Tarantool 或嵌入式 MIPS/ARM64 节点，核查 `libluajit` 已包含 `lj_asm_patchexit` 的 GC 出口豁免（`#622`）及 `lj_trace_exit` 的 `-17` 前向进展分发（`#1000`/`#1045`）。
- [ ] **防范启动期冷流量根迹污染**：若初始化自检逻辑会以非典型数据把业务公共函数跑过 56 趟/112 次调用，在切入正式流量前执行一次 `jit.flush()` 清理初始化期劣质根迹。

---

## 延伸阅读

- **后续内核篇章**：直线 IR 如何借双向数组完成在线 FOLD/CSE/DCE 与循环剥离，见 [LJT-09｜线性双向 SSA IR、FOLD/CSE/DCE、循环剥离与 LICM 优化](./09-ssa-ir-opt-fold-cse-loop.md)；临时对象下沉与 Side Exit 快照还原，见 [LJT-10｜Allocation Sinking 分配下沉、Snapshot 快照与 Side Exit 恢复](./10-allocation-sinking-snapshot-exit.md)；完整 NYI 清单与参数调优，见 [LJT-12｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md)。
- **兄弟书横向对照**：方法级分层 JIT 的 CFG 与去优化见[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)；CPython 3.15 解释器特化演进见[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)；多语言运行时抖动治理见[《SRE-Runtime》](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] Mike Pall. `src/lj_trace.c` — Trace 状态机、热点触发、原位 Patch、退避黑名单与全量刷表 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[2] Mike Pall. `src/lj_trace.h` — `TraceError` 枚举与 Trace 事件接口声明 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.h)

[3] Mike Pall. `src/lj_record.c` — 单步字节码录制器、`sload`、表/元表/闭包守卫与侧枝止损 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.c)

[4] Mike Pall. `src/lj_record.h` — `RecordIndex` 索引录制上下文与接口声明 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_record.h)

[5] Mike Pall. `src/lj_jit.h` — `JIT_PARAMDEF` 默认参数、`TraceState`、`PostProc`、`GCtrace` 与 `HotPenalty` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_jit.h)

[6] Mike Pall. `src/lj_dispatch.h` — 64 槽 `HotCount`、`HOTCOUNT_PCMASK`、`GG_DISP2HOT` 与 `GG_State` 布局 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.h)

[7] Mike Pall. `src/lj_dispatch.c` — `lj_dispatch_init_hotcount`、录制期双跳表覆写与 `lj_dispatch_stitch` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_dispatch.c)

[8] Mike Pall. `src/lj_ffrecord.c` — `recff_stitch` 续体压栈与 `recff_nyi` 拼接准入校验 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_ffrecord.c)

[9] Mike Pall. `src/lj_asm_x86.h` — x86-64 `lj_asm_patchexit` 条件跳转扫描与 `pgc` GC 出口豁免 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_x86.h)

[10] Mike Pall. `src/lj_asm_arm64.h` — ARM64 `lj_asm_patchexit` 分支补丁与 `ARM64_NOPATCH_GC_CHECK` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_asm_arm64.h)

[11] Mike Pall. `src/vm_x64.dasc` — x86-64 `hotloop`/`hotcall` 宏、`vm_record`、`cont_stitch` 与 `BC_JLOOP` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_x64.dasc)

[12] Mike Pall. `src/vm_arm64.dasc` — ARM64 `hotloop`/`hotcall` 宏、`vm_record` 与 `cont_stitch` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/vm_arm64.dasc)

[13] Mike Pall. `src/lj_traceerr.h` — 全量 `LJ_TRERR_*` Trace 中止原因定义 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_traceerr.h)

[14] Mike Pall. `src/lj_bc.h` — 循环/函数头字节码相邻偏移静态断言 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)

[15] Mike Pall. `src/lj_obj.h` — `GCproto` 标记位与 `PROTO_CLC_POLY` 多态闭包阈值 (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[16] Mike Pall. `src/lj_def.h` — `LJ_MAX_JSLOTS=250`、`LJ_MAX_IDXCHAIN=100` 与 `LJ_MAX_EXITSTUBGR=16` (`b82d612fe6`, 2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[17] OpenResty. `openresty/luajit2` `src/lj_jit.h` — 生产默认参数放宽与独立 `J->prng` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_jit.h)

[18] OpenResty. `openresty/luajit2` `src/lj_trace.c` — `J->prng` 初始化与 `LUA_USE_TRACE_LOGS` (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_trace.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_trace.c)

[19] OpenResty. `openresty/luajit2` `src/lj_record.c` — 根迹内循环展开阈值 24→100 与 `J->prng` 退避 (`v2.1-20261117`, 2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c)

[20] Mike Pall. Running LuaJIT — `-O` 优化参数与 `-jv`/`-jdump` 命令行文档 (2005–2026) [https://luajit.org/running.html](https://luajit.org/running.html)

[21] Mike Pall. `jit.*` Library — `jit.on`/`off`/`flush`/`opt.start`/`attach` 官方文档 (2005–2026) [https://luajit.org/ext_jit.html](https://luajit.org/ext_jit.html)

[22] Mike Pall. `lua-l`: LuaJIT 2.0 intellectual property disclosure and research opportunities (2009) [http://lua-users.org/lists/lua-l/2009-11/msg00089.html](http://lua-users.org/lists/lua-l/2009-11/msg00089.html)

[23] Javier Honduvilla Coto (Cloudflare Blog). LuaJIT Hacking: Getting `next()` out of the NYI list (2015) [https://blog.cloudflare.com/luajit-hacking-getting-next-out-of-the-nyi-list/](https://blog.cloudflare.com/luajit-hacking-getting-next-out-of-the-nyi-list/)

[24] Laurence Tratt (Cloudflare Blog / King's College London). More consistent LuaJIT performance (2018) [https://blog.cloudflare.com/more-consistent-luajit-performance/](https://blog.cloudflare.com/more-consistent-luajit-performance/)

[25] LuaJIT#622. Erratic memory consumption — Trace stitching loop & GC exit patching starvation (2020) [https://github.com/LuaJIT/LuaJIT/issues/622](https://github.com/LuaJIT/LuaJIT/issues/622)

[26] LuaJIT#1000. JIT bug: Stuck / hang / 100% CPU load in `pairs` on MIPSel (2023) [https://github.com/LuaJIT/LuaJIT/issues/1000](https://github.com/LuaJIT/LuaJIT/issues/1000)

[27] LuaJIT#1045. Use-after-free if a particularly sharp hook runs after trace exit onto JIT-compiled `BC_RET*` (2023) [https://github.com/LuaJIT/LuaJIT/issues/1045](https://github.com/LuaJIT/LuaJIT/issues/1045)

[28] Sergey Kaplun (Tarantool / LuaJIT#1173). GC64 mode may overflow the `LJ_MAX_JSLOTS` limit for a stitched trace (2024) [https://github.com/LuaJIT/LuaJIT/issues/1173](https://github.com/LuaJIT/LuaJIT/issues/1173)

[29] Sergey Kaplun (Tarantool / LuaJIT#1429). Forbid stitching to the VM event handlers (`ab834de`) (2026) [https://github.com/LuaJIT/LuaJIT/issues/1429](https://github.com/LuaJIT/LuaJIT/issues/1429)

[30] Sergey Kaplun (Tarantool / LuaJIT#1434). VM event (`trace start`) may corrupt recording semantics (2026) [https://github.com/LuaJIT/LuaJIT/issues/1434](https://github.com/LuaJIT/LuaJIT/issues/1434)

---

上一篇：[LJT-07｜字节码与 DynASM 解释器｜Lua/C API 虚拟栈、pcall/xpcall 错误传播与零开销异常展开](./07-lua-c-api-stack-pcall-exceptions.md) · [目录](./README.md) · 下一篇：[LJT-09｜Trace JIT 编译与机器码生成｜线性双向 SSA IR、FOLD/CSE/DCE、循环剥离与 LICM 优化](./09-ssa-ir-opt-fold-cse-loop.md)
