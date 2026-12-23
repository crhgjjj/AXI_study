# AXI4 Progressive Design 深度复盘与进阶打磨指南

面向**“吃透 AXI4 协议深水区 + 锤炼芯片前端微架构设计能力”**的目标，本文档将当前 `v1.1.0` Master RTL 中的亮点之外的所有可打磨点，系统归纳为**四大能力维度、13 项具体课题**，并给出循序渐进的实操路线。

```mermaid
flowchart LR
    S1["1. 严谨性打磨<br/>(修隐藏 Bug & 脆弱边界)"] --> S2["2. 验证护栏建设<br/>(SVA 断言 + 随机反压 TB)"]
    S2 --> S3["3. 协议深水区闭环<br/>(宏观 RAW/WAR + 多 ID 范式)"]
    S3 --> S4["4. 工业级 PPA 进阶<br/>(0 气泡命令 + 切时序 + SRAM 化)"]
    S4 --> S5["5. 主从对偶大闭环<br/>(AXI4 Slave P1 ~ P5)"]
```

---

## 一、 严谨性打磨：真实隐藏 Bug 与脆弱边界修复

在没有交付压力的学习阶段，抓出“看似能过 Lint、但在特定激励组合下必挂”的边界问题，是培养**微架构严密性**的最佳途径。

### 1.1 非对齐 `FIXED` 突发的拍数计算失配（真实功能 Bug）
* **代码位置**：[`rtl/master/axi_burst_splitter.sv`](../rtl/master/axi_burst_splitter.sv)（第 69~85 行）与 [`rtl/master/axi_byte_realigner.sv`](../rtl/master/axi_byte_realigner.sv)（第 75~78 行）
* **问题复现**：AXI4 仅要求 `WRAP` 起始地址必须对齐，**允许 `FIXED` 突发使用非对齐起始地址**。假设发起 `burst = FIXED (2'b00)`、`size = 2 (4B)`、`addr = 0x1002`（窗口内偏移 2B）、`bytes = 4`：
  1. 在 [`axi_byte_realigner.sv`](../rtl/master/axi_byte_realigner.sv) 中，因 `FIXED` 地址恒定，每拍有效容量 `avail_lanes = 4 - 2 = 2` 字节，4 字节数据会被拆为 **2 拍** 发往写内核；
  2. 但在 [`axi_burst_splitter.sv`](../rtl/master/axi_burst_splitter.sv) 中，`beat_offset` 仅在 `is_incr` 时生效，`FIXED` 被置为 `0`，算出 `out_cmd_len = (4 - 1) >> 2 = 0`（即 **`AWLEN = 0`，仅 1 拍**）！
  3. **后果**：写内核在第 1 拍即拉高 `WLAST` 结单，重排器吐出的第 2 拍数据将残留在流管道中污染下一笔写事务或直接卡死。
* **打磨收获**：理解流式数据面拆包器与字节重排器之间的**“拍数契约守恒（Beat-Count Invariant）”**——控制面算出的 `AxLEN + 1` 必须严格等于数据面在所有合法寻址模式下吐出的总拍数（或明确在规格与入口硬件处限制 `FIXED` 的字节/拍数语义）。

### 1.2 跨模块旁路连线（Bypass Wiring）的脆弱性
* **代码位置**：[`rtl/master/axi_dma_frontend.sv`](../rtl/master/axi_dma_frontend.sv)（第 156~166 行及第 283~289 行）
* **问题剖析**：
  * `u_wr_splitter` 输出的 `wr_sp_id / addr / bytes` 穿过了 `u_sys_guard`，但同属该子突发的 `wr_sp_len / size / burst / is_last_sub` 以及单级锁存寄存器 `wr_misc_q`（`lock/cache/prot/qos`）却**绕过 `u_sys_guard` 直接连到了下游 Core 与 Merger**。
  * 当前之所以没出错，完全依赖 `u_sys_guard` 内部恰好是 `0` 拍纯组合逻辑且 `splitter` 是单槽阻塞状态机。一旦后续为了修时序在 `splitter` 或 `sys_guard` 插入哪怕 1 拍寄存器切片，控制属性与地址就会瞬间发生“张冠李戴”。
