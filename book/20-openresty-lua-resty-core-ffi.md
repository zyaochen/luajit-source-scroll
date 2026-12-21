# LJT-20｜OpenResty 生产运行时与线上诊断｜lua-resty-core FFI 化重构、ngx.re PCRE2 JIT 与零拷贝缓冲

> 拥有 Trace JIT 的 LuaJIT 嵌入 Nginx 之后，早期 OpenResty 仍长期徘徊在解释器速度区间：高频 `ngx.*` 接口最初都以传统 `lua_CFunction` 注册，录制期遇 `BC_FUNCC` 即触发 `recff_c` 退回，将热请求路径撕成碎片。`lua-resty-core` 通过在 `lua-nginx-module` 导出 182 个裸 C ABI（`ngx_http_lua_ffi_*`）、以 `ffi.C` 编译为单条 `IR_CALLXS` 并配模块级 4,096 B 复用缓冲，把网关热路径重新焊回原生机器码；在正则与缓冲两条热点上，迁移 PCRE2 JIT 配齐 `jo` 缓存、`lua_regex_match_limit` 熔断与 `ngx_http_lua_pcrefix.c` 池接管，叠加 `ngx.print(table)` 两趟直拷与 `string.buffer` COW 零拷贝通道，构成现代 OpenResty 数据面的三根支柱。

## 导读 · 先给结论

[LJT-19](./19-openresty-shdict-lrucache-locks.md) 剖析了 `ngx.shared.DICT` 共享内存红黑树与 Worker 级 `resty.lrucache` 的两级缓存分工。即便缓存命中率已达 99%，若单次请求在读变量、跑正则、做编解码或拼响应体时频繁触发 NYI 退回、逐请求重编正则或制造临时串风暴，单 Worker 的 CPU 上限与 GC 尾延迟仍会迅速失守。

对照 `openresty/lua-nginx-module` `v0.10.31`（commit `4b21d8f5fd`）、`openresty/lua-resty-core` `v0.1.32`（及对齐 `v0.10.31` 的 `v0.1.34rc3`）与 `openresty/luajit2` `v2.1-20261117` 源码及 `calc/20.py` 复算结果，核心结论如下：

- **旧 Lua C API 以 `BC_FUNCC` 撕裂热 Trace**：在 `lj_record.c:2752` 与 `lj_ffrecord.c:163-196` 中，普通 `lua_CFunction`（`ffid == FF_C`）落入 `recff_c -> recff_nyi`，触发 `LJ_TRERR_TRACEUV` 中止或 `recff_stitch` 缝合断链，并丢弃跨调用 LICM、CSE 与分配下沉。按 `calc/20.py` 模型（旧 C 边界 180 ns + 断链惩罚 350 ns 对照 FFI `IR_CALLXS` 18 ns），12 次 API 热路径耗时从 9.16 us 降至 3.02 us（3.04 倍），16 Worker 纯 CPU 上限从 1,746,725 req/s 升至 5,305,040 req/s。
- **`lua-resty-core` 以 182 个裸 C 符号与 4,096 B 缓冲重塑 ABI**：自 `v0.10.16` 起 `resty.core` 强制内置加载（`ngx_http_lua_util.c:3998`），HTTP 子系统自动装配 18 个子模块（加 `base` 共 19 个）。裸 C 函数零 `lua_State *` 栈操作，借 `thread.exdata()` 取 `r`，在 `lj_crecord.c:1302` 编成单条 `IR_CALLXS`；常驻 4,096 B `str_buf` 使 3,072 B 以内 Base64 编码、常规 `ngx.var` 与 4 KiB 以内 `shdict:get` 零 C 堆分配，PR `#414` 消除了溢出路径的尾调用 `NYIRETL`。
- **`ngx.re` 迁移 PCRE2 JIT 依赖四道守卫**：`jo` 开启 `pcre2_jit_compile` 原生编译与 `resty.lrucache` 缓存（默认 1,024 槽）；漏 `o` 逐请求建 512 B 池重编，100,000 次/s 耗 1.80 核（慢 150 倍）。面对 `(a+)+$` 在 $`L = 30`$ 达 $`2^{30}`$ 步的 ReDoS 爆炸，设 `lua_regex_match_limit` 绑定 `pcre2_set_match_limit` 可在返回 `-47` 时 0.10 ms 熔断；`ngx_http_lua_pcrefix.c` 接管分配器防 PCRE2 逃出正则池。
- **零拷贝缓冲按消费者分层**：64 KiB 响应体（64 × 1 KiB）循环 `..` 产生 63 个短命 `GCstr` 与 2,079.0 KiB 拷贝（32.5 倍），`table.concat` + `ngx.print` 产生 128.0 KiB 双趟拷贝；`ngx.print(chunks)` 两趟直拷入 `ngx_buf_t` 仅 64.0 KiB 单趟拷贝且 0 B `GCstr`；对接 FFI 库走复用 `string.buffer`（`SBufExt` 72 B）配 `buf:set()` COW 与 `buf:reserve()` / `buf:ref()`，同样 0 B `GCstr`。
- **线上事故集中于回溯失控、PCRE2 口径迁移与跨 `fork()` 约束**：Cloudflare 2019 年因 WAF 正则回溯与误删护栏致 27 分钟全球 502；OpenResty 1.25.3.1 迁 PCRE2 曾因连续捕获+DFA 错算 `ovecpair` 写穿 24 B 堆块（PR `#2291`）；macOS 上 PCRE `MAP_JIT` 页不跨 `fork()` 继承致 Worker `SIGSEGV`（PR `#247`）。

![OpenResty API 从 C 函数 NYI 到 FFI 与 PCRE2 的演进](assets/20-openresty-lua-resty-core-ffi/fig-01.svg)

| 章节 | 核心问题 | 关键源码 | 配图 |
|---|---|---|---|
| 第 1 章 | 旧 Lua C API 为何触发 `BC_FUNCC` NYI 并撕裂热 Trace | `lj_record.c`、`lj_ffrecord.c`、`ngx_http_lua_string.c` | `fig-02`、`fig-03` |
| 第 2 章 | `lua-resty-core` 182 个裸 FFI ABI、4 KiB 缓冲与零分配表 | `base.lua`、`var.lua`、`shdict.lua`、`ctx.lua`、`lj_crecord.c` | `fig-04`、`fig-05` |
| 第 3 章 | `ngx.re` PCRE2 JIT、`jo` 缓存、ReDoS 熔断与 `pcrefix` | `ngx_http_lua_regex.c`、`ngx_http_lua_pcrefix.c`、`regex.lua` | `fig-06`、`fig-07` |
| 第 4 章 | `ffi.string`、`ngx.print(table)` 与 `string.buffer` 协同 | `ngx_http_lua_output.c`、`ngx_http_lua_util.c`、`lib_buffer.c`、`lj_buf.h` | `fig-08` |
| 第 5 章 | 3 起公开事故复盘 + 1 起 16 Worker 网关改造示意算例 | Cloudflare 2019、PR `#2291`、PR `#247`、`calc/20.py` | `fig-09` |
| 第 6 章 | 12 条 FFI、PCRE2 与零拷贝缓冲生产治理 Runbook | ABI 检查、正则护栏、缓冲上限与诊断 | 12 条检查项 |

---

## 1. 旧 Lua C API 为何毁掉 OpenResty Trace JIT

早期 `lua-nginx-module` 沿用标准 Lua 5.1 扩展模式，以 `lua_pushcfunction` 将 `ngx.var`、`ngx.re.*`、`ngx.encode_base64`、`shdict:get` 全部实现为普通 `lua_CFunction`。在解释型 Lua 中这很高效，但在 Trace JIT 驱动的 LuaJIT 2.1 中，热路径只要夹杂一处普通 `lua_CFunction`，录制器便无法穿透该边界，整条请求链路的原生机器码优化随之瓦解 [[1]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c) [[2]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c)。

