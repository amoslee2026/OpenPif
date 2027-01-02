---
title: "MMU 侧交付简报：satp 生效后取指停摆（Svpbmt / PBMT=3 与 stale-TLB）"
type: "composite"
purpose: "mas"
status: "pending"
version: "1.1.0"
created: "2026-11-13"
audience: "both"
direction: "output"
tags: [mmu, svpbmt, satp, boot, defect]
related_docs:
  - mas_memory.md
  - ../plan/linux_boot_smoke.md
section_meta: []
---

# MMU 侧交付简报：`csrw satp` 后取指停摆

## 1 最终结论（两轮迭代后定案）

**冻结现场**：`csrw satp, a0`（`0x80201044`）提交 `satp=0x8000_0000_0008_1c50`（MODE=8，PPN=`0x81c50`，
即 `early_pg_dir` / trampoline 页表）后，紧随的 `auipc a0,0x0`（`0x80201048`）仍是最后一条退休指令，
**下一条翻译取指永不完成**；`stvec` 目标（物理 `0x802010bc` park 循环或 VA `0xffffffff80001048`）
也从未退休 ⇒ 不是「异常后停在 `wfi`」，而是「首条翻译取指之后的取指/异常交付没有完成」。

**机制（VERIFIED，MMU 探针 + VCD + 内核源码三证）**：

1. 该取指的 walk 落在 `ppn=0x81c50` → `PTE=0x7000_0000_2071_3801`（非叶）→ `ppn=0x81c4e` →
   叶 `PTE=0x7000_0000_2008_00ef`：`V R W X`、`A=D=1`、**`PBMT=2'b11`**（bits[63:59]=`0x70`）。
   `0x70…` 是 厂商 A 遗留编码 `_PAGE_PMA_CUST`；Linux 的 `trampoline_pg_dir` 由
   `setup_vm()`（`arch/riscv/mm/init.c:1149-1161`）在 **alternatives patching 之前**建立，
   `ALT_SVPBMT`（`errata_list.h:99`）未打补丁时默认写这套编码 ⇒ 这批 PTE **恒为** `bits[62:60]=111`。
2. 因此 **只声明 DT `riscv,isa-extensions: svpbmt` 无法解冻**（实跑 `logs/boot/kernel/svpbmt/sim.log`：
   `retire=5,190,902 pc=0x80201048` 同点冻结，仅 retire 差 ~240）。
3. 定案取 **(a)**：手册表 6.4 对 `PBMT=3` 只写「保留，未来定义」，**未要求 fault**；
   厂商 A 编码必须能跑 ⇒ **RTL/ISS 接受 `PBMT=3` 为 PMA**（`leaf_pbmt` 对 3 取 `2'b00`，
   删除 `walk_pbmte && pte_pbmt==2'b11 ⇒ pte_fault`）。该改动由 Main 落地
   （`rtl/mmu/openpif_mmu.sv:813-825`、`models/iss/internal/cpu/mmu.go`、`m3_mmu_cov` S4 黄金值、A-216）。

**边界事实（QEMU 检查点 RAM 旁证）**：`ckpt/efi_header_end/ram.bin` 中该表根页 PA `0x81c50000`
**只有 slot `0x1FE` 非零**，slot 2 = 0，叶表 `0x81c4e000[0]=0x…200800ef` ⇒ 该表只映射高半区
`0xFFFFFFFF80200000+`；低半区 `0x000000008020104c` 本就未映射（该 VA 的 `pte=0 ptev=0` 判 fault 是正确行为）。

## 2 我在 `rtl/mmu/**` 的改动（唯一写入项）

| 文件:行 | 改动 | 证据 |
|---|---|---|
| `rtl/mmu/openpif_mmu.sv:667-673` | `itlb_req_rdy` 增加 `&& !fl_req_q`：失效请求「已受理、尚未开跑」期间同样背压 | `verification/tb/unit/tb_openpif_satp_enable.sv` **T12**：回退该行 → `core observed rdy 0->1 BEFORE mmu_tlb_flush_done` FAIL；带上后 PASS |
| `verification/tb/unit/tb_openpif_satp_enable.sv`（新建） | 13 组定向场景：Bare 直取、sfence 握手、satp 后首条翻译取指、uTLB 命中、PTW ready 停顿、并发 D、M 态旁路、在飞 sfence、高半区 VA、看门狗负向自检、T12 顺序、**T13 PBMT=3→PMA（不 fault，`pbmt` 报 0）/ T13b PBMT=1 原样透出** | `bash verification/tb/unit/run_mmu_unit.sh satp` → `RESULT PASS`（`T13 PBMT=3 fetch: exc=0 pa=0080208048 pbmt=0`） |
| `verification/tb/unit/run_mmu_unit.sh` | 新增 `satp` 子命令（并入 `all`） | 同上 |
| `spec/design/mas_memory.md` §3.9 | 回填 `itlb_req_rdy` 背压口径（请求方 MUST 按 rdy 0→1 消费，rdy=0 期间不得假定失效已完成） | — |
| `plan/ongoing/linux_boot_smoke.md` §10 探针小节 | 补「心跳 `traps`/`satp` 只在 `--probes` 构建下可信；默认构建 `probe_mcause()`/`probe_satp()` 硬编码 0」 | — |

