---
title: OpenPif（原 OPENPIF）中断控制器微架构（openpif_pic：PLIC + CLINT）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [design, mas, pic, plic, clint, interrupt, apb]
related_docs:
  - architecture.md
  - assumptions.md
  - ../spec/interrupt_bus.md
  - ../spec/csr.md
section_meta: []
---

# OpenPif（原 OPENPIF）中断控制器微架构（openpif_pic）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

> 本文是 `rtl/pic/` 的微架构与验收口径：`openpif_pic_top.sv`（APB 从口 + 地址译码 +
> 中断汇聚）、`openpif_plic.sv`（平台级中断控制器）、`openpif_clint.sv`（核局部中断控制器）。
> **不修改** `rtl/core/**`：core 侧只消费 6 根中断输入 `i_irq_{msip,mtip,meip,ssip,stip,seip}`，
> 接线由 core owner 在 M4 集成波次完成（§7）。
>
> 术语：`@spec-ref` 指向既定规格原文；【设计选择】标注本文冻结、手册未写死的实现取值，
> 对应 §9 的编号。

| 我需要 | 章节 |
|---|---|
| 模块划分与端口表 | §1 |
| PLIC / CLINT 寄存器表（as-built） | §2 |
| 仲裁、claim/complete、门控规则 | §3 |
| 与既有 TB 模型的一致性（逐项对照） | §4 |
| 时序与拍数 | §5 |
| 单测覆盖与命令 | §6 |
| 与 core 的 6 根中断接线 | §7 |
| UNKNOWN / 未实现 | §8 |
| 实现取舍（【设计选择】） | §9 |

## 0 范围与边界

| 项 | 本文范围 | 不在范围 |
|---|---|---|
| PLIC | ≤1024 源、5 bit 优先级、256 hart × (M/S) 目标、IE/TH/CLAIM 寄存器与仲裁 | ECC/ID 类扩展寄存器、`pad_slvif` 类总线口 |
| CLINT | MSIP/SSIP 阵列、MTIMECMP/STIMECMP 64 bit 比较、MTIME/STIME 读数 | 计时器分频（频率由 SoC 的 `pad_pic_sys_cnt` 决定，A-25） |
| 集成 | 单 APB 从口、参数化 hart 数、窗口译码、`pprot` 权限、`pslverr` | 多 cluster 的 `clusterx_*` 端口复制、`pic_sync` 跨时钟域单元、TEE/Zone 分组 |
| 中断源 | 电平/脉冲两种网关、2FF 同步、claim 屏蔽 | 源去抖、源编号固定分配（由 SoC 决定，L2 ECC 默认 ID 1 属集成） |

## 1 模块划分与端口

```text
            i_apb_*  (pprot/psel/penable/pwrite/paddr/pwdata)
                 │
        ┌────────▼─────────┐   plic_off   ┌────────────┐
        │ openpif_pic_top    │─────────────►│ openpif_plic │─► o_irq_me / o_irq_se
        │  APB 3 相 / 译码 │   clint_off  ├────────────┤
        │  pslverr / 汇聚   │─────────────►│ openpif_clint│─► o_irq_ms/mt/ss/st
        └──────────────────┘              └────────────┘
```

### 1.1 `openpif_pic_top`

| 方向 | 信号 | 位宽 | 说明 |
|---|---|---|---|
| in | `clk` / `rst_n` | 1 | PIC 时钟域；异步复位低有效 |
| in | `i_apb_psel` / `i_apb_penable` / `i_apb_pwrite` | 1 | APB 3 相（`ciu_pic_psel/penable/pwrite`） |
| in | `i_apb_paddr` | 32 | 字节地址（cluster 侧 APB 为 32 bit） |
| in | `i_apb_pprot` | 2 | `2'b11`=M、`2'b01`=S、其余=U（集成手册 §7.2 的平头哥语义） |
| in | `i_apb_pwdata` | 32 | |
| out | `o_apb_prdata` | 32 | 访问相组合读 |
| out | `o_apb_pready` | 1 | 0 等待（= `psel & penable`） |
| out | `o_apb_pslverr` | 1 | 窗口外、非字对齐、越权 |
| in | `i_plic_src` / `i_plic_src_cfg` | `N_SRC` | 外部中断源 / `1`=脉冲 `0`=电平（`pad_pic_plic_int_{vld,cfg}`） |
| in | `i_sys_cnt` | 64 | 系统计数器（MUST 已由 SoC 同步到 PIC 域，集成手册 §7.5） |
| in | `i_clint_ee` / `i_stce` | `N_HART` | `mxstatus.CLINTEE` / `menvcfg.STCE` |
| out | `o_irq_me/se/ms/mt/ss/st` | `N_HART` | 6 路中断，电平，未同步（集成层 2FF） |
| out | `o_par_violation` | 1 | TEE 关键寄存器篡改指示——本波**恒 0**（TEE 未实现） |

参数：`N_HART`（默认 1，≤256）、`N_SRC`（默认 **1024**，≤1024 且按 32 对齐，A-22）、
`PLIC_BASE`/`PLIC_SIZE`（默认 **0x0C00_0000 / 4 MiB**）、`CLINT_BASE`/`CLINT_SIZE`
（默认 **`0x0200_0000`**/64 KiB）`@spec-ref rtl/pic/openpif_pic_top.sv:51-54`。默认基址与 core 的 PMA NC 窗口、`verification/tb/vcs/**` 的
TB 模型取同一组地址；SoC 集成按 A-19 取 `pad_cpu_apb_base` 与 `+0x0400_0000`。

### 1.2 `openpif_plic` / `openpif_clint`

两者共用一条内部寄存器总线（由 top 从 APB 访问相导出）：

