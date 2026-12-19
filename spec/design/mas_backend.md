---
title: OpenPif（原 OPENPIF）后端微架构规格（IU/FPU/VU、L2/CIU/BUSIF、CSR、COP、CLUSTER）
type: composite
purpose: mas
status: pending
version: 0.2.1
created: 2026-11-12
audience: both
direction: output
tags: [design, mas, iu, fpu, vu, l2, ciu, busif, csr, cop, cluster]
related_docs:
  - architecture.md
  - ../spec/isa.md
  - ../spec/csr.md
  - ../spec/cache_mmu.md
  - ../spec/interrupt_bus.md
  - ../spec/coprocessor_interface.md
  - ../spec/sram_list.md
  - ../spec/ip_list.md
  - assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）后端微架构规格

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

本文是 `architecture.md` §2 中 **`openpif_iu`、`openpif_fpu`、`openpif_vu`、`openpif_l2`、`openpif_ciu`、`openpif_busif`、`openpif_csr`、`openpif_cop`、`openpif_cluster`** 九个 block 的微架构（MAS）。块边界、命名、里程碑一律继承 `architecture.md`，本文不修改。

**取证约定**

- 用户手册 = R3S1 Rev.11（442 页）：`R3S1 §x.y（PDF pNN / printed PP）`，printed = PDF − 27。
- 集成手册 = R2S1（82 页；R3S1 集成手册无公开件，A-16）：`IM-R2S1 §x（PDF pNN / printed PP）`。
- 手册未给出的实现选择记 `D-MAS-BE-nn`（本文决策，进 §11.3）；无法从手册或标准推出的量记 `UNV-BE-nn`（§11.2），RTL 不作判据。
- 标准补充（RVV 1.0、Zihpm/Sscofpmf、Debug 0.13.2、AXI/ACE）只在手册点名为「按某标准实现」处引用，标注 **[INFERENCE]**，不作 spec 溯源。
- 页码只来自 R3S1 用户手册与 R2S1 集成手册，不引用第三方 RTL。

