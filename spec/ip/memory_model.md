---
title: 内存模型规格（R3S1 第 6 章）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, memory, mmu, tlb, pmp, epmp, sv39, sv48, m3]
related_docs:
  - scope.md
  - 变更记录.md
  - ip_list.md
  - ../design/assumptions.md
  - ../design/iss_matrix_mem.md
section_meta: []
---

# 内存模型规格（R3S1 第 6 章）

来源：R3S1 用户手册机器转写（Rev.11 / 2025-11-05 / 442 页；）。
页码一律为 **PDF 页序**，括号内 `printed MM` 为印刷页（印刷页 = PDF 页 − 27）。
条文出处写作 `R3S1 §x.y（PDF pNN / printed MM）`。

范围：第 6 章（PDF p76–p87 / printed 49–60）全部内容，外加第 2 章的 MMU/PMP 概述（PDF p39 / printed 12）、
第 1 章的特性表（PDF p30 / printed 3）、`mseccfg`（PDF p375–p376 / printed 348–349）与 `sfence.vma` 在多核同步中的用法（PDF p421 / printed 394）。
四个顶级章节按 doc-format-guard §6.1 的「合并为少量内容章节」替代方案组织（与 `spec/ip/sram_list.md` 同处理）。

| 我需要… | 章节 |
|---|---|
| 查某种地址该按什么属性访问（SO/C、sysmap 8 段、配置参考、段边界矛盾） | §1.1–§1.4 |
| 查宽松一致性模型、SYNC 指令、`sfence.vma`/TLB 广播 | §2.1–§2.3 |
| 查 SV39/SV48、PA40/PA48、TLB、PTE/NAPOT/PBMT/XWR、转换流程、SATP、MMU 校验 | §3.1–§3.7 |
| 查 PMP/pmpcfg/pmpaddr/Smepmp 规则与物理地址访问顺序 | §4.1–§4.6 |
| 查由条文导出的验证要点 | §4.7 |
| 查手册未定义、需立假设的点 | §4.8 §4.9 |

## 1 地址属性与内存类型

### 1.1 两种内存类型（`SO`/`C`）

OPENPIFV3 支持两种内存类型，由 `SO` 位区分（`R3S1 §6.1.1`，PDF p76 / printed 49）：

- **Memory**：`SO = 0`，必须配置成 WeakOrder（SO 位为 0），特点是支持投机执行和乱序执行；按是否可高缓（`C`）再分为可高缓内存与不可高缓内存。
- **Device/外设**：`SO = 1`。

表 6.1（`R3S1 表 6.1`，PDF p76 / printed 49）：

| 内存类型 | `SO` | `C` |
|---|---|---|
| 可高缓内存（Cacheable memory） | 0 | 1 |
| 不可高缓内存（Non-cacheable memory） | 0 | 0 |
| 外设（Device） | 1 | 0 |

- **`SO` 区域不能存放指令和页表**（`R3S1 §6.1.1`，PDF p76 / printed 49，原文「注意」框）。这是硬约束：取指访问与页表遍历 MUST NOT 落在 `SO = 1` 区域。
- `SO = 1, C = 1` 的组合表 6.1 未列，语义未定义 → §4.8 M-U3。

### 1.2 SYSMAP 8 段与 `FLG` 编码

地址属性由 `sysmap.h`（OPENPIFV3 扩展的配置文件，对用户开放）决定（`R3S1 §6.1.1`，PDF p76 / printed 49）：

- 8 个地址空间，第 i（i = 0~7）段上限（不含）由 `SYSMAP_BASE_ADDRi` 定义，下限（含）由 `SYSMAP_BASE_ADDR(i-1)` 定义，即 `SYSMAP_BASE_ADDR(i-1) <= addr_i < SYSMAP_BASE_ADDRi`；第 0 段下限为 `0x0`。
- 不在 8 段内的地址，属性默认为 **Device（`SO = 1`）**。
- 每段上下边界 4KB 对齐，因此宏 `SYSMAP_BASE_ADDRi` 存的是**地址高 28 位**（即 `addr[39:12]`）。
- 第 i 段属性由 `SYSMAP_FLAGi`（2 bit）定义，位排布见 `R3S1 图 6.1`（PDF p77 / printed 50，图为位图，OCR 仅恢复 4 个文本图元）。

`FLG` 2 bit 的取值与表 6.1 的对应关系（由 §1.3 各段 `flg` 与表 6.1 交叉推得）：

| `FLG` | `SO` | `C` | 类型 |
|---|---|---|---|
| `2'b00` | 0 | 0 | 不可高缓内存 |
| `2'b01` | 0 | 1 | 可高缓内存 |
| `2'b10` | 1 | 0 | 外设（Device） |
| `2'b11` | — | — | 未定义 |

- 即 `FLG[1] = SO`、`FLG[0] = C`；该位序由 `2'b01` 对应段 0（SRAM，手册明确「配置成 cacheable 属性」）与 `2'b10` 对应段 1/2（print、APB，明确 strong order）唯一确定（`R3S1 §6.1.3`，PDF p77–p78 / printed 50–51）[INFERENCE：手册未逐位写出 `FLG` 位定义]。
- `2'b11` 在表 6.1 中无对应行，语义未定义 → §4.8 M-U3。
- `SYSMAP_BASE_ADDRi` 只有 28 bit：**PA48 配置下物理地址 `[47:40]` 如何决定属性，手册未写** → §4.8 M-U2。

### 1.3 SYSMAP 配置参考（§6.1.3）

手册给出 8 段的参考配置（`R3S1 §6.1.3`，PDF p77–p79 / printed 50–52）：段 0 = SRAM（cacheable）；段 1 = 特殊函数写地址（如 print），配 strong order 保证操作一定从 core 发出到总线；段 2 = 主要对应 APB 接口，配 strong order；段 3~7 手册**未说明用途**。下表的「手册区间」逐字取自正文，
「宏推导边界」= `SYSMAP_BASE_ADDRi << 12`：

