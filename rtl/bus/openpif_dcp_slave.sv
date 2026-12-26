// openpif_dcp_slave.sv — DCP（Data Coherency Port）AXI4 从口（SI-B3）
//
// 职责
//   1) 接收外部 DMA 的 AXI4 读/写，按手册 §6.1 / §11.2.2（表 6.6）做准入检查：
//      AxBURST=INCR、AxLEN∈{0,3}、AxSIZE=log2(DATA_W/8)、AxCACHE∈{1111,1011,0111}、
//      AxLOCK=0；LEN=0 地址按 beat 对齐、LEN=3 地址按 4 beat 对齐且 WSTRB 全 1。
//      任一不满足：照常完成握手并回 OKAY→SLVERR（不访问 L2，也不发 EXOKAY）；
//   2) 每方向 8 笔 outstanding（`OSTD`），5-bit AxID 由本模块终结；同一 ID 未完成
//      期间 `arready/awready` 拉低，保证同 ID 传输顺序；
//   3) 后端是**行粒度**接口：读请求返回 64 B 行数据（`be_rsp_data`），写请求按
//      32 B 粒度发出（`be_req_wdata/_wstrb`），由 L2 CIU 端口承载，DCP 的 5-bit ID
//      不进入主口 BUS_ID_W 空间（两套编号互不复用）。
//
// 关键不变量
//   I-1 `rvalid/bvalid` 不依赖 `rready/bready`；数据/ID/响应在握手前保持稳定。
//   I-2 AR/AW 队列只保存地址信息；引擎串行完成队头事务（不同 ID 也按序返回，
//       是 AXI 允许的子集）。队头在 R last / B 握手时出队。
//   I-3 非法属性不产生后端请求；读仍回满拍数（rlast 正确），写吞掉 W beat 后回
//       SLVERR，避免总线挂死。
//   I-4 写数据先落到 64 B 行缓冲，再按 32 B 粒度拆成 1~2 笔后端写；`WSTRB` 只在
//       对应字节置位，LEN=0 允许任意字节使能。
//
// @spec-ref spec/design/microarch/l2_bus.md §9.2（DCP 准入与 8 并发）
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §6.1/§6.3
module openpif_dcp_slave
  import openpif_params_pkg::*;
