---
title: 参数与可配置项（params）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-13
audience: both
direction: both
tags: [spec, params, dft, pma, observation]
related_docs:
  - params.md
  - sram_list.md
  - memory_model.md
  - 变更记录.md
section_meta: []
---

# 参数与可配置项（as-built）

本文是 `rtl/common/openpif_params_pkg.sv`、`rtl/common/openpif_dft.sv`、
`rtl/common/openpif_obs.sv`、`rtl/common/openpif_pma_cfg.sv` 与
`rtl/common/openpif_sram_macro.sv` 的**参数契约/as-built 说明**：手册里哪些条目已
落成 RTL 参数、怎么改、改完拿什么证明没坏。

- 手册依据：`inputs_docs/user_manual_r3s1/` 表 1.1（PDF p30–31，可配置选项）、
  §7.4.4（L2 RAM 延时，表 7.2–7.4）、§12（地址空间属性）；
  `inputs_docs/integration_manual_r2s1/` 表 4.11（DFT，p46–48）/表 10.1（p78–79）、
  表 4.12/11.1（观测，p48–49/p80）、第十二章（SYSMAP，p81–82）、表 4.13（mem_cfg_in）。
- 缺口清单：`plan/manual_gap_audit/part-C.md` #13（DFT）、#15（可配置项）、
  #16（观测信号）、#17（Memory 替换配套）、#18（`l2cache_init_disable`/`mem_cfg_in`），
  `part-B.md` §1.2（L1/L2 几何）、§3（PMA 段属性）。
- 一键盘验：`verification/testcases/directed/m5_dft_cfg/run_m5_dft_cfg.sh`（§8）。

---

## 1. 两种「可配」通道（为什么不是一个参数搞定）

| 通道 | 用于 | 修改方式 | 为什么 |
|---|---|---|---|
| **编译宏** | 跨 block **位宽**（PA40/PA48、SV39/SV48）与几何（L1/L2 容量、PMP 项数、ECC/TEE） | `-DOPENPIF_PA48` 等（Verilator/VCS/DC `analyze -define` 同） | SV 的 `package` 不能被 `-G` 覆盖；位宽变更会改变几处模块**端口宽度**，必须在同一次编译里统一解析 |
| **模块参数** | L2 容量以外的块内参数（PMP 项数、L2 延时/ECC、观测阈值宽度、DFT 能力开关） | 顶层 `-G<name>=<value>`（Verilator）/`-pvalue+`（VCS），或例化时逐块传参 | 手册的配置项是「交付时选定」，参数化后同一份 RTL 可产出多套配置，且能被 elaboration 检查 |

两条通道的**默认值都等于 W0 现值**：不传任何宏/参数时，`params_pkg` 的每个常量
与引入本文之前**逐值相同**（因此按 `openpif_params_pkg` 头部的 caution 1，本次改动
**不需要**  的取值变更条目；新增的是「可选项」与派生量）。

---

## 2. 位宽与分页（编译宏）

| 项 | 参数 | 默认（W0） | 备选 | 宏 | 手册 |
|---|---|---|---|---|---|
| 物理地址宽度 | `PA_W` | 40 | 48 | `OPENPIF_PA48` | 表 1.1「Master Addr Width: PA40/PA48」 |
| MMU 模式 | `VA_W`/`SV48_EN` | 39 / 0 | 48 / 1 | `OPENPIF_SV48` | 表 1.1「MMU: SV39/SV48」 |
| 由此派生 | `VPN_W`、`PPN_W`、`PMP_ADDR_W`、`AXI_ADDR_W`、`L1I/D_TAG_W` | 27/28/38/40/28| 36/36/46/48/36 | — | 同上 |

- `PA48_EN`/`SV48_EN` 只是 `localparam bit`，供其它 block 在 `if` 里判断，不要当
  运行期信号。