### 1.1 `BC_FUNCC` 字节码如何落入 `recff_c -> recff_nyi`

[LJT-06](./06-dynasm-assembly-interpreter.md) 与 [LJT-12](./12-nyis-trace-aborts-jit-tuning.md) 已展示 LuaJIT 如何区分内建快函数（`ffid >= 2`）与常规 C 函数（`ffid == FF_C == 1`）。外部注册的 `GCfuncC` 入口字节码固定为 `BC_FUNCC`（挂 C 包装器时为 `BC_FUNCCW`）。当热循环递减 56 次热度进入录制态后，`lj_record_ins()` 在 `src/lj_record.c:2752-2755` 将 `BC_FUNCC` 转交 `lj_ffrecord_func(J)`，后者通过 `recdef_lookup(J->fn)` 查表命中宏映射至 `recff_nyi` 的 `recff_c`（`src/lj_ffrecord.c:163-196`）：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_ffrecord.c:163-196 节选 */
static void LJ_FASTCALL recff_nyi(jit_State *J, RecordFFData *rd)
{
  if (J->cur.nins < (IRRef)J->param[JIT_P_minstitch] + REF_BASE) {
    lj_trace_err_info(J, LJ_TRERR_TRACEUV);
  } else {
    if (J->framedepth && frame_islua(J->L->base-1)) {
      BCOp op = bc_op(*frame_pc(J->L->base-1));
      if (!(op == BC_CALLM || op == BC_CALLMT ||
            op == BC_RETM || op == BC_TSETM)) {
        switch (J->fn->c.ffid) {
        case FF_error: case FF_debug_sethook: case FF_jit_flush: break;
        default:
          recff_stitch(J);  /* 插入 lj_cont_stitch 延续帧强行切段 */
          rd->nres = -1;
          return;
        }
      }
    }
    lj_record_stop(J, LJ_TRLINK_RETURN, 0);
    rd->nres = -1;
  }
}
#define recff_c		recff_nyi
```

LuaJIT 无法透视外部 C 函数机器指令，也无从假设其是否改动全局表、触发 GC 或抛 `lua_error`，因而只能走三条受限出路：

1. **短轨迹直接中止（`LJ_TRERR_TRACEUV`）**：已录 IR 数低于 `minstitch` 时录制直接失败并累加惩罚，触顶后拉黑循环入口（`BC_ILOOP`），永久退回 DynASM 解释器。
2. **Trace Stitching 切段缝合**：满足条件时 `recff_stitch`（`lj_ffrecord.c:111-160`）在虚拟栈上平移槽位并插入 `FRAME_CONT` 延续帧 `lj_cont_stitch`，以 `LJ_TRLINK_STITCH` 截断前一段 Trace，回解释器调用 C 函数后再尝试重录后半段。
3. **变参尾调用直接退回（`LJ_TRLINK_RETURN`）**：遇到 `return ngx.encode_base64(s)` 等 `BC_CALLMT` / `BC_CALLM` 指令时连缝合都跳过，直接跌回解释器。

![旧 C API 撕裂 Trace 与 FFI 内联调用的时序对照](assets/20-openresty-lua-resty-core-ffi/fig-02.svg)

### 1.2 传统 `lua_CFunction` 的虚拟栈封箱与 GC 分配税

在 `lua-nginx-module` `v0.10.31` 的 `src/ngx_http_lua_string.c` 中，仍保留着 4 个早期 `lua_CFunction`（`encode_args`、`decode_args`、`quote_sql_str`、`hmac_sha1`），与同文件下半部新导出的 12 个 `ngx_http_lua_ffi_*` 函数形成鲜明对比 [[11]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_string.c)：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_string.c:60-105 节选 */
static int ngx_http_lua_ngx_quote_sql_str(lua_State *L)
{
    ...
    src = (u_char *) luaL_checklstring(L, 1, &len);
    escape = ngx_http_lua_ngx_escape_sql_str(NULL, src, len);
    dlen = sizeof("''") - 1 + len + escape;
    p = lua_newuserdata(L, dlen);       /* 每调用在 LuaJIT 堆分配临时 GCudata */
    ...
    lua_pushlstring(L, (char *) dst, p - dst); /* 二次拷贝进 GCstr 并哈希驻留 */
    return 1;
}
```

每次传统 C 调用都要经历五步开销：退出机器码将寄存器写回虚拟栈 → 构造 `FRAME_C` 并执行 `lua_gettop` / `luaL_checklstring` → 借 `lua_newuserdata` 在 GC 堆申请临时缓冲（`ngx_http_lua_ngx_decode_args` 第 296 行同样如此）→ 执行 `lua_pushlstring` 二次拷贝并哈希驻留 → 退栈后把短命 `GCudata` 丢给增量 GC。反观同文件第 391 行的 `ngx_http_lua_ffi_encode_base64`，仅 14 行纯指针运算，零 `lua_State *` 栈操作、零堆分配。

### 1.3 热请求路径上的优化坍塌与量化开销模型

典型 API 网关 `access_by_lua*` 链路常连续执行 12 次 Nginx 交互（4 次 `ngx.var`、2 次 `ngx.re`、2 次 `shdict:get`、2 次 Base64/MD5、2 次读写头）。只要这些调用走 `BC_FUNCC`，就会同时击穿四项 LuaJIT 核心优化：Loop Peeling 与 LICM 因根 Trace 无法闭合而失效（[LJT-09](./09-ssa-ir-opt-fold-cse-loop.md)）；跨段 CSE 与存储转发在缝合边界归零；[LJT-10](./10-allocation-sinking-snapshot-exit.md) 的 Allocation Sinking 被迫在 `recff_stitch` 处将临时表物化到 GC 堆；通用寄存器频繁溢出重载。

在 `calc/20.py` 的机制算例模型中（设传统 C API 边界 180 ns + 断链优化损失 350 ns/处，FFI `IR_CALLXS` 边界 18 ns，纯 Lua 编译态逻辑 1,200 ns，Nginx 内核实际处理 1,600 ns）：

$$
T_{\text{legacy}} = 1{,}200 + 12 \times (350 + 180) + 1{,}600 = 9{,}160\text{ ns} \quad (9.16\text{ us})
$$

$$
T_{\text{FFI}} = 1{,}200 + 12 \times 18 + 1{,}600 = 3{,}016\text{ ns} \quad (3.02\text{ us})
$$

旧路径单 Worker 纯 CPU 上限仅 109,170 req/s（16 Worker 为 1,746,725 req/s）；焊入单条 FFI Trace 后单请求提速 3.04 倍，单 Worker 上限升至 331,565 req/s（16 Worker 达 5,305,040 req/s）。

![传统 Lua C API、内建 FastFunc 与 FFI 路径成本对照](assets/20-openresty-lua-resty-core-ffi/fig-03.svg)

内建 Fast Function（1–8 ns）虽快却写死在 VM 源码中；反向 FFI Callback 会触发黑名单并受限 896 槽位（[LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md)）。正向「Lua 经 `ffi.C` 调裸 C ABI」成为 OpenResty 重获 Trace JIT 威力的工程通途。

---

## 2. `lua-resty-core` FFI 化重构架构与零分配缓冲设计

`lua-resty-core` 采用前后端解耦设计：C 侧 `lua-nginx-module` 剥离全部 `lua_State *` 栈操作，导出裸 C 符号族 `ngx_http_lua_ffi_*`；Lua 侧通过 `ffi.cdef` 绑定并覆写 `ngx.*`，将参数校验、错误格式化与缓冲复用全部搬回可 JIT 编译的纯 Lua 层 [[6]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c) [[16]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core.lua) [[17]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua)。

### 2.1 `ngx_http_lua_ffi_*` 裸 C ABI 与 `IR_CALLXS` 编译通路