#(
    parameter int DATA_W = DCP_DATA_W,   // 32/64/128（手册默认 128）
    parameter int ADDR_W = PA_W,
    parameter int ID_W   = DCP_ID_W,     // 5
    parameter int OSTD   = 8
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,
    // ---- AXI4 从口 --------------------------------------------------------
    input  logic [ID_W-1:0]             s_arid,
    input  logic [ADDR_W-1:0]           s_araddr,
    input  logic [7:0]                  s_arlen,
    input  logic [2:0]                  s_arsize,
    input  logic [1:0]                  s_arburst,
    input  logic                        s_arlock,
    input  logic [3:0]                  s_arcache,
    input  logic [2:0]                  s_arprot,
    input  logic                        s_aruser,
    input  logic                        s_arvalid,
    output logic                        s_arready,
    output logic [DATA_W-1:0]           s_rdata,
    output logic [ID_W-1:0]             s_rid,
    output logic [1:0]                  s_rresp,
    output logic                        s_rlast,
    output logic                        s_rvalid,
    input  logic                        s_rready,
    input  logic [ID_W-1:0]             s_awid,
    input  logic [ADDR_W-1:0]           s_awaddr,
    input  logic [7:0]                  s_awlen,
    input  logic [2:0]                  s_awsize,
    input  logic [1:0]                  s_awburst,
    input  logic                        s_awlock,
    input  logic [3:0]                  s_awcache,
    input  logic [2:0]                  s_awprot,
    input  logic                        s_awuser,
    input  logic                        s_awvalid,
    output logic                        s_awready,
    input  logic [DATA_W-1:0]           s_wdata,
    input  logic [(DATA_W/8)-1:0]       s_wstrb,
    input  logic                        s_wlast,
    input  logic                        s_wvalid,
    output logic                        s_wready,
    output logic [ID_W-1:0]             s_bid,
    output logic [1:0]                  s_bresp,
    output logic                        s_bvalid,
    input  logic                        s_bready,
    // ---- L2 行粒度后端 ----------------------------------------------------
    output logic                        be_req_valid,
    input  logic                        be_req_ready,
    output logic                        be_req_wr,
    output logic [ADDR_W-1:0]           be_req_addr,
    output logic [255:0]                be_req_wdata,
    output logic [31:0]                 be_req_wstrb,
    input  logic                        be_rsp_valid,
    output logic                        be_rsp_ready,
    input  logic [511:0]                be_rsp_data,
    input  logic                        be_rsp_err
);

  localparam int BEAT_BYTES  = DATA_W / 8;
  localparam int BURST_BYTES = 4 * BEAT_BYTES;      // LEN=3：4 拍
  localparam int LINE_BYTES  = 64;                  // L2 行
  localparam int OFF_W       = $clog2(BEAT_BYTES);
  localparam int PTR_W       = (OSTD > 1) ? $clog2(OSTD) : 1;
  localparam logic [2:0] SIZE_LEGAL = 3'($clog2(BEAT_BYTES));
  localparam logic [BEAT_BYTES-1:0] STRB_ALL = '1;

  localparam logic [3:0] CACHE_1111 = 4'b1111;
  localparam logic [3:0] CACHE_1011 = 4'b1011;
  localparam logic [3:0] CACHE_0111 = 4'b0111;

  // ---- 准入检查（手册 §6.1：不满足即 SLVERR，不是 DECERR）----------------
  function automatic logic dcp_req_legal(
      input logic [ADDR_W-1:0] addr,
      input logic [7:0]        len,
      input logic [2:0]        size,
      input logic [1:0]        burst,
      input logic              lock,
      input logic [3:0]        cache
  );
    logic ok;
    ok = (burst == 2'b01) &&               // INCR
         (size == SIZE_LEGAL) &&           // 128b → 3'b100
         (lock == 1'b0) &&
         ((cache == CACHE_1111) || (cache == CACHE_1011) || (cache == CACHE_0111)) &&
         ((len == 8'd0) || (len == 8'd3));
    if (len == 8'd0) begin
      ok = ok && (addr[OFF_W-1:0] == '0);
    end
    if (len == 8'd3) begin
      ok = ok && (addr[$clog2(BURST_BYTES)-1:0] == '0);
    end
    return ok;
  endfunction

  typedef struct packed {
    logic [ID_W-1:0]   id;
    logic [ADDR_W-1:0] addr;
    logic [7:0]        len;
    logic              legal;
  } dcp_ent_t;

  // ---- 地址队列（每方向 OSTD 项，独立 outstanding）-----------------------
  dcp_ent_t          ar_q [OSTD];
  dcp_ent_t          aw_q [OSTD];
  logic [PTR_W-1:0]  ar_head_q, ar_tail_q;
  logic [PTR_W-1:0]  aw_head_q, aw_tail_q;
  logic [PTR_W:0]    ar_cnt_q, aw_cnt_q;
  logic [(1<<ID_W)-1:0] ar_id_busy_q, aw_id_busy_q;

  logic ar_legal_w, aw_legal_w;
  assign ar_legal_w = dcp_req_legal(s_araddr, s_arlen, s_arsize, s_arburst,
                                    s_arlock, s_arcache);
  assign aw_legal_w = dcp_req_legal(s_awaddr, s_awlen, s_awsize, s_awburst,
                                    s_awlock, s_awcache);

  assign s_arready = (ar_cnt_q < OSTD) && !ar_id_busy_q[s_arid];
  assign s_awready = (aw_cnt_q < OSTD) && !aw_id_busy_q[s_awid];
  wire ar_push = s_arvalid && s_arready;
  wire aw_push = s_awvalid && s_awready;

  // =========================================================================
  // 1. 读引擎：AR → 后端行读 → R beats
  // =========================================================================
  typedef enum logic [1:0] {
    R_IDLE = 2'd0,
    R_REQ  = 2'd1,
    R_WAIT = 2'd2,
    R_BEAT = 2'd3
  } r_st_e;

  r_st_e          r_st_q;
  dcp_ent_t       r_cur_q;
  logic [511:0]   r_line_q;
  logic [8:0]     r_idx_q;
  logic [8:0]     r_total_q;      // len+1（非法 LEN 也按真实拍数收尾）
  logic           r_err_q;

  wire [8:0] r_beats_w = {1'b0, s_arlen} + 9'd1;
  wire       rd_be_req = (r_st_q == R_REQ) && r_cur_q.legal;
  wire [ADDR_W-1:0] rd_line_addr = {r_cur_q.addr[ADDR_W-1:6], 6'b0};
  wire [31:0]       r_beat_off   = {26'b0, r_cur_q.addr[5:0]} +
                                   r_idx_q * BEAT_BYTES;

  assign s_rvalid = (r_st_q == R_BEAT);
  assign s_rid    = r_cur_q.id;
  assign s_rlast  = (r_st_q == R_BEAT) && (r_idx_q == (r_total_q - 9'd1));
  assign s_rresp  = ((r_cur_q.legal && !r_err_q) ? 2'b00 : 2'b10);  // OKAY / SLVERR
  assign s_rdata  = r_line_q[r_beat_off*8 +: DATA_W];

  // =========================================================================
  // 2. 写引擎：AW → W beats → 32 B 后端写 → B
  // =========================================================================
  typedef enum logic [2:0] {
    W_IDLE  = 3'd0,
    W_BEAT  = 3'd1,
    W_ISSUE = 3'd2,
    W_WAIT  = 3'd3,
    W_RESP  = 3'd4
  } w_st_e;

  w_st_e          w_st_q;
  dcp_ent_t       w_cur_q;
  logic [511:0]   wr_buf_q;
  logic [63:0]    wr_strb_q;
  logic [8:0]     w_idx_q;
  logic           w_bad_q;
  logic           w_err_q;
  logic           w_chunk_q;      // 0 = 低 32 B，1 = 高 32 B

  wire [ADDR_W-1:0] wr_line_addr = {w_cur_q.addr[ADDR_W-1:6], 6'b0};
  wire [31:0]       wr_beat_off  = {26'b0, w_cur_q.addr[5:0]} +
                                   w_idx_q * BEAT_BYTES;
  wire [31:0] wr_chunk_strb = wr_strb_q[{w_chunk_q, 5'b0} +: 32];
  wire [255:0] wr_chunk_data = wr_buf_q[{w_chunk_q, 8'b0} +: 256];
  wire [ADDR_W-1:0] wr_chunk_addr = wr_line_addr | {{(ADDR_W-6){1'b0}}, w_chunk_q, 5'b0};
  wire wr_be_req = (w_st_q == W_ISSUE) && (wr_chunk_strb != 32'd0);

  assign s_bvalid = (w_st_q == W_RESP);
  assign s_bid    = w_cur_q.id;
  assign s_bresp  = (w_err_q || w_bad_q || !w_cur_q.legal) ? 2'b10 : 2'b00;

  assign s_wready = (w_st_q == W_BEAT);

  // W beat 落缓冲（组合算出下一拍值，避免非阻塞部分赋值叠加）
  logic [511:0] wr_buf_d;
  logic [63:0]  wr_strb_d;
  logic         w_bad_d;
  always_comb begin
    wr_buf_d  = wr_buf_q;
    wr_strb_d = wr_strb_q;
    w_bad_d   = w_bad_q;
    if ((w_st_q == W_BEAT) && s_wvalid && w_cur_q.legal) begin
      for (int b = 0; b < BEAT_BYTES; b++) begin
        if (s_wstrb[b]) begin
          wr_buf_d[(wr_beat_off + b)*8 +: 8] = s_wdata[b*8 +: 8];
          wr_strb_d[wr_beat_off + b]         = 1'b1;
        end
      end
      // LEN=3（64 B 全行写）要求每拍 WSTRB 全 1（手册 §6.1）
      if ((w_cur_q.len == 8'd3) && (s_wstrb != STRB_ALL)) begin
        w_bad_d = 1'b1;
      end
    end
  end

  // =========================================================================
  // 3. 后端仲裁（读优先；同一时刻只有一个后端事务）
  // =========================================================================
  typedef enum logic [1:0] {
    BE_NONE = 2'd0,
    BE_RD   = 2'd1,
    BE_WR   = 2'd2
  } be_own_e;

  be_own_e be_own_q;
  wire be_sel_rd = (be_own_q == BE_NONE) && rd_be_req;
  wire be_sel_wr = (be_own_q == BE_NONE) && !rd_be_req && wr_be_req;
  wire be_gnt    = be_req_valid && be_req_ready;
  wire rd_be_gnt = be_gnt && be_sel_rd;
  wire wr_be_gnt = be_gnt && be_sel_wr;
  wire rd_be_rsp = be_rsp_valid && (be_own_q == BE_RD);
  wire wr_be_rsp = be_rsp_valid && (be_own_q == BE_WR);

  assign be_req_valid = be_sel_rd || be_sel_wr;
  assign be_req_wr    = be_sel_wr;
  assign be_req_addr  = be_sel_rd ? rd_line_addr : wr_chunk_addr;
  assign be_req_wdata = be_sel_wr ? wr_chunk_data : 256'd0;
  assign be_req_wstrb = be_sel_wr ? wr_chunk_strb : 32'd0;
  assign be_rsp_ready = (be_own_q != BE_NONE);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      be_own_q    <= BE_NONE;
      for (int i = 0; i < OSTD; i++) begin
        ar_q[i] <= '0;
        aw_q[i] <= '0;
      end
      ar_head_q   <= '0;
      ar_tail_q   <= '0;
      aw_head_q   <= '0;
      aw_tail_q   <= '0;
      ar_cnt_q    <= '0;
      aw_cnt_q    <= '0;
      ar_id_busy_q <= '0;
      aw_id_busy_q <= '0;
      r_st_q      <= R_IDLE;
      r_cur_q     <= '0;
      r_line_q    <= '0;
      r_idx_q     <= '0;
      r_total_q   <= '0;
      r_err_q     <= 1'b0;
      w_st_q      <= W_IDLE;
      w_cur_q     <= '0;
      wr_buf_q    <= '0;
      wr_strb_q   <= '0;
      w_idx_q     <= '0;
      w_bad_q     <= 1'b0;
      w_err_q     <= 1'b0;
      w_chunk_q   <= 1'b0;
    end else begin
      // ---- 后端 owner ----------------------------------------------------
      if (be_gnt) begin
        be_own_q <= be_sel_rd ? BE_RD : BE_WR;
      end else if (be_rsp_valid && (be_own_q != BE_NONE)) begin
        be_own_q <= BE_NONE;
      end

      // ---- AR 入队 -------------------------------------------------------
      if (ar_push) begin
        ar_q[ar_tail_q] <= '{id: s_arid, addr: s_araddr, len: s_arlen,
                             legal: ar_legal_w};
        ar_tail_q       <= ar_tail_q + PTR_W'(1);
        ar_cnt_q        <= ar_cnt_q + 1'b1;
        ar_id_busy_q[s_arid] <= 1'b1;
      end

      // ---- 读引擎 --------------------------------------------------------
      unique case (r_st_q)
        R_IDLE: begin
          if (ar_cnt_q != '0) begin
            r_cur_q   <= ar_q[ar_head_q];
            r_idx_q   <= '0;
            r_total_q <= {1'b0, ar_q[ar_head_q].len} + 9'd1;
            r_err_q   <= 1'b0;
            r_st_q    <= ar_q[ar_head_q].legal ? R_REQ : R_BEAT;
          end
        end
        R_REQ: begin
          if (rd_be_gnt) r_st_q <= R_WAIT;
        end
        R_WAIT: begin
          if (rd_be_rsp) begin
            r_line_q <= be_rsp_data;
            r_err_q  <= be_rsp_err;
            r_st_q   <= R_BEAT;
          end
        end
        R_BEAT: begin
          if (s_rvalid && s_rready) begin
            if (s_rlast) begin
              ar_head_q <= ar_head_q + PTR_W'(1);
              ar_cnt_q  <= ar_cnt_q - 1'b1;
              ar_id_busy_q[r_cur_q.id] <= 1'b0;
              r_st_q    <= R_IDLE;
            end else begin
              r_idx_q <= r_idx_q + 9'd1;
            end
          end
        end
        default: r_st_q <= R_IDLE;
      endcase

      // ---- AW 入队 -------------------------------------------------------
      if (aw_push) begin
        aw_q[aw_tail_q] <= '{id: s_awid, addr: s_awaddr, len: s_awlen,
                             legal: aw_legal_w};
        aw_tail_q       <= aw_tail_q + PTR_W'(1);
        aw_cnt_q        <= aw_cnt_q + 1'b1;
        aw_id_busy_q[s_awid] <= 1'b1;
      end

      // ---- 写引擎 --------------------------------------------------------
      unique case (w_st_q)
        W_IDLE: begin
          if (aw_cnt_q != '0) begin
            w_cur_q  <= aw_q[aw_head_q];
            wr_buf_q <= '0;
            wr_strb_q <= '0;
            w_idx_q  <= '0;
            w_bad_q  <= 1'b0;
            w_err_q  <= 1'b0;
            w_chunk_q <= 1'b0;
            w_st_q   <= W_BEAT;
          end
        end
        W_BEAT: begin
          wr_buf_q  <= wr_buf_d;
          wr_strb_q <= wr_strb_d;
          w_bad_q   <= w_bad_d;
          if (s_wvalid) begin
            if (s_wlast) begin
              // 当前拍已并入 w_bad_d；非法属性/坏 strobe 直接回 SLVERR
              if (w_cur_q.legal && !w_bad_d) begin
                w_st_q <= W_ISSUE;
              end else begin
                w_st_q <= W_RESP;
              end
            end else begin
              w_idx_q <= w_idx_q + 9'd1;
            end
          end
        end
        W_ISSUE: begin
          if (wr_chunk_strb == 32'd0) begin
            if (!w_chunk_q) begin
              w_chunk_q <= 1'b1;
            end else begin
              w_st_q <= W_RESP;
            end
          end else if (wr_be_gnt) begin
            w_st_q <= W_WAIT;
          end
        end
        W_WAIT: begin
          if (wr_be_rsp) begin
            if (be_rsp_err) w_err_q <= 1'b1;
            if (!w_chunk_q) begin
              w_chunk_q <= 1'b1;
              w_st_q    <= W_ISSUE;
            end else begin
              w_st_q <= W_RESP;
            end
          end
        end
        W_RESP: begin
          if (s_bvalid && s_bready) begin
            aw_head_q <= aw_head_q + PTR_W'(1);
            aw_cnt_q  <= aw_cnt_q - 1'b1;
            aw_id_busy_q[w_cur_q.id] <= 1'b0;
            w_st_q    <= W_IDLE;
          end
        end
        default: w_st_q <= W_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 4. AXI4 协议检查（TB 之外的常驻自检；仿真专用）
  // =========================================================================
`ifndef SYNTHESIS
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (s_arvalid && !s_arready) |=> s_arvalid)
    else $error("dcp_slave: ARVALID dropped before ARREADY");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (s_awvalid && !s_awready) |=> s_awvalid)
    else $error("dcp_slave: AWVALID dropped before AWREADY");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (s_wvalid && !s_wready) |=> s_wvalid)
    else $error("dcp_slave: WVALID dropped before WREADY");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (s_rvalid && !s_rready) |=> s_rvalid)
    else $error("dcp_slave: RVALID dropped before RREADY");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (s_bvalid && !s_bready) |=> s_bvalid)
    else $error("dcp_slave: BVALID dropped before BREADY");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      s_rvalid |-> (s_rresp == 2'b00 || s_rresp == 2'b10))
    else $error("dcp_slave: RRESP must be OKAY or SLVERR");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      s_bvalid |-> (s_bresp == 2'b00 || s_bresp == 2'b10))
    else $error("dcp_slave: BRESP must be OKAY or SLVERR");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (ar_cnt_q <= OSTD) && (aw_cnt_q <= OSTD))
    else $error("dcp_slave: outstanding count exceeded OSTD");
`endif

  // 未使用但属于手册端口的属性位（保留给 SoC 分区/权限扩展）
  logic unused_attrs;
  assign unused_attrs = &{1'b0, s_arprot, s_aruser, s_awprot, s_awuser};

endmodule