- PA48 是「**同一份 RTL、换位宽重编译**」，不是运行期切换。
- **已知残余**（PA48 编译时才出现，PA40 默认配置 0 告警）：
  - `rtl/core/pkg/openpif_core_defs_pkg.sv` 的 `openpif_pma_so/nc/sh` 里还有
    `40'h…` 字面量参与 `PA_W` 宽比较 → 19 条 `WIDTHEXPAND`（属 PMA 常量实现的
    既有写法；新表 `SYSMAP_W0` 已用 `PA_W'(…)` 消除同类告警）；
  - `rtl/cache/openpif_l1d.sv` 7 条 `WIDTHEXPAND`、`rtl/core/openpif_core.sv` 1 条
    （PA48 下 tag/地址拼接）。
  这些归各自 block owner；PA48 作为交付项启用前 MUST 清零（脚本 §8 的
  `--full-lint` 之外，宏矩阵只检查 `common/` 与几何消费方的**新增**告警）。

## 3. 容量 / 项数（编译宏）

| 项 | 参数 | 默认 | 备选 | 宏 |
|---|---|---|---|---|
| L1I 容量 | `L1I_KB` → `L1I_SETS`/`L1I_SET_IDX_W`/`L1I_ALIAS_W` | 32K / 256 set / 8 / 2 | 64K / 512 / 9 / 3 | `OPENPIF_L1I_64K`（两者同时：`OPENPIF_L1_64K`） |
| L1D 容量 | `L1D_KB` → `L1D_SETS`/`L1D_SET_IDX_W`/`L1D_ALIAS_W` | 32K / 256 / 8 / 2 | 64K / 512 / 9 / 3 | `OPENPIF_L1D_64K` |
| L2 容量 | `L2_KB` → `L2_SETS`/`L2_SET_IDX_W` | 256K / 256 / 8 | 512K/1M/2M/4M/8M → 512/1024/2048/4096/8192 set | `OPENPIF_L2_512K`/`_1M`/`_2M`/`_4M`/`_8M` |
| PMP 项数 | `PMP_ENTRIES` | 16 | 8/32/64 | `OPENPIF_PMP_8`/`_32`/`_64` |
| ePMP | `EPMP_EN` | 1 | 0 | `OPENPIF_EPMP_OFF` |
| BTB 项数 | `BTB_ENTRIES` | 1024 | 2048 | （BPU 侧参数，见 `params_pkg` §4） |

`openpif_l1i`/`openpif_l1d` 的 `SETS`/`IDX_W`/`TAG_W`/`ALIASW` 全部由上面这些
localparam 推导（`localparam int SETS = L1D_SETS;` 等），因此**翻宏即可换几何，
不改 block RTL**。L1 64K 下别名位从 2 变 3（`L1I_ALIAS_W`），VIPT 别名处理的位宽
随之增大；`openpif_l1i` 内部按同式推导，无需额外改动。

---

### 3.4 L1 容量可配的**功能**证据（不只是能编译）

把 `OPENPIF_L1I_64K` / `OPENPIF_L1D_64K` 打开后，L1 的两处**计数逻辑**原来写死了
256-set 的假设，本轮已参数化（属 L1 block 内的一致性修正，owner 已收工）：

| 文件 | 原写法 | 现写法 | 64K 下的错误（已修） |
|---|---|---|---|
| `rtl/cache/openpif_l1i.sv` `cp_cnt`/`cp_cnt_d` | `logic [8:0]`、`9'(SETS)`、`9'd1` | `logic [IDX_W:0]`、`CP_CNT_W'(SETS)`、`+1'b1` | `9'(512)` 截断成 0 ⇒ `cp_op==2`（IPA 全 set 扫描）永不执行 |
| `rtl/cache/openpif_l1i.sv` `cp_blk` | `logic [3:0]`、`4'd15` | `logic [BLK_W-1:0]`、`BLK_W'(BLK_N-1)` | 整表失效只扫前 256 个 set（后 256 个残留 valid） |
| `verification/tb/unit/tb_openpif_l1i.sv` T9 注入 set | 字面量 `8'h80`/`8'h81` | 由 PA 与 `L1I_SETS` 推导 | 64K 下后门打到错的 set（假红） |
| `verification/tb/unit/tb_openpif_l1d.sv` 复位等待 | `repeat (300)` | `repeat (L1D_SETS + 44)` | 64K 下（512 set）假超时 |

验证（`run_m5_dft_cfg.sh` 的 step 2b 已含）：

