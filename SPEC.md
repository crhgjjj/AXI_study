# Stream ↔ AXI4 DMA Datamover Master IP Specification

- **Top Module**: `axi4_master_top` (`axi_dma_frontend` + `axi4_wr_core` + `axi4_rd_core` + `axi4_skid_stage`)
- **Current Version**: `v1.1.0`
- **Last Updated**: `2026-12-23`
- **Protocol Compliance**: AMBA AXI4 (`ARM IHI 0022E`)
- **Static Sign-off Baseline**: `verilator --lint-only -Wall` (0 Warnings, `ENABLE_SKID_SLICE = 1 / 0`)

---

## 1. 版本变更记录（Revision History）

| 版本号 | 日期 | 变更摘要 |
| :--- | :--- | :--- |
| `v1.1.0` | `2026-12-23` | 四层模块化重构：将总顶层 `axi4_master_top` 重组为“1. 前端整形门控层（`axi_dma_frontend`）+ 2. 独立写协议引擎（`axi4_wr_core`）+ 3. 独立读协议引擎（`axi4_rd_core`）+ 4. 后级五通道打拍层（`axi4_skid_stage`）”，与 HTML 架构工作台 1:1 同步联动 |
| `v1.0.0` | `2026-12-23` | 建立双向 `Stream ↔ AXI4` 流式 DMA 数据搬运主控 IP 初始基线规格书 |

---

## 2. IP 定位（Positioning）

本 IP 为**全双工双向流式 DMA 数据面主控引擎（`Stream ↔ AXI4` Datamover Master）**，负责在北向字节对齐数据流（Stream）与南向内存映射总线（Memory-Mapped AXI4）之间执行高并发数据搬运：

- **写通路（`S2MM` / `Stream-to-AXI4`）**：接收宏观写描述符（任意字节起始地址与字节总长）及 Byte-0 紧致对齐的输入数据流，自动完成跨页/拍数拆包、字节移位对齐、`WSTRB` 生成、多 ID 并发乱序写销账与宏观状态合并。
- **读通路（`MM2S` / `AXI4-to-Stream`）**：接收宏观读描述符，自动完成拆包、多 ID 并发读发射、乱序与拍级交织重排（ROB）、逆向字节解包，向北向输出带 `keep / last / resp` 的 Byte-0 紧致对齐数据流与宏观完成状态。
- **职责边界**：纯数据面执行核（不含 CSR 配置从接口、描述符链表抓取器与中断控制器）。`axi4_wr_core`、`axi4_rd_core` 与 `axi4_skid_stage` 均可作为独立标准 AXI4 积木单独例化复用。

### 模块层次树（Module Hierarchy）

```text
axi4_master_top.sv                      [四层总顶层: 1:1 对应 HTML 架构工作台全景图]
├── 1. u_frontend_shaper (axi_dma_frontend.sv)  [北向流式整形整流、跨读写门控与宏观合并层]
│   ├── u_wr_splitter         (axi_burst_splitter.sv)
│   ├── u_rd_splitter         (axi_burst_splitter.sv)
│   ├── u_sys_guard           (axi_sys_guard.sv)
│   ├── u_wr_realign_cfg_fifo + u_wr_realigner (axi_byte_realigner.sv)
│   ├── u_rd_realign_cfg_fifo + u_rd_realigner (axi_rd_byte_realigner.sv)
│   └── u_macro_merger        (axi_macro_done_merger.sv)
├── 2. u_wr_core         (axi4_wr_core.sv)      [独立 AXI4 写协议引擎: AW / W / B]
│   ├── u_aw_cmd_fifo         (axi_fwft_fifo.sv)
│   ├── u_w_cmd_fifo          (axi_fwft_fifo.sv)
│   └── u_wr_scoreboard       (axi_wr_scoreboard.sv)
├── 3. u_rd_core         (axi4_rd_core.sv)      [独立 AXI4 读协议引擎: AR / R]
│   ├── u_ar_cmd_fifo         (axi_fwft_fifo.sv)
│   └── u_read_rob            (axi_read_rob.sv)
└── 4. u_skid_stage      (axi4_skid_stage.sv)   [南向后级五通道打拍层: 5 × axi_skid_slice.sv]
```

---

## 3. 参数规格（Parameters）

| 参数名 | 默认值 | 合法约束 | 定义 |
| :--- | :---: | :--- | :--- |
| `ADDR_WIDTH` | `32` | `≥ 13` | AXI4 字节地址位宽（bit） |
| `DATA_WIDTH` | `64` | `8 ~ 1024`（2 的幂） | 数据总线位宽（bit），`STRB_WIDTH = DATA_WIDTH / 8` |
| `ID_WIDTH` | `4` | `≥ 1` | AXI4 事务 ID 位宽（支持 `2^ID_WIDTH` 个独立 ID） |
| `LEN_BYTES_W` | `16` | `≥ 13` | 北向单条宏观命令字节长度位宽（默认最大 `64KB - 1`） |
| `MAX_OSD` | `4` | `≥ 2`（2 的幂） | 读/写各自最大并发在途子突发深度 |
| `MAX_BURST_BEATS` | `16` | `2 ~ 256`（2 的幂） | 单笔子突发拍数上限及 Read ROB 单槽容量 |
| `ENABLE_SKID_SLICE` | `1'b1` | `1'b0` / `1'b1` | 南向五通道全双向零气泡寄存器切片开关 |