`lua-nginx-module` `v0.10.31` 的 `src/*.c` 共导出 182 个 `ngx_http_lua_ffi_*` 函数，覆盖变量、共享字典、正则、请求与响应头、编解码摘要、上下文、阶段、负载均衡、SSL 握手、管道与日志等模块 [[9]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_variable.c) [[10]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c) [[12]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_headers.c)。全部导出函数恪守四条契约：

1. **借 `thread.exdata()` 取裸指针 `ngx_http_request_t *r`**：`base.lua:250-257` 调用 `openresty/luajit2` 扩展快函数 `thread.exdata()`，编译为单条 `IR_FLOAD` 直接从当前协程尾槽读出 `r`，仅在无 `exdata` 的旧 VM 回退 `getfenv(0).__ngx_req`。
2. **输入以 `(const u_char *ptr, size_t len)` 零拷贝透传**：LuaJIT 录制器将 `GCstr` 编成 `IR_STRREF` 直传数据首地址，支持二进制安全且零拷贝。
3. **输出通过调用方缓冲或回传只读指针完成**：如 `ngx_http_lua_ffi_var_get`（`ngx_http_lua_variable.c:18-100`）对正则捕获 `$1..$n` 直接按偏移回传 `r->captures_data`、对 HTTP/3 `http_host` 特判回传 `r->headers_in.server`、常规变量写回 `vv->data` 与 `vv->len`；`ngx_http_lua_ffi_var_set`（第 104–244 行）校验 `NGX_HTTP_VAR_CHANGEABLE` 后区分 `set_handler` 与 `r->variables[v->index]` 一次拷入 `r->pool`。
4. **纯整型返回码加显式错误指针，绝不抛 C 异常**：统一约定 `FFI_OK = 0`、`FFI_ERROR = -1`、`FFI_AGAIN = -2`、`FFI_DECLINED = -5`、`FFI_NO_REQ_CTX = -100`、`FFI_BAD_CONTEXT = -101`（`base.lua:236-244`），使 C 侧成为纯无异常叶子函数。

录制器在 `var.lua:88` 遇到 `ngx_lua_ffi_var_get(...)` 时进入 `src/lj_crecord.c:1266-1333` 的 `crec_call()`。只要返回值是标量或指针且不在回调黑名单 `cts->miscmap` 内，第 1302 行直接发射单条 `IR_CALLXS` [[3]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_crecord.c)：

```c
/* openresty/luajit2 v2.1-20261117 src/lj_crecord.c:1277-1303 节选 */
  if (ctype_isfunc(info)) {
    TRef func = emitir(IRT(IR_FLOAD, tp), J->base[0], IRFL_CDATA_PTR);
    ...
    if (tvistrue(lj_tab_get(J->L, cts->miscmap, &tv)))
      lj_trace_err(J, LJ_TRERR_BLACKL);
    tr = emitir(IRT(IR_CALLXS, t), crec_call_args(J, rd, cts, ct), func);
```

后端 `lj_asm.c:1911` `asm_callx` 将参数装入 System V AMD64（`rdi..r9`）或 AAPCS64（`x0..x7`）硬件寄存器并生成单条原生 `call` / `blr`，全程不触碰虚拟栈也不截断 Trace。

另外，在 `ngx_http_lua_shdict.c:2105-2139`、`ngx_http_lua_headers.c:1324` 与 `shdict.lua:250-332`、`response.lua:52-92` 中，参数多达 9–12 个的重型接口（`shdict_get` 11 参、`shdict_store` 12 参、`shdict_incr` 9 参、`set_resp_header` 10 参）在 macOS（`NGX_DARWIN`）下走模块级单例参数结构体打包为单指针的 `*_macos(params_t *p)` 封装 [[20]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/shdict.lua)，规避 Apple Silicon ARM64 第 9 个起栈参数紧凑对齐与标准 AAPCS64 的 ABI 差异（见 [LJT-16](./16-ffi-ccall-callbacks-jit-inlining.md)）。

### 2.2 `resty.core.base` 静态复用缓冲、PR `#414` 与 `shdict` 溢出边界

裸 ABI 消除了栈封箱，但每次 FFI 调用仍需临时 C 缓冲。`lib/resty/core/base.lua:13-202` 利用单 Worker 单线程且同步 FFI 不让出的前提，在模块顶层常驻三块复用对象（默认 4,096 B `str_buf`、`size_t[1]`、`char *[1]`）：

```lua
-- openresty/lua-resty-core v0.1.32 lib/resty/core/base.lua:13-15, 190-202
local str_buf_size = 4096
local str_buf
...
function _M.get_string_buf(size, must_alloc)
    if size > str_buf_size or must_alloc then
        local buf = ffi_new(c_buf_type, size)
        return buf
    end
    if not str_buf then
        str_buf = ffi_new(c_buf_type, str_buf_size)
    end
    return str_buf
end
```

这套极简缓冲池包含五处关键边界：

1. **单缓冲切片复用**：`var.lua:121-135` 写变量时仅调一次 `get_string_buf(name_len + 256)`，再以 `lowcase_buf + name_len` 切出 `ERR_BUF_SIZE = 256` B 错误区 [[18]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/var.lua)；`ngx.req.get_uri_args`（`request.lua:249-250`）一次切出解转义串与 `n` 个 32 B `ngx_http_lua_ffi_table_elt_t`（两枚 16 B `ngx_http_lua_ffi_str_t`）；`hash.lua:75-108` 为定长摘要各自预分配 16 B / 32 B / 20 B 静态缓冲。
2. **4,096 B 溢出线与 Base64 上限**：按 `base64.lua:59-131` 公式及 `calc/20.py` 复算，`str_buf_size = 4,096 B` 下 `ngx.encode_base64` 零分配明文上限为 3,072 B，`ngx.decode_base64` 密文上限为 5,460 B [[22]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base64.lua)。超限后跌入逐次 `ffi_new`，可在 `init_worker_by_lua*` 调 `base.set_string_buf_size(size)` 扩容。
3. **PR `#414` 消除溢出路径尾调用 NYI**：`base.lua:193-194` 特意写 `local buf = ffi_new(...)` 再 `return buf`。旧版直写 `return ffi_new(...)` 会编译成尾调用 `BC_CALLT`，在大包溢出处触发 `LJ_TRERR_NYIRETL`（`NYI: return to lower frame at ffi.new`）；引入局部变量打破尾调用后，字节码变为 `BC_CALL` + `BC_RET1`，溢出路径顺畅留驻 JIT。
4. **`shdict:get` 突破 4,096 B 的持锁 `malloc` 陷阱**：`ngx_http_lua_shdict.c:1626-1646` 与 `shdict.lua:608-645` 中，若共享内存字符串长于 4,096 B，C 侧会在持有全局自旋锁 `ngx_shmtx_lock` 的临界区内调用 `malloc(value.len)` 并 `ngx_memcpy`，返回 Lua 后再 `ffi_str` 二次拷贝成 `GCstr` 并 `C.free(buf)`。按 `calc/20.py` 复算，50,000 req/s 读 16 KiB 配置 JSON 且未调大 `str_buf` 时，每秒在锁内执行 50,000 对 `malloc`/`free` 并消耗 1,562.5 MiB/s 双趟拷贝带宽；除调大 `str_buf_size` 外，热点大配置更宜进 Worker 私有 `resty.lrucache`。
5. **不可重入与不可让出前提**：全 Worker 共享唯一 `str_buf`，持有指针期间若发生用户回调或 Cosocket `yield`，另一处代码会覆盖同一块 4 KiB 内存。

![resty.core 复用缓冲与 FFI 指针透传内存剖面](assets/20-openresty-lua-resty-core-ffi/fig-04.svg)

### 2.3 `table.new`/`table.clear`、`ngx.ctx` 空闲链表与 `my_require` 快路径

`lua-resty-core` 同时清扫了表分配、`ngx.ctx` 与 `require()` 三处隐形热点：