| 信号 | 位宽 | 说明 |
|---|---|---|
| `i_wr` | 1 | 写选通（访问相 & `pwrite`，`acc_first` 去重） |
| `i_rd` | 1 | 读选通（访问相 & `!pwrite`）；**PLIC 的 claim 副作用在此刻发生** |
| `i_off` | 27 / 16 | 窗口内字节偏移 |
| `i_priv` | 2 | 已译码的特权 |
| `i_wdata` / `o_rdata` | 32 | |
| `o_err` | 1 | 权限/对齐违规（窗口外由 top 判） |

## 2 寄存器表（as-built）

### 2.1 PLIC（`PLIC_BASE + 偏移`，§1.4/§1.5）

| 偏移 | 名称 | 访问 | 复位 | 说明 |
|---|---|---|---|---|
| `0x000000 + 4*id` | `PLIC_PRIO[id]` | R/W | 0 | 5 bit；`id=0` 保留，读 0、写忽略；0 = 该源无效 |
| `0x001000 + 4*w` | `PLIC_IP[w]` | R / W1C | 0 | `w < ceil(N_SRC/32)`；bit0 恒 0；写 1 清脉冲锁存（电平源跟随电平） |
| `0x002000 + 0x80*c` | `PLIC_IE[c]` | R/W | 0 | `c = 2*hart + half`（half 0=M / 1=S）；32 个字，`w < ceil(N_SRC/32)` |
| `0x01FFFC` | `PLIC_CTRL` | R/W(M) | `S_PER=1` | 仅 M 可访问（S/U 一律 `pslverr`） |
| `0x200000 + 0x2000*h + 0` | `PLIC_Hh_MTH` | R/W | 0 | 5 bit 阈值 |
| `0x200000 + 0x2000*h + 4` | `PLIC_Hh_MCLAIM` | R/W | 0 | 读 = claim（返回 ID，不保存）；写 = complete（不回写） |
| `0x201000 + 0x2000*h + 0` | `PLIC_Hh_STH` | R/W | 0 | |
| `0x201000 + 0x2000*h + 4` | `PLIC_Hh_SCLAIM` | R/W | 0 | |

`S_PER=0` 时 S 态只能访问 STH/SCLAIM；`S_PER=1` 时 S 态可访问除 `PLIC_CTRL` 外全部；
U 态全部拒绝。窗口内未实现的偏移读 0 / 写忽略、不报错（与 TB 模型一致）；
窗口外或非字对齐返回 `pslverr`。

### 2.2 CLINT（`CLINT_BASE + 偏移`，§1.1）

| 偏移 | 名称 | 访问 | 复位 | 说明 |
|---|---|---|---|---|
| `0x0000 + 4*h` | `MSIP[h]` | R/W(M) | 0 | bit0 有效，高位读 0 |
| `0x4000 + 8*h` / `+4` | `MTIMECMP[h]` L/H | R/W(M) | `0xFFFF_FFFF` | 64 bit；`mtime >= cmp` → `mt_int` |
| `0xBFF8` / `0xBFFC` | `MTIME` L/H | R | — | 取 `i_sys_cnt`；写忽略（只读，§1.1） |
| `0xC000 + 4*h` | `SSIP[h]` | R/W | 0 | bit0 有效；`ss_int = SSIP & CLINTEE` |
| `0xD000 + 8*h` / `+4` | `STIMECMP[h]` L/H | R/W | `0xFFFF_FFFF` | `st_int = (stime >= cmp) & CLINTEE & ~STCE` |
| `0xFFF8` / `0xFFFC` | `STIME` L/H | R | — | 与 MTIME 同源（系统只有一个 64 bit 计时器） |

S 态只能访问 `SSIP`/`STIMECMP`（§1.1），其余 `pslverr`；U 态全部拒绝。偏移 = 手册
低 16 位偏移（手册写作 `0x4000000 + …`，A-19 按寄存器偏移建模）。

## 3 仲裁、claim/complete 与门控（逐条对应 §1.3）

1. **挂起**：`pend[i] = (cfg[i] ? pulse_latch[i] : sync2[i]) & ~claimed[i]`，`pend[0] ≡ 0`。
   电平源在电平撤销时自动落挂；脉冲源由同步后的上升沿置锁存。
2. **候选**：`pend & IE[c] & (PRIO > TH[c])` 三者同时满足（§1.3）。
3. **裁决**：候选里取 `PRIO` 最大者，同 `PRIO` 取 ID 最小（§1.3/§1.5）。
4. **目标优先级**：M 目标（偶数 context）的 claim 先执行，S 目标随后；因 APB 单口串行，
   同一拍的 M/S 竞争不会出现，规则退化为「同一源只有第一个 claim 者得真实 ID」（§3.1 规则 4）。
5. **claim**：读 CLAIM → 返回 `best[c]`，同拍置 `claimed[best]`（屏蔽采样）并清脉冲锁存；
   读到 0 表示无有效请求。完成前重复读得 0 或下一个赢家。
6. **complete**：写 CLAIM → 只清 `claimed[id]`，**不更新** CLAIM 寄存器、不改变 ID 语义。
   电平源若仍保持会立刻重新挂起（ISR MUST 先清源）。
7. **门控输出**：`o_irq_{me,se}[h] = (best[2h/2h+1] != 0)`；CLINT 的四根见 §2.2。

## 4 与既有 TB 模型的一致性说明

对照对象：`verification/tb/vcs/openpif_boot_plic.sv`（boot smoke 的 PLIC + 电平源）、
`verification/tb/vcs/tb_official_mmio.sv`（official 的 PLIC + CLINT）。

