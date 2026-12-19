---
title: 中断控制器与总线接口规格（R3S1 第 10–11 章）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, interrupt, clint, plic, bus, axi, ace, dcp, llp]
related_docs:
  - scope.md
  - 变更记录.md
  - ../design/assumptions.md
section_meta: []
---

# 中断控制器与总线接口规格

来源：R3S1 用户手册机器转写（R3S1 Rev.11；）。页码 = PDF 页序（printed = PDF − 27），引用写作 `R3S1 §x.y（PDF pNN）`。接口/端口级补充源为 R2S1 集成手册机器转写（依据 A-16；），引用写作 `集成手册 §x（PDF pNN）`。

| 我需要 | 章节 |
|---|---|
| CLINT 寄存器与地址映射、软件/计时器中断语义 | §1.1 §1.2 |
| PLIC 仲裁、请求/响应/完成、寄存器映射、权限 | §1.3 §1.4 §1.5 |
| 主设备接口能力、ID 编码、传输/响应、ACE coherency、DVM | §2.1 §2.2 |
| DCP（设备一致性口）行为与信号 | §2.3 |
| LLP（低延时外设口）能力与信号 | §2.4 |
| 中断路由、pic_top 集成、多 cluster 分发 | §3.1 §3.2 §3.3 |
| RTL 划分、可测验收点、未决项与建议假设 | §4.1 §4.2 §4.3 |

## 1 中断控制器（R3S1 第 10 章，PDF p113–p126）

OPENPIFV3 实现 CLINT（核局部中断控制器，软件中断 + 计时器中断）与 PLIC（平台级中断控制器，外部中断采样/仲裁/分发）（PDF p113、p119）。二者都是内存地址映射模块，由 SoC 集成决定高位基址。

### 1.1 CLINT 地址映射与寄存器（PDF p113–p116）

- **窗口**：手册称「占据 64KB 内存空间」，高 13 位地址由 SoC 集成决定，低 27 位参与映射（PDF p113）。两处措辞与寄存器偏移互斥（偏移最大 `0x400ffc`），处置见 A-19（按寄存器偏移建模，APB 窗口 2^27）。
- **对齐**：所有寄存器仅支持字对齐访问（PDF p113）。
- **编号**：CLINT 不关心 cluster 数量，只关心核数量；hart 地址空间连续，最多 256 核（`n < 256`）（PDF p113）。
- **权限**：M 模式可读写全部；S 模式只能读写 SSIP、STIMECMPL/H；U 模式无权限（PDF p116–p117、p118）。

| 寄存器 | 地址 | 名称 | 类型 | 初始值 |
|---|---|---|---|---|
| MSIP | `0x4000000 + 4*n` | MSIPn，核 n 机器模式软件中断 | 读/写 | `0x00000000` |
| MTIMECMP | `0x4004000 + 8*n` / `+4` | MTIMECMPLn / MTIMECMPHn | 读/写 | `0xFFFFFFFF` |
| CLINT_MTIME | `0x400bff8` / `0x400bffc` | CLINT_MTIMEL / H（厂商自扩展） | 只读 | `0x00000000` |
| SSIP | `0x400c000 + 4*n` | SSIPn，核 n 超级用户模式软件中断 | 读/写 | `0x00000000` |
| STIMECMP | `0x400d000 + 8*n` / `+4` | STIMECMPLn / STIMECMPHn | 读/写 | `0xFFFFFFFF` |
| CLINT_STIME | `0x400ff8` / `0x400ffc` | CLINT_STIMEL / H（厂商自扩展） | 只读 | `0x00000000` |

表中 `n = hart_id`；MSIP/SSIP 均为「高位绑 0，bit[0] 有效」的单 bit 寄存器（PDF p113、p116，图 10.1/10.2）。`0x400f**f**8` 的粗体 `f` 为手册排版痕迹，实际地址 `0x400ff8`（PDF p116）。

### 1.2 软件中断与计时器（PDF p116–p119）

- **软件中断**：置 1 `xSIP` 位置起，清 0 撤销（PDF p116）。S 模式软件中断请求仅在对应核使能 `CLINTEE`（`mxstatus` 位，PDF p394 / §19）时有效（PDF p116）。
- **系统计时器**：多核多 cluster 系统只有**一个 64 位系统计时器**，MUST 工作在 always-on 电压域，不可写，仅由 reset 清 0；其值经 CLINT_MTIME / CLINT_STIME 或 PMU 的 TIME 读取（PDF p117）。TIMEL/TIMEH 各一组、字对齐分别访问（PDF p117–p118，图 10.3/10.4）。
- **计时器中断**：每核一组 MTIMECMP 与一组 STIMECMP，复位 `0xFFFFFFFF`（PDF p118，图 10.5/10.6）。比较规则（PDF p119）：
  - `{CMPH, CMPL} > mtime` → 不产生中断；
  - `{CMPH, CMPL} <= mtime` → 产生对应计时器中断；
  - 软件改写 CMP 值即清除该中断。
- **S 模式计时器中断的双重条件**：对应核 `CLINTEE=1` **且** `menvcfg.STCE=0` 才由 CLINT 产生（PDF p119）。`STCE=1` 时中断源改为 CSR `stimecmp`（PDF p165 §15.3.8、PDF p374 §19 `STCE`）；`STCE=0` 时 CSR 访问产生非法指令异常（PDF p165）。
- **授时**：外部计数器由 `pad_pic_sys_cnt[63:0]` 输入 pic_top，需由 SoC 预先同步到 PIC 时钟域（集成手册 §7.5，PDF p71）。