- **预分配与清零复用**：`base.lua:47-62` 优先引入 `table.new` / `table.clear`（[LJT-03](./03-gctab-array-hash-brent.md)）。`ngx.req.get_uri_args(max_args, tab)` 先取计数 `n`，传 `tab` 时仅 `clear_tab(tab)` 保留桶内存，未传时用 `new_tab(0, nargs)` 一次定容；`ngx.req.get_method()` 直接按整型位掩码查常驻表零 `ffi.string` 构造。
- **`resty.core.ctx` 纯 Lua 空闲链表**：`lib/resty/core/ctx.lua:56-146` 在注册表下建独立子表 `registry.ngx_lua_ctx_tables = ctxs`，用下标 0（`FREE_LIST_REF = 0`）串起纯 Lua 空闲槽单链表取代 `luaL_ref` C API [[21]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/ctx.lua)。C 侧只返回整型 `ctx_ref`，Lua 侧 `ctxs[ctx_ref]` 原生索引取表，SSL 阶段还以 `ctx.__index = ctx` 自充元表透传握手上下文。
- **`my_require` 绕开 `require()` NYI**：`base.lua:69-88` 覆写 `getfenv(0).require`，先在纯 Lua 闭包内直查 `package.loaded[name]`，命中且非哨兵 `key_sentinel` 时直接返回，使热路径已缓存 `require()` 完整进入 Trace JIT。

### 2.4 强制内置加载与版本 ABI 锁定

自 `lua-nginx-module` `v0.10.16` 起，`lua_load_resty_core` 指令已废弃（`ngx_http_lua_directive.c:190-196`），VM 创建期在 `ngx_http_lua_util.c:3997-4003` 无条件 `require("resty.core")` [[7]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_directive.c)。入口 `lib/resty/core.lua` 在 HTTP 子系统装配 18 个子模块（加 `base` 共 19 个；Stream 装配 13 个）。因 `ffi.cdef` 无编译期头校验，`base.lua:19-38` 启动首行即校验 `ngx.config.ngx_lua_version`（`v0.1.32` 锁 `10029`，对齐 `v0.10.31` 的 `v0.1.34rc3` 锁 `10031`），防止混装引发静默内存错位。

![resty.core 子模块与 FFI 导出层的职责归属](assets/20-openresty-lua-resty-core-ffi/fig-05.svg)

---

## 3. `ngx.re` 与 PCRE2 JIT 引擎：编译缓存、防 ReDoS 与分配器接管

旧版 PCRE1（8.x）在 2021 年终止维护后，Nginx 1.21.5+ 与 OpenResty 1.25+/1.27+ 完成了向 PCRE2（10.x）的全面迁移。精读 `src/ngx_http_lua_regex.c`、`src/ngx_http_lua_pcrefix.c` 与 `lib/resty/core/regex.lua`，可完整看清 PCRE2 适配、`jo` 缓存、ReDoS 熔断与内存池接管四道机制的咬合方式 [[13]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_regex.c) [[14]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_pcrefix.c) [[19]](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/regex.lua)。

### 3.1 从 PCRE1 迁移至 PCRE2：全局上下文、ABI 同构与掩码切换

PCRE1 将编译码（`pcre *`）与优化数据（`pcre_extra *`）拆作双句柄，匹配时由调用方传 `int ovector[(ncaptures + 1) * 3]`；PCRE2 将编译与 JIT 合入单一 `pcre2_code *`，拆出 `pcre2_compile_context` 与 `pcre2_match_context`，并由专用 `pcre2_match_data` 按「偏移对数 `ovecpair`」存储 `PCRE2_SIZE` 结果 [[24]](https://www.pcre.org/current/doc/html/pcre2api.html)。

`src/ngx_http_lua_regex.c:26-71` 通过四处适配平滑跨越迁移：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_regex.c:26-71 节选 */
#if (NGX_PCRE2)
static pcre2_compile_context  *ngx_regex_compile_context;
static pcre2_match_context    *ngx_regex_match_context;
static pcre2_match_data       *ngx_regex_match_data;
static ngx_uint_t              ngx_regex_match_data_size = 0;
#endif

typedef struct {
    ngx_pool_t *pool; u_char *name_table;
    int name_count, name_entry_size, ncaptures; int *captures;
#if (NGX_PCRE2)
    pcre2_code *regex;
    void       *regex_sd;  /* 保留占位以维持 Lua ffi.cdef 同构布局 */
#else
    pcre *regex; pcre_extra *regex_sd;
#endif
    ngx_http_lua_complex_value_t *replace; const u_char *pattern;
} ngx_http_lua_regex_t;
```

第一，进程内以静态单例复用编译/匹配上下文及高水位扩容的 `ngx_regex_match_data`，退出时经 `ngx_http_lua_regex_cleanup()` 统一释放。第二，`ngx_http_lua_regex_t`（LP64 精确 72 B，见 `calc/20.py`）刻意保留 `void *regex_sd` 占位，使 `regex.lua:187-202` 的 FFI 声明同时兼容 PCRE1 与 PCRE2。第三，因 PCRE2 重编了全部选项掩码（如 `CASELESS` 由 `0x1` 变为 `0x8`、`ANCHORED` 由 `0x10` 变为 `0x80000000`），`regex.lua:141-176` 启动期调用 `ngx_http_lua_ffi_pcre_version()` 拼出 `pcre_ver_num`，超过 `845` 即切入 PCRE2 掩码表并将 `PCRE_JAVASCRIPT_COMPAT` 组合为 `PCRE2_ALT_BSUX | PCRE2_ALLOW_EMPTY_CLASS | PCRE2_MATCH_UNSET_BACKREF`。第四，PCRE2 不再占用调用方 `ovector` 尾部 1/3 工作区，`re->captures` 缩减为 `(captures + 1) * 2` 个 `int`，10 捕获组由 132 B 降至 88 B，省去 33.3% 缓冲空间。

### 3.2 `jo` 选项、双层编译缓存与缺失 `o` 的编译风暴

`ngx.re.*` 选项串中 `j` 与 `o` 直接决定热路径数量级：

- **`j`（PCRE2 JIT 原生编译）**：解析出 `FLAG_JIT` 后，`ngx_http_lua_regex_jit_compile()`（`ngx_http_lua_regex.c:391-427`）调用 `pcre2_jit_compile(re, PCRE2_JIT_COMPLETE)` 经 SLJIT 生成原生机器码 [[25]](https://www.pcre.org/current/doc/html/pcre2jit.html)。执行默认用 32 KiB 机器栈；若复杂模式报 `PCRE2_ERROR_JIT_STACKLIMIT`（`-48`），可通过 `ngx.re.jit_stack_size(size)` 调 `pcre2_jit_stack_create(32768, size, NULL)` 扩容（下限 `NGX_LUA_RE_MIN_JIT_STACK_SIZE = 32 KiB`）。
- **`o`（编译一次缓存）**：`re_match_compile()`（`regex.lua:582-636`）以 `regex .. '\0' .. opts` 检索模块级 `resty.lrucache`（容量取自 `lua_regex_cache_max_entries`，`ngx_http_lua_module.c:1210` 默认 1,024），并挂 `ffi_gc(compiled, ngx_lua_ffi_destroy_regex)` 在淘汰后回收 [[8]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)。

一旦遗漏 `o`（或将动态 ID 拼入正则模板击穿 1,024 槽 LRU），每次调用都要经历 `ngx_create_pool(512)` → `pcre2_compile` → `pcre2_jit_compile` → 匹配 1 次 → `destroy_compiled_regex` 整池销毁。只写 `j` 不写 `o` 甚至比无选项更慢。按 `calc/20.py` 模型（单次重编+JIT 18.0 us vs 命中 `jo` 0.12 us，相差 150 倍），在 100,000 次/s 匹配下，漏 `o` 仅编译就吞掉 1.80 颗核，而 `jo` 命中仅占 0.012 核。另外需注意 `re_sub_compile()`（`regex.lua:869-967`）对 `sub`/`gsub` 使用静态嵌套表而非 LRU，计数满 1,024 后新规则不会淘汰旧条目，而是静默置 `compile_once = false` 退化为逐次重编。

![ngx.re 正则编译缓存、JIT 执行与超限止损状态机](assets/20-openresty-lua-resty-core-ffi/fig-06.svg)

### 3.3 防御 ReDoS 回溯锁死单 Worker 与 `res` / `ctx` 零分配复用

PCRE2 默认 NFA 回溯引擎在单线程 Nginx Worker 中遇嵌套量词（如 `(a+)+$`、`.*(?:.*=.*)`）会按输入长度 $`L`$ 指数爆炸。按 `calc/20.py`（10 ns/步模型）复算 `(a+)+$` 遇 `"a"^L .. "!"`：

| 输入长度 $`L`$ | 理论回溯步数 $`2^L`$ | 10 ns/步模型阻塞时长 | 对单 Worker 事件循环的影响 |
|---|---|---|---|
| 16 | 65,536 | 0.66 ms | 轻微毛刺 |
| 20 | 1,048,576 | 10.49 ms | 拉高同 Worker 并发连接 P99 |
| 25 | 33,554,432 | 335.54 ms | 同 Worker 连接排队超时 |
| 30 | 1,073,741,824 | 10,737.42 ms（10.74 s） | 单核锁死，大面积 502/504 |
| 35 | 34,359,738,368 | 343,597.38 ms（5.73 min） | Worker 彻底假死 |

三层防线将单条正则的爆炸半径锁在毫秒内：

1. **显式配置 `lua_regex_match_limit`**：`ngx_http_lua_module.c:1214` 默认值为 0（沿用 PCRE2 10,000,000 上限，仍可阻塞约 100 ms）。在 `http {}` 中设 `lua_regex_match_limit 10000;` 后，`ngx_http_lua_regex.c:199-202` 写入 `pcre2_set_match_limit`，触顶约 0.10 ms 熔断并返回 `PCRE2_ERROR_MATCHLIMIT`（`-47`）。对特定模式还可内嵌 `(*LIMIT_MATCH=10000)(*LIMIT_DEPTH=500)` 联动 `depth_limit`（超限返 `-53`）。
2. **`d`（DFA）模式换取无回溯上界**：对半可信外部规则传 `d`（`NGX_LUA_RE_MODE_DFA`），`ngx_http_lua_ffi_exec_regex`（第 737–741 行）在栈上开 `int ws[100]`（400 B）跑 `pcre2_dfa_match`，消除指数回溯，但不可与 `j` 混用且无子捕获。
3. **热路径零分配范式**：不传第 5 参数 `res` 时，`ngx.re.match`（`regex.lua:536-568`）每次命中都会 `new_tab(ncap, name_count)` 并逐组 `string.sub`。仅判存在或取单组起止位时，优先用 `ngx.re.find(subj, pat, "jo", ctx, nth)`（零表、零子串）；确需多组捕获时，经 `table.clear(res)` 清空后传入复用表 `res` 与 `ctx`：

```lua
local clear_tab = require "table.clear"
local re_ctx, re_res = { pos = 1 }, {}

-- 1) 仅判匹配或取位置：零新表、零 string.sub
local from, to, err = ngx.re.find(uri, [[^/api/v(\d+)/orders/]], "jo", nil, 1)
-- 2) 需多组捕获：清零复用 res 与 ctx，消除每请求 new_tab
clear_tab(re_res)
re_ctx.pos = 1
local m, err2 = ngx.re.match(auth_hdr, [[^Bearer\s+([A-Za-z0-9._-]+)$]], "jo", re_ctx, re_res)
```

![ngx.re 选项组合、捕获复用与防 ReDoS 选型树](assets/20-openresty-lua-resty-core-ffi/fig-07.svg)

### 3.4 `ngx_http_lua_pcrefix.c` 分配器接管与回调重入防护

Nginx 核心 `ngx_regex.c` 会接管 PCRE 分配器指向配置池，若运行期正则落入配置池会导致内存只增不减直至 reload，走裸 `malloc` 则容易在错误路径泄漏。`src/ngx_http_lua_pcrefix.c:19-135` 构筑了池隔离围栏：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_pcrefix.c:36-52, 108-123 节选 */
void *ngx_http_lua_pcre_malloc(size_t size, void *data)
{
    if (ngx_http_lua_pcre_pool) return ngx_palloc(ngx_http_lua_pcre_pool, size);
    if (ngx_regex_direct_alloc) return ngx_alloc(size, ngx_cycle->log);
    return NULL;
}
ngx_pool_t *ngx_http_lua_pcre_malloc_init(ngx_pool_t *pool)
{
    ngx_pool_t *old_pool = ngx_http_lua_pcre_pool;
    ngx_regex_direct_alloc = (pool == NULL) ? 1 : 0;
    ngx_http_lua_pcre_pool = pool;
    return old_pool;
}
```

