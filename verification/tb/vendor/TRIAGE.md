---
title: "verification/tb/vendor TRIAGE — 官方用例的「非 RTL」判定记录"
type: narrative
purpose: guide
status: draft
version: "0.1.0"
created: "2026-11-24"
updated: "2026-11-24"
audience: both
direction: output
tags: [official-tb, triage, na, smoke_bus]
section_meta: []
---

# verification/tb/vendor TRIAGE — 官方用例的「非 RTL」判定记录

本文件记录**经证据确认不属 RTL 缺陷**的官方用例（或其中某段），供
`utils/run_vendor_tb.sh` 的 `CASES_NA` 与报告分账引用。原则（`AGENTS.md` / 台账纪律）：

- 只记「已回源定性」的结论：**真缺陷 / TB 或移植假设过期 / 环境问题**，三者之一，附证据。
- **不伪造模型**：不为让用例变绿而在 TB 里补一个厂商外设/地址图；必要时记 `n/a` 并写明缺什么。
- RTL 修复优先「可完成性」，不靠放宽 `max_cycles` 或期望流。

---

## smoke_bus — **低地址链接已采用**；当前停在 front-end「ITLB 回放死锁」（RTL bug，owner 待派）

### A. 已修：高地址链接下的 S 态取指页错误（**移植地址图**，非 RTL）

高地址链接（`linker_hp.lcf`，A-128 +0x8000_0000）时：`RESULT smoke_bus FAIL 11129`，
`crt0 __fail ← trap cause=0xc @0x800027f8`（指令页错误）。

1. **停点**：`CPU0`（M 态）在 `0x800027cc` `mret`（MPP=01）跳到 `CPU0_S`（S 态）`0x800027f8`；取指即 `cause=0xc`。
2. **页表内容**（PTW 探针）：41 条 `MMU_PTW_4K` 的 level-1 PTE 全写 **PA 0x40000**（VPN2=0）；
   `0x800027f8` 走查读 **PA 0x40010**（VPN2=2），6 次读回**全 0**（6/6 命中 L1D，数据与页表一致）⇒ 页错误是**正确行为**。
3. **根因**：厂商 linker 把 text 放 **VA 0x0**（`vendor_tb/tests/lib/linker.lcf:3-4`），用例页表只映射
   `0x0..0x1f000` 与 `0x100000..0x107fff`；`CPU0_S` 在厂商镜像是 **0x21b8~0x27f8（VPN2=0，已映射）**。
   **直接取证**：按厂商 `linker.lcf` 单独链接本用例（`temp/smk/vlink/`，vendor `-march=…xtheadc…`）后
   `nm` 得 `main=0x0`、`CPU0_S=0x21b8`（空 crt0 桩；带厂商 crt0 约 0x27f8，两者 VPN2 均为 0）；
   本仓 ELF 同符号是 `0x800027f8`（= `0x27f8 + 0x8000_0000`）。
4. **修法（已采用，比 n/a 更有价值）**：把 `smoke_bus` 加入 `verification/tb/vendor/build_case.sh` 的
   `LINK_LOW_CASES`（与 `MMU` 同口径，`--link=low` → `linker_hp_low.lcf`，`+boot_pc=0 +hex_base=0`），
   **不改用例源码、不预置 PTE、不放宽权限位**。同时 `vendor_axi_ram` 的低区窗口
   `LOW_BYTES` 1 MiB → **2 MiB**（`smoke_bus` S 段数据 VA 0x100000..0x107fff，1 MiB 差一页；banner 打印窗口大小）。
   A/B：`MMU` PASS 2452、`ISA_AMO` PASS 7524、`ISA_FP` PASS 94618（均不回退）。

### B. 现在的新停点：**front-end ITLB replay 死锁**（低地址链接后）

低地址链接后：`RESULT smoke_bus FAIL 66640`，`REASON idle_cycles`；退休 **9184** 条后停住
（从 11129 拍/3161 条推进到 66640 拍/9184 条，S 态段已跑通）。最后退休是 `0x79fe: ret`（`jalr x0,0(ra)`，
ra=`0xbe` = `__exit`）；此后无退休，`mcause=0`、无 TRAP。