```
tb_openpif_l1i 32K: RESULT PASS (816 cycles)      tb_openpif_l1i 64K: RESULT PASS (1088 cycles)
tb_openpif_l1d 32K: RESULT PASS (3106 cycles)     tb_openpif_l1d 64K: RESULT PASS (5410 cycles)
```

> 也就是说 L1 32K/64K 是**跑过功能用例**的配置，不是「只过编译」。L2 容量
> （512K–8M）与 PMP 8/32/64 目前只有 elaboration 证据（0 error / 0 warning）
> —— L2 的 set 数变化目前没有对应单元 TB 覆盖，PMP 的表项数由 `tb_m5_cfg`
> 的真实 `openpif_pmp` 实例覆盖（末表项鉴权在 8/16/32/64 下都验证）。

### 3.6 PMP 项数：**核级已参数化**（8/16/32/64）

| 层 | 状态 |
|---|---|
| `params_pkg::PMP_ENTRIES`（宏 `OPENPIF_PMP_8/32/64`） | ✅ 已就位 |
| `openpif_pmp`（鉴权阵列） | ✅ 完全参数化（`cfg_i`/`addr_i`/`locked_o` 位宽随 `PMP_ENTRIES`）；`tb_m5_cfg` 在 8/16/32/64 下用**末表项**（index `PMP_ENTRIES-1`）做 S/U/M 三态鉴权，全 PASS |
| `openpif_mmu`（`PMP_ENTRIES` 参数透传） | ✅ 已就位 |
| `openpif_csr`（PMP CSR 文件） | ✅ 参数化（A-209）：`pmpcfg_q[PMP_ENTRIES/8]`（每字 8 项）+ `pmpaddr_q[PMP_ENTRIES]`；`f_is_pmpcfg/f_is_pmpaddr` 按有效表项数译码，超出实现集 → **读写都报 cause 2（A-217）** |
| `openpif_core`（连线） | ✅ `csr_mmu_pmpcfg[PMP_ENTRIES*8-1:0]`、`csr_mmu_pmpaddr[PMP_ENTRIES*(PA_W-2)-1:0]`、`pmp_*_locked[PMP_ENTRIES-1:0]` |

CSR 编址：`pmpcfg` = `CSR_PMPCFG0 + 2*i`（i < `PMP_ENTRIES/8`，即 8 项=1 个、
16 项=2 个、32 项=4 个、64 项=8 个）；`pmpaddr` = 0x3B0 + i（**下标 = 地址 − 0x3B0**，
不是按 16 项分页），按有效表项数截断。

核级证据：`utils/rtl_lint.sh` 在默认(16)/`-DOPENPIF_PMP_8`/`-DOPENPIF_PMP_32`/
`-DOPENPIF_PMP_64` 四档均 **0 warning / 0 error**（原 4 条 WIDTHEXPAND/WIDTHTRUNC
已消失）；`m1_boot`/`m3_mem` PASS+MATCH（16 项时逐位等价）。

> `-G PMP_ENTRIES=8/64` 的覆盖率入口仍是 `verification/testcases/directed/m5_dft_cfg/cfg/m5_cfg_top.sv`
> （宏选择），核级 lint 用同一组宏验证。

### 3.5 校验与安全开关的生效时点（ECC/Parity/TEE）

| 常量 | 默认 | 消费方现状 |
|---|---|---|
| `ECC_L1I_EN`（Parity） | 1 | **已生效**：`openpif_l1i` 的阵列 `CHK_MODE=1` + `l1i_err_*` 上报（T9 用例） |
| `ECC_L1D_EN`（SEC-DED） | 1 | **已生效**：`openpif_l1d` 的 `CHK_MODE=2` + `resp_err`/`l1d_err_*`（RAMID 2/3） |
| `ECC_JTLB_EN`（奇偶） | 1 | **已生效**：`openpif_mmu` 的 jTLB 奇偶（`mmu_ram_err_*`；MCER/SCER 可查仍未接，见 part-B §1.2） |
| `ECC_L2_EN`（SEC-DED） | 1 | **只是声明**（另见 `ECC_L2_IMPL=0`）：`rtl/l2/` 内 `rg 'openpif_ecc\|CHK_MODE'` 零命中、`l2_csr_irq_ecc` 是 A-104 的死 0 ⇒ 真正的消费方是 C2-2 的 **S7（SECDED，owner `CohC2`）**；S7 会把 L2 DATA 行宽 512→576、TAG 28→36，届时 `L2_*_LAT`/`L2_*_SETUP_FLOP` 的行时序推导 MUST 重算 |
| `TEE_EN` | 0 | **只是开关声明**：TEE（`pad_cpu_mdbgen`/`zdbgen`/`zoneid`/`par_violation`）在 `spec/ip/scope.md` §3 未纳入实现；宏 `OPENPIF_TEE_EN` 只影响 `openpif_cfg_t.tee_en` 与宏矩阵能否编译 |