| 段 | 手册区间（40 位 PA） | 边界宏 | 宏推导边界 | `FLG` | 类型 | 一致性 | 页 |
|---|---|---|---|---|---|---|---|
| 0 | `0x0 <= addr0 < 0x0100_0000` | `28'h1000` | `0x0100_0000` | `2'b01` | 可高缓内存（SRAM） | 一致 | 77 |
| 1 | `0x0100_0000 <= addr1 < 0x0200_0000` | `28'h2000` | `0x0200_0000` | `2'b10` | 外设（print 等特殊函数写地址） | 一致 | 77 |
| 2 | `0x0200_0000 <= addr2 < 0x8000_0000` | `28'h8_0000` | `0x8000_0000` | `2'b10` | 外设（APB 接口） | 一致 | 78 |
| 3 | `0x8000_0000 <= addr3 < 0xb000_0000` | `28'hb_0000` | `0xB000_0000` | `2'b01` | 可高缓内存 | 一致 | 78 |
| 4 | `0xb000_0000 <= addr4 < 0x00ff_f000` | `28'hf_ffff` | `0xFFFF_F000` | `2'b10` | 外设 | **矛盾** | 78 |
| 5 | `0x00ff_f000 <= addr5 < 0x40_0000_0000` | `28'h400_0000` | `0x4000_0000_0000`（46 bit） | `2'b01` | 可高缓内存 | **矛盾** | 78–79 |
| 6 | `0x40_0000_0000 <= addr6 < 0x50_0000_0000` | `28'h500_0000` | `0x50_0000_0000` | `2'b10` | 外设 | 一致 | 78 |
| 7 | `0x50_0000_0000 <= addr7 < 0xff_fff000` | `28'hfff_ffff` | `0xFFF_FFFF_F000`（44 bit） | `2'b01` | 可高缓内存 | **矛盾** | 79 |

### 1.4 段边界矛盾与处置

手册 §6.1.3 的正文区间与宏值在段 4/5/7 三处互相矛盾（另见 `spec/design/iss_matrix_mem.md` §1.1）：

1. **段 4**：正文上界 `0x00ff_f000`（约 16 MB）低于下界 `0xb000_0000`，区间反转；宏 `28'hf_ffff` 左移 12 位得 `0xFFFF_F000`（约 4 GB），与正文相差 256 倍。
2. **段 5**：正文上界 `0x40_0000_0000`（256 GB），而宏 `28'h400_0000` 左移 12 位得 `0x4000_0000_0000`（64 TB），**超出 40 位物理地址空间**；且正文下界 `0x00ff_f000` 取自段 4 的错误上界。
3. **段 7**：正文上界 `0xff_fff000`（约 4 GB）低于下界 `0x50_0000_0000`（320 GB），区间反转；宏 `28'hfff_ffff` 左移 12 位得 `0xFFF_FFFF_F000`，44 位，同样超出 40 位。

处置：

- 段 0/1/2/3/6 正文与宏**互相一致**，按该值建模。
- 段 4/5/7 **以宏为可计算来源**（正文数值不可自洽），并把「段 7 上界」截到 40 位空间顶端 `0x100_0000_0000`；该取法本身是设计选择 → §4.9 建议假设。
- 段 2 覆盖 APB 接口，其**窗口尺寸**与 APB 基址/CLINT/PLIC 的关系不属本章，按 `spec/design/assumptions.md#A-19`（APB 窗口取 2^27 = 128 MB，CLINT/PLIC 按寄存器偏移建模）与 `spec/ip/ip_list.md` 的 **U-01**（「占据 64KB/64MB」与「低 27 位映射」矛盾）执行；本文件不再重复该判断。
- 段 4/5/7 的数值冲突本身登记为 §4.8 **M-U1**，不并入 A-19。

## 2 一致性模型与同步指令

### 2.1 宽松内存一致性模型（§6.1.2）

OPENPIFV3 采用宽松内存一致性模型（Weak Memory Ordering），定义三条（`R3S1 §6.1.2`，PDF p77 / printed 50）：

- 各 CORE 保证**相同地址**访问的顺序性，包括读后读、写后写、读后写、写后读；
- 各 CORE **放松不同地址**访问的顺序性，包括读后读、写后写、读后写、写后读；
- 保证 **other-multi-copy 原子性**：当一个核能获得另一个核的写数据时，保证其他核此时也能获得该写数据；而一个核能获得自己核的写数据时，不要求其他核此时也能获得。

- 该模型下多核实际读写顺序可能与程序顺序不一致，因此 OPENPIFV3 扩展 `SYNC` 指令供软件强制规定访问顺序；手册未声明与 RVWMO 的等价性，也未给出 `fence` 的强度语义——`fence` 的权威定义在第 17 章指令术语与 RISC-V 规范，本章只覆盖 `SYNC`（同上）。

#### 2.1.1 跨核 RMW（AMO）的原子性口径与残留风险（A-218，as-built 2026-11-13）

**已保证（@spec-invariant）**：`N` 个 `MSMPR.SMPEN=1` 的 hart 对同一 cacheable+shareable
地址各执行 `M` 次 `amoadd.{w,d} x, inc` ⇒ 终值 `= N*M*inc`，且各 hart 观察到的旧值
多重集**恰为** `{0, 1, …, N*M-1}`。实现：簇级 AMO 全局令牌（同一时刻只有一个 hart 处于
「读 → 改 → 写广播完成」区间），见 `spec/design/mas_cluster.md §4.7`；用例
`verification/testcases/directed/m4_amo_coh`（4 hart × 100 次，判据含旧值总和 = 79800、旧值平方和 = 21253400）。

**残留风险（有意不覆盖，`spec/design/assumptions.md` A-218）**：