| 我需要… | 章节 |
|---|---|
| 看 cluster 全局拓扑、时钟域、端口划分 | §1 |
| 整型执行：ALU/移位/乘除 SRT/分支/0 延时 move/forwarding | §2 |
| 浮点：半/单/**双精度**、Zfh/Zfa、fflags、装箱口径 | §3 |
| 矢量：VLEN=128、运算流水（访存在 LSU）、segment、mask/permute/reduce | §4 |
| L2：16 路、bank、partition、ECC、预取 | §5 |
| CIU：MESI、监听缓冲、旁路、LR/SC、DVM | §6 |
| BUSIF：ACE/AXI、DCP、LLP、DVM、outstanding | §7 |
| CSR：分区、trap/委托/中断、PMU、调试扩展寄存器 | §8 |
| 协处理器：req/resp、index 编码、非投机发送、回写 | §9 |
| Cluster：多 hart、L2 共享、中断路由、上下电 | §10 |
| 验收点、需求追溯、未决项、决策清单 | §11 |

## 0 通用约定

### 0.1 参数（W0）

| 参数 | 符号 | W0 值 | 出处 |
|---|---|---|---|
| 整数位宽 | `XLEN` | 64 | R3S1 表 1.3（PDF p32） |
| 向量位宽 | `VLEN` | 128（`vlenb`=16） | R3S1 §1.2.3（PDF p29–p30）、§19.3.3.7（PDF p392） |
| 物理/虚拟地址 | `PA` / `VA` | 40 / 39（SV39；SV48 可配） | R3S1 表 1.1（PDF p30–p31） |
| 核数 | `CORE_NUM` | 1（MVP）→ 4 | R3S1 表 1.1（PDF p30） |
| L1 | `L1I`/`L1D` | 64 KB，8 路，64 B 行（固定） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:124-136` |
| L2 | `L2_SIZE`/`L2_WAY` | 1 MB，16 路，64 B 行（固定） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:182-184` |
| L2 partition | `WAY_PER_GROUP`/`N_GROUP` | 2 way/group，8 group（A-35） | R3S1 §16.4.4（PDF p179）、§19.4.2.7（PDF p407） |
| 主接口 | `BIU_DW` | 128 bit，AXI4 或 ACE | R3S1 §11.1.1（PDF p127） |
| DCP | `DCP_DW`/`DCP_OSTD` | 128 bit，读 8 / 写 8（A-26） | R3S1 §11.2.1（PDF p138）；A-26 |
| LLP | `LLP_OSTD` | 7 读 / 12 写 每核（A-20） | R3S1 表 11.14（PDF p142）；A-20 |
| MSHR / refill | `N_MSHR` | D 16 / I 8（固定） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:95-96` |
| 总线读 tag | `BUS_RD_OST` | 8（7 refill + 1 NC 保留），§7.3.1 | UM p29「8 路并发」；§7.3 |
| busif 行缓冲 | `BIU_FILL_BUF` | 8（可降到 4 仍功能正确），§7.3.2 | §5.2、§7.3 |
| L2 在飞项 / bank | `L2_OST` | 4（2 bank × 4 = 8 = `N_MSHR`） | A-34；§5.8、§7.3.4 |
| L2 事务项 tag | `L2_OST_TAG_W` | `$clog2(2×L2_OST)` = 3（**不等于** `$clog2(BIU_FILL_BUF)`，见 §7.3.4） | §5.7、§7.3.4 |
| 协处理器 | `N_COP`/`PREDEF_COP` | 编码空间 32，预定义集 4 | R3S1 §12.2.2（PDF p146）、附录 B-7（PDF p324 起） |
| PMU 计数器 | `N_HPM` | `mhpmcounter3..10`（**8 个**），11–31 读 0 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:280` |
| ROB / ptag | `ROB_N` / `PTAG_W` | 256（在飞上限 128）/ 8 bit | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:86,99-101` |

### 0.2 时钟域与复位

| 域 | 时钟 | 频率关系 | 复位 | 说明 / 出处 |
|---|---|---|---|---|
| `clk_core` | `pll_cpu_clk` | 1× | `rst_n`（异步置位、同步释放） | 核内全部逻辑；`pad_core(x)_rst_b` 独立复位单核（IM-R2S1 PDF p37） |
| `clk_l2` | 派生 | = `clk_core` 或 2 分频 | `rst_n` | L2 RAM 访问 latency ≥ 2 时改用 2 分频（R3S1 §7.4.4 PDF p94） |
| `clk_sys` | 外部总线时钟 | `clk_sys:clk_core` = 1:1…1:8（或反向 1:N，N≤8） | `rst_sys_n` | 主接口/LLP/DCP 跨域经 `rtl/common/cdc_*`（R3S1 §2.3.3 PDF p39、§11.1.1 PDF p127、§11.3.1 PDF p141） |
| `clk_pic` | `pic_clk` | 与 `clk_core` 异步 | `rst_pic_n`（SoC） | pic_top 在 cluster 外（R3S1 §2.4.1 PDF p40；IM-R2S1 §4.3 PDF p38） |
| `tclk` | JTAG TCK | 异步 | `trst_b` | 仅 `tdt_dmi_top`/`tdt_mp_top`（R3S1 §13.1 PDF p148） |

- 除上述五域外**不允许**存在第六时钟域；L2 分频与总线跨域必须走 `rtl/common/cdc_*`（`architecture.md` §4）。
- `core(x)_pad_lpmd_b[1:0]` 与 `cpu_pad_no_op` 属 `clk_sys` 域输出（IM-R2S1 PDF p46）。

### 0.3 公共发射/写回契约（IDU ↔ 后端）

uop 打包形态与位宽取 `mas_frontend.md` §7.4（共 **448 bit**，含 7 bit 预留）；本节只给字段语义对应，两侧字面同步、语义唯一。

| 字段（**唯一集**，与 `mas_frontend.md` §7.4 逐字一致，D-11） | 位宽 | 方向 | 说明 |
|---|---|---|---|
| `uop_pc` | 64 | IDU→BLK | 指令 PC |
| `uop_insn` | 32 | IDU→BLK | 规范编码（压缩已展开） |
| `uop_len` | 1 | IDU→BLK | 0=16 bit、1=32 bit |
| `uop_op` | 10 | IDU→BLK | 微操作码（含单元/功能/回写类别） |
| `uop_rd_ptag` | 8 | IDU→BLK | 目的 ptag；0=不写回 |
| `uop_rs1_ptag` / `uop_rs2_ptag` / `uop_rs3_ptag` | 8×3 | IDU→BLK | 源 ptag（仅相关性/旁路匹配，不产生读口） |
| `uop_src1` / `uop_src2` / `uop_src3` | 64×3 | IDU→BLK | **源操作数数据**（RF 级读在 IDU 完成）；矢量 uop 第 0 拍低 64 bit、第 1 拍高 64 bit |
| `uop_imm` | 64 | IDU→BLK | 立即数（已符号扩展/移位）；矢量 uop 两拍分别承载 `v0[63:0]`/`v0[127:64]`（`vm=1` 时第 1 拍忽略） |
| `uop_rob_idx` | 7 | IDU→BLK | ROB 项号 |
| `uop_sq_idx` | 5 | IDU→BLK | LSU 访存队列槽号 |
| `uop_rm` | 3 | IDU→BLK | FP 舍入模式（`dyn` 时取 `frm`） |
| `uop_tag` | 8 | IDU→BLK | 分支/异常恢复标签（与 `iu_idu_bru_redirect_tag`、`idu_lsu_flush_tag` 同域） |
| `uop_vcfg` | 17 | IDU→BLK | `{vsew[2:0], vlmul[2:0], vl[7:0], vta, vma, vm}` |
| `uop_flags` | 6 | IDU→BLK | `{is_vec, is_fp, is_cop, is_atomic, is_grp_last, serial}`；`is_grp_last` 亦作两拍 uop 的末拍标记 |
| 预留 | 7 | — | 448 bit 定长；M2 起不得改宽度 |

**As-built（2026-12-11，FC-08 / SC-ILEN）：`uop_insn`/`uop_len` 的本仓口径。**
`rtl/common/openpif_types_pkg.sv` 的 `uop_t` 与上表的参考契约有两处有意偏差：
(1) `uop.inst` 保留**取指原文**（RVC 为 16 b 零扩展，不展开成 32 b；语义判型用
`is_fp`/`is_store` 等 decode 字段，见 `interface.md` §4 的 `is_fp` 行）；
(2) `uop.len` 是 **2 bit 编码**（`2'd0`=4 B、`2'd2`=2 B），不是 1 bit。
二者在 `D2`（`openpif_dec_lane`）由 `D1` 的 `openpif_dec_ilen` 写入，源唯一。
**`len`/`rvc` 有意不随 IQ 表项/sideband 传递**：发射后的长度一律由 IQ 透传的
原始 `inst[1:0]` 派生（`!= 2'b11` ⇔ 16 b），BJU 的链接值 `pc + len` 即由此得到
（`core_top.ebr_len` → `exec_top.br_link`）；ROB 串行项的 arch next-PC、debug
`ebreak` 的 `dpc` 同口径。契约与断言见 `frontend.md` §7 与 `backend.md` §7。

- **字段名唯一集（D-11）**：在线 bundle 只有上表这一套 `uop_<短名>`，本文不使用 `uop_dest_tag`/`uop_bp_tag`/`uop_rd_tag` 一类别名；`idu_`/`iu_`/`lsu_` 等块前缀只出现在**通道名**（如 `iu_idu_wb0_*`、`idu_lsu0_uop_o`），不进入字段名。位宽合计 448（64+32+1+10+8+24+192+64+7+5+3+8+17+6+7）。

写回（BLK → IDU，每 block 一组）：

| 字段 | 位宽 | 说明 |
|---|---|---|
| `wb_vld` | 1 | 写回有效 |
| `wb_ptag` | 8 | 目的 ptag，随 uop 原样回送 |
| `wb_data` | 64 / 128 | 标量 64 bit；向量 128 bit |
| `wb_rob_idx` | 7 | ROB 项号（标记完成） |
| `wb_flags` | 5 | FP `NV/DZ/OF/UF/NX`（仅标量浮点） |
| `wb_exc` / `wb_cause` / `wb_tval` | 1 / 5 / 64 | 执行期异常标记 + 原因码 + `tval`；`wb_cause` 5 bit，与前端 `lsu_idu_wb_cause_i` **同名同宽**（D-15），`wb_exc=1` 时两者同拍有效 |
| `done_bcast_vld` / `done_bcast_ptag` | 1 / 8 | 多周期单元完成广播：`vld=1` 的那一拍只携带 1 个 ptag，**仅释放记分牌/唤醒**，不携带数据（C-2；D-MAS-BE-03/15）；每个多周期单元单飞，故每单元每拍至多 1 个 ptag |

- **矢量 2 拍打包（D-MAS-BE-12，已按前端 §7.4 / C-1 冻结）**：`uop_flags.is_vec=1` 的 uop 在端口上占 **2 个连续拍**，其间不得插入其它 uop。第 0 拍 `uop_src1/2/3` = 各源低 64 bit、`uop_imm` = `v0[63:0]`；第 1 拍 = 各源高 64 bit、`uop_imm` = `v0[127:64]`（`uop_vcfg.vm=1` 时忽略第 1 拍 `imm`）。两拍的 `uop_pc`/`uop_tag`/`uop_rob_idx` 相同，**不增设 beat 位**。bundle 仍 448 bit。
- **写回通道条数（D-MAS-BE-13，已冻结）**：IU 3 组（`iu_idu_wb0/1/2_*`）、FPU 1 组、VU 1 组、LSU 1 组，均带 `wb_cause`/`wb_tval` 与 `done_bcast_vld/ptag`。
- **PRF/VR 归属**：GPR/FPR/VR 的物理寄存器堆与读口在 `openpif_idu`（RTU 归 IDU；R3S1 §2.2.5 PDF p38）。后端**不含**架构寄存器堆、**不读** PRF/VR；操作数数据随 uop 下发，后端只按 `uop_rd_ptag` 回写（C-2 裁决）。
- `uop_src*_rdy` 与 `uop_rd_class` **不上线**：就绪状态由发射队列项的 ready 位表达，寄存器类别由 `uop_op` 编码隐含（frontend §7.4）。
- 信号命名沿用 `mas_frontend.md` 的 `_o`/`_i` 后缀（**对端 = IDU 视角**）；§2.7/§3.6/§4.6/§8.8 表的方向列沿用该视角，不带后缀的写回/重定向信号按本 block 视角标注。
- 打包字段的 **bit 位置**以 `mas_frontend.md` §7.4 为准（**448 bit** 定长，M2 起不得改宽度）；本文只固定字段语义与方向。
- 所有 uop 结果在**退休边界**才对架构状态可见（R3S1 §5.1 PDF p71；§2.2.5 PDF p39）。


## 1 Cluster 拓扑

```mermaid
flowchart TB
  subgraph EXT["cluster 外部"]
    PIC["pic_top：PLIC+CLINT<br/>clk_pic"]
    TDT["tdt_dmi_top：JTAG 转 APB"]
    SYS["系统互连 / DDR / 外设"]
  end
  subgraph CL["openpif_cluster（PD_CPU）"]
    subgraph C0["core0（PD_CORE0）"]
      IFU0["IFU + L1I 32K"] --> IDU0["IDU/ROB/PRF"]
      IDU0 --> IU0["openpif_iu 5 端口 p0-p4"]
      IDU0 --> FPU0["openpif_fpu p5-p7"]
      IDU0 --> VU0["openpif_vu：is_vec 运算 uop"]
      IDU0 --> LSU0["LSU + L1D 32K：标量/矢量访存 uop（p8/p9）"]
      CSR0["openpif_csr"] --- IDU0
      COP0["openpif_cop"] --- IDU0
      IU0 --> WBU0["WBU/RTU 3 退休"]
      FPU0 --> WBU0
      VU0 --> WBU0
    end
    subgraph CN["core1..3 同构"]
      CNX["IU/FPU/VU/LSU/CSR/COP"]
    end
    CIU["openpif_ciu<br/>MESI + 2 监听缓冲 + snoop filter"]
    L2["openpif_l2 1MB/16 路<br/>2 tag bank + 2 data bank"]
    BIU["openpif_busif<br/>ACE/AXI 主口 + DCP 从口 + LLP 主口"]
    TDTMP["tdt_mp_top（PD_TDT）"]
    C0 --> CIU
    CN --> CIU
    CIU --> L2
    L2 --> BIU
    BIU --> SYS
    TDT --> TDTMP
    TDTMP --> C0
    TDTMP --> CN
  end
  PIC --> C0
  PIC --> CN
  CL --> PIC
```

**拓扑要点**

| 项 | 内容 | 出处 |
|---|---|---|
| 核内子系统 | IFU/IDU/IU/FPU/VU/LSU/RTU/MMU/PMP 九单元 | R3S1 §2.2（PDF p38） |
| 多核子系统 | CIU + L2 + 主设备接口 + DCP + LLP | R3S1 §2.3（PDF p39） |
| 多 cluster 子系统 | PIC + 计时器 + 多 cluster 单端口调试框架 | R3S1 §2.4（PDF p40） |
| L2 共享 | 4 核共享 1 个 L2，每核独立 L1 I/D | R3S1 §7.1（PDF p88） |
| L2 与 CIU | L2「紧耦合于 CIU，实现和 L1 数据高缓的同步访问」 | R3S1 §2.3.2（PDF p39） |
| 中断输入 | 每核 6 路：`me/ms/mt/se/ss/st`，ASYNC 域 | IM-R2S1 §4.6（PDF p44） |
| 电源域 | PD_CORE(x)、PD_TDT、PD_CPU（最多 6 域） | R3S1 §14.1（PDF p153） |
| 带宽预算（每拍） | L2 **内部数据阵列** 1024 bit（2 访问 × 64 B）；CIU↔L2 端口合计 256 bit（2 路 × 128 bit）；L1D↔CIU 128 bit；主接口 128 bit | R3S1 §2.3.2（PDF p39）、§7.4.1（PDF p92）、§7.4.3（PDF p93）、§11.1.1（PDF p127） |
| 带宽口径 | 手册只给「单周期并行处理 2 个访问、最大 1024 bit」，故 1024 bit 是**阵列口**带宽；对外端口一致取 128 bit/路（与主接口、L1D↔CIU 同宽）。三者不许混用，算术见 §5.2 | R3S1 §2.3.2（PDF p39）、§7.4.1（PDF p92） |

## 2 openpif_iu（整型执行）

### 2.1 职责与边界

- 实现 RV64I 的 ALU/移位/比较/分支/跳转，RV64M 乘除，厂商算术类 11 条与位操作类 8 条（R3S1 §3.2.1 表 3.6 PDF p50–p51、§3.2.2 表 3.7 PDF p51）。
- **不做**：CSR 指令（`openpif_csr`）、访存（`openpif_lsu`）、FP（`openpif_fpu`）、向量（`openpif_vu`）、`FENCE`/`FENCE.I` 的访存序（`openpif_lsu`），只保留门控与异常标记通路。
- 门控：厂商扩展在 `mxstatus.CUSTISAEE` 置位后才可执行（R3S1 §3.2 开篇 PDF p50；位号 UNV-BE-02，见 A-31）。门控与 `mstatus.FS/VS` 检查在 **IDU 译码级**完成（frontend §4.4），IU 收到的 uop 均已通过门控。

### 2.2 结构

```mermaid
flowchart LR
  ISS["IDU 发射 p0-p4（448b uop）"] --> RAT["源操作数（随 uop 下发）+ 旁路网"]
  RAT --> ALU["ALU0/ALU1 64b 加减逻辑比较移位"]
  RAT --> BJU["BJU 分支/跳转比较器"]
  RAT --> MUL["MULT 64x64 4 级流水"]
  RAT --> DIV["DIV 基16 SRT 迭代"]
  ALU --> BYP["旁路源 E2 / W"]
  MUL --> BYP
  DIV --> DB["done_bcast 释放记分牌"]
  BJU --> RED["重定向请求到 IFU"]
  BYP --> WBM["写回仲裁 WBU"]
  MUL --> WBM
  DIV --> WBM
  WBM --> WB["iu_idu_wb_* 回 ptag"]
  BYP --> RAT
```

### 2.3 执行端口与延迟

端口分配取 `mas_frontend.md` §5.1 与 §7.4（W0 冻结；10 口 = `alu0/alu1/mul/div/bru` + `falu/fma/fdiv` + `lsu0/lsu1`）。手册只给「4 译码 10 执行」总数（R3S1 §1.2.2 PDF p29），单元构成取证自 §2.2.3（PDF p38）。

| 端口 | 名称 | 单元 | 功能 | 延迟（周期） | 出处 |
|---|---|---|---|---|---|
| p0 | `alu0` | ALU0 | 64 位加减/逻辑/比较/移位/厂商算术类/位操作类 | 1 | R3S1 §2.2.3（PDF p38）、表 3.1（PDF p42–p45）、表 3.6/3.7（PDF p50–p51） |
| p1 | `alu1` | ALU1 | 同 p0（第二 ALU） | 1 | 同上 |
| p2 | `mul` | MULT | 16×16 / 32×32 / 64×64 乘法 | 4（流水）；累加相关 1 | R3S1 §2.2.3（PDF p38）、表 3.2（PDF p45）、表 3.6（PDF p50–p51） |
| p3 | `div` | DIV | 基 16 SRT 有/无符号除法与取余 | 3–20；`W` 形式 3–12 | R3S1 §2.2.3（PDF p38）、表 3.2（PDF p45） |
| p4 | `bru` | BJU | 分支/跳转、目标计算、预测错误恢复 | 1（误预测单周期） | R3S1 §2.2.3（PDF p38） |
| p8/p9 | `lsu0/lsu1` | LSU | 标量 load/store + **矢量 load/store（单发射，BLK-01）**（不属 IU） | ≥3 / 1 | R3S1 §2.2.4（PDF p38–p39）、§1.2.3（PDF p30） |

- 矢量**运算** uop 无独立端口：经 p5–p7 的 `iq_vec` 子队列分发，每条拆 2 拍占同一口（frontend §5.1、§5.2、§7.4）。
- 矢量 **load/store** uop 走 p8/p9（`lsu0/lsu1`），由 LSU 执行，不经 p5–p7、也不经 VU（BLK-01，D-MAS-BE-16）。
- 端口总数 10 = IU 5（p0–p4）+ FPU 3（p5–p7）+ LSU 2（p8/p9），与手册「10 执行」一致（D-MAS-BE-01）。


### 2.4 乘除单元（M 扩展）

- `MUL/MULH/MULHSU/MULHU/MULW`：单周期乘法器 + 3 级流水寄存，对外 4 周期（R3S1 表 3.2 PDF p45）。128 位中间积；`MULHSU` 用「有符号 × 无符号」混合扩展。
- 除零返回全 1（`0xFFFF_FFFF_FFFF_FFFF`）、溢出返回 `0x8000_0000_0000_0000`，**均不产生异常**（R3S1 §17.2.1 PDF p211「异常：无」）。
- `W` 形式结果按 32 位符号扩展；`MULW` 只取低 32 位积。
- 除法用基 16 SRT：每轮产生 4 商位，商位冗余表示 + 末轮校正；操作数前导零检测用于提前结束（3 周期下界）（R3S1 §2.2.3 PDF p38）。
- **as-built（G-12）**：本核落地为**基 16 移位减**（每拍 4 次条件减 + 前导零跳过），
  不做 SRT 的冗余商数字/商位选择表/末轮校正 —— 延时仍在手册 3–20（`*W` 3–12）内，
  但每拍是一条 4 级 65 bit 减法链（时序/面积取舍见 `mas_exu.md` §2.5）。

```mermaid
flowchart LR
  S0["IDLE 等待除法 uop"] -->|收到 uop| S1["CHK 除零/溢出/前导零"]
  S1 -->|除零 或 溢出 或 零被除数| S4["DONE 写回"]
  S1 -->|其他| S2["ITER 每拍 4 商位"]
  S2 -->|商位未耗尽| S2
  S2 -->|商位耗尽| S3["CORR 余数校正/商取补"]
  S3 --> S4
  S4 -->|done_bcast 握手| S0
```

| 状态 | 动作 | 退出条件 |
|---|---|---|
| IDLE | 等待 `uop_valid` | 收到除法 uop |
| CHK | 除零/溢出/零被除数判定，算前导零 | 1 周期 |
| ITER | 每周期产生 4 商位（基 16） | 商位耗尽或余数为 0 |
| CORR | 余数符号校正、商取补 | 1 周期 |
| DONE | `done_bcast` + 写回 | 握手完成 |

#### 2.4.1 实现状态（as-built，2026-11-13，M2 乘除接入）

RTL 落地为两个独立模块（端口/契约与 §2.3 的 p2/p3 语义一致，本核单发射、
无重命名，故不产生 `done_bcast`/ptag 握手，改为 EX 级阻塞）：

| 项 | as-built | 说明 |
|---|---|---|
| 文件 | `rtl/core/openpif_exu_mul.sv`（组合）、`rtl/core/openpif_exu_div.sv`（时序） | 译码在 `openpif_core.sv` 的 OP/OP-32 `funct7=0x01` 分支；操作码枚举 `md_op_e` 在 `openpif_core_defs_pkg.sv` |
| 乘法端口/时延 | `MD_MUL/MULH/MULHSU/MULHU/MULW`；**1 级流水内出结果（0 额外拍）** | `openpif_exu_mul` 纯组合：操作数按符号性扩到 128 位后**一个有符号乘法器**求积（MULHSU 只把 rs2 零扩展），`MULW` 取低 32 位积 + 符号扩展。手册标称 4 周期（含 3 级流水寄存）是**目标微架构**；本核 EX 级组合出结果，写回随 MEM/WB 流水，功能等价、延迟更短 |
| 除法端口/时延 | `MD_DIV/DIVU/REM/REMU/DIVW/DIVUW/REMW/REMUW`；**64 位 3–17 拍、`*W` 3–9 拍**（G-12 起；`1 + clamp(有效 nibble 数, 2, m_max)`） | 基 16 移位减（每拍 4 商位 + 前导零跳过；**非冗余商数字**，无 SRT 商位选择表/末轮校正）；`rem` 用 65 bit 中间量（`2*rem+bit` 可能进位到 bit64）。除零无快路径（除数 = 0 时恢复余数自然得「商全 1、余数 = 被除数」）。延时明细/直方图见 `mas_exu.md` §2.3 |
| 阻塞 | `ex_md_hold` 进 `ex_hold` 与 `front_stall`：除法在飞时 EX 原地保持、ID/F 冻结 | 与 FPU 的 issued/done 结构同构（单飞、无 ptag）；`ex_md_done_q` 锁存结果后下一拍 EX 带结果前进 |
| 边界 | 除零 → 商全 1、余数 = 被除数；`INT64_MIN/-1` → 商 = `INT64_MIN`、余 0；`*W` 形式操作数按有/无符号扩到 64 位除、结果取低 32 位再符号扩展 | 全部不产生异常；RISC-V Unpriv 2.1 §7.2、R3S1 §17.2.1（PDF p211「异常：无」）|
| 冲刷 | `front_flush` → `i_flush` 放弃在途迭代（busy 清零、不产生 done） | 例外/重定向丢弃 EX 时不会留下野生写回 |

验证：`verification/tb/unit/tb_openpif_muldiv.sv`（执行体逐条 + 握手/延迟/flush/负向自检）、
`verification/testcases/directed/m2_muldiv`（13 条 × 边界 + 随机 32 组，ISS golden + lockstep）。

#### 2.4.2 RV64A 原子执行（as-built，2026-11-13，LR/SC + AMO）

RV64A 不新增独立执行端口：`LR/SC/AMO` 走 **p8/p9 的 LSU 通路**（MEM 级），
AMO 的 ALU 在 `openpif_lsu_m3` 内以组合函数 `openpif_amo_apply` 实现（唯一实现，
与 ISS `amoApply32/64` 逐语义对应）。

| 项 | as-built | 说明 |
|---|---|---|
| 译码 | `openpif_core.sv` 的 `OPCODE_AMO=0x2f` 分支 + `openpif_amo_decode(funct5, funct3)`；`AMO_NONE` → 非法（cause 2） | `aq/rl` 译码后忽略（单 hart 无观察者） |
| 流水形状 | `LR` 按 load；`SC` 按 store + `rd`；9 类 AMO 按 load 形状进 MEM，LSU 内部再写 | `d_is_load/d_is_store` 只决定写回来源与冒险，不决定原子行为（由 `i_amo_op` 决定） |
| 阻塞 | AMO 天然多拍：`mem_busy` 拉高（`ex_hold`/`front_stall`）直到 `lsu_done`；**读相位不产生 `o_done`** | 中间态不退休，因此更年轻指令不会越过 RMW |
| 保留集 | LSU 内一份寄存器：`rsv_addr_q`（PA）/`rsv_len_q`/`rsv_vld_q`；`SC` 成功 ⇔ SC 写区间 ⊆ 保留区间 | 端口 `i_amo_op`/`i_rsv_clr` 由 core 的 `mem_amo_op_q` 与 `trap_req\|\|csr_xret_en` 驱动 |
| 失效事件 | 同地址（同区间）store/AMO/SC、SC 本身、异常/中断、`mret`/`sret` | 单 hart 无跨 hart 源；L1D 的 `lsu_lrsc_mon_*` 未启用（仍按 0 驱动） |
| 异常 | 读相位故障 → cause 5 且无写；写相位故障 → cause 7 且 `LS_ERR` 同时给出 `o_done`+`o_exc` | `LS_ERR` 路径修正了「L1D 致命错直接回 IDLE → MEM 永久 busy」的旧缺陷 |
| 对齐 | 原子访问必须自然对齐，EX 级转例外（LR→4、SC/AMO→6），不拆分 | `MXSTATUS.MM` 不放宽 |
| 周期 | `LR` ≈ 5–7、`SC` 命中 ≈ 9–11 / 失败 ≈ 2–3、**AMO ≈ 11–13**（TLB 1 + 读段 4 + 写段 4 + clean 2–4） | 手册「不可预期」；数值随 uTLB/jTLB 命中、L1D 命中/缺失、是否 clean 变化 |
| 跨核串行化（C2-2e） | `MSMPR.SMPEN=1` 时 AMO 多一个 `LS_AMO_ACQ` 段：翻译通过后先向 cluster 申请全局 AMO 令牌（`o_amo_req_vld/pa` 电平 + `i_amo_gnt`），拿到再进读相位；令牌保持到 `o_done`。`SMPEN=0`（复位默认/单核）**不进该段**，拍数与 as-built 相同 | 机制与不变量见 `mas_cluster.md §4.7`；竞争时每笔 AMO 额外等待 1~数十拍（等序列器静默 + 上一笔的写广播完成） |
| 写回 | AMO/LR 的旧值经 `lsu_rdata`；`SC` 的 0/1 由 LSU 给出（`mem_ret_data` 对 `AMO_SC` 取 LSU 值而非 ALU 地址） | `.W` 旧值符号扩展在 LSU 的 `openpif_load_extend` 内完成 |

验证：`verification/testcases/directed/m2_amo`（22 条 + 边界 + LR/SC 全路径 + 非对齐 + 随机；
ISS golden + lockstep MATCH）、`verification/tb/unit/tb_openpif_amo.sv`（P1/P2/P3 三条性质 +
变异体负向证据）。语义与对齐口径的完整描述见 `spec/ip/isa.md` §2.3.1。

### 2.5 分支单元（BJU）

| 项 | 规格 | 出处 |
|---|---|---|
| 参与预测的分支 | `BEQ/BNE/BLT/BLTU/BGE/BGEU/C.BEQZ/C.BNEZ` | R3S1 §7.2.4（PDF p89） |
| 跳转 | `JAL/C.J` 进 BTB；`JALR`（除 X1/X5）、`C.JALR`（除 X5）、`C.JR`（除 X1/X5）为间接分支 | R3S1 §7.2.5–§7.2.6（PDF p89–p90） |
| 解析 | BJU 在 E1 完成比较与目标计算，预测错误单周期处理 | R3S1 §2.2.3（PDF p38） |
| 重定向 | `iu_idu_bru_redirect_vld/pc/tag/mispred` 送 IDU（IDU 再冲刷 IFU）；RAS 更新随 `tag` 在 IDU 侧完成 | R3S1 §7.2.7 表 7.1（PDF p90） |
| 非预测跳转 | `JALR` 目标的 bit0 强制清 0（RISC-V I 语义；R3S1 §3.1.1 PDF p42–p45 未逐条列出，[INFERENCE]） | — |
| `rd=x0` | 不写回、不占 PRF tag | R3S1 §3.1.1（PDF p42） |

**时序**（`clk_core`）：

| 周期 | 事件 |
|---|---|
| T0 | IDU 发射分支（操作数已就绪），BJU 采操作数 |
| T1 | 比较结果 + 目标地址同拍产生；`iu_redir_valid=1` 送 IFU |
| T2 | IFU 用重定向目标取指（1 周期恢复） |

- 预测错误恢复只冲刷前端与错误路径 uop（ROB 项按 `uop_rob_idx` 作废，不整体清空），由 IDU 侧实现；契约以对端 MAS 为准。

### 2.6 0 延时 move 与 forwarding

| 机制 | 实现 | 依据 |
|---|---|---|
| 0 延时 move | `MV`/`C.MV`/`ADDI rd,rs,0` 由 IDU 重命名级做 **tag 复制**（不占执行端口、0 延时）；IU 只承担未被消除的 move（1 周期 ALU 直通） | R3S1 §1.2.2（PDF p29）「支持 0 延时 move 指令」；重命名级归属见 §2.2.2（PDF p38） |
| ALU forwarding | E2 结果经旁路网回送同拍操作数选择器，背靠背 ALU 链 0 气泡 | R3S1 §1.2.2（PDF p29）乱序/投机发射 |
| MUL forwarding | 4 周期结果在 W 级旁路；消费方在 IDU 依据"剩余延迟"调度 | R3S1 表 3.2（PDF p45） |
| DIV/多周期 | `done_bcast` 广播后唤醒等待者；不做逐周期旁路 | D-MAS-BE-03 |
| load-use | LSU 返回数据在 W 级旁路；miss 时由 scoreboard 阻塞（跨 block 契约） | R3S1 §2.2.4（PDF p38–p39） |
| 累加相关性 | `MULA/MULS` 累加寄存器相关时 1 周期、否则 4 周期，需专用累加旁路 | R3S1 §3.2.1（PDF p50–p51） |

| 生产者 \ 消费者 | ALU | MULT | DIV | 分支 | FMA |
|---|---|---|---|---|---|
| ALU（1 周期） | 0 气泡（E2 旁路） | 0 | 0 | 0 | 0 |
| MULT（4 周期） | 依据就绪位调度 | 0（W 旁路） | 0 | 允许 | 0 |
| DIV（3–20） | 阻塞至 `done_bcast` | 同 | 同 | 允许 | 同 |
| load（≥3） | W 旁路 | 同 | 同 | 允许 | 同 |

### 2.7 接口

边界信号名与位宽取 `mas_frontend.md` §7.4（唯一契约）；本节只列 IU 侧端口。

**发射（IDU → IU，`clk_core`）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 / 出处 |
|---|---|---|---|---|
| `idu_alu0_vld_o` / `idu_alu0_rdy_i` / `idu_alu0_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | 0 / 1 / 0 | p0；`uop` 含 `src1..3` 数据 |
| `idu_alu1_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | 0 / 1 / 0 | p1 |
| `idu_mul_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | 0 / 1 / 0 | p2 |
| `idu_div_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | 0 / 1 / 0 | p3 |
| `idu_bru_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | 0 / 1 / 0 | p4 |

**写回（IU → IDU，`clk_core`）**

每组字段为 `vld/ptag/data/rob/exc/cause/tval`，位宽 `1/8/64/7/1/5/64`，复位 0；线上名按前端 §7.4 带对端视角后缀（`iu_idu_wb0_vld_i` 等，C-7），`cause`/`tval` 语义见 §0.3（D-15 冻结）。

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `iu_idu_wb0_vld/ptag/data/rob/exc/cause/tval` | O | 1/8/64/7/1/5/64 | 0 | p0（alu0）写回 |
| `iu_idu_wb1_vld/ptag/data/rob/exc/cause/tval` | O | 1/8/64/7/1/5/64 | 0 | p1（alu1）写回 |
| `iu_idu_wb2_vld/ptag/data/rob/exc/cause/tval` | O | 1/8/64/7/1/5/64 | 0 | mul/div 经仲裁共享第三组（D-MAS-BE-13） |
| `iu_idu_done_bcast_vld` / `iu_idu_done_bcast_ptag` | O | 1 / 8 | 0 | DIV 完成广播（仅唤醒，不携带数据）；与 `wb2_*` 同拍或早 1 拍 |

- 前端 §7.4 的 `iu_idu_wb_*` 为 1 组；本文按 C-3 的端口划分冻结为 3 组（2 ALU + 乘除仲裁），前端 §7.4 需同步补齐 `wb1/wb2`、`cause`、`tval` 与 `done_bcast_vld/ptag`（顶层 C-04 项，等同名同宽落库）。

**重定向（IU → IDU，`clk_core`）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `iu_idu_bru_redirect_vld` | O | 1 | 0 | 与预测不符 |
| `iu_idu_bru_redirect_pc` | O | 64 | 0 | 正确目标 |
| `iu_idu_bru_redirect_tag` | O | 8 | 0 | 被恢复 uop 的 `tag`（冲刷界） |
| `iu_idu_bru_mispred` | O | 1 | 0 | 1=需冲刷，0=仅更新 |

**CSR 侧（`clk_core`）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `pmu_iu_evt` | O | 32 | 0 | one-hot 事件：ALU/分支/分支错预测/乘除（§8.6） |


### 2.8 厂商扩展与位操作

| 指令组 | 条数 | 实现要点 | 出处 |
|---|---|---|---|
| 算术类 `ADDSL/MULA/MULS/MULAW/MULSW/MULAH/MULSH/SRRI/SRRIW/MVEQZ/MVNEZ` | 11 | `ADDSL`=移位+加；`MULA/MULS` 复用 MULT 并加累加旁路；`MULAH/MULSH` 取操作数低 16 位；`MVEQZ/MVNEZ` 在 ALU 做条件选择 | R3S1 表 3.6（PDF p50–p51） |
| 位操作 `TST/TSTNBZ/REV/REVW/FF0/FF1/EXT/EXTU` | 8 | `FF0/FF1` 64 位优先编码器（无匹配返回值 UNV-BE-04）；`REVW` 只倒低 32 位再符号扩展；`EXT/EXTU` 生成 mask 后取符号位 | R3S1 表 3.7（PDF p51） |
| Zba/Zbb/Zbc/Zbs | 手册仅声明支持 | 按标准实现（`sh1add/slli.uw/clmul/cpop/rori/bext/...`），编码不在第 3 章表内 | R3S1 表 1.3（PDF p33）[INFERENCE] |

- 门控失败时 **MUST NOT** 读 GPR、**MUST NOT** 写任何状态，只置 `iu_exc_valid`（R3S1 §3.2 开篇 PDF p50）。

**as-built（2026-11-13，XTheadMac 六条）**：`MULA/MULS/MULAW/MULSW/MULAH/MULSH` 实现在
`rtl/core/openpif_xt.sv` 的**组合执行体**（与位操作同一模块，1 拍出结果）：

| 项 | 实现 |
|---|---|
| 数据通路 | 三套乘积：`prod_d = rs1 × rs2`（低 64 位）、`prod_w = sext.w(rs1) × sext.w(rs2)`（低 32 位）、`prod_h = sext.h(rs1) × sext.h(rs2)`（低 32 位）。字/半字先算 `rd ± M` 的低 32 位再 `sext.w` |
| 累积源 `rd` | 新增 GPR 读口 `d_rd_data`（已在 `d_xt_uses_rd` 机制里）→ EX 级锁存 `ex_xt_rd_q` → 送 `openpif_xt.i_rd`；冒险判定复用 `d_xt_uses_rd`（读后写）与 `ex_xt_rd_q`/`mem_xt_rd2_q` 的旁路比较 |
| 延迟 | 1 拍（组合；手册承诺「累加数相关性 1 / 否则 4」，本核更快属允许选择） |
| 编码/门控 | 编码只在 `openpif_xt_decode` 出现一次（`0xfe00_707f` 掩码）；门控与其它算术类一致（EX 级采样 `mxstatus.CUSTISAEE`） |
| 半字口径的坑 | 操作数 MUST 先符号扩展到 32 位再相乘：直接对 `[15:0]` 无符号相乘在 `0xFFFF × 2` 上得到 `0x0001_FFFE` 而不是 `-2`（= `0xFFFF_FFFE`）。该缺陷曾在 `m3_xt_arith` 的 bit9 上被抓到，现由单测 T10 的显式向量锁定 |

### 2.9 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-IU-01` | rv64ui 全通过 | 63 条 RV64I 定向 + 保留编码 → `mcause=2` | R3S1 表 3.1（PDF p42–p45） |
| `AC-IU-02` | rv64um 全通过 | 含除零、`INT_MIN/-1` 的寄存器值 | R3S1 表 3.2（PDF p45） |
| `AC-IU-03` | 延迟承诺 | MUL=4，DIV≥3（性能计数器，仅一致性检查） | R3S1 表 3.2（PDF p45） |
| `AC-IU-04` | `MULHSU` 四种符号组合 | 128 位高位正确 | R3S1 表 3.2（PDF p45）、附录 A-2（PDF p287 起） |
| `AC-IU-05` | 0 延时 move | `MV`/`C.MV`/`ADDI rd,rs,0` 背靠背链无性能损失（cycle 计数差值 = 指令数） | R3S1 §1.2.2（PDF p29） |
| `AC-IU-06` | `JALR` 奇地址 / `rd=x0` | 目标 bit0 清 0；`x0` 不写回 | R3S1 §3.1.1（PDF p42） |
| `AC-IU-07` | 分支错误预测恢复 | 重定向后 1 周期恢复取指；ROB 不冲刷 | R3S1 §2.2.3（PDF p38） |
| `AC-IU-08` | 厂商算术/位操作 | 11 + 8 条各 1 定向；边界（0/全 1/单 bit） | R3S1 表 3.6/3.7（PDF p50–p51） |
| `AC-IU-09` | 门控关闭 | 19 条全 `mcause=2` 且无副作用 | R3S1 §3.2（PDF p50） |

## 3 openpif_fpu（标量浮点）

### 3.1 职责与边界

- F 扩展 + **D 扩展（双精度，2026-11-13 X-02=2-01 / A-17b）** + Zfh（半精度）+ Zfa
  （R3S1 表 1.3 PDF p33；Zfa 另见 PDF p32）。
- D：30 条（OP-FP `fmt=01` 的 26 条 + `FLD/FSD` + S/H↔D 转换 4 条）。`misa.D` 与实现一致
  （A-32 的信息性说明不再构成偏差）。RV64C 中 `C.FLD/C.FSD/C.FLDSP/C.FSDSP` 仍判非法
  （压缩展开表未加 D 档，R3S1 表 3.5 PDF p48–p50 + A-17b 的「不在本波次」）。
- 不做访存：`FLW/FSW/FLH/FSH/FLD/FSD` 由 LSU 执行（直接以 ptag 写回），FPU 只提供装箱/拆箱规则。

### 3.2 结构

```mermaid
flowchart TB
  ISS["IDU 发射 p5-p7（448b uop，含 src1..3 数据）"] --> RD["操作数选择 + 旁路"]
  RD --> FALU["FALU 加减/比较/转换/符号注入/分类/最小最大"]
  RD --> FMAU["FMAU 乘/融合乘加"]
  RD --> FDSU["FDSU 除/开方 迭代 8-14 周期"]
  FALU --> ARB["写回仲裁 + 装箱"]
  FMAU --> ARB
  FDSU --> ARB
  FALU --> FLG["fflags 生成"]
  FMAU --> FLG
  FDSU --> FLG
  ARB --> WB["fpu_idu_wb_* 回 ptag"]
  FLG --> WB
```

- FPU **无本地寄存器堆**：FPR 的物理寄存器在 `openpif_idu` 的 PRF（C-2 裁决）；操作数随 uop 下发，结果按 `uop_rd_ptag` 回送 IDU。
- `FLW/FSW/FLH/FSH` 由 LSU 执行并直接以 ptag 写回，不经过 FPU。

**实现映射：DesignWare 例化（D-17，用户 2026-11-12 指令）**

FP 算术数据通路**不自研**；仓内只写 wrapper（例化、流水控制、fflags 映射、装箱），不手写 FP 算术本体。库位置与参数能力见 `spec/ip/ip_list.md` §5。

| 指令族 | 例化组件 | 参数（half / **bf16** / single / double） | 说明 |
|---|---|---|---|
| `FADD/FSUB` | `DW_fp_addsub` | `sig_width`=10/**7**/23/52；`exp_width`=5/**8**/8/11 | 减 = 操作数符号翻转后相加 |
| `FMUL` | `DW_fp_mult` | 10/**7**/23/52 尾数、5/**8**/8/11 指数 | 指数域按 IEEE 舍入 |
| `FMADD/FMSUB/FNMADD/FNMSUB` | `DW_fp_mac` | 同上 | 单次舍入（表 3.4 PDF p46–p48） |
| `FDIV` / `FSQRT` | `DW_fp_div_seq` / `DW_fp_sqrt` | 10/**7**/23/**52** 尾数、5/**8**/8/**11** 指数 | S/H 迭代 8 拍、D 迭代 14 拍（`DIV_NUM_CYC=8` / `DIV_NUM_CYC_D=14`，§3.4）；`div_seq` 的完成信号驱动 `done_bcast` |
| `FEQ/FLT/FLE` | `DW_fp_cmp` | 10/**7**/23/**52** 尾数、5/**8**/8/**11** 指数 | 输出 `eq/lt/le` 与 unordered 标志 → NV 置位 |
| `FCVT.W/WU/L/LU.{S,D,H}`（FP→整） | `DW_fp_flt2i` | 源 23/8、**52/11**、10/5、**bf16 7/8**；`isize`=65 | 拆分指令的第二段（GPR 写回）；65 bit 中间量派生 W/WU/L/LU 的范围检查与饱和 |
| `FCVT.{S,D,H}.W/WU/L/LU`（整→FP） | `DW_fp_i2flt` | `isize`=64；目的 23/8、**52/11**、10/5、**bf16 7/8** | signed/unsigned 各一套 |
| `FCVT.{S,D,H}.{S,D,H}` | 位级转换（无 DW 宏） | 源/目的各一组参数 | 6 个方向共用一份实现（§3.2.1 偏差表） |
| `FMIN/FMAX/FMINM/FMAXM`、`FCLASS`、`FSGNJ*`、`FMV.*`、`FLI/FROUND` | 手写位逻辑（非算术本体） | — | 比较结果选择、位域分类、符号注入；`FMIN/FMAX` 的 NaN 传播按 IEEE-754 `minimumNumber`/`maximumNumber` |
| 装箱/拆箱 | wrapper 内组合逻辑 | — | §3.3 规则（高位置 1、规范 NaN） |

- **fflags 映射**：每个 `DW_fp_*` 实例的 `status[7:0]` 由 wrapper 折成 `{NV,DZ,OF,UF,NX}` 五位（其余状态位忽略），与本模块 `wb_flags[4:0]` **同拍**产生。参数 `ieee_compliance=1`（保留非规格化数，AC-FP-07）、`faithful_round=0`（精确 IEEE 舍入）；流水级数与 `rst_mode` 在 M2 综合时按 `clk_core` 频率定档，端口契约不变。
- **四套实例**：half（10/5）、**bfloat16（7/8）**、single（23/8）、double（52/11）各一套，由
  `fpu_efmt()`（= 指令 `fmt` + FXCR.BP16，D-MAS-BE-23）选择；16 bit 操作数先按 §3.3 取低位域，
  FP32 取低 32 位，FP64 全 64 位参与运算。bf16 与 half 共用 16 bit 容器与装箱规则，但**字段宽度、
  规范 qNaN（0x7FC0 vs 0x7E00）与 sNaN 判据（quiet 位 = frac[6] vs frac[9]）都不同**。
  面积代价（[INFERENCE]，供综合核对）：D 的 `addsub/mult/mac` 尾数路径是 S 的 ≈2.2 倍位宽、
  `div_seq`/`sqrt` 迭代位宽翻倍；D 实例在 `openpif_fpu` 内约占 FPU 组合面积的 50%+。
  不做时间复用的理由：与 S/H 共享会让 S/H 也走最宽组合路径（3/4 级流水下时序收益归零）。
- **双轨仿真**：正式 VCS/DC 在 <EDA_NODE> 加载 `.pvl` 受保护库（站点侧 DesignWare 安装的 `dw/dw02/lib/dw02/`，Synopsys fc_Y-2026.03-SP2，）；本地 verilator 用端口一致的 blackbox 模型（`rtl/common/openpif_fpu_dw_stub.sv`，`ip_list.md` §5）。wrapper 端口两轨完全相同，RTL 不分叉；FP 功能判据一律以 <EDA_NODE> VCS + `.pvl` 为准。
- `FDSU` 的 `done_bcast` 只在 `div_seq`/`sqrt` 完成拍发出，`wb_*` 在下一拍或同拍送数据（§0.3 规则）。


#### 3.2.1 实现偏差回填（2026-11-13，DW 库实测）

| 项 | 文档原写 | 实际 | 处置 |
|---|---|---|---|
| `DW_fp_flt2flt` | MAS 表内列出 | **<EDA_NODE> dw02 库无此宏** | `FCVT.{S,D,H}.{S,D,H}` 六个方向改由 `openpif_fpu.sv` 的**单一**位级转换实现（`fpu_cvt`：宽化精确、窄化按 rm 舍入并出 NV/NX/OF/UF，含次正规/溢出档）；原 H↔S 专用实现已合并删除，`verification/tb/unit` T16 与 `m2_nanbox`/`m3_fp_cov` 逐位锁死 |
| `FCVT.*→int` 的越界语义 | 未写 | 原实现直接截断 DW 的 65 bit 结果（如 `FCVT.WU.D(-1.5)` 得 `0xFFFF_FFFF`），且保留 DW 的 NX | **已修（2026-11-13）**：按 F 规范 §11.6 饱和到目标边界值（负→无符号给 0，正溢出给 max），无效转换只置 NV、清 NX；LU 用「DW 在 2^64 处饱和的 `0xFFFF_FFFF_FFFF_FFFF`」判越界（该值不可能由 double 精确给出）。unit T34i/T34h 锁死 |
| `faithful_round` 参数 | MAS 表内列出 | 该库版本无此参数 | 实际参数：`sig_width`/`exp_width`/`ieee_compliance`；`DW_fp_mult` 另有 `en_ubr_flag`，`DW_fp_div_seq` 有 `num_cyc/rst_mode/input_mode/output_mode/early_start/internal_reg`，`DW_fp_i2flt` 有 `isize/isign`，`DW_fp_flt2i` 有 `isize` |
| `fflags.UF` | 假设 DW 有独立 UF | DW 无独立 UF 位 | 取 `UF = status[3](denormal/tiny) & status[5](inexact)`；因 `[3]` 也用于次正规输入，可能出现「次正规输入 + 规格化结果 + 不精确」多报 UF，**须在 <EDA_NODE> 用 rv64uf underflow 用例复核** |
| 延迟 | MAS 未定值 | 参数化：FALU 3 / FMAU 4 / SQRT 8 / DIV num_cyc 8 | M2 综合按 `clk_core` 频率定档 |
| stub 的 NaN → invalid | stub 只声明 `status[2]=invalid` | 原行为模型对**任何 NaN 输入**都置 invalid（把 `ieee_compliance` 当未用参数），qNaN 输入误报 NV | **已修（2026-11-13）**：新增 `beh_is_snan()`，`beh_addsub/beh_mult/beh_div/beh_sqrt` 只在 **sNaN 输入**置 `status[2]`；qNaN 输入正常传播、不置 NV（与真宏 `ieee_compliance=1` 及 ISS 一致） |
| `FMV.X.H` 符号扩展 | 低 16 位按规范**符号扩展**到 XLEN | 原实现 half 分支零扩展（`{48'd0, a[15:0]}`），single 分支正确 | **已修**：`{{48{a[15]}}, a[15:0]}`；`verification/tb/unit/tb_openpif_fpu` T11b 锁死 `0xBC00 → 0xFFFF_FFFF_FFFF_BC00` |
| `FEQ.S` 的 NV 规则 | 只有 **signaling NaN** 置 NV（F §11.6）；`FLT/FLE` 才是任一 NaN 置 NV | 原实现与 FLT/FLE 共用「unordered 且非 quiet → NV」，qNaN 比较误报 NV | **已修**：FEQ 走 `fpu_is_snan(va) \|\| fpu_is_snan(vb)`；FLT/FLE 保持任一 NaN 置 NV；Zfa 的 `FLEQ/FLTQ` 不置 NV。unit T12b–T12d 锁死这三种语义 |
| `FLI` 常量表 idx 30/31 | 按 Zfa 1.0：`.s` idx30 = `+inf`、idx31 = 规范 qNaN；`.h` idx30/31 = `+inf` / 规范 qNaN | `fpu_fli` 的 `5'd30` 给 `0x4F00_0000`（2^31）、`default` 给 `+inf`；`fli.h` 的 `default` 给 `0x7C00` | **已修（2026-11-13）**：逐项按 Sail `zfa_insts.sail:104-113` / Spike `fli_s.h`/`fli_h.h` 抄——`.s` idx30 = `0x7F80_0000`、idx31 = `0x7FC0_0000`；`.h` idx31 = `0x7E00`。`m3_fp_zfa` w24/w25/w26 锁死 |
| `FROUND` 的 NaN 输入 | NaN 输入 MUST 产生**规范 qNaN**（sNaN 另置 NV）；qNaN 允许透传 payload | passthru 档把输入原样搬出，`fround.s(sNaN)` 得到 `0x7F80_0001`（未 quiet 化）；NV 原本已置对 | **已修**：`fround_nv`（sNaN）档改取 `fpu_canonical_nan()`（`{48'd0,16'h7E00}` / `{32'd0,32'h7FC0_0000}`，随后统一 `fpu_box`）；qNaN 仍透传。`m3_fp_zfa` w27（+ w22 的 NV）锁死 |
| **16 bit 的 bf16 模式（BF16/BP16）** | 本文件原按「half 独占 16 bit」实现（`fpu_canonical_nan(H)=0x7E00`、`is_nan` 按 5 bit 指数），figure 19.50 的 BF16 位只当存储 | **OpenPif 在 FXCR.BP16=1 时把 16 bit 浮点按 bfloat16 解释**（exp 8 / frac 7 / bias 127，位型 = fp32 高 16 位）：规范 qNaN=`0x7FC0`、`0x7FA0`=sNaN（置 NV）、`0x7FF8`=qNaN（不置 NV）、`fcvt.h.s(0x7E000000)=0x7E00`（half 下必上溢成 `0x7C00`+OF）。**这条同时解释了 official `ISA_FP` 的「`fadd.h(qNaN,qNaN)` 期望 `0xFFFF_FFFF_FFFF_7FC0`」——那不是 Zfh 不做 NaN 规范化，而是该用例的 16-bit 段本身就是 bf16**（`ct_fpu_smoke.s:6` 的 `FPUBP16SET 1`，`:1700` 才 `FPUBP16SET 0` 切回 half；half 段自己的期望是 `HpqNaN=0x7E00`） | **已实现（2026-11-13）**：`openpif_fpu` 增 `i_fmt_bf16` 端口（由 `rtl/core` 从 FXCR bit31 引出）、包内增 `fpu_efmt()`/`fpu_e_*()` 一套 efmt 化取宽与分类、bf16 四类 DW 实例（7/8）、`fpu_unbox_efmt()` 供 core 的源操作数读口；S/D/Zfh 路径逐位不变。证据链与用例对照见 `assumptions.md#A-145`；`verification/tb/unit/tb_openpif_fpu` T36–T45 锁死（含 `-DOPENPIF_TB_FPU_NEG_ZFHNAN` / `-DOPENPIF_TB_FPU_NEG_BF16` 负向自检） |
| `FXCR` 的位布局 | 按图 19.50 OCR：RM=[31:30]、BF16=bit6、FE=bit5、NV..NX=[4:0] | 厂商用例写 **bit31 = BP16**（`FPUBP16SET`）、**bit23 = QNANCH**（ck860/IEEE NaN 兼容开关）、**RM 写 bit24**（`FPURMCH`）。图 19.50 的 OCR 与用例冲突（bit31 落在 RM 字段内） | **以用例为准**：`rtl/core` 把 FXCR **bit31 真存储为 BP16 并接到 `i_fmt_bf16`**，bit6 仅保留存储、不驱动语义，RM 由 `fcsr.frm` 承载（详见 `assumptions.md#A-145`） |

### 3.3 数据格式与装箱

| 项 | 规则 | 出处 |
|---|---|---|
| FPR 组织 | 架构 32 × 64 bit，三模式可访问；`f0` **不**绑 0；物理寄存器在 IDU PRF（C-2） | R3S1 §4.4（PDF p61） |
| 单精度 | 只用低 32 位；高 32 位 MUST 全 1，否则按非数处理 | R3S1 §4.4（PDF p61） |
| 半精度 | 只用低 16 位；高 48 位 MUST 全 1，否则按非数处理 | R3S1 §4.4（PDF p61） |
| 格式检查 | 硬件**不做**数据格式检测，解析方式由执行的浮点指令决定 | R3S1 §4.4.2（PDF p62） |
| 装箱实现 | FP32 写回：`{32'hFFFF_FFFF, data32}`；FP16/bf16：`{48'hFFFF_FFFF_FFFF, data16}`；规范 NaN = `0x7fc0_0000`（S）/`0x7e00`（half）/`0x7fc0`（bf16，D-MAS-BE-23）（D-MAS-BE-04，[INFERENCE] 于 IEEE-754 + 手册高位置 1 规则） | R3S1 §4.4（PDF p61） |
| 双精度 | 全 64 位有效，**不装箱**（无填充区）；装箱函数对 D 恒等 | RISC-V F 规范 §11.3；A-17b |
| 传送 | `FMV.X.H/FMV.H.X`、`FMV.X.W/FMV.W.X`、**`FMV.X.D/FMV.D.X`（原样搬 64 位）** | R3S1 §4.4.1（PDF p61）；F 规范 §11.6 |

### 3.4 单元与延迟

| 单元 | 指令族 | 延迟 | 出处 |
|---|---|---|---|
| FALU | `FADD/FSUB/FSGNJ*/FMIN/FMAX` | 3 | R3S1 表 3.4（PDF p46–p48） |
| FMAU | `FMADD/FMSUB/FNMADD/FNMSUB` | 4（单次舍入） | 同上 |
| FDSU | `FDIV/FSQRT` | 8–14（迭代） | 同上 |
| FALU | `FEQ/FLT/FLE`、`FCLASS`、`FMV.X.W/H` | 拆分 1+1 | 同上 |
| FALU | `FCVT.W/WU/L/LU.S`（FP→整型） | 拆分 3+1 | 同上 |
| FALU | `FCVT.S.W/WU/L/LU`（整型→FP） | 3（不拆分） | 同上 |
| LSU | `FLW/FSW/FLH/FSH` | 同整型访存（弱序 load ≥3） | R3S1 表 3.4（PDF p46–p48） |

- 拆分指令（1+1、3+1）的第二段是「GPR 侧写回」，与整型写回端口仲裁（D-MAS-BE-05）。
- 装箱口径：写 FPR 的通路统一装箱（D-MAS-BE-04）；**读路径做 NaN-boxing 输入检查**——把 FPR 当窄格式浮点源读时，填充区不是全 1 则该操作数按**规范 qNaN** 解释（RISC-V F 规范 §2.2；实现在 `openpif_fpu_defs_pkg::fpu_unbox`，由 `openpif_core` 打包 uop 时施加，`FMV.X.*`/`FSW/FSH` 原样搬低位、不检查）。手册 §4.4.2 的「硬件不做数据格式检测」指**不按数据内容猜格式**（格式由指令决定），与这条输入检查不矛盾。
- Zfh 半精度 32 条见 R3S1 表 3.11（PDF p55–p56）；Zfa（`FLI/FMINM/FMAXM/FROUND/FLEQ/FLTQ`）手册只声明支持，不逐条列编码（R3S1 表 1.3 PDF p33）→ 按 Zfa 1.0 实现，[INFERENCE]。
D 实现后 Zfa 的 `.d` 变体（`FLI.D`/`FMINM.D`/`FMAXM.D`/`FLEQ.D`/`FLTQ.D`）在 RTL 中已可用；
`FROUND` 只有 S/H（Zfa 1.0 无 `fround.d`），`FCVTMOD.W.D` **仍未实现**（译码判非法，见 A-17b）。

### 3.5 fflags 累积与提交

- `fflags`（NV/DZ/OF/UF/NX）+ `frm` 构成 `fcsr`，属 U 态 RW（R3S1 §19.3.1 PDF p388）。
- 五个标志**粘滞累积**，只能由软件写 `fcsr`/`fflags` 清除；动态舍入 `rm=dyn` 时取 `frm`（R3S1 §19.3.1 PDF p388）。

```mermaid
flowchart LR
  E["FPU 执行：wb_data + wb_flags"] -->|wb_valid| W["WBU 按 ptag 登记结果与 flags"]
  W -->|随 uop 送 rob_idx| R["RTU 退休：仅退休指令放行"]
  R -->|idu_csr_fflags_vld/o| C["CSR fflags 按位 OR 合并"]
  R -->|冲刷或异常| X["丢弃 flags，不提交"]