> 也就是说：`ECC_L2_EN` 目前只影响「声明 + 宏矩阵能否编译」，**不影响任何功能行为**；
> 文档与门禁都不得把它当作「L2 ECC 已实现」的证据。
>
> **配置意图 vs 实现状态**（2026-11-13，`PrefetchL2` 提出、本轮落定）：
> `ECC_L2_EN` 是「想要 ECC」，`ECC_L2_IMPL`（默认 **0**）是「ECC 真的实现了」。
> 任何**运行期可见**的寄存器位（`MCCR2.ECCEN` 等）MUST 镜像
> `ECC_L2_EN && ECC_L2_IMPL`，否则软件会误判校验已激活。S7 落地后把
> `ECC_L2_IMPL` 置 1 并同步本节。

---

## 4. SYSMAP 地址属性（8 段表 + NC 窗口 + shareable）

### 4.1 表结构与默认值

`openpif_params_pkg` 新增：

```systemverilog
typedef struct packed {
  logic [PA_W-1:0] base;   // 段上限（不含），4KB 对齐 = sysmap.h 的高 (PA_W-12) 位
  logic            c;      // 可高缓（图 12.1 的 C）
  logic            so;     // 强序 / Device（图 12.1 的 SO）
} openpif_sysmap_seg_t;

typedef struct packed { logic [PA_W-1:0] lo; logic [PA_W-1:0] hi; } openpif_pma_range_t;
```

`SYSMAP_W0[8]`（**逐值 = 改动前 `openpif_core_defs_pkg::openpif_pma_so()` 的 if/else 字面量**）：

| 段 | 区间 | SO | C | FLG `{SO,C}` | 原 RTL 写法 |
|---|---|---|---|---|---|
| 0 | `0x0_0000_0000` – `0x0_0100_0000` | 0 | 1 | `01` | `pa < 40'h00_0100_0000` |
| 1 | `0x0_0100_0000` – `0x0_0200_0000` | 1 | 0 | `10` | `< 40'h00_0200_0000` |
| 2 | `0x0_0200_0000` – `0x0_8000_0000` | 1 | 0 | `10` | `< 40'h00_8000_0000` |
| 3 | `0x0_8000_0000` – `0x0_B000_0000` | 0 | 1 | `01` | `< 40'h00_B000_0000` |
| 4 | `0x0_B000_0000` – `0x0_FFFF_F000` | 1 | 0 | `10` | `< 40'h00_FFFF_F000` |
| 5 | `0x0_FFFF_F000` – `0x40_0000_0000` | 0 | 1 | `01` | `< 40'h40_0000_0000` |
| 6 | `0x40_0000_0000` – `0x50_0000_0000` | 1 | 0 | `10` | `< 40'h50_0000_0000` |
| 7 | `0x50_0000_0000` – `0xFF_FFFF_F000` | 0 | 1 | `01` | else 分支 |
| 段外 | `0xFF_FFFF_F000` – `2^PA_W` | 0 | 1 | `01` | 默认 cacheable（INT §12 原文） |

`SYSMAP_NC_W0[7]`（不可缓存但可访问的窗口，**闭区间**，= 原 `openpif_pma_nc()` 的 ①–⑦）：

| # | 区间 | 用途 |
|---|---|---|
| ① | `0x8000_1000` – `0x8000_2FFF` | signature / tohost（A-121） |
| ② | `0x01FF_FFF0` – `0x01FF_FFFF` | 厂商 printf（A-131） |
| ③ | `0xB000_0000` – `0xB03F_FFFF` | PLIC（4 MiB，含 context claim） |
| ④ | `0x4004_0000` – `0x4004_FFFF` | CLINT（64 KiB，含 `mtimecmp`） |
| ⑤ | `0x1001_0000` – `0x1001_FFFF` | APB 定时器 |
| ⑥ | `0x1F00_5000` – `0x1F00_5FFF` | DM program buffer |
| ⑦ | `0x0800_0000` – `0x08FF_FFFF` | APB 哑写窗口（A-147） |