| 项目 | TB 模型 | RTL（as-built） | 判定 |
|---|---|---|---|
| PLIC 寄存器偏移（PRIO/IP/IE/CTRL/TH/CLAIM） | 见两模型 | §2.1 逐项相同 | **一致** |
| 使能块排布（`0x2000 + 0x80*ctx`，M/S 各 32 字） | boot 模型 `EN_BASE+0x80*ctx` | 同 | **一致**（也等同手册 `MIE=0x2000+0x100*n`、`SIE=+0x80`） |
| 仲裁门控 `pend & IE & (prio > TH)` | 两模型相同 | 同 | **一致** |
| claim 读清挂起 | official：`pend &= ~bit`；boot：`claimed_q` 屏蔽 | 两者都做（清 IP + 屏蔽到 complete） | **一致**（RTL 是两者语义的并集 = 手册语义） |
| complete 写不回写 CLAIM、只解除屏蔽 | boot：`claimed_q` 清零；official：`claim_id<=0` | 只清 `claimed[id]` | **一致** |
| 同源多 hart 只有第一个 claim 成功 | —（模型无多 hart） | 全局 `claimed` | 手册语义，模型未覆盖 |
| 仲裁顺序 | 两模型只做「低 ID 优先」（不看 prio 大小） | prio 大者优先，同 prio 低 ID | 优先级**均等**（TB 用例写同一个 prio 或只挂一个源）时完全等价；prio 不同且多源同时挂起时以 RTL 为准 |
| PRIO 位宽 | 3 bit（official）/ 5 bit 存储但用例 ≤ 0xa（boot 用 5 bit `prio_q`） | 5 bit | 数值 ≤7 等价；≥8 时 RTL 保真（U-9） |
| `PLIC_IP` 写 | boot 忽略；official W1C | W1C | 取 official；电平源不受影响，boot 路径不写 IP |
| `PLIC_CTRL.S_PER` 复位 | boot 复位 1；official 不建模 | 1 | **一致**（Linux 在 S 态访问 IE/PRIO，MUST 为 1） |
| CLINT 寄存器偏移（msip/mtimecmp/mtime/ssip/stimecmp/stime） | official：`off[15:0]` 比较；boot 复用 official | §2.2（相对 `CLINT_BASE` 的低 16 位） | **偏移一致**；TB 用绝对地址低 16 位近似 = RTL 的「基址对齐到 64 KiB」特例 |
| `MTIME` 来源 | 模型内部每拍 +1，且允许软件写 | 只读，取 `i_sys_cnt` | **差异**：RTL 按 §1.2/A-25；SoC 以同频计数驱动 `i_sys_cnt` 时，软件观察到的行为与模型等价（除软件写 mtime 无效） |
| `MTIMECMP` 复位 | `0xFFFF_FFFF_FFFF_FFFF` | 同 | **一致** |
| CLINT 权限 | 模型不检查 | M 全权；S 仅 SSIP/STIMECMP；U 全拒 | **差异**（模型是 TB 侧直连，无 APB `pprot`）：越权在 RTL 返回 `pslverr` |
| `st_int` | official 只比较 `stimecmp`、不接 stip；boot 无 | `… & CLINTEE & ~STCE` | RTL 按 §1.2 双重条件 |

结论：**寄存器映射、门控与 claim-complete 语义与两个 TB 模型兼容**；差异集中在
「PRIO 位宽 5 bit」「MTIME 只读」「CLINT 权限检查」三处，均是规格优先于 TB 近似的
修正，且不影响现有 boot/official 用例的地址与读写序列（它们不触发这些差异路径）。

## 5 时序与拍数

| 操作 | 拍数（PIC 时钟） | 说明 |
|---|---|---|
| APB 写/读一次 | 2（setup + access） | 0 等待；`pready` 在 access 相为 1 |
| 寄存器写生效 | 1（access 相 posedge） | 读回在下一拍可见 |
| claim 副作用 | 0（同 access 相 posedge） | `acc_first` 去重，master 拉长 `penable` 不会重复 claim |
| PLIC 仲裁 | 0（纯组合） | `o_irq_*` 直接由寄存器/源状态组合产生 |
| 电平源 → `o_irq_*` | 2 + 1 | 2FF 同步 + 组合仲裁 |
| 脉冲源 → 锁存 | 2 + 1 | 2FF 后取上升沿（`sync2 & ~sync3`） |
| claim/complete → `o_irq_*` 变化 | 1 | 状态寄存 + 组合仲裁 |
| CLINT 计时器比较 | 0（组合比较 `i_sys_cnt`） | `mt_int`/`st_int` 随计数器当拍变化 |

## 6 验证

| 用例 | 覆盖 | 断言点 |
|---|---|---|
| T1 | 复位值 | PRIO/IP/IE/TH/CLAIM=0、S_PER=1、CMP=全 1、6 根中断为 0、`par_violation=0` |
| T2 | APB/权限 | 窗口外、非字对齐、U 态、S 态 CTRL 均 `pslverr`；`S_PER=0` 时 S 只能碰 CLAIM |
| T3 | 门控 | IE=0 / `prio == TH` / `prio=0` 均不请求；`prio > TH` 请求 |
| T4 | 仲裁 | 高 prio 先胜、同 prio 低 ID 先胜、prio=0 永不参与 |
| T5 | claim/complete | claim 清 IP、重复读 0、complete 后电平源重新挂起 |
| T6 | 多 hart | 同源两个 M 目标：第一个 claim 得 ID，另一个得 0；complete 后可再 claim |
| T7 | M 优先 | 同源同时使能 M/S 目标，M claim 拿到 ID |
| T8 | 脉冲源 | 上升沿锁存、claim 清锁存、无新沿不重触发、IP 的 W1C 不会凭空置位 |
| T9 | CLINT 软中断 | MSIP/SSIP bit0 与高位、每 hart 独立、SS 受 CLINTEE 门控、S 态权限 |
| T10 | CLINT 计时器 | `mtime < / == / > cmp` 三态、写大值撤销、MTIME 只读且取 `i_sys_cnt` |
| T11 | STIMECMP 门控 | `CLINTEE & ~STCE`；STIME 与 MTIME 同源 |
| T12 | 路由 | 6 根输出不串扰（PLIC→me/se、CLINT→ms/mt/ss/st） |
| T13 | 负向自检 | 比较器对错误期望必须判失配（防止断言恒通过） |