### 1.3 PLIC 仲裁与请求/响应/完成（PDF p119–p120）

- **规模**：最多 256 核 × 2 目标（M / S）= 512 个中断目标；最多 1023 个中断源；支持电平与脉冲中断；32 级优先级；每目标独立 IE 与阈值；寄存器访问权限可配置（PDF p119）。
- **参与仲裁的条件**（三者同时满足，PDF p119）：源 IP=1、源优先级 > 0、该目标对应该源的 IE 位为 1。
- **仲裁顺序**（PDF p119、p123）：M 模式中断优先级**无条件**高于 S 模式；同模式下优先级数值大者胜（31 最高，1 最低，0 无效）；优先级相同则 ID 小者胜。
- **请求**：仲裁结果以中断 ID 写入该目标的 CLAIM 寄存器；仅当存在有效请求**且**优先级大于该目标阈值才向目标发起请求（PDF p119、p125）。
- **响应（claim）**：目标读 CLAIM 寄存器，返回值即仲裁出的 ID；返回后 PLIC 将该 ID 的 IP 位清 0，并在完成前**屏蔽该源的后续采样**；读到 0 表示无有效请求（PDF p120）。**本实现增加幂等窗口**：同一次 claim→complete 之间重复读 CLAIM 返回**同一 ID**（而非 0），以容忍核心对 MMIO load 的推测/重放；complete 写后窗口关闭。
- **完成（complete）**：目标向 CLAIM 写本次 ID；电平中断需先清外部源。PLIC 收到写请求后**不更新** CLAIM 寄存器，仅解除该 ID 的采样屏蔽（PDF p120、p126）。
- **L2 ECC FATAL 中断号**由客户集成决定（PDF p120）；集成建议把 `ciu_pad_async_abort_int`（L2 ECC error）接 `pad_pic_plic_int_vld[1]` 并配为电平中断（集成手册 §4.6，PDF p44）。

### 1.4 PLIC 地址映射（PDF p120–p123）

手册称「占据 64MB」，同段又要求低 27 位映射，且 PLIC+CLINT 合计 128MB、基址由 `pad_cpu_apb_base` 决定、属性 MUST 为 Strong Ordered（PDF p120、p123）。窗口尺寸矛盾处置见 A-19；`pad_cpu_apb_base[39:0]` 低 27 位 MUST 为零（集成手册 §4.6，PDF p44）。

| 类别 | 地址（低 27 位） | 名称 | 类型 | 说明 |
|---|---|---|---|---|
| PLIC_PRIO | `0x0000004 + 4*(id-1)` … `0x0000FFC` | PLIC_PRIO1…1023 | R/W | 每源 5 bit 优先级，0 无效 |
| PLIC_IP | `0x0001000 + 4*x`，x=0…31 | PLIC_IP0…31 | R/W | 源 N → IPx 的 bit(N mod 32)；IP0 bit0 绑 0 |
| PLIC_MIE / SIE | `0x0002000 + 0x100*n`（MIE0…31）/`+0x80`（SIE0…31） | PLIC_Hn_MIEy / SIEy | R/W | 核 n 的 M/S 目标使能，n<256 |
| PLIC_CTRL | `0x01FFFFC` | PLIC_CTRL | R/W | 权限控制（S_PER） |
| PLIC_MTH / MCLAIM | `0x0200000 + 0x2000*n` / `+4` | PLIC_Hn_MTH / MCLAIM | R/W | 核 n M 目标阈值与响应/完成 |
| PLIC_STH / SCLAIM | `0x0201000 + 0x2000*n` / `+4` | PLIC_Hn_STH / SCLAIM | R/W | 核 n S 目标阈值与响应/完成 |

所有 PLIC 寄存器仅支持字对齐访问（MUST 用 load word，结果在 64 位 GPR 低 32 位）（PDF p120）。

### 1.5 寄存器位定义与权限（PDF p123–p126）

- **PLIC_PRIO**：低 5 bit 可写，32 级优先级；0 表示该中断无效；复位 0（PDF p123，图 10.8）。
- **PLIC_IP**：bit 表示等待状态，可由 store 置 1/清 0，响应时由 PLIC 清 0；PLIC_IP0 bit0 固定 0（PDF p124）。
- **PLIC_IE**：1 使能、0 屏蔽；ID0 对应位固定 0（PDF p124–p125）。
> **intentional divergence（2026-11-13，GC-18）**：RTL `rtl/pic/openpif_plic.sv` 的 `s_per_q` 复位已按上表改为 **0**。
> 但 **boot 侧两处模型仍固定 `S_PER=1` 且不判权限**，属刻意简化，**不是**待修 bug：
> - `verification/tb/harness/openpif_boot_main.cpp:315,334`（C++ 镜像模型，`bool s_per = true`，只影响 PLIC_CTRL 回读）；
> - `verification/tb/vcs/openpif_boot_plic.sv:24,86,192`（`s_per_q <= 1'b1`，头部注释已写明不建模 S_PER=0 的权限拦截）。
>
> 影响面：仅「读 `0x01FFFFC`」与「S 态权限拦截」两类检查在 boot 仿真里不成立；boot 不访问 PLIC_CTRL，
> 故对 Linux boot 结论无影响。**不得**把 boot 模型当 spec 依据，也不得为对齐它去改 RTL 复位值。

- **PLIC_CTRL.S_PER**（PDF p125）：
  - `S_PER=0`：M 模式拥有全部权限；S 模式**只能**访问 STH/SCLAIM；U 模式无任何 PLIC 权限；
  - `S_PER=1`：M 模式全部权限；S 模式除 PLIC_CTRL 外全部权限；U 模式无权限。