shareable 区间 = `[SHARE_BASE, SHARE_END) = [0x8000_0000, 0x8800_0000)`（A-154）。

### 4.2 解码函数与端口

- 纯函数（包内）：`openpif_sysmap_so(pa, tab)` / `openpif_sysmap_c` /
  `openpif_sysmap_flg` / `openpif_pma_nc_tab(pa, wins, tab)` / `openpif_pma_sh_tab(pa, lo, hi)`。
- 端口：`rtl/common/openpif_pma_cfg.sv` 的 **`openpif_pma_cfg`**——输入 `pa_i`，输出
  `so_o`/`c_o`/`nc_o`/`sh_o`/`flg_o`，表通过 `SEG_TAB`/`NC_TAB`/`SH_LO`/`SH_HI`
  参数注入（默认 = W0）。
- 语义与既有实现**逐字对应**：`nc_o = 命中任一 NC 窗口 || so_o`（原
  `pma_nc()` 的窗口 ⑧「全部 SO 段」）；「设备拦截」判据仍是 `so_o && !nc_o`。

### 4.3 等价性证据

`verification/testcases/directed/m5_dft_cfg/tb_m5_pma.sv` 对 `openpif_pma_cfg` 端口与
`openpif_core_defs_pkg::openpif_pma_so/nc/sh()` **逐点比对**：

- 1 448 664 个地址点（PA40）/ 1 448 665（PA48），**0 不一致**；
- 点集 = 8 段边界 ±1/±4KB + 7 个 NC 窗口 lo/hi ±1 + SHARE 边界 ±1 +
  低 4 GiB 全 4KB 步进（1 048 576 点）+ 全 PA 空间伪随机 40 万点；
- 另验证「换表生效」（段 0/段 3 改 Device 后端口跟随）、`flg_o == {so_o,c_o}`、
  表合法性机检 `openpif_sysmap_valid()`（升序/4KB 对齐/FLG≠`2'b11`/窗口方向）。

### 4.4 未决口径（沿用既有假设）

- `U-SM-1`：段外默认 **cacheable**（INT §12 原文），与 R3S1 UM §6.1.1「段外默认
  Device」的表述不同；RTL 沿既有行为，此处不改语义（`memory_model.md` M-U1）。
- `U-SM-2`：FLG 位序按 `{SO, C}` 推定（图 12.1 未标注位号，`memory_model.md` M-U3）。

---

## 5. DFT 集成（`openpif_dft` + `openpif_sram_cs_hold`）

### 5.1 端口与语义（12 个 pad，INT 表 4.11 / 表 10.1 全量）

| pad | 输出 | 语义 |
|---|---|---|
| `pad_yy_scan_mode` | `core_rst_n_o` 选择位、`rst_sync_bypass_o` | 扫描模式下功能寄存器复位改由 `scan_rst_b` 控制 |
| `pad_yy_scan_enable` | `scan_chain_en_o = scan_mode & scan_enable` | 手册：「只有进入扫描模式**且** scan_enable 有效才能扫描」 |
| `pad_yy_scan_rst_b` | `core_rst_n_o`（扫描模式下） | 全局 Scan Reset，控制除分频逻辑外全部寄存器 |
| `pad_yy_dft_clk_rst_b` | `clkdiv_rst_n_o`（扫描模式下） | 分频时钟产生逻辑的复位（接 Power-Up Reset） |
| `pad_yy_icg_scan_en` | `icg_scan_en_o` | ICG 扫描使能直通（功能模式必须 0） |
| `pad_yy_dft_clk_disable` | `core_clk_en_o`、`l2_ram_clk_en_o` | 关 core 全局 ICG + L2 RAM 分频时钟 |
| `pad_yy_dft_ram_hold` | `ram_cs_hold_o` | scan shift 时把 RAM 片选拉低 |
| `pad_yy_dft_mcp_hold` | `l2_ram_clk_en_o` | 只关 L2 RAM 分频时钟（multicycle RAM） |
| `pad_yy_dft_clk_sel` | `l2_ram_clk_o` | 选分频/原始时钟 |
| `pad_yy_mbist_mode` | `core_rst_n_o`=0（`MBIST_FORCE_RST`） | 「bist 模式下输入复位被绑定为 0」 |
| `pad_yy_mbist_req` | `mbist_active_o` | ShareBus 请求（期间保持 1） |
| `pad_yy_mbist_rst_b` | `mbist_rst_n_o` | 复位整个系统（直通） |

