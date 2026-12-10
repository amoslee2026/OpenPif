// tb_l2_axi_slave.svh — L2/BUS TB 用的最小 AXI4/ACE-lite 从模型（含 include）
//
// 提供的语义
//   * 读：AR 入队（深度 8）→ 固定 4 beat（AXLEN=3）返回镜像数据 beat_data()；
//     每个 ID 独立在飞，R 通道按入队顺序服务；
//   * 写：AW 入队，W beat **按 AW 接受顺序**归给队头 burst，每笔必须恰好收到
//     AWLEN+1 拍且最后一拍带 WLAST；否则 `beat_err_cnt` 计数（W 通道没有 WID，
//     AXI 要求 W 顺序与 AW 顺序一致，两笔 burst 的 W beat 交错无法被从端区分）。
//     burst 收齐后落 `wr_mem[addr]` 并回 B(OKAY)；
//   * 错误注入：`err_addr_q` 命中的读返回 `rresp_val`（默认 SLVERR=4'd2，可注入
//     EXOKAY=4'b0100 等非错误码），`err_aw_q` 命中的写返回 SLVERR；
//   * 记录：`aw_addr_log[]`/`aw_id_log[]` 按顺序保存每个被接受的 AW（**完整 40 bit**，
//     供「写回地址是 victim 而不是 miss 地址」的检查）；`wr_mem` 仍按 addr[13:6] 落行；
//   * 统计：`ar_cnt`/`aw_cnt`/`w_cnt`/`beat_err_cnt` 供 TB 断言。
//
// 数据镜像（TB 用同一函数预测）
//   beat_data(addr, beat) = {addr[39:6], 2'b00, beat[1:0], 64'h0123_4567_89AB_CDEF}
module axi_slave_model #(
    parameter int LAT = 1
) (
    input  logic         clk,
    input  logic         rst_n,
    // AR
    input  logic [3:0]   arid,
    input  logic [39:0]  araddr,
    input  logic [7:0]   arlen,
    input  logic         arvalid,
    output logic         arready,
    // R
    output logic [3:0]   rid,
    output logic [127:0] rdata,
    output logic [3:0]   rresp,
    output logic         rlast,
    output logic         rvalid,
    input  logic         rready,
    // AW
    input  logic [3:0]   awid,
    input  logic [39:0]  awaddr,
    input  logic [7:0]   awlen,
    input  logic         awvalid,
    output logic         awready,
    // W
    input  logic [127:0] wdata,
    input  logic [15:0]  wstrb,
    input  logic         wlast,
    input  logic         wvalid,
    output logic         wready,
    // B
    output logic [3:0]   bid,
    output logic [1:0]   bresp,
    output logic         bvalid,
    input  logic         bready
);

  localparam int QN = 8;
  localparam int LOGN = 64;

  // 有符号：arready 依赖 (ar_cnt - r_cnt) 的差值，无符号会在完成后下溢
  int ar_cnt = 0;
  int aw_cnt = 0;
  int w_cnt = 0;
  int r_cnt = 0;
  int b_cnt = 0;
  int beat_err_cnt = 0;

  logic [39:0] err_addr_q = 40'hdead_0000;   // 默认不命中
  logic [39:0] err_aw_q   = 40'hdead_0000;
  logic [3:0]  rresp_val  = 4'd2;            // 命中 err_addr_q 时的 RRESP

  // 写回落盘存储（按 64 B 行）
  logic [511:0] wr_mem [0:255];
  int unsigned  wr_line_cnt = 0;

  // AW 接受顺序日志（完整地址）
  logic [39:0] aw_addr_log [0:LOGN-1];
  logic [3:0]  aw_id_log   [0:LOGN-1];
  int          aw_log_n = 0;
  // I-AR-ALIGN 回归点：MSHR 的 AXI 读必须按 64 B 行地址发（可缓存读的请求方
  //   可以给 8 B 粒度地址）；非块对齐 AR 计数由 TB 断言为 0
  int          ar_misalign_cnt = 0;

  // ---- 读队列 ------------------------------------------------------------
  logic [3:0]  rd_id_q  [0:QN-1];
  logic [39:0] rd_addr_q[0:QN-1];
  int          rd_head, rd_tail;

  // ---- 写响应队列 --------------------------------------------------------
  logic [3:0]  bq_id_q [0:QN-1];
  logic [1:0]  bq_resp_q[0:QN-1];
  int          bq_head, bq_tail;

  // ---- 写 burst 队列（AW 接受顺序）--------------------------------------
  logic [39:0]  awq_addr [0:QN-1];
  logic [3:0]   awq_id   [0:QN-1];
  int           awq_len  [0:QN-1];
  int           awq_beat [0:QN-1];
  int           awq_head, awq_tail;
  logic [511:0] w_line_q;

  int           r_beat;
  logic [127:0] r_data_q;
  logic         r_active;
  logic [3:0]   r_id_q;
  logic [39:0]  r_addr_q;
  logic [3:0]   r_resp_q;
  int           r_wait;

  function automatic logic [127:0] beat_data(input logic [39:0] a, input int b);
    beat_data = {a[39:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction

  assign arready = (ar_cnt - r_cnt) < QN;
  assign awready = 1'b1;
  assign wready  = (awq_head != awq_tail);   // 只有存在未完成的 AW 才收 W
  assign bvalid  = (bq_head != bq_tail);
  assign bid     = bq_id_q[bq_head % QN];
  assign bresp   = bq_resp_q[bq_head % QN];
  assign rvalid  = r_active;
  assign rid     = r_id_q;
  assign rdata   = r_data_q;
  assign rresp   = r_resp_q;
  assign rlast   = (r_beat == 3);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_head  <= 0;
      rd_tail  <= 0;
      bq_head  <= 0;
      bq_tail  <= 0;
      awq_head <= 0;
      awq_tail <= 0;
      w_line_q <= '0;
      r_active <= 1'b0;
      r_beat   <= 0;
      r_data_q <= '0;
      r_wait   <= 0;
      r_resp_q <= 4'd0;
      ar_cnt   <= 0;
      aw_cnt   <= 0;
      w_cnt    <= 0;
      r_cnt    <= 0;
      b_cnt    <= 0;
      beat_err_cnt <= 0;
      aw_log_n <= 0;
      wr_line_cnt <= 0;
      ar_misalign_cnt <= 0;
    end else begin
      // AR 入队
      if (arvalid && arready) begin
        rd_id_q[rd_tail % QN]   <= arid;
        rd_addr_q[rd_tail % QN] <= araddr;
        rd_tail  <= rd_tail + 1;
        ar_cnt   <= ar_cnt + 1;
        if (araddr[5:0] != 6'd0) ar_misalign_cnt <= ar_misalign_cnt + 1;
        if (araddr == err_addr_q) begin
          $display("[slave] AR err addr=%h", araddr);
        end
      end

      // R 通道
      if (r_active && rready) begin
        r_cnt  <= r_cnt + 1;
        if (r_beat == 3) begin
          r_active <= 1'b0;
          r_beat   <= 0;
        end else begin
          r_beat   <= r_beat + 1;
          r_data_q <= beat_data(r_addr_q, r_beat + 1);
        end
      end else if (!r_active && (rd_head != rd_tail)) begin
        if (r_wait >= LAT) begin
          r_active <= 1'b1;
          r_id_q   <= rd_id_q[rd_head % QN];
          r_addr_q <= rd_addr_q[rd_head % QN];
          r_data_q <= beat_data(rd_addr_q[rd_head % QN], 0);
          r_beat   <= 0;
          r_resp_q <= (rd_addr_q[rd_head % QN] == err_addr_q) ? rresp_val : 4'd0;
          r_wait   <= 0;
          rd_head  <= rd_head + 1;
        end else begin
          r_wait <= r_wait + 1;
        end
      end

      // AW 入队（记录完整地址 + ID，按接受顺序）
      if (awvalid && awready) begin
        awq_addr[awq_tail % QN] <= awaddr;
        awq_id[awq_tail % QN]   <= awid;
        awq_len[awq_tail % QN]  <= awlen;
        awq_beat[awq_tail % QN] <= 0;
        awq_tail <= awq_tail + 1;
        aw_cnt   <= aw_cnt + 1;
        if (aw_log_n < LOGN) begin
          aw_addr_log[aw_log_n] <= awaddr;
          aw_id_log[aw_log_n]   <= awid;
          aw_log_n              <= aw_log_n + 1;
        end
      end

      // W beat 归给队头 AW（W 无 ID，顺序即 AW 顺序）
      if (wvalid && wready) begin
        w_cnt <= w_cnt + 1;
        if (awq_head == awq_tail) begin
          beat_err_cnt <= beat_err_cnt + 1;     // 无 AW 的孤立 W beat
        end else begin
          w_line_q[awq_beat[awq_head] * 128 +: 128] <= wdata;
          if (wlast) begin
            if (awq_beat[awq_head] != awq_len[awq_head]) begin
              beat_err_cnt <= beat_err_cnt + 1; // WLAST 与 AWLEN 不符
            end
            wr_mem[awq_addr[awq_head][13:6]] <= {wdata, w_line_q[383:0]};
            wr_line_cnt <= wr_line_cnt + 1;
            bq_id_q[bq_tail % QN]   <= awq_id[awq_head];
            bq_resp_q[bq_tail % QN] <= (awq_addr[awq_head] == err_aw_q) ? 2'd2 : 2'd0;
            bq_tail  <= bq_tail + 1;
            awq_head <= awq_head + 1;
          end else begin
            if (awq_beat[awq_head] == awq_len[awq_head]) begin
              beat_err_cnt <= beat_err_cnt + 1; // AWLEN 已满却没有 WLAST
            end
            awq_beat[awq_head] <= awq_beat[awq_head] + 1;
          end
        end
      end

      // B 出队
      if (bvalid && bready) begin
        bq_head <= bq_head + 1;
        b_cnt   <= b_cnt + 1;
      end
    end
  end

endmodule