初始化全局上下文时传 `NULL` 打开 `ngx_regex_direct_alloc = 1`，经 `pcre2_general_context_create` 让常驻上下文走系统堆并在 Worker 退出时精确 `free`；单条正则编译则先建 512 B 专属 `ngx_pool_t`，用 `malloc_init(pool)` / `done(old_pool)` 夹住 `pcre2_compile` 与 `pcre2_jit_compile`，销毁时先 `pcre2_code_free`（归还 JIT 可执行页）再 `ngx_destroy_pool` 整块释放。

此外，在 `ngx.re.sub` / `gsub` 中，纯模板替换 `re_sub_str_helper`（`regex.lua:1083-1120`）借 `ngx_http_lua_script_engine_t` 做 `eval_len` + `eval_data` 两趟求值并安全复用共享 `str_buf`；而函数回调替换 `re_sub_func_helper`（第 993、1032 行）因用户回调可能递归调 `ngx.var` 或 `ngx.re` 踩踏全局 `str_buf`，特意传入 `get_string_buf(dst_buf_size, true)`（`must_alloc = true`）分配独立缓冲。

---

## 4. 零拷贝缓冲治理：`ffi.string`、`ngx.print(table)` 与 `string.buffer` 协同

数据在 OpenResty 中横跨 LuaJIT GC 堆（`GCstr`）、FFI 原生内存（`uint8_t *`）与 Nginx 请求缓冲链（`ngx_buf_t`）三片内存域。选错组装与传递方式，同一份响应体会被反复搬运并推高增量 GC 占用 [[4]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_buffer.c) [[5]](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_buf.h) [[15]](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_output.c)。

### 4.1 `ffi.string` 驻留成本与 `..` 拼接的二次方拷贝放大

如 [LJT-02](./02-gcstr-interning-hash-buffer.md) 拆解 `lj_str_new()` 所见，每次 `ffi.string(ptr, len)` 都执行哈希查重、堆分配与完整拷贝。对几十 KiB 一次性响应体强行驻留为 `GCstr` 几乎无法去重，却凭空制造哈希扫描与 GC 债务。若在循环中用 `s = s .. chunk` 逐块拼接 $`N`$ 段长度为 $`B`$ 的分片，累计拷贝放大至：

$$
S_{\text{concat}} = \sum_{k=2}^{N} k \cdot B = \left(\frac{N(N+1)}{2} - 1\right) B
$$

按 `calc/20.py` 对 64 KiB 响应体复算：16 × 4 KiB 产生 540.0 KiB 拷贝（8.4 倍）与 15 个短命 `GCstr`；64 × 1 KiB 飙至 2,079.0 KiB 拷贝（32.5 倍）与 63 个短命 `GCstr`，30,000 req/s 下仅响应体拼接的临时分配即高达 59.48 GiB/s（60,908.2 MiB/s）。即便改用 `table.concat(chunks)` 加 `ngx.print(str)`，仍需第一趟拷成 64.0 KiB `GCstr`、第二趟再拷进 Nginx `ngx_buf_t`，共 128.0 KiB（2.0 倍）拷贝且在 Lua 堆留 64.0 KiB 垃圾。