功能侧复位选择：

```
core_rst_n_o   = scan_mode ? scan_rst_b    : func_rst_n     （mbist_mode 时强制 0）
clkdiv_rst_n_o = scan_mode ? dft_clk_rst_b : func_rst_n
rst_sync_bypass_o = scan_mode        // 测试时钟不自由运行，MUST 旁路复位同步器
```

- `U-DFT-1`：`dft_clk_sel` 极性手册未定义，本仓取 **1 = 原始时钟 / 0 = 分频时钟**
  （`L2_CLK_DIV_EN=0` 时恒选原始时钟）。
- `U-DFT-2`：`mbist_mode=1` 时 `core_rst_n_o` 强制 0 是由「输入复位被绑定为 0」
  推出的实现（手册说的是 SoC 侧绑定）；`MBIST_FORCE_RST=0` 可关掉该行为。
- `U-DFT-3`：`ram_cs_hold_o` 的口径是「1 = 禁止访问」，落到
  `openpif_sram_cs_hold`（`cen_n_o = cen_n_i | hold_i`）。

### 5.2 能力开关（参数，默认全开）

| 参数 | 默认 | 关掉后的行为 |
|---|---|---|
| `SCAN_RST_EN` | 1 | 复位选择恒取功能复位、`rst_sync_bypass_o=0`、`scan_chain_en_o=0` |
| `RAM_HOLD_EN` | 1 | `dft_ram_hold` 被忽略 |
| `MCP_HOLD_EN` | 1 | `dft_mcp_hold` 被忽略 |
| `CLK_SEL_EN` | 1 | 有分频时钟（`L2_CLK_DIV_EN=1`）时 `l2_ram_clk_o` 恒为**分频**时钟；无分频时时恒为原始时钟（两者等价） |
| `CLK_DISABLE_EN` | 1 | `dft_clk_disable` 被忽略 |
| `MBIST_FORCE_RST` | 1 | mbist 模式不强制功能复位 |
| `L2_CLK_DIV_EN` | `params_pkg::L2_CLK_DIV_EN` | 无分频时钟时 `mcp_hold`/`clk_sel` 不作用于时钟 |

### 5.3 RAM 清单（`ram_cs_hold_o` MUST 接到每个功能 RAM）

| 阵列 | 实例位置 | 备注 |
|---|---|---|
| L1I tag / data | `rtl/cache/openpif_l1i.sv`（2 way × 2） | SRAM-01/02 |
| L1D tag / data | `rtl/cache/openpif_l1d.sv`（2 way × 2） | SRAM-03/04 |
| L2 tag / data | `rtl/l2/openpif_l2.sv` | SRAM-05～08（mcp_hold 另作用于其分频时钟） |
| jTLB tag / data | `rtl/mmu/openpif_mmu.sv` | SRAM-11/12 |
| BPU/BHT/BTB/IBP | `wt/`（主仓，未合并） | 本仓 core 无这些阵列 |

门控方式：每个数组的 `cen_n` 先过 `openpif_sram_cs_hold`（`openpif_dft.sv` 内），再进
`openpif_sram_macro.cen_n`。**不在 wrapper 上加 hold 端口**，因为 wrapper 有 8+ 个
既有实例，新增必接端口会让未接的实例在 4 态仿真里拿到 Z。

### 5.4 仿真期护栏

`openpif_dft` 在 `!SYNTHESIS` 下检查：功能模式（`scan_mode=0 && mbist_mode=0 && mbist_req=0`）
时 `dft_ram_hold`/`dft_mcp_hold`/`dft_clk_disable`/`scan_enable` 必须为 0，否则
`$error`（防止 SoC 忘接 pad 导致静默改掉复位/时钟/片选）。