```

| 规则 | 内容 | 依据 |
|---|---|---|
| 提交点 | FPU 随写回送 `wb_flags[4:0]`，由 RTU 在**退休边界**经 `idu_csr_fflags_vld_o`+`idu_csr_fflags_o[4:0]` 合并（精确异常要求；D-MAS-BE-14，已冻结） | R3S1 §5.1（PDF p71） |
| 每周期合并宽度 | 3 条（RTU 并行退休 3 条） | R3S1 §2.2.5（PDF p39） |
| 多标志并行 | 同周期多条 FP 指令的标志各自独立置位，按位 OR 合并（无优先级） | R3S1 §19.3.1（PDF p388） |
| `FS=00` | 任何 FP 指令/FP 寄存器访问 → 非法指令异常 | R3S1 §19.1.2.1（PDF p367） |
| 中途异常 | FP 指令产生异常（`FS=00`/非法编码）时不得修改 `fflags` | R3S1 §5.1（PDF p71） |

#### 3.5.1 FPU 回送的例外归属（2026-11-13 缺陷回填，W-CORE-1）

**不变量：`fpu_idu_wb_exc/_cause/_tval` 描述的例外属于「当前 EX 级那条 uop」，离开 EX
（`ex_advance` 或 `front_flush`）的那一拍 MUST 无条件清除这三个字段。**

- 实现：`rtl/core/openpif_core.sv` 的 EX 级 FP 结果锁存里，`ex_fp_exc_q`/`ex_fp_cause_q`/
  `ex_fp_tval_q` 只在 `ex_fp_wb_hit`（ptag 匹配的**单拍**写回脉冲）锁存；同一 `always_ff`
  的 `else if (ex_advance || front_flush)` 分支在清 `ex_fp_issued_q`/`ex_fp_done_q` 的同时
  把这三个字段一并清 0。
- 第二层防御：`assign ex_fp_exc = ex_fp_exc_q && ex_is_fpu_q`——非浮点 uop 不可能继承
  浮点例外。
- 例外优先级链（`always_comb` 的 `ex_exc_*`）：`ex_fault_q` → `ex_illegal_q` → `ex_fp_ill`
  → **`ex_fp_exc`** → 厂商门控/特权/ECALL/EBREAK/CSR/非对齐。FPU 例外排在译码非法与
  `FS=00` 之后，是因为同一拍可能同时存在更早的译码级判定；`tval` 由 FPU 给出原始指令编码。
- 缺陷历史：修复前该分支只清 `issued/done`，三个 exc 字段**粘滞** ⇒ 第一条产生例外的 FP
  指令提交 trap 后，之后**每条**指令都带着旧 `cause=2`/`tval=<那条 fadd 编码>` 重陷，PC
  永久停在 `mtvec`（整机挂死，`tohost` 永不写）。回归判据：`verification/testcases/directed/m3_fcsr_rm`
  两次陷阱 `mcause=2`；`m3_csr_cov` D 段（保留 rm 101/110、`frm=101`+`rm=dyn`）三条指令的
  `mtval` 必须各自是自己的编码，证明例外不跨 uop 残留。

### 3.6 接口

边界信号名与位宽取 `mas_frontend.md` §7.4；本节只列 FPU 侧端口。

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 / 出处 |
|---|---|---|---|---|---|
| `idu_falu_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | `clk_core` | 0 / 1 / 0 | p5；`uop` 含 `src1..3` |
| `idu_fma_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | `clk_core` | 0 / 1 / 0 | p6 |
| `idu_fdiv_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | `clk_core` | 0 / 1 / 0 | p7 |
| `fpu_idu_wb_vld` / `_ptag` / `_data` / `_rob` | O | 1 / 8 / 64 / 7 | `clk_core` | 0 | 写回（`data` 已装箱） |
| `fpu_idu_wb_fflags` | O | 5 | `clk_core` | 0 | `NV/DZ/OF/UF/NX`，随 uop 到 RTU 提交 |
| `fpu_idu_wb_exc` / `_cause` / `_tval` | O | 1 / 5 / 64 | `clk_core` | 0 | 异常标记/原因（5 bit，与前端 `lsu_idu_wb_cause_i` 同名同宽）/`tval`；三者同拍有效 |
| `fpu_done_bcast_vld` / `_ptag` | O | 1 / 8 | `clk_core` | 0 | FDSU 完成广播（仅唤醒）；单飞，故每拍至多 1 个 ptag |
| `csr_frm` | I | 3 | `clk_core` | 0 | 动态舍入（`rm=dyn`） |

- `wb_cause`/`wb_tval`/`done_bcast_vld/ptag` 为 §0.3 冻结字段（D-15 / D-MAS-BE-15），前端 §7.4 按同名同宽补齐，不再留 UNV。
- FPU 不读 PRF/不写 PRF：`fpu_fpr_rd_*`/`fpu_fpr_wr_*`/`fpu_gpr_wr_*` 一律不存在（C-2）。


### 3.7 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-FP-01` | rv64uf 全通过 | 30 条 RV64F 定向 | R3S1 表 3.4（PDF p46–p48） |
| `AC-FP-02` | Zfh 32 条 | 半精度算术/转换/比较/`FMV.X.H` 定向 | R3S1 表 3.11（PDF p55–p56） |
| `AC-FP-03` | `fflags` 五位 | 逐位置位后软件清除；粘滞保持 | R3S1 §19.3.1（PDF p388） |
| `AC-FP-04` | 舍入模式 | 静态 4 种 + `dyn`（读 `frm`） | R3S1 §19.3.1（PDF p388） |
| `AC-FP-05` | NaN 装箱 | FP32 高位全 1；FP16 高 48 位全 1；规范 NaN 值 | R3S1 §4.4（PDF p61） |
| `AC-FP-06` | D 本体已实现（A-17b）；仅压缩 D 与 `FCVTMOD.W.D` 非法 | `C.FLD/C.FSD/C.FLDSP/C.FSDSP`、`FCVTMOD.W.D` → `mcause=2`；`FLD/FSD/FCVT.*.D` 正常执行 | A-17b；R3S1 表 3.5（PDF p48–p50） |
| `AC-FP-07` | 非规格化数 | 不 flush-to-zero（保留 IEEE 语义） | R3S1 表 3.4（PDF p46–p48）[INFERENCE] |
| `AC-FP-08` | `FS=00` | FP 指令与 FPR 访问均非法 | R3S1 §19.1.2.1（PDF p367） |
| `AC-FP-09` | 提交精确性 | 冲刷路径上 FP 指令不修改 `fflags` | R3S1 §5.1（PDF p71） |
| `AC-FP-10` | FPU 例外精确归属（§3.5.1） | 保留 rm 编码/`frm` 的每条指令各自 trap 一次（`mcause=2`，`mtval` = 本指令编码），后续指令不再继承旧例外 | R3S1 §11.2；`m3_fcsr_rm`、`m3_csr_cov` D 段 |

## 4 openpif_vu（矢量执行）

### 4.1 职责与边界

- RVV 1.0（手册声明 1.0，PDF p33；§8.1 记 `1.0-rc1-20210608`，PDF p101 → 版本口径差异 UNV-BE-05）。
- VLEN=128，32 个 VR；元素类型：整型 SEW=8/16/32/64，浮点 BF16/FP16/FP32（R3S1 §8.2 PDF p101）。
- LMUL 分组 1/2/4/8（R3S1 §8.2 PDF p101）。
- **只有 1 条运算流水**（VP0）。手册 §1.2.3（PDF p29–p30）的「两条矢量流水」在 W0 解释为「运算流水 + 由 LSU 执行的访存流」，VU 内**不建访存流水**（D-MAS-BE-16）。
- **访存通路唯一（BLK-01 冻结）**：矢量 load/store（`vle/vse/vlseg/vsseg/vlse/vsse/vluxei/vsuxei/vrgather` 的访存变体由 IDU 直接派给 LSU）的 uop 经 **`lsu0`/`lsu1`（p8/p9）** 送出，由 `openpif_lsu` 执行（`mas_memory.md` §2.2/§2.7：矢量访存单发射、复用同一对端口、128 bit 数据宽度、segment/strided/indexed 拆分在 LSU 内完成）。**不存在 `vu_lsu_req_*`/`vu_lsu_rsp_*` 独立端口**，VU 也不产生访存地址。
- 由此 VU 的职责收敛为：元素循环/`vl` 展开、掩码、定点饱和、置换/归约、矢量浮点。`vstart` 的非 0 值只可能由矢量 load 的逐元素异常产生，因此由 **LSU** 随写回上报（§4.6）；VU 对运算类 uop 只负责「完成后清零 `vstart`」。

### 4.2 结构

```mermaid
flowchart TB
  DISP["IDU 分发 p5-p7 且 is_vec=1（iq_vec，每 uop 2 拍）"] --> SEQ["矢量序列器：元素循环 + vcfg 快照"]
  SEQ --> OPND["源操作数：两拍的 src1..3 + imm 承载 v0 掩码"]
  OPND --> VP0["VP0 运算流水"]
  VP0 --> VALU["VALU 加减/逻辑/比较"]
  VP0 --> VSHIFT["VSHIFT 移位"]
  VP0 --> VMUL["VMUL 乘"]
  VP0 --> VDIVU["VDIVU 逐 lane 除法"]
  VP0 --> VPERM["VPERM 置换/滑移/gather"]
  VP0 --> VREDU["VREDU 归约"]
  VP0 --> VMISC["VMISC 定点饱和/分类"]
  VP0 --> VFP["VFALU / VFMAU / VFDSU"]
  VP0 --> WB["vu_idu_wb_* 回 ptag"]
  VP0 --> VXS["vxsat / vstart 清零"]
  MEMUOP["矢量 load/store uop（is_vec=1）"] --> LSU["openpif_lsu p8/p9：地址生成、segment/strided/indexed 拆分、逐元素异常"]
  LSU --> L1D["L1D/TLB"]
  LSU --> LW["lsu_idu_wb_*（含 vstart/cause/tval）"]
```

- VU **无本地 VR 寄存器堆**：VR 的物理寄存器在 IDU PRF（C-2）；操作数随 uop 下发，结果按 ptag 回送。
- VU **不含访存流水**：`is_vec=1` 且 `uop_op` 属 load/store 的 uop 由 IDU 直接发到 p8/p9，不进入 `iq_vec`；segment/strided/indexed 的元素地址序列与跨行拆分在 LSU 内生成（`mas_memory.md` §2.7）。
- `vstart` 的两条写入路径：① 运算类矢量指令完成时由 VU 经 `vu_idu_wb_vstart`（恒 0）送 RTU；② 矢量 load 的逐元素异常由 LSU 经 `lsu_idu_wb_vstart`+`_vld` 随 `wb_cause`/`wb_tval` 上报（`mas_memory.md` §2.3 增列）。两者在同一退休点互斥。


### 4.3 控制寄存器与参数

| CSR | 地址 | 权限 | 关键语义 | 出处 |
|---|---|---|---|---|
| `vstart` | 0x008 | U-RW | 起始元素；每条矢量指令后清零；**只有矢量 store 支持非 0**，运算类要求 `vstart=0` 否则非法指令 | R3S1 §8.3（PDF p102）、§19.3.3（PDF p390–p391） |
| `vxsat` | 0x009 | U-RW | 仅 bit0 有效，定点溢出标志 | R3S1 §8.3（PDF p102） |
| `vxrm` | 0x00A | U-RW | 4 种定点舍入：RNU/RNE/RDN/ROD | R3S1 §8.3（PDF p102） |
| `vcsr` | 0x00F | U-RW | 矢量控制与状态（`vxrm`+`vxsat` 视图） | R3S1 §8.3（PDF p102） |
| `vl` | 0xC20 | U-RO | 更新元素 < `vl`；`vstart ≥ vl` 或 `vl=0` 时不更新 | R3S1 §8.3（PDF p102） |
| `vtype` | 0xC21 | U-RO | VILL/VMA/VTA/VSEW/VLMUL；非法 VSEW → 矢量指令非法 | R3S1 §19.3.3.6 表 19.2（PDF p392） |
| `vlenb` | 0xC22 | U-RO | = 16 | R3S1 §19.3.3.7（PDF p392） |

- `mstatus.VS`（bit[10:9]）用于判断矢量上下文是否需保存（R3S1 §8.3 PDF p102、§19.1.2.1 PDF p368）。
- 每条 lane 数：SEW=8→16 lane，16→8，32→4，64→2；FP32→4，FP16/BF16→8（VLEN=128，推导）。

### 4.4 流水与时序

| 项 | 规格 | 出处 |
|---|---|---|
| 运算流水 | 单周期开始元素、按 lane 展开；LMUL>1 时按寄存器组分批 | R3S1 §8.2（PDF p101）、§1.2.3（PDF p29–p30） |
| 矢量访存（不在 VU 内） | 由 LSU 执行：128 bit 访问宽度、单发射、segment/strided/indexed 拆分；VU 不产生地址 | R3S1 §1.2.3（PDF p30）、§2.2.4（PDF p38）；`mas_memory.md` §2.7 |
| 非对齐 | 性能优化路径（不改变 RISC-V 对齐异常语义），由 LSU 处理 | R3S1 §1.2.3（PDF p30） |
| 矢量访存地址属性 | 目的地址 SO 属性 MUST NOT 为 1（LSU 侧检查） | R3S1 §8.2（PDF p102） |
| 矢量 load 异常 | 丢弃已读数据、`vstart=k`、`mepc` 指向该指令；由 LSU 上报，进 `lsu_idu_wb_*` | R3S1 §8.4（PDF p103） |
| 矢量 store 异常 | 总线 `BRESP` 错误被忽略，不产生异常 | R3S1 §8.4（PDF p103） |
| 矢量运算异常 | 矢量**运算**不产生异常（只有 load 可能逐元素 fault）；VU 的写回包 `vu_idu_wb_exc/cause/tval` 在 as-built 中**非恒 0**：illegal instruction（cause 2，含非法 `vtype`/`vill`/未知与 VFPU 占位操作码）与向量 load 逐元素 fault（cause 5）走同一出口，`vstart` 随之上报。原「`exc` 恒 0」口径已由 `assumptions.md#A-141`（Main 2026-11-13 同意）修正；端口/时序见 `mas_vector.md` §2.4/§9 | R3S1 §8.4（PDF p103）；`AC-VU-01`/`AC-VU-05`/`G-ISA-V-2` |
| 中断 | 完成当前指令，`mepc` 指向下一条 | R3S1 §8.4（PDF p103） |
| 浮点异常标志 | 手册未规定；按 RVV 1.0 矢量浮点不更新 `fflags`，标量 `fflags` 不受影响（[INFERENCE]，UNV-BE-06） | — |

```mermaid
flowchart LR
  V0["IDLE"] -->|矢量运算 uop + vcfg 快照| V1["CALC 运算流水"]
  V1 --> V4["WR 按 ptag 写回 VR"]
  V4 -->|vstart 清零、vxsat 更新| V0
  V1 -.->|矢量 load/store 不经 VU| LSU["IDU → p8/p9 → openpif_lsu"]
```

**元素级时序（运算流水，SEW=32，LMUL=1）**

| 周期 | 事件 |
|---|---|
| T0 | 接收 uop，锁存 `vl/vtype/vstart` |
| T1 | 第 1 组 4 lane 取操作数（已随 uop 下发）+ 掩码 |
| T2 | 第 1 组运算 + 第 2 组读 |
| T3… | 流水推进；最后一组在 T3+4·⌈vl/4⌉ 写回 |
| 末拍 | `vstart` 清零（store 除外），写 `vxsat`（定点溢出） |

### 4.5 segment / mask / permute / reduce

| 族 | 子类 | 实现 | 出处 |
|---|---|---|---|
| segment load/store | `vlseg{nf}ei8/16/32`、`vlseg{nf}e{sew}v`、`vsseg*` | **不在 VU**：uop 经 p8/p9 由 LSU 生成 nf+1 个元素地址序列并逐段发请求，失败时记录元素号到 `vstart`（`mas_memory.md` §2.7） | R3S1 §1.2.3（PDF p30）、§8.4（PDF p103） |
| 掩码 | `v0` 作为掩码；`vm` 单 bit 固定指向 v0 | `v0` 的 128 位由 uop 两拍 `imm` 承载（D-MAS-BE-12）；掩码关闭元素不写回 | R3S1 §4.5（PDF p62）、§12.2.2（PDF p146） |
| 置换 | `vrgather/vrgatherei16/vslideup/vslidedown/vslide1up/vslide1down/vcompress` | VPERM：128 位跨 lane 桶形移位 + 整寄存器读 | R3S1 §2.2.3（PDF p38） |
| 归约 | `vredsum/vredmax/vredmin/vredand/vredor/vredxor`、`vredmaxu/...`、`vwredsum*` | VREDU：lane 归约树（log2 lane 级） | R3S1 §2.2.3（PDF p38） |
| 定点 | 饱和加减、`vxrm` 舍入、`vxsat` 溢出 | VMISC + `vxrm`/`vxsat` | R3S1 §8.3（PDF p102） |

### 4.6 接口

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 / 出处 |
|---|---|---|---|---|---|
| `idu_falu/fma/fdiv_vld_o` + `_uop_o`（`uop_flags.is_vec=1`） | 出 | 1×3 / 448×3 | `clk_core` | 0 | 矢量 uop 无独立端口，复用 p5–p7 的 `vld/rdy/448b uop`；每条占端口 **2 拍**、其间不插入其它 uop（frontend §5.1/§7.4） |
| `vu_idu_wb_vld` / `_ptag` / `_data` / `_rob` | O | 1 / 8 / 128 / 7 | `clk_core` | 0 | 向量写回 |
| `vu_idu_wb_vstart` | O | 8 | `clk_core` | 0 | 运算类指令完成时恒 0（逐元素异常的元素号由 LSU 上报，见 §4.2） |
| `vu_idu_wb_exc` / `_cause` / `_tval` | O | 1 / 5 / 64 | `clk_core` | 0 | 异常标记/原因/`tval`（`cause` 5 bit，D-15） |
| `vu_done_bcast_vld` / `_ptag` | O | 1 / 8 | `clk_core` | 0 | VDIVU/VFDSU 完成唤醒（仅记分牌）；单飞 |
| `vu_csr_vxsat` | O | 1 | `clk_core` | 0 | 定点溢出累积到 `vxsat.bit0` |
| `csr_vtype` / `csr_vl` / `csr_vstart` / `csr_vxrm` | I | 17 / 8 / 8 / 2 | `clk_core` | 0 | 控制寄存器（非 PRF）；`vtype` = `{vsew[2:0], vlmul[2:0], vta, vma}` |
| `pmu_vu_evt` | O | 32 | `clk_core` | 0 | `0x1F` Vector SIMD 指令计数 |

- **无访存端口（BLK-01 冻结）**：本表不含 `vu_lsu_req_*`/`vu_lsu_rsp_*`。矢量 load/store 的 uop 由 IDU 发到 `lsu0/lsu1`（p8/p9），数据、`vstart`、`cause`、`tval` 均由 LSU 经 `lsu_idu_wb_*` 回送；VU 与 LSU 之间**没有任何信号**。
- 例外：`vu_idu_wb_exc`/`_cause`/`_tval` 保留为**恒 0**（矢量运算不产生异常，R3S1 §8.4 PDF p103），使各 block 写回包结构统一，便于 IDU 侧单一解码。

**矢量源操作数打包（D-MAS-BE-12，已冻结）**：`is_vec=1` 的 uop 占 2 拍——第 0 拍 `uop_src1/2/3` = vs1/vs2/vs3 低 64 bit、`uop_imm` = `v0[63:0]`；第 1 拍 = 高 64 bit、`uop_imm` = `v0[127:64]`；两拍 `uop_pc`/`uop_tag`/`uop_rob_idx` 相同。`is_vec=1` 的 **load/store 不进本 block**，由 LSU 按同一规则消费（`mas_memory.md` §2.3）。


### 4.7 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-VU-01` | `vsetvli/vsetivli/vsetvl` | `vl/vtype/vlenb` 正确；非法 VSEW → `mcause=2` 且状态不变 | R3S1 §19.3.3.6（PDF p392） |
| `AC-VU-02` | 矢量访存不在 VU | `is_vec=1` 的 load/store uop 只出现在 p8/p9，`iq_vec` 与 VU 端口上不出现（与 `mas_memory.md` §7.1 `A-LSU-1` 联验） | §4.1；R3S1 §2.2.4（PDF p38） |
| `AC-VU-03` | segment（联合验收） | `nf=0/1/7` 的 segment 数据由 LSU 通路正确写回 VR；VU 侧无 segment 状态 | R3S1 §1.2.3（PDF p30）；`mas_memory.md` §2.7 |
| `AC-VU-04` | 精确异常（联合验收） | 第 k 元素 page fault → `vstart=k` 由 `lsu_idu_wb_vstart` 上报、数据丢弃、`mepc`=指令 | R3S1 §8.4（PDF p103） |
| `AC-VU-05` | `vstart≠0` 限制 | 运算类指令 → 非法；矢量 store 允许 | R3S1 §8.3（PDF p102） |
| `AC-VU-06` | 掩码 | `v0` 掩码逐元素生效，关闭元素不写 | R3S1 §4.5（PDF p62） |
| `AC-VU-07` | 置换/归约 | `vrgather/vslide/vredsum/vwredsum` 定向 | R3S1 §2.2.3（PDF p38） |
| `AC-VU-08` | 定点 | `vxrm` 4 种舍入 + `vxsat` 置位 | R3S1 §8.3（PDF p102） |
| `AC-VU-09` | 矢量 store 总线错误 | 忽略 `BRESP`，不产生异常 | R3S1 §8.4（PDF p103） |
| `AC-VU-10` | SO 属性 | 矢量访存地址 SO=1 时的行为按 UNV-BE-07 记录并断言不进入 | R3S1 §8.2（PDF p102） |

## 5 openpif_l2

### 5.1 职责与组织