- **PLIC_TH**：仅优先级**大于**阈值的有效中断才发起请求；阈值 0 允许所有中断（PDF p125）。
- **PLIC_CLAIM**：`CLAIM_ID` 字段，图 10.13 的位标注可读为 bit[9:0]（10 bit，对应 1023 个源；PDF p126，OCR 数值待核对）。读 = 开始处理；写 = 完成处理且不回写寄存器（PDF p126）。

## 2 总线接口（R3S1 第 11 章，PDF p127–p143）

### 2.1 主设备接口（AXI/ACE Master，PDF p127–p137）

**能力**（PDF p127 §11.1.1）：

| 属性 | 规格 |
|---|---|
| 协议 | AMBA 4.0 ACE 或 AXI（二选一配置） |
| 数据宽度 | 128 bit（`rdata`/`wdata`），`wstrb` 16 bit |
| 时钟 | 支持系统时钟与 CPU 主时钟不同频率比 |
| 时序 | 所有输出信号 flopped out |
| 地址宽度 | `araddr`/`awaddr` 40 / 44 / 48 bit 三选一，三者不同时存在（PDF p130–p131） |

地址宽度的选择条件：40 bit = PA40 且主接口 AXI 或 MMU 为 SV39；44 bit = PA40 且主接口 ACE 且 MMU 为 SV48；48 bit = PA48（PDF p130）。44 bit 一档是 ACE+SV48 的折中，实际端口按 48 bit 参数化更省事（见 §4.3 U-3）。

**Outstanding 能力**（表 11.1，PDF p127）：

| 参数 | 数值 | 说明 |
|---|---|---|
| Read Issuing Capability | `7n+42` | 每核最多 7 个 Non-cacheable/Device 读；全局 42 个 Cacheable 读（28 个来自读写数据/TLB/取指回填与 L2 预取，14 个来自写数据回填 L2） |
| Write Issuing Capability | `12n+32` | 每核最多 12 个 Non-cacheable/Device 写，其中 Device 写最多 8 个；全局 32 个 Cacheable 写 + 32 个 Device/Non-cacheable 写 |

**ARID 编码**（表 11.2，PDF p128，`ARID[7:0]`）：

| 编码 | 场景 | 每 ID Outstanding |
|---|---|---|
| `{2'b10, 6'b??????}` | Cacheable 读 | 每 ID 0，全体共 42 |
| `{1'b0, 2'b(coreid), 5'b00???}` | Non-cacheable weak-ordered 读 | 每 ID 0，每核 7，共 28 |
| `{1'b0, 2'b(coreid), 5'h1e}` | NC weak-ordered 抢锁（exclusive） | 每 ID 0 |
| `{1'b0, 2'b(coreid), 5'h1d}` | NC strong-ordered 读 | 每 ID 7 |

**AWID 编码**（表 11.3，PDF p128，`AWID[7:0]`）：

| 编码 | 场景 | 每 ID Outstanding |
|---|---|---|
| `{3'b111, 5'b?????}` | Cacheable 写 | 每 ID 0，全体共 32 |
| `{2'b00, 1'b?, 1'b0, 4'h????}` | NC weak-ordered 写 | 每 ID 0，每核 ≤12，全局 32 |
| `{1'b0, 2'b(coreid), 5'h1e}` | NC weak-ordered 抢锁写 | 每 ID 0 |
| `{1'b0, 2'b(coreid), 5'h1d}` | NC strong-ordered 写 | 每 ID 8，全局 32 |

手册明示 ID 编码可能随版本演进，SoC 集成 MUST NOT 依赖具体 ID 值（PDF p128）。

**传输**（PDF p128–p129）：BURST 仅 INCR 与 WRAP；LEN 仅 1 拍（`8'b0`）或 4 拍（`8'b11`）；支持 exclusive；SIZE 支持 1/2/4/8/16 B（`3'b000`~`3'b100`）；支持读写。手册同时声明只实现 AXI 传输子集，SoC MUST NOT 依赖特定传输类型（PDF p129）。

**响应类型与异常处理**（PDF p129）：接收 OKAY / EXOKAY / SLVERR / DECERR。

| RRESP/BRESP | 结果 |
|---|---|
| OKAY | 普通传输成功；或 exclusive 传输失败 |
| EXOKAY | exclusive 访问成功 |
| SLVERR / DECERR | 访问出错；**读**产生访问错误异常，**写**忽略该错误 |

exclusive 细分：读 exclusive 收到 OKAY 表示总线不支持 exclusive，产生访问错误异常；写 exclusive 收到 OKAY 仅表示抢锁失败，**不**产生异常（表 11.4，PDF p129）。

**信号表**（表 11.5，PDF p129–p133，时钟域 SYS）：`biu_pad_ar{addr,burst,cache,id,len,lock,prot,size,valid}`、`pad_biu_arready`、`pad_biu_r{data,id,resp,last,valid}`、`biu_pad_rready`（复位 1）、`biu_pad_aw*`、`pad_biu_awready`、`biu_pad_w{data,strb,last,valid}`、`pad_biu_wready`、`pad_biu_b{id,resp,valid}`、`biu_pad_bready`（复位 1）、`biu_pad_cactive`（固定 1）、`biu_pad_csysack`、`pad_biu_csysreq`。`pad_biu_rresp` 在手册写作 4 bit（`[3:0]`）而 `pad_biu_bresp` 为 2 bit，R 通道实际只用 `[1:0]`（PDF p131）。