命令：`bash verification/tb/unit/run_pic_unit.sh`（Verilator 5.x，本机快检）；签核以 VCS 回归为准。
`bash utils/rtl_lint.sh --path rtl/pic --top openpif_pic_top` 为 0 warning / 0 error。

## 7 与 core 的接入（2026-11-13 as-built：参数化内部例化）

| PIC 输出 | core 输入（`openpif_core.sv` / `openpif_csr.sv`） | 说明 |
|---|---|---|
| `o_irq_me[h]` | `i_irq_meip` | PLIC M 目标 |
| `o_irq_se[h]` | `i_irq_seip` | PLIC S 目标 |
| `o_irq_ms[h]` | `i_irq_msip` | CLINT MSIP（mip.MSIP 只读副本） |
| `o_irq_mt[h]` | `i_irq_mtip` | CLINT MTIMECMP 比较 |
| `o_irq_ss[h]` | `i_irq_ssip` | CLINT SSIP & CLINTEE |
| `o_irq_st[h]` | `i_irq_stip` | CLINT STIMECMP & CLINTEE & ~STCE |

集成层 MUST 做 `clk_pic → clk_core` 的 2FF 同步（architecture.md §4「中断线两级同步」）；
本模块输出的 `i_clint_ee`/`i_stce` 也 MUST 从 core 域同步到 PIC 域。

### 7.1 as-built 取舍（二选一：**参数化内部例化**，默认关闭）

`openpif_core` 新增参数 `USE_RTL_PIC`（默认 **0**）与 `PIC_MTIME_INTERNAL`（默认 0）：

| 配置 | 行为 | 用途 |
|---|---|---|
| `USE_RTL_PIC = 0`（默认） | **不**例化 PIC；`i_irq_*` 引脚直通 CSR（与 M2/M3 完全一致），APB 输出恒 0 | 既有 harness/官方 TB（TB 侧 PLIC/CLINT 模型）、29 例回归逐拍不变；新增端口全部带默认值，命名例化不接也不会 X 传播 |
| `USE_RTL_PIC = 1` | 内部例化 `openpif_pic_top`（`N_HART=1`、`N_SRC=32`、PLIC `0x0C00_0000` / CLINT `0x0200_0000`）；**`openpif_soc` 默认 `N_SRC=1024`** `@spec-ref rtl/soc/openpif_soc.sv:40-43`；6 路中断经 **2FF** 后进 CSR | 单核自包含（TB/小 SoC）或 cluster 前的身验证 |
| `PIC_MTIME_INTERNAL = 1` | CLINT 的 `mtime` 用核内自由运行 64 bit 计数器（`clk` 域） | TB 自包含；SoC 里应由统一计数器驱动 `i_pic_sys_cnt` |

- **时钟域**：核内例化时 PIC 与 core 同处 `clk`；2FF 只是把「中断线两级同步」的契约
  在 RTL 里显式化（延迟 2 拍，中断是电平语义，不影响正确性）。独立 `clk_pic` 的 SoC
  由 cluster 层例化 PIC 并保留同一套 2FF。
- **`i_clint_ee`**：`mxstatus.CLINTEE` 的位号仍是 UNKNOWN（`csr.md` U-1），as-built
  接 **恒 1**（与两个 TB 模型一致：`STCE=0` 时 S 计时器/软中断可用）；`i_stce` 已由
  `menvcfg.STCE`（bit63，`csr.md` 已确定）直连 CSR 输出 `o_menvcfg_stce`。
- **`o_par_violation`**：TEE 未实现，例化处悬空（文件头 caution 1）。
- **`i_plic_src` 极性/同步**：PLIC 内部已做 2FF（集成手册 §7.1）；`i_sys_cnt` 由集成层
  同步，本模块不再同步。
- 未接：`cluster` 层多 hart 切片与 `cluasterx_*` 端口复制（§8 UNKNOWN），本核只接 1 hart。

### 7.2 核级验证（`USE_RTL_PIC=1`）as-built

**缺口**：`USE_RTL_PIC` 默认 0，§6 的 T1–T13 只是 PIC **单元**级 TB
（`verification/tb/unit/run_pic_unit.sh`，不例化核）；「核内例化 PIC + 从核顶层 APB 从口驱动 +
中断进 CSR」这条整体路径此前**没有任何核级/系统级用例**跑过。

**补口**：`verification/testcases/directed/m3_pic_core/`（README 在同目录），DUT 配置
`openpif_core #(.USE_RTL_PIC(1), .PIC_MTIME_INTERNAL(0))`。

| 项 | as-built |
|---|---|
| 选择方式 | 用例目录的 `top` 文件 = `openpif_core_pic`。Verilator 走 `-GUSE_RTL_PIC=1 -GPIC_MTIME_INTERNAL=0` + harness `--pic`；VCS 走 `verification/tb/vcs/tb_openpif_core_pic.sv`（直接以参数例化）。默认 top（`openpif_core`/`openpif_cluster`）行为未变 |
| APB 主 | 核没有 APB 主口 ⇒ TB 扮演集群 `ciu_pic_*` 的最小等价物：软件把 APB 访问写进 NC 窗口邮箱（`0x8000_2800`），TB 发真 APB 事务并回写读数据/`pslverr`。**不截获 dmem**，断言点全在真 RTL 上 |
| mtime | `PIC_MTIME_INTERNAL=0`，由 TB 计数器经 `i_pic_sys_cnt` 给出；与 `time` CSR 同源（核内 `core_mtime = pic_mtime`） |
| 断言路径 | ① CLINT：MTIMECMP 写后 `mip.MTIP` 由 0→1→0，`mie.MTIE` 后进 `mtvec`、`mcause=0x8000_0000_0007`、handler 清比较器后 `mret`；② PLIC：`i_pic_src[1]` 拉高 → `mip.MEIP`、`mcause=0x8000_0000_000B`、claim=1、二次 claim=0（源被屏蔽）、撤源+complete 后 MEIP 回落 |
| 结果 | Verilator 与 VCS 双口径 `PASS` + signature `MATCH`（cycles 11330）；负向自检见用例 README（丢弃 MTIMECMP 写 → `FAILCODE 3`；丢弃 `i_pic_src` → `FAILCODE 10`） |
| golden | 首版由 RTL 产物固化：ISS 不建模 PLIC/CLINT 的 MMIO，也没有 APB 主口，无法执行该用例；判据 = 程序内协议自检 |

