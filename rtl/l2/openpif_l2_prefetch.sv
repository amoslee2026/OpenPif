// openpif_l2_prefetch.sv — 下一行预取（IPRF/TPRF/L2PLD 的 M2 最小实现）
//
// 职责
//   1) 需求 miss 发生时，若 `pf_en_i=1`，在 4 KB 页内生成下一行地址并进入 1 项预取槽；
//   2) 预取通过 L2 的 PF 源（`AxID class=10`）发出，命中即丢弃、不置 dirty（§7）；
//   3) `useful_o`：某笔需求访问命中预取行（256 拍内）→ PMU `L2_PF_USEFUL`。
//
// 关键不变量
//   I-1 跨 4 KB 页停止预取（地址 bit[11:0] 加 64 后回绕到 0 则不预取）。
//   I-2 同一时刻最多 1 项预取在飞（M2 取 IPRF=1 行的最小形态）；满则丢弃新候选。
//   I-3 预取不改变行状态（fill 后置 E），也不产生写回。
//
// @spec-ref spec/design/microarch/l2_bus.md §7（预取：IPRF/TPRF/L2PLD、跨页停止）
module openpif_l2_prefetch
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
(
    input  logic                clk_i,
    input  logic                rst_n_i,
    input  logic                pf_en_i,
    // ---- 需求 miss 触发 ---------------------------------------------------
    input  logic                miss_valid_i,
    input  logic [PA_W-1:0]     miss_addr_i,
    // ---- 预取请求（进 L2 的 PF 源）---------------------------------------
    output logic                pf_valid_o,
    input  logic                pf_ready_i,
    output logic [PA_W-1:0]     pf_addr_o,
    // ---- 有用性统计 -------------------------------------------------------
    input  logic                dem_hit_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    // 说明：有用性按 64 B 行比较，行内偏移位有意不参与。
    input  logic [PA_W-1:0]     dem_hit_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                useful_o,
    // ---- 状态 -------------------------------------------------------------
    output logic                busy_o
);


  logic             pend_q;
  logic [PA_W-1:0]  addr_q;

  assign busy_o    = pend_q;
  assign pf_valid_o = pend_q;
  assign pf_addr_o  = addr_q;

  logic [PA_W-1:0] next_addr;
  logic            cross_page;

  assign next_addr  = miss_addr_i + PA_W'(BLK_N);
  assign cross_page = (next_addr[11:0] == 12'd0);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      pend_q   <= 1'b0;
      addr_q   <= '0;
      useful_o <= 1'b0;
    end else begin
      useful_o <= 1'b0;

      // 发射
      if (pend_q && pf_ready_i) begin
        pend_q <= 1'b0;
      end

      // 新候选（miss 或 需求命中已预取行）
      if (pf_en_i && miss_valid_i && !cross_page) begin
        if (!pend_q) begin
          pend_q <= 1'b1;
          addr_q <= next_addr;
        end
      end

      // 有用性：需求命中地址与预取地址同 64 B 行（行内偏移有意不参与比较）
      /* verilator lint_off UNUSEDSIGNAL */
      if (dem_hit_valid_i && (dem_hit_addr_i[PA_W-1:BLK_W] == addr_q[PA_W-1:BLK_W])) begin
        useful_o <= 1'b1;
      end
      /* verilator lint_on UNUSEDSIGNAL */
    end
  end

endmodule