**ACE 专有信号**（PDF p133）：`biu_pad_ar{bar,domain,snoop}`、`biu_pad_aw{bar,domain,snoop}`、`biu_pad_rack`、`biu_pad_wack`、AC 通道 `pad_biu_ac{addr,prot,snoop,valid}` / `biu_pad_acready`、CR 通道 `biu_pad_cr{resp[4:0],valid}` / `pad_biu_crready`、CD 通道 `biu_pad_cd{data,last,valid}` / `pad_biu_cdready`。

### 2.2 Coherency transaction 与 DVM（PDF p133–p137）

ACE 模式下支持的 snoop 类型与触发来源（表 11.6，PDF p133–p135；`ARDOMAIN`/`AWDOMAIN` 取值随类型给出，未给出的按 AMBA 规范）：

| 通道 | 类型（条件） | 来源 |
|---|---|---|
| AR | ReadNoSnoop（DOMAIN=11, LEN=0） | NC weak/strong-ordered 读 |
| AR | ReadOnce（DOMAIN=01, LEN=0/3） | 指令/数据/TLB 的 no-allocate 读；L2 miss 的 DCP no-allocate 读 |
| AR | ReadNotSharedDirty（DOMAIN=01, LEN=3） | 指令/数据/TLB allocate 读、预取、`prefetch.r*`/`prefetch.i*`；L2 miss 的 DCP allocate 读 |
| AR | ReadUnique（DOMAIN=01, LEN=3） | L2 miss 的写 allocate、partial 写 allocate、`prefetch.w*`；DCP partial 写的对应场景 |
| AR | CleanUnique（DOMAIN=01, LEN=3） | L2 shared 时的 allocate partial 写、DCP allocate 写 |
| AR | MakeUnique（DOMAIN=01, LEN=3） | miss/shared 时的 full cacheline 写；DCP full cacheline 写 |
| AR | CleanShared / CleanInvalid / MakeInvalid | `cbo.clean*`/`dcache.cva|cpa`；`cbo.flush*`/`dcache.civa|cipa`；`cbo.inval*`/`dcache.iva|ipa` |
| AR | DVM Message（DOMAIN=01, LEN=0） | `icache.ialls|ipa|iva`、`fence.i`、`sfence`、`sync`（`sync` 只用于 DVM Sync） |
| AR | DVM Complete（DOMAIN=01, LEN=0） | DVM 握手 |
| AW | WriteNoSnoop（DOMAIN=11, LEN=0, WSTRB 不定） | NC weak/strong-ordered 写 |
| AW | WriteClean（DOMAIN=01, LEN=3, WSTRB 全 1） | L1/L2 dirty 时 `cbo.clean*`/`dcache.cva|cpa` |
| AW | WriteBack（DOMAIN=01, LEN=3, WSTRB 全 1） | dirty 时 `cbo.flush*`/`dcache.civa|cipa`；no-allocate 写；L2 dirty 行替换；DCP no-allocate 写（L2 miss） |
| AW | Evict（DOMAIN=01, LEN=3） | L1/L2 clean 行的替换 |

**DVM 消息编码**（ARADDR，PDF p135–p137）：支持 TLB Invalidate、Physical Instruction Cache Invalidate、Synchronization 三类。

| 报文 | 首拍 ARADDR 关键字段 | 次拍 ARADDR |
|---|---|---|
| TLB Invalidate（表 11.7/11.8） | `[14:12]=3'b0`；`[15]` Completion；`[9:8]=2'b11`（Non-secure）；`[6:5]` VA/ASID valid；`[4]` Leaf；`[3:2]` Stage；`[0]` 是否带地址；`[31:24]` ZoneID、`[39:32]`/`[23:16]` ASID 高低字节 | VA[39:4]，`[3]`=Sv48 时 VA[40]，`[2:0]=0` |
| Physical ICache Invalidate（表 11.9/11.10） | `[14:12]=3'b010`；`[11:10]=2'b00`（Hypervisor 与全部 Guest）；`[9:8]=2'b11`；`[6:5]=2'b00`；`[0]` 是否带地址 | PA[39:4]，`[3:0]=0` |
| Synchronization（表 11.11） | `[14:12]=3'b100`；`[15]=1`（要求完成）；`[9:8]=2'b00`（Secure 与 Non-secure）；`[0]=0`（单拍） | 无 |

Sv48 配置下 `[47:43]`/`[47:40]` 与 VA[47:45]/VA[44:41] 才有效（PDF p135–p137 脚注）。带地址的报文分两拍发送，`[0]=1` 由第二拍承载地址（PDF p136）。

### 2.3 设备一致性接口 DCP（PDF p137–p141）

DCP 是**用户可配置的 AXI4 从接口**，用于外设访问 L2 与 L1 D-Cache，维护外设与片上数据的一致性（PDF p137）。

| 属性 | 规格（PDF p138） |
|---|---|
| 协议 / 位宽 | AMBA 4.0 AXI，128 bit |
| 时钟 | 支持系统时钟与 CPU 主时钟不同频率比 |
| 时序 | 输出 flopped out、输入 flopped in |
| 并发 | 读、写各最多 8 个并发传输（全局口径见 U-4） |
| AxID | 5 bit（`pad_slvif_arid[4:0]` / `pad_slvif_awid[4:0]`） |
| 传输 | 仅 INCR，LEN 仅 0 或 3；不支持 exclusive |
| AxCACHE | MUST 为 `4'b1111`/`4'b1011`/`4'b0111`，否则返回 SLVERR |
| AxSIZE | MUST 为 `3'b100`（128 bit），否则返回 SLVERR |
| WSTRB | LEN=0 任意字节有效；LEN=3 全 1 |
| AxADDR | LEN=0 时 16 B 对齐；LEN=3 时 64 B 对齐 |
| 响应 | 只发 OKAY 与 SLVERR（PDF p138–p139，表 11.12） |