* **打磨收获**：养成前端流水线设计的铁律——**“Payload 随路全封装原则”**：同一笔事务的所有伴随属性必须打包成 `struct packed` 随同一组 `valid/ready` 握手同步流转，杜绝跨级隐式引用。

### 1.3 `EXOKAY (2'b01)` 在响应粘滞合并中的语义误判
* **代码位置**：[`rtl/master/axi_macro_done_merger.sv`](../rtl/master/axi_macro_done_merger.sv)（第 88~91 行）与 [`rtl/master/axi_rd_byte_realigner.sv`](../rtl/master/axi_rd_byte_realigner.sv)（第 170~171 行）
* **问题剖析**：AXI4 响应编码为 `00=OKAY`, `01=EXOKAY`, `10=SLVERR`, `11=DECERR`。当前粘滞逻辑判断 `resp != 2'b00` 即优先保留非零值；然而在独占访问（Exclusive Access）中，`EXOKAY` 代表独占成功，`OKAY` 反而代表**独占失败降级**——若多拍独占读中前拍 `EXOKAY`、后拍降级为 `OKAY`，粘滞保留 `EXOKAY` 会把失败误判为成功。
* **打磨收获**：理清 AXI4 四种响应码的真实状态机优先级（错误聚合与独占原子成败判别应分离处理）。

### 1.4 零长度请求（`req_bytes == 0`）的静默黑洞
* **代码位置**：[`rtl/master/axi_burst_splitter.sv`](../rtl/master/axi_burst_splitter.sv)（第 97 行）
* **问题剖析**：当上游误发 `in_cmd_bytes == 0` 时，`in_fire` 正常握手吃掉请求，但 `active_q <= (in_cmd_bytes != '0)` 保持为 `0`，下游不发任何子突发，上游永远收不到对应的 `wr_macro_done / rd_macro_done`，导致驱动或上层调度器永久挂死。
* **打磨收获**：工业级 IP 的**防御性边界设计**（要么入口拦截报错直接回异常完成脉冲，要么配备显式硬件错误状态位 + SVA 断言）。

---

## 二、 协议深水区专题：深化对 AXI4 本质的理解

> [!IMPORTANT]
> 很多初学者容易把“单通道保序”外推到全局，以下三个专题直接对应 AXI4 规范（`ARM IHI 0022E`）中最核心的系统级顺序与并发语义。

### 2.1 跨读写保序全景：宏观级 `RAW`、`WAR` 与异 ID `WAW`
* **常见协议误区**：认为“只要给先发的读和后发的写分配相同的 `AxID = 0`，总线就会按序执行”。**实际上 AXI4 规范（Section A6.2）明确规定：读通道与写通道之间没有任何顺序保证，即便使用相同的 `AxID`！**
* **当前设计的两处缺口**（见 [`rtl/master/axi_sys_guard.sv`](../rtl/master/axi_sys_guard.sv)）：
  1. **跨 4KB 宏观写的“半程 RAW 超车”**：`axi_sys_guard` 位于 `axi_burst_splitter` **之后**。当一笔跨 4KB 宏观写被拆为 `Sub0` 和 `Sub1` 时，`Sub0` 入核而 `Sub1` 仍停留在拆包器中；此时若北向发来访问 `Sub1` 地址的读请求，`sys_guard` 中尚未登记 `Sub1` 区间，读请求会直接超车读到旧数据。
  2. **缺少 `WAR`（先读后写）与异 ID `WAW`（跨 ID 写后写）屏障**：北向先读 `0x1000` 再写 `0x1000` 时，写请求未被拦截，可能在互联中超车覆盖旧值；对同一地址先后用 `AWID=1` 和 `AWID=2` 发起写请求时，后发的 `AWID=2` 也可能先落盘被旧值覆盖。
* **打磨方向**：将地址区间冲突检测前移至**宏观命令入口（拆包器之前）**，或支持可配置的跨读写全相关性屏障（`RAW` + `WAR` + 异 ID `WAW`）。