**证据链**（探针版 `temp/smk/{core_probe,l2_probe,vendor_axi_ram}.sv`，`+boot_pc=0 +hex_base=0`）：

1. **L2/BUS 干净**：`IFREQ/IFRSP 471/471`、`LDREQ/LDRSP 479/479`、`BUSAW/BUSB 212/212`；
   `PTWREQ/PTWRSP 21/21`。停滞时刻 `mshr=0`、`wb=0`、`rsp=0`、`nc_rdy=1`、`init=1`；L2 最后活动在
   t=168.655 µs，此后到 66640 拍**无任何请求** ⇒ 不是 L2/BUS 丢响应或 MSHR 悬挂。
2. **前端停住**：F2 的 L1I 物理行地址已算好（`l1i_req_pa=0x80`，即 `__exit` 所在行），但
   `l1i_req_valid=0`、`l2_l1i_req_valid=0`；`pipe_stall=1`、`stall_code=3`（`ST_ITLB_MISS`）、`fe_f2_hold_o=1`。
3. **ITLB 请求/响应**：`ITLBREQ va=0xbe @166.085µs`（`ready=1`，当拍无响应 ⇒ 走页表走查），
   `ITLBRSP ppn=0 perm=111 fault=0 @166.435µs`（**页走查成功**）。该拍 F2 上下文：
   `f2_eval_ok=1, f2_fill_q=0, fill_tag_we_eff=0, l1i_inval_busy=0, f2_post_inval=0, f2_valid_q=1, f2_miss_q=0, f2_itlb_req_done_q=1`。
   此后 `itlb_req_valid` 一直为 0 ⇒ 不再重发请求。
4. **根因**：`rtl/frontend/openpif_fetch_pipe.sv` 的 `f2_hit`（`:545`）要求 `itlb_resp_valid_i` 与本拍
   数据 Q 就位（`hit_way == f2_data_way_q`）。页走查响应只**单拍**有效（ITLB `resp_valid_o = pend_q ? fill|fault : ...`，
   `rtl/mmu/openpif_itlb.sv:177`）。若响应拍需要 **data-way 重放**（`:1473-1490` 的 `f2_need_data_replay`
   分支：`f2_data_way_q <= hit_way`，下一拍数据才就位），则下一拍 `itlb_resp_valid_i` 已消失 ⇒ `f2_resolved` 永假；
   而 `f2_itlb_req_done_q=1` 又阻止重发（`:484` 的 `itlb_req_valid_o` 条件）⇒ **永久 ITLB_MISS**，无 TRAP。
   既有同类修复只覆盖 `f2_post_inval` 冻结窗口（`:1501`），**未覆盖「页走查响应 + data-way 重放」这一拍**。
5. **建议修法（front-end owner）**：在 `way_replay_o` 生效拍（或 `itlb_resp_valid_i && !f2_resolved && !f2_miss_q &&
   f2_need_data_replay`）清 `f2_itlb_req_done_q`，让下一拍重发 ITLB 请求（此时 ITLB 已命中，命中响应与重放后的
   data Q 同拍 ⇒ `f2_hit` 成立）；或把 ITLB 响应按在途 F2 寄存一拍。**这是 RTL bug，不是用例/地址图问题**。

### 处置

- **采用低地址链接**（`LINK_LOW_CASES[smoke_bus]`）+ 低区窗口 2 MiB；**不做 n/a**。
- 剩余阻塞是 `rtl/frontend` 的 ITLB replay 死锁，已具备单点复现证据（上面 §B），请派 front-end owner。
- 旧台账 `I-104`（MMU/PTW 未接 LSU）已不适用：PTW 现经 `lsu.ptw_probe_*` 正常走查（21/21 完成）。

**复现/取证**：
```bash
bash utils/run_vendor_tb.sh --local --cases smoke_bus --max-cycles 200000
# 探针版（不落仓库）：temp/smk/{core_probe.sv,l2_probe.sv} + temp/smk/files.f
#   temp/smk/obj/sim +case=smoke_bus +hex=... +max_cycles=200000 +latency=1 +no_shadow_prf
#   grep '\[P2\]|\[P3\]|\[L2P\]' temp/smk/sim2.log
```