**L2 分配行为**（PDF p138）：读 `ARCACHE=1111/0111` 且数据不在 L1 也不在 L2 时，读完成后分配到 L2（可能触发替换）；`ARCACHE=1011` 对 L1/L2 无影响。写 `AWCACHE=1111/1011` 无论是否在 L2，写完成后更新行并分配到 L2；`AWCACHE=0111` 时若命中 L2 则更新 L2，否则直接经外部总线写出。

**响应语义**（表 11.12，PDF p139）：OKAY = 请求被正确处理；SLVERR = 访问出错**或收到不支持的传输类型**。

**信号**（表 11.13，PDF p139–p141）：输入 `pad_slvif_ar{addr[39:0]|[47:0],burst,cache,id[4:0],len,lock,prot,size,valid}`、`pad_slvif_rready`、`pad_slvif_aw*`、`pad_slvif_w{data,strb,last,valid}`、`pad_slvif_bready`；输出 `slvif_pad_arready`、`slvif_pad_r{data,id,resp,last,valid}`、`slvif_pad_awready`、`slvif_pad_wready`、`slvif_pad_b{id,resp,valid}`。手册把写数据 ready 印作 `slvifpadwready`，集成手册同信号名为 `slvif_pad_wready`（集成手册 §4.5，PDF p43），实现取后者。`slvif_pad_rresp` 手册标 4 bit、`slvif_pad_bresp` 2 bit，实际均为 2 bit 有效字段（PDF p140）。

集成手册的 DCP 信号表另有 `pad_slvif_awuser`（L2 partition ID，PDF p43），R3S1 表 11.13 未列（U-5）。地址宽度 R3S1 为 40/48 可配、集成手册只有 40 bit，处置见 A-23。

### 2.4 低延时外设接口 LLP（PDF p141–p143）

LLP 是用户可配置的 **AXI4 master**，用于访问系统外设（PDF p141）。

| 属性 | 规格 |
|---|---|
| 协议 / 位宽 | AXI4.0；数据 128 bit；地址 40/48 bit 可配（PDF p141） |
| Outstanding | 每核 7 读 / 12 写；四核最多 28 读 / 32 写（表 11.14，PDF p142；与集成手册 8n 冲突见 A-20） |
| 时钟 | 支持 CPU 与 LLP 整数倍倍频 1:N（N ≤ 8） |
| 响应 | 支持全部总线响应（PDF p141、p143） |
| 非对齐 | 支持 |

**LLP ID 编码**（表 11.15/11.16，PDF p142）：AR 通道 `{1'b0, 2'b(coreid), 5'b00???}` = NC weak-ordered 读、`5'h10` = NC weak-ordered 取指、`5'h1e` = 抢锁、`5'h1d` = NC strong-ordered，所有 NC 读 outstanding 合计 28；AW 通道编码与主接口一致，NC weak-ordered 写合计 32、strong-ordered 写 32。AR/AW 同一 ID 不会同时出现在主接口与 LLP（PDF p142）。

**传输**（PDF p143）：仅 INCR；LEN 仅 `8'b0`；支持 exclusive；只支持 non-cacheable normal memory 与 device；SIZE `3'b000`~`3'b100`；normal non-cacheable 传输支持写合并，WSTRB 任意、`AxSIZE` 固定 `3'b100`；device 传输 `AxSIZE` 可为 `3'b000`~`3'b011`。

**基址译码**（集成手册 §6.4.5，PDF p67）：`pad_llp_base_addr[39:0]` 与 `pad_llp_base_mask[39:0]` 成对给出，命中判据 `(addr & mask) == (base_addr & mask)`，地址空间 MUST 为 2 的幂次；`llp_clk_en` 必须提前于重叠上升沿 1 个 CPU 时钟周期给出。

## 3 中断路由与多 cluster 分发

### 3.1 pic_top 端口与中断分发（集成手册 §7，PDF p69–p71）

| 方向 | 信号 | 语义 |
|---|---|---|
| 输入 | `pad_pic_plic_int_vld[i-1:0]` | 公有中断源的请求指示，内部同步到 PIC 时钟域；`i` = 中断源数量 |
| 输入 | `pad_pic_plic_int_cfg[i-1:0]` | `1` = 脉冲中断，`0` = 电平中断；须接常值或先同步到 PIC 域 |
| 输入 | `pad_pic_sys_cnt[63:0]` | 外部系统计数器，须由 SoC 预同步到 PIC 域，用于 time 中断 |
| 输出 | `plic_hartx_me_int[N-1:0]` / `_se_int` | PLIC 的 M / S 态外部中断，N = 连接核数（≤256） |
| 输出 | `clint_hartx_ms_int` / `_mt_int` / `_ss_int` / `_st_int` | CLINT 的 M 软件 / M 计时器 / S 软件 / S 计时器中断 |
| 输出 | `pic_pad_par_violation` | TEE 扩展存在时有效；高电平表示关键寄存器被篡改，可接 SoC 复位控制器 |

Cluster 侧对应输入 `pad_core(x)_{me,ms,mt,se,ss,st}_int`，均为 ASYNC 域（集成手册 §4.6，PDF p44），与 pic_top 输出一一对接。

**分发规则**（综合 PDF p119、p126 与集成手册 §7.1）：