---

## 4. 接口规格（Interface Signals）

### 4.1 全局与系统控制接口
- `clk` (`input, 1b`)：全局同步时钟，上升沿采样。
- `rst_n` (`input, 1b`)：全局异步低有效复位（需外部保证同步释放）。
- `drain_req` (`input, 1b`)：在途事务排空请求（拉高后封锁新请求进入内核）。
- `drain_ack` (`output, 1b`)：在途事务排空完成确认（读写内核与追踪表全空时拉高）。
- `raw_stall_mon` (`output, 1b`)：同地址 `RAW` 冲突读拦截状态监测指示。

### 4.2 北向 `S2MM` 写接口（Stream-to-AXI4）
- **宏观写命令通道**：`wr_req_valid`, `wr_req_ready`, `wr_req_id[ID_WIDTH-1:0]`, `wr_req_addr[ADDR_WIDTH-1:0]`, `wr_req_bytes[LEN_BYTES_W-1:0]`（`≥ 1`）, `wr_req_size[2:0]`, `wr_req_burst[1:0]`, `wr_req_lock`, `wr_req_cache[3:0]`, `wr_req_prot[2:0]`, `wr_req_qos[3:0]`。
- **写输入数据流通道**：`wr_tx_valid`, `wr_tx_ready`, `wr_tx_data[DATA_WIDTH-1:0]`（有效字节从 Byte 0 起连续紧致排列）。
- **写完成状态通道**：`wr_macro_done`（宏观完成单拍脉冲）, `wr_macro_done_id[ID_WIDTH-1:0]`, `wr_macro_resp[1:0]`, `wr_sub_done`（子突发级调试脉冲）。

### 4.3 北向 `MM2S` 读接口（AXI4-to-Stream）
- **宏观读命令通道**：`rd_req_valid`, `rd_req_ready`, `rd_req_id[ID_WIDTH-1:0]`, `rd_req_addr[ADDR_WIDTH-1:0]`, `rd_req_bytes[LEN_BYTES_W-1:0]`（`≥ 1`）, `rd_req_size[2:0]`, `rd_req_burst[1:0]`, `rd_req_lock`, `rd_req_cache[3:0]`, `rd_req_prot[2:0]`, `rd_req_qos[3:0]`。
- **读输出数据流通道**：`rd_rx_valid`, `rd_rx_ready`, `rd_rx_data[DATA_WIDTH-1:0]`（Byte 0 起连续紧致排列）, `rd_rx_keep[STRB_WIDTH-1:0]`（有效字节掩码）, `rd_rx_resp[1:0]`, `rd_rx_last`（宏观任务末拍指示）。
- **读完成状态通道**：`rd_macro_done`（宏观完成单拍脉冲）, `rd_macro_resp[1:0]`, `rd_sub_done`（子突发级调试脉冲）。

### 4.4 南向标准 AXI4 Master 接口
- **写地址（AW）**：`m_axi_awid`, `m_axi_awaddr`, `m_axi_awlen[7:0]`, `m_axi_awsize[2:0]`, `m_axi_awburst[1:0]`, `m_axi_awlock`, `m_axi_awcache[3:0]`, `m_axi_awprot[2:0]`, `m_axi_awqos[3:0]`, `m_axi_awvalid`, `m_axi_awready`。
- **写数据（W）**：`m_axi_wdata`, `m_axi_wstrb`, `m_axi_wlast`, `m_axi_wvalid`, `m_axi_wready`（无 `WID`）。
- **写响应（B）**：`m_axi_bid`, `m_axi_bresp[1:0]`, `m_axi_bvalid`, `m_axi_bready`。
- **读地址（AR）**：`m_axi_arid`, `m_axi_araddr`, `m_axi_arlen[7:0]`, `m_axi_arsize[2:0]`, `m_axi_arburst[1:0]`, `m_axi_arlock`, `m_axi_arcache[3:0]`, `m_axi_arprot[2:0]`, `m_axi_arqos[3:0]`, `m_axi_arvalid`, `m_axi_arready`。
- **读数据（R）**：`m_axi_rid`, `m_axi_rdata`, `m_axi_rresp[1:0]`, `m_axi_rlast`, `m_axi_rvalid`, `m_axi_rready`。

---

## 5. 已实现功能规格（Implemented Feature Specs）