| 场景 | 现象 | 原因 |
|---|---|---|
| AMO 与**同址普通 store** 并发 | 可非线性化：普通 store 落在 AMO 的读/写相位之间时，其结果被 AMO 的新值覆盖而 AMO 未观察到它 | 一致性口径是「L2 为唯一一致性点 + 写穿 + 失效」，**没有行所有权状态**（MESI/目录锁）；AMO 的独占只作用于别的 AMO。彻底解决需 C2-3 的 MESI 形态 |
| NC / Device 段的 AMO | 令牌会串行化两笔 NC AMO，但**不等到写落地**就释放（NC 写经旁路队列异步出总线，无 `T_WB` 事件）⇒ 读-改-写之间仍可能被插入 | 手册未要求 I/O 区 AMO 原子（`R3S1 §6.5` 只讨论物理访问顺序） |
| `SMPEN` 混用 | 同一共享内存域内既有 `SMPEN=1` 又有 `SMPEN=0` ⇒ 后者不参与令牌也不收监听，AMO 与其并发即丢失更新 | R3S1 p157 的语义前提是「一致性域内 SMPEN 一致」；软件约束，硬件不检测 |

上述三条不改变第 1 条（AMO vs AMO）的判据；`m4_amo_coh` 覆盖第 1 条，其余三条**无**
用例覆盖。

### 2.2 `SYNC` 指令（表 6.2）

`SYNC` 的语义（`R3S1 §6.1.2`，PDF p77 / printed 50）：

- 限定**所有指令**的执行顺序：`SYNC` 之前的所有指令 MUST 在 `SYNC` 执行之前完成。
- 可额外同步**指令内存**：在 `SYNC` 前序指令完成时清空流水线，重新取指。

表 6.2（`R3S1 表 6.2`，PDF p77 / printed 50）：

| 助记符 | 指令描述 | 作用域 |
|---|---|---|
| `SYNC.IS` | Synchronize data and instruction memory | Shareable |
| `SYNC.I` | Synchronize data and instruction memory | Non-shareable |
| `SYNC.S` | Synchronize data memory | Shareable |
| `SYNC` | Synchronize data memory | Non-shareable |

- 「同步数据 + 指令内存」（`.IS`/`.I`）才带清流水线重新取指的动作；只同步数据（`.S`/无后缀）不重新取指（同上）。表 6.2 第 4 行助记符在手册中写作 `SYNC`（无后缀），可理解为默认（Non-shareable、数据）形式；汇编器是否另有 `SYNC.SS` 形式手册未给 → §4.8 M-U13。

### 2.3 TLB 同步与广播

- 复位后硬件自动无效化全部 uTLB/jTLB 表项，软件无需初始化（`R3S1 §6.2.2`，PDF p79 / printed 52）。
- `sfence.vma rs1, rs2`：`rs1` 为虚拟地址、`rs2` 为 ASID，用于虚拟内存的无效与同步（`R3S1 §20.2.3`，PDF p421 / printed 394；指令术语 `R3S1 §17.1.39`，PDF p200 / printed 173）。
- 多核广播：`MHINT.TLB_BROAD_DIS = 0` 时 `sfence.vma` 广播到其他核；`= 1` 时不广播；**单核配置下该位不存在**（`R3S1 §19.4.1.6`，PDF p402–p403 / printed 375–376）。
- `mstatus.TVM = 1` 时，S 模式读写 `satp` 或执行 `sfence` 产生非法指令异常（`R3S1 §19.1.2.1`，PDF p367–p368 / printed 340–341）。
- `Svinval` 细粒度无效指令（`sinval.vma` 等）不在第 6 章出现，是否实现见 §4.8 M-U16。

## 3 分页、TLB 与 SATP

### 3.1 概述与配置

- MMU 兼容 RISC-V **SV39/SV48**，把 39/48 位虚拟地址转换为 **40/48 位**物理地址；在 SV39/SV48 的硬件回填标准上扩展了软件回填方式与地址属性（`R3S1 §2.2.6`，PDF p39 / printed 12；`R3S1 §6.2.1`，PDF p79 / printed 52）。
- 特性表：MMU 支持 SV39 或 SV48，**配置为 SV48 时可同时支持 SV39**；总线地址位宽 PA40/PA48 可配（`R3S1 表 1.1`，PDF p30 / printed 3）。
- `SXLEN` 固定 64 位，MMU 按 64 位虚拟地址做 SV39/SV48 转换（`R3S1 §6.2.1`，PDF p79 / printed 52）。
- **UXL = 32 时**：MMU 按 32 位虚拟地址转换；**虚拟地址高 32 位出现非 0 值 → 产生 page fault**（同上）。注意这与 RISC-V 规范的「高位置符号扩展、否则 page fault」措辞不同：手册只要求高 32 位为 0，未提符号扩展。
- 物理地址位宽与总线端口的对应（`R3S1 §11`，PDF p130 / printed 103）：PA40 + AXI 或 SV39 → `[39:0]`；PA40 + ACE + SV48 → `[43:0]`；PA48 → `[47:0]`；三种宽度不会同时存在。

### 3.2 TLB 组织（§6.2.2）

| 结构 | 组织 | 页大小 | 命中延迟 | 出处 |
|---|---|---|---|---|
| I-uTLB | 16 表项，全相联 | 4K/2M/1G 混合 | 取指当拍得到 PA 与权限 | `R3S1 §6.2.2`，PDF p79 / printed 52 |
| D-uTLB | 16 表项，全相联 | 4K/2M/1G 混合 | load/store 当拍得到 PA 与权限 | 同上 |
| jTLB | 指令与数据共用，4 路组相联 | 4K/2M/1G 混合 | uTLB 缺失、jTLB 命中时**最快 3 个 cycle** | 同上 |

- 复位后硬件无效化全部 uTLB 与 jTLB（同上）。
- jTLB 的**表项数**手册未给 → §4.8 M-U11（与 `spec/ip/sram_list.md` U-04 同源）。

### 3.3 页表项结构（`R3S1 图 6.3`，PDF p80 / printed 53）

手册只给出 **PA48** 的 PTE 结构（图为位图，OCR 仅部分恢复位号）。字段（按图中顺序）：
`N`（NAPOT 扩展表项）、`PBMT`（Page-Based Memory Types，需 `menvcfg.PBMTE`）、`Reserved`、`PPN[3:0]`（物理页号）、
`RSW`（保留给 S 模式软件，硬件不处理）、`D`（脏位/可写）、`A`（访问位）、`G`（全局）、`U`（User 态专用）、`X`/`W`/`R`（可执行/可写/可读）、`V`（有效）。