### 4.2 `ngx.print(table_of_chunks)` 两趟扁平直拷进 `ngx_buf_t`

向客户端输出（`ngx.print` / `ngx.say`）、响应过滤器（`ngx.arg[1] = chunks`）或 Cosocket 发包（`tcpsock:send(chunks)`）时，根本无需在 LuaJIT 堆拼出大字符串。精读 `src/ngx_http_lua_output.c:39-259` 与 `262-466`：

```c
/* lua-nginx-module v0.10.31 src/ngx_http_lua_output.c:123-215 节选 */
/* 第一趟：递归计算数组表精确总长度 */
case LUA_TTABLE:
    size += ngx_http_lua_calc_strlen_in_table(L, i, i, 0 /* strict */);
    break;
...
/* 复用请求级空闲链 ctx->free_bufs，否则向 r->pool 申请单块连续 ngx_buf_t */
cl = ngx_http_lua_chain_get_free_buf(r->connection->log, r->pool,
                                     &ctx->free_bufs, size);
/* 第二趟：直接从各 Lua 分片地址拷入 b->last，完全绕开 LuaJIT GCstr */
case LUA_TTABLE:
    b->last = ngx_http_lua_copy_str_in_table(L, i, b->last);
    break;
```

配合 `ngx_http_lua_util.c:2933-3000` 的 `ngx_http_lua_chain_get_free_buf()`，已发出的 `ngx_buf_t` 会回收到 `ctx->free_bufs` 供后续分片直接复用。64 KiB 响应直传分片表时仅 1 趟 64.0 KiB 拷贝、Lua 堆新增 0 B `GCstr`。使用需守住两处边界：`ngx_http_lua_calc_strlen_in_table` 用 `lua_next` 严格校验全为正整数键（混入非正整数键报 `non-array table found`），并按最大下标 `1..max` 遍历（稀疏大下标在 `ngx.print` 下会填 `"nil"`、在 Cosocket 严格模式下直接报错），因此传入的分片表应保持紧凑纯数组。

### 4.3 `openresty/luajit2` `string.buffer` 与 `resty.core` FFI 缓冲协同

当数据需先交给第三方 FFI C 库（压缩、加解密、Protobuf）时，无法直传 Lua 表。`openresty/luajit2` 内建的 `string.buffer`（`src/lj_buf.h`、`src/lib_buffer.c`、`src/lj_ffrecord.c:1169`）正好与 `resty.core.base` 互补 [[23]](https://luajit.org/ext_buffer.html)。其核心结构 `SBufExt` 在 LP64 下仅占 72 B，具备四项零拷贝优势：

1. **全核心方法 `LJLIB_REC(.)` JIT 内联**：`reset`、`skip`、`set`、`put`、`putf`、`putcdata`、`get`、`reserve`、`commit`、`ref`、`__tostring`、`__len` 全部由 `recff_sbufx_*` 编为原生 IR，无 `BC_FUNCC` 退回。
2. **`buf:set(str_or_cdata, len)` COW 零拷贝借用**：`lib_buffer.c:108-111` 置位 `SBUF_FLAG_COW` 并以 `sbx->cowref` 加写屏障锚住源对象，读消费 0 字节拷贝，仅在写入时才触发写时复制。
3. **`buf:reserve(sz)` + `buf:commit(n)` 与 `buf:ref()` 直通 FFI 指针**：`reserve` 返回 `uint8_t *` 供 C 函数直接写入，`ref` 返回读指针与长度直传 C 函数消费，全程绕开 `ffi.string` 保持 0 B 中间 `GCstr`。
4. **分层治理与高水位 `buf:free()` 守卫**：≤ 4 KiB 单步同步 OpenResty 调用走 `base.get_string_buf()`；> 4 KiB 或跨步 FFI 流水线复用 Worker 级 `string.buffer`，常规请求毕调 `buf:reset()` 零分配复用，遇偶发超大包超阈值（如 256 KiB）后调 `buf:free()` 归还底层内存，防止永久抬高全节点常驻 RSS：

```lua
local buffer = require "string.buffer"
local HIGH_WATER_BYTES = 256 * 1024
local worker_buf = buffer.new(16 * 1024)

local function hash_chunks_zero_gcstr(chunks, c_hash_fn, out_digest)
    worker_buf:reset()
    for i = 1, #chunks do worker_buf:put(chunks[i]) end
    local ptr, len = worker_buf:ref()  -- 零 GCstr 直传 FFI
    c_hash_fn(ptr, len, out_digest)
    if len > HIGH_WATER_BYTES then worker_buf:free() else worker_buf:reset() end
end
```

![四种响应体组装与 FFI 缓冲路径的拷贝和峰值对照](assets/20-openresty-lua-resty-core-ffi/fig-08.svg)

---

## 5. 典型故障与公开事故：ReDoS 停服、PCRE2 堆破坏与跨 fork 崩溃

以下三起真实公开事故分别击中正则回溯失控、PCRE2 迁移越界与 macOS `MAP_JIT` 跨 `fork()` 三处深水雷区，均取自一手工程复盘与上游补丁；末节给出基于 `calc/20.py` 的 16 Worker 网关改造示意算例。

### 5.1 【公开事故】Cloudflare 全球 WAF 正则 ReDoS 引发 27 分钟 502 停服（2019）

2019 年 7 月 2 日 13:42 UTC，Cloudflare 通过 TeamCity 测过并经 Quicksilver 键值库秒级推向全球 180 余座城市的一条 WAF XSS 规则（处于「simulate」仅观测模式），上线数秒即令全球处理 HTTP/HTTPS 流量的边缘 CPU 齐刷刷打满 100%，前线服务返回大面积 502；14:00 UTC 定位 WAF，14:07 UTC 全局摘除 WAF，14:09 UTC 流量与 CPU 恢复，停服持续 27 分钟（14:52 UTC 复通）[[26]](https://blog.cloudflare.com/details-of-the-cloudflare-outage-on-july-2-2019/)。

触发回溯的精确正则片段如下：

```text
(?:(?:\"|'|\]|\}|\\|\d|(?:nan|infinity|true|false|null|undefined|symbol|math)|`|\-|\+)+[)]*;?((?:\s|-|~|!|{}|\|\||\+)*.*(?:.*=.*)))
```

末尾 `.*(?:.*=.*)` 在两个无锚定贪婪 `.*` 间制造超线性回溯。Cloudflare 当时的 OpenResty / Lua WAF 底层走回溯型 PCRE，且数周前一次降 CPU 重构意外移除了限制单条正则过度耗核的运行时保护（类 `lua_regex_match_limit` 护栏）。单线程事件循环一旦被回溯锁死，同 Worker 全部连接即刻饿死，甚至连自家内部 Jira 与构建系统也一并失联。事后 Cloudflare 立即恢复 CPU 保护、逐条审计全部 3,868 条规则并加入性能剖析门禁，同时加速将 WAF 迁向线性时间复杂度的 RE2 / Rust 正则引擎。

![WAF 正则回溯锁死 Worker 与 PCRE2 止损时序对照](assets/20-openresty-lua-resty-core-ffi/fig-09.svg)

### 5.2 【公开事故】OpenResty 1.25.3.1 迁移 PCRE2 致 DFA 连续匹配越界堆破坏崩溃（2024）

2024 年 3 月 OpenResty 1.25.3.1 默认切向 PCRE2 后，社区在 `--with-no-pool-patch` 构建下运行 `t/048-match-dfa.t` 稳定复现 Nginx Worker 堆破坏崩溃 `free(): invalid next size (fast)`（`lua-nginx-module` PR `#2290` / `#2291`）[[27]](https://github.com/openresty/lua-nginx-module/pull/2291)。极简复现仅两行：`ngx.re.match("hello", "(a)(a)(a)")` 紧接 `ngx.re.match("world", "w", "d")`。