**已知观察（未就地改 RTL，已上报）**：

1. VCS 4-state 下 `mip` 的 **SEIP（bit 9）** 读回 X（Verilator 2-state 显示 0）。
   读取点 `rtl/core/openpif_csr.sv:335-337`（`mip_ext = {… i_irq_seip …}`、`mip_eff`），
   上传链路 `rtl/core/openpif_core.sv:4099`（`core_irq_seip = sync_se[1]`）←
   `rtl/pic/openpif_pic_top.sv:151` ← `rtl/pic/openpif_plic.sv:172`
   （`o_irq_se[g] = (best[2g+1] != 0)`）。VCS 探针显示同一时刻 `o_irq_me=0`、
   PLIC 内部 `best[0..1]/en_q/th_q/pend` 全 0，但 `o_irq_se` 仍为 X：
   精确到门的根因需要 FSDB 波形，暂记为 RTL X 传播待办（不影响本用例判据，
   因为 `mip.SEIP` 未参与断言，`SEIE=0` 时 `pending` 被 `& mie` 掩掉）。
2. 个别 `lw` 结果的高 16 位同源带 X；用例的签名只固化低 8 位（值域 0..7），
   完整 32 位值仍由程序内 `bne` 断言。
3. `mxstatus.CLINTEE`（`csr.md` U-1）在例化处恒接 1；**本用例不依赖它** ——
   只走 M 态 `MTIP`/`MEIP`，CLINTEE 仅门控 S 态 `SSIP`/`STIMECMP` 输出。


## 8 UNKNOWN 与未实现

| 编号 | 内容 | 现状 |
|---|---|---|
| PIC-U1 | 多 cluster 的 `clusterx_pic_*` 端口复制与 `pic_sync` 跨域单元 | 未实现：本波单 APB 口；多 cluster 由 cluster 层例化多份并按 hart 区间切片输出 |
| PIC-U2（**2026-11-15 关闭**，A-223） | S 态访问 SSIP/STIMECMP 的「只能访问自己 hart」限制 | 已实现：`openpif_clint.i_req_hart`（`openpif_pic_top` 透传，core 内接 `8'(i_hart_id)`），非本 hart 访问按 APB pslverr 拒绝；TB `tb_openpif_pic` T9b 覆盖。以下为关闭前口径：手册未细分；RTL 允许任意 hart（APB 端口不带 hart_id） |
| PIC-U3 | `PLIC_CLAIM` 位宽（U-11，图 10.13 OCR 为 `[9:0]`） | 取 `IDW = clog2(N_SRC+1) ≤ 11`，默认 `N_SRC=32` 时 6 bit，读高位补 0 |
| PIC-U4 | `pad_pic_plic_int_cfg` 的运行时改动 | RTL 允许，但改动瞬间可能漏/重捕一个脉冲；SoC MUST 接常值或先同步（集成手册 §7.1） |
| PIC-U5 | TEE/Zone 分组与 `o_par_violation` | 未实现（恒 0），留待 TEE 波次 |
| PIC-U6 | PLIC 窗口尺寸（手册「64 MB」vs 低 27 位映射） | A-19：取 4 MiB 默认参数（覆盖 512 context 的 `0x200000 + 0x2000*512`），可参数放大 |
| PIC-U7 | 中断延迟与仲裁流水级数（U-8） | 组合仲裁，0 级；手册未规定 |

## 9 实现取舍（【设计选择】）

1. **5 bit PRIO / 5 bit TH**：按 §1.5 与 U-9，不用 TB 的 3 bit。
2. **`claimed` 全局、非法按目标**：实现「同一源 claim→complete 之间屏蔽」，天然满足
   多 hart 只在第一个 claim 者得 ID（§3.1 规则 4）；complete 用 claim 得到的 ID。
3. **电平源挂起跟随电平**（不额外锁存）：`IP` 读值 = 电平 & ~claimed；complete 后电平仍高
   立即重挂，符合真 PLIC 语义。
4. **`acc_first` 去重**：APB 访问相的 claim 副作用只在第一拍发生，避免 master 拉长
   `penable` 时重复 claim。
5. **CLINT 只读 MTIME/STIME**：按 §1.1/§1.2（A-25），不实现软件写 mtime。
6. **CLINT 窗口按 64 KiB、寄存器取手册低 16 位偏移**：`MSIP 0x0000 / MTIMECMP 0x4000 /
   MTIME 0xBFF8 / SSIP 0xC000 / STIMECMP 0xD000 / STIME 0xFFF8`，与 TB 模型偏移一致。
   默认基址取 `0x4004_0000`（与 TB 模型和 core 的 PMA NC 窗口同基址），此时 MSIP 区与
   窗口重叠，但 `MTIMECMP`（`+0x4000`）落在 core 当前 4 KiB PMA 窗口
   `0x4004_0000..0x4004_0FFF` 之外——集成时 core owner MUST 把该 NC 窗口扩到 64 KiB
   （`0x4004_0000..0x4004_FFFF`），否则软件只能访问 `MSIP`。
7. **窗口内未实现偏移读 0 / 写忽略、不报 `pslverr`**：与 TB 模型一致，只有窗口外/对齐/
   权限违规才报错（U-10）。

---

## 10 需求表（REQ）