**缺陷性质（stale-TLB）**：原式只看 `flush_busy`；一次 walk 刚结束、`MM_FLUSH` 尚未开跑的那一拍
`itlb_req_rdy` 会短暂回高，而核心用它 0→1 判 `sfence.vma` 完成（`openpif_core.sv` 的
`sfence_low_q`/`sfence_busy_q`）⇒ sfence 提前完成、旧 TLB 条目存活到 `satp` 切换之后。

**临时探针：已全部删除（VERIFIED）。** 定位期在 `rtl/mmu/openpif_mmu.sv` 加过 `MMU_DBG_STALL` /
`MMU_DBG_SATP` / `MMU_DBG_XLATE` / `MMU_DBG_IEXC` 四个 `$display` 块（同一 `ifndef SYNTHESIS` 段，
共 93 行），定案后整块移除；`rg 'MMU_DBG|dbg_exc|dbg_satp_q' rtl/` 现为**空**
⇒ 交付 RTL 不含任何调试打印（文件行数从 1831 回到 1738）。

**Svpbmt 支持范围限定**：`rtl/core/openpif_core.sv:4056` 的 `.itlb_resp_pbmt()` 悬空 ⇒ PBMT 只在 D 侧生效，
**取指侧不做 PBMT 旁路**（A-216「已知缺口」）。不得宣称 I 侧已支持 Svpbmt 属性传播。

## 3 回归与判据

| 回归 | 命令 | 判据 | 本机结果 |
|---|---|---|---|
| MMU/PMP 单测（含新 TB） | `bash verification/tb/unit/run_mmu_unit.sh` | 4 个 TB 全 PASS + 末行 `[unit] ALL PASS` | ALL PASS |
| RTL lint | `bash utils/rtl_lint.sh --path rtl` | 0 error / 0 warning | 0/0 |
| VCS 编译 | `bash utils/rtl_vcs_compile.sh` | exit=0 | exit=0 |
| 前向引用 | `python3 utils/rtl_fwdref_scan.py rtl` | `rtl/mmu/` 无条目 | 无 |
| MMU 功能覆盖 | `bash utils/rtl_sim.sh --case m3_mmu_cov` | PASS + MATCH | PASS 7888 MATCH（S4 改 PMA 语义后） |
| 取指/异常 | `bash utils/rtl_sim.sh --case m3_fault` | PASS + MATCH | PASS 2415 MATCH |
| S 态取指 | `bash utils/rtl_sim.sh --case m3_smode_fetch` | PASS + MATCH | PASS 2634 MATCH |
| 访存回归 | `bash utils/rtl_sim.sh --case m3_mem` | PASS + MATCH | PASS 6366 MATCH |
| boot 冒烟 | `bash utils/rtl_sim.sh --case m1_boot` | PASS + MATCH | PASS 1709 MATCH |
| boot 冻结验收 | `bash utils/run_boot_verilator.sh --stage kernel --threads 4 --max-cycles 45000000 --idle-cycles 0` | `retire` 越过 5,190,902 且 `pc` 离开 `0x80201048` | Main 跑 `logs/boot/kernel/pbmt3fix` |

以上 5 项 directed（`m3_fault`/`m3_mem`/`m3_smode_fetch`/`m1_boot`/`m3_mmu_cov`）与 4 个 unit TB
在 **Main 的 PBMT=3→PMA 改动之后**全部复跑通过（PASS + MATCH，`ALL PASS`），无回退。

注（探针口径）：心跳里的 `traps`/`satp`/`satp_mode` **只在 `--probes`（`--public-flat-rw`，约 6.7×）构建下可信**；
默认构建中 `probe_mcause()`/`probe_satp()` 硬编码返回 0（harness 现直接打印
`n/a (no --probes: satp/traps 不可信)`）。判据一律用 `retire` 与 `pc`。详见 `plan/ongoing/linux_boot_smoke.md` §10。