1. 每个 hart 每个模式独立 IE、阈值、CLAIM，故分发粒度 = (hart, 模式)。
2. 同一源可同时使能到多个 hart；源对多 hart 同时 Pending，只有第一个读 CLAIM 的 hart 得到真实 ID，其余得到 0（PDF p126）。
3. 同一 hart 上多源竞争，按 M 态优先、优先级数值、ID 升序裁决（PDF p119、p123）。
4. 同一源在 claim 与 complete 之间被屏蔽采样，防止重入（PDF p120）。

**APB 访问通路**：cluster 侧 `ciu_pic_{paddr[31:0],penable,psel,pprot[1:0],pwdata[32:0]}` → pic_top 侧 `clusterx_pic_{paddr[N*32-1:0],penable,psel,pprot[N*2-1:0],pwdata[N*32-1:0]}`，回程 `pic_clusterx_{prdata,pready,pslverr}`（集成手册 §4.6 PDF p44、§7.2 PDF p70）。`pprot` 为平头哥自定义语义：`2'b11` = 机器模式、`2'b01` = 超级用户模式、`2'b00` = 用户模式，PLIC 依此执行 §1.5 的权限矩阵。

**时钟与复位**（集成手册 §4.3，PDF p38）：`pic_clk`/`pic_rst_b` 为 PIC 主时钟复位；`clusterx_clk[N-1:0]` MUST 与对应 cluster 主时钟一致；`clusterx_rst_b[N-1:0]` MUST 与对应 cluster 的 `pad_cpu_rst_b` 一致。

**TEE / Zone 分组**（PDF p109–p110）：REE 与 TEE 分区时，普通中断的源配成 S 模式使能、安全中断配成 M 模式使能，并置 `mideleg` 的 SSIE/STIE/SEIE 委托位，同时使能 `mstatus.MIE`/`SIE` 与 `mie` 的 MEIE/MSIE/MTIE/SEIE/SSIE/STIE。

### 3.2 多 cluster 编号与地址连续性

CLINT 与 PLIC 都「不关心 cluster 数量，只关心核数量」，hart 的寄存器地址空间连续（PDF p113、p120）。手册以 2 cluster（2 核 + 4 核）为例，指出寄存器地址按核 0…5 连续排布（PDF p113）。因此多 cluster 集成的 hart_id 必须全局连续编号；每 cluster 的核数与 hart_id 起始由 SoC 配置。pic_top 最多支持 256 核（集成手册 §7.1，PDF p69），与 CLINT `n<256` 一致。

### 3.3 集成形态

| 形态 | 描述 | 依据 |
|---|---|---|
| 单 cluster | 1 cluster + 1 tdt_dmi_top + 1 pic_top | 集成手册 §4.2.1，PDF p34 |
| 共享 pic_top（双 cluster） | pic_top 配成双 cluster 模式，外部中断可在两 cluster 间分配；单个 JTAG 调试两 cluster | 集成手册 §4.2.2，PDF p34–p35 |
| 每 cluster 私有 pic_top | 中断控制器按 cluster 私有集成，仍单 JTAG | 集成手册 §4.2.3，PDF p35–p36 |

## 4 实现要点、可测验收点与未决项

### 4.1 RTL 模块划分建议

| 模块 | 职责 | 依据 |
|---|---|---|
| `pic_apb_slv` | APB 3 相握手、`pprot` 特权译码、非法地址返回 `pslverr` | 集成手册 §7.2，PDF p70 |
| `plic_gw` | 每源 2FF 同步、电平/脉冲采样、IP 置位/清位/claim 屏蔽 | PDF p124 |
| `plic_arb` | 每目标优先级归约（32 级）+ 同优先级 ID 最小 + M 优先于 S | PDF p119、p123 |
| `plic_target` | IE/TH/CLAIM 寄存器组，读 CLAIM 触发 claim、写 CLAIM 触发 complete | PDF p125–p126 |
| `clint` | MSIP/SSIP 阵列、MTIMECMP/STIMECMP 比较器、`pad_pic_sys_cnt` 采样 | PDF p113–p119 |
| `pic_sync` | `clusterx_clk`/`pic_clk` 跨域（APB 访问与中断输出） | 集成手册 §4.3，PDF p38 |
| `biu_mst` | AXI/ACE 5 通道 + AC/CR/CD 通道、ID 生成、outstanding 记账 | PDF p127–p133 |
| `biu_dvm` | DVM 报文首/次拍拼装、`RACK`/`WACK`、DVM Complete 收敛 | PDF p135–p137 |
| `dcp_slv` | AXI4 从口、AxCACHE/AxSIZE/对齐/WSTRB 合法性检查与 SLVERR 生成 | PDF p138–p139 |
| `llp_mst` | AXI4 master、`base_addr`/`base_mask` 命中译码、`llp_clk_en` 时序 | PDF p141–p143、集成手册 §6.4.5 |

### 4.2 可测验收点