### 5.5 不在 RTL 内（手册已声明由工具完成）

- 扫描链插入（DFT 工具）；
- MBIST 逻辑（第 10 章原文）；
- ICG 单元（本仓 `rtl/` 无 `gated_clk_cell`；`core_clk_en_o`/`icg_scan_en_o` 是
  留给 ICG 插入点的契约信号）。

---

## 6. 观测信号（`openpif_obs`）

| 手册信号 | 实现 |
|---|---|
| `core(x)_pad_retire0..2` + `_pc[PC_W-1:0]` | 同拍组合透传（不插拍），PC 截低位；`RETIRE_PORTS` 参数默认 3 |
| `core(x)_pad_mstatus[63:0]` | CSR `mstatus` 同拍镜像 |
| `pad_cpu_no_retire_threshold[63:0]` | 输入，`cnt >= threshold` 判据（0 = 关闭） |
| `cpu_debug_port` | 连续 N 拍无任何退休时拉高（第 N 拍内为 1） |

- `U-OBS-1`：判据取 `>=`（第 N 拍无退休即拉高），与手册「超过阈值个周期」的
  口语表述差 1 拍；TB 按 `>=` 断言（`tb_m5_obs.sv`）。
- `U-OBS-2`：`CNT_W`（默认 32）饱和 + 64 bit 阈值比较 ⇒ 阈值 > `2^CNT_W-1` 时
  `cpu_debug_port` 永不拉高；W0 的用法（数十~数千拍）不受影响。
- `U-OBS-3`：`PC_W` 默认 40（PA40）；PA48 配置用 `PC_W=48`。
- `NO_RETIRE_EN=0`（ASIC 配置）：计数器不工作、`cpu_debug_port` 恒 0。
- 本仓 `openpif_core` 每拍最多退休 1 条（`wb_valid_q`）⇒ retire1/retire2 端口存在
  但值恒 0（线束与手册一致，将来多提交时无需改本模块）。

---

## 7. 存储宏（`openpif_sram_macro` / `openpif_ct_spsram`）

### 7.1 `mem_cfg_in`（INT 表 4.13 / part-C #18）

`parameter logic [12:0] MEM_CFG_IN = 13'd0`，按位接到硬宏的测试/修复引脚：

| bit | 宏引脚 | 功能模式 |
|---|---|---|
| 0 | TEST1 | 0 |
| 1 | RME | 0 |
| 5:2 | RM[3:0] | 0 |
| 6 | LS | 0 |
| 7 / 8 | BC1 / BC2 | 0 |
| 9 / 10 / 11 / 12 | RSCEN / RSCIN / RSCRST / RSCLK | 0 |

手册：「从顶层 port 直接通到核内部 memory wrapper，在客户替换 memory wrapper 的
时候自行定义每个 bit 的作用」⇒ 这些是**接口契约位**，不是功能行为位；行为模型
路径给出一次性 `$warning`（`!SYNTHESIS`）。

### 7.2 `ct_*_spsram` 命名/极性对齐（part-C #17）

`openpif_ct_spsram`（同文件）把厂商命名/极性映射到本 wrapper：

| `ct_*_spsram_AAAxBBB` | 本 wrapper | 极性 |
|---|---|---|
| `CLK` | `clk` | — |
| `CEN` | `cen_n` | 低有效（一致） |
| `WEN`/`GWEN` | `wen_n` | 低有效；`BIT_WEN=1` 时 per-bit（宽 `BBB`），`=0` 时 1 位整字 |
| `A` / `D` / `Q` | `a` / `d` / `q` | — |

`AAA` = `DEPTH`，`BBB` = `WIDTH`；深度/宽度切片（多个宏拼接）由
`openpif_sram_macro` 的 `DS×WS` 自动完成，无需手写拼接 wrapper。校验位
（Parity/ECC）追加在数据位之后，客户替换时 MUST 走本适配层而不是直接把校验位
拼进 `AAAxBBB`。

### 7.3 读前 Q 保持（`Q_HOLD`）清单

本仓全部实例 `Q_HOLD=1`：BHT/BTB/IBP/I-cache/D-cache/L2/jTLB —— 即手册要求
「读前 Q 保持」的全部宏。`Q_HOLD=0` 当前无实例使用。