| 项 | 规格 | 出处 |
|---|---|---|
| 容量 / 相联度 / 行 | **1 MB**（固定），16 路，64 B 行 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:182-184` |
| 包含关系 | **as-built 非包含**：无 back-invalidate；`MCCR2.RFE` 固定 1 仅为寄存器位（不等于硬件 inclusive） `@spec-ref rtl/l2/openpif_l2_coh_dir.sv:19-24` | 需求口径见 R3S1 §7.4.1；实现取非包含 |
| 索引 / 标记 | PIPT | R3S1 §7.4.1（PDF p92） |
| 访问宽度 | 每次最大 64 B；单周期并行处理 2 个访问；阵列口最大带宽 1024 bit（端口口径见 §5.2） | R3S1 §7.4.1（PDF p92）、§2.3.2（PDF p39） |
| 写策略 / 替换 | 写回-写分配 / 写回-写不分配；FIFO | R3S1 §7.4.1（PDF p92） |
| 校验 | 可选 ECC（TAG/DATA/Dirty），1 bit 纠、2 bit 检 | R3S1 §7.4.1（PDF p92）、§7.7.3 表 7.8（PDF p99–p100） |
| 预取 | 指令预取 0/1/2/3 条（`MCCR2.IPRF`）；TLB 预取固定 1（`MCCR2.TPRF`）；跨 4 KB 停止 | R3S1 §7.5.4（PDF p96）、§19.4.1.4（PDF p399） |

### 5.2 分块与流水

```mermaid
flowchart LR
  REQ["CIU 请求 2 路"] --> SEL["PA[6] bank 选择/请求分派"]
  SEL --> TB0["TAG bank0"]
  SEL --> TB1["TAG bank1"]
  TB0 --> CMP["标记比较 + MESI 目录 + way 选择"]
  TB1 --> CMP
  CMP --> DB0["DATA bank0 4x128b"]
  CMP --> DB1["DATA bank1 4x128b"]
  CMP --> MSHR["MSHR 8 + refill 缓冲 8"]
  MSHR --> BIU["busif 读/写队列"]
  CMP --> ECC["ECC 编码/校验 + 错误记录"]
  ECC --> ERR["MCER2/SCER2 + L2 ECC 中断"]
  PAR["partition：8 group x 2 way"] --> CMP
  CFG["MCCR2 latency/PAE"] --> SEL
  PF["指令/TLB 预取器"] --> MSHR
```

- TAG 与 DATA 均按 `PA[6]` 分 2 bank；每个 DATA bank 再分 4 个 128 bit 微块并行取一整行（R3S1 §7.4.3 图 7.1 PDF p93）。
- set 数 = 容量 / (16 way × 64 B) = 容量/1 KB：256 K→256，8 M→8192（推导，与 `sram_list.md` SRAM-05/06 一致）。

**带宽与端口算术（BLK-03，D-MAS-BE-18）**

手册给出两个数：「单周期可并行处理两个访问请求，最大访问带宽可达到 1024 比特」（§2.3.2 PDF p39）与「每次最大 64 B」（§7.4.1 PDF p92）。二者**不是同一层**，本文按下表冻结，不再混用：

| 层 | 每拍位宽 | 每拍容量 | 推导 |
|---|---|---|---|
| L2 内部 DATA 阵列 | 1024 bit = 2 bank × 4 × 128 bit | 2 × 64 B（2 个访问各一整行） | §7.4.3 图 7.1：每 bank 4 个 128 bit 微块并行 |
| CIU ↔ L2 端口（每路） | 128 bit | 16 B | 与主接口（§11.1.1 PDF p127）及 L1D↔CIU 同宽 |
| CIU ↔ L2 合计 | 2 × 128 = 256 bit | 32 B | 2 路并行，即手册「两个访问请求」 |
| BUSIF ↔ L2（fill/wb） | 128 bit | 16 B | 主接口 128 bit；64 B 行回填/写回各 4 拍 |
| L1D ↔ CIU（含 snoop 旁路，见 §6.6） | 128 bit（snoop 供数 256 bit，见 §6.6） | 16 B / 32 B | 行填充 4 拍；snoop 供数 2 拍 |

- 结论：**1024 bit/拍只描述阵列口**；对外任何端口一律 128 bit/拍，2 路合计 256 bit = 32 B/拍。二者差 4×，是端口宽度而非矛盾。
- 64 B 行经 CIU 端口需 **4 拍**，因此每路写回/回填缓冲为 **4 项 × 128 bit**（响应 FIFO），命中带宽上限 = 1 行/4 拍/路；阵列侧仍可 2 行/拍并发，多余部分在响应 FIFO 反压。
- 验收口径按此冻结：`AC-L2-02` 验内部并发 2 访问/拍与端口 256 bit/拍两件事，不再要求「对外 1024 bit/拍」。

### 5.3 RAM 延时配置与时钟

| 配置 | 编码 | 有效周期 | 出处 |
|---|---|---|---|
| TAG setup | 0 / 1 | 0 / +1 | R3S1 表 7.2（PDF p93–p94） |
| TAG latency | `3b000`–`3b011` / `3b1xx` | 1–4 / 5 | 同上 |
| DATA setup | 0 / 1 | 0 / +1 | 同上 |
| DATA latency | `3b000`–`3b111` | 1–8 | 同上 |

- 有效周期 = latency + setup；默认值 = 硬件配置值（R3S1 §7.4.4 PDF p94）。
- **latency ≥ 2 时 RAM 时钟改用 2 分频**（R3S1 §7.4.4 PDF p94）；`pad_yy_dft_mcp_hold` 在 capture 时关断该分频时钟（IM-R2S1 第十章 PDF p78）。
- 对应 CSR：`MCCR2.DLTNCY/DSETUP/TLTNCY/TSETUP`，其中 setup 为只读（R3S1 §19.4.1.4 PDF p398–p399）。

**默认配置（W0，setup=0 / latency=1）流水**

| 周期 | TAG 通路 | DATA 通路 |
|---|---|---|
| T0 | 接收 2 个请求，bank 选择 | — |
| T1 | TAG SRAM 读 | — |
| T2 | 标记比较、way/组掩码判定、MESI 命中 | DATA SRAM 读（命中后下一拍） |
| T3 | 命中/缺失判决送出 | 微块拼接 |
| T4 | — | ECC 校验 + 响应（2 路并行） |

### 5.4 一致性与 snoop filter

| 项 | 规格 | 出处 |
|---|---|---|
| 协议 | MESI（M/E/S/I），L2 侧同 L1D | R3S1 §7.4.2（PDF p92–p93） |
| 目录 | 每核一个 snoop filter RAM（SRAM-08–11），记录该核可能持有的行 | `sram_list.md` §2.1；R3S1 §19.4.1.5（PDF p400，`MCER2.RAMID=3..6`） |
| 失效 | 他核写命中 → 更新 filter；L1 侧 Invalidate 由 CIU 发 | R3S1 §7.3.2（PDF p91）、§2.3.1（PDF p39） |
| Inclusive 驱逐 | L2 驱逐某行时 MUST 向所有 filter 命中核发 Invalidate（严格 Inclusive） | R3S1 §7.4.1（PDF p92） |
| 外部监听 | ACE 主接口收到 snoop → 查 filter → 命中则转 CIU 取数据 | R3S1 §11.1.7（PDF p133–p135）、§2.3.1（PDF p39） |
| filter ECC 错 | 记录 `MCER2`（`RAMID=3..6`），不可注入 | `sram_list.md` §3.1；R3S1 §19.4.1.5（PDF p400） |

### 5.5 partition（A-35）

| 项 | 规则 | 出处 |
|---|---|---|
| 使能 | `MCCR2.PAE=1`；`PAE=0` 表示不支持 partition | R3S1 §19.4.1.4（PDF p399） |
| PID | `MLLCPID.PARTID[2:0]`，复位 0 | R3S1 §19.4.2.6 图 19.38（PDF p407） |
| 组映射 | `MLLWP` 8 个 `group[7:0]`，每 group 的 bit[PID]=1 允许该 PID 访问该组的 way | R3S1 §19.4.2.7 图 19.39（PDF p407–p408） |
| way/group | 16 way ÷ 8 group = **2 way/group**（A-35） | `assumptions.md#A-35` |
| 边界 | 每 ID 至少 1 个 group；写全 0 时该 ID 对所有 group 使能 | R3S1 §16.4.4（PDF p179） |
| S 态开放 | `MXSTATUS.SPCE=1` 才允许 S 态写 `SLLWP`/`SLLCPID`，否则非法 | R3S1 §16.4.4（PDF p179）、§19.5.1.9–10（PDF p411） |
| 缺省 | W0：`PAE=0`（不分区），全部 16 way 对 PID0 可用（D-MAS-BE-06） | — |

- way 掩码 = OR over group（该 group 的 bit[PID] 为 1）；缺失/驱逐只在掩码内选 way（D-MAS-BE-06）。

### 5.6 ECC 与错误上报

| RAM | 校验 | 1 bit | 2 bit | 记录 | 出处 |
|---|---|---|---|---|---|
| L2 TAG | ECC 7 bit | 纠正，不报中断 | 检出，发中断 | `MCER2.RAMID=0` | R3S1 §7.7.3 表 7.8（PDF p99–p100）、§19.4.1.5（PDF p400） |
| L2 DATA | ECC 8 bit/64 bit | 纠正 | 中断 | `RAMID=1` | 同上 |
| L2 DIRTY | ECC 5 bit | 纠正 | 中断 | `RAMID=2` | 同上 |
| Snoop filter | ECC | 纠正 | 记录 | `RAMID=3..6` | 同上 |

- 2 bit 错误上报为 **PLIC 中断 ID 1**（默认集成建议，`interrupt_bus.md` U-13）；`MCER2/SCER2` 只能由 M 态写 0 清除（R3S1 §19.4.3.5 PDF p414）。
- 使能：`MCCR2[1]` 使能 L2 ECC（R3S1 §7.7.3 PDF p99）。

### 5.7 接口

**命名规则（BLK-03 冻结，D-MAS-BE-18）**：L2 边界信号一律 `<本端>_<对端>_<通道>_<字段>`，即 `l2_ciu_*`（对 CIU）、`l2_biu_*`（对 BUSIF）、`csr_l2_*`（CSR 来向）、`l2_csr_*`（L2 去向）。旧的 `l2_req_*`/`l2_rsp_*`、`biu_l2_fetch_*`/`l2_fill_*`/`l2_wb_*` 三套写法**作废**。方向列按本节 block（L2）视角；§7.8 用同一组名字、按 BUSIF 视角标注相反方向，属正常。
于是同一根线上两侧文档出现方向相反、名字相同——这是规则要求，不得再起别名。
**与 L1D 侧端点名的对应**：`mas_memory.md` §2.10 用 L1D 视角名 `l1d_l2_*`（BM-5 要求内部通路不得与 128 bit 的 `l1d_bus_*` 混用），与本节 `l2_ciu_*` **一一对应且只有一条通路**：`valid/ready` ↔ `req_valid/req_ready`、`req_type[2:0]`、`wdata[127:0]`/`wstrb[15:0]`、`rsp_rdata[127:0]`/`rsp_last`。BLK-03 的单一命名集指本侧（L2 视角）；两套端点名并存是 C-01 拓扑收敛前的过渡状态，不得再出现第三条通路。

**CIU ↔ L2（`l2_ciu_*`，`clk_l2`，2 请求/周期）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 / 出处 |
|---|---|---|---|---|
| `l2_ciu_req_valid` | I | 2 | 0 | 每 bank 1 路请求 |
| `l2_ciu_req_ready` | O | 2 | 11 | MSHR/请求缓冲有空位 |
| `l2_ciu_req_pa` | I | `PA`×2 | 0 | 物理地址（PIPT） |
| `l2_ciu_req_type` | I | **3×2** | 0 | 每路 3 bit：0=read、1=write、2=prefetch、3=CMO、4=DCP、5=TLB、6–7 保留（位宽与 `mas_memory.md` M-L-07 的 `l1d_l2_req_type` 一致） |
| `l2_ciu_req_wdata` | I | 128×2 | 0 | 写数据（64 B 行分 4 拍，字节掩码） |
| `l2_ciu_req_wstrb` | I | 16×2 | 0 | 字节写使能 |
| `l2_ciu_req_pid` | I | 3×2 | 0 | L2 partition PID（`pad_slvif_awuser`，U-5） |
| `l2_ciu_rsp_valid` / `_ready` | O/I | 2 / 2 | 0 | 响应有效 / CIU 可接收 |
| `l2_ciu_rsp_rdata` | O | 128×2 | 0 | 数据（每路 1 拍 16 B，64 B 行 4 拍） |
| `l2_ciu_rsp_last` | O | 2 | 0 | 行末拍（第 4 拍） |
| `l2_ciu_rsp_state` | O | 2×2 | 0 | MESI 状态回给 CIU |
| `l2_ciu_rsp_err` | O | 2 | 0 | ECC 2 bit / decode 错误 |

**BUSIF ↔ L2（`l2_biu_*`）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `l2_biu_fill_req` / `l2_biu_fill_ready` | O / I | 1 | 0 | refill 请求 / BUSIF 接收（关键字 32 B 优先，64 B 行 4 拍）；`ready=1` 表示 BUSIF 有读 tag **且**有空行缓冲（§7.3.2） |
| `l2_biu_fill_tag` | O | `log2(2*L2_OST)`=3 | 0 | 请求所属的 L2 事务项（= `bank*L2_OST + 项号`）；数据/`rlast` 按此 tag 归位（§7.3.4） |
| `l2_biu_fill_rdata` / `_rlast` | I | 128 / 1 | 0 | 总线回填数据与末拍；**乱序可能**，MUST 用 `l2_biu_fill_tag` 归位，MUST NOT 假设与请求同序 |
| `l2_biu_fill_rtag` | I | `log2(2*L2_OST)`=3 | 0 | 本拍数据所属事务项（与 `_tag` 同宽，独立端口：`_tag` 是请求侧、`_rtag` 是数据侧） |
| `l2_biu_wb_req` / `_ready` | O / I | 1 | 0 | 脏行写回请求 / BUSIF 接收 |
| `l2_biu_wb_data` / `_last` | O | 128 / 1 | 0 | 写回数据与末拍（64 B 行 4 拍） |
| `l2_biu_snoop_req` / `l2_biu_snoop_rsp` | I / O | 1 | 0 | 外部 snoop 查询 filter 与数据 |

**CSR ↔ L2**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `csr_l2_mccr2` | I | 64 | 0 | `DLTNCY/DSETUP/TLTNCY/TSETUP/PAE/ECC_EN/IPRF` |
| `csr_l2_mllwp` / `csr_l2_mllcpid` | I | 64 / 3 | 0 | partition 配置（way 掩码 / PID） |
| `csr_l2_spce` | I | 1 | 0 | S 态写 partition 寄存器许可 |
| `l2_csr_mcer2_*` / `l2_csr_scer2_*` | O | 参数 | 0 | 错误记录 |
| `l2_csr_irq_ecc` | O | 1 | 0 | 2 bit ECC 中断（到 CSR/PLIC 路径） |
| `pmu_l2_evt` | O | 32 | 0 | 指令预取/TLB 预取计数 |

### 5.8 缺失处理 FSM

```mermaid
flowchart LR
  L0["IDLE"] -->|req_valid| L1["LOOKUP TAG+MESI+掩码"]
  L1 -->|命中且在 PID 掩码内| L2["HIT"]
  L1 -->|未命中或掩码外| L3["MISS 分配 MSHR"]
  L2 -->|写| L8["WRITE"]
  L2 -->|读| L6["RESP"]
  L3 -->|被驱逐行 dirty| L4["WB 写回"]
  L4 --> L5["REFILL"]
  L3 -->|无需写回| L5
  L5 --> L6
  L6 --> L0
  L8 --> L0
```

| 状态 | 动作 | 出处 |
|---|---|---|
| LOOKUP | TAG 比较 + MESI + way 掩码 | R3S1 §7.4.1–§7.4.3（PDF p92–p93） |
| MISS | 分配 MSHR（默认 8）；若同地址已有 MSHR 则合并 | A-34 |
| WB | 脏行经 busif 写回（AW `WriteBack`/`Evict`） | R3S1 §11.1.7（PDF p133–p135） |
| REFILL | 关键字优先回填 4 个微块；完成后置有效 | R3S1 §2.3.3（PDF p39） |
| RESP | ECC 校验后返回 CIU；2 bit 错误上报 | R3S1 §7.7.3（PDF p99–p100） |

**G1：MSHR 落地形态（`L2_OST=4` 项/bank，共 8 = `N_MSHR`）**

- 每 bank 一个**事务项数组**：项 = {行 PA、受害 way、`need_rsp`/`rsp_crit`、512 bit 行缓冲、完成位}。
- 请求在 `S_IDLE` 受理时**分配项**（round-robin），LOOKUP 之后：
  - 命中 → 数据入项缓冲、置完成、bank 立即回 `S_IDLE`；
  - 缺失 → （脏受害先 `S_WBST` 写回，bank 阻塞）→ 下发带 tag 的 refill 请求 → bank 回 `S_IDLE`（**不再阻塞在 S_FILL**）；
  - refill 数据按 `l2_biu_fill_rtag` 落到对应项缓冲，末拍置完成。
- 每 bank 一个 **in-order 出队指针**：队头项完成 → 安装 TAG+DATA（缺失项）→ 4 拍响应 → 释放项。**这保证 `l2_ciu_rsp_*` 仍按受理序输出**（§7.3.4），`openpif_l2_arb` 的 per-bank 源 FIFO 因此能正确回投 hart。
- `way_resv`/`set_resv`：在飞项占用的受害 way 与 set 不被二次分配；命中在飞 set 的新请求等待。
- 不改变的不变量：inclusive 反标在项分配之前完成；`line_busy`/`S_HOLD` 的同线判据保留；CMO 仍走原路径（整表 flush 的簇级授权不变）。

### 5.9 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-L2-01` | 16 路/64 B 组织 | 8 MB 配置下 set 数 8192；容量扫描一致 | R3S1 §7.4.1（PDF p92） |
| `AC-L2-02` | 双请求并行与端口带宽 | 同拍两个不同 `PA[6]` 请求均命中且都在阵列口 1 拍取整行；CIU 端口实测持续 ≤256 bit/拍（32 B/拍），64 B 行 4 拍 | R3S1 §2.3.2（PDF p39）、§7.4.3（PDF p93）；§5.2 |
| `AC-L2-03` | latency 配置 | setup/latency 各档周期数符合表 7.3 | R3S1 表 7.3（PDF p94–p95） |
| `AC-L2-04` | 2 分频时钟 | latency ≥ 2 时 `clk_l2` 二分频工作正确 | R3S1 §7.4.4（PDF p94） |
| `AC-L2-05` | partition | 8 个 PID × 8 group 的 way 掩码定向；全 0 回退 | R3S1 §16.4.4（PDF p179）、A-35 |
| `AC-L2-06` | S 态 partition | `SPCE=0` 时 S 态写 `SLLWP` → 非法 | R3S1 §16.4.4（PDF p179） |
| `AC-L2-07` | Inclusive | L2 驱逐 MUST 使对应 L1 行失效 | R3S1 §7.4.1（PDF p92） |
| `AC-L2-08` | ECC | 1 bit 纠正计数增、2 bit 置 `ECC_FATAL` 并发中断 | R3S1 §7.7.3（PDF p99–p100）、§19.4.3.5（PDF p414） |
| `AC-L2-09` | 预取 | `IPRF` 0–3 条、跨 4 KB 停止；`TPRF` 固定 1 | R3S1 §7.5.4（PDF p96） |
| `AC-L2-10` | snoop filter | 每核 filter RAM 行为与 `MCER2.RAMID=3..6` 一致 | R3S1 §19.4.1.5（PDF p400） |

## 6 openpif_ciu（一致性接口）

### 6.1 职责与边界

- 维护多核 L1 D-Cache 的 MESI 一致性；2 路监听缓冲并行处理监听；监听命中时数据旁路给请求核；广播 TLB/ICache 无效请求（R3S1 §2.3.1 PDF p39）。
- 承接 L1D ↔ L2 的同步访问（R3S1 §2.3.2 PDF p39）。
- 外部一致性事务（ACE snoop、DVM）由 `openpif_busif` 收发电平，CIU 处理协议语义。

### 6.2 结构

```mermaid
flowchart LR
  subgraph CORES["每核 L1D"]
    L1D0["L1D core0"]
    L1DN["L1D core1..3"]
  end
  L1D0 --> RQ["请求队列 + 局部/全局监视器"]
  L1DN --> RQ
  RQ --> L2P["L2 请求端口 2/cycle"]
  L2P --> RSP["响应/回填分发"]
  RSP --> L1D0
  RSP --> L1DN
  SB0["监听缓冲 0"] --> SNOOP["snoop 处理：查询 filter + 取数据/失效"]
  SB1["监听缓冲 1"] --> SNOOP
  SNOOP --> L1D0
  SNOOP --> L1DN
  SNOOP --> FLT["snoop filter 更新"]
  BIU["busif AC/CR/CD + AR snoop"] --> SB0
  BIU --> SB1
  FLT --> BIU
```

### 6.3 MESI 事务与监听

| 事务 | 发起方 | CIU 动作 | 出处 |
|---|---|---|---|
| ReadShared（load miss / allocate 读） | 核 L1D | 送 L2；必要时向其他核 snoop | R3S1 §7.3.2（PDF p91） |
| ReadUnique（写 allocate） | 核 L1D | 送 L2 + 使其他核副本失效 | 同上 |
| CleanUnique / MakeUnique | 核 L1D | 触发 L2 侧 ACE `CleanUnique`/`MakeUnique` | R3S1 §11.1.7（PDF p133–p135） |
| WriteBack / Evict | 核 L1D 驱逐 | 写回 L2，更新 filter | R3S1 §7.4.1（PDF p92） |
| 外部 snoop | busif AC | 查 filter → 命中核响应/失效 | R3S1 §11.1.7（PDF p133） |
| CMO（clean/inval/flush） | 核 cache 指令 | 逐核广播 + 上行 ACE | R3S1 §7.6.3（PDF p96–p97）、§11.1.7（PDF p135） |
| DVM（TLB/ICache） | 核或外部 | 广播到各核 + DVM Complete 收敛 | R3S1 §2.3.1（PDF p39）、§11.1.7（PDF p135–p137） |

**监听缓冲时序（2 路，位宽按 §6.6 冻结）**

| 周期 | 缓冲 0 | 缓冲 1 |
|---|---|---|
| T0 | 接收 snoop 请求，查 filter | 接收第二个 snoop |
| T1 | 命中核 `l1d_ciu_snoop_rsp`（hit/state） | 同 |
| T2 | 供数第 1 拍（`l1d_ciu_snoop_data[255:0]` = 32 B） | 同 |
| T3 | 供数第 2 拍（`data_last=1`），64 B 行齐、开始按 128 bit/拍拆 4 拍发 CD | 同 |
| T4–T6 | CD 第 2–4 拍（`cd_last` 在 T6） | 同 |
| T7 | 发 CR 响应（`CRRESP`），释放缓冲；`cdready/crready` 可拉长 | 同 |

- 两路并行是手册明确能力（R3S1 §2.3.1 PDF p39）；超过 2 路时对上游反压。
- 每路缓冲内含 1 个 **64 B 行缓冲**：L1D 以 256 bit/拍送来 2 拍（32 B/拍），CIU 再按 ACE `CD` 通道 128 bit/拍拆 4 拍发出（4 拍 × 128 bit = 64 B）。`CRRESP` MUST 在数据发完后发出（T7 起）；两路缓冲各自独立，故 2 路 snoop 并行不冲突。

```mermaid
flowchart LR
  C0["IDLE"] -->|snoop 且有空缓冲| C1["LOOKUP 查 filter"]
  C1 -->|filter 命中| C2["HIT 取数据或失效"]
  C1 -->|未命中| C4["RESP 仅回 CRRESP"]
  C2 --> C3["FETCH 旁路取数"]
  C3 --> C4
  C4 -->|CR 发出、释放缓冲| C0
```

| 状态 | 动作 | 出处 |
|---|---|---|
| LOOKUP | 查 snoop filter，确定目标核集合 | R3S1 §19.4.1.5（PDF p400）、§11.1.7（PDF p133–p135） |
| HIT | 命中核可能有副本，需取数据或失效 | R3S1 §7.3.2（PDF p91） |
| FETCH | 经旁路网取数据，不写 L2 | R3S1 §2.3.1（PDF p39） |
| MISS | 直接回 `CRRESP`（无需数据） | R3S1 §11.1.7（PDF p133–p135） |
| RESP | 驱动 CR/CD 通道并回收缓冲 | 同上 |

### 6.4 数据旁路与失效广播

| 功能 | 实现 | 出处 |
|---|---|---|
| 旁路 | snoop 命中被监听 L1D 时，直接经旁路网返回请求核，不写 L2；宽度 256 bit/拍 × 2 拍（`l1d_ciu_bypass_*`），CIU 侧再按请求核的 128 bit 口拆 4 拍写入 | R3S1 §2.3.1（PDF p39） |
| TLB 无效广播 | `sfence.vma` 经 CIU 广播（`MHCR.TLB_BROAD_DIS` 可关闭） | R3S1 §2.3.1（PDF p39）、§19.4.1.2（PDF p403） |
| ICache 无效广播 | `fence.i` / `icache.ialls` 经 DVM | R3S1 §2.3.1（PDF p39）、§11.1.7（PDF p135） |
| 完成汇聚 | 所有目标核 ack 后回 `DVM Complete` | R3S1 §11.1.7（PDF p135–p137） |
| 顺序 | 广播必须在更老 store 全局可见之后发出 | R3S1 §3.1.1（PDF p42–p45，`fence.i` 语义）、§6.5（PDF p87） |

### 6.5 LR/SC 监视器

| 项 | 规则 | 出处 |
|---|---|---|
| 数量 | 每核 1 个 L1D 局部监视器 + 每核 1 个 L2 全局监视器 | R3S1 §7.3.3（PDF p91） |
| 状态 | IDLE / EXCLUSIVE，含地址与 Size 缓存器 | 同上 |
| cacheable 页 | 只查局部监视器：`LR` 置 EXCLUSIVE 并记地址+Size；`SC` 要求三者全匹配 | 同上 |
| non-cacheable 页 | `LR` 同时置局部与全局；`SC` 需两者都通过 | R3S1 §7.3.3（PDF p92） |
| 失效 | 他核写命中同一行 → 局部回 IDLE；命中全局地址 → 全局回 IDLE；D-Cache 未使能时 `SC` 必失败 | 同上 |
| 系统要求 | 锁地址为 NC/Device/SO 时需 Slave 端 exclusive monitor | R3S1 §7.3.3（PDF p92） |

### 6.6 接口

**命名与位宽冻结（BLK-02，D-MAS-BE-17）**：L1D ↔ CIU 的全部信号按 `l1d_ciu_*` 命名，**与 `mas_memory.md` §5.4 同名同宽**（memory 侧原 `snoop_*` 前缀同批改为 `l1d_ciu_snoop_*`）。snoop 类型 **2 bit**（4 值编码，不用 4 bit），供数 **256 bit/拍 × 2 拍 = 64 B 行**。方向列按 CIU 视角，每核一份（`CORE_NUM` 份实例）。

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `l1d_ciu_snoop_req_vld` / `l1d_ciu_snoop_req_rdy` | O / I | 1 / 1 | `clk_core` | 0 / —（组合） | 监听请求握手：每核每拍 1 个请求，**最多 2 个在途**（缓冲 0/1），响应按序返回；第 3 个请求被 `req_rdy=0` 反压 |
| `l1d_ciu_snoop_req_addr` | O | `PA` | `clk_core` | 0 | 行物理地址（`PA[5:0]=0`） |
| `l1d_ciu_snoop_req_type` | O | 2 | `clk_core` | 0 | **00=Shared**（供数→S）、**01=Unique**（供数→I）、**10=Clean**（供数，状态不变）、**11=Invalidate**（不供数→I） |
| `l1d_ciu_snoop_rsp_vld` / `l1d_ciu_snoop_rsp_rdy` | I / O | 1 / 1 | `clk_core` | 0 / —（组合） | 响应握手 |
| `l1d_ciu_snoop_rsp_hit` | I | 1 | `clk_core` | 0 | 该核 L1D 是否持有副本 |
| `l1d_ciu_snoop_rsp_state` | I | 2 | `clk_core` | 0 | 迁移后的 MESI（`00=I`、`01=S`、`10=E`、`11=M`） |
| `l1d_ciu_snoop_data_vld` / `l1d_ciu_snoop_data_rdy` | I / O | 1 / 1 | `clk_core` | 0 / —（组合） | 供数握手；`type=11` 时不发 |
| `l1d_ciu_snoop_data` | I | 256 | `clk_core` | 0 | 供数 32 B/拍，2 拍一整行（与 `mas_memory.md` §5.4 `snoop_resp_data` 同宽） |
| `l1d_ciu_snoop_data_last` | I | 1 | `clk_core` | 0 | 第 2 拍为 1 |
| `l1d_snoop_block` | I | 1 | `clk_core` | 0 | 1 = 该核正在原子/RMW，CIU MUST 暂缓向它发 snoop（名字与 `mas_memory.md` §5.4 一致，不带 `ciu_` 中缀） |
| `dvm_inval_vld` / `dvm_inval_va` | O | 1 / 64 | `clk_core` | 0 | TLB/I-Cache 失效广播，**不进 snoop 供数通道**（`mas_memory.md` §5.4 同名） |
| `l1d_ciu_req_*` | I | 1+`PA`+128+16 | `clk_core` | 0 | 该核 L1D 的访存请求（read/write/CMO，128 bit 数据 + 16 bit 掩码） |
| `l1d_ciu_rsp_*` | O | 1+128+2 | `clk_core` | 0 | 数据 + MESI 状态 + `last` |
| `l1d_ciu_bypass_vld` / `_data` / `_last` | O | 1 / 256 / 1 | `clk_core` | 0 | snoop 数据旁路给请求核（32 B/拍，2 拍；接收方按 `l1d_ciu_bypass_rdy` 反压） |
| `l2_ciu_req/rsp_*` | O/I | 见 §5.7 | `clk_l2` | 0 | 经 CDC 到 L2（名字与 §5.7 同名） |
| `ciu_biu_ac_*` / `cr_*` / `cd_*` | I/O | 见 §7.8 | `clk_sys` | 0 | ACE 监听通道 |
| `ciu_dvm_msg/rsp_*` | I/O | 见 §7.8 | `clk_sys` | 0 | DVM 收发 |
| `ciu_l2_monitor_state` | O | 2 | `clk_core` | 0 | 全局监视器状态（LR/SC） |
| `csr_ciu_tlb_broad_dis` | I | 1 | `clk_core` | 0 | `MHCR.TLB_BROAD_DIS`，关闭 TLB 广播 |
| `csr_ciu_smpen` | I | 1 | `clk_core` | 0 | `MSMPR.SMPEN`：该核是否接受 snoop（R3S1 §14.7.1 PDF p157） |