根因在于 PCRE1 与 PCRE2 的偏移口径错位叠加全局 `ngx_regex_match_data` 不收缩：第一次调用 3 捕获正则将全局 `ngx_regex_match_data` 扩至 4 对（`n = 4`）；第二次 DFA 正则编译时仅为 `re->captures` 分配 `ovecsize = 2` 个 `int`（8 B），执行时复用旧 `match_data` 且旧截断逻辑误按 PCRE1 三倍口径计算，导致拷贝循环向 8 B 缓冲写入 8 个 `int`（32 B），**实实在在越界写穿 24 B**（`calc/20.py`：`32 - 8 = 24 B`）踩烂相邻堆头。2024 年 3 月 8 日合入的 PR `#2291` 将执行期变量更名为 `ovecpair`、PCRE2 编译期分配改为 `(captures + 1) * 2` 并强制 `if (n > ovecpair) n = ovecpair;` 硬截断，根除了越界窗口。

### 5.3 【公开事故】Kong / OpenResty macOS `init_by_lua*` PCRE `MAP_JIT` 跨 `fork()` 致 Worker `SIGSEGV`（2019–2024）

2019 年 4 月，macOS Mojave 上通过 Homebrew 运行 Kong 1.1.0（`ngx_lua 10013` + PCRE 8.43）的用户访问 Admin API 8001 端口即触发 Worker `SIGSEGV` 空响应崩溃（`Kong/kong#4471`）[[28]](https://github.com/openresty/lua-resty-core/pull/247)。原因是 PCRE 8.43+（含 PCRE2 10.x）在 macOS 为 JIT 页传入 `mmap(..., MAP_JIT)`，而 macOS 内核规定 `MAP_JIT` 映射不跨 `fork()` 继承；Kong 在 Master `init_by_lua*` 阶段以 `jo` 预编译并缓存正则后，Worker 继承缓存指针却丢失代码页映射，首请求跳入即段错误。

`lua-resty-core` PR `#240` 与 PR `#247` 在 `lib/resty/core/regex.lua:126-155, 432-502` 写入至今仍在生效的防卫逻辑：检测到 `jit.os == "OSX"` 且 `pcre_ver_num >= 843` 时启用 `no_jit_in_init`，在 `init` 阶段同时剥离 `j` 与 `o`（既防崩溃又防冷正则固化进缓存），进入 Worker 后再恢复正常 JIT 编译缓存。

### 5.4 【示意】单节点 16 Worker API 网关从旧路径迁至 `resty.core` + PCRE2 `jo` + 零拷贝缓冲改造算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/20.py` 可复算）。

设一座 16 Worker（16 vCPU）边缘 API 网关目标承载 30,000 req/s，单请求包含 12 次 Nginx 内核交互、4 条路由与安全正则匹配及 64 × 1 KiB = 64 KiB 响应体拼装输出：

| 维度 | 改造前（旧 C API + 漏 `o` 正则 + `..` 循环） | 改造后（`resty.core` FFI + PCRE2 `jo` + `ngx.print(table)`） | 改善倍率 |
|---|---|---|---|
| API 边界耗时（12 次） | 9.16 us/req | 3.016 us/req | 3.04 倍 |
| 正则耗时（4 条） | 72.00 us/req（逐请求 512 B 池重编+JIT） | 0.48 us/req（命中 1,024 槽 LRU + `find`/`res`） | 150.0 倍 |
| 64 KiB 组装耗时 | 28.00 us/req（63 个 `GCstr` + 2,079.0 KiB 拷贝） | 4.50 us/req（单趟 64.0 KiB 直拷 `ngx_buf_t`，0 B `GCstr`） | 6.22 倍 |
| 单请求 Lua 总耗时 | 109.16 us/req | 7.996 us/req | 13.65 倍 |
| 16 Worker 纯 CPU 上限 | 146,574 req/s（30,000 req/s 占 3.27 核 / 20.5%） | 2,001,001 req/s（30,000 req/s 占 0.24 核 / 1.5%） | 13.65 倍 |
| 30,000 req/s 临时分配 | 60,966.8 MiB/s（饱和 GC 与内存带宽） | 58.6 MiB/s（残余约 2 KiB/req） | 1,040 倍 |

改造前 60,966.8 MiB/s 的临时分配速率会先于 CPU 上限击穿内存带宽与 GC 步进；改造后单请求 CPU 提速 13.65 倍、临时分配降 1,040 倍，16 核中 Lua 层仅占 1.5%，为 TLS 与转发留足余量。

---

## 6. OpenResty FFI、PCRE2 与零拷贝缓冲生产治理 Runbook

将前述源码机制与事故教训整理为 12 条可在 CI、发布与巡检中落地的核查项：

- [ ] **锁定 `lua-resty-core` 与 `lua-nginx-module` 版本同源**：镜像构建期核对 `ngx.config.ngx_lua_version` 与 `resty.core.version` 配对，清理废弃的 `lua_load_resty_core` 指令，避免跨版本混装导致启动失败或结构体错位。
- [ ] **压测期用 `jit.v` 扫清热路径 `BC_FUNCC` 与 `NYIRETL`**：配合 [LJT-22](./22-jit-v-dump-profile-systemtap-ebpf.md) 清查热循环内残留的旧 C API（如 `ngx.quote_sql_str`、`ngx.encode_args`、`ngx.decode_args` 或未 FFI 化的 `.so`）以及 `return ffi.new(...)` 尾调用。
- [ ] **按负载 P95 校准 `base.set_string_buf_size()`**：统计 `ngx.encode_base64`（3,072 B 零分配上限）与 `shdict:get`（4,096 B 零 `malloc` 上限）长度分布；高频 8–16 KiB 负载在 `init_worker` 调大 `str_buf_size`，超 64 KiB 只读对象迁入 Worker 级 `resty.lrucache`。
- [ ] **审计自定义 FFI 封装中的 `get_string_buf()` 重入安全**：确认持有共享 `str_buf` 期间无用户回调与 Cosocket `yield`；存在重入风险的路径参照 `re_sub_func_helper` 传 `must_alloc = true` 或改用独立 `string.buffer`。
- [ ] **CI 静态扫描全仓 `ngx.re.*` 核查 `jo` 与动态拼参**：确认静态正则均带 `jo`；避免将请求参数、用户 ID 拼入正则模板打穿默认 1,024 槽 LRU 触发 150 倍编译风暴。
- [ ] **按规则基数 1.5–2 倍设置 `lua_regex_cache_max_entries`**：清点 `match`/`find` 及 `sub`/`gsub` 静态规则总量（留意 `regex_sub_*_cache` 满额后不淘汰而是退化重编），显式扩容缓存上限并监控 Worker 内存。
- [ ] **全集群显式配置 `lua_regex_match_limit` 熔断 ReDoS**：不留默认值 0（PCRE2 默认 10,000,000），在 `http {}` 设为 10,000–100,000 并对 `pcre_exec() failed: -47` 建立实时告警与规则回滚联动。
- [ ] **高危外部或租户正则走 DFA（`d`）或线性引擎隔离**：WAF 与租户路由规则上线前先跑静态复杂度扫描拦截嵌套量词（如 `(a+)+`、`.*(?:.*=.*)`），无法静态收口则切 DFA（不混 `j`）或外移 RE2 / Rust 线性正则库。
- [ ] **核查 PCRE2 版本补丁与 `jit_stack_size` 容量**：确认生产 `lua-nginx-module` 已含 PR `#2291` 修复（防连续常规捕获+DFA 24 B 堆越界）；若日志现 `-48`（`PCRE2_ERROR_JIT_STACKLIMIT`），在 `init_worker` 调大 `ngx.re.jit_stack_size`（不低于 32 KiB）。
- [ ] **热路径正则优先用 `ngx.re.find`，多捕获复用 `res` / `ctx`**：仅判匹配或取位置用 `ngx.re.find(..., "jo", ctx, nth)` 免表与子串分配；多捕获场景清零复用 `res` 与 `ctx` 传入 `ngx.re.match`。
- [ ] **响应体与发包避免循环 `..`，紧凑数组表直传 `ngx.print`**：评审拦截循环 `s = s .. chunk`；用 `table.new(n, 0)` 构造无稀疏洞、无非正整数键的纯数组表直传 `ngx.print(chunks)` / `tcpsock:send(chunks)`，走 `ngx_buf_t` 单趟直拷。
- [ ] **Worker 复用 `string.buffer` 配齐高水位 `buf:free()` 守卫**：对接 FFI 压缩/加解密流水线优先复用 `string.buffer` 搭配 `set()` / `reserve()` / `ref()` 零 `GCstr` 透传；常规请求 `reset()`，超峰值阈值（如 256 KiB）后 `free()` 归还内存防常驻 RSS 锁高。

---

## 延伸阅读

- [LJT-02｜GCstr 字符串驻留、哈希抗碰撞（SipHash）与 string.buffer 零拷贝](./02-gcstr-interning-hash-buffer.md)：深入 `lj_str_new()` 驻留开销与 `SBufExt` 底层实现。
- [LJT-03｜GCtab 混合表：数组/哈希双段、Brent 散列与 OpenResty table 扩展](./03-gctab-array-hash-brent.md)：回顾 `table.new` / `table.clear` 复用机制。
- [LJT-12｜NYI 字节码、Trace Abort 风暴、Blacklist 惩罚与 JIT 参数调优](./12-nyis-trace-aborts-jit-tuning.md)：盘点全量 `LJ_TRERR_*` 与 Trace Stitching 边界。
- [LJT-16｜FFI C 调用 ABI、JIT 内联消除封箱与 C Callback 性能陷阱](./16-ffi-ccall-callbacks-jit-inlining.md)：追踪 `IR_CALLXS` 寄存器分配与 macOS 多参数 ABI。
- [LJT-19｜ngx.shared.DICT 红黑树/LRU slab 锁与 worker 级 resty.lrucache](./19-openresty-shdict-lrucache-locks.md)：对照 `shdict` 锁临界区与 `resty.lrucache` 协同。
- [LJT-21｜openresty/luajit2 增强分支与云原生网关（Kong/APISIX）热路径实践](./21-openresty-luajit2-extensions-kong-apisix.md)：看 Kong 与 APISIX 如何组合零分配网关热路径。
- [LJT-22｜jit.v / jit.dump、lj_profile 采样、OpenResty XRay/eBPF 火焰图与排障](./22-jit-v-dump-profile-systemtap-ebpf.md)：掌握 `jit.v` 与混合栈火焰图诊断方法。
- 兄弟书对照：[《Nginx 运维与开发实战》](https://zyaochen.github.io/nginx-devops/)、[《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)、[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)、[《SRE-Runtime》](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] OpenResty / Mike Pall. openresty/luajit2 src/lj_record.c (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_record.c)

[2] OpenResty / Mike Pall. openresty/luajit2 src/lj_ffrecord.c (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_ffrecord.c)

[3] OpenResty / Mike Pall. openresty/luajit2 src/lj_crecord.c (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_crecord.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_crecord.c)

[4] OpenResty / Mike Pall. openresty/luajit2 src/lib_buffer.c (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_buffer.c](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lib_buffer.c)

[5] OpenResty / Mike Pall. openresty/luajit2 src/lj_buf.h (v2.1-20261117) (2026) [https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_buf.h](https://github.com/openresty/luajit2/blob/v2.1-20261117/src/lj_buf.h)

[6] OpenResty (Yichun Zhang et al.). lua-nginx-module src/ngx_http_lua_util.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_util.c)

[7] OpenResty. lua-nginx-module src/ngx_http_lua_directive.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_directive.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_directive.c)

[8] OpenResty. lua-nginx-module src/ngx_http_lua_module.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_module.c)