---

## 8. 复现命令

```bash
# 全量（-G 矩阵 + 宏矩阵 + PMA 等价 + DFT + 观测），约 2–4 分钟
verification/testcases/directed/m5_dft_cfg/run_m5_dft_cfg.sh

# 只跑 -G 矩阵与三个 TB（跳过宏矩阵）
verification/testcases/directed/m5_dft_cfg/run_m5_dft_cfg.sh --quick

# 额外跑仓级 lint（受其它 in-flight 文件影响，仅参考）
verification/testcases/directed/m5_dft_cfg/run_m5_dft_cfg.sh --full-lint
```

单点复现（`-G` 覆盖编译，验收要求的两个最小组合）：

```bash
verilator --binary --timing -Wall -Wno-fatal -Irtl/common -GL1_KB=64 \
  --top-module tb_m5_cfg --Mdir logs/sim/cfg_l1_64 -o tb_m5_cfg \
  rtl/common/openpif_params_pkg.sv rtl/mmu/openpif_pmp.sv rtl/common/openpif_sram_beh.sv \
  rtl/common/openpif_ecc.sv rtl/common/openpif_parity.sv rtl/common/openpif_sram_macro.sv \
  rtl/common/openpif_pma_cfg.sv verification/testcases/directed/m5_dft_cfg/cfg/m5_cfg_top.sv \
  verification/testcases/directed/m5_dft_cfg/tb_m5_cfg.sv && ./logs/sim/cfg_l1_64/tb_m5_cfg

verilator --binary --timing -Wall -Wno-fatal -Irtl/common -GPMP_ENTRIES=64 … # 同上
```

本轮实测（2026-11-13，**18:2x 快照**，此时 `CmoSem` 尚未开始其 l1d AMR/预取改造）：
`-G` 5 组 PASS（32K/16、64K/16、32K/64、64K/64、
L2 8M+延时 5/8+PA48/SV48）；宏矩阵 10 组（base、L1 64K、L1I/L1D 64K、PMP 8/64、
L2 512K/8M、SV48+PA48、TEE+ECC-off）elaboration 0 error、几何消费方 0 warning；
PMA 等价 1.448 M 点 0 不一致（PA40/PA48 各一次）；DFT 56 项、观测 70 项、`-G` 组每组 42 项 check 全 PASS；脚本汇总 **PASS=29 FAIL=0**（含 L1 32K/64K 两档功能回归）。

> 脚本另有 **0c 依赖预检**：`rtl/core/pkg/openpif_core_defs_pkg.sv` 不可编译时，
> 依赖它的 2/2b/3 步骤标 `SKIP` 而不是 `FAIL`（区分「别人在改」与「本主题回归」）。
>
> 复核时点提醒：该快照之后 `rtl/cache/openpif_l1d.sv` 由 `CmoSem` 进入在改状态
> （新增 AMR/预取端口），吸收期间 `run_m5_dft_cfg.sh` 的 step 2 / 2b 会因
> **l1d 自身的编译错误** 报红（`utils/rtl_lint.sh` 同步报红，与本文改动无关）。
> 复跑顺序：先 `utils/rtl_lint.sh`（应 0/0）再跑本脚本。

---

## 9. 待接线（不阻塞本文件，阻塞整机功能）

`rtl/core/openpif_core.sv` / `openpif_cluster.sv` 的实例化由 `CoreWiring` / `ClusterC1`
负责，端口清单与实例化片段见：

- `plan/wiring_req/dft_obs.md`（DFT + 观测 + PMA 端口 + 可配置参数下传）
- `plan/wiring_req/l2_params_cfg.md`（L2 存储侧：ECC/容量/`l2cache_init_disable`/`mem_cfg_in`/DFT 时钟，→ `CohC2`）
- `plan/wiring_req/l2_cfg.md`（L2 运行期延时/预取 `MCCR2`，→ `PrefetchL2`+`CohC2`）

接线完成前：`openpif_dft`/`openpif_obs`/`openpif_pma_cfg` 是**未被例化**的新模块
（lint/单测覆盖，不进核级回归的判据路径），核级行为逐拍不变。
