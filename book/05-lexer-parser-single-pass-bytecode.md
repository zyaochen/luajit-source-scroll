# LJT-05｜字节码与 DynASM 解释器｜单趟解析器、32 位定长寄存器字节码与 BCIns 编码

> 解释器分发有多快、Trace JIT 能否以零额外开销接入循环，早在源码变成指令的那一趟遍历里就已定局。LuaJIT 2.1 放弃抽象语法树（AST），用 `LexState` 与 `ExpDesc` 在单趟递归下降中直出 32 位定长、全字节对齐的 `BCIns` 寄存器字节码；同时把 200 局部变量、60 Upvalue、250 活跃槽、循环三态改写位与 `BCDUMP_F_FR2` 双槽帧契约一并刻进了虚拟机与 `.ljbc` 二进制格式。

## 导读 · 先给结论

将动态语言源码翻译为字节码，工程上分两条路线：一派先构 AST（甚至多级 IR）再逐趟优化发射；另一派承袭 Roberto Ierusalimschy 等人在 Lua 5.0 确立的单趟传统，不建 AST，边扫词法边经轻量表达式描述符直出指令 [[15]](https://www.lua.org/doc/jucs05.pdf)。LuaJIT 2.1 在此基础上重写了整套 32 位寄存器字节码，使其直接服务于手写 DynASM 汇编解释器与 Trace JIT。

对照官方 LuaJIT 2.1（commit `b82d612fe6`）与 OpenResty `openresty/luajit2`（`v2.1-20261117`）源码，核心结论如下：

- **无 AST 单趟直出，`ExpDesc` 消除冗余搬运**：`lj_lex.c` 仅保留 1 词素超前，关键字在启动时驻留并置 `s->reserved` 标记；`lj_parse.c` 借 16 类 `ExpDesc` 描述符推迟槽位定址（`VRELOCABLE` 原地改写 `A` 槽）并将跳转链嵌在未定址 `BC_JMP` 的 16 位 `D` 字段内，语句末尾立即复位 `freereg = nactvar` [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.h) [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.c) [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。
- **硬上限源自 8 位槽号与静态映射数组**：`LJ_MAX_LOCVAR`（200）、`LJ_MAX_UPVAL`（60，可编译期调至 127）与 `LJ_MAX_SLOTS`（250）为临时表达式与 `LJ_FR2` 双槽帧预留 50 槽余量；`vhash[32]`（按 `sid & 31`）在 200 变量满载时均摊链长 6.25，比线性扫描减少 93.75% 比较；`fs_finish` 单次连续分配 `GCproto`（120 指令典型原型在 GC64 下占 1,008 B，较非 GC64 的 904 B 增 11.50%）[[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h) [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h) [[27]](https://github.com/LuaJIT/LuaJIT/issues/1150)。
- **全字节对齐 32 位 `BCIns` 与 104 条操作码**：对比 Lua 5.1 的 `OP:6 + A:8 + C:9 + B:9` 跨字节位域，LuaJIT 采用 `B:8|C:8|A:8|OP:8`（ABC，36 条，34.62%）与 `D:16|A:8|OP:8`（AD，68 条，65.38%），总计 104 条（含 2026 年自 v3.0 回移的 7 条位运算指令），实现零移位解码并将常量分流静态编入操作码 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h) [[16]](https://www.lua.org/source/5.1/lopcodes.h.html) [[29]](https://github.com/LuaJIT/LuaJIT/issues/1476)。
- **模板表 `BC_TDUP` 与循环三态指令把优化前移**：含常量键或字符串键的表构造器生成原型级模板表并发射 `BC_TDUP`，16 个常量字段从 33 条指令（132 B）压至 1 条（4 B），指令数减少 96.97%；`FORL`/`ITERL`/`LOOP` 与 `FUNCF`/`FUNCV` 在枚举中锁死 `+1`（黑名单 `I*`）与 `+2`（JIT 入口 `J*`）偏移，供 Trace JIT 单字节接管 [[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)。
- **`.ljbc` 的 ULEB128 压缩与 `BCDUMP_F_FR2` 安全边界**：`.ljbc` 以 `0x1b 'L' 'J'` 和版本 2 起头，33 位 ULEB128 将 0..63 小整数压至 1 B（省 87.50%），strip 再省 27.81%；`BCDUMP_F_FR2`（`0x08`）严格隔离 GC64 与非 GC64 产物，跨平台构建走 `luajit -bW/-bX -d`；不可信输入一律以 `load(src, name, "t")` 阻断字节码加载 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcdump.h) [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcwrite.c) [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcread.c) [[19]](https://luajit.org/faq.html) [[28]](https://github.com/LuaJIT/LuaJIT/issues/1453)。

![字节码四代演进：字节对齐指令与交叉FR2兼容](assets/05-lexer-parser-single-pass-bytecode/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | 无 AST 单趟词法扫描、`ExpDesc` 延迟发射与跳转回填链 | `lj_lex.h`、`lj_lex.c`、`lj_parse.c` | `fig-02`、`fig-03` |
| 第 2 章 | `FuncState` 寄存器分配、硬上限边界与 `GCproto` 连续布局 | `lj_def.h`、`lj_obj.h`、`lj_parse.c` | `fig-04` |
| 第 3 章 | 32 位 `BCIns` 双格式、104 条指令、`BC_TDUP` 与循环三态改写 | `lj_bc.h`、`lj_bc.c`、`lj_trace.c`、`jit/bc.lua` | `fig-05`、`fig-06`、`fig-07` |
| 第 4 章 | `.ljbc` 预编译格式、ULEB128、`BCDUMP_F_FR2` 与安全加载边界 | `lj_bcdump.h`、`lj_bcwrite.c`、`lj_bcread.c`、`jit/bcsave.lua` | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 215 规则路由脚本四重硬上限示意算例 | Tarantool `#6227`、Defold `#725/#993`、Neovim `#1348` | `fig-09` |
| 第 6 章 | 12 条字节码编译、预编译分发与安全加载 Runbook 清单 | 编译上限、`-bW/-bX/-d`、`mode="t"`、CI 断言巡检 | 12 条检查项 |

---

## 1. 无 AST 单趟解析器：从字符流到 `ExpDesc` 延迟发射

传统编译器将词法、语法树构造、语义分析与代码生成拆成多趟流水线；LuaJIT 2.1 把整条前端压缩为单趟递归下降：字符流只扫一遍，内存中零 AST 节点分配，连未定址跳转链表都借用字节码数组自身的 16 位空洞存放 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c) [[15]](https://www.lua.org/doc/jucs05.pdf)。这套设计带来极低的编译延迟与零语法树 GC 压力，也把词法规则与代码生成契约紧密锁在 `lj_lex.c` 与 `lj_parse.c` 之中。

### 1.1 `lj_lex.c` 词法器：单词素超前、保留字驻留与文件头安全闸

`LexState`（`src/lj_lex.h:61-89`）是前端唯一跨嵌套函数共享的顶层状态 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.h)。因为 Lua 语法几乎满足 LL(1)，词法器不生成词素数组，只保存当前词素 `tok`/`tokval` 与单个超前词素 `lookahead`/`lookaheadval`。仅少数歧义点调用 `lj_lex_lookahead(ls)`：一是 `expr_table` 区分 `{ key = val }` 具名字段与位置元素（`src/lj_parse.c:1880`），二是识别 2026 年自 v3.0 回移植的软关键字 `const`、`continue` 以及 Lua 5.1 模式下的 `goto`（`src/lj_parse.c:3040-3074`），既引入新语义又保住旧脚本将其用作变量名的兼容性 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c) [[29]](https://github.com/LuaJIT/LuaJIT/issues/1476)。

在关键字识别上，`lj_lex_init`（`src/lj_lex.c:602-610`）在虚拟机初始化时将 `TKDEF` 中全部 `TK_RESERVED` 个保留字驻留进全局字符串表，调 `fixstring(s)` 锁定永不回收，并置 1 起始编号 `s->reserved = (uint8_t)(i + 1)` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.c)。此后 `lex_scan` 读完标识符并驻留为 `GCstr *s`，仅凭 `if (s->reserved > 0) return TK_OFS + s->reserved;` 单字节读取即完成保留字判定，零字符串比较。

流式扫描与字面量构造复用内嵌 `SBuf sb` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.c)：

- **零拷贝缓冲游标**：`lex_next` 内联检查 `ls->p < ls->pe`，耗尽当前块才走 `LJ_NOINLINE` 的 `lex_more` 触发 `lua_Reader` 回调。
- **数值与 FFI 常量扫描**：`lex_number`（`src/lj_lex.c:95-143`）剥离下划线 `_`、支持 `0x...p...` 十六进制浮点，调 `lj_strscan_scan` 按架构数模产出 `STRSCAN_INT`（`LJ_DUALNUM=1`）或 `STRSCAN_NUM`；开启 `LJ_HASFFI` 时还直认 `LL`/`ULL` 与虚数 `i` 后缀，分配 `GCcdata` 并借 `lj_parse_keepcdata` 锚定进 `fs->kt` 防 GC 回收。
- **字符串转义与行号指令**：`lex_string` 支持 `\xXX`、`\u{...}`（校验 `< 0x110000` 并拒绝 `0xd800..0xdfff` 代理区）和 `\z`；长注释每次换行即 `lj_buf_reset` 避免胀大缓冲；`lex_linedir`（`src/lj_lex.c:300-341`）支持 `#<line> ["chunk"]` 行号重写，受字节码格式限制每个原型仅记最终 `chunkname` 与最小/最大行号包络。

入口函数 `lj_lex_setup`（`src/lj_lex.c:526-539`）内置一道针对魔数绕过的安全闸门：

```c
/* LuaJIT/src/lj_lex.c:526-539 */
if (ls->c == LUA_SIGNATURE[0]) {  /* Bytecode dump. */
  if (header) {
    setstrV(L, L->top++, lj_err_str(L, LJ_ERR_BCBAD));
    lj_err_throw(L, LUA_ERRSYNTAX);
  }
  return 1;
}
```

部分宿主仅靠检测脚本首字节是否为 `0x1b`（`LUA_SIGNATURE[0]`）拦截二进制字节码。若跳过 UTF-8 BOM（`0xef 0xbb 0xbf`）或 POSIX `#!` 行（置 `header = 1`）后仍放行紧随其后的 `0x1b`，首字节过滤便形同虚设。因此 `lj_lex_setup` 对任何附加头之后的 `0x1b` 一律抛出 `cannot load malformed bytecode` 并拒绝回显 `chunkname` [[2]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.c)。

![单趟解析时序：词法扫描经ExpDesc直出GCproto](assets/05-lexer-parser-single-pass-bytecode/fig-02.svg)

### 1.2 `ExpDesc` 表达式描述符：用 16 种延迟态消除冗余 `MOV`

无 AST 解析器如何避免先算进临时槽再多发一条 `BC_MOV` 搬运？关键在于 C 栈上 24 字节的轻量结构体 `ExpDesc`（`src/lj_parse.c:34-69`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)：

```c
/* LuaJIT/src/lj_parse.c:34-69 */
typedef enum {
  VKNIL, VKFALSE, VKTRUE, VKSTR, VKNUM, VKLAST = VKNUM,
  VKCDATA,
  VLOCAL, VUPVAL, VGLOBAL, VINDEXED,
  VJMP, VRELOCABLE, VNONRELOC, VCALL, VCALLNAV, VVOID
} ExpKind;

typedef struct ExpDesc {
  union {
    struct { uint32_t info; uint32_t aux; } s;
    TValue nval;
    GCstr *sval;
  } u;
  ExpKind k;
  BCPos t;  /* True condition jump list. */
  BCPos f;  /* False condition jump list. */
} ExpDesc;
```

16 种 `ExpKind` 构成从抽象字面量到物理槽位的延迟物化链（`src/lj_parse.c`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)：

1. **纯常量态（`VKNIL` .. `VKNUM`）与常量折叠**：字面量滞留在 `u.nval` 或 `u.sval`，零指令发射。遇二元算术或位运算时，`foldarith`（`src/lj_parse.c:804-822`）与 `foldbitop`（`src/lj_parse.c:825-842`）在编译期直接折叠覆盖 `e1->u.nval`；其中 `foldarith` 显式校验 `if (tvisnan(&o) || tvismzero(&o)) return 0;`，拒绝把 `NaN`（如 `0/0`）和 `-0.0` 折叠进常量池，避免 `-0.0` 在 `fs->kt` 与 `+0.0` 哈希碰撞。
2. **延迟引用态（`VLOCAL` / `VUPVAL` / `VGLOBAL` / `VINDEXED`）**：解析 `t.foo` 或 `a[3]` 时，`expr_index`（`src/lj_parse.c:1793-1822`）把表槽存进 `info`，键分类压缩进 `aux`：`0..255` 表示动态键寄存器、`256..511` 表示无符号字节常量键（对应 `TGETB`/`TSETB`）、`-256..-1`（即 `~idx`）表示前 256 个字符串常量（对应 `TGETS`/`TSETS`）。读写两条语法路径共用同一描述符，等上层确认左侧赋值还是右侧取值后再发射 `TSET*` 或 `TGET*`。
3. **待定目标态 `VRELOCABLE`**：`expr_discharge`（`src/lj_parse.c:469-499`）把 `VUPVAL`/`VGLOBAL`/`VINDEXED` 发射为 `UGET`/`GGET`/`TGET*` 时，先留空目标 `A = 0` 并置 `VRELOCABLE`、`info = pc`。一旦外层 `expr_toreg_nobranch`（`src/lj_parse.c:564-566`）得知目标局部槽号 `reg`，仅需 `setbc_a(bcptr(fs, e), reg)` 原地回填 `A` 槽，省掉多余 `BC_MOV`。
4. **已落槽 `VNONRELOC` 与多返回 `VCALL`/`VCALLNAV`**：`VLOCAL` 零指令直转 `VNONRELOC`；函数调用发射 `BC_CALL` 后停留 `VCALL`，待外层确定返回值个数（丢弃填 `B = 1`、单值填 `B = 2`、多重赋值由 `assign_adjust` 填 `B = extra + 1`、变长透传填 `B = 0`）再一次性回写 `B` 字段。

字符串拼接 `a .. b .. c .. d` 同样受益于 `VRELOCABLE`：右结合的 `bcemit_binop`（`src/lj_parse.c:979-993`）一旦发现右操作数已是 `VRELOCABLE` 且指令为 `BC_CAT`，直接调 `setbc_b` 把起始槽向左扩 1 格，把整串拼接合并成单条 `BC_CAT A, B, C`，一次性按总长分配目标 `GCstr`。

![ExpDesc状态迁移：延迟发射消除冗余MOV指令](assets/05-lexer-parser-single-pass-bytecode/fig-03.svg)

### 1.3 原地回填跳转链：零堆分配编译 `and` / `or` / `if` / `goto`

单趟解析遇 `if a and b or c then` 时，跳转目标 PC 尚不可知。LuaJIT 把侵入式链表直接编进尚未定址的 `BC_JMP` 16 位 `D` 字段里（存放到下一条同类跳转的相对偏移，链尾为 `NO_JMP = ~0u`），零堆分配 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。每个 `ExpDesc` 持 `t`/`f` 两条链头，`FuncState` 持 `jpc`（悬空待指向下一条新指令的链头）与 `lasttarget`（最近跳转落点 PC）：

- **条件取反仅翻 1 比特**：`src/lj_bc.h:216-223` 用静态断言锁死互补比较指令最低位相反（`BC_ISEQV ^ 1 == BC_ISNEV`、`BC_ISLT ^ 1 == BC_ISGE`），`invertcond` 执行 `setbc_op(ip, bc_op(*ip) ^ 1)` 即完成条件取反 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)。
- **短路求值与指令降级**：`bcemit_branch` 为 `a or b` 发射 `BC_ISTC NO_REG, src` 配 `BC_JMP`；回填阶段 `jmp_patchtestreg`（`src/lj_parse.c:304-327`）若收到有效目标槽 `reg` 且 `reg != src` 则写入 `A = reg` 完成条件拷贝；若为纯分支测试（`reg == NO_REG`）或源目标重合，原地将 `ISTC`/`ISFC` 降级为不写槽的 `IST`/`ISF`。
- **窥孔安全栅 `lasttarget`**：`bcemit_nil`（`src/lj_parse.c:502-535`）仅在 `fs->pc > fs->lasttarget` 时把相邻 `KPRI nil`/`KNIL` 合并为单条 `KNIL`，确保跳转目标不被错误并入前驱指令。
- **`BC_UCLO` 自动升级**：`goto`/`break`/`continue` 复用 `ls->vstack` 记录待解跳点；一旦退出含逃逸 Upvalue 的块（`FSCOPE_UPVAL`），`gola_close`（`src/lj_parse.c:1319-1334`）原地把 `BC_JMP` 升级为 `BC_UCLO`，保证任何跳转出口均关闭开放 Upvalue。

