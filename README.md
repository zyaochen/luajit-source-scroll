# LuaJIT 源码长卷

一本按「机制 → 源码 → 演进」三步讲清 LuaJIT 2.1（`v2.1` `b82d612fe6`）、`openresty/luajit2`（`v2.1-20261117`）与 `lua-nginx-module`（`v0.10.31`）的手绘读本。

正文在 [`book/`](book/README.md)，从总览 LJT-00 读起。在线阅读：<https://zyaochen.github.io/luajit-source-scroll/>；本地预览：`pip install -r docs-site/requirements.txt && mkdocs serve`。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

## 这本书在做什么

LuaJIT 用极小的一套 C 与 DynASM 汇编代码库，把 8 字节 NaN 装箱、Brent 混合表、寄存器字节码解释器、线性双向 SSA IR Trace JIT、Allocation Sinking、零封箱 FFI 与增量三色 GC 揉进了一台超紧凑虚拟机；而 OpenResty 将它嵌入 Nginx 单线程非阻塞事件循环，撑起了大量边缘接入与云原生 API 网关。

这本书的目标很朴素：让你写下一行 Lua 表操作、`ffi.new`、`ngx.socket.tcp`、`ngx.shared.DICT`、`ngx.re.match` 或调一个 `-O` JIT 参数时，知道它在 `LuaJIT/src/`、`openresty/luajit2/src/` 与 `lua-nginx-module/src/` 里对应哪段源码、为什么这样设计、线上踩过哪些真实生产坑。

- **22 篇正文 + 1 篇总览**，六阶段：值表示、容器与内存布局 → 字节码与 DynASM 解释器 → Trace JIT 编译与机器码生成 → 垃圾回收与内存分配器 → FFI 跨语言与 C 类型系统 → OpenResty 生产运行时与线上诊断
- **199 张手绘 SVG**（每篇 9 张 + 总览 1 张，统一由 [sketch-figure](https://github.com/zyaochen/skills) 引擎在 spec 上确定性生成，禁止 `<foreignObject>` 与外链字体）
- **66 起公开事故**（全部来自 LuaJIT、OpenResty、Cloudflare、Kong、Apache APISIX、Tarantool、Neovim、PowerDNS 等社区的公开 Issue、PR、CVE 与工程复盘）与 **6 条单命令探针**（[`probes/`](probes/README.md)：用本机 `luajit` 直接观察 `jit.status`、字节码、Trace 编译、NYI 中止、GC 统计与 FFI 结构体布局）
- **680 条一手引用**，全部来自上游三仓源码与公开工程复盘，全书已完成 22 篇独立事实核查与 108 项源码回填

它不教「Lua 语法入门」。它聚焦在：LuaJIT 怎么排对象内存、怎么录制与编译 Trace、为什么在 NYI/GC/MCode/Callback/shdict/PCRE2 边界下会抖动或崩溃，以及 OpenResty 网关如何协同治理这些边界。

## 源码基线

- [`LuaJIT/LuaJIT`](https://github.com/LuaJIT/LuaJIT) `v2.1`（commit `b82d612fe6`，2026-11-28）
- [`openresty/luajit2`](https://github.com/openresty/luajit2)（tag `v2.1-20261117`，commit `2769af8852`）
- [`openresty/lua-nginx-module`](https://github.com/openresty/lua-nginx-module)（tag `v0.10.31`，commit `4b21d8f5fd`）

全书结合 Mike Pall 的 LuaJIT 设计文档与 OpenResty 官方手册，逐条核对上述三仓源码实现、分支差异与 2026 年最新演进（GC64、回移 bitop 字节码、抗碰撞双层 ARX 哈希、`68354f4447` MCode 跳距修复、PCRE2 JIT、182 处 `ngx_http_lua_ffi_*` 裸 ABI 与 `lj_profile`/eBPF 混合态火焰图）。

## 目录结构

| 路径 | 内容 |
|---|---|
| `book/README.md` | LJT-00 总览、阅读路线与问题速查 |
| `book/NN-slug.md` | 第 NN 篇正文，文件名编号与标题里的 `LJT-NN` 一致 |
| `book/assets/NN-slug/fig-KK.svg` | 配图 SVG（已生成可直接浏览） |
| `figures/NN-slug/KK.json` | 配图 spec：判断句标题、结构要素、数字与来源 |
| `probes/` | 单命令编译器/运行时探针，说明见 [`probes/README.md`](probes/README.md) |
| `book.json` | 篇号前缀、阶段名与门禁阈值 |
| `tools/check_book.py` | 全书门禁：标题格式、引用一一对应、配图标题对账、Runbook 清单、篇幅与禁用词 |
| `tools/build_figures.py` | 从 spec 生成 SVG；`--check` 校验已提交的 SVG 是否与 spec 一致 |
| `mkdocs.yml`、`docs-site/` | 在线阅读站配置、构建钩子与锁定依赖 |

## 本地校验

```bash
python3 -m unittest discover -s tools     # check_book 单测
python3 -m unittest discover -s docs-site # MkDocs 构建钩子单测
python3 tools/check_book.py --all         # 全部 Markdown 门禁检查
python3 tools/build_figures.py --check    # 配图 spec ↔ SVG 一致性
```

## 限制

- 所有事实只用公开来源。「公开事故」标【公开事故】并附复盘或通告链接；按机制构造的算例标【示意】，参数与算式在正文给出；`probes/` 仅作机制层面的可复现观察，不替代真实线上流量压测。
- 算例与内存布局锚定 64 位 LP64 与 `LJ_GC64 = 1` 基线，不替代真实线上流量的基准压测。
- LuaJIT 2.1 采用滚动发布，OpenResty 组件也在持续迭代，内部行号与默认参数可能随上游更新变化。如发现过期或疏漏，欢迎提 Issue。

## 许可

[MIT](LICENSE)。文中引用的官方文档、源码注释与公开技术复盘，版权归原作者所有。