| ID | 验收点 | 期望 | 出处 |
|---|---|---|---|
| I-01 | 写 MSIPn bit0=1，读回 | 目标 hart `ms_int` 置起；读回 bit0=1，高位读 0 | PDF p113–p116 |
| I-02 | `mxstatus.CLINTEE=0` 时写 SSIPn | `ss_int` 不置起；`CLINTEE=1` 后置起 | PDF p116、p394 |
| I-03 | MTIMECMP 复位值 | 读回 `0xFFFFFFFF`；`mtime` 达阈值产生 `mt_int`，写更大值撤销 | PDF p115、p119 |
| I-04 | `menvcfg.STCE=1` 时 STIMECMP 到期 | 不产生 `st_int`（源切换到 CSR `stimecmp`） | PDF p119、p165、p374 |
| I-05 | 写 CLINT_MTIMEL/H | 无副作用；读回计数递增 | PDF p115、p117 |
| I-06 | PLIC 仲裁 | prio=0 不参与；同 prio 小 ID 胜；M 态压过 S 态 | PDF p119、p123 |
| I-07 | 读 CLAIM | 返回 ID 并清该源 IP；claim→complete 间重复读返回同一 ID（幂等，抗推测重放），源不再采样 | PDF p120 + 本实现约束 |
| I-08 | 写 CLAIM 完成 | CLAIM 值不变、解除该 ID 屏蔽、源可再次 Pending | PDF p120、p126 |
| I-09 | 阈值 | `prio <= TH` 不产生请求；`TH=0` 全放行 | PDF p125 |
| I-10 | `S_PER` 权限 | `S_PER=0` 时 S 模式访问 PRIO/IP/IE 被拒；`=1` 放开 | PDF p125 |
| I-11 | 同源多 hart | 仅第一个读 CLAIM 的 hart 得真实 ID，其余得 0 | PDF p126 |
| I-12 | 主接口 ID/Outstanding | ARID/AWID 编码符合表 11.2/11.3；cacheable 读跨 ID 共享 42 | PDF p127–p128 |
| I-13 | 主接口 LEN 限制 | 只发 LEN=0/3；其余长度不下发 | PDF p128 |
| I-14 | 总线响应处理 | 读 SLVERR/DECERR → 访问异常；写错误忽略；写 exclusive OKAY 不报异常 | PDF p129 |
| I-15 | DCP 合法性 | AxCACHE∉{1111,1011,0111} 或 AxSIZE≠100 → SLVERR；exclusive → SLVERR | PDF p138–p139 |
| I-16 | DCP 对齐/WSTRB | LEN=0 非 16B 对齐或 LEN=3 非 64B 对齐 → SLVERR；LEN=3 且 WSTRB 非全 1 → SLVERR | PDF p138 |
| I-17 | DCP L2 分配 | `ARCACHE=1011` 不改 L1/L2；`1111/0111` 触发分配 | PDF p138 |
| I-18 | LLP 传输 | 只发 LEN=0；device 访问 AxSIZE 000~011；NC 写合并时 AxSIZE=100 | PDF p143 |
| I-19 | LLP 基址译码 | `(addr & mask) == (base & mask)` 才命中；非 2 幂窗口配置报错 | 集成手册 §6.4.5，PDF p67 |
| I-20 | DVM sync | `[15]=1`、`[14:12]=100`、`[9:8]=00`、`[0]=0`（单拍）；`fence.i` 触发 Physical ICache Invalidate | PDF p135–p137 |

### 4.3 UNKNOWN 与建议新增假设

| 编号 | 内容 | 当前处置 |
|---|---|---|
| U-1 | CLINT「64KB」/ PLIC「64MB」与低 27 位映射、寄存器偏移矛盾 | 引用 A-19：按寄存器偏移建模，APB 窗口 128MB |
| U-2 | LLP 读 outstanding 每核 7（R3S1）vs 8（集成手册） | 引用 A-20：取 7，参数化保留 8 |
| U-3 | 主接口 44 bit 地址档位（PA40 + ACE + SV48）的端口参数化方式 | 按 48 bit 参数化，PA40 时高位绑 0 |
| U-4 | DCP 的「读写各 8 个并发」是全局还是每 ID | 手册未区分，取全局 8/8 |
| U-5 | `pad_slvif_awuser`（L2 partition ID）宽度与语义 | 手册未给宽度，暂按 1 bit 占位待集成确认 |
| U-6 | hart_id 与 (cluster, core) 的映射公式 | 手册只给连续编号示例，按 cluster-major 连续 |
| U-7 | MTIMECMP 高低 32 位分次写入的原子性/顺序要求 | 手册未规定；RTL 不保证，软件负责（写高位时可能瞬时产生/撤销中断） |
| U-8 | PLIC 中断延迟、仲裁流水级数 | 手册未给，按功能等价实现 |
| U-9 | PLIC_TH 阈值位宽 | 手册只给语义，按 5 bit（与 PRIO 同宽） |
| U-10 | APB 非法地址访问的 `pslverr` 规则 | 手册未给，按 A-19 窗口外返回 SLVERR |
| U-11 | PLIC_CLAIM 位宽 | 图 10.13 OCR 为 `[9:0]`，需对原图核对 |
| U-12 | CLINT 寄存器权限的硬件执行方式（M/S/U 越权访问的响应） | 手册只述权限归属，未给异常/错误响应；按 APB `pslverr` 处理 |
| U-13 | L2 ECC FATAL 中断号 | 由客户集成决定（PDF p120），默认按集成建议占中断源 1 |
| U-14 | 集成手册第 10.3.2 节把 MSIP/SSIP 说成 4 个（4 核示例） | 与 `n<256` 矛盾，按 256 实现，示例仅示意 |

**建议新增假设**（待 `assumptions.md` 接纳，编号顺延）：

| 建议 | 内容 | 依据 |
|---|---|---|
| A-24 | LLP 地址宽度按 40/48 参数化，默认 40 bit（与 A-23 同构：R3S1 写 40/48 可配，集成手册只写 40） | PDF p141；集成手册 §6.4.5 PDF p67 |
| A-25 | 系统计时器频率不在手册范围内，由 SoC 经 `pad_pic_sys_cnt` 决定；RTL 只做计数比较，不内置频率 | PDF p117、集成手册 §7.5 PDF p71 |
| A-26 | DCP 并发度按全局 8 读 / 8 写建模 | PDF p138（U-4） |
| A-27 | hart_id 采用 cluster-major 连续编号：`hart_id = cluster_base + core_index` | PDF p113、p120（U-6） |
| A-28 | MTIMECMP/STIMECMP 高低字分次写入不保证原子；需要无毛刺改写的软件 MUST 先写高字再写低字 | PDF p118–p119（U-7） |

