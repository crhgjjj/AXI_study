# AXI4 Progressive Design

一套面向**真实芯片前端微架构设计能力**的渐进式 **AMBA AXI4** 学习与可综合 RTL 工程。

不同于一上来直接扎进高度参数化、充满宏封装的工业级互联库（如 `pulp-axi`），本项目遵循工业界标准的 **“内核渐进演进（P1 $\rightarrow$ P2 $\rightarrow$ P3）+ 流式积木外挂（P4 / P5）”** 架构分层方法论，将 AXI4 拆解为 **20 项具体原子特性**（跨 4KB、非对齐、窄传输、拍级读交织、`W-before-AW`、`OSD`、`OoO`、`RAW` 保序、零气泡 `Skid Buffer` 等），逐层搭建出完整、可读、无警告的可综合 SystemVerilog IP。

---

## 项目进度

| 模块方向 | Phase 1<br>基础突发 | Phase 2<br>顺序 OSD | Phase 3<br>多 ID / OoO / 交织 | Phase 4<br>4KB / 窄 / 非对齐 / 合并 | Phase 5<br>Skid / RAW / Drain |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **AXI4 Master** | ✅ `axi4_master_p1` | ✅ `axi4_master_p2_osd` | ✅ `axi4_master_p3_ooo` | ✅ `splitter / realigner / merger` | ✅ `skid_slice / sys_guard` |
| **AXI4 Master 总顶层** | — | — | — | — | ✅ **`axi4_master_top.sv`** |
| **AXI4 Slave** | ⬜ 下一阶段 | ⬜ 下一阶段 | ⬜ 下一阶段 | ⬜ 下一阶段 | ⬜ 下一阶段 |

---

## 完整 Master 架构总览 (`axi4_master_top.sv`)

```mermaid
flowchart LR
    subgraph L["1. 北向前端整形、宏观合并 & 系统门控 (P4 / P5B)"]
        direction TB
        WS["axi_burst_splitter (写拆包)"]
        RS["axi_burst_splitter (读拆包)"]
        GD["axi_sys_guard (RAW 保序 / 优雅排空)"]
        WRE["axi_byte_realigner (写重排 / 窄轮转)"]
        RRE["axi_rd_byte_realigner (读逆向解包)"]
        MRG["axi_macro_done_merger (宏观完成合并)"]
    end

    subgraph C["2. 协议与并发乱序内核 Core (P1 → P2 → P3)"]
        direction TB
        WF["写 OSD 门控 & u_aw/w_cmd_fifo"]
        WD["AW / W 独立发送器 (W 无交织)"]
        WB["axi_wr_scoreboard (乱序 BID 销账)"]
        RA["读准入 & u_ar_cmd_fifo"]
        RR["axi_read_rob (乱序 & 拍级读交织重排)"]
    end

    subgraph R["3. 南向高频时序层 (P5A)"]
        direction TB
        SL["5 × axi_skid_slice (双向纯 FF 零气泡)"]
    end

    WS --> GD --> WF --> WD --> SL
    WRE --> WD
    SL --> WB -. "B 响应销账解 RAW" .-> GD
    WB --> MRG
    RS --> GD --> RA --> SL
    SL --> RR --> RRE --> MRG
```

---

## 目录结构