- 标准布局为 `N[63]`、`PBMT[62:61]`、`Reserved[60:54]`、`PPN[3][53:46]`、`PPN[2][45:37]`、`PPN[1][36:28]`、`PPN[0][27:19]`、`RSW[18:8]`、`D[7]`、`A[6]`、`G[5]`、`U[4]`、`X[3]`、`W[2]`、`R[1]`、`V[0]` [INFERENCE：图 6.3 的位号 OCR 残缺，按字段宽度与 RISC-V 特权规范的对应位置推定，需回查原 PDF p80]。
- **PA40 配置下的 PTE 布局手册未给**（图 6.3 标题明确为 PA48）→ §4.8 M-U4，与 `spec/design/assumptions.md#A-23`（DCP/地址宽度随 PA40/PA48 参数化）联动。
- 页表遍历地址 = `{satp.ppn, vpn[max], 3'b0}`，即 PTE 8 字节对齐（`R3S1 §6.2.3`，PDF p82 / printed 55）。

### 3.4 NAPOT / PBMT / XWR

**NAPOT（`N` 位）**（`R3S1 表 6.3`，PDF p80–p81 / printed 53–54）：

| i | `pte.ppn[i]` | 含义 | `pte.napot` bits |
|---|---|---|---|
| 0 | `x xxxx 1000` | 64 KiB 连续区 | 4 |
| 0 | 其他组合 | 保留 | — |
| >= 1 | `x xxxx xxxx` | 保留 | — |

- 标准只定义 64 KiB 一种；`N = 1` 而 PPN 取值不合法时**视为 page fault、表项无效**（同上）。
- 手册未给 `N` 的使能位（对比 PBMT 明确要求 `menvcfg.PBMTE`）→ §4.8 M-U5。

**PBMT**（`R3S1 表 6.4`，PDF p81 / printed 54；需 `menvcfg.PBMTE = 1`）：

| Mode | Value | 请求的内存属性 |
|---|---|---|
| PMA | 0 | None（沿用物理地址 PMA，即 sysmap 属性） |
| NC | 1 | 不可缓存、幂等、弱排序（RVWMO/RVTSO），主存 |
| IO | 2 | 不可缓存、非幂等、强排序（I/O 顺序），外设 |
| — | 3 | 保留 |

- 覆盖规则：SVPBMT 未涉及的 PMA 属性以物理地址 PMA 为准，被强制覆盖的属性以 PBMT 为准（同上）。
- `PBMTE = 0` 时 PTE 的 `PBMT` 非 0 如何处理（忽略还是 page fault）手册未写 → §4.8 M-U14。

**XWR 组合**（`R3S1 表 6.5`，PDF p82 / printed 55）：

| X | W | R | 含义 |
|---|---|---|---|
| 0 | 0 | 0 | 非叶子页表 |
| 0 | 0 | 1 | 可读页 |
| 0 | 1 | 0 | 保留配置 → page fault |
| 0 | 1 | 1 | 可读、可写页 |
| 1 | 0 | 0 | 可取指页 |
| 1 | 0 | 1 | 可读、可取指页 |
| 1 | 1 | 0 | 保留配置 → page fault |
| 1 | 1 | 1 | 可读、可写、可取指页 |

### 3.5 地址转换流程与权限检查（§6.2.3）

- Sv48 硬件配置最多**四级**页表索引，Sv39 最多**三级**（`R3S1 §6.2.3`，PDF p79 / printed 52）。
- VPN 按 9 bit 切分：SV39 3 段、SV48 4 段；最高为 `VPN[max]`、最低为 `VPN[min]`（`R3S1 §6.2.3`，PDF p82 / printed 55）。
- TLB 命中直接得到 PA 与属性；uTLB 失配查 jTLB；jTLB 失配启动 **Hardware Page Table Walk**（PDF p80 / printed 53）。

逐级流程（`R3S1 §6.2.3`，PDF p82 / printed 55）：

1. 一级页表地址 `{satp.ppn, vpn[max], 3'b0}`；先检查该地址的 **PMP 读权限**，不可读 → 对应 access fault；否则访问 DCache/内存取 64-bit PTE。
2. PTE 的 `V` 有效时，按表 6.5 判断是否叶子；是叶子 → 第 3 步；不是 → 用 `pte.ppn` 代替 `satp.ppn`、换下一级 `vpn`、拼 `3'b0` 回到第 1 步。
3. 找到叶子后，结合 **PMP 的 `X/W/R/L` 与 PTE 的 `X/W/R` 取两者最小权限**做检查，并把 PTE 内容回填 jTLB。
4. 任何一步 PMP 检查权限违反 → 按访问类型产生对应 access error 异常。
5. 叶子但访问类型违反 `A/D/X/W/R/U` 设置 → 对应 page fault；访问 DCache/内存得到 access error 响应 → access fault。
6. 叶子但访问次数**少于 3 次** → 大页；检查大页 PPN 是否按页表尺寸对齐，未对齐 → page fault。
7. 用 `VPN[min]` 访问结束仍未得叶子 → 对应 page fault。

- 第 6 步的「少于 3 次」是按 SV39 三级表述的；SV48 四级下大页判据应为「少于 4 次」，手册未改写 → §4.8 M-U7。
- 页表遍历本身**受 PMP 约束**（第 1 步），这是 PMP 与分页交互的硬要求。
- 手册只写「检查该地址的 PMP 读权限」，**未规定该隐式访问使用的特权级**；RISC-V 特权规范 §3.7.2 明文「The effective privilege mode for implicit page-table accesses is S」，实现据此按 **S 特权**判定（与发起请求的 U/S 无关；`spec/design/mas_memory.md` §9 M-M-14 同口径，RTL `MM_PMP_CHK`/`MM_PMP_WR` 与 ISS `MMU.walk`/`updateAD` 一致取 S）。
- PTE 更新 `A`/`D` 位的方式（硬件置位还是触发 page fault 由软件置位）手册未写 → 与 §4.8 相关，见 M-U17。
- **非叶表项上的 `A/D/U/N/PBMT`**：手册第 2 步只说「V 有效 → 按表 6.5 判叶子，不是叶子就用 `pte.ppn` 续走」，**未**把它们列为保留位。RISC-V 特权规范 §4.3.2 对这几位在非叶表项上的表述是「保留给将来使用、**软件** MUST 清零」，并未要求硬件报错；本仓 ISS 与真实硅片都忽略，实现按「忽略」落地（`spec/design/mas_memory.md` §3.4 M-M-16；缺陷 D-MMU-NLAD —— 曾误判导致 official `smoke_bus` 的 S 态首条取指报 `mcause=12`，回归钉 `verification/testcases/directed/m3_smode_fetch`）。