---

## 2. `FuncState` 寄存器分配、解析硬上限与 `GCproto` 连续布局

`FuncState`（`src/lj_parse.c:141-164`）承载单个函数编译期的虚拟寄存器分配、常量去重与作用域跟踪，并在收尾时将零散状态一次打包进紧凑的 `GCproto` 对象 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。

### 2.1 栈式线性分配、`vhash[32]` 与四道硬上限

LuaJIT 虚拟寄存器即协程帧内的 8 B `TValue` 槽位。`FuncState` 不用图着色，仅靠三个单调游标线性分配（`src/lj_parse.c:398-429`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)：

- `nactvar`：当前活跃形参与局部变量数，占 `0 .. nactvar - 1`；
- `freereg`：首个空闲临时槽，满足 `nactvar <= freereg <= framesize`；表达式按需 `bcreg_reserve`、后进先出 `bcreg_free`，每条语句结束由 `parse_chunk:3095` 强制复位 `freereg = nactvar`；
- `framesize`：全函数栈槽高水位（初始 1），`bcreg_bump` 触及 `LJ_MAX_SLOTS`（250）时抛出 `function or expression too complex`（`LJ_ERR_XSLOTS`）。

并行赋值 `t[i], t, i = 1, 2, 3` 存在写后读（WAR）冒险：`assign_hazard`（`src/lj_parse.c:2464-2486`）递归收集左侧变量时扫描已有 `VINDEXED` 节点，若表槽或键槽与靠后局部变量冲突，立即插发 `BC_MOV tmp, reg` 拷往 `freereg` 并重命名，零额外趟次保住并行语义 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。