### 2.2 多 ID 的两种微架构范式：内部动态 Tag 池 vs 北向多流虚通道
* **代码现状**：写侧返回 `wr_macro_done_id` 支持北向乱序回收；但读侧 [`rtl/master/axi_read_rob.sv`](../rtl/master/axi_read_rob.sv)（第 97~103 行）强制按全局发起顺序（`head_idx`）向北向输出，且北向 `rd_rx_*` 不带 `rd_id`。
* **架构思考与升级选择**：
  * **范式 A（单流 DMA 加速型 — 内部自动 Tag Pool）**：如果北向本身只是单流按序消费者，其实**根本不该让北向手动指定 `rd_req_id`**，而应在 Master 内部做一个 **Dynamic ID Allocator**——无地址冲突的请求自动分配不同 `ARID` 发往南向并发跑，回 ROB 整序后按单流吐给北向，彻底释放南向多从机并发带宽。
  * **范式 B（多主控汇聚型 — Per-ID Virtual Channel）**：如果北向本来就是多个独立引擎（自带 `rd_req_id`），全局按 `head_idx` 吐出就会让慢从机的 `ID=0` 堵死早已回来的快从机 `ID=1`（**跨 ID 队头阻塞 HoL Blocking**）。此时应改为按 `RID` 独立就绪即弹出（仅保持同 ID 内部按序），并在北向输出 `rd_rx_id` 与 `rd_macro_done_id`。

### 2.3 主从对偶大闭环：完成 `AXI4 Slave (P1 ~ P5)`
仅写 Master 只能看到协议的一半，推进 [`00_axi4_feature_plan.md`](./00_axi4_feature_plan.md) 中规划的 **AXI4 Slave** 将补齐另外 5 块关键拼图：
1. **无 `WID` 下的跨多笔 `W-before-AW` 缓冲与按序配对**（Slave 最易写错的状态机）；
2. **非对齐突发的第 2 拍向下取整步进寻址**（如 `4B` 传输首拍 `0x01`，第 2 拍跳 `0x04` 而非 `0x05`）；
3. **报错不截断突发铁律**（首拍译码 `DECERR` 仍须吃光所有 `W` 直至 `WLAST`，或吐完 `ARLEN+1` 拍 `R` 并精确打上 `RLAST`）；
4. **对接 1~2 拍固有读延迟 SRAM 时的 `RREADY` 急停吸收**（防读出在途拍丢数或错位）；
5. **Exclusive Access Monitor（独占监视器）**：追踪原子监控地址区间并在第三方写碰撞时抑制内存写入、降级返回 `OKAY`。

---

## 三、 前端微架构与 PPA（性能 / 面积 / 时序）进阶训练

| 进阶课题 | 当前瓶颈定位 | 锻炼的核心前端能力 | 推荐微架构改造方案 |
| :--- | :--- | :--- | :--- |
| **3.1 消除短命令 50% 握手气泡** | [`axi_burst_splitter.sv`](../rtl/master/axi_burst_splitter.sv) 中 `in_cmd_ready = !active_q`，装入命令到发出首笔子突发再恢复 `ready` 至少耗时 2 拍 | **100% 满占空比控制通路设计** | 改为 `in_cmd_ready = !active_q \|\| (out_fire && out_cmd_is_last_sub)`（末笔子突发握手当拍直接装入下一条宏观命令，实现背靠背 `1 cmd/cycle` 零气泡） |
| **3.2 前端长组合链切分** | `Splitter` 减法移位 → `SysGuard` 多槽全位宽区间比较 → `Core` FIFO 满标志全组合直通 | **静态时序收敛（Timing Closure）与关键路径预判** | 将 `Payload` 全结构化打包后，在 `Splitter` 与 `SysGuard` 之间或 `SysGuard` 出口插入轻量级 [`axi_skid_slice.sv`](../rtl/common/axi_skid_slice.sv) |
| **3.3 宽总线字节重排器解耦** | [`axi_byte_realigner.sv`](../rtl/master/axi_byte_realigner.sv) 单拍串联 `shifted_buf` 与 `next_buf` 两级全动态字节移位，位宽扩至 `256/512b` 时面积/延迟激增 | **数据面宽总线 Crossbar / Barrel Shifter 优化** | 改“每拍全数组物理搬移左对齐”为 **环形字节缓冲（Circular Byte Ring Buffer）**：维护独立的 `wr_byte_ptr` 与 `rd_byte_ptr`，写入和读出仅各自经过单级旋转移位器（Rotator） |
| **3.4 Read ROB 存储体 SRAM 化** | [`axi_read_rob.sv`](../rtl/master/axi_read_rob.sv) 用二维触发器数组 `data_mem` 实现，大深度/宽位宽下综合面积昂贵 | **SRAM 潜伏期隐藏与流控对齐（ASIC 必考基本功）** | 抽象出 `1R1W Dual-Port SRAM` Wrapper（同步读 1 拍延迟），在 ROB 读出侧配 2 槽 **Prefetch Skid Buffer**，吸收北向 `rd_data_ready` 突然拉低时已在 SRAM 读出路上的 1 拍飞行数据 |