### 3.6 `satp`（§6.2.4.1）

- 手册称「SATP 是 SV39 规范的 MMU 控制寄存器」（`R3S1 §6.2.4.1`，PDF p82 / printed 55；措辞疑为「S 模式」笔误，按上下文实现为 S 模式地址转换控制寄存器）。
- 字段（`R3S1 图 6.4`，PDF p83 / printed 56，位图 OCR 残缺）：`Mode[63:60]`、`ASID[59:44]`、`PPN[43:0]`；`ASID` 为当前程序 ASID，`PPN` 为第一级硬件回填使用的根 PPN。
- `Mode` 取值（`R3S1 表 6.6`，PDF p83 / printed 56）：

| Value | Name | 说明 |
|---|---|---|
| 0 | Bare | 不翻译、不保护 |
| 1–7 | — | 保留 |
| 8 | Sv39 | 39 位虚拟地址分页 |
| 9 | Sv48 | 48 位虚拟地址分页 |
| 10 | Sv57 | 为标准预留（未实现） |
| 11 | Sv64 | 为标准预留（未实现） |
| 12–15 | — | 保留 |

- 位号在图 6.4 中为 OCR 残缺内容，按 Mode 4 bit + ASID 16 bit + PPN 44 bit = 64 bit 推定 → §4.8 M-U6。
- `satp` 仅 S 模式可读写（M 模式经 `mstatus.TVM`/特权规则访问），S 模式在 `TVM = 1` 时访问产生非法指令异常（`R3S1 §19.1.2.1`，PDF p367–p368）；CSR 号 0x180（`R3S1 表 4.4`，PDF p65 / printed 38）。

### 3.7 MMU 奇偶校验（§6.3）

- MMU 支持**可配置**奇偶校验，可校验 jTLB 的 TAG 与 DATA：写入时编码、读取时校验；错误上报走 `MCER/SCER`，注入走 `MEICR`（`R3S1 §6.3`，PDF p83 / printed 56）。
- 检测到 **1 bit 错误**时：上报校验错误信息，无效化 jTLB 中出错的表项，并把本次请求当作 jTLB Miss 处理，发起硬件 Page Table Walk 并回填。
- 软件通过 `MCER/SCER` 查询错误信息（是否发生、位置）；1 bit 以上错误**无法检测或纠正**；另支持**软件注入错误**（`MEICR`）用于验证（同上）。

## 4 PMP、Smepmp 与验证

### 4.1 条目、粒度与基本约束（§6.4.1）

- PMP 对物理地址访问做 R/W/X 检查，判定当前模式下 CPU 是否有该地址的权限（`R3S1 §6.4.1`，PDF p84 / printed 57）。
- 可配置 **8/16/32/64** 个表项，用 0~63 编号索引；地址划分**最小粒度 4KB**；支持 **OFF / TOR / NAPOT**，**不支持 NA4**；支持 R/W/X；支持软件 Lock；可额外配置 **EPMP**（同上；`R3S1 §2.2.7`，PDF p39 / printed 12 同述）。
- 所有 PMP 控制寄存器**只能在机器模式访问**，其他模式访问产生非法指令异常（`R3S1 §6.4.2`，PDF p84 / printed 57）。
- NAPOT 最小粒度 4KB，NA4 不支持（`R3S1 §6.4.2.1` 表 6.8 后的说明，PDF p86 / printed 59）。

### 4.2 `pmpcfg`（§6.4.2.1）

- 每个表项 = 8 bit 设置寄存器（`pmpcfg`）+ 64 bit 地址寄存器（`pmpaddr`）（`R3S1 §6.4.2`，PDF p84）。
- RV64 下 `pmpcfg0` 装 entry0~7、`pmpcfg2` 装 entry8~15（`R3S1 图 6.5`，PDF p84）；CSR 号 `pmpcfg0=0x3A0`、`pmpcfg2=0x3A2`、…、`pmpcfg14=0x3AE`，共 8 个（`R3S1 表 4.3`，PDF p63 / printed 36）。即 64 表项时用奇数号不存在的偶数编号寄存器组。
- 表项位域（`R3S1 表 6.7`，PDF p85 / printed 58）：

| 位 | 名称 | 语义 |
|---|---|---|
| 0 | R | 1 = 匹配地址可读 |
| 1 | W | 1 = 匹配地址可写 |
| 2 | X | 1 = 匹配地址可执行 |
| 4:3 | A | `00` OFF（无效表项）；`01` TOR；`10` NA4（**不支持**）；`11` NAPOT（至少 4KB） |
| 7 | L | Lock：0 = M 模式访问都成功，S/U 按 R/W/X 判定；1 = 表项锁定不可修改，**所有模式都按 R/W/X 判定** |

- `L = 1` 时若为 TOR 模式，其**前一个表项的地址寄存器也无法被修改**（同上）。
- 位 6:5 表 6.7 未描述，读回值未知 → §4.8 M-U9。

### 4.3 TOR / NAPOT（表 6.8）

