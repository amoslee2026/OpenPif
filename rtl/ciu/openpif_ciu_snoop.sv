// openpif_ciu_snoop.sv — CIU snoop 序列器（一组并行的 L1D 探针）
//
// 职责
//   一次启动内把同一 (行地址, 操作) 广播给 mask 指定的若干 L1D，逐 hart 等待其
//   `snp_done`，全部完成后给单拍 `done_o`。每个 hart 一条独立 valid/ready：
//   * `snp_valid_o[i]` 保持到 `snp_ready_i[i]`（L1D 侧可被本地维护/填充短暂阻塞）；
//   * 握手后该 hart 进入"等待 done"；`snp_done_i[i]` 单拍即完成该 hart；
//   * 全部 hart 完成 ⇒ `done_o` 单拍，`hit_o[i]` 聚合本次探针里各 hart 的命中。
//
// 关键不变量
//   I-1 单次启动单 outstanding：`start_i` 只在 `busy_o=0` 时被采样；`busy_o` 期间
//       新的 start 被忽略（调用方 FSM 串行化保证不丢事务）。
//   I-2 不重排：mask 里每个 hart 恰好收到一次探针；done 未回不撤销 valid。
//   I-3 无超时逻辑：L1D 的探针口只被本地状态阻塞（有界），死锁论证见 ace.md §6；
//       仿真超时由 `openpif_ciu_dir`/TB 的断言承担，不进可综合路径。
//
// @spec-ref spec/ip/ace.md §5.2（snoop 分组）、§6（死锁边界）
// @spec-ref spec/design/ace_if.md §4（L1D snoop 端口）
module openpif_ciu_snoop
  import openpif_params_pkg::*;
  import openpif_ciu_pkg::*;
#(
    parameter int HART_N = CIU_HART_N
) (
    input  logic                  clk_i,
    input  logic                  rst_n_i,
    // ---- 启动（单拍寄存器采样；busy 期间忽略）-----------------------------
    input  logic                  start_i,
    input  logic [PA_W-1:0]       addr_i,
    input  logic [1:0]            op_i,
    input  logic [HART_N-1:0]     mask_i,
    // ---- 每 hart 探针口 ---------------------------------------------------
    output logic [HART_N-1:0]     snp_valid_o,
    input  logic [HART_N-1:0]     snp_ready_i,
    output logic [PA_W-1:0]       snp_addr_o,
    output logic [1:0]            snp_op_o,
    input  logic [HART_N-1:0]     snp_done_i,
    input  logic [HART_N-1:0]     snp_hit_i,
    // ---- 状态/结果 --------------------------------------------------------
    output logic                  busy_o,
    output logic                  done_o,
    output logic [HART_N-1:0]     hit_o
);

  logic [PA_W-1:0]    addr_q;
  logic [1:0]         op_q;
  logic [HART_N-1:0]  send_q;    // 尚未握手
  logic [HART_N-1:0]  wait_q;    // 已握手、等 done
  logic [HART_N-1:0]  hit_q;
  logic               busy_q;

  assign busy_o    = busy_q;
  assign snp_valid_o = send_q;
  assign snp_addr_o  = addr_q;
  assign snp_op_o    = op_q;
  assign hit_o       = hit_q;

  // done 单拍：本拍之前 busy、本拍所有 hart 都完成
  assign done_o = busy_q && (wait_q == '0) && (send_q == '0);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      addr_q <= '0;
      op_q   <= 2'(CIU_SNP_INVAL);
      send_q <= '0;
      wait_q <= '0;
      hit_q  <= '0;
      busy_q <= 1'b0;
    end else if (!busy_q) begin
      if (start_i) begin
        addr_q <= addr_i;
        op_q   <= op_i;
        send_q <= mask_i;
        wait_q <= '0;
        hit_q  <= '0;
        busy_q <= (mask_i != '0);
      end
    end else begin
      // 握手：valid 保持到 ready
      for (int i = 0; i < HART_N; i++) begin
        if (send_q[i] && snp_ready_i[i]) begin
          send_q[i] <= 1'b0;
          wait_q[i] <= 1'b1;
        end
      end
      // 完成：done 单拍
      for (int i = 0; i < HART_N; i++) begin
        if (wait_q[i] && snp_done_i[i]) begin
          wait_q[i] <= 1'b0;
          if (snp_hit_i[i]) hit_q[i] <= 1'b1;
        end
      end
      // 本拍全部完成 ⇒ 回 idle（done_o 由上一行的组合条件在本拍给出）
      if ((wait_q == '0) && (send_q == '0)) begin
        busy_q <= 1'b0;
      end
    end
  end

endmodule