```text
axi4_progressive_design/
├── README.md                         # 项目总览与快速上手
├── Makefile                          # 一键全量 Verilator -Wall Lint & HTML 源码同步
├── LICENSE                           # MIT License
├── .gitignore                        # 常见 EDA / 仿真产物忽略规则
├── docs/
│   ├── 00_axi4_feature_plan.md       # 20 项原子 Feature 全景表与 5 阶段 Master/Slave 清单
│   ├── 01_axi_master_arch.html       # ★ 交互式微架构 ↔ RTL 双向对照工作台 (浏览器直接离线打开)
│   ├── 01_axi_master_arch.md         # Master 架构图与机制速查笔记
│   ├── 02_axi_master_dojo.html       # ★ 四关交互闯关道场 (口述打分 / 画波形 / 波形破案 / 预留 API)
│   └── 02_refinement_roadmap.md      # Master 深度复盘与微架构进阶打磨指南
├── filelist/
│   ├── master_p1.f                   # Phase 1 文件列表
│   ├── master_p2.f                   # Phase 2 文件列表
│   ├── master_p3.f                   # Phase 3 Core 文件列表
│   └── master_top.f                  # 完整 IP 总顶层 (11 个模块) 文件列表
├── scripts/
│   └── sync_html_rtl.py              # 修改 RTL 后自动重新同步至交互式 HTML 工作台
└── rtl/
    ├── common/
    │   ├── axi_fwft_fifo.sv          # 通用首字直通 (FWFT) 同步 FIFO 原语
    │   └── axi_skid_slice.sv         # [P5A] 全双向纯寄存器零气泡 Skid Slice
    └── master/
        ├── axi4_master_top.sv        # [Full IP Top ★] 完整总顶层 (支持 ENABLE_SKID_SLICE 配置)
        ├── axi4_master_p1.sv         # [P1] 单在途 (OSD=1) 五通道解耦基线 (学习对照快照)
        ├── axi4_master_p2_osd.sv     # [P2] 顺序 OSD=N + 读空间预留信用环 + 跨多笔写解耦
        ├── axi_wr_scoreboard.sv      # [P3] 多 ID 乱序 B 响应写计分板 (同 ID 按序号保序)
        ├── axi_read_rob.sv           # [P3] 循环分槽 Read ROB (支持乱序 & 拍级读交织)
        ├── axi4_master_p3_ooo.sv     # [P3] 多 ID 并发乱序核心顶层
        ├── axi_burst_splitter.sv     # [P4] 4KB/窄传输拆包 + FIXED/WRAP 自动旁路
        ├── axi_byte_realigner.sv     # [P4] 写侧 2×W 滑动字节重排 + 窄传输字节槽轮转 + WSTRB
        ├── axi_rd_byte_realigner.sv  # [P4] 读侧对称逆向字节解包 + rd_rx_keep
        ├── axi_macro_done_merger.sv  # [P4] 多 ID 写/读宏观完成合并 + 错误粘滞聚合
        └── axi_sys_guard.sv          # [P5B] 同地址 RAW 保序屏障 + OSD 优雅排空 (Graceful Drain)
```

---

## 快速上手

### 1. 打开交互式“架构 ↔ RTL 双向对照工作台”
直接用浏览器打开本地文件（完全离线运行，支持深/浅色切换、点击框图定位精确行号、点击源码反向点亮框图、内置 P2/P3/P4/P5 单拍周期推演器）：
```bash
open docs/01_axi_master_arch.html
```

### 2. 运行全量 Verilator 严格静态检查 (`-Wall`)
需要安装 `verilator`（macOS 可通过 `brew install verilator` 安装）：
```bash
make lint          # 依次检查 P1 / P2 / P3 / Top (ENABLE_SKID_SLICE=1 & 0) 全部 13 份 RTL
```
也可以单独检查任意阶段：
```bash
make lint-p1
make lint-p2
make lint-p3
make lint-top
```

### 3. 修改 RTL 后同步更新交互式 HTML 工作台
如果学习过程中修改了 `rtl/` 下的源码，运行一条命令即可把最新代码与行号重新同步到 `docs/01_axi_master_arch.html`：
```bash
make sync-html
```

---

## 推荐学习路线

1. 先通读 `docs/00_axi4_feature_plan.md`，建立 20 项 AXI4 原子特性的全局边界；
2. 打开 `docs/01_axi_master_arch.html`，按 **Tab 1 (全景) $\rightarrow$ Tab 2 (P2 写引擎) $\rightarrow$ Tab 3 (P2 读信用环) $\rightarrow$ Tab 4 (P3 Scoreboard & ROB) $\rightarrow$ Tab 5 (P4 4K/窄/重排/合并) $\rightarrow$ Tab 6 (P5 Skid & RAW) $\rightarrow$ Tab 7 (P1→P2→P3 演进)** 边推演周期边读右侧联动 RTL；
3. 最后通读总顶层 `rtl/master/axi4_master_top.sv`，观察所有独立模块如何通过标准流式接口与锁步配置队列无缝串接。