> 编号：本文件占用 `REQ-PIC-*` 与 `AC-PIC-*` 两个族（与 `mas_backend.md` 的 `REQ-BE-*` /
> `AC-CSR-*`/`AC-CL-*` 及 `mas_cluster.md` 的 `REQ-CLU-*`/`AC-CLU-*` 不重号）。
> 一条 REQ = 一条可独立验证的能力断言。「内容」列取自 §1–§5 的 as-built 描述与 §2 的
> 寄存器表。手册未定义、未实现的项（§8 的 PIC-U1…U7 等）不进本表，见 §11 末尾的
> 「未决（不进 REQ）」。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-PIC-PICTOP-01` | 单 APB 从口的 3 相协议：`pready = psel & penable`（0 等待），读数据在访问相组合给出，写/读各 2 拍完成；寄存器写在我访问相 posedge 生效、下一拍可读回 | PICTOP | `AC-PIC-01` |
| `REQ-PIC-PICTOP-02` | 双窗口译码：`PLIC_BASE..+PLIC_SIZE`（默认 `0xB000_0000`/4 MiB）与 `CLINT_BASE..+CLINT_SIZE`（默认 `0x4004_0000`/64 KiB）参数化；落在窗口内且字对齐的访问被转发给对应子模块，其余情形不产生子模块访问 | PICTOP | `AC-PIC-02` |
| `REQ-PIC-PICTOP-03` | `pslverr` 判据：窗口外、非字对齐、越权三类返回 `pslverr`；窗口内未实现的偏移读 0 / 写忽略且**不**报错 | PICTOP | `AC-PIC-03` |
| `REQ-PIC-PICTOP-04` | `pprot` 特权译码：`2'b11`→M、`2'b01`→S、其余→U，译码结果作为子模块的唯一权限依据 | PICTOP | `AC-PIC-04` |
| `REQ-PIC-PICTOP-05` | 参数化与汇聚：`N_HART`（默认 1，≤256）、`N_SRC`（默认 32，≤1024 且按 32 对齐）可配；每 hart 输出 6 根中断（PLIC→`{me,se}`、CLINT→`{ms,mt,ss,st}`），hart 之间与类别之间不串扰 | PICTOP | `AC-PIC-05` |
| `REQ-PIC-PICTOP-06` | 核内例化开关：`USE_RTL_PIC=0`（默认）时不例化 PIC、`i_irq_*` 引脚直通 CSR（与 M2/M3 逐拍一致、APB 输出恒 0）；`USE_RTL_PIC=1` 时内部例化 `openpif_pic_top` 并经 2FF 送 CSR；`PIC_MTIME_INTERNAL` 选择 `mtime` 取自核内计数器还是 `i_pic_sys_cnt` | PICTOP | `AC-PIC-06` |
| `REQ-PIC-PLIC-01` | PLIC 寄存器面：`PRIO` 5 bit（`id=0` 保留：读 0、写忽略、0 表示该源无效）、`IP` W1C 且 bit0 恒 0、`IE` 按 `c=2*hart+half` 排布（32 字/context）、`TH` 5 bit、`CLAIM` 读=claim/写=complete、`CTRL.S_PER` 复位 1 且仅 M 可访问 | PLIC | `AC-PIC-07` |
| `REQ-PIC-PLIC-02` | 权限矩阵：`S_PER=0` 时 S 态只能访问 `STH`/`SCLAIM`；`S_PER=1` 时 S 态可访问除 `PLIC_CTRL` 外全部；U 态一律 `pslverr` | PLIC | `AC-PIC-08` |
| `REQ-PIC-PLIC-03` | 挂起判据：`pend[i] = (cfg[i] ? pulse_latch[i] : sync2[i]) & ~claimed[i]`，`pend[0] ≡ 0`；电平源随电平撤销自动落挂 | PLIC | `AC-PIC-09` |
| `REQ-PIC-PLIC-04` | 候选与裁决：候选 = `pend & IE[c] & (PRIO > TH[c])` 三者同时满足；裁决取 `PRIO` 最大者、同 `PRIO` 取 ID 最小；`PRIO=0` 的源永不参与 | PLIC | `AC-PIC-10` |
| `REQ-PIC-PLIC-05` | claim 语义：读 `CLAIM` 返回当前赢家并在同拍置 `claimed[id]`、清脉冲锁存；无有效请求返回 0；`acc_first` 去重使 master 拉长 `penable` 也只 claim 一次 | PLIC | `AC-PIC-11` |
| `REQ-PIC-PLIC-06` | complete 语义：写 `CLAIM` 只清 `claimed[id]`，**不改** CLAIM 寄存器、不改变 ID 语义；电平源仍保持时立即重新挂起 | PLIC | `AC-PIC-12` |
| `REQ-PIC-PLIC-07` | 多 hart / 多目标：同一源在 claim→complete 之间对其它目标返回 0（只有第一个 claim 者得真实 ID，全局 `claimed` 实现）；M 目标（偶数 context）的 claim 先于 S 目标 | PLIC | `AC-PIC-13` |
| `REQ-PIC-PLIC-08` | 源网关：`i_plic_src_cfg` 逐源选择电平/脉冲；源先 2FF 同步到 PIC 域；脉冲源由同步后的上升沿锁存；`IP` 的 W1C 不得凭空置位 | PLIC | `AC-PIC-14` |
| `REQ-PIC-PLIC-09` | 中断输出为组合电平：`o_irq_{me,se}[h] = (best[2h/2h+1] != 0)`，仲裁 0 拍、电平源到输出 3 拍、claim/complete 后 1 拍变化 | PLIC | `AC-PIC-15` |
| `REQ-PIC-CLINT-01` | 软中断阵列：`MSIP[h]`/`SSIP[h]` 每 hart 独立、bit0 有效、高位读 0 | CLINT | `AC-PIC-16` |
| `REQ-PIC-CLINT-02` | 64 bit 比较器：`MTIMECMP[h]`/`STIMECMP[h]` 为 64 bit（L/H 两次 32 bit 访问），`mtime >= cmp` 时 `mt_int` 有效；写一个更大的比较值使中断撤销 | CLINT | `AC-PIC-17` |
| `REQ-PIC-CLINT-03` | 计时器来源：`MTIME`/`STIME` 只读、取 `i_sys_cnt`，写忽略；`mtime` 与 `stime` 同源（系统只有一个 64 bit 计数器） | CLINT | `AC-PIC-18` |
| `REQ-PIC-CLINT-04` | S 态门控：`ss_int = SSIP & CLINTEE`，`st_int = (stime >= stimecmp) & CLINTEE & ~STCE`；`mt_int`/`ms_int` 不受 `CLINTEE` 门控 | CLINT | `AC-PIC-19` |
| `REQ-PIC-CLINT-05` | 复位值与权限：`MTIMECMP`/`STIMECMP` 复位全 1，`MSIP`/`SSIP`/`TH`/`CLAIM` 复位 0；M 态全权，S 态仅 `SSIP`/`STIMECMP`，U 态全拒（越权 `pslverr`） | CLINT | `AC-PIC-20` |
| `REQ-PIC-CLINT-06` | 窗口与偏移：CLINT 窗口 64 KiB，寄存器取手册低 16 位偏移（`MSIP 0x0000`、`MTIMECMP 0x4000`、`MTIME 0xBFF8`、`SSIP 0xC000`、`STIMECMP 0xD000`、`STIME 0xFFF8`，各 hart 按 `4*h` / `8*h` 步进） | CLINT | `AC-PIC-21` |

## 11 验收条件（AC）

> 「来源」列只引用本文已登记的手册出处（集成手册 §1.1–§1.5、§7.1–§7.5）或本文自身章节；
> 仅写在 §6 验证表里的判据记为 `MAS §6`。

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-PIC-01` | APB 时序 | 一次读写各 2 拍（setup+access），`pready` 在 access 相为 1；写后下一拍读回新值 | 集成手册 §7.2、MAS §5 |
| `AC-PIC-02` | 窗口译码 | 窗口首/末字地址命中、越界一字节不命中；PLIC 与 CLINT 两个基址参数改为非默认值后仍命中对应子模块 | 集成手册 §1.1/§1.4、MAS §1.1 |
| `AC-PIC-03` | `pslverr` 三类与吸收 | 窗口外、`paddr[1:0]!=0`、越权各返回 `pslverr`；窗口内未实现偏移读回 0、写不改变任何状态且 `pslverr=0` | 集成手册 §1.4/§1.5、MAS §2.1 |
| `AC-PIC-04` | `pprot` 译码 | `pprot=2'b11/2'b01/2'b00/2'b10` 分别按 M/S/U/U 处理（U 的两种编码都拒绝 `PLIC_CTRL`） | 集成手册 §7.2、MAS §1.1 |
| `AC-PIC-05` | 参数化与不串扰 | `N_HART=2`/`N_SRC=64` 下，`i_plic_src[33]` 只影响 hart1 的 `o_irq_me/se`，其余 hart/类别输出保持 0 | 集成手册 §1.4、MAS §1.1 |
| `AC-PIC-06` | 核级例化开关 | `USE_RTL_PIC=0`：CSR 的中断输入等于引脚、APB 输出恒 0，既有 29 例逐拍不变；`USE_RTL_PIC=1`：从核顶层 APB 从口写 `MTIMECMP`/置 `i_pic_src` 后 `mip.MTIP`/`MEIP` 变化，6 路经 2FF（延迟 2 拍） | MAS §7、MAS §7.2（`m3_pic_core` 双口径 PASS + MATCH） |
| `AC-PIC-07` | PLIC 寄存器面 | 逐个偏移读写：`PRIO[0]` 读 0/写忽略、`IP` 写 1 清位且 bit0 恒 0、`IE` 第 `c=2h+half` 块可读写、`TH` 只低 5 bit 生效、`CLAIM` 读有副作用/写无回写 | 集成手册 §1.4（PLIC 寄存器表）、MAS §2.1 |
| `AC-PIC-08` | 权限矩阵 | `S_PER=0` 时 S 态访问 `IE`/`PRIO` 返回 `pslverr`、访问 `SCLAIM` 成功；`S_PER=1` 时 S 态访问 `IE` 成功、访问 `PLIC_CTRL` 仍 `pslverr`；U 态全部 `pslverr` | 集成手册 §1.4/§1.5、MAS §2.1 |
| `AC-PIC-09` | 挂起判据 | 电平源拉高 → `IP` 置位，撤高 → 自动清除；脉冲源一个脉冲 → `IP` 保持到 claim；`pend[0]` 恒 0 | 集成手册 §1.3、MAS §3 第 1 条 |
| `AC-PIC-10` | 三条件与裁决顺序 | `IE=0`、`prio == TH`、`prio = 0` 三种情形均不产生中断；两源同时挂起时 `prio` 大者先赢，`prio` 相等时 ID 小者先赢 | 集成手册 §1.3/§1.5、MAS §3 第 2–3 条 |
| `AC-PIC-11` | claim 副作用与去重 | 读 `CLAIM` 返回赢家 ID 且同拍屏蔽该源；再次读得 0；把 `penable` 拉长 3 拍只产生一次 claim（`IP` 不被二次清除） | 集成手册 §1.3、MAS §3 第 5 条、MAS §9 第 4 项 |
| `AC-PIC-12` | complete 语义 | 写 `CLAIM`（任意值）后该源可重新挂起；`CLAIM` 读回在写之后仍为 0（未被回写）；电平源仍高时 complete 后同一拍/下一拍重新可见 | 集成手册 §1.3、MAS §3 第 6 条 |
| `AC-PIC-13` | 多 hart / M 优先 | 同源在两个 M 目标同时使能：先 claim 者得 ID、另一者得 0；complete 后可再 claim；同源同时使能 M/S 目标时 M 的 claim 拿到 ID | 集成手册 §1.3、MAS §3 第 4 条、MAS §6 T6/T7 |
| `AC-PIC-14` | 源网关 | `cfg=0` 的电平源与 `cfg=1` 的脉冲源分别验证同步延迟 2 拍、上升沿锁存；无新脉冲时 `IP` 不重现；对 `IP` 写 1 不置位未挂起源 | 集成手册 §7.1、MAS §3 第 1 条、MAS §6 T8 |
| `AC-PIC-15` | 组合输出与延迟 | `o_irq_*` 在仲裁结果变化的同一拍变化（0 拍仲裁）；电平源拉高到输出高 = 3 拍；claim/complete 后 1 拍变化 | 集成手册 §1.3、MAS §5 |
| `AC-PIC-16` | 软中断 | 每 hart 的 `MSIP`/`SSIP` 写入只影响本 hart 的 `o_irq_ms/ss`；写高位读回 0 | 集成手册 §1.1、MAS §2.2 |
| `AC-PIC-17` | 比较器三态 | `mtime < cmp` → 0、`==` → 1、`>` → 1；写一个更大的 `cmp` 后中断撤销；L/H 两次写合成 64 bit 值正确 | 集成手册 §1.2、MAS §2.2 |
| `AC-PIC-18` | 计时器来源 | 改变 `i_sys_cnt` 后 `MTIME`/`STIME` 读值同步变化；对 `MTIME`/`STIME` 写操作无效果（读值不变）；同一时刻两者相等 | 集成手册 §1.1/§1.2、MAS §2.2、MAS §9 第 5 项 |
| `AC-PIC-19` | S 态门控 | `CLINTEE=0` 时 `SSIP=1` 与 `stime>=cmp` 均不产生 `ss`/`st`；`STCE=1` 时 `st` 被压掉、`ss` 不受影响；`ms`/`mt` 在 `CLINTEE=0` 时仍成立 | 集成手册 §1.2、MAS §2.2 |
| `AC-PIC-20` | 复位值与权限 | 复位后 `MTIMECMP/STIMECMP = 全 1`、其它可写寄存器 = 0、6 根中断 = 0；S 态访问 `MSIP`/`MTIMECMP` 返回 `pslverr`，访问 `SSIP`/`STIMECMP` 成功；U 态全 `pslverr` | 集成手册 §1.1、MAS §2.2、MAS §6 T1/T9 |
| `AC-PIC-21` | 窗口与偏移 | 以 `CLINT_BASE` 为基址访问 `+0xBFF8` 得到 MTIME 低字、`+0xBFFC` 得高字；`+0x4000+8*h` 为 hart h 的比较器；`+0x10000` 落在窗口外返回 `pslverr` | 集成手册 §1.1、MAS §2.2、MAS §9 第 6 项 |

