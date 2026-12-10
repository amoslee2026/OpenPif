// openpif_bus_cdc.sv — 五通道总线时钟桥（`l2_bus.md` §9.4、§13.3）
//
// 职责
//   在 CPU 域（`clk_i`）与 SYS 域（`sys_clk_i`）之间搬运 AXI/ACE-lite 五通道：
//     · 缺省（`USE_CLK_EN=0`）：每通道一个深度 8 的 gray 指针异步 FIFO；
//     · `USE_CLK_EN=1` 且 `RATIO>1`：同步整数分频的 clk_en 采样模式，SYS 侧只在
//       `axim_clk_en_i` 打拍后的 tick 上推进（手册 §5.3：clk_en 比 sysclk 上升沿
//       提前 1 个 cpu_clk，内部用 pll_cpu_clk 采样一拍后使用）；
//     · `RATIO==1`：旁路（同频同相直接连线），`axim_clk_en_i` 被忽略（tie 1 等价）。
//
// 关键不变量
//   I-1 FIFO 的 valid/ready 在各自时钟域内成立，不做组合穿透。
//   I-2 复位：两域共用一个时间点释放的 `rst_n_i`（上层同步释放），FIFO 内不再同步。
//   I-3 RATIO==1 只允许两时钟同源同相；跨频一律走 FIFO。
//   I-4 clk_en 模式要求 `sys_clk_i` 与 `clk_i` 同步且频率为整数分频；模式内不采样
//       `sys_clk_i`，SYS 侧握手只在采样后的 tick 上发生。
//
// @spec-ref spec/design/microarch/l2_bus.md §9.4、§13.3（RATIO∈{1,1/2,1/3}）
//           inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §5.2–§5.4
module openpif_bus_cdc #(
    parameter int RATIO = 1,
    parameter bit USE_CLK_EN = 1'b0,
    parameter int BUS_ID_W = 4,
    parameter int BUS_DATA_W = 128,
    parameter int BUS_ADDR_W = 40,
    parameter int BUS_RESP_W = 4,
    parameter int BUS_DEPTH = 8
) (
    /* verilator lint_off UNUSEDSIGNAL */
    // 说明：RATIO==1 走旁路时时钟/复位/clk_en 不参与逻辑（同源同相）；
    //       clk_en 模式不采样 sys_clk_i，FIFO 模式不采样 axim_clk_en_i。
    input  logic                    clk_i,
    input  logic                    sys_clk_i,
    input  logic                    rst_n_i,
    input  logic                    axim_clk_en_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // ---- CPU 侧 -----------------------------------------------------------
    input  logic                    ar_valid_i,
    output logic                    ar_ready_o,
    input  logic [BUS_ADDR_W-1:0]   ar_addr_i,
    input  logic [BUS_ID_W-1:0]     ar_id_i,
    input  logic [7:0]              ar_len_i,
    input  logic [2:0]              ar_size_i,
    input  logic [1:0]              ar_burst_i,
    input  logic [3:0]              ar_snoop_i,
    input  logic [1:0]              ar_domain_i,
    input  logic [3:0]              ar_cache_i,
    input  logic [2:0]              ar_prot_i,
    input  logic                    ar_lock_i,
    output logic                    r_valid_o,
    input  logic                    r_ready_i,
    output logic [BUS_DATA_W-1:0]   r_data_o,
    output logic [BUS_ID_W-1:0]     r_id_o,
    output logic [3:0]              r_resp_o,
    output logic                    r_last_o,
    input  logic                    aw_valid_i,
    output logic                    aw_ready_o,
    input  logic [BUS_ADDR_W-1:0]   aw_addr_i,
    input  logic [BUS_ID_W-1:0]     aw_id_i,
    input  logic [7:0]              aw_len_i,
    input  logic [2:0]              aw_size_i,
    input  logic [1:0]              aw_burst_i,
    input  logic [3:0]              aw_snoop_i,
    input  logic [1:0]              aw_domain_i,
    input  logic [3:0]              aw_cache_i,
    input  logic [2:0]              aw_prot_i,
    input  logic [2:0]              aw_bar_i,
    input  logic                    w_valid_i,
    output logic                    w_ready_o,
    input  logic [BUS_DATA_W-1:0]   w_data_i,
    input  logic [BUS_DATA_W/8-1:0] w_strb_i,
    input  logic                    w_last_i,
    output logic                    b_valid_o,
    input  logic                    b_ready_i,
    output logic [BUS_ID_W-1:0]     b_id_o,
    output logic [1:0]              b_resp_o,
    // ---- SYS 侧 -----------------------------------------------------------
    output logic                    ar_valid_o,
    input  logic                    ar_ready_i,
    output logic [BUS_ADDR_W-1:0]   ar_addr_o,
    output logic [BUS_ID_W-1:0]     ar_id_o,
    output logic [7:0]              ar_len_o,
    output logic [2:0]              ar_size_o,
    output logic [1:0]              ar_burst_o,
    output logic [3:0]              ar_snoop_o,
    output logic [1:0]              ar_domain_o,
    output logic [3:0]              ar_cache_o,
    output logic [2:0]              ar_prot_o,
    output logic                    ar_lock_o,
    input  logic                    r_valid_i,
    output logic                    r_ready_o,
    input  logic [BUS_DATA_W-1:0]   r_data_i,
    input  logic [BUS_ID_W-1:0]     r_id_i,
    input  logic [3:0]              r_resp_i,
    input  logic                    r_last_i,
    output logic                    aw_valid_o,
    input  logic                    aw_ready_i,
    output logic [BUS_ADDR_W-1:0]   aw_addr_o,
    output logic [BUS_ID_W-1:0]     aw_id_o,
    output logic [7:0]              aw_len_o,
    output logic [2:0]              aw_size_o,
    output logic [1:0]              aw_burst_o,
    output logic [3:0]              aw_snoop_o,
    output logic [1:0]              aw_domain_o,
    output logic [3:0]              aw_cache_o,
    output logic [2:0]              aw_prot_o,
    output logic [2:0]              aw_bar_o,
    output logic                    w_valid_o,
    input  logic                    w_ready_i,
    output logic [BUS_DATA_W-1:0]   w_data_o,
    output logic [BUS_DATA_W/8-1:0] w_strb_o,
    output logic                    w_last_o,
    input  logic                    b_valid_i,
    output logic                    b_ready_o,
    input  logic [BUS_ID_W-1:0]     b_id_i,
    input  logic [1:0]              b_resp_i
);

  // AR 的末位是 1 bit ARLOCK，AW 的末位是 3 bit AWBAR
  localparam int ARW = BUS_ADDR_W + BUS_ID_W + 8 + 3 + 2 + 4 + 2 + 4 + 3 + 1;
  localparam int AWW = BUS_ADDR_W + BUS_ID_W + 8 + 3 + 2 + 4 + 2 + 4 + 3 + 3;
  localparam int RW  = BUS_DATA_W + BUS_ID_W + BUS_RESP_W + 1;
  localparam int WW  = BUS_DATA_W + BUS_DATA_W / 8 + 1;

  generate
    if (RATIO == 1) begin : g_bypass
      // 同频旁路：两域同源同相，允许组合直连
      assign ar_ready_o = ar_ready_i;
      assign ar_valid_o = ar_valid_i;
      assign ar_addr_o  = ar_addr_i;
      assign ar_id_o    = ar_id_i;
      assign ar_len_o   = ar_len_i;
      assign ar_size_o  = ar_size_i;
      assign ar_burst_o = ar_burst_i;
      assign ar_snoop_o = ar_snoop_i;
      assign ar_domain_o = ar_domain_i;
      assign ar_cache_o = ar_cache_i;
      assign ar_prot_o  = ar_prot_i;
      assign ar_lock_o  = ar_lock_i;

      assign r_valid_o = r_valid_i;
      assign r_ready_o = r_ready_i;
      assign r_data_o  = r_data_i;
      assign r_id_o    = r_id_i;
      assign r_resp_o  = r_resp_i;
      assign r_last_o  = r_last_i;

      assign aw_ready_o = aw_ready_i;
      assign aw_valid_o = aw_valid_i;
      assign aw_addr_o  = aw_addr_i;
      assign aw_id_o    = aw_id_i;
      assign aw_len_o   = aw_len_i;
      assign aw_size_o  = aw_size_i;
      assign aw_burst_o = aw_burst_i;
      assign aw_snoop_o = aw_snoop_i;
      assign aw_domain_o = aw_domain_i;
      assign aw_cache_o = aw_cache_i;
      assign aw_prot_o  = aw_prot_i;
      assign aw_bar_o   = aw_bar_i;

      assign w_valid_o = w_valid_i;
      assign w_ready_o = w_ready_i;
      assign w_data_o  = w_data_i;
      assign w_strb_o  = w_strb_i;
      assign w_last_o  = w_last_i;

      assign b_valid_o = b_valid_i;
      assign b_ready_o = b_ready_i;
      assign b_id_o    = b_id_i;
      assign b_resp_o  = b_resp_i;
    end else if (USE_CLK_EN) begin : g_clken
      // ---------------------------------------------------------------------
      // clk_en 采样模式（手册 §5.3）：所有 SYS 侧推进都以采样后的 clk_en 为 tick。
      // CPU→SYS 通道写侧每拍可入队、读侧只在 tick 出队；SYS→CPU 通道写侧只在
      // tick 入队、读侧每拍可出队。tick 不产生时队首 valid/数据保持稳定。
      // ---------------------------------------------------------------------
      logic clk_en_q;

      always_ff @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) clk_en_q <= 1'b0;
        else          clk_en_q <= axim_clk_en_i;
      end

      // AR：CPU → SYS
      openpif_bus_sync_fifo #(.WIDTH(ARW), .DEPTH(BUS_DEPTH)) u_ar_fifo (
          .clk_i(clk_i), .rst_n_i(rst_n_i),
          .wr_valid_i(ar_valid_i), .wr_ready_o(ar_ready_o),
          .wr_data_i({ar_addr_i, ar_id_i, ar_len_i, ar_size_i, ar_burst_i,
                      ar_snoop_i, ar_domain_i, ar_cache_i, ar_prot_i, ar_lock_i}),
          .wr_tick_i(1'b1),
          .rd_valid_o(ar_valid_o), .rd_ready_i(ar_ready_i),
          .rd_data_o({ar_addr_o, ar_id_o, ar_len_o, ar_size_o, ar_burst_o,
                      ar_snoop_o, ar_domain_o, ar_cache_o, ar_prot_o, ar_lock_o}),
          .rd_tick_i(clk_en_q)
      );

      // R：SYS → CPU
      openpif_bus_sync_fifo #(.WIDTH(RW), .DEPTH(BUS_DEPTH)) u_r_fifo (
          .clk_i(clk_i), .rst_n_i(rst_n_i),
          .wr_valid_i(r_valid_i), .wr_ready_o(r_ready_o),
          .wr_data_i({r_data_i, r_id_i, r_resp_i, r_last_i}),
          .wr_tick_i(clk_en_q),
          .rd_valid_o(r_valid_o), .rd_ready_i(r_ready_i),
          .rd_data_o({r_data_o, r_id_o, r_resp_o, r_last_o}),
          .rd_tick_i(1'b1)
      );

      // AW：CPU → SYS
      openpif_bus_sync_fifo #(.WIDTH(AWW), .DEPTH(BUS_DEPTH)) u_aw_fifo (
          .clk_i(clk_i), .rst_n_i(rst_n_i),
          .wr_valid_i(aw_valid_i), .wr_ready_o(aw_ready_o),
          .wr_data_i({aw_addr_i, aw_id_i, aw_len_i, aw_size_i, aw_burst_i,
                      aw_snoop_i, aw_domain_i, aw_cache_i, aw_prot_i, aw_bar_i}),
          .wr_tick_i(1'b1),
          .rd_valid_o(aw_valid_o), .rd_ready_i(aw_ready_i),
          .rd_data_o({aw_addr_o, aw_id_o, aw_len_o, aw_size_o, aw_burst_o,
                      aw_snoop_o, aw_domain_o, aw_cache_o, aw_prot_o, aw_bar_o}),
          .rd_tick_i(clk_en_q)
      );

      // W：CPU → SYS
      openpif_bus_sync_fifo #(.WIDTH(WW), .DEPTH(BUS_DEPTH)) u_w_fifo (
          .clk_i(clk_i), .rst_n_i(rst_n_i),
          .wr_valid_i(w_valid_i), .wr_ready_o(w_ready_o),
          .wr_data_i({w_data_i, w_strb_i, w_last_i}),
          .wr_tick_i(1'b1),
          .rd_valid_o(w_valid_o), .rd_ready_i(w_ready_i),
          .rd_data_o({w_data_o, w_strb_o, w_last_o}),
          .rd_tick_i(clk_en_q)
      );

      // B：SYS → CPU
      openpif_bus_sync_fifo #(.WIDTH(BUS_ID_W + 2), .DEPTH(BUS_DEPTH)) u_b_fifo (
          .clk_i(clk_i), .rst_n_i(rst_n_i),
          .wr_valid_i(b_valid_i), .wr_ready_o(b_ready_o),
          .wr_data_i({b_id_i, b_resp_i}),
          .wr_tick_i(clk_en_q),
          .rd_valid_o(b_valid_o), .rd_ready_i(b_ready_i),
          .rd_data_o({b_id_o, b_resp_o}),
          .rd_tick_i(1'b1)
      );
    end else begin : g_fifo
      // 注意：`full_o` 是「已满」指示，ready 必须取反。原实现把 full 直接接到 ready，
      // 复位后（空 FIFO）ready 恒 0 → 事务永远发不出去；满时反而给出 ready →
      // 覆盖未读数据（M-11）。
      logic ar_empty, r_empty, aw_empty, w_empty, b_empty;
      logic ar_full, r_full, aw_full, w_full, b_full;

      openpif_bus_async_fifo #(.WIDTH(ARW), .DEPTH(BUS_DEPTH)) u_ar_fifo (
          .wr_clk_i(clk_i), .wr_rst_n_i(rst_n_i),
          .wr_valid_i(ar_valid_i), .full_o(ar_full),
          .wr_data_i({ar_addr_i, ar_id_i, ar_len_i, ar_size_i, ar_burst_i,
                      ar_snoop_i, ar_domain_i, ar_cache_i, ar_prot_i, ar_lock_i}),
          .rd_clk_i(sys_clk_i), .rd_rst_n_i(rst_n_i),
          .empty_o(ar_empty),
          .rd_data_o({ar_addr_o, ar_id_o, ar_len_o, ar_size_o, ar_burst_o,
                      ar_snoop_o, ar_domain_o, ar_cache_o, ar_prot_o, ar_lock_o}),
          .rd_ready_i(ar_ready_i)
      );
      assign ar_valid_o = !ar_empty;
      assign ar_ready_o = !ar_full;

      openpif_bus_async_fifo #(.WIDTH(RW), .DEPTH(BUS_DEPTH)) u_r_fifo (
          .wr_clk_i(sys_clk_i), .wr_rst_n_i(rst_n_i),
          .wr_valid_i(r_valid_i), .full_o(r_full),
          .wr_data_i({r_data_i, r_id_i, r_resp_i, r_last_i}),
          .rd_clk_i(clk_i), .rd_rst_n_i(rst_n_i),
          .empty_o(r_empty),
          .rd_data_o({r_data_o, r_id_o, r_resp_o, r_last_o}),
          .rd_ready_i(r_ready_i)
      );
      assign r_valid_o = !r_empty;
      assign r_ready_o = !r_full;

      openpif_bus_async_fifo #(.WIDTH(AWW), .DEPTH(BUS_DEPTH)) u_aw_fifo (
          .wr_clk_i(clk_i), .wr_rst_n_i(rst_n_i),
          .wr_valid_i(aw_valid_i), .full_o(aw_full),
          .wr_data_i({aw_addr_i, aw_id_i, aw_len_i, aw_size_i, aw_burst_i,
                      aw_snoop_i, aw_domain_i, aw_cache_i, aw_prot_i, aw_bar_i}),
          .rd_clk_i(sys_clk_i), .rd_rst_n_i(rst_n_i),
          .empty_o(aw_empty),
          .rd_data_o({aw_addr_o, aw_id_o, aw_len_o, aw_size_o, aw_burst_o,
                      aw_snoop_o, aw_domain_o, aw_cache_o, aw_prot_o, aw_bar_o}),
          .rd_ready_i(aw_ready_i)
      );
      assign aw_valid_o = !aw_empty;
      assign aw_ready_o = !aw_full;

      openpif_bus_async_fifo #(.WIDTH(WW), .DEPTH(BUS_DEPTH)) u_w_fifo (
          .wr_clk_i(clk_i), .wr_rst_n_i(rst_n_i),
          .wr_valid_i(w_valid_i), .full_o(w_full),
          .wr_data_i({w_data_i, w_strb_i, w_last_i}),
          .rd_clk_i(sys_clk_i), .rd_rst_n_i(rst_n_i),
          .empty_o(w_empty),
          .rd_data_o({w_data_o, w_strb_o, w_last_o}),
          .rd_ready_i(w_ready_i)
      );
      assign w_valid_o = !w_empty;
      assign w_ready_o = !w_full;

      openpif_bus_async_fifo #(.WIDTH(BUS_ID_W + 2), .DEPTH(BUS_DEPTH)) u_b_fifo (
          .wr_clk_i(sys_clk_i), .wr_rst_n_i(rst_n_i),
          .wr_valid_i(b_valid_i), .full_o(b_full),
          .wr_data_i({b_id_i, b_resp_i}),
          .rd_clk_i(clk_i), .rd_rst_n_i(rst_n_i),
          .empty_o(b_empty),
          .rd_data_o({b_id_o, b_resp_o}),
          .rd_ready_i(b_ready_i)
      );
      assign b_valid_o = !b_empty;
      assign b_ready_o = !b_full;
    end
  endgenerate

endmodule
