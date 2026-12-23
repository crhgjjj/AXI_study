# 工业级 AXI4 Master 全阶段微架构指南（Phase 1 ~ Phase 5 全特性闭环）

> 交互式双向对照工作台请直接用浏览器打开同目录下的 `01_axi_master_arch.html`（完全离线可用，完整内嵌全部 **13 份** RTL 源码、精确行号双向联动、含 P2/P3/P4/P5 单拍周期推演器）。

---

## 一、 完整 AXI4 Master 三段式架构总图（`axi4_master_top.sv` 总顶层）

```mermaid
flowchart LR
    subgraph S1["1. 北向前端整形、宏观合并 & 系统门控 (P4 / P5B)"]
        direction TB
        WS["axi_burst_splitter (写 4K/窄拆包 + FIXED/WRAP旁路)"]
        RS["axi_burst_splitter (读 4K/窄拆包 + FIXED/WRAP旁路)"]
        GD["axi_sys_guard (RAW 保序屏障 & 优雅排空)"]
        WRE["axi_byte_realigner (写滑动字节重排 & 窄槽轮转)"]
        RRE["axi_rd_byte_realigner (读逆向字节解包 & rd_rx_keep)"]
        MRG["axi_macro_done_merger (多 ID 宏观完成合并 & 错误聚合)"]
    end

    subgraph S2["2. 协议与乱序调度内核 Core (axi4_master_p3_ooo.sv)"]
        direction TB
        WF["写 OSD 门控 & u_aw/w_cmd_fifo 分叉"]
        WD["AW / W 独立发送器 (W 无交织 + WLAST)"]
        WB["axi_wr_scoreboard (多 ID 乱序 B 销账 & 同 ID 保序)"]
        RA["读准入 & u_ar_cmd_fifo"]
        RR["axi_read_rob (乱序 & 拍级读交织重排)"]
    end

    subgraph S3["3. 南向高频时序层 (P5A)"]
        direction TB
        SL["5 × axi_skid_slice (双向纯 FF 零气泡切片)"]
    end

    WS --> GD --> WF --> WD --> SL
    WRE --> WD
    SL --> WB -. "wr_sub_done (解 RAW / 合并)" .-> GD
    WB --> MRG
    RS --> GD --> RA --> SL
    SL --> RR --> RRE --> MRG
```

---

## 二、 Master 阶段全部特性闭环说明

1. **Phase 1 & 2（顺序并发基线）**：`axi4_master_p1.sv`（`OSD=1`）$\rightarrow$ `axi4_master_p2_osd.sv`（`OSD=N` 双 FWFT 队列、跨多笔 `W-before-AW`、双未销账计数 `BREADY`、读空间预留信用环）。
2. **Phase 3（多 ID 乱序内核）**：`axi_wr_scoreboard.sv`（乱序 `BID` + 同 ID 按序号保序）+ `axi_read_rob.sv`（循环分槽 RAM 吸收拍级读交织并队头切通按序弹出）+ `axi4_master_p3_ooo.sv`。
3. **Phase 4（全数据面闭环）**：
   * `axi_burst_splitter.sv`：统一支持 `INCR`（满位宽/窄传输/非对齐）跨 4KB 切分，并对 `FIXED / WRAP` 自动旁路整笔透传；
   * `axi_byte_realigner.sv` & `axi_rd_byte_realigner.sv`：读写镜像对称的 `2 × STRB_WIDTH` 滑动字节队列，统一实现非对齐重排、窄传输（`2^AxSIZE`）Byte-lane 轮转、`FIXED/WRAP` 槽位步进与首尾 `WSTRB` / `rd_rx_keep` 生成；
   * `axi_macro_done_merger.sv`：消费 `is_last_sub`，在多 ID 写乱序与 ROB 保序读下将拆分的子突发归并为单次 `wr/rd_macro_done` 并粘滞聚合 `SLVERR/DECERR`。
4. **Phase 5（高频切片 & 系统安全）**：`axi_skid_slice.sv`（五通道双向纯寄存器零气泡切片）+ `axi_sys_guard.sv`（同地址写区间 RAW 屏障直至 `B` 返回 + `Graceful Drain` 安全排空）。

---

## 三、 完整 Master 目录树（全部 13 份 RTL 通过 `verilator --lint-only -Wall` 零告警）

```text
axi4_progressive_design/
├── docs/
│   ├── 00_axi4_feature_plan.md       # 20 项原子 Feature 全景表与 5 阶段 Master/Slave 清单
│   ├── 01_axi_master_arch.html       # 7 视图全阶段交互工作台 (13 份源码双向联动 + 周期推演)
│   └── 01_axi_master_arch.md         # 本文档
└── rtl/
    ├── common/
    │   ├── axi_fwft_fifo.sv          # 通用首字直通 (FWFT) 同步 FIFO
    │   └── axi_skid_slice.sv         # [P5A] 全双向纯寄存器零气泡 Skid Slice
    └── master/
        ├── axi4_master_top.sv        # [Full IP Top ★] 完整总顶层 (631 行, 全特性闭环)
        ├── axi4_master_p1.sv         # [P1] 单在途五通道解耦基线 (归档对照)
        ├── axi4_master_p2_osd.sv     # [P2] 顺序 OSD=N + 读空间预留信用环 + 跨多笔写解耦
        ├── axi_wr_scoreboard.sv      # [P3] 多 ID 乱序 B 响应写计分板 (同 ID 保序)
        ├── axi_read_rob.sv           # [P3] 多 ID 乱序 & 拍级读交织重排序缓冲 (ROB)
        ├── axi4_master_p3_ooo.sv     # [P3] 完整多 ID 乱序 Master 内核顶层
        ├── axi_burst_splitter.sv     # [P4] 4KB/窄传输拆包 + FIXED/WRAP 自动旁路
        ├── axi_byte_realigner.sv     # [P4] 写侧滑动字节重排 + 窄传输槽轮转 + WSTRB
        ├── axi_rd_byte_realigner.sv  # [P4] 读侧对称逆向字节重排 + 窄解包 + rd_rx_keep
        ├── axi_macro_done_merger.sv  # [P4] 多 ID 写/读宏观完成合并 + 错误粘滞聚合
        └── axi_sys_guard.sv          # [P5B] 同地址 RAW 保序屏障 & OSD 优雅排空门控
```