### 未决（不进 REQ）

| 项 | 为什么不能成为需求 |
|---|---|
| PIC-U1 多 cluster 的 `clusterx_pic_*` 端口复制与 `pic_sync` 跨域单元（§8） | 未实现（本波单 APB 口）；无端口 ⇒ 无判据，多 cluster 由 cluster 层多份例化实现 |
| PIC-U2（**已关闭 2026-11-15**，A-223）S 态访问 `SSIP`/`STIMECMP` 的「只能访问自己 hart」限制（§8） | 已实现：`i_req_hart` 端口 + pslverr 拒绝；`tb_openpif_pic` T9b 覆盖（变异体可红） |
| PIC-U3 `PLIC_CLAIM` 位宽（图 10.13 OCR 为 `[9:0]`，§8） | 手册图形不可靠（OCR），现取 `IDW = clog2(N_SRC+1) ≤ 11`、高位补 0；位宽本身待图源确认，不作为判据 |
| PIC-U4 `pad_pic_plic_int_cfg` 的运行时改动（§8） | RTL 允许但改动瞬间可能漏/重捕一个脉冲；正确性依赖 SoC 接常值（集成手册 §7.1），非可验收的固定行为 |
| PIC-U5 TEE/Zone 分组与 `o_par_violation`（§8） | 未实现、恒 0；无来源即无判据，留待 TEE 波次 |
| PIC-U6 PLIC 窗口尺寸（手册「64 MB」vs 低 27 位映射，§8） | A-19 取 4 MiB 参数化，手册与实现口径不一致；只能约束「覆盖 512 context」，窗口上限不作为需求 |
| PIC-U7 中断延迟与仲裁流水级数（§8） | 组合仲裁 0 级，手册未规定级数；延迟已并入 `AC-PIC-15` 的可观测值，不再单列需求 |
| `i_clint_ee` 的来源（`mxstatus.CLINTEE` 位号未定，`csr.md` U-1，§7.1） | 位号 UNKNOWN、as-built 恒接 1；输入语义待 CSR 冻结后才能验收（当前只验「接 1 时的行为」，见 `AC-PIC-19`） |
| `mip.SEIP` 在 VCS 4-state 下读回 X（§7.2 已知观察 1） | RTL X 传播待办（需 FSDB 定位到门），现状无稳定判据；且本波用例不依赖 `SEIP`（`SEIE=0` 时被 `& mie` 掩掉） |
| `m3_pic_core` 的 golden 由 RTL 产物固化（§7.2） | ISS 不建模 PLIC/CLINT MMIO、无 APB 主口 ⇒ 该用例的判据是程序内协议自检而非独立参照模型；因此它不能作为「需求已被独立验证」的强证据，只作回归护栏 |
| 与 backend / cluster 的重叠关系 | 6 路中断按 (hart, 模式) 分发的顶层判据归 `AC-CL-03`（backend）与 `REQ-CLU-CLUSTER-03`（cluster 接线）；本文的 `REQ-PIC-PICTOP-05` 只约束 PIC **输出侧**的源→类别映射与 hart 间隔离，不重复验收顶层分发 |

