// =============================================================================
// gold_taint_track.sv — golden 对拍的“地址级 taint 传播”（SIM 专用，仅 TB 侧）
//
// 背景（I-212 收口时发现，见 reports/experiment/l1d-store-rmw-20261203.md §7.2）：
//   ISS `--trace-stream` 只对“计数器派生值”的 **store** 打 taint（gold/sgold 记录的
//   `flags bit0`），但**不把 taint 传播到随后读同一地址的 load**（load 的 R 记录
//   flags=0）。于是 +gold 在 load 的 wdata 上把“计时值”当真实分歧误报
//   （par-ver 的 `ld a4,24(s1)` 读回 al_signal_now 的 rdcycle 派生值）。
//
// 本模块维护一个 **tainted 地址集合**：
//   - store 提交：`st_taint_i=1` ⇒ 地址入集；`st_taint_i=0` ⇒ 同地址出集（被干净
//     值覆盖）；
//   - load 请求：`ld_v_i` 且地址命中 ⇒ `ld_taint_o=1`（调用者据此把该 load 的
//     rob_tag 标记为 tainted，退休时跳过 wdata 比较并计数）。
//
// 语义边界：入集采用 round-robin 覆盖（N 项 CAM），集合满时最老项被替换——只影响
// “漏标”（保守，可能保留误报），不会把干净值误标成 taint（除了地址被干净值覆盖
// 前的窗口，由 taint=0 store 出集兜住）。
// =============================================================================
module gold_taint_track #(
  parameter int N = 64
) (
  input  logic        clk_i,
  input  logic        rst_n_i,
  // store 提交侧（每条被 ISS 标记 taint 的 store）
  input  logic        st_v_i,
  input  logic [63:0] st_addr_i,
  input  logic        st_taint_i,
  // load 请求侧（每个发起访问的 load 的有效地址）
  input  logic        ld_v_i,
  input  logic [63:0] ld_addr_i,
  output logic        ld_taint_o,
  output logic [31:0] hit_cnt_o     // 命中（被跳过）的 load 数
);
  logic [N-1:0] v_q;
  logic [63:0]  a_q [N];
  logic [5:0]   rr_q;
  logic [31:0]  cnt_q;

  logic [N-1:0] match_st;
  logic [N-1:0] match_ld;
  logic [N-1:0] free_vec;
  logic [N-1:0] ins_vec;

  always_comb begin
    for (int i = 0; i < N; i++) begin
      match_st[i] = v_q[i] && (a_q[i] == st_addr_i);
      match_ld[i] = v_q[i] && (a_q[i] == ld_addr_i);
    end
    free_vec = ~v_q;
  end

  assign ld_taint_o = ld_v_i && (|match_ld);
  assign hit_cnt_o  = cnt_q;

  // 插入位置：优先空槽（从 rr_q 起找），否则替换 rr_q
  always_comb begin
    ins_vec = '0;
    for (int k = 0; k < N; k++) begin
      if (!(|ins_vec)) begin
        automatic int idx = (int'(rr_q) + k) % N;
        if (!v_q[idx]) ins_vec[idx] = 1'b1;
      end
    end
    if (!(|ins_vec)) begin
      automatic int idx = int'(rr_q) % N;
      ins_vec[idx] = 1'b1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      v_q   <= '0;
      rr_q  <= '0;
      cnt_q <= '0;
    end else begin
      if (ld_taint_o) cnt_q <= cnt_q + 32'd1;
      if (st_v_i) begin
        if (st_taint_i) begin
          // 入集：命中则原地保持；否则占一个空槽/替换
          if (!(|match_st)) begin
            for (int i = 0; i < N; i++) if (ins_vec[i]) begin
              v_q[i] <= 1'b1;
              a_q[i] <= st_addr_i;
            end
            rr_q <= rr_q + 6'd1;
          end
        end else begin
          // 干净值覆盖 ⇒ 出集
          for (int i = 0; i < N; i++) if (match_st[i]) v_q[i] <= 1'b0;
        end
      end
    end
  end
endmodule