### 6.7 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-CIU-01` | 一致性 litmus（MP/MB/SB） | 结果集合落在允许集内 | R3S1 §7.3.2（PDF p91） |
| `AC-CIU-02` | 2 路监听并行 | 两个 snoop 同拍进入，各自 T0–T7 完成（req1 拍 + rsp1 拍 + 供数 2 拍 + CD 4 拍 + CR 1 拍）；长度随 `cdready` 可延长但两路互不阻塞 | R3S1 §2.3.1（PDF p39）；§6.3 |
| `AC-CIU-03` | 数据旁路 | 命中核不经 L2 直接回数据 | 同上 |
| `AC-CIU-04` | TLB/ICache 广播 | `sfence.vma`/`fence.i` 后各核失效；`TLB_BROAD_DIS=1` 时不广播 | 同上；§19.4.1.2（PDF p403） |
| `AC-CIU-05` | LR/SC 监视器 | 他核写命中 → `SC` 失败（`rd=1`） | R3S1 §7.3.3（PDF p91–p92） |
| `AC-CIU-06` | NC 页 LR/SC | 局部 + 全局监视器双通过 | R3S1 §7.3.3（PDF p92） |
| `AC-CIU-07` | DVM Complete | 全部目标核 ack 后发 Complete | R3S1 §11.1.7（PDF p135–p137） |
| `AC-CIU-08` | `SMPEN=0` | 顶层屏蔽发送 snoop 给该核 | R3S1 §14.7.1（PDF p157） |

## 7 openpif_busif（总线接口）

### 7.1 端口与能力

| 端口 | 协议 | 位宽 | 地址 | 能力 | 出处 |
|---|---|---|---|---|---|
| 主接口 | AMBA 4.0 ACE 或 AXI（二选一） | 128 bit 数据，16 bit `wstrb` | 40/44/48 三选一 | 读 outstanding `7n+42`，写 `12n+32`；全输出 flopped | R3S1 §11.1.1（PDF p127）、表 11.1（PDF p127） |
| DCP | AXI4 从口 | 128 bit | 40/48（A-23） | 读 8 / 写 8（A-26），AxID 5 bit | R3S1 §11.2.1（PDF p138） |
| LLP | AXI4 主口 | 128 bit | 40/48（A-24） | 7 读 / 12 写 每核（A-20）；CPU:LLP = 1:N，N≤8 | R3S1 §11.3.1（PDF p141）、表 11.14（PDF p142） |
| 时钟 | — | — | — | 主接口 1:1…1:8；LLP 1:N（N≤8） | R3S1 §2.3.3（PDF p39）、§11.3.1（PDF p141） |

### 7.1.1 读槽共享与握手判据（2026-11-14 缺陷修正）

L2 侧只有**一个**共享读地址口（`rd_req_addr`）由两个引擎分时复用：**槽 0 = refill**
（`rtl/bus/openpif_busif.sv:527`）、**槽 1 = NC/Device 单拍读**（`:528`）。互斥靠
「refill 正在 issue 时把 NC 的 `valid` 屏蔽掉」（`:526`）。因此各引擎的
`ISSUE → COLLECT` 推进 MUST 用**真正的握手** `rd_req_hs = rd_req_vld & rd_req_rdy`
（`:541`），**不能只看 `rd_req_rdy`**——`rdy` 只反映 axi_master 侧的槽空，与 `vld`
是否被同伴屏蔽无关。

历史缺陷（2026-11-14，`m5_cmo_mp` 提速后暴露，`verification/tb/unit/tb_openpif_l2.sv` T9 固化为回归）：
NC 读与 refill **同一拍**被受理 ⇒ 下一拍两引擎同进 ISSUE，NC 的 `vld` 被 refill 屏蔽，
但 `NO_RISS` 只看 `rd_req_rdy` 就跳 `NO_RCOLL` ⇒ axi 层从未发出该请求 ⇒ 永等响应 ⇒
L2 bank 永停 `S_NCR`、L2 仲裁器 `busy_q` 不下、全簇 L1I 饿死
（`openpif_core.sv` 的 4096 拍取指饿死断言）。修法：`FO_ISSUE`（`:416`）与
`NO_RISS`（`:501`）只认 `rd_req_hs`。**判据：把 `rd_req_hs[1]` 改成 `rd_req_rdy[1]`
时 T9 的「NC read completes / NC read data」必 FAIL，而 refill 4 拍仍正常。**

### 7.2 结构

```mermaid
flowchart LR
  L2["L2 缺失/写回"] --> RQ["读请求队列 + 全局 42 信用"]
  L2 --> WQ["写请求队列 + 全局 32 信用"]
  RQ --> AR["AR 通道 + ARID 编码"]
  WQ --> AW["AW 通道 + AWID 编码"]
  WQ --> W["W 通道"]
  AR --> ARB["ACE/AXI 主口仲裁"]
  AW --> ARB
  W --> ARB
  ARB --> R["R 通道 + ID 回收"]
  ARB --> B["B 通道"]
  DCP["DCP 从口 8r/8w"] --> DQ["DCP 请求队列"]
  DQ --> L2
  L2 --> DR["DCP 响应 r/b"]
  DVM["DVM 报文拼装 2 拍"] --> AR
  DP["DCP 属性检查"] --> DR
  LLP["LLP 主口 7r/12w"] --> LD["LLP base/mask 译码"]
  LD --> LARB["LLP AR/AW/W/R/B"]
```

### 7.3 ID 编码与 outstanding

| 通道 | 编码 | 场景 | 每 ID outstanding | 出处 |
|---|---|---|---|---|
| AR | `{2'b10, 6'b??????}` | Cacheable 读 | 每 ID 0，全体 42 | R3S1 表 11.2（PDF p128） |
| AR | `{1'b0, 2'b(coreid), 5'b00???}` | NC 弱序读 | 每 ID 0，每核 7 | 同上 |
| AR | `{1'b0, 2'b(coreid), 5'h1e}` | NC 弱序抢锁 | 每 ID 0 | 同上 |
| AR | `{1'b0, 2'b(coreid), 5'h1d}` | NC 强序读 | 每 ID 7 | 同上 |
| AW | `{3'b111, 5'b?????}` | Cacheable 写 | 每 ID 0，全体 32 | R3S1 表 11.3（PDF p128） |
| AW | `{2'b00, 1'b?, 1'b0, 4'h????}` | NC 弱序写 | 每核 ≤12，全局 32 | 同上 |
| AW | `{1'b0, 2'b(coreid), 5'h1e}` | NC 抢锁写 | 每 ID 0 | 同上 |
| AW | `{1'b0, 2'b(coreid), 5'h1d}` | NC 强序写 | 每 ID 8，全局 32 | 同上 |
| LLP AR | `{1'b0, 2'b(coreid), 5'b00???}`/`5'h10`/`5'h1e`/`5'h1d` | 取指/抢锁/强序 | NC 读合计 28 | R3S1 表 11.15（PDF p142） |
| LLP AW | 同主接口 | NC 弱序 32 / 强序 32 | — | R3S1 表 11.16（PDF p142） |

- ID 编码可能随版本演进，SoC MUST NOT 依赖具体值（R3S1 §11.1.1 PDF p128）—— OPENPIF 也不得对上游假设。
- AR/AW 同一 ID 不会同时出现在主接口与 LLP（R3S1 §11.3.2 PDF p142）。
- 记账实现：全局可逆计数器（cacheable 读 42 / 写 32）+ 每核 NC 信用（读 7 / 写 12）+ DCP 8/8 + LLP 7/12；不足即反压 L2/CIU（D-MAS-BE-07）。

### 7.3.1 W0/G1 读 tag 表（8 个，UM p29「8 路并发」）

上表是手册给定的 **ID 编码空间**（`AC-BIU-01` 的判据）；本节给 W0/G1 在 AXI4 主口上的**tag 分配**，两者是「空间」与「占用」的关系，不冲突。

| tag | AXI `ARID`（8 bit） | 手册空间 | 归属 | 在飞上限 | 响应 FIFO |
|---|---|---|---|---|---|
| 0–6 | `8'h80 + {5'b0, tag[2:0]}` | cacheable 读 `{2'b10, 6'b??????}` | refill（L2 缺失回填） | **7**（结构=tag 数，行缓冲 8 项不成为瓶颈） | 每 tag 4 拍（一个 64 B 行） |
| 7 | `8'h1D` | NC 强序读 `{1'b0, 2'b(coreid), 5'h1d}` | NC / Device 单拍读 | **1** | 每 tag 1 拍 |

- **「8 路」的算术**：8 路 = 8 个**读 tag** = 7 refill + 1 NC。NC 必须独占 tag：若与 refill 共 ID，AXI 的 per-ID 有序会把设备访问排在若干回填之后（手册 §11.1.1 PDF p128 的 ID 语义），与 7.3.3 的饿死保证矛盾。
- 为什么不是 8 refill + 1 NC = 9：读 tag 总数 = AXI 主口读槽数（`BUS_RD_OST=8`，每槽一套 4 拍响应 FIFO）。9 个 tag 需要 9 个槽；UM p29 的「8 路」按 8 个在飞事务计。**结构上限 8，定向用例的观测下限 4**（`gc28_perf_plan.md` §2 G1 判据）。
- tag 号 MUST 由 `busif` 静态分配，MUST NOT 由 AXI 主口按空闲槽号临时决定：`RID` 的**解码**按 tag 进行（`rd_req_id` 随请求下发，`rid` 与各槽登记值比较后分发），因此同一 tag 的请求在时间上互斥（前一笔 `RLAST` 之后才复用）。
- **不变量 `I-BIU-NC-SERIAL`（不得放开）**：NC/Device 通路**全局单笔**（`nc_own_vld` 单标志，1 个保留 tag，§7.3.4 不变更）。`openpif_pma_nc()` 覆盖全部 SO 段，PLIC claim/complete、CLINT、print 窗口的**程序序可见性**正是由这条串行化承载。把 NC 改成多笔在飞（多 ID/多槽）会让 interconnect 重排设备访问 ⇒ 破坏 `m3_pic_core` / `m3_smmio` 已验证语义（这两例是证据），属一致性语义变更。**任何并发扩展都不得放开 NC**；G1 也不。

### 7.3.2 行缓冲 8 项与 tag 的背压

busif 内有 **8 个 64 B 行缓冲**（`BIU_FILL_BUF=8`，可降到 4 且功能正确——降级只是把 refill 并发上限压到 4，不改变任何握手语义）。tag 与缓冲是**多对一**：

| 规则 | 内容 |
|---|---|
| 绑定时机 | refill 请求被受理（`fill_req & fill_ready`）时**必须**分到一个空行缓冲，`buf_owner[buf] = tag`；行收齐并回吐给 L2 的末拍后释放。 |
| 分配策略 | round-robin 指针；禁止固定低号优先（否则高 tag 永远拿不到缓冲）。 |
| 耗尽 | 8 个缓冲全占用 ⇒ `l2_biu_fill_ready = 0`（背压 L2，L2 侧事务项继续等待，不丢请求）。 |
| NC | 不用行缓冲（单拍 16 B 直接寄存器回吐）⇒ NC 保留 tag **不受**缓冲耗尽影响，这是 7.3.3 饿死保证的一半。 |
| 推论 | refill 同时在飞 ≤ min(`BUS_RD_OST-1`, `BIU_FILL_BUF`) = **7**（默认参数）。`BIU_FILL_BUF=4` 的构建里为 4，功能不变。 |
| 参数化验证 | 回归 MUST 含一次 `-GBIU_FILL_BUF=4` 的构建冒烟（证明没有硬编码依赖 8）。 |

### 7.3.3 公平性与饿死保证

| 竞争者 | 机制（MUST） |
|---|---|
| NC vs refill | NC 独占 tag 7 且无行缓冲依赖；**AR 仲裁中 NC 优先级高于 refill**。任何数量的 refill 都不能使设备访问多等一个回填周期。 |
| refill vs 写回 | 写回走 AW/W/B（写端口「写回优先、NC 写其次」不变），不占读 tag ⇒ 读写互不阻塞。 |
| refill 内部 | 行缓冲 round-robin + AR 仲裁 round-robin（从上次服务的 tag+1 起找），禁止固定最低 tag 优先。 |
| L2 内部 | 每个 bank 的 `L2_OST` 个事务项按 round-robin 分配；同 set 有在飞项时新请求等待（7.3.4），保证不会出现「一直排不上的项」。 |
| 不在保证范围 | 对端长期不返回 `R`（AXI 从设备故障）。此时 4 个缓冲被占满、`fill_ready=0`，`csysreq` 也不会 ack —— 这是「对端坏了」，不是内部饿死。 |

### 7.3.4 L2 侧并发：事务项数组（G1 的实质改动）

busif 有 8 个读 tag **不代表**真有 8 笔在飞：请求源头在 L2。改动前每个 bank 是「一笔事务做到底」（`S_FILL`/`S_NCR` 阻塞），全局只有 1 个 refill 令牌（`fill_own_vld`）+ 1 个 NC 令牌 ⇒ AXI 侧最多 2 笔在飞。G1 改成：

| 项 | 改动前 | G1 |
|---|---|---|
| 每 bank 在飞事务 | 1 | `L2_OST=4` 项（2 bank × 4 = 8，即 §5.8 的「MSHR 8」，与 A-34 的 `N_MSHR` 同数） |
| 全局 refill 在飞 | 1 | 8（受 busif 读 tag/行缓冲 ⇒ **7**，见 7.3.2） |
| 全局 NC 在飞 | 1（串行） | 1（**不变**，7.3.1） |
| 对 CIU 的响应顺序 | 天然按序 | **每 bank 按受理序**（队头项完成才出拍），见下 |

- **不变量 `I-L2-RSP-ORDER`（G1 新增，核心）**：`l2_ciu_rsp_*` 每 bank 的响应顺序 `MUST` 等于该 bank 的**请求受理顺序**。并发只增加「同时在飞的行」数，不改变任何一笔对上游可见的次序。落地为 `ifndef SYNTHESIS` 断言（每 bank 维护受理序号 vs 出队序号）。
- **不变量 `I-L2-SINGLE-INFLIGHT-TIMING`**：某一 bank 只有 1 笔在飞时，逐拍时序 `MUST` 与改动前完全一致（原固序用例是判据，不是「差不多」）。
- **对上游的顺序不变量**使 `openpif_l2_arb` 只需把 per-bank 的单条 `src_q` 换成 **per-bank 源 FIFO**（深度 = 该 bank 在飞上限）就能按序回投 hart，**不需要**在 `l2_ciu_rsp_*` 上加 tag。
- **乱序只发生在 AXI 侧与 L2 内部**：AXI `RID` 允许 7 笔 refill 乱序返回；L2 按 `l2_biu_fill_rtag` 把数据落到对应事务项的行缓冲，再按受理序安装 + 回应。
- **fill 通道 tag 宽度**：`L2_OST_TAG_W = $clog2(2×L2_OST)`（默认 3），**不用** `$clog2(BIU_FILL_BUF)`——tag 标识的是 L2 **事务项**（8 个，L2 自己分配），busif 只透传回数据；若按缓冲数取宽，`BIU_FILL_BUF=4` 时 2 bit 无法区分 8 个项（缓冲只在 busif 内部，L2 不可见）。elaboration 期断言 `2*L2_OST <= 2**L2_OST_TAG_W`。
- **同 set 冲突**：事务项分配时把受害 way 记入 `way_resv`、把 set 号记入 `set_resv`；命中在飞 set 的新请求等待（保守策略，避免 TAG/DATA 端口冲突与同一受害行被分配两次）。受害行的 inclusive 反标（`l2_inc_evict_*`）仍在**项分配之前**完成，严格 inclusive 语义与今天逐拍一致。
- **fill 通道带 tag**（§5.7 表的补充）：`l2_biu_fill_tag[L2_OST_TAG_W-1:0]` 请求侧、`l2_biu_fill_rtag[L2_OST_TAG_W-1:0]` 数据侧；`l2_biu_fill_ready` 表示「至少一个事务项可受理」。`csysreq` 静默判据按 7.3.5 覆盖全部 tag。
- **定向观测判据（`m5_bus_mlp`）**：结构证据 = AXI 侧同时在飞读事务数的最大值，**下界 ≥4 必须成立**，**满配判据 ≥7**（7 个 refill tag 全部占满才算「8 路」兑现）；乱序返回下 8 条数据全部正确；另加「单 outstanding 从设备（旧行为）下同样 8 条数据正确」的对照。
- **不变量保持**：A-154（写穿 + CIU 广播契约）、A-218（AMO 尾判据）、C2-2（inclusive 反标 + snoop filter presence）逐条不变。

### 7.3.5 `csysreq` 静默判据（覆盖全部 tag）

`biu_pad_csysack` 只在 `bus_idle` 为真时拉高，`bus_idle` MUST 同时覆盖：

1. **8 个读 tag 全部空闲**：无 `AR` 未发（含已受理未发出的 refill/NC），无 `R` 未收齐（`rlast` 已回且数据已交给 L2）；
2. 写回引擎空闲：无 `AW/W` 未发、无 `B` 未收；
3. NC 引擎空闲（含单拍读未返回、写未收 `B`）；
4. AXI 通道无未握手的 `*valid`（`arvalid/awvalid/wvalid` 为低）且 `rready/bready` 已无在飞数据。

`C_DRAIN` 期间**停止受理**新事务（`*_ready` 已含 `csys_st==C_IDLE`），排空 = 让在飞事务自然结束，不回滚、不丢弃。

### 7.4 传输类型与响应

| 项 | 规格 | 出处 |
|---|---|---|
| BURST | 仅 INCR 与 WRAP | R3S1 §11.1.3（PDF p128） |
| LEN | 仅 1 拍（`8'b0`）或 4 拍（`8'b11`） | 同上 |
| SIZE | 1/2/4/8/16 B | 同上 |
| Exclusive | 支持 | 同上 |
| 响应 | OKAY / EXOKAY / SLVERR / DECERR | R3S1 §11.1.4 表 11.4（PDF p129） |
| 读错误 | SLVERR/DECERR → 访问错误异常（`mcause=5`） | R3S1 §11.1.5（PDF p129） |
| 写错误 | 忽略，不产生异常 | 同上 |
| exclusive | 读 OKAY=不支持 → 访问异常；写 OKAY=抢锁失败，不报异常 | 同上 |

### 7.5 DVM 报文

| 报文 | 首拍 ARADDR 关键字段 | 次拍 | 出处 |
|---|---|---|---|
| TLB Invalidate | `[14:12]=3'b0`；`[15]`Completion；`[9:8]=2'b11`；`[6:5]`VA/ASID valid；`[4]`Leaf；`[3:2]`Stage；`[0]`带地址；`[31:24]`ZoneID；ASID 高低字节 | VA[39:4]（Sv48 时 `[3]`=VA[40]，`[2:0]=0`） | R3S1 表 11.7/11.8（PDF p135–p136） |
| Physical ICache Invalidate | `[14:12]=3'b010`；`[11:10]=2'b00`；`[9:8]=2'b11`；`[6:5]=2'b00`；`[0]`带地址 | PA[39:4]，`[3:0]=0` | R3S1 表 11.9/11.10（PDF p136） |
| Synchronization | `[14:12]=3'b100`；`[15]=1`；`[9:8]=2'b00`；`[0]=0`（单拍） | 无 | R3S1 表 11.11（PDF p136–p137） |

```mermaid
flowchart LR
  D0["CIU dvm_req type/va/asid/zoneid"] -->|首拍 ARADDR 报文头| D1["AR 首拍"]
  D1 -->|带地址| D2["AR 次拍 VA 或 PA"]
  D1 -->|不带地址| D3["等待 R"]
  D2 --> D3
  D3 -->|DVMSync 完成| D4["dvm_ack 回 CIU"]
```

### 7.6 DCP

| 项 | 规则 | 出处 |
|---|---|---|
| 并发 | 读 8 / 写 8（A-26） | R3S1 §11.2.1（PDF p138） |
| AxID | 5 bit | 同上 |
| 传输 | 仅 INCR，LEN 0/3；不支持 exclusive | R3S1 §11.2.2（PDF p138） |
| AxCACHE | MUST ∈ {`4'b1111`,`4'b1011`,`4'b0111`}，否则 SLVERR | 同上 |
| AxSIZE | MUST `3'b100`，否则 SLVERR | 同上 |
| 对齐 | LEN=0 需 16 B 对齐；LEN=3 需 64 B 对齐 | 同上 |
| WSTRB | LEN=0 任意字节；LEN=3 全 1 | 同上 |
| 响应 | 仅 OKAY / SLVERR | R3S1 表 11.12（PDF p139） |
| L2 分配 | 读 `1111/0111` 未命中则分配；`1011` 不影响 L1/L2；写 `1111/1011` 更新并分配，`0111` 命中则更新否则直写 | R3S1 §11.2.3（PDF p138–p139） |

### 7.7 LLP

| 项 | 规则 | 出处 |
|---|---|---|
| 传输 | 仅 INCR，LEN 仅 `8'b0`；支持 exclusive | R3S1 §11.3.3（PDF p143） |
| 区域 | 仅 non-cacheable normal memory 与 device | 同上 |
| SIZE | `3'b000`–`3'b100`；NC 写合并时固定 `3'b100`、WSTRB 任意 | 同上 |
| 非对齐 | 支持 | R3S1 §11.3.1（PDF p141） |
| 基址译码 | `(addr & mask) == (base & mask)`；窗口为 2 的幂；`llp_clk_en` 提前 1 个 CPU 周期 | IM-R2S1 §6.4.5（PDF p67） |

### 7.8 接口

**主接口（`clk_sys`，复位值按表 11.5 PDF p129–p133；标注「ACE 专有」者仅在 ACE 模式存在，AXI 模式下不接出）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 / 出处 |
|---|---|---|---|---|
| `biu_pad_araddr` | O | 40/48 | 0 | 表 11.5（PDF p129–p133） |
| `biu_pad_arburst`/`arcache`/`arprot` | O | 2/4/3 | 0 | 同上 |
| `biu_pad_arid` | O | 8 | 0 | 表 11.2（PDF p128） |
| `biu_pad_arlen`/`arsize`/`arlock` | O | 8/3/1 | 0 | 同上 |
| `biu_pad_arvalid` / `pad_biu_arready` | O/I | 1 | 0 | 同上 |
| `pad_biu_rdata`/`rid`/`rresp`/`rlast`/`rvalid` | I | 128/8/4/1/1 | — | `rresp` 只用 `[1:0]` |
| `biu_pad_rready` | O | 1 | **1** | 同上 |
| `biu_pad_aw*` / `biu_pad_w*` / `pad_biu_b*` | O/I | 同构 | 0 | 同上 |
| `biu_pad_bready` | O | 1 | **1** | 同上 |
| `biu_pad_cactive` | O | 1 | **1** | 固定 1（表 11.5 时钟域标 `-`） |
| `biu_pad_csysack` | O | 1 | **1** | 低功耗通道**响应**（CPU 输出；表 11.5 PDF p133） |
| `pad_biu_csysreq` | I | — | — | 低功耗通道**请求**（SoC 输入） |
| `biu_pad_arbar` / `biu_pad_awbar` | O | 2 / 2 | 0 | ACE 专有（表 11.5 PDF p133） |
| `biu_pad_ardomain` / `biu_pad_awdomain` | O | 2 / 2 | 0 | 同上 |
| `biu_pad_arsnoop` | O | **4** | 0 | ACE 读监听类型（`[3:0]`） |
| `biu_pad_awsnoop` | O | **3** | 0 | ACE 写监听类型（`[2:0]`；表 11.5 明确 3 bit，不得写 4 bit） |
| `biu_pad_rack` / `biu_pad_wack` | O | 1 | 0 | ACK 输入回执（PDF p133） |
| `pad_biu_ac{addr,prot,snoop,valid}` / `biu_pad_acready` | I/O | `PA`/3/4/1 | 0 | AC 通道 |
| `biu_pad_cr{resp[4:0],valid}` / `pad_biu_crready` | O/I | 5/1 | 0 | CR 通道 |
| `biu_pad_cd{data,last,valid}` / `pad_biu_cdready` | O/I | 128/1/1 | 0 | CD 通道 |

**DCP 从口**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `pad_slvif_ar{addr,burst,cache,id,len,lock,prot,size,valid}` | I | `PA`/2/4/5/8/1/3/3/1 | — | 表 11.13（PDF p139–p141） |
| `pad_slvif_rready`/`aw*`/`w*`/`bready` | I | 1 | — | 同上 |
| `slvif_pad_arready`/`awready`/`wready` | O | 1 | 0 | 同上 |
| `slvif_pad_r{data,id,resp,last,valid}` | O | 128/5/2/1/1 | 0 | `rresp` 有效 2 bit |
| `slvif_pad_b{id,resp,valid}` | O | 5/2/1 | 0 | — |
| `pad_slvif_awuser` | I | 1（U-5 占位） | 0 | L2 partition ID（IM-R2S1 PDF p43） |

**LLP 主口**：`llp_pad_ar*`/`aw*`/`w*`/`pad_llp_r*`/`b*` 与主接口同名同构，地址 40/48（A-24），另加 `pad_llp_base_addr[39:0]`/`pad_llp_base_mask[39:0]`（IM-R2S1 §6.4.5 PDF p67）、`llp_clk_en`。

**内部接口**

| 信号 | 方向 | 位宽 | 说明 |
|---|---|---|---|
| `l2_biu_fill_req` | I | 1 | L2 向本块发起缺失取数（名字与 §5.7 同名，方向按本块视角相反） |
| `l2_biu_fill_ready` | O | 1 | 本块可接收该取数 |
| `l2_biu_fill_rdata` / `_rlast` | O | 128 / 1 | 总线回填数据与末拍（64 B 行 4 拍） |
| `l2_biu_wb_req` | I | 1 | L2 脏行写回请求 |
| `l2_biu_wb_ready` | O | 1 | 本块可接收写回 |
| `l2_biu_wb_data` / `_last` | I | 128 / 1 | 写回数据与末拍 |
| `l2_biu_snoop_req` | I | 1 | 外部 snoop 查询（本块把 ACE AC 请求转给 L2 查 filter） |
| `l2_biu_snoop_rsp` | O | 1 | filter/数据的查询结果回本块 |
| `biu_dcp_req/rsp` | I/O | 1+`PA`+128 | DCP ↔ L2 |
| `biu_llp_req/rsp` | O | 1+`PA`+16 | LLP 出口 |
| `biu_err_rsp` | O | 1+4 | 读错误上报（→ `mcause=5`） |
| `biu_ostd_*` | O | 参数 | outstanding 计数给 PMU |