### 5.1 握手、通道解耦与物理时序
- 读写五通道完全独立、全双工并行运行。
- 源端 `AWVALID / WVALID / ARVALID` Sticky 保稳且绝不组合依赖对端 `READY`；宿端 `BREADY / RREADY` 仅由本地状态驱动，不组合依赖对端 `VALID`。
- `AW` 与 `W` 采用双队列分叉异步发射，支持跨多笔 `W-before-AW`、`AW-before-W` 及同拍完成。
- `ENABLE_SKID_SLICE = 1` 时，南向五通道均通过双槽 Skid Slice 实现双向纯寄存器端口隔离（零跨模块组合穿透、100% 满占空比零气泡）。

### 5.2 寻址、拆包与流式字节重排
- 突发模式：支持 `FIXED (2'b00)`、`INCR (2'b01)`、`WRAP (2'b10)`。
- 自动拆包（`INCR`）：按 **4KB（`0x1000`）页边界** 与 **`MAX_BURST_BEATS` 拍数上限** 自动切分宏观请求；`FIXED / WRAP` 请求整笔旁路透传。
- 窄传输（Narrow Transfer）：支持任意 `2^AxSIZE ≤ STRB_WIDTH`，读写两侧自动按地址低位执行动态 Byte Lane 轮转（`INCR`）、回绕（`WRAP`）或固定槽映射（`FIXED`）。
- 非对齐传输（Unaligned Transfer）：读写两侧各置 `2 × STRB_WIDTH` 滑动字节缓冲；写侧将紧致流移位至目标字节槽并生成首尾 `WSTRB`（第 2 拍起按 `2^AxSIZE` 自动取整对齐），读侧剥离无效字节重排为 Byte-0 紧致流并生成 `rd_rx_keep`。
- 宏观完成合并：自动追踪末子突发标志 `is_last_sub`，将拆包产生的多笔子突发合并为单次 `wr_macro_done` / `rd_macro_done` 及宏观末拍 `rd_rx_last`。

### 5.3 多在途（OSD）、多 ID 乱序与数据交织
- 读写各自支持最多 `MAX_OSD` 笔子突发并发在途。
- 写通路无交织与乱序销账：`W` 数据流严格按 `AW` 入队顺序逐串连续发送（零写交织）；写计分板支持异 `BID` 乱序销账与乱序 `wr_macro_done_id` 上报，同 `BID` 凭带符号单调序号严格按最老顺序销账。
- 读通路缓冲预留与乱序/交织整序：Read ROB 静态预分配 `MAX_OSD × MAX_BURST_BEATS` 拍缓冲空间（防北向反压憋死总线 `R` 通道）；支持异 `RID` 突发级乱序与拍级读数据交织（Beat-level Interleaving），同 `RID` 顺扫命中最早未完结槽位，北向输出按原始命令顺序切通（Cut-Through）整序吐出。

### 5.4 异常聚合、跨读写门控与边带透传
- 错误粘滞聚合：识别 `SLVERR (2'b10)` 与 `DECERR (2'b11)`（`resp[1] == 1`），跨读数据拍及跨拆包子突发粘滞保留首个错误码上报至 `wr_macro_resp / rd_macro_resp`，报错不截断突发拍数。
- 同地址 `RAW` 保序屏障：追踪所有已入核且未收到 `B` 响应的写子突发地址区间 `[base, end]`，硬件拦截地址相交的后续读子突发直至对应 `B` 响应返回。
- 在途优雅排空（Graceful Drain）：支持 `drain_req / drain_ack` 停机握手，确保无悬空 OSD 事务时安全进入软复位或时钟门控。
- 属性透传：宏观命令握手时锁存并透传 `AxLOCK`、`AxCACHE`、`AxPROT`、`AxQOS`。

---

## 6. 当前版本约束与未实现项（Known Limitations in `v1.1.0`）

1. **单笔突发拍数上限**：总顶层默认 `MAX_BURST_BEATS = 16`，长 `INCR` 自动切分为 `≤ 16` 拍，默认配置下不发出 `17 ~ 256` 拍的单笔突发。
2. **`FIXED` 长度约束**：拆包器未对 `FIXED` 做切分，北向发起的 `FIXED` 请求总拍数须 `≤ min(16, MAX_BURST_BEATS)`。
3. **`WRAP` 参数约束**：内部未做非法 `WRAP` 参数拦截，须由上游保证起始地址按 `2^AxSIZE` 对齐且拍数 `∈ {2, 4, 8, 16}`。
4. **写掩码模式**：北向 `wr_tx_data` 无配套字节掩码输入，不支持中间字节镂空的稀疏写（Sparse Write）与全 `0` `WSTRB` 空拍。
5. **跨读写屏障范围**：仅拦截子突发级 `RAW`（先写后读），未实现 `WAR`（先读后写）硬件拦截，且跨 4KB 写拆包期间未提前锁定尚未拆出的后序子区间。
6. **高级系统语义**：`AxLOCK / AxCACHE / AxPROT / AxQOS` 仅做端口透传，未实现 `EXOKAY` 独占成败判别及基于 `AxCACHE` 的差异化拆包/冲刷。
7. **其他裁剪项**：仅支持 Little-Endian 直通（无 BE-8 翻转）；不含 `AxREGION`、`xUSER`、C-Channel 低功耗接口及内置异步复位同步释放器。
