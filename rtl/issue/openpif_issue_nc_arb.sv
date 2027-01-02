// openpif_issue_nc_arb.sv — MEM 双 lane 发射的 nc 同拍仲裁（I-74）
//
// 为什么需要
//   LSU 的 nc 通路一次只受理一笔事务（`nc_gate` / `nc_busy`，memory.md §11），但它
//   是在**发射拍**用 AGU 地址 + sysmap PMA 判出 nc 的（`openpif_lsu` 的 `cand[l].nc`）。
//   IQ 按最老优先选出的两条 mem op 如果都是 nc，会**同拍**一起进 E1/E2/M1：M1 的
//   nc 请求口只有一套（`nc_req_v` 优先 lane0，`ncld_pend_q` 只存一条），lane1 的 nc
//   访存既不发请求也不落保持项 —— 静默丢弃，它的 ROB 项永不完成；若该 ROB 项正好
//   卡在退休窗口头部，整核挂死（I-74：m5_axi_full 的 rob39 `lwu a1,8(s0)` @0x8000009c
//   与 rob29 `ld a0,0(s0)` @0x80000074 同拍发射，lane1 被丢）。
//
// 判据（一行）
//   lane1_ok = !(issue_valid[0] ∧ nc(lane0) ∧ issue_valid[1] ∧ nc(lane1))
//   即「同拍两个候选都是 nc 时只放行更老的 lane0」：更年轻的 lane1 留在 IQ，
//   下一拍它成为 lane0 的老大项；此刻 `nc_gate` 已被 lane0 的 nc op 拉起，
//   它自然等 nc 通路排空后再发（不再丢，也不再抢在更老项之前进 nc 通路）。
//   两条候选里只有一条是 nc 时不压：LSU 的 M1 nc 只有一处，一条 nc 就够。
//
// 与 LSU 同源
//   addr = base + imm（截 VA_W）、nc = issue_unc | ¬pma.c | pma.so、PMA 用
//   `openpif_mmu_pma` 与 sysmap 同一张表 —— 只做调度旁路，**不改** LSU 的判定；
//   `issue_unc_i` 对应 LSU 的 PBMT 覆盖口（当前恒 0）。
//
// 时钟：纯组合，无状态。复位不需要。
//
// @spec-ref spec/design/microarch/backend.md §3.4（P6/P7 双 lane 发射选择）
// @spec-ref spec/design/microarch/memory.md §11（NC 单笔在途）/§13（sysmap PMA）
/* verilator lint_off DECLFILENAME */
//
// @agent-caution 本模块只压 lane1（更年轻项），MUST NOT 压 lane0：程序序要求
//   更老的项先走；把两侧都压会在两条 nc 候选上互锁。
module openpif_issue_nc_arb
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;
(
    // IQ 当拍给出的两条 mem 候选（元素 0 = 发射口 P6/lane0，1 = P7/lane1）；
    // 用**未门控**的 grant：仲裁结果本身要参与门控，回读会成组合环。
    input  logic [1:0]                    issue_valid_i,
    input  openpif_types_pkg::uop_t [1:0] issue_uop_i,
    // AGU 基址（PRF rs1 读口：lane0 = rp5、lane1 = rp6，与 LSU 的 issue_base_i 同源）
    input  logic [1:0][VA_W-1:0]          base_i,
    // sysmap PMA 表（与 LSU/MMU 同一个 `openpif_sysmap` 输出）
    input  logic [7:0][PA_W-13:0]         sysmap_base_i,
    input  logic [7:0][PA_W-13:0]         sysmap_mask_i,
    input  pma_attr_t [7:0]               sysmap_attr_i,
    // PBMT 显式 NC 覆盖（对应 LSU 的 `issue_unc_i`）
    input  logic [1:0]                    issue_unc_i,
    // 1 = 本拍 lane1 可进 LSU；0 = 压回 IQ（留到下一拍作为更老项再发）
    output logic                          lane1_ok_o
);

  logic [1:0][VA_W-1:0] va;
  logic [1:0][PA_W-1:0] pa;
  pma_attr_t [1:0]      attr;
  logic [1:0]           cand_nc;

  // 地址口径与 `openpif_lsu_agu` 一致：imm 先截到 VA 位宽，再做 VA_W 位加法
  // （bare 模式 PA = VA；与 LSU 的 `cand_pa` 同一扩展方式）。
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      va[l] = base_i[l] + issue_uop_i[l].imm[VA_W-1:0];
      pa[l] = {{(PA_W - VA_W) {1'b0}}, va[l]};
    end
  end

  openpif_mmu_pma u_pma_l0 (
      .pa_hi_i (pa[0][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (attr[0])
  );

  openpif_mmu_pma u_pma_l1 (
      .pa_hi_i (pa[1][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (attr[1])
  );

  // 与 `openpif_lsu` 的 `cand[l].nc = issue_unc_i | ~pma.c | pma.so` 逐字一致：
  // 不可缓存或强序都走 nc 通路。
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      cand_nc[l] = issue_unc_i[l] | ~attr[l].c | attr[l].so;
    end
  end

  assign lane1_ok_o = ~(issue_valid_i[0] && cand_nc[0] &&
                        issue_valid_i[1] && cand_nc[1]);

endmodule

/* verilator lint_on DECLFILENAME */