标识符作用域查找在现代 LuaJIT 2.1 中由 `LexState.vhash[32]` 哈希锚点表加速（`src/lj_lex.h:47, 88`），`var_hash` 取字符串不可变序列号 `name->sid & 31`（规避随机化 `name->hash`）[[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.h)。满载 200 个局部变量时，线性倒序查找平均需 100 次比较，而 32 桶均摊链长仅 6.25，比较次数减少 93.75%。

源码 `src/lj_def.h:64-70` 与 `src/lj_parse.c:130` 锁死的六项编译上限如下 [[9]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)：

| 宏常量 | 默认值 | 报错原文（`lj_errmsg.h`） | 物理成因与工程边界 |
|---|---|---|---|
| `LJ_MAX_LOCVAR` | 200 | `... has more than 200 local variables` | 8 位寄存器上限 255；`varmap[200]` 占 400 B，预留 50 槽给表达式与帧头 |
| `LJ_MAX_UPVAL` | 60 | `... has more than 60 upvalues` | `uvmap[60]`+`uvtmp[60]` 占 240 B；`LuaJIT#1150` 确认改源码最高可至 127 [[27]](https://github.com/LuaJIT/LuaJIT/issues/1150) |
| `LJ_MAX_SLOTS` | 250 | `function or expression too complex` | 8 位槽号留 5 哨兵（含 `NO_REG=255`），与 JIT `LJ_MAX_JSLOTS=250` 对齐 |
| `LJ_MAX_XLEVEL` | 200 | `... has more than 200 syntax levels` | 限制 C 递归下降深度，防止深层嵌套击穿宿主机线程栈 |
| `LJ_MAX_VSTACK` | 65,476 | `chunk has more than 65476 local variables` | `65536 - LJ_MAX_UPVAL`；`VarIndex` 为 `uint16_t`，高 60 编码留给外层 Upvalue |
| `LJ_MAX_BCINS` | 67,108,864 | `... has more than ... bytecode instructions` | $`2^{26}`$ 条；但单条分支受 16 位 `D` 限跨度 `[-32768, +32767]`（报 `control structure too long`） |

`LJ_MAX_SLOTS - LJ_MAX_LOCVAR = 50` 这 50 槽余量在 GC64（`LJ_FR2 = 1`）下消耗更快：每次函数调用多占 1 槽帧头，泛型 `for k, v in pairs(t)` 除 3 个隐藏槽（`gen`/`state`/`ctl`）外，`parse_for_iter:2935` 在 `base = freereg + 3` 处额外预留 `3 + ls->fr2` 迭代器调用槽（与从 `base` 起排布的 2 个可见槽 `k`/`v` 复用同一槽区），合计占 7 槽（非 GC64 为 6 槽）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。生产中如 `mpeterv/luacheck#63` 披露的 `function at line ___ has more than 60 upvalues` 亦极常见——模块顶部把数十个标准库函数平铺写成 `local` 别名，单个路由或校验函数稍一引用就会踩穿 60 上限（Lua 5.2/5.3 为 255，LuaJIT 维持 60）[[30]](https://github.com/mpeterv/luacheck/issues/63)。

### 2.2 一表双用的 `fs->kt`、双阶段 Upvalue 与 `fs_fixup_ret`

单趟解析用锚定在 `L->top` 的普通 Lua 表 `fs->kt` 同时承担「常量去重」与「防 GC 回收」两重角色（`src/lj_parse.c:220-267`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)：

```c
/* LuaJIT/src/lj_parse.c:220-234 */
#define tvhaskslot(o)  ((o)->u32.hi == 0)
#define tvkslot(o)     ((o)->u32.lo)

static BCReg const_num(FuncState *fs, ExpDesc *e) {
  TValue *o = lj_tab_set(fs->L, fs->kt, &e->u.nval);
  if (tvhaskslot(o)) return tvkslot(o);
  o->u64 = fs->nkn;
  return fs->nkn++;
}
```

词法器扫到标识符时，`lj_parse_keepstr` 将其写入 `fs->kt` 并填布尔 `true`（高 32 位为 `LJ_TTRUE`，非 0）；若该串仅作变量名未进常量池，便始终保持 `true`。只有真被 `const_str`/`const_gc`/`const_num` 收入常量池时才写 `o->u64 = slot`，令 `u32.hi == 0`，供 `tvhaskslot` 精准甄别与去重。

单趟解析还存在两处「前文未知后文」的盲区，均由收尾补丁化解：

1. **双阶段 Upvalue 不可变标记（`fs_fixup_uv1` + `fs_fixup_uv2`）**：子函数结束时并不知道父函数后半段是否还会改写被捕获局部变量。`fs_fixup_uv1` 先将 `uvtmp[]` 里的 `vstack` 下标拷入子原型 `pt->uv`；待父函数全篇扫完，所有被赋值的变量均已打上 `VSTACK_VAR_RW`，父函数在 `fs_fixup_k` 遍历到子原型常量时调 `fs_fixup_uv2`（`src/lj_parse.c:1488-1502`），将未写过的局部变量标为 `PROTO_UV_LOCAL | PROTO_UV_IMMUTABLE`（`0x8000 | 0x4000`），允许后续 Trace JIT 将其折叠为编译期常量 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。
2. **闭包前提前返回补写 `BC_UCLO`（`fs_fixup_ret`）**：若函数前半段已有 `return`，后半段才出现 `BC_FNEW` 定义闭包，`proto_finish` 会置 `PROTO_FIXUP_RETURN`；收尾 `fs_fixup_ret`（`src/lj_parse.c:1681-1703`）把首条 `BC_FNEW` 之前的 `RET*`/`CALLT`/`CALLMT` 拷至函数末尾，原位置换为 `BC_UCLO 0, offset`，在不扰动既有跳转偏移的前提下补齐 Upvalue 关闭。

### 2.3 `fs_finish` 单次连续分配与 `GCproto` 字节核算

函数收尾时，`fs_finish`（`src/lj_parse.c:1707-1753`）按一次连续内存算式调用单次 `lj_mem_newgco(L, sizept)` 打包全部附属区 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)：

$$
\text{ofsk} = \text{align}_8\Big(\text{sizeof}(\text{GCproto}) + N_{\text{bc}}\cdot 4 + N_{\text{kgc}}\cdot \text{sizeof}(\text{GCRef})\Big)
$$

$$
\text{sizept} = \text{ofsk} + N_{\text{kn}}\cdot 8 + 2\cdot\big((N_{\text{uv}} + 1) \mathbin{\&} \sim 1\big) + \text{size}_{\text{lineinfo}} + \text{size}_{\text{varinfo}}
$$

这一连续布局有三处精巧压缩：（1）`pt->k` 指向偏移 `ofsk` 中点，正向索引 `kidx` 读 8 B 对齐数值 `TValue`，负向索引 `~kidx` 读 `GCRef`，GC 标记阶段单向扫 `sizekgc` 槽即可跳过全部纯数值常量 [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)；（2）`lineinfo` 按源码跨度 `numline` 自适应取 1 B（`< 256` 行）、2 B（`< 65,536` 行）或 4 B/指令，常规小函数较 4 B 定长省 75.00%；（3）`varinfo` 用 ULEB128 差分编码 `[startpc - lastpc, endpc - startpc]`。

按 `src/lj_obj.h:372-396` 对齐核算，`sizeof(GCproto)` 在 GC64 下为 104 B（含 `unused_gc64` 与 4 B 填充锁死 `gclist` 在偏移 24），非 GC64 为 64 B [[10]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)。以 120 条有效指令（含 `bc[0]` 函数头共 `sizebc = 121`）、16 个 GC 常量、8 个数值常量、4 个 Upvalue、80 行跨度与 96 B `varinfo` 为算例：

| 内存分区 | GC64 占用 | 非 GC64 占用 | 说明 |
|---|---|---|---|
| `GCproto` 固定头 | 104 B | 64 B | GC64 含 8 B `GCRef`/`MRef` 与对齐填充 |
| `BCIns[121]` 指令区 | 484 B | 484 B | 含 `bc[0]`（`FUNCF`/`FUNCV`）与 120 条正文 |
| `GCRef[16]` 负向常量区 | 128 B | 64 B | `sizeof(GCRef)` 为 8 B（GC64）或 4 B |
| `ofsk` 8 字节对齐缝隙 | 4 B | 4 B | `fs_finish:1737` 显式清零消未初始化读 |
| `TValue[8]` 正向数值池 | 64 B | 64 B | 8 B 标量数值槽，两种模式一致 |
| `uint16_t uv[4]` 描述区 | 8 B | 8 B | 按偶数向上对齐 `((sizeuv+1)&~1)*2` |
| `lineinfo`(1 B/ins) + `varinfo` | 216 B | 216 B | 120 B 行号表（较 480 B 省 75.00%）+ 96 B 变量表 |
| 单块连续总计 `sizept` | 1,008 B | 904 B | GC64 净增 +104 B（+11.50%） |

![栈帧槽位与GCproto连续布局：250槽与双方向常量池](assets/05-lexer-parser-single-pass-bytecode/fig-04.svg)

---

## 3. 32 位定长 `BCIns` 编码、104 条指令集、`BC_TDUP` 与循环三态改写

LuaJIT 2.0 相对 Lua 5.1 最深远的底层改造，落在彻底重写的 32 位指令编码格式上。整套格式同时对齐两个下游消费者：手写 DynASM 汇编解释器追求零移位解码，Trace JIT 追求原地单字节接管循环入口。

### 3.1 全字节对齐 `BCIns`（ABC / AD 双格式）对比标准 Lua 5.1

标准 Lua 5.1（`lopcodes.h`）将 32 位指令切为 6 位 `OP`（最多 64 条，定义 38 条）、8 位 `A`、9 位 `C` 与 9 位 `B`，以 `B`/`C` 最高位（`BITRK = 256`）区分寄存器与常量 `RK(x)`，另配 18 位 `Bx`（`0..262,143`）与偏置 `131,071` 的 `sBx` [[16]](https://www.lua.org/source/5.1/lopcodes.h.html)。在汇编解释器里，6/9 位跨字节字段每次解码都要反复移位与掩码，且每条算术指令运行期都要测试 `BITRK` 分支。

LuaJIT 2.1（`src/lj_bc.h:12-58`）将四个字段严格对齐字节与半字边界，仅留主机字节序双格式 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)：

```text
MSB                                LSB
+--------+--------+--------+--------+
|   B    |   C    |   A    |   OP   |  Format ABC (36 ops, 34.62%)
+--------+--------+--------+--------+
|        D        |   A    |   OP   |  Format AD  (68 ops, 65.38%)
+--------+--------+--------+--------+
  31..24   23..16   15..8    7..0
```

全字节对齐换来三项直接收益：（1）`OP` 扩至 8 位（容 256 条，现 `BC__MAX = 104`），把操作数类型直接静态编码进指令名——算术拆为 `ADDVN`/`ADDNV`/`ADDVV`，比较拆为 `ISEQV`/`ISEQS`/`ISEQN`/`ISEQP`，表访问拆为 `TGETV`/`TGETS`/`TGETB`，消除运行期 `RK(x)` 分支；（2）`setbc_op`/`a`/`c`/`b` 与 `setbc_d` 直接按单字节或 `uint16_t` 读写，x86-64/ARM64 解释器一条字节加载即可解出字段；（3）相对跳转 `J` 用 16 位无符号偏置 `BCBIAS_J = 0x8000`（32,768），覆盖 `[-32,768, +32,767]` 条指令窗口。

相应边界同样明确：单函数 GC 常量与数值常量各上限 65,536（16 位 `D`），ABC 指令里的 8 位 `C` 仅直址前 256 个常量（超出时 `bcemit_arith` 或 `bcemit_method` 自动回退为先发 `KNUM`/`KSTR` 再发 `ADDVV`/`TGETV`），且跳转跨度较 Lua 5.1 的 ±131,071 缩窄至 ±32K。

![32位BCIns编码剖面：字节对齐双格式对比Lua5.1](assets/05-lexer-parser-single-pass-bytecode/fig-05.svg)

### 3.2 104 条操作码全景与静态次序契约

对照 `src/lj_bc.h:71-238` 与 `src/lj_bc.c`（由 `buildvm` 生成 16 位元数据表 `lj_bc_mode[]`，压缩 `Amode`:3、`Bmode`:4、`Cmode/Dmode`:4 与元方法号 `MMS`:5），LuaJIT 2.1（`b82d612fe6`）含 104 条字节码——在传统 97 条基础上，2026 年 6 月 Mike Pall 为自举 v3.0 将 7 条位运算指令向后移植进 v2.1 [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h) [[5]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.c) [[29]](https://github.com/LuaJIT/LuaJIT/issues/1476)：

| 指令家族 | 枚举范围 | 数量 | 格式 | 代表指令与职责 |
|---|---|---|---|---|
| 比较与条件测试 | 0 .. 17 | 18 | AD | `ISLT`/`ISGE`/`ISLE`/`ISGT`、`ISEQV/S/N/P`、`ISNEV/S/N/P`、`ISTC`/`ISFC`/`IST`/`ISF`、`ISTYPE`/`ISNUM` |
| 一元运算 | 18 .. 21 | 4 | AD | `MOV`、`NOT`、`UNM`、`LEN` |
| 二元算术与拼接 | 22 .. 38 | 17 | ABC | `ADD/SUB/MUL/DIV/MOD` × `{VN, NV, VV}`（15 条）+ `POW` + `CAT` |
| 常量加载 | 39 .. 44 | 6 | AD | `KSTR`、`KCDATA`、`KSHORT`、`KNUM`、`KPRI`、`KNIL` |
| Upvalue 与闭包 | 45 .. 51 | 7 | AD | `UGET`、`USETV/S/N/P`、`UCLO`、`FNEW` |
| 表构造与读写 | 52 .. 64 | 13 | AD/ABC | `TNEW`、`TDUP`、`GGET`/`GSET`、`TGETV/S/B/R`、`TSETV/S/B/M/R` |
| 调用与变参 | 65 .. 72 | 8 | ABC/AD | `CALLM`/`CALL`、`CALLMT`/`CALLT`、`ITERC`/`ITERN`、`VARG`、`ISNEXT` |
| 函数返回 | 73 .. 76 | 4 | AD | `RETM`、`RET`、`RET0`、`RET1` |
| 循环与分支 | 77 .. 88 | 12 | AD | `FORI`/`JFORI`、`FORL`/`IFORL`/`JFORL`、`ITERL`/`IITERL`/`JITERL`、`LOOP`/`ILOOP`/`JLOOP`、`JMP` |
| 位运算（2026 回移） | 89 .. 95 | 7 | AD/ABC | `BNOT`（AD）+ `BAND`/`BOR`/`BXOR`/`BSHL`/`BSHR`/`BSAR`（ABC），置 `PROTO_BITOP` |
| 函数入口头 | 96 .. 103 | 8 | AD | `FUNCF`/`IFUNCF`/`JFUNCF`、`FUNCV`/`IFUNCV`/`JFUNCV`、`FUNCC`/`FUNCCW` |

`src/lj_bc.h:216-237` 与 `src/lj_parse.c:177-183` 通过 29 条 `LJ_STATIC_ASSERT` 锁死指令间距：互补比较仅差最低位（`^ 1`）、`ISLT ^ 3 == ISGT`、算术 `VN`/`NV`/`VV` 等距平移、循环与函数头严格满足 `BASE + 1 == IBASE` 且 `BASE + 2 == JBASE` [[4]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)。

### 3.3 `KSHORT` 免池编码与 `BC_TDUP` 模板表常量优化

常量加载在 `expr_toreg_nobranch`（`src/lj_parse.c:538-584`）按值域分流：`nil`/`false`/`true` 走 `BC_KPRI`（零池占用），相邻 `nil` 合并为 `BC_KNIL`；落在 16 位有符号整数区间 `[-32,768, +32,767]` 的整数直接嵌入 `BC_KSHORT` 的 `D` 字段，零常量池与零内存读；其余浮点和大整数才进正向 `TValue` 池走 `BC_KNUM`，字符串与 `cdata` 进负向 `GCRef` 池走 `BC_KSTR`/`BC_KCDATA` [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。

对表字面量，`expr_table`（`src/lj_parse.c:1858-1956`）实现了收益极高的模板表优化 `BC_TDUP`：

- 解析 `{ ... }` 时先占位发射 `BC_TNEW freg, 0`；一旦遇到非 `nil` 常量键且「键为字符串或值为无跳转常量」，便在编译期按需创建 `GCtab` 模板表 `t` 存入负向 GC 常量池，并原地将占位指令覆写为 `BC_TDUP freg - 1, kidx`；
- 静态键值在编译期直接插入模板表；若字符串键对应动态值（如 `{ host = req_host, port = 8080 }`），仍在模板表哈希段预留该键并用指向模板表自身的引用 `settabV(fs->L, v, t)` 作 `nil` 占位哨兵防 GC 清扫死键——运行期 `BC_TDUP` 整块 `memcpy` 克隆出预布局表后，紧接的 `BC_TSETS` 直接原地覆写槽值，避免 rehash [[24]](https://github.com/LuaJIT/LuaJIT/issues/1348)；
- 纯动态表或空表保留 `BC_TNEW`，将数组预估大小 `narr`（下限 3、上限 `0x7ff = 2,047`，占低 11 位）和哈希位数 `hsize2hbits(nhash)`（高 5 位）打包进 16 位 `D`；末项为多返回调用时发射 `BC_TSETM`，借 `0x43300000`（双精度偏置 $`2^{52}`$）把起始下标藏进常量低 32 位以规避非规格化数 [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bc.lua)。

对于 16 个常量字段的配置表，无模板表需 `1 TNEW + 16×(K* + TSETS) = 33` 条指令（132 B），`BC_TDUP` 仅需 1 条指令（4 B），指令数减少 96.97%。对比三仓源码，`openresty/luajit2`（`v2.1-20261117`）在 `src/lj_parse.c` 相对上游仅有 1 处极简增量：在 `expr_table:1893` 显式零初始化局部 `TValue k = {0};` 消除编译器告警，其余解析与序列化逻辑与上游完全一致 [[14]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_parse.c)。

![常量加载与表构造路线对比：KSHORT到TDUP模板表](assets/05-lexer-parser-single-pass-bytecode/fig-07.svg)

### 3.4 循环反转、`predict_next` 特化与三态改写机（为 Trace JIT 预留）

解析器生成的循环指令布局本身就是给 Trace JIT 预留的硬件级插座（`parse_for_num` `src/lj_parse.c:2840-2877` 与 `parse_for_iter` `src/lj_parse.c:2913-2954`）[[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)：

1. **循环反转（Loop Inversion）**：数值 `for` 在入口只发 `BC_FORI` 做初检，把递增与回边判断 `BC_FORL` 放至循环尾，使每轮循环仅跑 1 条回边指令并给 Hotcount 提供唯一锚点；`while`/`repeat` 头部则发 `BC_LOOP` 桩供 JIT 计数。
2. **`predict_next` 特化**：泛型 `for` 通过 `predict_next`（`src/lj_parse.c:2883-2910`）前瞻迭代器名，命中 `"pairs"` 或 `"next"` 且接收变量不超过 2 个时，发射 `BC_ISNEXT`（运行期校验确为内建 `next`，不符自动退化）配 `BC_ITERN`（内联直扫 `GCtab` 省去每轮调用帧），替代通用 `BC_JMP + BC_ITERC`。
3. **三态原地改写**（`src/lj_trace.c`）[[11]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)：所有可触发根 Trace 的回边与函数头（`FORL`/`ITERL`/`LOOP`/`FUNCF`，另有枚举预留三态槽位但当前不录根 Trace 的变参入口 `FUNCV`）均按三态连续排列：
   - **原初态**：解析器产出，每执行一次递减 Hotcount，归零触发录制（`FUNCV` 在跳表初始化时即映射至无计数的 `IFUNCV`）；
   - **JIT 编译态（`+2`）**：`trace_stop`（`src/lj_trace.c:512-526`）原地给 `OP` 加 `2` 变为 `JFORL`/`JITERL`/`JLOOP`/`JFUNCF`，16 位 `D` 改存 `traceno`（原跳转指令备份在 `GCtrace.startins`）；若是 `FORL`，同时把配对循环头 `FORI` 改为 `JFORI`，使下次刚入循环即切原生机器码；
   - **黑名单态（`+1`）**：连续 Abort 触及上限后，`lj_trace.c:391, 434` 原地改为 `IFORL`/`IITERL`/`ILOOP`/`IFUNCF` 并置 `PROTO_ILOOP`，彻底跳过 Hotcount 检查止血 Abort 风暴。

若运行期调用 `string.dump()` 导出已热编译的函数，`bcwrite_bytecode`（`src/lj_bcwrite.c:300-316`）自动把所有 `I*` 和 `J*` 指令反补丁还原为原初态（`J*` 从 `traceref(J, rd)->startins` 取回原 4 字节），保证磁盘上的 `.ljbc` 始终纯净 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcwrite.c)。

![循环指令三态机：原初态与JIT入口和黑名单切换](assets/05-lexer-parser-single-pass-bytecode/fig-06.svg)

### 3.5 用 `luajit -bl` 解剖真实字节码清单

`src/jit/bc.lua`（`luajit -bl` 或 `luajit -jbc`）借 `jit.util.funcbc`/`funck` 逐条反汇编内存 `GCproto` [[12]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bc.lua) [[17]](https://luajit.org/running.html)。以下函数同时触发模板表、常量折叠、数值 `for` 与分支翻转：

```lua
local function sum_cfg(n)
  local cfg = { scale = 2, bias = 100, tag = "v2" }
  local acc = 0
  for i = 1, n do
    if i > 10 then
      acc = acc + i * cfg.scale + (10 + 5)
    end
  end
  return acc
end
```

其 `luajit -bl` 反汇编如下（`pc = 0` 为 `FUNCF` 头，清单自 `pc = 1` 起）：

```text
-- BYTECODE -- demo.lua:1-10
0001    TDUP     1   0          ; 槽1 = 克隆负向池 ~0 模板表 {scale=2, bias=100, tag="v2"}
0002    KSHORT   2   0          ; 槽2 (acc) = 0（免入池 int16 立即数）
0003    KSHORT   3   1          ; 槽3 (FORL_IDX) = 1
0004    MOV      4   0          ; 槽4 (FORL_STOP) = 槽0 (n)
0005    KSHORT   5   1          ; 槽5 (FORL_STEP) = 1（默认步长）
0006    FORI     3 => 0015      ; 初检入口，不满足直跳 0015 越过 FORL（热后可改 JFORI）
0007 => KSHORT   7  10          ; 槽7 = 10（=> 标出分支落点）
0008    ISGE     7   6          ; i > 10 规范化为 10 >= i 则跳过 then
0009    JMP      7 => 0014      ; 槽6 为可见循环变量 i (FORL_EXT)，条件不成立跳至 FORL
0010    TGETS    7   1   1      ; 槽7 = cfg["scale"]（负向字符串常量 ~1）
0011    MULVV    7   6   7      ; 槽7 = i * cfg.scale
0012    ADDVV    7   2   7      ; 槽7 = acc + 槽7
0013    ADDVN    2   7   0      ; 槽2 (acc) = 槽7 + pt->k[0]（10+5 已折为 15）
0014 => FORL     3 => 0007      ; 回边锚点（热后改 JFORL traceno，失败拉黑改 IFORL）
0015 => RET1     2   2          ; 返回槽2起的 1 个结果（D = nret + 1）
```

15 条指令（60 B）浓缩了全部单趟优化：3 字段表压为 1 条 `TDUP`、`10 + 5` 编译期折叠并由 `ADDVN` 直接回写目标槽 2 消掉 `MOV`、`for` 反转把 `FORL` 锚在 0014 供 JIT 接管。

---

## 4. `.ljbc` 预编译字节码格式、ULEB128 压缩与 `BCDUMP_F_FR2` 兼容墙

在网关制品打包（OpenResty）、内建脚本预编译（Neovim）与跨端分发（Defold）中，`luajit -b` 与 `string.dump()` 可产出 `.ljbc` 二进制字节码省去启动编译。但其文件头绑定了字节序、GC64 双槽帧、FFI 与位运算扩展契约，跨环境错配会在加载瞬间触发 `cannot load incompatible bytecode`。

### 4.1 `lj_bcdump.h` 二进制语法与后序原型流

`src/lj_bcdump.h:14-62` 定义的 `.ljbc` 语法极其紧凑 [[6]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcdump.h)：

```text
dump   = header proto+ 0U
header = 0x1b 'L' 'J' versionB flagsU [namelenU nameB*]
proto  = lengthU pdata
pdata  = phead bcinsW* uvdataH* kgc* knum* [debugB*]
phead  = flagsB numparamsB framesizeB numuvB numkgcU numknU numbcU
         [debuglenU [firstlineU numlineU]]
```

前 5 字节锁定身份契约：3 B 魔数 `0x1b 'L' 'J'`（区别于标准 Lua 5.1 的 `0x1b 'L' 'u' 'a'`）、1 B 版本号 `BCDUMP_VERSION = 2`（私有扩展按注释应设 `>= 0x80`），以及 ULEB128 兼容标志位 `flagsU`（`BCDUMP_F_KNOWN = 0x1f`）：

- `BCDUMP_F_BE`（`0x01`）：大端序标记，加载端字节序不同时自动对 `BCIns`、`uv` 与 2/4 B `lineinfo` 做 `lj_bswap`；
- `BCDUMP_F_STRIP`（`0x02`）：剥离调试信息（省去 `chunkname`、`lineinfo`、`uvinfo`、`varinfo`）；
- `BCDUMP_F_FFI`（`0x04`）：含 `BC_KCDATA` 常量，加载端需启用 `LJ_HASFFI` 并立即调用 `ctype_loadffi`；
- `BCDUMP_F_FR2`（`0x08`）：GC64 双槽调用帧标记（`LJ_FR2 = 1`），与非 GC64 单槽帧严格互斥；
- `BCDUMP_F_BITOP`（`0x10`）：2026 年随位运算指令回移新增，阻止旧版 v2.1 误加载新操作码 [[29]](https://github.com/LuaJIT/LuaJIT/issues/1476)；
- `BCDUMP_F_DETERMINISTIC`（`0x80000000`）：写入期选项（`luajit -bd`），启用模板表哈希段最小堆排序。

原型写入顺序采用后序深度优先：`bcwrite_proto`（`src/lj_bcwrite.c:327-335`）先递归写出所有子原型再写父原型；加载时 `lj_bcread`（`src/lj_bcread.c:432-450`）线性循环将每个原型压上 `L->top`，父原型读到 `BCDUMP_KGC_CHILD` 时直接 `L->top--` 弹栈绑定，遇 `0U` 哨兵即结束，零递归开销 [[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcwrite.c) [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcread.c)。

### 4.2 33 位 ULEB128 压缩、确定性堆排序与 Strip 体积核算

序列化层叠加三项体积与一致性优化（`src/lj_bcwrite.c`）[[7]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcwrite.c)：

1. **33 位 ULEB128 数值编码**：`bcwrite_knum`（`src/lj_bcwrite.c:259-289`）借最低 1 位作标志——`lsb = 0` 为可无损窄化的 `int32_t`（单 33 位 ULEB128），`lsb = 1` 为 IEEE 754 `double`（33 位低字 + 32 位高字）。小整数 `0..63`（`2 * k <= 126`）仅占 1 B，较 8 B 浮点省 87.50%；`64..8,191` 占 2 B，省 75.00%。
2. **模板表哈希段确定性最小堆排序**：字符串哈希随机化导致 `GCtab` 桶序随进程变化，同一源码多次 `luajit -b` 哈希漂移。传 `-d` 后，`bcwrite_ktab_sorted_hash`（`src/lj_bcwrite.c:133-150`）按类型号 → `lj_str_cmp` 字典序 → 数值位序建最小堆依次输出，保证可复现构建。
3. **Strip 体积对比**：以 8 个原型、400 条有效指令、60 个平均 10 B GC 常量、60 个平均 2 B 数值常量与 12 个 Upvalue 的典型模块核算：`luajit -b -s`（默认 strip）产出 2,422 B（2.37 KiB），`luajit -b -g`（含调试信息）为 3,355 B（3.28 KiB），剥离省下 933 B（27.81%），但同时失去报错行号与局部变量名，服务端网关更宜保留 `-g`。

### 4.3 `BCDUMP_F_FR2` GC64 兼容墙、交叉编译 `-bW/-bX` 与安全红线

GC64 与非 GC64 字节码互斥的根源，在于 GC64 为容纳 64 位函数对象与返回 PC 而启用双槽调用帧 `LJ_FR2 = 1` [[18]](https://luajit.org/extensions.html)。`LJ_FR2` 直接改写了编译期固化在指令中的寄存器槽偏移：方法调用 `bcemit_method:702` 把 `self` 拷到 `func + 1 + fr2`（非 GC64 为 `+1`，GC64 为 `+2`），泛型 `for` 预留 `3 + ls->fr2` 槽，所有实参起始槽号均硬编码进 `MOV`/`CALL` 操作数 [[3]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)。

加载入口 `bcread_header`（`src/lj_bcread.c:402-403`）对此执行零容忍校验：

```c
/* LuaJIT/src/lj_bcread.c:402-403 */
if ((flags & ~(BCDUMP_F_KNOWN)) != 0) return 0;
if ((flags & BCDUMP_F_FR2) != (uint32_t)ls->fr2 * BCDUMP_F_FR2) return 0;
```

只要标志位失配，立即抛出 `cannot load incompatible bytecode`（`LJ_ERR_BCFMT`）[[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcread.c)。2024 年 1 月 Mike Pall 引入运行时字段 `LexState.fr2` 与 `luajit -bW`（32 位非 GC64）/ `-bX`（64 位 GC64），让单台 64 位主机可交叉吐出两种格式；同时在 `fs_fixup_bc:1479` 与 `bcread_bytecode:287` 将非原生原型首指令 `bc[0]` 标为 `BC_NOT`，防止其在本机被误调用 [[1]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.h) [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bcsave.lua) [[23]](https://github.com/LuaJIT/LuaJIT/issues/993)。

最后是一条明确的安全边界：LuaJIT 刻意不内置字节码验证器。官方 FAQ 指出构造畸形字节码即可击穿虚拟机 [[19]](https://luajit.org/faq.html)；2026 年 3 月 `LuaJIT#1453` 报告畸形 `.ljbc` 超大 `sizekgc` 触发 `lj_bcread_proto` 32 位 `MSize` 溢出与堆越界写后，Mike Pall 再次明确关闭报告并重申，任何接收外部或不可信脚本的宿主均需在 `load()`/`loadfile()`/`loadstring()` 中显式传入 `mode = "t"`，在进入 `lj_bcread` 前彻底关闭二进制入口 [[28]](https://github.com/LuaJIT/LuaJIT/issues/1453)。

![预编译ljbc加载决策树：FR2兼容与安全边界判定](assets/05-lexer-parser-single-pass-bytecode/fig-08.svg)

---

## 5. 典型故障与公开事故：解析发射、模板表序列化与预编译契约失配

单趟解析与零校验加载将极速建立在隐式位级契约之上：解析器约定寄存器单调分配、序列化层约定 `BCDUMP_F_FR2` 与模板表哨兵边界严丝合缝。下面三起公开事故与一起机制示意算例分别展示了四类契约失配的传导链。

### 5.1 【公开事故】Tarantool GC64 下比较表达式寄存器跳号分配触发 JIT 帧深度断言崩溃

- **来源与时间**：Tarantool 分布式内存数据库 CI 故障（2021 年 7 月，`tarantool/tarantool#6227`，上游修复 `LuaJIT@2f3f07882f`）[[20]](https://github.com/tarantool/tarantool/issues/6227) [[21]](https://github.com/LuaJIT/LuaJIT/commit/2f3f07882fb4ad9c64967d7088461b1ca0a25d3a)。
- **故障现象**：启用 `LUAJIT_ENABLE_GC64` 的 Tarantool CI 回归中，普通函数调用夹带比较表达式 `empty(1 > uv)` 在热循环触发 Trace 录制时直接中止，报错 `lj_record.c:149: rec_check_slots: Assertion 'J->framedepth == depth' failed`。
- **源码根因**：根因出在单趟解析器 `lj_parse.c` 的 `bcemit_comp`。GC64 的双槽帧 `LJ_FR2` 使 JIT 录制器依赖一条隐式不变量：解析器分配临时槽须按槽号严格单调递增，确保前一次 `RET0` 调用遗留在槽 1 的 `TREF_FRAME` 被后续参数装载自然覆写。修复前解析 `empty(1 > uv)` 时，`bcemit_comp` 把 `GT` 规范化为 `ISLT` 并交换操作数后却按反序求值，先把 `uv` 装到槽 3，再把常量 `1` 装到槽 2（反汇编呈现 `0004 UGET 3 1; 0005 KSHORT 2 1; 0006 ISLT 3 2`）。跳号分配导致录制器槽位表残留过期 `TREF_FRAME`，触发帧深度失配断言崩溃。
- **修复与启示**：上游 commit `2f3f07882f` 修正了 `bcemit_comp` 交换分支的求值顺序（即当前 `src/lj_parse.c:913-922` 先 `expr_toanyreg(fs, e1)` 再 `e2`，保证严格按 2 → 3 递增），Tarantool 随即回移至 4 个维护分支。单趟解析器的临时槽顺序是下游 JIT 录制器直接消费的协议，在预发 CI 打开 `LUA_USE_ASSERT` 是低成本捕获不变量漂移的刚性防线。

### 5.2 【公开事故】Defold 跨平台流水线与 GC64 切换下的 `BCDUMP_F_FR2` 字节码不兼容与交叉编译困局

- **来源与时间**：Defold 跨平台引擎构建工具链（2021–2024 年，`LuaJIT#725`、`LuaJIT#993`）及 OpenResty / 社区 GC64 默认切换（2019 年起）[[18]](https://luajit.org/extensions.html) [[22]](https://github.com/LuaJIT/LuaJIT/issues/725) [[23]](https://github.com/LuaJIT/LuaJIT/issues/993)。
- **故障现象**：Defold 在 64 位工作站上预编译 `.ljbc` 分发至 32 位 Android ARMv7 与 64 位移动端。LuaJIT 2.1 在 x64/ARM64 默认开启 GC64 后，主机 `luajit -b` 自动置位 `BCDUMP_F_FR2`（`0x08`），32 位非 GC64 目标端加载直接报 `cannot load incompatible bytecode`；OpenResty 1.15.8.1 切默认 GC64 后，存量非 GC64 `.ljbc` 同样全线失效。
- **困局升级**：Defold 早期靠在 macOS 附带 `-DLUAJIT_DISABLE_GC64` 编译的 `luajit-32` 绕行，但 2023 年 5 月迁至 Apple Silicon 后该方案彻底失效——ARM64 不支持非 GC64 且 macOS 废弃了 `-pagezero_size 10000 -image_base 100000000`，迫使开发者依赖 Rosetta 2 仿真旧 x64 二进制才能吐出 32 位字节码。
- **修复与启示**：2024 年 1 月 Mike Pall 合入 `LuaJIT#993` 方案，以运行时 `LexState.fr2` 取代编译期 `LJ_FR2` 宏，新增 `luajit -bW`（32 位非 GC64）与 `-bX`（64 位 GC64）标志 [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bcsave.lua)，单个原生 64 位构建机即可双发两套 `.ljbc`，免去双工具链维护成本。

### 5.3 【公开事故】Neovim 预编译运行时遭遇 `BC_TDUP` 模板表反序列化索引 `0` 注入自引用循环表故障

- **来源与时间**：LuaJIT 上游与 Neovim 预编译运行时回归事故（2025 年 3 月，`LuaJIT#1348`、`LuaJIT@538a82133a`、`neovim/neovim#32855`）[[24]](https://github.com/LuaJIT/LuaJIT/issues/1348) [[25]](https://github.com/LuaJIT/LuaJIT/commit/538a82133ad6fddfd0ca64de167c4aca3bc1a2da) [[26]](https://github.com/neovim/neovim/pull/32855)。
- **故障传导**：2025 年 3 月 8 日，openSUSE 维护者 Bernhard M. Wiedemann 报告对 `wrk.lua` 连续跑 100 次 `luajit -bd` 产出 7:93 两种不同 MD5（`#1348`），根因是解析与 `bcwrite` 之间触发 GC 清掉了模板表哈希段里值为 `nil` 的占位键。3 月 9 日 Mike Pall 提交 `5eb9509468` 改为在内存中始终以指向表自身的引用作 `nil` 哨兵，并在 `bcread_ktabk` 反序列化 `BCDUMP_KTAB_NIL` 时还原该哨兵——却在 `bcread_ktab` 中把非空表指针 `t` 一并传给了数组段调用，且 `bcread_ktabk` 未区分数组段与哈希段直接写入表自身引用 [[8]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcread.c)。由于 Lua 数组 1-indexed，任何模板表 `{42}` 的索引 `0` 槽在 `.ljbc` 中都是 `BCDUMP_KTAB_NIL`，反序列化后索引 `0` 被悄悄塞入指向表自身的循环引用，最小复现 `loadstring(string.dump(function() return {42} end))()[0]` 直接返回 `table<...>`。全量预编译内置 Lua 的 Neovim 随即爆发 C/Lua 表转换器 `converter.c` 断言失败与测试大面积超时。
- **修复与关联**：3 月 11 日 Mike Pall 提交 `538a82133a`，在 `src/lj_bcread.c:194` 补上 `else if (t && tp == BCDUMP_KTAB_NIL)` 守卫（仅哈希段非空 `t` 恢复自引用哨兵，数组段正确落为 `nil`）；Neovim 次日合入 `#32855` 恢复绿 CI。（同一哨兵在运行期 `table.clone` 侧的波及已于 `GCtab` 篇目独立剖析。）

### 5.4 【示意】大型声明式路由生成脚本连撞四道解析硬上限与模板表重构算例

以下为按机制构造的示意场景，数字为算例。假设某边缘代理配置编译器把 215 条声明式路由规则平铺展开为单个 Lua 分发模块：顶层声明 `local rule_001` 至 `local rule_215`，总分发闭包直接捕获前 68 条核心规则变量，并在单段巨型 `if / elseif` 链中拼接 33,200 条指令与深层嵌套调用。

该原始脚本在单趟解析期依次撞穿四道硬墙：（1）215 个顶层局部超 `LJ_MAX_LOCVAR = 200` 达 15 个，报 `main function has more than 200 local variables`；（2）闭包引用 68 个外层局部超 `LJ_MAX_UPVAL = 60` 达 8 个；（3）活跃局部叠加嵌套表构造、GC64 `LJ_FR2` 双槽帧与迭代临时槽，峰值达 251 槽，超 `LJ_MAX_SLOTS = 250` 报 `function or expression too complex`；（4）33,200 条指令跨度超 `BCBIAS_J` 正向最大偏移 +32,767 达 433 条，触发 `control structure too long`；逐项初始化 215 条规则表还消耗 431 条字节码（1,724 B）。

按单趟解析与 `BC_TDUP` 特性四步重构：将 215 条静态路由收拢进单常量表 `local ROUTES = { ... }` 命中 `BC_TDUP`；一次性初始化逻辑包进 `do ... end` 块使 `fscope_end` 及时归还 `nactvar`；分发闭包仅捕获 `ROUTES` 与 3 个辅助函数共 4 个 Upvalue；巨型 `elseif` 链改为按前缀查表派发至独立子处理器。改造前后算例如下：

| 指标维度 | 原始平铺脚本 | 重构后模块 | 约束阈值与变化 |
|---|---|---|---|
| 单函数活跃局部变量 | 215 个（编译失败） | 18 个 | 上限 200；远低于警戒线 |
| 闭包捕获 Upvalue 数 | 68 个（编译失败） | 4 个 | 上限 60；单表聚合替代散列捕获 |
| 峰值虚拟寄存器槽位 | 251 槽（编译失败） | 42 槽 | 上限 250；降幅 83.27% |
| 单函数最长分支跨度 | 33,200 条（编译失败） | 186 条 | 上限 +32,767；无超长回填链 |
| 路由表初始化字节码 | 431 条（1,724 B） | 1 条 `BC_TDUP`（4 B） | 指令数减少 99.77% |

![四类解析与加载故障边界：契约失配的传导地图](assets/05-lexer-parser-single-pass-bytecode/fig-09.svg)

---

## 6. 生产排障与字节码治理 Runbook

围绕单趟编译硬上限、`.ljbc` 跨架构分发、模板表边界与安全加载，梳理 12 条可落地核查清单：

- [ ] **所有不可信或外部 Lua 输入一律显式传 `mode = "t"`**：审计全仓 `load()`、`loadstring()`、`loadfile()` 调用，杜绝默认 `"bt"` 模式，阻断恶意 `.ljbc` 绕过校验触发 `lj_bcread` 崩溃 [[19]](https://luajit.org/faq.html) [[28]](https://github.com/LuaJIT/LuaJIT/issues/1453)。
- [ ] **在制品元数据中强制绑定 `BCDUMP_F_FR2` 与目标架构**：核对构建端与运行端 `LJ_GC64` 状态，跨 32/64 位分发在 CI 显式使用 `luajit -bW` 或 `luajit -bX`，防部署报 `cannot load incompatible bytecode` [[13]](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bcsave.lua)。
- [ ] **开启 `-bd` 确定性导出消除制品哈希漂移**：凡将 `.ljbc` 纳入缓存键、镜像层或签名清单的流水线，统一启用 `luajit -bd` 排序模板表哈希段，并确认底层 LuaJIT 包含 `538a82133a` 修复 [[25]](https://github.com/LuaJIT/LuaJIT/commit/538a82133ad6fddfd0ca64de167c4aca3bc1a2da)。
- [ ] **服务端网关预编译优先携带 `-g` 保留行号与变量表**：仅嵌入式 ROM 受限场景用默认 `-s`（省 27.81%）；OpenResty/Kong/APISIX 生产节点保留 `-g` 以保障堆栈行号与剖析符号 [[17]](https://luajit.org/running.html)。
- [ ] **核查 `BCDUMP_F_BITOP`（`0x10`）版本兼容性**：使用 2026 年回移原生位运算符的产物分发前，确认全部下游运行时已同步升级，避免旧版加载器因未知标志位拒载 [[29]](https://github.com/LuaJIT/LuaJIT/issues/1476)。
- [ ] **对代码生成器与大模块加装 200 局部 / 60 Upvalue 静态门禁**：CI 接入 `luacheck` 或编译干跑，将模块级常量别名收拢至单表，临时初始化逻辑包进 `do ... end` 及时释放 `nactvar` [[30]](https://github.com/mpeterv/luacheck/issues/63)。
- [ ] **拆解超长分支与巨型函数规避 `control structure too long`**：将超长 `if`/`elseif` 链改为表驱动派发子函数，防止前向 `BC_JMP` 触及 `BCBIAS_J`（+32,767 指令）上限。
- [ ] **用 `luajit -bl` 核验热点路径命中 `BC_TDUP` 与 `ISNEXT`/`ITERN`**：对热路径模块反汇编，确认常量配置表编为单条 `TDUP` 且 `pairs()` 遍历命中 `ISNEXT`/`ITERN` 内联快路径。
- [ ] **排查运行期循环停滞时核查 `IFORL`/`ILOOP` 黑名单态**：结合 `jit.bc` 与 `jit.v` 观察热点循环处于 `I*` 黑名单态还是 `J*` 编译态，区分「未达热度」与「Abort 惩罚拉黑」。
- [ ] **嵌入 C/目标文件 `luaJIT_BC_*` 符号前校验目标 ABI 与 `FR2`**：使用 `luajit -b -t c/o` 产出静态字节码时，同步校验 `-a arch`、`-o os` 与目标 VM 的 `LJ_FR2` 一致性。
- [ ] **预发回归临时开启 `LUA_USE_ASSERT` 抓解析器槽位错配**：升级 LuaJIT 版本时在测试镜像打开断言跑压测，提前拦截类似 Tarantool `#6227` 的寄存器跳号与 `rec_check_slots` 违规。
- [ ] **避免给预编译 `.ljbc` 附加 UTF-8 BOM 或 `#!` 头**：分发工具链以原始二进制流读写 `.ljbc`，防止触发 `lj_lex_setup` 的 `header && ls->c == 0x1b` 安全拒载。

---

## 延伸阅读

- **本书前后篇目**：[LJT-03｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)（模板表运行期克隆与 `table.clone` 哨兵交互）、[LJT-04｜Proto、闭包 Upvalue 逃逸、Metatable 缓存与协程栈帧](./04-closures-upvalues-metatables-coroutines.md)（`GCproto` 与 Upvalue 生命周期）、[LJT-06｜DynASM 汇编解释器：寄存器约定、快速分发与内建 Fast Function](./06-dynasm-assembly-interpreter.md)（汇编解释器如何零移位解码 `BCIns`）、[LJT-08｜Trace JIT 内核：Hotcount 热度触发、字节码录制与 Side Trace 树](./08-trace-jit-hotcount-recording.md)（`FORL`/`JFORL`/`IFORL` 三态改写实战）、[LJT-12｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md)。
- **兄弟长卷**：[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)（CPython 3.15 多趟 AST 与 16 位栈字节码）、[《Erlang 源码长卷》](https://zyaochen.github.io/erlang-source-scroll/)（BEAM 寄存器字节码与 `.beam` 块格式）、[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)（JVM 栈字节码与 Classfile 校验器）、[《Nginx 运维与开发实战》](https://zyaochen.github.io/nginx-devops/)（OpenResty Worker 冷启动与代码缓存）。

---

## 参考文献

[1] Mike Pall. LuaJIT 2.1 `src/lj_lex.h` (commit `b82d612fe6`) (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.h)

[2] Mike Pall. LuaJIT 2.1 `src/lj_lex.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_lex.c)

[3] Mike Pall. LuaJIT 2.1 `src/lj_parse.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_parse.c)

[4] Mike Pall. LuaJIT 2.1 `src/lj_bc.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.h)

[5] Mike Pall. LuaJIT 2.1 `src/lj_bc.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bc.c)

[6] Mike Pall. LuaJIT 2.1 `src/lj_bcdump.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcdump.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcdump.h)

[7] Mike Pall. LuaJIT 2.1 `src/lj_bcwrite.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcwrite.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcwrite.c)

[8] Mike Pall. LuaJIT 2.1 `src/lj_bcread.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcread.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_bcread.c)

[9] Mike Pall. LuaJIT 2.1 `src/lj_def.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_def.h)

[10] Mike Pall. LuaJIT 2.1 `src/lj_obj.h` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_obj.h)

[11] Mike Pall. LuaJIT 2.1 `src/lj_trace.c` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/lj_trace.c)

[12] Mike Pall. LuaJIT 2.1 `src/jit/bc.lua` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bc.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bc.lua)

[13] Mike Pall. LuaJIT 2.1 `src/jit/bcsave.lua` (2026) [https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bcsave.lua](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6/src/jit/bcsave.lua)

[14] OpenResty. `openresty/luajit2` (`v2.1-20261117`) `src/lj_parse.c` (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_parse.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_parse.c)

[15] Roberto Ierusalimschy, Luiz Henrique de Figueiredo & Waldemar Celes. The Implementation of Lua 5.0, J.UCS 11(7) (2005) [https://www.lua.org/doc/jucs05.pdf](https://www.lua.org/doc/jucs05.pdf)

[16] Roberto Ierusalimschy et al. Lua 5.1.5 `lopcodes.h` (2012) [https://www.lua.org/source/5.1/lopcodes.h.html](https://www.lua.org/source/5.1/lopcodes.h.html)

[17] Mike Pall. Running LuaJIT (`-b` Bytecode Options) (2026) [https://luajit.org/running.html](https://luajit.org/running.html)

[18] Mike Pall. LuaJIT Extensions (`LJ_GC64` Bytecode Compatibility & `load` Mode) (2026) [https://luajit.org/extensions.html](https://luajit.org/extensions.html)

[19] Mike Pall. LuaJIT Frequently Asked Questions (Untrusted Bytecode Safety) (2026) [https://luajit.org/faq.html](https://luajit.org/faq.html)

[20] Tarantool Team. `tarantool/tarantool#6227`: Backport commit with fix for bytecode register allocator for comparisons (2021) [https://github.com/tarantool/tarantool/issues/6227](https://github.com/tarantool/tarantool/issues/6227)

[21] Mike Pall. `LuaJIT/LuaJIT@2f3f0788`: Fix bytecode register allocation for comparisons (2020) [https://github.com/LuaJIT/LuaJIT/commit/2f3f07882fb4ad9c64967d7088461b1ca0a25d3a](https://github.com/LuaJIT/LuaJIT/commit/2f3f07882fb4ad9c64967d7088461b1ca0a25d3a)

[22] Mathias Westerdahl (Defold) & LuaJIT Community. `LuaJIT/LuaJIT#725`: Can 64 bit luajit produce byte code for a 32 bit target? (2021) [https://github.com/LuaJIT/LuaJIT/issues/725](https://github.com/LuaJIT/LuaJIT/issues/725)

[23] Mathias Westerdahl, Peter Cawley & Mike Pall. `LuaJIT/LuaJIT#993`: Generate non-GC64 bytecode on a 64 bit host (2023) [https://github.com/LuaJIT/LuaJIT/issues/993](https://github.com/LuaJIT/LuaJIT/issues/993)

[24] Bernhard M. Wiedemann, Christian Clason, Lewis Russell & Mike Pall. `LuaJIT/LuaJIT#1348`: `luajit -bd` output is nondeterministic (2025) [https://github.com/LuaJIT/LuaJIT/issues/1348](https://github.com/LuaJIT/LuaJIT/issues/1348)

[25] Mike Pall. `LuaJIT/LuaJIT@538a8213`: Change handling of nil value markers in template tables (2025) [https://github.com/LuaJIT/LuaJIT/commit/538a82133ad6fddfd0ca64de167c4aca3bc1a2da](https://github.com/LuaJIT/LuaJIT/commit/538a82133ad6fddfd0ca64de167c4aca3bc1a2da)

[26] Neovim Maintainers. `neovim/neovim#32855`: build(deps): bump luajit to `538a82133` (2025) [https://github.com/neovim/neovim/pull/32855](https://github.com/neovim/neovim/pull/32855)

[27] Mike Pall. `LuaJIT/LuaJIT#1150`: increasing upvalue count (`LJ_MAX_UPVAL` hard maximum 127) (2024) [https://github.com/LuaJIT/LuaJIT/issues/1150](https://github.com/LuaJIT/LuaJIT/issues/1150)

[28] Mike Pall. `LuaJIT/LuaJIT#1453`: Integer overflow in `lj_bcread_proto` and untrusted bytecode policy (2026) [https://github.com/LuaJIT/LuaJIT/issues/1453](https://github.com/LuaJIT/LuaJIT/issues/1453)

[29] Mike Pall. `LuaJIT/LuaJIT#1476`: Backport v3.0 Syntax Extensions to v2.1 (2026) [https://github.com/LuaJIT/LuaJIT/issues/1476](https://github.com/LuaJIT/LuaJIT/issues/1476)

[30] Luacheck Community. `mpeterv/luacheck#63`: detect hitting max upvalue limit (2016) [https://github.com/mpeterv/luacheck/issues/63](https://github.com/mpeterv/luacheck/issues/63)

---

上一篇：[LJT-04｜值表示、容器与内存布局｜Proto、闭包 Upvalue 逃逸、Metatable 缓存与协程栈帧](./04-closures-upvalues-metatables-coroutines.md) · [目录](./README.md) · 下一篇：[LJT-06｜字节码与 DynASM 解释器｜DynASM 汇编解释器：寄存器约定、快速分发与内建 Fast Function](./06-dynasm-assembly-interpreter.md)