### 7.9 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-BIU-01` | ARID/AWID 编码 | 与表 11.2/11.3/11.15/11.16 一致 | R3S1 PDF p128、p142 |
| `AC-BIU-02` | LEN 限制 | 只发 0/3（LLP 只发 0） | R3S1 §11.1.3（PDF p128）、§11.3.3（PDF p143） |
| `AC-BIU-03` | outstanding 上限 | 42 读 / 32 写 cacheable；每核 7/12 NC | R3S1 表 11.1（PDF p127） |
| `AC-BIU-04` | 响应处理 | 读 SLVERR/DECERR → 异常；写错忽略；写 exclusive OKAY 不报异常 | R3S1 表 11.4（PDF p129） |
| `AC-BIU-05` | DVM sync | `[15]=1`、`[14:12]=100`、`[9:8]=00`、`[0]=0` 单拍 | R3S1 表 11.11（PDF p136） |
| `AC-BIU-06` | DVM TLB/ICache 报文 | 两拍格式与字段一致 | R3S1 表 11.7–11.10（PDF p135–p136） |
| `AC-BIU-07` | DCP 合法性 | CACHE/SIZE/对齐/WSTRB 非法 → SLVERR；exclusive → SLVERR | R3S1 §11.2.2（PDF p138） |
| `AC-BIU-08` | DCP L2 分配 | `1011` 不改 L1/L2；`1111/0111` 触发分配 | R3S1 §11.2.3（PDF p138–p139） |
| `AC-BIU-09` | LLP 基址译码 | 非 2 幂窗口配置报错；命中判据正确 | IM-R2S1 §6.4.5（PDF p67） |
| `AC-BIU-10` | 时钟比 | 1:1…1:8（主）与 1:N（LLP）下均正确 | R3S1 §2.3.3（PDF p39）、§11.3.1（PDF p141） |
| `AC-BIU-11` | 全输出 flopped | 所有输出信号经寄存器输出 | R3S1 §11.1.1（PDF p127） |
| `AC-BIU-12` | pad 位宽/方向 | `awsnoop` 3 bit、`arsnoop` 4 bit；`csysack` 输出且复位 1、`csysreq` 输入；`cactive` 恒 1 | R3S1 表 11.5（PDF p133） |

## 8 openpif_csr（特权与系统控制寄存器）

### 8.1 职责与边界

- CSR 全表、访问权限、trap 进入/返回、异常委托、中断优先级与向量、PMU、调试相关寄存器。
- 不实现 CLINT/PLIC 本体（属 `pic_top`，`interrupt_bus.md`）；CSR 只接收 6 路中断。
- 寄存器逐项清单以 `iss_matrix_csr.md` 为唯一矩阵，本文只给分区、语义与接口。

### 8.2 结构

```mermaid
flowchart TB
  ACC["CSR 访问端口（IDU/RTU）"] --> DEC["地址译码 + 权限检查"]
  DEC --> MREG["M 模式寄存器组 0x3xx/0xBxx"]
  DEC --> SREG["S 模式寄存器组 0x1xx/0x5xx"]
  DEC --> UREG["U 模式寄存器组 0x0xx/0xCxx"]
  DEC --> XREG["厂商扩展 0x7Cx/0x7Fx/0x5Cx/0xFCx"]
  DEC --> DBG["调试：dcsr/dpc/dscratch/mdbginfo"]
  TRAP["trap 控制器"] --> MREG
  TRAP --> SREG
  TRAP --> RED["重定向到 IFU"]
  INT["中断采样/优先级（6 路/核）"] --> TRAP
  PMU["PMU 计数器 + mhpmevent + 触发寄存器"] --> MREG
  PMU --> SREG
  EVT["各 block 事件总线"] --> PMU
  GATE["门控与配置输出"] --> DEC
```

### 8.3 寄存器分区

| 分区 | 地址范围（示例） | 访问规则 | 出处 |
|---|---|---|---|
| M 标准 | 0x300–0x3EF、0xB00–0xB1F | 非 M 访问 → 非法指令；M-RO 写 → 非法 | R3S1 §19.1（PDF p365–p378） |
| M 厂商扩展 | 0x7C0–0x7FC、0xFC0–0xFE3 | 仅 M；实现集内的空位地址按哑寄存器（读 0/读回写入值、不陷入，A-30），**实现集外的地址 → 非法指令（A-217）** | R3S1 表 4.6（PDF p66–p67） |
| S 标准 | 0x100–0x14F、0x180、0x5A8、0xDA0 | U 访问 → 非法；`sie`/`sip` 写权限逐位由 `mideleg` 决定 | R3S1 §19.2（PDF p383–p387） |
| S 厂商扩展 | 0x5C0–0x5FF | U 访问 → 非法；`SPCE` 门控 `SLLWP/SLLCPID` | R3S1 表 4.7（PDF p67–p68）、§16.4.4（PDF p179） |
| U 标准 | 0x001–0x003、0x008–0x00F、0xC00–0xC1F | 三模式可访问；`fcsr`/`fflags`/`frm`；矢量 7 个 | R3S1 §19.3（PDF p388–p392） |
| U 扩展 | `fxcr` 0x800 | 浮点扩展控制 | R3S1 表 4.8（PDF p68） |
| 调试 | 0x7A0–0x7A8（trigger）、0x7B0–0x7B3（dcsr/dpc/dscratch） | 触发器 M-RW/M-RO；调试组 D-RW | R3S1 表 4.3（PDF p64）、§19.1.8–19.1.9（PDF p378–p383） |

**关键位域约束**

| CSR | 约束 | 出处 |
|---|---|---|
| `mstatus` | `UXL=SXL=2` 只读；`XS` 恒 0；`FS/VS` 门控；`TVM/TW/TSR` 限制 S 态指令；`MPP` 合法 00/01/11 | R3S1 §19.1.2.1 图 19.1（PDF p366–p368） |
| `misa` | 复位值 `0x8000_0000_00b4_112d`（手册值 `…112f`，B(bit1) 按决策 1-02 清 0），写无效；**D 位由 FPU 实现**（A-17b：`m2_fp_d` PASS 1718 MATCH），置位如实反映，非信息性位（2026-11-14 订正） | R3S1 §19.1.2.2（PDF p368）、A-32、A-17b |
| `medeleg` | 仅低 16 位有效 | R3S1 §19.1.2.3（PDF p368）、A-29 |
| `mideleg` | 含 `MCIE_DELEG/LCOFIE/SEIE/STIE/SSIE`；M 外部/软件/计时器不可降级 | R3S1 §19.1.2.4 图 19.2（PDF p369）、§5.1（PDF p73） |
| `mip` | `MSIP` 只读（写 CLINT）；`SSIP` 在 M 可读写，委托后 S 可读写 | R3S1 §19.1.3.5 图 19.6（PDF p372–p374） |
| `menvcfg` | `STCE=63`、`PBMTE=62`、`CBCFE=6`、`CBIE=[5:4]`、`FIOM=0` | R3S1 §19.1.4.1 图 19.7（PDF p374–p375） |
| `mseccfg` | `MML/MMWP/RLB` 一次性锁定（仅硬复位清） | R3S1 §19.1.4.2（PDF p375） |
| `stimecmp` | 需 `menvcfg.STCE=1` **且** `mcounteren.TM=1`，否则非法指令 | R3S1 §19.2.6.1（PDF p387） |
| `mxstatus` | 字段名可用、位号 UNV-BE-02；`PMP4K` 无效；`COPINSTEE` 默认 0（A-31） | R3S1 §19.4.1.1（PDF p393–p395） |
| `mrmr` | 读 0、写无效、不抛异常 | R3S1 §19.4.1.7（PDF p403）、§14.7.1（PDF p157） |
| 未实现地址（不在 `f_csr_impl()` 且非 PMU/ECC/触发器 claim） | 读写都投递**非法指令**（`mcause=2`、`mtval`=指令编码） | `assumptions.md#A-217` |
| 实现集内地址的未建模位/功能 | 哑寄存器：读 0/读回写入值、写忽略、**不陷入** | `assumptions.md#A-30` |

### 8.4 trap 进入/返回

| 步骤 | 动作 | 出处 |
|---|---|---|
| 1 | 保存 PC（异常为出错指令 PC，中断为下一条 PC） | R3S1 §5.1（PDF p71）、§5.3.2（PDF p75） |
| 2 | `mcause.Interrupt` 置位并写向量号；`mtval` 按表 5.2 更新 | R3S1 表 5.1（PDF p72）、表 5.2（PDF p74） |
| 3 | `MIE→MPIE`，`MIE=0` | R3S1 §5.1（PDF p71） |
| 4 | 特权模式 → `MPP`，切换到 M | 同上 |
| 5 | `PC = mtvec.BASE` 或 `BASE + 4×cause`（`MODE=1`） | R3S1 §5.3.2（PDF p75–p76）、§19.1.2.6（PDF p371） |
| 返回 | `mret`：`mepc→PC`、`MPIE→MIE`、`MPP→模式` | R3S1 §5.2.2（PDF p74）、§5.3.3（PDF p76） |

- 异常在**退休边界**响应，异常指令之前的状态不提交（R3S1 §5.1 PDF p71）；非精确异常仅出现在总线错误晚到场景（R3S1 §5.2.3 PDF p74）。
- `mepc`/`sepc` 最低位恒 0（16 bit 对齐）（R3S1 §19.1.3.2 PDF p372、§19.2.3.2 PDF p386）。

```mermaid
flowchart LR
  T0["RTU 退休侧 exc/int + rob_idx + pc + cause"] -->|idu_csr_trap_vld| T1["CSR 写 mepc/mcause/mtval"]
  T1 --> T2["更新 MIE/MPIE/MPP"]
  T2 -->|csr_idu_trap_ack| T3["csr_idu_redirect_vld + pc 到 IFU"]
  T3 -->|idu_ifu_flush| T4["前端冲刷错误路径"]
```

### 8.5 中断与优先级

| 优先级（高→低） | 中断 | 出处 |
|---|---|---|
| 1 | L1 ECC 中断 | R3S1 §5.3.1（PDF p75） |
| 2 | M 态外部中断（`MEIP`） | 同上 |
| 3 | M 态软件中断（`MSIP`） | 同上 |
| 4 | M 态计时器中断（`MTIP`） | 同上 |
| 5 | S 态外部中断（`SEIP`） | 同上 |
| 6 | S 态软件中断（`SSIP`） | 同上 |
| 7 | S 态计时器中断（`STIP`） | 同上 |
| 8 | PMU 溢出中断 | 同上 |
| 9–13 | 被降级的 L1 ECC / SEI / SSI / STI / PMU 溢出 | 同上 |

| 向量号 | 类型 | 出处 |
|---|---|---|
| 1/3/5/7/9/11/13/16（Interrupt=1） | SSI / MSI / STI / MTI / SEI / MEI / PMU 溢出 / L1 D-Cache ECC | R3S1 表 5.1（PDF p72）、§15.2.2（PDF p160） |
| 1/2/3/4/5/6/7/8/9/11/12/13/15（Interrupt=0） | 取指访问错 / 非法指令 / 断点 / load 非对齐 / load 访问错 / store 非对齐 / store 访问错 / 三档 ecall / 三档 page fault | R3S1 表 5.1（PDF p72）、表 5.2（PDF p74） |

- M 态外部/软件/计时器中断**不可**委托；其他中断可（R3S1 §5.1 PDF p73）。
- 委托后 `mcause`/`scause`、`mepc`/`sepc`、`mtval`/`stval` 分别更新（R3S1 §5.1 PDF p73）。
- 计数器授权违规按非法指令处理（A-33）。

### 8.6 PMU

| 项 | 规格 | 出处 |
|---|---|---|
| 计数器 | `mcycle`、`minstret`、`mhpmcounter3..18`（16 个）；**19–31 不存在**，其控制寄存器未实现 | R3S1 §15.1（PDF p159–p160）、表 15.10（PDF p170） |
| 事件选择 | `mhpmevent3..18`：`OF=63`、`MINH=62`、`SINH=61`、`UINH=60`、`Event[7:0]`；`Event=0` 不计数 | R3S1 §15.3.10 表 15.8（PDF p167） |
| 事件表 | 索引 0x01–0x2A；其中 0x10–0x13 未定义，实际 38 个事件 | R3S1 表 15.9（PDF p167–p168） |
| `mhpmevent0/2` | 由 `mxstatus.OFINT=1` 使能读写；`MINH/SINH/UINH` 控制 cycle/instret 计数权限 | R3S1 §15.3.11（PDF p168–p169） |
| 溢出中断 | 统一向量号 **13**；`OF=0` 时溢出置位并中断，`OF=1` 时不中断 | R3S1 §15.2.2（PDF p160）、表 15.8（PDF p167） |
| 禁止计数 | `mcountinhibit`、`scountinhibit` | R3S1 §15.3.2（PDF p377–p378）、§15.3.6（PDF p384） |
| 授权 | `mcounteren`、`scounteren` | R3S1 §15.3.1（PDF p371）、§15.3.5（PDF p384） |
| 触发 | `MHPMSR/MHPMER`（0x7F1/0x7F2）、`SHPMSR/SHPMER`（0x5CA/0x5CB）；`MHPMCR.TME` 选 TRIGGER/STOP 或 START/END；S 态触发受 `MHPMCR.SCE` 控制 | R3S1 §15.5（PDF p170–p172） |

**事件归属（本 MAS 的 block → 事件）**

| 索引 | 事件 | 产生 block | 出处 |
|---|---|---|---|
| 0x01/0x02 | L1 ICache 访问/缺失 | IFU | 表 15.9（PDF p167） |
| 0x03–0x05 | I-uTLB/D-uTLB/jTLB 缺失 | MMU | 同上 |
| 0x06–0x09 | 条件/间接分支计数与错预测 | IFU + IU | 同上 |
| 0x0A | LSU 投机失败 | LSU | 同上 |
| 0x0B–0x0F | store 指令、L1D load/store 访问与缺失 | LSU | 同上 |
| 0x14–0x1A | RF 发射失败、指令计数、LSU 跨 4K/停顿/丢弃 | IDU + LSU | 表 15.9（PDF p167–p168） |
| 0x1B/0x1C | IFU 目标错预测/目标指令 | IFU | 同上 |
| 0x1D | ALU 指令计数 | **IU** | 同上 |
| 0x1E | LDST 指令计数 | LSU | 同上 |
| 0x1F | 向量 SIMD 指令计数 | **VU** | 同上 |
| 0x20/0x21 | CSR 指令 / sync 指令计数 | **CSR** | 同上 |
| 0x22 | 非对齐访存计数 | LSU | 同上 |
| 0x23/0x24 | 中断数 / 关中断周期 | **CSR** | 同上 |
| 0x25/0x26 | 环境调用 / 长跳转 | **CSR / IU** | 同上 |
| 0x27/0x28 | 前端/后端停顿周期 | IFU / IDU | 同上 |
| 0x29 | sync 停顿 | LSU | 同上 |
| 0x2A | 浮点指令计数 | **FPU** | 同上 |

- 指令退休计数 `minstret` 由 RTU 提供（3 条/周期并行退休）（R3S1 §2.2.5 PDF p39）。
- 每 block 输出 `pmu_<blk>_evt[31:0]` one-hot 事件脉冲，CSR 内按 `Event[7:0]` 选择并累加（D-MAS-BE-08）。

### 8.7 调试扩展寄存器

| 寄存器 | 位置 | 位域 | 复位值 | 出处 |
|---|---|---|---|---|
| `ITR` | DM DMI 地址 0x1F | `[31:0] instruction`（RW） | 0 | R3S1 表 13.2（PDF p152） |
| `CUSTOMCS` | 0x70 | `[15:0] coredbginfo`（RO，bit0 debug info=1、bit1 pcfifo=1、bit2 pipelineinfo=0）；`[17] cuscmdbusy`；`[28:25] cusbufcnt=0`；`[31:29] cuscmderr` | `16'h0003` | R3S1 表 13.3（PDF p152） |
| `CUSTOMCMD` | 0x71 | `[31:24] type`：0=异步调试请求、2=pc sample、3=context sample、1/其他保留 | 0 | R3S1 表 13.4（PDF p152–p153） |
| `CUSTOMBUF0–7` | 0x72–0x79 | 未实现 | — | R3S1 表 13.1（PDF p151） |
| `COMPID` | 0x7F | `[7:0] version=8'h01`、`[19:8] comptype=0`、`[31:20] vendorID=12'b1011_0110_1111` | `0xB6F0_0001`（推导：0xB6F<<20 \| 0x01） | R3S1 表 13.5（PDF p153） |
| `dcsr`/`dpc`/`dscratch0-1` | 0x7B0–0x7B3 | RISC-V Debug 0.13.2 | 0 | R3S1 表 4.3（PDF p64）、§19.1.9（PDF p381–p383） |
| `mdbginfo`/`mhaltcause`/`mpcfifo`/`mdbginfo2` | 0xFC0–0xFC3、0xFE0–0xFE3 | 调试信息与停因 | 0 | R3S1 表 4.6（PDF p67） |
| 触发器 | `tselect/tdata1-3/tinfo/tcontrol/mcontext`（0x7A0–0x7A8） | 1/3/8 个硬断点（Min/Typical/Max） | 0 | R3S1 表 4.3（PDF p64）、§13.2（PDF p149–p150） |

- 资源归属：`ITR/CUSTOMCS/CUSTOMCMD/CUSTOMBUF/COMPID` 与 `dcsr` 的 DM 侧寄存器实现在 `openpif_cluster` 的 `tdt_mp_top`（PD_TDT），核内只实现 `dcsr/dpc/dscratch0-1`、`mdbginfo/mhaltcause/mpcfifo` 与 trigger（R3S1 §13.4 PDF p151）；DMI 地址译码与 APB 桥属 `tdt_dmi_top`（cluster 外）。
- `ITR` 写入的指令直接送 IFU 执行，绕过取指（R3S1 §13.4.1 PDF p152）；异步调试请求经 RTU 立即进调试（R3S1 §13.3.2 PDF p150–p151）。
- abstract command 仅支持 CSR/GPR 读写，不支持内存（内存走 program buffer / SBA）（R3S1 §13.1 PDF p148–p149）。

### 8.8 接口

与 IDU 的边界信号取 `mas_frontend.md` §7.5（唯一契约）；`_o`/`_i` 后缀为对端视角。

**CSR 访问与 trap（`clk_core`）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `idu_csr_rreq_o` / `idu_csr_raddr_o` | I | 1 / 12 | 0 | 退休点 CSR 读请求 + 地址 |
| `csr_idu_rvld_i` / `csr_idu_rdata_i` / `csr_idu_rillegal_i` | O | 1 / 64 / 1 | 0 | 读数据 / 违规（cause 2） |
| `idu_csr_wreq_o` / `idu_csr_waddr_o` / `idu_csr_wdata_o` | I | 1 / 12 / 64 | 0 | 退休点 CSR 写请求 |
| `csr_idu_wack_i` / `csr_idu_willegal_i` | O | 1 / 1 | 0 | 写完成（1 拍）/ 违规 |
| `idu_csr_priv_o` | I | 2 | 3 | U=0、S=1、M=3 |
| `idu_csr_mret_o` / `idu_csr_sret_o` | I | 1 | 0 | xret 退休确认 |
| `csr_idu_xret_pc_i` | O | 64 | 0 | `mepc`/`sepc` |
| `idu_csr_trap_vld_o` / `_cause_o` / `_tval_o` / `_epc_o` | I | 1 / 64 / 64 / 64 | 0 | 异常入口（`cause` 的 Interrupt 位已置） |
| `csr_idu_trap_ack_i` | O | 1 | 0 | 入口 CSR 已更新 |
| `csr_idu_redirect_vld_i` / `csr_idu_redirect_pc_i` | O | 1 / 64 | 0 | trap/xret 重定向 PC |
| `csr_idu_intr_vld_i` / `csr_idu_intr_code_i` | O | 1 / 64 | 0 | 中断待处理 + cause |
| `idu_csr_intr_ack_o` | I | 1 | 0 | 中断已接受 |
| `idu_csr_fflags_vld_o` / `idu_csr_fflags_o` | I | 1 / 5 | 0 | 退休边界合并 `fflags`：每拍最多 3 条（RTU 并行退休）按位 OR；`FS=00`/异常指令不计入（D-MAS-BE-14，已冻结，前端 §7.5 同名同宽增列） |
| `csr_idu_cfg_i` | O | 24 | 0 | 功能开关 bundle（`MHCR/MHINT/MCOR/MXSTATUS` 开关位） |
| `csr_idu_mstatus_fs_i` / `_vs_i` | O | 2 / 2 | 0 | FP/向量门控 |
| `csr_idu_tvm_i` / `_tw_i` / `_tsr_i` | O | 1 | 0 | S 态限制 |
| `csr_int_in[5:0]` | I | 6 | 0 | `me/ms/mt/se/ss/st`，`clk_pic` 异步，2FF 同步 |
| `csr_mhartid` | I | 8 | 0 | 来自 cluster（A-27） |

**到 MMU / PMU 的配置输出（BLK-05，D-MAS-BE-19）**

MMU/PMP 侧没有寄存器，全部配置由 CSR 以本组信号送出；名字与 `mas_memory.md` §3.0 同名同宽（memory 侧按下表补齐 `csr_mmu_*` 接收端口）。全部 `clk_core`：

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `csr_mmu_satp` | O | 64 | 0 | `satp` 原值 `{MODE[63:60], ASID[59:44], PPN[43:0]}`；`MODE` 只回写 0/8/9（WARL） |
| `csr_mmu_priv` | O | 2 | **3** | 当前特权级（U=0/S=1/M=3），= `idu_csr_priv_o` 的 CSR 侧寄存副本（**产生方唯一 = IDU**）；供 PTW，并与前端 §7.2 的 `itlb_req_priv` 同值（前端直接用 `idu_csr_priv_o`，不施加 MPRV） |
| `csr_mmu_priv_eff` | O | 2 | **3** | **数据访问**有效特权级：`MPRV=1` 且当前非 M 时 = `MPP`，否则 = `csr_mmu_priv`；**直连 `dtlb_req_priv`/`lsu_priv_eff`**，LSU/MMU 不再自行做 MPRV 换算（单点施加在 CSR）。trap/xret 改特权级时它比 `idu_csr_priv_o` 晚 1 拍，因同拍已冲刷 younger 访存，不会用到旧值 |
| `csr_mmu_mprv` / `csr_mmu_sum` / `csr_mmu_mxr` | O | 1 / 1 / 1 | 0 | `mstatus.MPRV/SUM/MXR`，**各 1 bit 各一条、CSR 单点输出**：只作用于 load/store 与 D 侧翻译（`SUM`/`MXR` 对取指不生效）；前端不消费、也不回读 |
| `csr_mmu_mm` | O | 1 | 1 | `mxstatus.MM`：**消费者是 `openpif_lsu`（非对齐硬件拆分开关，OPENPIFV3 默认 1）**，MMU 不接收；名字前缀沿用本组只为集中管理 |
| `csr_mmu_pmpcfg` | O | `PMP_ENTRIES*8`（16 项 = **128**） | 0 | `PMP_ENTRIES/8` 个 pmpcfg 字 × 64 bit（`pmpcfg0/2/4/…` 扁平化；`[7:0]`=entry0 …）；表项数由 `openpif_params_pkg::PMP_ENTRIES` 决定（8/16/32/64，`-DOPENPIF_PMP_8|32|64`），CSR 侧结构已参数化（A-209） |
| `csr_mmu_pmpaddr` | O | `PMP_ENTRIES*(PA_W-2)`（16 项/PA40 = **608**；PA48 时 736） | 0 | 每表项 × **38** bit（PA40；PA48 → 46 bit）：`[37:0]`=entry0 …；每项为 `address[PA-1:2]`（`bit[1:0]` 不进该寄存器，R3S1 §6.4.2.2 PDF p87；与 `memory_model.md` §4.4 同口径）。CSR 编址 0x3B0+i，按有效表项数截断（A-209） |
| `csr_mmu_mseccfg` | O | 3 | 0 | `{RLB, MMWP, MML}`（Smepmp；位号按 Smepmp 1.0 = bit2/1/0，手册图 19.8 为位图，[INFERENCE]） |

**L2 配置面（B-06；`wiring_req/l2_cfg.md`，已接线：A-210/A-211）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `o_mccr2` | O | 64 | = `l2_cfg.mccr2_reset`（当前 `0x9`） | MCCR2 架构读值：RW 位取存储值（`MCCR2_WMASK` = L2EN/TPRF/DLTNCY/TLTNCY/IPRF/PAE），只读位由 `i_mccr2_ro` 覆盖（RFE/TSETUP/DSETUP/ECCEN），保留位读 0 |
| `i_mccr2_reset` | I | 64 | — | 复位值单一真源 = `openpif_l2_cfg::mccr2_reset`（随硬件参数变；S7 后 ECCEN=1 → `0xB`） |
| `i_mccr2_ro` | I | 64 | — | 只读位读值（core 由 `l2_cfg` 的 `rfe/tsetup/dsetup/eccen` 按位 3/19/24/1 拼装），写入无效 |

`openpif_l2_cfg` 实例在 `openpif_core`（`u_l2_cfg`）；`openpif_l2.csr_l2_mccr2` 接
`mccr2_for_l2`（bit0 归一为 PAE）。预取注入与 L2 流水延时参数化本波未接（A-211）。
| `csr_mmu_pbmte` | O | 1 | 0 | `menvcfg.PBMTE`（bit62）：Svpbmt 生效开关 |
| `csr_mmu_tvm` | O | 1 | 0 | `mstatus.TVM`：S 态 `sfence.vma`/`sinval` 的门控（非法指令本身由 IDU 译码级产生；MMU 侧做防御性门控，A-MMU-13） |
| `pmu_*_evt` | I | 32×9 | 0 | 各 block 事件总线 |
| `csr_pmu_evt_sel` | O | 8×16 | 0 | 事件选择广播 |
| `csr_dbg_halt_req/step/resume` | I | 3 | 0 | 来自 DM（`tclk`→`clk_core`） |
| `csr_dbg_dpc/dcsr` | O/I | 参数 | 0 | 调试状态 |

**到其它 block 的配置输出（`clk_core`）**

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `csr_mxstatus_*` | O | 参数 | 0 | `CUSTISAEE/COPINSTEE/CLINTEE/SPCE/OFINT/MM/UCME/ZKTE`（`MM` 另见 `csr_mmu_mm`） |
| `csr_l2_mccr2` / `csr_l2_mllwp` / `csr_l2_mllcpid` / `csr_l2_spce` | O | 64 / 64 / 3 / 1 | 0 | 与 §5.7 同名同宽（`MCCR2/MLLWP/MLLCPID/SPCE`） |
| `csr_ciu_smpen` / `csr_ciu_tlb_broad_dis` | O | 1 / 1 | 0 | 与 §6.6 同名同宽（`MSMPR.SMPEN`、`MHCR.TLB_BROAD_DIS`） |

**写 → 生效时刻（BLK-05 冻结）**

| 规则 | 内容 |
|---|---|
| 寄存器化 | 上表所有输出为 CSR 内寄存器输出（`clk_core`），CSR 写在该指令**退休点**落库，下一拍起新值对 MMU/LSU 可见 |
| 同址读 | CSR 写后同址读返回新值，且不早于 MMU 侧观察（`AC-CSR-14` 串行化） |
| `satp` | 写 `satp` 只改配置，**不**硬件冲刷 TLB；MMU 用「TLB 项携带写入时的 ASID 快照」判等，`satp.ASID` 变化后旧项自然不命中；需要强制失效时由软件 `sfence.vma` |
| `sfence.vma` | 顺序点 = 该指令退休且 `lsu_idu_idle` 拉高之后；冲刷经 IDU→CSR 的 CSR 写 + `mas_memory.md` §3.7 的 TLB 失效通路与 §6 的 DVM 广播完成，本文**不新增** flush 信号；冲刷完成前后续取指/访存 MUST NOT 使用旧 TLB 项 |
| PMP | `pmpcfg/pmpaddr/mseccfg` 变化当拍即对新访存生效（PMP 是组合查表，无 TLB 缓存）；`L=1`/`MMWP`/`MML` 锁定后 CSR 丢弃写入 |