---

## 四、 验证与防御性设计（Design for Verification）

没有高压随机验证的复杂并发 RTL（尤其是 OoO + 拍级交织 + 跨多笔 `W-before-AW` + 滑动重排），几乎一定藏着周期巧合 Bug。

### 4.1 植入模块级 SVA（SystemVerilog Assertions）
* **AXI 接口协议断言**：`VALID` 拉高未握手前保稳（`$stable`）、`WLAST` 拍数严格等于 `AWLEN + 1`、`RVALID` 不早于 `AR` 握手、`BVALID` 不早于 `AW` 与 `WLAST`。
* **微架构内部不变量（Micro-arch Invariants）**：
  * [`axi_wr_scoreboard.sv`](../rtl/master/axi_wr_scoreboard.sv)：断言 `(b_valid && b_ready) |-> b_match_found`（防止非法 `BID` 被静默吞掉导致槽位永久泄漏）；
  * [`axi_read_rob.sv`](../rtl/master/axi_read_rob.sv)：断言 `(r_valid && r_ready) |-> (r_slot_hit && slot_wr_cnt_q[r_slot_idx] < MAX_BURST_BEATS)`；
  * 所有锁步配置队列与数据流在 `drain_ack` 拉高当拍必须全部回到 `empty` 与 `idle`。

### 4.2 搭建轻量级“折磨级”自校验仿真平台（Torture Testbench）
无需一上来就搭重型 UVM，用纯 SystemVerilog（配合 Verilator `--binary` / Icarus Verilog）即可搭出高含金量的闭环验证环境：
1. **行为级乱序/交织 AXI4 Slave BFM**：支持 `AWREADY / WREADY` 独立随机反压（故意制造 `W` 领先 `AW` 3 笔或 `AW` 领先 `W` 3 笔）、多 `RID` 随机拍级交织返回、随机注入 `SLVERR / DECERR`；
2. **字节级黄金参考内存模型（Byte-exact Golden Memory）**：北向随机发起任意字节起止（跨 4KB、1B~满位宽窄传输、`INCR/FIXED/WRAP`、同地址背靠背先写后读），自动逐字节比对落盘结果与读回紧致流。

---

## 五、 推荐的无压力分步打磨路线

> [!TIP]
> 建议每完成一步都同步更新 [`01_axi_master_arch.html`](./01_axi_master_arch.html)（运行 `python scripts/sync_html_rtl.py`），把交互式架构工作台一起打磨成个人代表作。

1. **Step 1 — 先立“照妖镜”（搭建验证闭环 + SVA）**：先搭好带随机反压、乱序交织 Slave BFM 与字节级 Scoreboard 的仿真环境，亲手用仿真波形复现 `1.1` 的非对齐 `FIXED` 错位和 `2.1` 的跨 4KB 半程 RAW 超车。
2. **Step 2 — 夯实严谨性与代码整洁度**：修复非对齐 `FIXED` 拍数、`req_bytes == 0` 边界、`EXOKAY` 语义，并将 `axi_dma_frontend` 内部的命令流重构为 `typedef struct packed` 全随路传递。
3. **Step 3 — 攻克系统级保序与零气泡命令流**：实现拆包器末拍无缝装填（`1 cmd/cycle` 零气泡），并将 `axi_sys_guard` 升级为宏观地址区间 `RAW + WAR + 异 ID WAW` 保序门控。
4. **Step 4 — 挑战 ASIC 硬核 PPA 改造**：选做“Read ROB 的 `1R1W SRAM + Prefetch Skid` 改造”与“环形指针式 `Byte Realigner` 重构”，体会高频大位宽数据面的真正设计手感。
5. **Step 5 — 开启 `AXI4 Slave (P1 → P5)` 对偶设计**：最后将自己写的 Master Top 与自己写的 Slave Top 背靠背（Back-to-Back）直连跑满随机压力测试，完成整个项目的终极闭环。