- TOR 命中条件：访问地址 A 命中表项 i ⟺ `pmpaddr(i-1) <= A < pmpaddr(i)`；0 号表项以 0 为下边界（`R3S1 §6.4.2.1`，PDF p85 / printed 58）。
- NAPOT 的保护区间由 `pmpaddr` 低位连续 1 的个数编码（`R3S1 表 6.8`，PDF p85–p86 / printed 58–59），支持 4 KB、8 KB、16 KB … 直到 256 TB（逐档 step 为 2 的幂）。手册表 6.8 把末档 `1_1111…1` 写作 **Reserved**，但按 priv spec 的 NAPOT 定义它是「size 超过实现位宽 ⇒ 覆盖整个物理地址空间」，见下表末行与 A-146。

| 保护区大小 | 支持情况 | 典型编码尾部（`pmpaddr[45:9]`） |
|---|---|---|
| 4 KB | 支持 | `…aaa0` |
| 8 KB | 支持 | `…aa01` |
| 16 KB | 支持 | `…a011` |
| 32 KB ~ 256 TB | 支持（逐档翻倍） | `…0111`、`…1111` 依次扩展 |
| 全 1（`1_1111…1`） | 支持：**覆盖整个物理地址空间**（base=0、size=2^PA_W；A-146。命中后设备段的通路策略见 A-150，两者正交） | `1111…1` |

- 表 6.8 以 `pmpaddr[45:9]` 表达编码；R2S1（Rev.10）同一表用 `pmpaddr[37:9]`（`R2S1 表 6.8`，PDF p65 / printed 45）——这正是修订 06「更新寄存器 pmpaddr 相关描述」的改动之一：位宽随 PA40→PA48 扩到 `[45:9]`。
- **全 1 档 = 全空间（A-146）**：priv spec 的 NAPOT 定义是 `size = 2^(k+3)`（`k` = 低位连续 1 的个数），全 1 时 size 超过实现位宽 ⇒ base=0、覆盖 `2^PA_W`。OpenSBI 的 `pmp_set(log2len=XLEN)` 正是写 `pmpaddr=-1` + `pmpcfg=0x1f`。若按 `Reserved/不匹配` 实现，S 态内核入口（`0x8020_0000`）首条取指会被 PMP 拒绝（`mcause=1/mtval=PC`）。实现见 `rtl/mmu/openpif_pmp.sv::f_hit` 与 `models/iss/internal/cpu/pmp.go::napotRange`，回归钉为定向用例 `verification/testcases/directed/m3_pmp_napot_full`（正例：S 态取指/远端 load/store 均放行；负例：同编码配 `0x18`/`0x19` 时取指/存储分别报 `mcause=1/7`；对照：非全 1 的 4 KB NAPOT 窗口外必须 fault）。本档只决定**匹配区间**，与命中后的数据通路策略正交——SO（Device）段的数据访问按「强序旁路、不 fault」处理，见 **A-150**（取指/PTW 仍拒），两者不要混读。

### 4.4 `pmpaddr`（§6.4.2.2）

- 实现 8/16/32/64 个地址寄存器 `pmpaddr0~7/15/31/63`（`R3S1 §6.4.2.2`，PDF p87 / printed 60）；CSR `pmpaddr0=0x3B0` … `pmpaddr63=0x3EF`（`R3S1 表 4.3`，PDF p63）。
- RISC-V 规定 `pmpaddr` 存放物理地址的 `[PA-1:2]`；OPENPIFV3 因粒度最低 4 KB，**bit[9:0] 不用于地址鉴权逻辑**（同上）。
- 图 6.7 显示地址字段为 `address[PA-1:12]`（WARL），复位 0（`R3S1 图 6.7`，PDF p87）。
- **不一致点**：正文说 `bit[9:0]` 不参与鉴权，而表 6.8 的 NAPOT 编码以 `pmpaddr[45:9]` 表达（bit9 参与）。两处相差一位 → §4.8 M-U8；实现按表 6.8（bit9 参与），`pmpaddr[8:0]` 忽略。
- 只配 8/16/32 表项时，越界 `pmpcfg/pmpaddr` 的访问行为手册未写 → §4.8 M-U10。

### 4.5 Smepmp（`mseccfg`，§19.1.4.2）

`mseccfg`（CSR 0x747，仅 M 模式可访问）扩展 PMP 权限规则，实现 M 模式与 S/U 模式之间的内存访问保护（MAP）与内存执行保护（MEP）（`R3S1 §19.1.4.2`，PDF p375 / printed 348；CSR 号见 `R3S1 表 4.3`，PDF p63）。

| 字段 | 语义 |
|---|---|
| `MML`（Machine Mode Lockdown） | 置 1 后锁定不可改，只能硬复位；PMP 表项按表 19.1 解释 |
| `MMWP`（Machine Mode Whitelist Policy） | 置 1 后锁定不可改；M 模式只允许按 PMP 表规则访问，不在规则内的访问一律拒绝 |
| `RLB`（Rule Locking Bypass） | 1 = `pmpcfg.L` 仍可被编辑（已锁表项可满足条件重配）；0 = 只要存在任一 `L=1` 表项，`RLB` 本身也被锁定 |

- 位号：`MML`/`MMWP`/`RLB` 三个字段在图 19.8 中为 OCR 残缺；按标准 MSECCFG 布局 `MML = bit0`、`MMWP = bit1`、`RLB = bit2` 建模 [INFERENCE]。
- `MML = 1` 时 PMP 表项规则（`R3S1 表 19.1`，PDF p375–p376 / printed 348–349）：

| L | R | W | X | M 模式结果 | S/U 模式结果 |
|---|---|---|---|---|---|
| 0 | 0 | 0 | 0 | 不可访问（access exception） | 不可访问 |
| 0 | 0 | 0 | 1 | access exception | 仅可执行 |
| 0 | 0 | 1 | 0 | 可读可写 | 只读 |
| 0 | 0 | 1 | 1 | 可读可写 | 可读可写 |
| 0 | 1 | 0 | 0 | access exception | 只读 |
| 0 | 1 | 0 | 1 | access exception | 可读可执行 |
| 0 | 1 | 1 | 0 | access exception | 可读可写 |
| 0 | 1 | 1 | 1 | access exception | 可读可写可执行 |
| 1 | 0 | 0 | 0 | 锁定不可访问（access exception） | access exception |
| 1 | 0 | 0 | 1 | 锁定仅可执行 | access exception |
| 1 | 0 | 1 | 0 | 锁定共享代码段：M 与 S/U 都只可执行 | 同左 |
| 1 | 0 | 1 | 1 | 锁定共享代码段：M 可读可执行 | 仅可执行 |
| 1 | 1 | 0 | 0 | 锁定只读 | access exception |
| 1 | 1 | 0 | 1 | 锁定可读可执行 | access exception |
| 1 | 1 | 1 | 0 | 锁定可读可写 | access exception |
| 1 | 1 | 1 | 1 | 锁定共享数据段：M 与 S/U 都只读 | 同左 |