[9] OpenResty. lua-nginx-module src/ngx_http_lua_variable.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_variable.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_variable.c)

[10] OpenResty. lua-nginx-module src/ngx_http_lua_shdict.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_shdict.c)

[11] OpenResty. lua-nginx-module src/ngx_http_lua_string.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_string.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_string.c)

[12] OpenResty. lua-nginx-module src/ngx_http_lua_headers.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_headers.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_headers.c)

[13] OpenResty. lua-nginx-module src/ngx_http_lua_regex.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_regex.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_regex.c)

[14] OpenResty. lua-nginx-module src/ngx_http_lua_pcrefix.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_pcrefix.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_pcrefix.c)

[15] OpenResty. lua-nginx-module src/ngx_http_lua_output.c (v0.10.31) (2026) [https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_output.c](https://github.com/openresty/lua-nginx-module/blob/v0.10.31/src/ngx_http_lua_output.c)

[16] OpenResty. lua-resty-core lib/resty/core.lua (v0.1.32) (2025) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core.lua)

[17] OpenResty. lua-resty-core lib/resty/core/base.lua (v0.1.32) (2025) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base.lua)

[18] OpenResty. lua-resty-core lib/resty/core/var.lua (v0.1.32) (2025) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/var.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/var.lua)

[19] OpenResty. lua-resty-core lib/resty/core/regex.lua (v0.1.32) (2025) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/regex.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/regex.lua)

[20] OpenResty. lua-resty-core lib/resty/core/shdict.lua (v0.1.32) (2025) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/shdict.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/shdict.lua)

[21] OpenResty. lua-resty-core lib/resty/core/ctx.lua (v0.1.32) (2025) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/ctx.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/ctx.lua)

[22] OpenResty. lua-resty-core lib/resty/core/base64.lua (v0.1.32) (2025) [https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base64.lua](https://github.com/openresty/lua-resty-core/blob/v0.1.32/lib/resty/core/base64.lua)

[23] Mike Pall. LuaJIT String Buffer Library Official Documentation (2026) [https://luajit.org/ext_buffer.html](https://luajit.org/ext_buffer.html)

[24] Philip Hazel (PCRE2 Project). PCRE2 Native API Documentation (pcre2_set_match_limit & pcre2_set_depth_limit) (2026) [https://www.pcre.org/current/doc/html/pcre2api.html](https://www.pcre.org/current/doc/html/pcre2api.html)

[25] Zoltan Herczeg / Philip Hazel (PCRE2 Project). PCRE2 Just-In-Time Compiler Support Documentation (2026) [https://www.pcre.org/current/doc/html/pcre2jit.html](https://www.pcre.org/current/doc/html/pcre2jit.html)

[26] John Graham-Cumming (Cloudflare). Details of the Cloudflare outage on July 2, 2019 (2019) [https://blog.cloudflare.com/details-of-the-cloudflare-outage-on-july-2-2019/](https://blog.cloudflare.com/details-of-the-cloudflare-outage-on-july-2-2019/)

[27] OpenResty. lua-nginx-module PR #2291: bugfix: correct offset vector memory allocation size for PCRE2 (2024) [https://github.com/openresty/lua-nginx-module/pull/2291](https://github.com/openresty/lua-nginx-module/pull/2291)

[28] OpenResty (Thibault Charbonnier et al.). lua-resty-core PR #247: improved heuristics for the PCRE MAP_JIT workaround on macOS (2019) [https://github.com/openresty/lua-resty-core/pull/247](https://github.com/openresty/lua-resty-core/pull/247)

---

上一篇：[LJT-19｜OpenResty 生产运行时与线上诊断｜ngx.shared.DICT 红黑树/LRU slab 锁与 worker 级 resty.lrucache](./19-openresty-shdict-lrucache-locks.md) · [目录](./README.md) · 下一篇：[LJT-21｜OpenResty 生产运行时与线上诊断｜openresty/luajit2 增强分支与云原生网关（Kong/APISIX）热路径实践](./21-openresty-luajit2-extensions-kong-apisix.md)