### 4.4 as-built RTL 说明（`openpif_pic_top`，2026-12-02）

本节记录本波落地的实现形态与手册/前版 `openpif_pic_top` 的差异；寄存器语义仍以
§1.1–§1.5 为准，冲突时本节只解释实现取值，不改手册口径。新增假设见
`spec/design/assumptions.md` 的 A-233…A-236。

| 项 | as-built | 依据/差异 |
|---|---|---|
| 文件 | `rtl/pic/openpif_pic_top.sv`（AXI4 从口 + 译码 + 打包）、`openpif_pic_plic.sv`、`openpif_pic_clint.sv` | §4.1 的模块划分建议 |
| 寄存器总线 | **AXI4 从口**（32 bit 数据面、单拍 4 B、一笔一清），取代手册 `ciu_pic_*` APB 主口 | A-233（P-1 方案 A 简化版） |
| 窗口 | 参数 `PLIC_BASE`/`CLINT_BASE`（缺省 = 本仓 sysmap 的 `0x0C00_0000` / `0x0200_0000`）；子模块只译码窗口内偏移 | A-19；§1.4/§1.1 偏移逐项一致 |
| 规模 | `N_SRC` 缺省 1024；上下文 = 2×`N_CORES` | §1.3/§1.4 |
| CLAIM | 仅当字节偏移精确等于 `+0x0020_0004`（M）/`+0x0020_1004`（S）时产生 claim 副作用 | A-19 精确偏移要求 |
| `PLIC_IP` 写 | 每 bit：写 1 置软件 pending **且** W1C 清硬件脉冲锁存；写 0 清软件 pending；电平挂起不受写影响；claim 清两路 | A-234（§1.5「store 置 1/清 0」+ 项目 W1C 约束） |
| 中断输出 | `irq_o[6*N_CORES-1:0]`，每核 `{st,ss,se,mt,ms,st}` 的高→低顺序，即 `bit0=me,1=ms,2=mt,3=se,4=ss,5=st`；显式逐位赋值 | A-235；集成层映射到 mip 位号 |
| CLINT 计时 | `sys_cnt_i[63:0]`（SoC 预同步）；`MTIME_INTERNAL=1` 时用模块内计数器（自包含 TB） | A-25 |
| S 态 own-hart | 不判「是否本 hart」：AXI 单口没有 requester hart；S 态可访问任一 hart 的 SSIP/STIMECMP | A-236（差异登记） |
| TEE | `par_violation_o` 恒 0，TEE/Zone 分组未实现 | §3.1 末段留待 TEE 波次 |

**`irq_o` → `irq_src_i` 映射**（核侧 mip 位号，`rtl/csr/pkg/openpif_csr_pkg.sv`）：

| `irq_o` 位 | 中断 | `irq_src_i` 位 | 依据 |
|---|---|---|---|
| 0 | M 外部（PLIC M 目标） | 11（MEIP） | RISC-V priv §3.1.9 / A-CL1-02 |
| 1 | M 软件（CLINT MSIP） | 3（MSIP） | 同上 |
| 2 | M 计时（CLINT MTIMECMP） | 7（MTIP） | 同上 |
| 3 | S 外部（PLIC S 目标） | 9（SEIP） | 同上 |
| 4 | S 软件（CLINT SSIP & CLINTEE） | 1（SSIP） | 同上 |
| 5 | S 计时（CLINT STIMECMP & CLINTEE & ~STCE） | 5（STIP） | 同上 |

**cluster 侧接线（`rtl/cluster/openpif_cluster.sv` 为每信号独立向量，不打包）**：

| PIC 输出 | cluster 端口 | cluster 内 mip |
|---|---|---|
| `irq_o[6*c+0]` | `pad_core_me_int[c]` | 11 |
| `irq_o[6*c+1]` | `pad_core_ms_int[c]` | 3 |
| `irq_o[6*c+2]` | `pad_core_mt_int[c]` | 7 |
| `irq_o[6*c+3]` | `pad_core_se_int[c]` | 9 |
| `irq_o[6*c+4]` | `pad_core_ss_int[c]` | 1 |
| `irq_o[6*c+5]` | `pad_core_st_int[c]` | 5 |

该映射是 SoC 侧纯连线，不需要任何 RTL 重映射（2026-12-02 与 ClusterTop 对齐）。

跨时钟：PLIC 源输入内部 2FF；`clint_ee`/`stce` 在 top 内 2FF；`sys_cnt_i` 必须由
SoC 预同步到 PIC 域（§1.2）；`irq_o` 是 PIC 域电平，核侧由集成层再做 2FF。

验证（本波）：

| 用例 | 命令 | 结果 |
|---|---|---|
| 单元 TB（寄存器映射/仲裁/claim/电平与脉冲/W1C/CLINT/AXI 权限/6 位 one-hot） | `bash verification/tb/unit/pic/run.sh` | checks=240 errors=0 PASS |
| 核级冒烟（core_top + pic_top + RAM；MEIP/MTIP 唤醒 WFI） | `bash verification/tb/integration/soc_smoke/run.sh` | `RESULT tb_soc_pic_smoke PASS` |