- 带 `*` 的锁定表项在硬复位前不可删除/修改，除非 `mseccfg.RLB` 置位（同上）。
- 上表是 MANUAL 的唯一权威口径：**实现按表逐行**（RTL `f_smepmp_perm`、ISS
  `smepmpTable`、单测 `f_tab19` 三处逐行同源），MUST NOT 用逻辑公式替代。
- EPMP 是**可配置特性**（§4.1），未配置时 `mseccfg` 与表 19.1 规则不存在——实现 MUST 由配置参数决定其存在性（`R3S1 表 1.1`，PDF p32 / printed 5 列 `Machine mode (Smepmp)` 为可选）。

### 4.6 物理地址访问顺序（§6.5）

手册归纳两种场景（`R3S1 §6.5`，PDF p87 / printed 60）：

- **场景 1（不做 VA→PA 转换）**：CPU 访问 PA → 由 `sysmap.h` 得到地址属性 → PMP 检查 R/W/X → 执行访问。
- **场景 2（做 VA→PA 转换）**：CPU 访问 VA → MMU 翻译得到 PTE → 从 PTE 得到 PA、地址属性、R/W/X → PMP 检查（**最终权限取 PMP 与 PTE 的最小值**）→ 执行访问。

- 场景 1 的「先查 sysmap 再查 PMP」说明属性判定与权限判定是**两个独立步骤**，任一失败都不发起总线访问。

### 4.6.1 非对齐访问的拆分口径（A-99，as-built 2026-11-13）

`mxstatus.MM`（bit 15，复位 1；位号由图 19.28/18.27 双图交叉验证定案）为 1 时，**普通 load/store** 的非对齐访问由硬件拆成
若干笔自然对齐访问完成，不报 cause 4/6；`MM=0` 仍报 4/6。判定次序见
`../spec/exceptions.md` §2.7 的表。落地口径（RTL `openpif_lsu_m3` 的拆分子状态机 +
ISS `loadMemUnaligned`/`storeMemUnaligned` 两侧同序）：

| 项 | 口径 |
|---|---|
| 适用范围 | 所有 `load`/`store`（含 `flw/fsw/fld/fsd` 与 XTheadMemIdx 的索引访存）。**AMO/LR/SC 不放宽**：仍要求自然对齐，非对齐报 cause 6（LR 报 4） |
| 拆分粒度 | 贪心分解成 1/2/4/8 B 的**自然对齐**分片（例：`sd` 在 `%8=5` → 1+2+1+4 B）。每片都落在一个对齐的 8 B 容器内，因此**不跨 64 B cache 行**（L1D 的「一笔请求不跨行」义务仍成立） |
| 地址翻译 | 跨 4 KB 页界时翻译**两次**（起始页 + 末字节所在页），且**两页的权限/PMP/PMA 检查都在任何数据访问之前完成** → 异常时**没有任何部分写入**（单测 `tb_openpif_lsu_pma` T11/T12 断言） |
| 错误码 | 翻译失败按 TLB 给出的 cause 上报（页错误 13/15）；PMA 的 **SO（Device）段数据访问按 A-150 走「强序旁路（NC）」、不再报 access fault**（`mtval` 语义见下）；只有取指与 PTW 的 PTE 读仍按 SO 报 1/5/7 |
| store 的可见性 | 每片写后各做一次「单行 clean」（与普通 store 同口径，写穿到存储器），因此拆分 store 的落盘顺序与分片顺序一致 |
| 保留集（LR/SC） | 拆分 store 一律清空保留（保守实现：清空只可能让 SC 失败，架构允许） |
| 与 MMU 语义的关系 | 拆分用**物理地址**拼装分片，页内偏移取 VA 低 12 位；4 KB 页下 PA 与 VA 的页内偏移相同 |

### 4.7 验证要点（由本章条文直接导出）

| 编号 | 用例 | 依据 |
|---|---|---|
| M-V1 | 8 段 SYSMAP 边界：段内取边界-1/边界/边界+1 三点，核对 SO/C 属性 | §1.3 |
| M-V2 | 不在 8 段内的地址按 Device（SO=1）处理 | §1.2 |
| M-V3 | SO=1 区域取指 / 页表遍历 → 必须不成功（按手册「不能存放指令和页表」） | §1.1 |
| M-V4 | `SYNC.IS/I` 清流水线重新取指；`.S`/`SYNC` 只同步数据 | §2.2 |
| M-V5 | 同地址 4 种顺序（RR/WW/RW/WR）保序；不同地址允许乱序 | §2.1 |
| M-V6 | SV39 三级 / SV48 四级遍历；4K/2M/1G 叶子；大页未对齐 → page fault | §3.5 |
| M-V7 | PTE XWR 8 组合逐项（含 `010`/`110` 保留 → page fault） | §3.4 |
| M-V8 | 权限取 PMP 与 PTE 最小值 | §3.5 §4.6 |
| M-V9 | 页表遍历第一步的 PMP 读权限失败 → access fault | §3.5 |
| M-V10 | NAPOT `N=1` 且 PPN 非法 → page fault | §3.4 |
| M-V11 | PBMT 0/1/2/3 与 `menvcfg.PBMTE` 开关 | §3.4 |
| M-V12 | `mstatus.TVM=1` 时 S 模式 `satp` 读写与 `sfence` → 非法指令 | §2.3 §3.6 |
| M-V13 | PMP OFF/TOR/NAPOT 命中与 `L=1` 后 M 模式也被拦截 | §4.2 §4.3 |
| M-V14 | NAPOT 4KB~256TB 各档边界；NA4（A=`10`）行为 | §4.3 |
| M-V15 | `mseccfg.MML=1` 的 16 行规则逐行 | §4.5 |
| M-V16 | jTLB 1 bit 奇偶错 → 无效化 + 当 miss 重填；`MEICR` 注入 | §3.7 |
| M-V17 | UXL=32 且 VA[63:32] 非 0 → page fault | §3.1 |
| M-V18 | `MM=1` 的非对齐 `lh/lw/ld/sd/sw` 拆分正确（含跨 8 B 块、跨 4 KB 页、上下界不被越界改写）；`MM=0` 仍报 4/6 且无部分写入；AMO 非对齐仍报 6 | §4.6.1（A-99） |