### 8.9 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-CSR-01` | 权限矩阵 | M-RO 写 / M-RW 非 M / S 非 S / U 非 U → 非法指令 | R3S1 §19.1–§19.2（PDF p365–p387） |
| `AC-CSR-02` | 未实现地址 | 读写均投递非法指令（`mcause=2`、`mtval`=指令编码）；实现集内地址的未建模位按哑寄存器（读 0/读回写入值、不陷入） | A-217 / A-30 |
| `AC-CSR-03` | `misa` | 回读 `0x8000_0000_00b4_112d`（手册值 `…112f`，B 位按决策 1-02 清 0）；写无效 | R3S1 §19.1.2.2（PDF p368） |
| `AC-CSR-04` | trap 五步 | `mepc/mcause/mtval/MPIE/MPP` 与表 5.2 一致 | R3S1 §5.1（PDF p71）、表 5.2（PDF p74） |
| `AC-CSR-05` | 向量模式 | `mtvec.MODE=1` 时入口 = `BASE+4×cause`（异常仍用 BASE） | R3S1 §5.3.2（PDF p75–p76） |
| `AC-CSR-06` | 委托 | `medeleg` 低 16 位；M 外部/软件/计时器不可委托 | R3S1 §5.1（PDF p73） |
| `AC-CSR-07` | 中断优先级 | 13 级顺序与 §8.5 表一致 | R3S1 §5.3.1（PDF p75） |
| `AC-CSR-08` | `stimecmp` 条件 | 未使能 `STCE`/`TM` 时访问非法 | R3S1 §19.2.6.1（PDF p387） |
| `AC-CSR-09` | PMU 计数 | 每个事件号可计数；`Event=0` 不计数；19–31 不存在 | R3S1 §15.3.10（PDF p167）、§15.1（PDF p160） |
| `AC-CSR-10` | PMU 溢出 | `OF=0` 溢出 → 中断 13；`OF=1` 不中断、值冻结 | R3S1 表 15.8（PDF p167） |
| `AC-CSR-11` | 触发寄存器 | TRIGGER/STOP 与 START/END 两种模式的计数区间 | R3S1 §15.5.1–15.5.2（PDF p171–p172） |
| `AC-CSR-12` | 调试寄存器 | `CUSTOMCS.CUSCMDBUSY=1` 时写 `CUSTOMCMD` → `cuscmderr=1`；不支持 type → 2 | R3S1 表 13.3/13.4（PDF p152） |
| `AC-CSR-13` | `mrmr` | 读 0、写无效、无异常 | R3S1 §19.4.1.7（PDF p403） |
| `AC-CSR-14` | 串行化 | CSR 写后同址读返回新值（无乱序穿透） | R3S1 §3.1.1（PDF p42–p45） |
| `AC-CSR-15` | CSR→MMU 配置面 | 写 `satp/pmpcfg/pmpaddr/mseccfg/menvcfg.PBMTE` 与 `mstatus.{MPRV,SUM,MXR}` 后，下一条访存即按新配置翻译/检查；`MPRV=1` 且当前为 S/U 时 `csr_mmu_priv_eff == MPP` | R3S1 §19.1.2.1（PDF p367–p368）、§6.4（PDF p84–p87）；§8.8 |

## 9 openpif_cop（协处理器接口）

### 9.1 职责与边界

- 实现 R3S1 第 12 章（PDF p144–p147）：`custom0`–`custom3` 指令的发射、操作数传递、结果回写；最多 32 个协处理器（`index` 5 bit），预定义集 4 个（附录 B-7）。
- 不含协处理器本体；`COPINSTEE=0` 时全部自定义指令判非法（A-31）。
- 详细规格见 `spec/ip/coprocessor_interface.md`；本节给实现级契约。

### 9.2 结构与时序

```mermaid
flowchart LR
  P0["IDU 发射级 pC：index/func/源数据/dest/we/vl"] --> P1["iq_cop 发送队列 8 项（操作数随 uop 锁存）"]
  P1 -->|"ROB 头 + 无异常 + 信用可用"| P2["分配 txn_id → req_valid + req_txn + req_insn + 源数据"]
  P2 -->|req_ready 握手| P3["发送成功即退休，不等响应"]
  P3 --> P4["协处理器执行"]
  P4 -->|"resp_valid + resp_txn + data"| P5["按 txn_id 查挂账表 → 写回 GPR/FPR/VR"]
  P5 --> P6["释放 PRF tag + 归还 txn/信用"]
```

| 阶段 | 规则 | 出处 |
|---|---|---|
| 发射端口 | COP uop 由 IDU 发射级写入 `iq_cop`（8 项），**不占 p0–p9 的 10 个执行端口**，记为 `pC`（out-of-band）。手册把协处理器接口列为独立接口（第 12 章），不在 §1.2.2「10 执行」内 | R3S1 §12.2.1（PDF p145）、§1.2.2（PDF p29） |
| 操作数来源 | 入队时操作数已随 uop 锁存（C-2：IDU 在发射级读 PRF，随 uop 下发），**COP 无 PRF 读口**；scalar ≤3 源，vector ≤4 源（第 4 源 `v0` 掩码由两拍 `imm` 承载，D-MAS-BE-12） | R3S1 §12.2.2（PDF p146）；C-2 |
| 发送时机 | **确认不在错误路径之后**按序发送（ROB 头、无异常标记）；处理器快速退休，不等接收方响应 | R3S1 §12.2.1（PDF p145）、§12.2.3（PDF p147） |
| 握手 | `valid`/`ready`；`req` 等接收方 `ready` 才算发送成功（同拍分配 `txn_id`） | R3S1 §12.2.1（PDF p145） |
| 回写 | 需回写指令 MUST 收到 `resp` 并回写目的寄存器，否则寄存器资源耗尽 → 卡死；本文用 `COP_PWB` 挂账 + `COP_OSTD` 信用防死锁（§9.4） | R3S1 §12.2.3（PDF p147） |
| 不回写 | 控制类指令可连续发送，不占寄存器（只占 `txn` 槽） | R3S1 §12.3（PDF p147–p148） |
| 相关性 | `we=1` 时后续相关指令因 ptag busy 串行等待（性能注意），不引入额外互锁 | R3S1 §12.3（PDF p148） |

### 9.3 编码与 index

| 项 | 规格 | 出处 |
|---|---|---|
| 编码空间 | `custom0`–`custom3`；预定义集固定 `custom1`（`[6:0]=0101011`） | R3S1 §12.2.1（PDF p145）、附录 B-7（PDF p324 起） |
| `index` | 最大 5 bit，指定目标协处理器（最多 32） | R3S1 §12.2.2（PDF p146） |
| 预定义集 | 整型 `cpx0–10`（11）、向量 `vcpx0–10`（11）、浮点 `fcpx0–6`（7），共 29 条，`index` 最多 4 | `coprocessor_interface.md` §6 |
| 源操作数 | scalar 最多 3 个（第三源写 `rd` 域）；vector 最多 4 个（含 `vm` 指向 `v0`）。源数据随 uop 下发（`src1..3`），COP 不读 PRF | R3S1 §12.2.2（PDF p146）；C-2 |
| 立即数 | 部分编码空间可作立即数，经 `req_insn` 传出 | 同上 |
| 向量默认 | `lmul=1`，`vlmax = 1 × vlenb/vsew` | R3S1 §12.2.3（PDF p147） |
| 冲突 | MUST NOT 与厂商扩展指令编码重合 | R3S1 §12.2.3（PDF p146） |

- 矢量协处理器 uop 与 RVV 同规则 **2 拍**下发：第 0 拍 `src1..3` = 低 64 bit、`imm` = `v0[63:0]`；第 1 拍 = 高 64 bit、`imm` = `v0[127:64]`（D-MAS-BE-12，已冻结）。
- 实现选择（A-18）：`index` 全 5 bit 译码，`N_COP` 参数化（W0=4）；`index ≥ N_COP` → 非法指令；第三源与回写目的寄存器冲突时，按「`rd` 域既是第三源又无回写」解释（`we=0`），由指令功能描述文件区分（D-MAS-BE-09）。

### 9.4 信用、事务号与回写保证（BLK-04，D-MAS-BE-20）

**问题**：COP 指令「发送即退休」，而 `resp` 可能任意晚到；IDU 的 8 bit ptag 在退休后即被 free list 复用。若回写按 ptag 路由，迟到的 `resp` 会写到已被复用的物理寄存器上。本节用 **事务号 + 三层信用 + ptag 挂账** 消除该冲突。

| 资源 | 数量 | 分配 / 释放 | 耗尽时行为 |
|---|---|---|---|
| 事务槽 `COP_TXN` | 8（全局，`cop_req_txn[2:0]`） | `req_valid & req_ready` 当拍分配；匹配到 `resp` 后释放 | `cop_req_valid` 拉低——只阻塞 COP uop，不影响其他 uop |
| 每 index 信用 `COP_OSTD` | 8 / index | 同上，按 `cop_req_index` 独立计 | 该 index 的 uop 停发；其他 index 不受影响 |
| 回写挂账 `COP_PWB` | 8（仅 `we=1`） | `we=1` 发送时占用；写回完成当拍释放 | `we=1` 的 uop 停发；`we=0` 不受限 |

| 规则 | 内容 |
|---|---|
| 回写路由 | **只认 `cop_resp_txn`**：按 txn 号查挂账表得到 `{ptag, rob_idx, rd, class}` 并按 class 写 GPR/FPR/VR。`cop_resp_ptag`/`cop_resp_rd` 仅作载荷与断言，不参与路由（防止 ptag 复用错写） |
| ptag 生命周期 | ① `we=1` 发送后目的 PRF 项保持 busy；② ROB 项在发送成功当拍退休，但 **PRF 释放被 `COP_PWB` 挂账拦住**；③ `resp` 写回后同拍归还 tag 与三层信用；④ 因此未决 resp 的 ptag 永不会被重新分配，迟到回写**不可能**命中别的指令的目的 |
| 迟到/越界响应 | `resp_valid` 但 `resp_txn` 不在 outstanding 表 → 丢弃、不写寄存器、置 `cop_err_unexpected_resp`（PMU/调试可见）；重复 resp 同处理。**不产生架构异常**（接口无异常通道，A-18） |
| 无 resp | 不实现超时：信用耗尽后 COP uop 停发（可观测），手册所述「寄存器资源耗尽卡死」由信用上限结构性排除（D-MAS-BE-10 保持） |
| 冲刷/异常 | COP 指令只在非投机点发送，冲刷不产生在途请求；已发送请求的 resp 必达，挂账项不随冲刷释放 |
| 相关性 | `we=1` 的后续相关指令因 ptag busy 自然等待（记分牌互锁）；`we=0` 无相关性、可连续发送 |
| 发射与退休 | 发送点 = ROB 头且无异常标记；发送握手成功即退休（快速退休），不等响应 |
| 异常上报 | 协处理器不可上报异常；`resp` 只带数据 | 

### 9.5 接口

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 / 出处 |
|---|---|---|---|---|---|
| `cop_req_valid` | O | 1 | `clk_core` | 0 | 到协处理器的发送有效 |
| `cop_req_ready` | I | 1 | `clk_core` | 1 | 接收方就绪 |
| `cop_req_txn` | O | 3 | `clk_core` | 0 | **事务号**：发送握手当拍分配（0–7 循环），回写路由的唯一依据（§9.4） |
| `cop_req_insn` | O | 32 | `clk_core` | 0 | 原始指令码（含立即数/`func`） |
| `cop_req_index` | O | 5 | `clk_core` | 0 | 目标协处理器 |
| `cop_req_cop` | O | 2 | `clk_core` | 0 | 类型：0=scalar int、1=scalar fp、2=vector |
| `cop_req_we` | O | 1 | `clk_core` | 0 | 是否需回写（决定占用 `COP_PWB`） |
| `cop_req_rd` | O | 6 | `clk_core` | 0 | 目的寄存器号（类别由 `cop_req_cop` 定） |
| `cop_req_src1/2/3` | O | 64×3 / 拍 | `clk_core` | 0 | 来自 uop 同名域；scalar 单拍，vector 2 拍（低/高 64 bit，D-MAS-BE-12） |
| `cop_req_src1/2/3_tag` | O | 8×3 | `clk_core` | 0 | 源 ptag（仅相关性/断言，不参与回写路由） |
| `cop_req_imm` | O | 64 | `clk_core` | 0 | 立即数；矢量形式两拍分别承载 `v0[63:0]`/`v0[127:64]`（`vm=1` 时第 1 拍忽略） |
| `cop_req_vl`/`cop_req_vtype` | O | 8/8 | `clk_core` | 0 | 向量形式（`lmul=1`）；`vtype` = `{vsew[2:0], vlmul[2:0], vta, vma}` |
| `cop_resp_valid` | I | 1 | `clk_core` | 0 | 回写有效 |
| `cop_resp_txn` | I | 3 | `clk_core` | 0 | 事务号，MUST 原样回送 `cop_req_txn` |
| `cop_resp_index` | I | 5 | `clk_core` | 0 | 来源协处理器（断言用） |
| `cop_resp_rd` | I | 6 | `clk_core` | 0 | 目的寄存器号（与发送匹配，断言用） |
| `cop_resp_data` | I | 128 | `clk_core` | 0 | 结果（scalar 用低 64 位） |
| `cop_resp_ptag` | I | 8 | `clk_core` | 0 | 发送时携带的 ptag（仅断言，路由按 `txn`） |
| `csr_cop_copinstee` | I | 1 | `clk_core` | 0 | `mxstatus.COPINSTEE`（A-31） |
| `cop_wb_valid` / `_ptag` / `_data` / `_rd` / `_class` | O | 1 / 8 / 128 / 6 / 2 | `clk_core` | 0 | 到 IDU 的写回；`class` 同 `cop_req_cop`，`ptag=0` 表示不回写 |
| `cop_wb_done` | O | 1 | `clk_core` | 0 | 写回完成握手：归还 tag 与信用（§9.4） |
| `cop_err_unexpected_resp` | O | 1 | `clk_core` | 0 | 越界/重复 resp：丢弃并上报 PMU/调试，不产生异常 |

- `cop_req_insn`/`cop_req_index`/`cop_req_cop` 与手册图 12.3 的译码接口对应（R3S1 PDF p146）；手册未给完整信号名与位宽（A-18），以上为 OPENPIF 冻结契约。
- **矢量请求两拍连续**：`cop_req_valid` 保持两拍（`req_ready` 反压时保持），第 1 拍 `src1..3`/`imm` 换高 64 bit；接收方 MUST NOT 在这两拍之间插入其它请求。
- 跨核共享协处理器时，`index` 与 `hart` 的绑定由 SoC 互连决定（R3S1 §12.3 PDF p147–p148）；cluster 只在 `cop_pad_*` 端口透传。

### 9.6 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-COP-01` | `COPINSTEE=0` | 全部自定义指令 → `mcause=2`，`req` 通道无输出 | R3S1 §12.1（PDF p144） |
| `AC-COP-02` | index 译码 | 32 个 index 均可寻址；`index ≥ N_COP` → 非法 | R3S1 §12.2.2（PDF p146） |
| `AC-COP-03` | 非投机发送 | 错误预测路径上的自定义指令不出现在 `req` | R3S1 §12.2.1（PDF p145） |
| `AC-COP-04` | 按序 | `req_insn` 顺序 = 程序序 | R3S1 §12.2.3（PDF p147） |
| `AC-COP-05` | 不回写指令 | 连续发送不阻塞、不占寄存器 | R3S1 §12.3（PDF p148） |
| `AC-COP-06` | 回写正确性 | `resp` 按 tag/rd 写回，类型路由正确（GPR/FPR/VR） | R3S1 §12.2.1（PDF p145） |
| `AC-COP-07` | 背压 | `req_ready=0` 时不重复发送、不丢指令 | R3S1 §12.2.1（PDF p145） |
| `AC-COP-08` | 信用耗尽 | 8 个 txn/8 个 `COP_PWB`/8 个每-index 信用各自耗尽时只阻塞 COP uop，其他 uop 不停；从 PMU/调试可观测 | R3S1 §12.2.3（PDF p147）、D-MAS-BE-10/20 |
| `AC-COP-09` | 编码冲突 | 与厂商扩展编码重合 → 非法（编译期/译码检查） | R3S1 §12.2.3（PDF p146） |
| `AC-COP-10` | txn 路由与 ptag 复用 | 发送 txn=3（ptag=A）后该指令退休、A 被后续指令复用，再回 resp(txn=3) → 只写 A 对应挂账项、复用后的寄存器内容不变 | §9.4；R3S1 §12.2.1（PDF p145） |
| `AC-COP-11` | 越界 resp | `resp_txn` 不在 outstanding 表 → 丢弃 + `cop_err_unexpected_resp=1`，无架构副作用 | §9.4；A-18 |

### 9.7 as-built（2026-11-13）

实现：`rtl/coproc/openpif_cop_defs_pkg.sv`（唯一定义源）、`openpif_cop_decd.sv`（ID 级组合译码，0 拍）、
`openpif_cop_if.sv`（iq_cop + req/resp + 事务/信用/回写）。**接线状态（2026-11-15，G-B1）**：
`openpif_cop_decd` 与 `openpif_cop_if` 均已在 `openpif_core` 内例化；`cop_if` 的 **req/resp 通道**
提到核顶层（`o_cop_req_*` / `i_cop_req_ready` / `i_cop_resp_*`，`openpif_cluster` 与各 TB
按「无协处理器」接常量）。**入队侧仍恒 0**：`COPINSTEE` 位号在图 19.28 上不可读（A-31），
`i_copinstee` 恒 0 ⇒ 全部 custom0–3 指令在 ID 级即非法，核内没有合法 COP uop，因而也没有
EX 级生产者（`o_cop_req_valid` 恒 0，逐拍等价于接线前）；回写/错误/水位输出暂无消费者。
开通（A-31 的 Q1–Q3）时要补的东西见 `plan/wiring_req/coproc.md` §3.2/§4。详细规格见
`spec/ip/coprocessor_interface.md` §9，本节只记与 §9.2–§9.5 的**偏差**。

| 项 | §9 原契约 | as-built | 原因 |
|---|---|---|---|
| 回写「不回写」表示 | `ptag=0` | 显式 `o_wb_we` | ptag 0 是合法值，歧义 |
| 矢量两拍 | 「uop 两拍下发」 | 队列占 **2 项**（`beat1=0/1`），FIFO 相邻自动连续 | 本核无 uop bundle，按项实现更简单且不破坏「两拍间不插其它请求」 |
| 入队 ready | 未定义 | `ready` 依赖 `i_enq_beat1` ⇒ 生产者 MUST **先给 payload 再等 ready** | 否则第 1 拍永远等不到 ready（单测踩过） |
| 冲刷 | 「冲刷不产生在途请求」 | 新增 `i_flush`：只丢**未发送**项，事务表保留；半条矢量 → `o_err_flush_inflight` | 顺序核在 EX 入队，冲刷时会留下未发送项 |
| 错误观测 | 只有 `cop_err_unexpected_resp` | 另加 `o_err_resp_mismatch` / `o_err_flush_inflight` | 断言/调试可见性 |
| 容量 | 三个 8 固定 | 端口比较门限参数化（`TXN_CAP/OSTD_CAP/PWB_CAP`，默认 = 8） | 单测用 `OSTD_CAP=2` 例化，证明每 index 信用**按 index 独立**（AC-COP-08），全局实现会在该例上误停其它 index |
| 超时 | 「不实现超时」 | 仍不实现；超时由单测看门狗（`TMOUT=120` 拍）断言 | 手册无超时语义，硬件只保证「信用耗尽即停发」可观测 |

验证证据：`verification/tb/unit/run_coproc_unit.sh`（正向 340 checks；负向 3 注入各自必红）、
`verification/testcases/directed/m5_coproc`（12 条 custom 指令全部 cause 2 + mtval 正确，RTL PASS + MATCH）、
`utils/rtl_lint.sh --path rtl`（`rtl/coproc/**` 0 warning）。


## 10 openpif_cluster

### 10.1 职责与边界

- 1–4 核实例化、L2/CIU/BUSIF 共享、每核 6 路中断路由、cluster/core 上下电时序、多 cluster 单端口调试接入（`tdt_mp_top`）、DFT 与钳位信号。
- 不含 `pic_top` 与 `tdt_dmi_top`（均为 cluster 外的独立交付单元，R3S1 §2.4 PDF p40；`ip_list.md` IP-10/IP-13）。

### 10.2 结构

```mermaid
flowchart TB
  RST["pad_cpu_rst_b / pad_core(x)_rst_b"] --> CDC["复位同步 + 时钟门控"]
  CLK["pll_cpu_clk"] --> CDC
  CDC --> CORES["core0..3"]
  INT["pad_core(x)_{me,ms,mt,se,ss,st}_int"] --> SYNC["中断同步 2FF"]
  SYNC --> CORES
  PICAPB["cluster 到 pic_top 的 APB master"] --- CORES
  CORES --> CIU["openpif_ciu"]
  CIU --> L2["openpif_l2"]
  L2 --> BIU["openpif_busif"]
  BIU --> PADS["AXI/ACE、DCP、LLP 端口"]
  DM["tdt_dmi_top APB"] --> TDT["tdt_mp_top（PD_TDT）"]
  TDT --> CORES
  PM["lpmd / no_op / l2 flush 握手"] --- CORES
  PM --- L2
  DFT["pad_yy_dft_*"] --> L2
  DFT --> CORES
```

### 10.3 多 hart 与共享

| 项 | 规格 | 出处 |
|---|---|---|
| hart 数 | 1–4（W0=1） | R3S1 表 1.1（PDF p30） |
| `hart_id` | `cluster_base + core_index`（cluster-major 连续） | A-27；R3S1 §10.1.1（PDF p113）、§10.3（PDF p120） |
| `mhartid` | 由 `hart_id` 常量输出 | R3S1 §19.1.1.4（PDF p365） |
| 复位向量 | 每核 `pad_core(x)_rvba[39:0]`（`[0]` 需为 0），`MRVBR` 改为每核私有只读 | R3S1 §14.7.1（PDF p158）；IM-R2S1 PDF p37、p56 |
| L2 共享 | 4 核共享一个 L2，每核独立 L1 I/D | R3S1 §7.1（PDF p88） |
| SMPEN | `MSMPR.SMPEN` 控制该核是否接受 snoop；下电前清 0、上电后置 1 | R3S1 §14.7.1（PDF p157） |

### 10.4 中断路由

| 项 | 规格 | 出处 |
|---|---|---|
| 每核输入 | `me/ms/mt/se/ss/st` 6 路，ASYNC 域，内部同步 | IM-R2S1 §4.6（PDF p44）；R3S1 §2.4.1（PDF p40） |
| 时钟/复位一致性 | `clusterx_clk` 与 cluster 主时钟一致；`clusterx_rst_b` 与 `pad_cpu_rst_b` 一致 | IM-R2S1 §4.3（PDF p38） |
| APB 通路 | `ciu_pic_{paddr[31:0],penable,psel,pprot[1:0],pwdata}` → pic_top；回程 `pic_clusterx_{prdata,pready,pslverr}` | IM-R2S1 §7.2（PDF p70） |
| `pprot` 语义 | `2'b11`=M、`2'b01`=S、`2'b00`=U | `interrupt_bus.md` §3.1 |
| 分发粒度 | (hart, 模式) 独立 IE/阈值/CLAIM | R3S1 §10.2（PDF p119–p120） |
| 跨域 | 中断输入与 APB 均经 `rtl/common/cdc_*`；中断为电平/脉冲语义由 pic_top 保证 | IM-R2S1 §7（PDF p69–p71） |

### 10.5 电源与上下电

| 模式 | 行为 | 出处 |
|---|---|---|
| 正常 | 各核与 L2 正常运行 | R3S1 §14.2（PDF p154） |
| 核心 WFI | 执行 `WFI` → `core(x)_pad_lpmd_b[1:0]=2'b00`；L2 关闭该核全局 ICG；snoop 可临时唤醒、不退出 WFI | R3S1 §14.3（PDF p155）；IM-R2S1 PDF p46 |
| 单核下电 | 关中断 → 关预取 → D-Cache INV&CLR ALL → 关 D-Cache → `SMPEN=0` → `sync.is`/`fence.i` → `WFI` | R3S1 §14.4（PDF p155–p156） |
| Cluster 下电 | 主核流程同上 → SoC 拉 `pad_cpu_l2cache_flush_req` → CPU 回 `cpu_pad_l2cache_flush_done` → SoC 拉低 req → 等 `cpu_pad_no_op=1` → 钳位 → 复位 → 掉电 | R3S1 §14.5（PDF p156–p157） |
| 简化整体下电 | 全核 `lpmd_b==00` 后清 L2；`no_op` 表示 L2 空闲 | R3S1 §14.6（PDF p157–p158） |

```mermaid
flowchart LR
  N["NORMAL"] -->|执行 WFI| W["WFI lpmd_b=00"]
  W -->|中断/调试/复位| N
  W -->|SoC 拉低 core rst_b 并掉电| O["CORE_OFF"]
  O -->|上电+释放复位+初始化| N
  N -->|全核 WFI 且 SoC 拉高 flush_req| F["L2_FLUSH"]
  F -->|flush_done=1| FD["L2_DONE"]
  FD -->|SoC 拉低 req、no_op=1| NO["NO_OP"]
  NO -->|钳位+复位+掉电| OFF["CLUSTER_OFF"]
  OFF -->|上电+释放复位| N
```

| 接口信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 / 出处 |
|---|---|---|---|---|---|
| `core(x)_pad_lpmd_b` | O | 2 | `clk_sys` | `2'b11` | `00`=低功耗、`11`=正常（IM-R2S1 PDF p46） |
| `cpu_pad_no_op` | O | 1 | `clk_sys` | 0 | 全核低功耗且 L2 无未完成传输（IM-R2S1 PDF p46） |
| `pad_cpu_l2cache_flush_req` | I | 1 | `clk_sys` | 0 | SoC 驱动的 L2 清空请求（IM-R2S1 PDF p46） |
| `cpu_pad_l2cache_flush_done` | O | 1 | `clk_sys` | 0 | 清空完成（PDF p46） |
| `pad_cpu_l2cache_init_disable` | I | 1 | `clk_sys` | 0 | 允许 L2 RAM 不掉电时禁止初始化（IM-R2S1 PDF p37） |
| `pad_tdt_dm_core_unavail[x]` | I | N | `tclk` | 0 | 屏蔽对下电核的调试请求（R3S1 §14.4 PDF p156） |
| `pad_core(x)_rst_b` / `pad_cpu_rst_b` | I | 1 | ASYNC | 0 | 单核/全局复位（IM-R2S1 PDF p37） |
| `pad_core(x)_rvba[39:0]` | I | 40 | CPU | 0 | 每核复位向量，`[0]` 必须为 0（IM-R2S1 PDF p37） |

### 10.6 调试与 DFT

| 项 | 规格 | 出处 |
|---|---|---|
| 调试框架 | 多 cluster 多核单端口：1 个共享 JTAG → 各 cluster DM | R3S1 §2.4.3（PDF p40） |
| DM 侧 APB | `tdt_dmi_paddr[17:0]`（A-21，默认 18 bit）、`psel/penable/pwrite`、`prdata[31:0]`、`pready/pslverr` | A-21；IM-R2S1 表 8.4（PDF p73） |
| 异步调试 | `CUSTOMCMD.type=0` → 核内 RTU 立即进调试 | R3S1 §13.3.2（PDF p150–p151） |
| 同步调试 | `dmcontrol.haltreq=1`，等当前指令退休 | R3S1 §13.3.1（PDF p150） |
| 复位后进调试 | 支持（Debug 0.13.2） | R3S1 §13.1（PDF p148） |
| SBA | 可选额外 AXI 从口；narrow 最小 32 bit、LEN 固定 0、outstanding 1、无乱序/interleaving/非对齐 | R3S1 §13.1（PDF p149） |
| DFT RAM hold | `pad_yy_dft_ram_hold` shift 时拉低 RAM 片选 | IM-R2S1 第十章（PDF p78） |
| DFT multicycle | `pad_yy_dft_mcp_hold` capture 时关 L2 分频时钟 | IM-R2S1（PDF p78）；R3S1 §7.4.4（PDF p94） |

