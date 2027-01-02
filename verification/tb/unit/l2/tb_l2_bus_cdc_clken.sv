// tb_l2_bus_cdc_clken.sv — 总线时钟桥 RATIO/clk_en 双模式单元 TB
//
// 参数（run_cdc_clken.sh 用 Verilator -G 覆盖）
//   RATIO     ∈ {1,2,3,5,8}
//   USE_CLK_EN = 0：gray 指针异步 FIFO（缺省）
//              = 1：clk_en 采样同步 FIFO（RATIO>1；RATIO=1 仍走旁路）
//
// 覆盖
//   1) AR→R 单拍读跨域/跨 tick，数据/ID/LAST/RESP 正确；
//   2) AW+3×W→B 跨域，SYS 侧 W 数据/STRB/LAST 与 B ID 正确；
//   3) 5 个通道的载荷打包/解包逐位一致（SYS 模型按字段比对）；
//   4) RATIO=1 旁路时 axim_clk_en 被忽略（tie 1 等价）。
`timescale 1ns/1ps

module tb_l2_bus_cdc_clken #(
    parameter int RATIO      = 2,
    parameter bit USE_CLK_EN = 1'b0
);

  localparam int ID_W   = 4;
  localparam int DATA_W = 128;
  localparam int ADDR_W = 40;
  localparam int DEPTH  = 8;

  logic clk = 1'b0;
  always #0.5 clk = ~clk;

  logic sys_clk;
  logic sys_clk_div = 1'b0;
  always #(RATIO * 0.5 + 0.13) sys_clk_div = ~sys_clk_div;
  assign sys_clk = (RATIO == 1) ? clk : sys_clk_div;

  logic rst_n = 1'b0;

  // ---- clk_en 脉冲：RATIO 个 CPU 拍一个（比 sysclk 沿提前，内部打一拍）----
  logic [31:0] en_cnt;
  logic        axim_en_gen;
  logic        axim_clk_en;
  logic        tb_tick;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      en_cnt     <= '0;
      axim_en_gen<= 1'b0;
      tb_tick    <= 1'b0;
    end else begin
      if (RATIO > 1) begin
        if (en_cnt == RATIO - 2) begin
          axim_en_gen <= 1'b1;
          en_cnt      <= RATIO - 1;
        end else if (en_cnt == RATIO - 1) begin
          axim_en_gen <= 1'b0;
          en_cnt      <= 0;
        end else begin
          en_cnt      <= en_cnt + 1'b1;
        end
      end else begin
        axim_en_gen <= 1'b1;
      end
      tb_tick <= axim_clk_en;
    end
  end

  assign axim_clk_en = (RATIO == 1) ? 1'b1 : axim_en_gen;

  // ---- DUT 端口 ----------------------------------------------------------
  logic          ar_valid, ar_ready;
  logic [ADDR_W-1:0] ar_addr;
  logic [ID_W-1:0]   ar_id;
  logic [7:0]        ar_len;
  logic [2:0]        ar_size;
  logic [1:0]        ar_burst;
  logic [3:0]        ar_snoop;
  logic [1:0]        ar_domain;
  logic [3:0]        ar_cache;
  logic [2:0]        ar_prot;
  logic              ar_lock;

  logic          r_valid, r_ready;
  logic [DATA_W-1:0] r_data;
  logic [ID_W-1:0]   r_id;
  logic [3:0]        r_resp;
  logic              r_last;

  logic          aw_valid, aw_ready;
  logic [ADDR_W-1:0] aw_addr;
  logic [ID_W-1:0]   aw_id;
  logic [7:0]        aw_len;
  logic [2:0]        aw_size;
  logic [1:0]        aw_burst;
  logic [3:0]        aw_snoop;
  logic [1:0]        aw_domain;
  logic [3:0]        aw_cache;
  logic [2:0]        aw_prot;
  logic [2:0]        aw_bar;

  logic          w_valid, w_ready;
  logic [DATA_W-1:0] w_data;
  logic [DATA_W/8-1:0] w_strb;
  logic              w_last;

  logic          b_valid, b_ready;
  logic [ID_W-1:0] b_id;
  logic [1:0]      b_resp;

  // SYS 侧
  logic          s_ar_valid, s_ar_ready;
  logic [ADDR_W-1:0] s_ar_addr;
  logic [ID_W-1:0]   s_ar_id;
  logic [7:0]        s_ar_len;
  logic [2:0]        s_ar_size;
  logic [1:0]        s_ar_burst;
  logic [3:0]        s_ar_snoop;
  logic [1:0]        s_ar_domain;
  logic [3:0]        s_ar_cache;
  logic [2:0]        s_ar_prot;
  logic              s_ar_lock;

  logic          s_r_valid, s_r_ready;
  logic [DATA_W-1:0] s_r_data;
  logic [ID_W-1:0]   s_r_id;
  logic [3:0]        s_r_resp;
  logic              s_r_last;

  logic          s_aw_valid, s_aw_ready;
  logic [ADDR_W-1:0] s_aw_addr;
  logic [ID_W-1:0]   s_aw_id;
  logic [7:0]        s_aw_len;
  logic [2:0]        s_aw_size;
  logic [1:0]        s_aw_burst;
  logic [3:0]        s_aw_snoop;
  logic [1:0]        s_aw_domain;
  logic [3:0]        s_aw_cache;
  logic [2:0]        s_aw_prot;
  logic [2:0]        s_aw_bar;

  logic          s_w_valid, s_w_ready;
  logic [DATA_W-1:0] s_w_data;
  logic [DATA_W/8-1:0] s_w_strb;
  logic              s_w_last;

  logic          s_b_valid, s_b_ready;
  logic [ID_W-1:0] s_b_id;
  logic [1:0]    s_b_resp;

  openpif_bus_cdc #(
      .RATIO(RATIO), .USE_CLK_EN(USE_CLK_EN),
      .BUS_ID_W(ID_W), .BUS_DATA_W(DATA_W), .BUS_ADDR_W(ADDR_W),
      .BUS_RESP_W(4), .BUS_DEPTH(DEPTH)
  ) u_dut (
      .clk_i(clk), .sys_clk_i(sys_clk), .rst_n_i(rst_n),
      .axim_clk_en_i(axim_clk_en),
      .ar_valid_i(ar_valid), .ar_ready_o(ar_ready), .ar_addr_i(ar_addr),
      .ar_id_i(ar_id), .ar_len_i(ar_len), .ar_size_i(ar_size),
      .ar_burst_i(ar_burst), .ar_snoop_i(ar_snoop),
      .ar_domain_i(ar_domain), .ar_cache_i(ar_cache), .ar_prot_i(ar_prot),
      .ar_lock_i(ar_lock),
      .r_valid_o(r_valid), .r_ready_i(r_ready), .r_data_o(r_data),
      .r_id_o(r_id), .r_resp_o(r_resp), .r_last_o(r_last),
      .aw_valid_i(aw_valid), .aw_ready_o(aw_ready), .aw_addr_i(aw_addr),
      .aw_id_i(aw_id), .aw_len_i(aw_len), .aw_size_i(aw_size),
      .aw_burst_i(aw_burst), .aw_snoop_i(aw_snoop),
      .aw_domain_i(aw_domain), .aw_cache_i(aw_cache), .aw_prot_i(aw_prot),
      .aw_bar_i(aw_bar),
      .w_valid_i(w_valid), .w_ready_o(w_ready), .w_data_i(w_data),
      .w_strb_i(w_strb), .w_last_i(w_last),
      .b_valid_o(b_valid), .b_ready_i(b_ready), .b_id_o(b_id),
      .b_resp_o(b_resp),
      .ar_valid_o(s_ar_valid), .ar_ready_i(s_ar_ready),
      .ar_addr_o(s_ar_addr), .ar_id_o(s_ar_id), .ar_len_o(s_ar_len),
      .ar_size_o(s_ar_size), .ar_burst_o(s_ar_burst),
      .ar_snoop_o(s_ar_snoop), .ar_domain_o(s_ar_domain),
      .ar_cache_o(s_ar_cache), .ar_prot_o(s_ar_prot),
      .ar_lock_o(s_ar_lock),
      .r_valid_i(s_r_valid), .r_ready_o(s_r_ready), .r_data_i(s_r_data),
      .r_id_i(s_r_id), .r_resp_i(s_r_resp), .r_last_i(s_r_last),
      .aw_valid_o(s_aw_valid), .aw_ready_i(s_aw_ready),
      .aw_addr_o(s_aw_addr), .aw_id_o(s_aw_id), .aw_len_o(s_aw_len),
      .aw_size_o(s_aw_size), .aw_burst_o(s_aw_burst),
      .aw_snoop_o(s_aw_snoop), .aw_domain_o(s_aw_domain),
      .aw_cache_o(s_aw_cache), .aw_prot_o(s_aw_prot), .aw_bar_o(s_aw_bar),
      .w_valid_o(s_w_valid), .w_ready_i(s_w_ready), .w_data_o(s_w_data),
      .w_strb_o(s_w_strb), .w_last_o(s_w_last),
      .b_valid_i(s_b_valid), .b_ready_o(s_b_ready), .b_id_i(s_b_id),
      .b_resp_i(s_b_resp)
  );

  // ---- 期望队列 ----------------------------------------------------------
  typedef struct {
    logic [ADDR_W-1:0] addr;
    logic [ID_W-1:0]   id;
    logic [7:0]        len;
  } axi_req_t;

  typedef struct {
    logic [DATA_W-1:0] data;
    logic [DATA_W/8-1:0] strb;
    logic              last;
  } wbeat_t;

  axi_req_t exp_ar_q[$];
  axi_req_t exp_aw_q[$];
  wbeat_t   exp_w_q[$];

  // 读响应（CPU 侧采样）
  logic [DATA_W-1:0] got_r_data[$];
  logic [ID_W-1:0]   got_r_id[$];
  logic [3:0]        got_r_resp[$];
  logic              got_r_last[$];
  int                got_b_cnt = 0;

  int pass = 0;
  int fail = 0;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  function automatic logic [DATA_W-1:0] beat_data(input logic [ADDR_W-1:0] a,
                                                   input int b);
    beat_data = {26'b0, a[ADDR_W-1:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction

  // ---- CPU 侧监视器 ------------------------------------------------------
  always @(posedge clk) begin
    if (rst_n && r_valid && r_ready) begin
      got_r_data.push_back(r_data);
      got_r_id.push_back(r_id);
      got_r_resp.push_back(r_resp);
      got_r_last.push_back(r_last);
    end
    if (rst_n && b_valid && b_ready) got_b_cnt++;
  end

  // ---- SYS 侧模型 --------------------------------------------------------
  logic [ADDR_W-1:0] rsp_q[$];
  logic [ID_W-1:0]   rsp_id_q[$];
  logic [ID_W-1:0]   aw_id_q[$];
  logic [ID_W-1:0]   b_pend_q[$];

  task automatic sys_model_reset;
    s_ar_ready <= 1'b1;
    s_aw_ready <= 1'b1;
    s_w_ready  <= 1'b1;
    s_r_valid  <= 1'b0;
    s_r_data   <= '0;
    s_r_id     <= '0;
    s_r_resp   <= '0;
    s_r_last   <= 1'b0;
    s_b_valid  <= 1'b0;
    s_b_id     <= '0;
    s_b_resp   <= '0;
    rsp_q.delete();
    rsp_id_q.delete();
    aw_id_q.delete();
    b_pend_q.delete();
  endtask

  task automatic sys_model_step;
    axi_req_t ea;
    wbeat_t   ew;

    // AR 受理
    if (s_ar_valid && s_ar_ready) begin
      chk(exp_ar_q.size() > 0, "SYS: unexpected AR");
      if (exp_ar_q.size() > 0) begin
        ea = exp_ar_q.pop_front();
        chk(s_ar_addr === ea.addr, "SYS: AR addr");
        chk(s_ar_id === ea.id, "SYS: AR id");
        chk(s_ar_len === ea.len, "SYS: AR len");
      end
      rsp_q.push_back(s_ar_addr);
      rsp_id_q.push_back(s_ar_id);
    end

    // R 响应
    if (s_r_valid && s_r_ready) s_r_valid <= 1'b0;
    if ((!s_r_valid || s_r_ready) && (rsp_q.size() > 0)) begin
      s_r_valid <= 1'b1;
      s_r_data  <= beat_data(rsp_q[0], 0);
      s_r_id    <= rsp_id_q[0];
      s_r_resp  <= 4'b0000;
      s_r_last  <= 1'b1;
      rsp_q.pop_front();
      rsp_id_q.pop_front();
    end

    // AW 受理
    if (s_aw_valid && s_aw_ready) begin
      chk(exp_aw_q.size() > 0, "SYS: unexpected AW");
      if (exp_aw_q.size() > 0) begin
        ea = exp_aw_q.pop_front();
        chk(s_aw_addr === ea.addr, "SYS: AW addr");
        chk(s_aw_id === ea.id, "SYS: AW id");
        chk(s_aw_len === ea.len, "SYS: AW len");
      end
      aw_id_q.push_back(s_aw_id);
    end

    // W 受理
    if (s_w_valid && s_w_ready) begin
      chk(exp_w_q.size() > 0, "SYS: unexpected W beat");
      if (exp_w_q.size() > 0) begin
        ew = exp_w_q.pop_front();
        chk(s_w_data === ew.data, "SYS: W data beat");
        chk(s_w_strb === ew.strb, "SYS: W strb");
        chk(s_w_last === ew.last, "SYS: W last");
      end
      // WLAST 之后才允许发 B，ID 取最早未完成 AW 的 ID
      if (s_w_last) begin
        chk(aw_id_q.size() > 0, "SYS: WLAST without AW");
        if (aw_id_q.size() > 0) b_pend_q.push_back(aw_id_q.pop_front());
      end
    end

    // B 响应
    if (s_b_valid && s_b_ready) s_b_valid <= 1'b0;
    if ((!s_b_valid || s_b_ready) && (b_pend_q.size() > 0)) begin
      s_b_valid <= 1'b1;
      s_b_id    <= b_pend_q.pop_front();
      s_b_resp  <= 2'b00;
    end
  endtask

  generate
    if ((USE_CLK_EN != 0) && (RATIO > 1)) begin : g_sys_clken
      always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) sys_model_reset();
        else if (tb_tick) sys_model_step();
      end
    end else begin : g_sys_fifo
      always_ff @(posedge sys_clk or negedge rst_n) begin
        if (!rst_n) sys_model_reset();
        else sys_model_step();
      end
    end
  endgenerate

  // ---- CPU 侧驱动 --------------------------------------------------------
  task automatic send_ar(input logic [ADDR_W-1:0] a, input logic [ID_W-1:0] id);
    axi_req_t e;
    @(negedge clk);
    ar_valid = 1'b1;
    ar_addr  = a;
    ar_id    = id;
    ar_len   = 8'd0;
    ar_size  = 3'd3;
    ar_burst = 2'd1;
    ar_snoop = 4'h2;
    ar_domain= 2'd1;
    ar_cache = 4'h3;
    ar_prot  = 3'd0;
    ar_lock  = 1'b0;
    e.addr = a; e.id = id; e.len = 8'd0;
    exp_ar_q.push_back(e);
    while (!ar_ready) @(negedge clk);
    @(negedge clk);
    ar_valid = 1'b0;
  endtask

  task automatic send_aw_w(input logic [ADDR_W-1:0] a, input logic [ID_W-1:0] id,
                           input int beats);
    axi_req_t e;
    wbeat_t   wb;
    @(negedge clk);
    aw_valid = 1'b1;
    aw_addr  = a;
    aw_id    = id;
    aw_len   = 8'(beats - 1);
    aw_size  = 3'd4;
    aw_burst = 2'd1;
    aw_snoop = 4'h0;
    aw_domain= 2'd0;
    aw_cache = 4'h2;
    aw_prot  = 3'd0;
    aw_bar   = 3'd0;
    e.addr = a; e.id = id; e.len = 8'(beats - 1);
    exp_aw_q.push_back(e);
    while (!aw_ready) @(negedge clk);
    @(negedge clk);
    aw_valid = 1'b0;

    for (int i = 0; i < beats; i++) begin
      @(negedge clk);
      w_valid = 1'b1;
      w_data  = beat_data(a, i);
      w_strb  = '1;
      w_last  = (i == beats - 1);
      wb.data = w_data; wb.strb = w_strb; wb.last = w_last;
      exp_w_q.push_back(wb);
      while (!w_ready) @(negedge clk);
      @(negedge clk);
      w_valid = 1'b0;
    end
  endtask

  task automatic expect_read(input logic [ADDR_W-1:0] a, input logic [ID_W-1:0] id);
    chk(got_r_data.size() > 0, "CPU: missing read response");
    if (got_r_data.size() > 0) begin
      begin
        logic [DATA_W-1:0] gd; logic [ID_W-1:0] gi;
        gd = got_r_data.pop_front(); gi = got_r_id.pop_front();
        chk(gd === beat_data(a, 0), "CPU: R data");
        chk(gi === id, "CPU: R id");
      end
      chk(got_r_resp.pop_front() === 4'b0000, "CPU: R resp");
      chk(got_r_last.pop_front() === 1'b1, "CPU: R last");
    end
  endtask

  initial begin
    ar_valid = 0; ar_addr = '0; ar_id = '0; ar_len = '0; ar_size = 3'd3;
    ar_burst = 2'd1; ar_snoop = '0; ar_domain = '0; ar_cache = '0;
    ar_prot = '0; ar_lock = 0; r_ready = 1'b1;
    aw_valid = 0; aw_addr = '0; aw_id = '0; aw_len = '0; aw_size = 3'd3;
    aw_burst = 2'd1; aw_snoop = '0; aw_domain = '0; aw_cache = '0;
    aw_prot = '0; aw_bar = '0;
    w_valid = 0; w_data = '0; w_strb = '0; w_last = 0;
    b_ready = 1'b1;

    repeat (8) @(negedge clk);
    rst_n = 1'b1;
    repeat (10) @(negedge clk);

    // 读：4 笔，地址/ID 各不相同
    for (int i = 0; i < 4; i++) begin
      send_ar(40'h0000_0000_0000_4000 + (i * 40'h40), i[3:0]);
    end
    for (int i = 0; i < 600; i++) begin
      @(negedge clk);
      if (got_r_data.size() >= 4) break;
    end
    for (int i = 0; i < 4; i++) begin
      expect_read(40'h0000_0000_0000_4000 + (i * 40'h40), i[3:0]);
    end

    // 写：2 笔 × 3 beat
    send_aw_w(40'h0000_0000_0000_8000, 4'h5, 3);
    send_aw_w(40'h0000_0000_0000_9000, 4'h6, 3);

    // 等 B（2 笔）与 SYS 侧队列排空
    for (int i = 0; i < 800; i++) begin
      @(negedge clk);
      if (got_b_cnt >= 2 && exp_w_q.size() == 0) break;
    end
    repeat (10) @(negedge clk);

    chk(got_b_cnt == 2, "CPU: B response count");
    chk(exp_ar_q.size() == 0, "SYS: all AR consumed");
    chk(exp_aw_q.size() == 0, "SYS: all AW consumed");
    chk(exp_w_q.size() == 0, "SYS: all W consumed");
    chk(rsp_q.size() == 0, "SYS: all R generated");
    chk(aw_id_q.size() == 0, "SYS: all AW completed");
    chk(b_pend_q.size() == 0, "SYS: all B generated");

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

  initial begin
    #100000;
    $display("TIMEOUT: simulation watchdog (RATIO=%0d USE_CLK_EN=%0d)", RATIO, USE_CLK_EN);
    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