### 4.8 UNKNOWN（手册未定义 / 自相矛盾）

| 编号 | 问题 | 现状 |
|---|---|---|
| M-U1 | SYSMAP 段 4/5/7 的正文区间与宏值互斥（区间反转、宏溢出 40 位） | 段 4/5/7 按宏左移 12 位建模；段 7 上界截到 40 位顶端；真实 SoC 配置为准 |
| M-U2 | `SYSMAP_BASE_ADDRi` 仅 28 bit，PA48 下 `PA[47:40]` 的属性归属未定义 | PA48 配置需确认；默认按 Device 处理 |
| M-U3 | `FLG = 2'b11` 与 `SO=1,C=1` 无表项 | 语义未定义；按 Device 处理 |
| M-U4 | PA40 配置下的 PTE 布局（图 6.3 只给 PA48） | 按 PA48 布局取低 40 位；见 A-23 |
| M-U5 | Svnapot 的使能位（PBMT 有 `menvcfg.PBMTE`，`N` 无对应位） | 视为无使能位：`N=1` 即生效 |
| M-U6 | `satp` 字段位号（图 6.4 OCR 残缺） | 按 4/16/44 位宽推定 [INFERENCE] |
| M-U7 | 大页判据「访问少于 3 次」在 SV48（4 级）下的对应值 | 按「少于级数」实现（SV48 为 4） |
| M-U8 | `pmpaddr` 低位：§6.4.2.2 称 `bit[9:0]` 不参与鉴权，表 6.8 用 `pmpaddr[45:9]` | 按表 6.8（bit9 参与），`bit[8:0]` 忽略 |
| M-U9 | `pmpcfg[6:5]` 保留位的读回值 | 表 6.7 未列 |
| M-U10 | 表项数配 8/16/32 时越界 `pmpcfg/pmpaddr` 的访问行为 | 未定义；按「不存在该 CSR」处理需 MAS 定案 |
| M-U11 | jTLB 表项数；uTLB 用 SRAM 还是 CAM/寄存器堆 | 与 `spec/ip/sram_list.md` U-04/U-05 同源 |
| M-U12 | `SO=0,C=0`（不可高缓）区域能否取指；`SO=1` 已明确不能 | 未定义 |
| M-U13 | `SYNC` 第 4 行（Non-shareable、数据）的规范助记符形式 | 手册写 `SYNC` |
| M-U14 | `menvcfg.PBMTE=0` 时 PTE 的 `PBMT` 非 0 是忽略还是 page fault | 未定义 |
| M-U15 | §2.2.6 提到「扩展了软件回填方式」，第 6 章未展开 | 软件回填入口/触发条件 UNKNOWN |
| M-U16 | `Svinval`（`sinval.vma` 等）是否实现 | 第 6 章未提；`scope.md` 列为第六章范围 |
| M-U17 | PTE `A`/`D` 位由硬件置位还是触发 page fault 交给软件 | 未定义 |

### 4.9 建议新增假设

以下条目需由 `spec/design/assumptions.md` 的维护者续编（本文件只提请求，编号待分配）：

| 建议 | 内容 | 依据 | 影响 |
|---|---|---|---|
| A-42（内存 1） | SYSMAP 段边界以「宏 `SYSMAP_BASE_ADDRi << 12`」为唯一可计算来源；段 4 = `[0xB000_0000, 0xFFFF_F000)`，段 5 上界取段 6 下界 `0x40_0000_0000`，段 7 上界截到 40 位顶端 `0x100_0000_0000`；段 5 的宏 `28'h400_0000`（溢出 40 位）记为手册笔误 | M-U1；`R3S1 §6.1.3`（PDF p78–p79） | 地址译码、PMA 断言、iss_matrix_mem §1.1 |
| A-43（内存 2） | PA48 下 `SYSMAP_BASE_ADDRi` 仍只覆盖 `PA[39:12]`；`PA[47:40]` 非 0 时按 Device（`SO=1`）处理 | M-U2 | PA48 配置的属性判定、地址译码 |
| A-44（内存 3） | `FLG = 2'b11` 与表 6.1 的 `SO=1,C=1` 均按 Device（`SO=1`）处理 | M-U3 | sysmap 译码、默认保守属性 |
| A-45（内存 4） | PA40 配置下 PTE 采用 PA48 布局的低 40 位有效（`PPN[3]` 高位忽略），与 A-23 的参数化一致 | M-U4 | MMU RTL、PPN 位宽参数 |
| A-46（内存 5） | `pmpaddr` 的 NAPOT 低位按表 6.8 解释（`bit9` 参与匹配，`bit[8:0]` 恒忽略），§6.4.2.2 的「`bit[9:0]` 不参与」记为措辞不精确 | M-U8 | PMP 匹配逻辑 |
| A-47（内存 6） | Svnapot 无独立使能位，`N=1` 即按表 6.3 解释；`menvcfg.PBMTE=0` 时 PTE `PBMT` 非 0 按 PMA（忽略 PBMT）处理 | M-U5/M-U14 | 页表属性译码、page fault 判定 |
| A-48（内存 7） | PTE `A`/`D` 由硬件置位（不产生 page fault），与多数商用实现一致 | M-U17 | MMU RTL、页表回写通路 |