**核级 DFT 接线（已落地，A-212）**：`openpif_core` 顶层 12 个 `pad_yy_*` 输入
（`scan_enable/scan_mode/icg_scan_en/scan_rst_b/dft_clk_rst_b/dft_clk_disable/
dft_ram_hold/dft_mcp_hold/dft_clk_sel/mbist_mode/mbist_req/mbist_rst_b`，
INT 表 4.11）→ `u_dft`。复位链为
`u_dft.core_rst_n_o → openpif_reset_sync(2 级) → rst_n_int`，扫描模式下
`rst_sync_bypass_o` 旁路同步器。功能模式 12 pad MUST 全 0（TB/harness 已同批
tie 0）。`ram_cs_hold_o` 的 `openpif_sram_cs_hold` 落点在各 RAM 消费方
（`rtl/cache/**`、`rtl/l2/**`、`rtl/mmu/**`），本波未接。

### 10.7 验收点

| ID | 验收点 | 期望 | 依据 |
|---|---|---|---|
| `AC-CL-01` | 多核启动 | 仅核 0 先释放复位；`pad_cpu_rst_b` 先于首个核复位释放 | IM-R2S1 PDF p54–p55 |
| `AC-CL-02` | `hart_id` | cluster-major 连续；`mhartid` 回读一致 | A-27；R3S1 §19.1.1.4（PDF p365） |
| `AC-CL-03` | 中断路由 | 6 路中断按 (hart, 模式) 分发；跨域无丢失/毛刺 | R3S1 §10.2（PDF p119–p120）、IM-R2S1 PDF p44 |
| `AC-CL-04` | WFI | `lpmd_b==00`；snoop 临时唤醒后仍在 WFI | R3S1 §14.3（PDF p155） |
| `AC-CL-05` | 单核下电/上电 | 完整序列后重新从 `rvba` 启动 | R3S1 §14.4（PDF p155–p156） |
| `AC-CL-06` | Cluster 下电 | `flush_req→flush_done→no_op` 握手顺序正确；掉电前钳位 | R3S1 §14.5（PDF p156–p157） |
| `AC-CL-07` | `SMPEN` | =0 时顶层不发送 snoop；=1 恢复 | R3S1 §14.7.1（PDF p157） |
| `AC-CL-08` | `no_op` | 有未完成 L2 传输时为 0 | IM-R2S1 PDF p46 |
| `AC-CL-09` | DVFS/时钟比 | 主接口 1:1…1:8、LLP 1:N 下功能正确 | R3S1 §2.3.3（PDF p39）、§11.3.1（PDF p141） |
| `AC-CL-10` | 调试多 cluster | 单 JTAG 选择任一 cluster；`core_unavail` 屏蔽下电核 | R3S1 §2.4.3（PDF p40）、§14.4（PDF p156） |

## 11 追溯、未决项与决策

### 11.1 需求 → 验收追溯

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-BE-IU-01` | RV64I 整数执行与保留编码非法 | IU | `AC-IU-01`、`AC-IU-06` |
| `REQ-BE-IU-02` | RV64M 乘除（基 16 SRT，3–20 周期） | IU | `AC-IU-02`、`AC-IU-03`、`AC-IU-04` |
| `REQ-BE-IU-03` | 0 延时 move 与 forwarding | IU + IDU | `AC-IU-05` |
| `REQ-BE-IU-04` | BJU 单周期预测错误处理 | IU | `AC-IU-07` |
| `REQ-BE-IU-05` | 厂商算术/位操作与门控 | IU | `AC-IU-08`、`AC-IU-09` |
| `REQ-BE-FP-01` | F + D + Zfh + Zfa | FPU | `AC-FP-01`、`AC-FP-02`、`AC-FP-06` |
| `REQ-BE-FP-02` | 装箱（高位置 1）与 NaN | FPU | `AC-FP-05`、`AC-FP-07` |
| `REQ-BE-FP-03` | `fflags` 累积与退休提交 | FPU + CSR | `AC-FP-03`、`AC-FP-04`、`AC-FP-09` |
| `REQ-BE-VU-01` | VLEN=128、RVV 1.0、SEW/LMUL | VU | `AC-VU-01`、`AC-VU-02` |
| `REQ-BE-VU-02` | 运算流水 + 访存经 LSU（segment 由 LSU 执行） | VU + LSU | `AC-VU-02`、`AC-VU-03`、`AC-VU-07` |
| `REQ-BE-VU-03` | 精确异常与 `vstart` | VU | `AC-VU-04`、`AC-VU-05`、`AC-VU-09` |
| `REQ-BE-L2-01` | 16 路 / bank / 带宽 | L2 | `AC-L2-01`、`AC-L2-02` |
| `REQ-BE-L2-02` | latency 配置与 2 分频 | L2 | `AC-L2-03`、`AC-L2-04` |
| `REQ-BE-L2-03` | partition（A-35） | L2 | `AC-L2-05`、`AC-L2-06` |
| `REQ-BE-L2-04` | Inclusive + snoop filter | L2 + CIU | `AC-L2-07`、`AC-L2-10` |
| `REQ-BE-L2-05` | ECC 与中断 | L2 | `AC-L2-08` |
| `REQ-BE-CIU-01` | MESI、2 监听缓冲、旁路 | CIU | `AC-CIU-01`、`AC-CIU-02`、`AC-CIU-03` |
| `REQ-BE-CIU-02` | TLB/ICache 广播、DVM | CIU + BUSIF | `AC-CIU-04`、`AC-CIU-07` |
| `REQ-BE-CIU-03` | LR/SC 监视器 | CIU | `AC-CIU-05`、`AC-CIU-06` |
| `REQ-BE-BIU-01` | ACE/AXI 主口、ID、outstanding | BUSIF | `AC-BIU-01`、`AC-BIU-02`、`AC-BIU-03`、`AC-BIU-11` |
| `REQ-BE-BIU-02` | 响应与异常 | BUSIF | `AC-BIU-04` |
| `REQ-BE-BIU-03` | DVM 报文 | BUSIF | `AC-BIU-05`、`AC-BIU-06` |
| `REQ-BE-BIU-04` | DCP | BUSIF | `AC-BIU-07`、`AC-BIU-08` |
| `REQ-BE-BIU-05` | LLP（A-20/A-24） | BUSIF | `AC-BIU-09` |
| `REQ-BE-BIU-06` | 时钟比与 flopped 输出 | BUSIF | `AC-BIU-10`、`AC-BIU-11` |
| `REQ-BE-CSR-01` | 寄存器分区与权限 | CSR | `AC-CSR-01`、`AC-CSR-02`、`AC-CSR-03`、`AC-CSR-13` |
| `REQ-BE-CSR-02` | trap / 委托 / 优先级 / 向量 / `stimecmp` | CSR | `AC-CSR-04`、`AC-CSR-05`、`AC-CSR-06`、`AC-CSR-07`、`AC-CSR-08`、`AC-CSR-14` |
| `REQ-BE-CSR-03` | PMU 事件、溢出、触发 | CSR | `AC-CSR-09`、`AC-CSR-10`、`AC-CSR-11` |
| `REQ-BE-CSR-04` | 调试扩展寄存器 | CSR + CLUSTER | `AC-CSR-12`、`AC-CL-10` |
| `REQ-BE-COP-01` | req/resp、index、非投机、txn 路由与回写信用 | COP | `AC-COP-01`–`AC-COP-11` |
| `REQ-BE-CL-01` | 多 hart、L2 共享、中断路由 | CLUSTER | `AC-CL-01`–`AC-CL-03` |
| `REQ-BE-CL-02` | 上下电与握手 | CLUSTER | `AC-CL-04`–`AC-CL-08` |

### 11.2 未决项（UNV）

| ID | 内容 | 影响 | 当前处置 |
|---|---|---|---|
| `UNV-BE-01` | 已关闭：ROB 深度与 ptag 宽度 | `rob_idx`/`ptag` 位宽 | `mas_frontend.md` §5.3 冻结 `ROB_N=128`、§4.2 冻结 ptag 8 bit |
| `UNV-BE-02` | `mxstatus` 各字段位号（图 19.28 为位图） | `CUSTISAEE`/`COPINSTEE`/`SPCE` 等门控 | `COPINSTEE` 默认 0（A-31）；其余待位图转录 |
| `UNV-BE-03` | 已关闭：端口数与划分 | 发射仲裁预算 | 主会话裁决 10 口（p0–p4/p5–p7/p8/p9），无 ALU2；矢量走 p5–p7（D-MAS-BE-01） |
| `UNV-BE-04` | `FF0/FF1` 无匹配位时的返回值 | 位操作类边界 | 待附录 B-2 术语取证后冻结，暂按 RISC-V Zbb 语义 [INFERENCE] |
| `UNV-BE-05` | RVV 版本：1.0（PDF p33）vs `1.0-rc1-20210608`（PDF p101） | 矢量指令边界行为 | 按 1.0 实现，差异行逐条记录于 verif plan |
| `UNV-BE-06` | 矢量浮点是否更新 `fflags` | 矢量 FP 状态 | 按 RVV 1.0 不更新（[INFERENCE]），断言隔离标量路径 |
| `UNV-BE-07` | 矢量访存地址 SO=1 的硬件行为（手册只写「不能为 1」） | 矢量访存属性检查 | 断言 SO=1 请求不发出；错误场景由 SoC SYSMAP 保证 |
| `UNV-BE-08` | 已关闭：`mhpmcounter19..31` 存在性 | PMU 寄存器表 | `spec/ip/csr.md` 已按手册修正为 `hpmcounter3..18`（PDF p159） |
| `UNV-BE-09` | `pad_slvif_awuser` 宽度与语义（U-5） | DCP partition ID | 1 bit 占位，随集成确认 |
| `UNV-BE-10` | `ciu_pic_pwdata` 手册记 33 bit | APB 主口位宽 | 按 32 bit 实现，记录手册笔误 |
| `UNV-BE-11` | L2 `way/group` 与 8 group 的映射（A-35 取 2 way/group） | partition 掩码 | 按 A-35；`MLLWP` 8 组 × 8 PID |
| `UNV-BE-12` | **已关闭**：矢量源操作数打包 | VU/COP 矢量源 | 冻结为 D-MAS-BE-12：每 uop 2 拍，`uop_src1..3` 低/高 64 bit，两拍 `uop_imm` 承载 `v0[63:0]`/`v0[127:64]`；bundle 448 bit；§0.3/§4.6/§9.3 已落字面 |
| `UNV-BE-13` | **已关闭**：`done_bcast` 位宽/时序 | DIV/FDSU/VDIVU 唤醒 | 冻结为 `done_bcast_vld`(1)+`done_bcast_ptag`(8)：单飞单元每拍至多 1 个 ptag，仅唤醒、不带数据，与 `wb_*` 同拍或早 1 拍（§0.3、D-MAS-BE-15） |
| `UNV-BE-14` | **已关闭**：写回扩展（异常码、`tval`、写回组数、`fflags` 提交） | 异常精确上报、写回带宽、`fflags` 提交 | `wb_cause`(5)+`wb_tval`(64) 与 `lsu_idu_wb_cause_i` 同名同宽；IU 3 组写回（D-MAS-BE-13）；`idu_csr_fflags_vld_o`+`idu_csr_fflags_o`(5) 每拍最多 3 条 OR 合并（§0.3/§2.7/§3.5/§8.8） |

### 11.3 设计决策（D-MAS-BE）

| ID | 决策 | 理由 | 影响 |
|---|---|---|---|
| `D-MAS-BE-01` | 端口划分（W0 冻结）：p0 `alu0`、p1 `alu1`、p2 `mul`、p3 `div`、p4 `bru`、p5 `falu`、p6 `fma`、p7 `fdiv`、p8 `lsu0`、p9 `lsu1`；矢量运算 uop 走 p5–p7 的 `iq_vec` 子队列、每 uop 占 2 拍；COP uop 走 `pC`（`iq_cop`，不占 10 口） | 手册只给总数与单元构成（PDF p29、p38）；frontend §5.1 冻结 10 口 | 发射仲裁、VU/COP 分发 |
| `D-MAS-BE-02` | 操作数未就绪不发射（IDU 侧就绪位），后端不做操作数重放 | 与物理寄存器重命名 + 乱序发射一致（PDF p38） | IDU 契约 |
| `D-MAS-BE-03` | 多周期单元「完成广播（仅唤醒）+ 写回数据」两段式；PRF 写在 IDU，退休边界才可见 | 精确异常与投机恢复（PDF p71）；C-2 | 各执行单元写回 |
| `D-MAS-BE-04` | FP 装箱：FP32 高 32 位全 1、FP16 高 48 位全 1；规范 NaN | 手册高位置 1 规则（PDF p61） | FPU/LSU/COP |
| `D-MAS-BE-05` | 拆分 FP 指令（1+1、3+1）第二段占用 GPR 写回端口 | 手册延时表（PDF p46–p48） | 写回仲裁 |
| `D-MAS-BE-06` | L2 partition 默认关闭（`PAE=0`）；开启后按 A-35 way 掩码 | 手册允许不支持 partition（PDF p399） | L2 替换/驱逐 |
| `D-MAS-BE-07` | outstanding 用可逆信用计数，不足反压 | 手册只给上限（PDF p127） | L2/CIU 反压 |
| `D-MAS-BE-08` | PMU 事件由各 block 输出 one-hot 脉冲，CSR 侧选择累加 | 手册事件表跨单元（PDF p167–p168） | PMU 布线 |
| `D-MAS-BE-09` | 协处理器 `index` 全 5 bit 译码，`N_COP` 参数化；`we=0` 时 `rd` 域作第三源 | A-18 要求最小实现并记录 | COP 译码 |
| `D-MAS-BE-10` | 每 index `COP_OSTD=8` 回写信用，耗尽只阻塞协处理器指令分发 | 避免手册所述寄存器耗尽卡死（PDF p147） | COP 流控、验证约束 |
| `D-MAS-BE-11` | 后端不含寄存器堆、不读 PRF/VR；操作数随 uop 下发，只按 ptag 回写 | C-2 裁决；R3S1 §2.2.5（PDF p38）PRF 在 RTU | IU/FPU/VU/COP 接口 |
| `D-MAS-BE-12` | 矢量 uop（含矢量协处理器）2 拍下发：`uop_src1..3` 低/高 64 bit，两拍 `uop_imm` 承载 `v0[63:0]`/`v0[127:64]`；两拍 `pc/tag/rob_idx` 相同、不设 beat 位；`vcfg.vm=1` 忽略第 1 拍 `imm` | 448 bit uop 装不下 3×128+128 bit；Main loop-2 裁决按两拍（前端 §7.4 / C-1） | VU/COP 源操作数（已冻结） |
| `D-MAS-BE-13` | IU 写回扩为 3 组：alu0、alu1、mul/div 仲裁 | 2 ALU + 乘除需独立写回带宽 | 写回仲裁（已冻结，前端 §7.4 同名同宽补齐） |
| `D-MAS-BE-14` | `fflags` 由 RTU 在退休边界经 `idu_csr_fflags_o` 合并到 CSR | FPU 不再持有 fcsr，提交须精确 | FPU↔CSR 接口 |
| `D-MAS-BE-15` | `done_bcast` 仅唤醒、不携带数据；形态冻结为 `done_bcast_vld`+`done_bcast_ptag[7:0]`，单飞单元每拍至多 1 个，与 `wb_*` 同拍或早 1 拍 | C-2 要求 done_bcast 只释放记分牌；BLK-06 | 多周期单元 |
| `D-MAS-BE-16` | 矢量访存通路唯一：`is_vec=1` 的 load/store uop 走 p8/p9 由 LSU 执行；VU 不建访存流水、无 `vu_lsu_*` 端口；逐元素 `vstart` 由 LSU 上报 | frontend §5.1「向量 load/store 只走 p8 或 p9 之一」；`mas_memory.md` §2.2/§2.7 | VU 结构、LSU 负载（BLK-01） |
| `D-MAS-BE-17` | L1D↔CIU snoop 冻结：`l1d_ciu_snoop_*`，类型 2 bit（Shared/Unique/Clean/Invalidate），供数 256 bit/拍 × 2 拍 = 64 B 行，附 `data_vld/rdy/last` | 手册 §2.3.1 只给「2 路监听缓冲」；与 `mas_memory.md` §5.4 同宽 | CIU/L1D 接口（BLK-02） |
| `D-MAS-BE-18` | L2 边界命名一套 `l2_ciu_*`/`l2_biu_*`/`csr_l2_*`；带宽分层：阵列 1024 bit/拍、端口 2×128 bit/拍、L1D↔CIU 128 bit/拍 | 手册 §2.3.2「1024 比特」是阵列口；端口如为 1024 bit 则与主接口/L1D 宽度矛盾 | L2/CIU/BUSIF 接口（BLK-03） |
| `D-MAS-BE-19` | CSR→MMU/PMP 输出面冻结为 `csr_mmu_satp/priv/priv_eff/mprv/sum/mxr/mm/pmpcfg/pmpaddr/mseccfg/pbmte/tvm`：`pmpaddr` 每项 38 bit（= `address[PA-1:2]`，16 项共 608；PA48 → 46 bit/736），`priv` 直连 `itlb_req_priv`、`priv_eff` 直连 `dtlb_req_priv`，`mm` 消费者是 LSU；写→退休点落库、下一拍生效 | 手册各 CSR 语义（pmpaddr 见 §6.4.2.2 PDF p87）；`mas_memory.md` §3.0/§1.3 同口径 | MMU/PMP 配置（BLK-05） |
| `D-MAS-BE-20` | COP 「发送即退休」下的回写安全：事务号 `txn_id[2:0]` 路由 + `COP_TXN`/`COP_OSTD`/`COP_PWB` 三层信用 + ptag 挂账 | 手册 §12.2.3 要求回写必达且快速退休，ptag 会被复用 | COP 流控与回写（BLK-04） |
| `D-MAS-BE-21` | 顶层 pad 按表 11.5 逐行核对：`awsnoop[2:0]`、`arsnoop[3:0]`、`csysack` 输出（复位 1）、`csysreq` 输入、`cactive` 恒 1 | R3S1 表 11.5（PDF p129–p133） | BUSIF pad（BLK-07） |
| `D-MAS-BE-23` | **16 bit 浮点有两种解释**：`fpu_efmt()` = 指令 `fmt` + `i_fmt_bf16`（FXCR bit31）。`i_fmt_bf16=1` 时 16 bit 按 **bfloat16（7/8，bias 127）** 解释——规范 qNaN `0x7FC0`、装箱仍高 48 位全 1、`fpu_unbox_efmt()` 用 bf16 规范 qNaN 替换装箱违规操作数；`=0` 时按 Zfh 的 half（10/5）。bf16 不是「half 换个 canonical NaN」，字段宽度/分类/转换全部不同，故按第 4 套 DW 实例实现（不复用 S/H 通路，避免二次舍入） | 厂商用例 `ct_fpu_smoke.s:6/1700` 的 BP16 开关与 5 条判别向量（见 A-145） | FPU 结构（4 套实例）、core 的解箱读口、ISS 的 fpFmt（新增 `fmtBF`）与 FXCR 模型。验收：`verification/tb/unit/tb_openpif_fpu` T36–T48（含 `-DOPENPIF_TB_FPU_NEG_ZFHNAN`/`_NEG_BF16` 两条负向自检）、`verification/testcases/directed/m2_bf16`（RTL↔ISS lockstep）、`utils/regress.sh` 全量、official `ISA_FP` 的 `BP16_INST*` |
| `D-MAS-BE-22` | **C-8 作废记录**：曾试行的「矢量单拍、`uop_src3` 128 bit、bundle 512 bit」已按 Main 最终裁决撤销，回到 D-MAS-BE-12 的 **448 bit + 两拍**；本文件不再出现 512 bit bundle 或 128 bit `uop_src3` | Main 2026-11-12 裁决（与 `mas_frontend.md` §5.1/§7.4 一致） | 防止再次漂移；`iface_check` 以 448/两拍为准 |

### 11.4 与其它 MAS 的接口边界

| 对端文档 | 边界信号 | 本文侧定义 |
|---|---|---|
| 前端 MAS（IFU/IDU block） | uop bundle（**448 bit**，唯一契约见 frontend §7.4）、`done_bcast_vld/ptag`、重定向、RAS | §0.3、§2.7 |
| 存储 MAS（LSU/MMU/L1 block） | `FLW/FSW/FLH/FSH` 数据通路（LSU 执行）、矢量 load/store（p8/p9）、`l1d_ciu_snoop_*`、`csr_mmu_*`、LR/SC 监视器 | §3.6、§4.6、§6.6、§8.8（D-MAS-BE-16/17/19） |
| `iss_contract.md` | trace 字段、事件编号、CSR 语义对齐 | §8.6、§11.1 |

**变更纪律**：本文与 `architecture.md` 冲突时以 `architecture.md` 为准；跨文档信号名冲突时以本文 §0.3 契约为准并同步对方文档版本号。`mas_frontend.md` §13.1 的 C-1（uop 打包）、C-2（PRF 归属/操作数随 uop）、C-3（10 端口）已按主会话裁决同步到本文 §0.3/§2.3/§2.7/§3.6/§4.6。

---

## 12 4 发射后端集成（as-built，P2-4g，2026-11-16）

> 实现细节、逐条约束与实测见 **`spec/design/missue_4wide.md`**；本节只给后端 MAS 口径的
> 变更结论（结构、仲裁、写回、trap、退休），供 `openpif_iu`/LSU/CSR 的对端引用。

### 12.1 槽位

- `ISSUE_LANES = 4`：**lane0 = 完整 EX→MEM→WB 主流水**（整型/乘除/访存/CSR/浮点/向量/
  协处理器/厂商扩展全部在此执行）；**lane1..3 = 旁路 ALU 槽**（每槽一份 `openpif_iu`，
  单周期算 + 结果寄存器），只收「简单 ALU 类」= 非访存 / 非 MD / 非控制流 / 非 FP·VEC·COP·XT。
- 槽位不互相提升：进哪个槽由发射那一拍决定（旧双槽的「EX1 停车 → 提进 EX0」已删除，
  它会二次执行同一指令并破坏「EX0 恒最老」）。
- `mem_busy` / `ex_hold` 仍只属于 lane0：旁路槽没有 MEM 级、无访存、无多拍等待，
  其「忙」由 `sx_vld_q|sx_done_q` 表示；旁路槽的发射**不要求 EX0 腾空**
  （EX0 停在 load 上时旁路槽照常发射，写回顺序由 §12.3 的门保证）。

### 12.2 发射仲裁（与 IQ 契约的对接）

- 两个队列：`iq_alu0`（非访存，深 `IQ_DEPTH=32`）、`iq_lsu`（load/store）。`OOO=0`：
  队列内严格 `seq` 序，就绪是**发射拍实时**查 `ptag_pend`。
- 队头按 `seq` 比年龄（`o_oldest_seq`，与 ready 无关）：老项在等源时整拍不发射。
- 每拍从 `iq_alu0` 取 `i_pop_n` ∈ 0..3（候选窗口 3 条）、从 `iq_lsu` 取 0..1；
  `pop_n` MUST 等于「EX0 收的条数 + 进旁路槽的条数」（出队必须有着落）。
- 类别约束：**控制流类只进 EX0 且独占该拍**；访存只进 EX0，每拍 ≤1 条（单 D 口），
  并保持严格程序序（旁路槽不得越过 `lsu` 队头）；旁路槽组内无 RAW（无转发）。

### 12.3 写回与 `may_trap`

- ROB 完成源扩到 6 个：WB 主写回 / 重定向自身 / MemPair 副目的 / 旁路槽 EX1..EX3。
- 架构写口：主流水 WB 一口 + 旁路槽**单口年龄仲裁**一口；写口顺序按年龄**逆序**
  （先年轻后老），保证同 `rd` 时老值留下。
- 旁路槽写回门 = 「最老的 done 槽」∧ 无更老项在 EX0/MEM/WB（按 `seq`）∧
  `!older_may_trap` ∧ 本拍无冲刷。`may_trap` 掩码 4 槽口径下**旁路槽恒 0**
  （结构保证只收简单 ALU），因此年轻项可以提前落地，门只压在更老项上。
- `openpif_prf` 的 `NWR = ISSUE_LANES = 4`（4 写口 + `(rob_idx,seq)` 门控 + 同 ptag 按
  `seq` 年龄仲裁）是能力储备：当前接线里旁路槽直接写架构堆 `rf_q` 并清 `ptag_pend`，
  不占 PRF 写口（见 `missue_4wide.md` §10 取舍 2）。

### 12.4 trap 源

- 例外只可能来自 EX0/MEM（旁路槽 `may_trap=0`），提交仍走既有精确路径
  （`ex_take_trap` / `mem_exc_take` + `drain_ok`），`mepc/mtval/mcause` 取**该条**。
- 「最老 PC」判据（中断 `mepc`、调试 `dpc`）把旁路槽纳入：取槽内最老项的 `pc`。
- 冲刷按 `iq_flush_seq` **逐槽判**（保留 `seq <= 界`）：例外/调试入口的界是
  `ex_rob_q-1`，紧挨陷阱的那条可能正停在槽里，无条件清空会丢掉它的 ROB 完成事件。

### 12.5 退休

- `RETIRE_W=4`（窗宽）/ `RETIRE_MAX=3`（每拍实退上限，`o_retire_num` 仍 2 bit）；
- 组端口 `o_retire_num / o_retire_grp_*` **恒由 ROB 驱动**（不再受 `MULTI_ISSUE_EN` 门控）；
- 8 个单 bit 退休口保持原语义 = 主流水 WB 级那一条（`iss_contract.md` §4 契约不变）。

### 12.6 参数

`ISSUE_W` / `MULTI_ISSUE_EN` 是迁移期的「结构在、行为退化」开关，P2-4g 后**已无功能作用**
（保留仅为不打断按名传参的例化）。改宽度请改 pkg 的 `ISSUE_LANES` / `RETIRE_W` / `IQ_DEPTH`。

## 13 写回身份与年龄契约（P2-3 组语义；与 §12 as-built 并列，勿删）（P2-3 组语义，2026-11-16 新增）

> 依据：`plan/ongoing/p2_3_grp_semantics.md` C5–C8；实现见 `rtl/core/openpif_core.sv` PRF 写口与 `rtl/core/openpif_prf.sv`。

### 13.1 双键身份门控（C7）

PRF 写端口每次写携带 `(wb_ptag, wb_rob_idx, wb_seq)` 三元组。写生效的充要条件：

```
wr_accept = wr_vld && (wb_seq == ent_q[wb_rob_idx].uop.seq) && (wb_rob_idx < rob_alloc_ptr)
```

- `seq` 在分配时生成（`o_alloc_seq`），与 `rob_idx` 一起构成**物理写身份**；
- 身份不符的写 MUST 被丢弃，且 MUST NOT 污染目标 ptag（避免同 ptag 被复用后的迟到写）；
- 例外：`ptag==0`（x0）不写。

### 13.2 同 ptag 多写年龄仲裁（C6）

同拍多端口命中同一 ptag 时，按 `seq` **年龄**选择最年轻者落地：

```
winner = argmax_seq{ wr_vld[i] && ptag[i]==t }
```

- 与端口号顺序**无关**（`[FAIL] T4.4` 即按端口序的错序形态）；
- 旁路（forwarding）同理：消费者读到的必须是「比它老的最年轻写者」的值。

### 13.3 自由表守恒断言（`ASSERT-FREEPG`）

```
free_entries + allocated_in_rob + committed_ptag_mirror == PTAG_POOL_N  每拍恒成立
```

违反即打印 `[ASSERT-FREEPG]`（`ifndef SYNTHESIS`）。

### 13.4 写口数量（C5）

4 lane 分配下需 ≥4 数据写口，或显式串行化（同拍多写按 12.2 仲裁后串行落地）。串行化 MUST 保持每拍至少 1 项推进，不得整拍空转。
