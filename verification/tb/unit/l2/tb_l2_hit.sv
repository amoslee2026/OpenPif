// tb_l2_hit.sv — L2 子系统命中路径 TB（miss→refill→hit、写命中合并、L1I 共享）
//
// 覆盖
//   1) 复位后 init 扫描完成（init_done_o）；
//   2) 首次读 miss：AR 出总线 → 4 beat refill → 响应数据等于总线镜像；
//   3) 同址再读：命中，accept 拍为第 0 拍、`rsp_valid` 第 9 拍（文档 10 拍），
//      且不再产生 AR；
//   4) L1I 读同一行：命中，ID 原样回送；
//   5) 写命中：整行读 + 32 B 字节合并回写，随后读回验证合并结果，期间无 AW。
`timescale 1ns/1ps

`include "tb_l2_axi_slave.svh"

module tb_l2_hit #(
    // 补丁档：INIT_DISABLE 静态参数 / INIT_PIN 动态 init_disable_i 引脚
    parameter bit INIT_DISABLE = 1'b0,
    parameter bit INIT_PIN     = 1'b0
);

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  // ---- L1D ----
  logic          l1d_req_valid, l1d_req_ready;
  logic [2:0]    l1d_req_op;
  logic [39:0]   l1d_req_addr;
  logic [255:0]  l1d_req_wdata;
  logic [31:0]   l1d_req_wstrb;
  logic [3:0]    l1d_req_id;
  logic          l1d_rsp_valid, l1d_rsp_ready;
  logic [511:0]  l1d_rsp_rdata;
  logic          l1d_rsp_err;
  logic [3:0]    l1d_rsp_id;
  // ---- L1I ----
  logic          l1i_req_valid, l1i_req_ready;
  logic [33:0]   l1i_req_addr;
  logic [2:0]    l1i_req_id;
  logic          l1i_rsp_valid, l1i_rsp_ready;
  logic [511:0]  l1i_rsp_rdata;
  logic          l1i_rsp_err;
  logic [2:0]    l1i_rsp_id;
  // ---- CIU ----
  logic          ciu_req_valid, ciu_req_ready;
  logic [1:0]    ciu_req_op;
  logic [39:0]   ciu_req_addr;
  logic          ciu_rsp_valid, ciu_rsp_ready;
  logic [1:0]    ciu_rsp_state;
  logic          ciu_rsp_hit;
  logic [511:0]  ciu_rsp_data;
  // ---- 状态 ----
  logic          init_done, bypass, busy;
  logic          evt_hit, evt_miss, evt_conflict, evt_mshr_full, evt_refill;
  logic          evt_wb_err, evt_wb_dirty, evt_ecc_corr, evt_ecc_uncorr;
  logic          evt_pf_issue, evt_pf_useful;
  logic          err_refill, err_pf, err_wb, err_cmo;
  logic [1:0]    err_code;
  // ---- 总线引脚 ----
  logic [3:0]    m_arid;
  logic [39:0]   m_araddr;
  logic [7:0]    m_arlen;
  logic [2:0]    m_arsize;
  logic [1:0]    m_arburst;
  logic          m_arlock;
  logic [3:0]    m_arcache;
  logic [2:0]    m_arprot;
  logic [1:0]    m_ardomain;
  logic [3:0]    m_arsnoop;
  logic          m_arvalid, m_arready;
  logic [3:0]    m_rid;
  logic [127:0]  m_rdata;
  logic [3:0]    m_rresp;
  logic          m_rlast, m_rvalid, m_rready;
  logic [3:0]    m_awid;
  logic [39:0]   m_awaddr;
  logic [7:0]    m_awlen;
  logic [2:0]    m_awsize;
  logic [1:0]    m_awburst;
  logic          m_awlock;
  logic [3:0]    m_awcache;
  logic [2:0]    m_awprot, m_awbar;
  logic [1:0]    m_awdomain;
  logic [3:0]    m_awsnoop;
  logic          m_awvalid, m_awready;
  logic [127:0]  m_wdata;
  logic [15:0]   m_wstrb;
  logic          m_wlast, m_wvalid, m_wready;
  logic [3:0]    m_bid;
  logic [1:0]    m_bresp;
  logic          m_bvalid, m_bready;

  int pass = 0;
  int fail = 0;

  axi_slave_model #(.LAT(2)) u_slave (
      .clk(clk), .rst_n(rst_n),
      .arid(m_arid), .araddr(m_araddr), .arlen(m_arlen),
      .arvalid(m_arvalid), .arready(m_arready),
      .rid(m_rid), .rdata(m_rdata), .rresp(m_rresp), .rlast(m_rlast),
      .rvalid(m_rvalid), .rready(m_rready),
      .awid(m_awid), .awaddr(m_awaddr), .awlen(m_awlen),
      .awvalid(m_awvalid), .awready(m_awready),
      .wdata(m_wdata), .wstrb(m_wstrb), .wlast(m_wlast),
      .wvalid(m_wvalid), .wready(m_wready),
      .bid(m_bid), .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready)
  );

  openpif_l2_top #(
      .INIT_DISABLE (INIT_DISABLE)
  ) u_dut (
      .clk_i(clk), .sys_clk_i(clk), .rst_n_i(rst_n),
      .init_disable_i(INIT_PIN),
      .l1d_req_valid_i(l1d_req_valid), .l1d_req_ready_o(l1d_req_ready),
      .l1d_req_op_i(l1d_req_op), .l1d_req_addr_i(l1d_req_addr),
      .l1d_req_wdata_i(l1d_req_wdata), .l1d_req_wstrb_i(l1d_req_wstrb),
      .l1d_req_id_i(l1d_req_id),
      .l1d_req_lock_i(1'b0),
      .l1d_rsp_valid_o(l1d_rsp_valid), .l1d_rsp_ready_i(l1d_rsp_ready),
      .l1d_rsp_rdata_o(l1d_rsp_rdata), .l1d_rsp_err_o(l1d_rsp_err),
      .l1d_rsp_id_o(l1d_rsp_id),
      .l1i_req_valid_i(l1i_req_valid), .l1i_req_ready_o(l1i_req_ready),
      .l1i_req_addr_i(l1i_req_addr), .l1i_req_id_i(l1i_req_id),
      .l1i_rsp_valid_o(l1i_rsp_valid), .l1i_rsp_ready_i(l1i_rsp_ready),
      .l1i_rsp_rdata_o(l1i_rsp_rdata), .l1i_rsp_err_o(l1i_rsp_err),
      .l1i_rsp_id_o(l1i_rsp_id),
      .ciu_req_valid_i(ciu_req_valid), .ciu_req_ready_o(ciu_req_ready),
      .ciu_req_op_i(ciu_req_op), .ciu_req_addr_i(ciu_req_addr),
      .ciu_req_subop_i(2'd0),  // I-594：单测不用整表 CMO，显式接 0
      .ciu_rsp_valid_o(ciu_rsp_valid), .ciu_rsp_ready_i(ciu_rsp_ready),
      .ciu_rsp_state_o(ciu_rsp_state), .ciu_rsp_hit_o(ciu_rsp_hit),
      .ciu_rsp_data_o(ciu_rsp_data),
      .pf_en_i(1'b0),
      .sync_req_i(1'b0), .sync_ack_o(),
      .init_done_o(init_done), .bypass_o(bypass), .busy_o(busy),
      .evt_hit_o(evt_hit), .evt_miss_o(evt_miss),
      .evt_bank_conflict_o(evt_conflict), .evt_mshr_full_o(evt_mshr_full),
      .evt_refill_o(evt_refill), .evt_wb_err_o(evt_wb_err),
      .evt_wb_dirty_o(evt_wb_dirty), .evt_ecc_corr_o(evt_ecc_corr),
      .evt_ecc_uncorr_o(evt_ecc_uncorr), .evt_pf_issue_o(evt_pf_issue),
      .evt_pf_useful_o(evt_pf_useful),
      .err_refill_o(err_refill), .err_pf_o(err_pf), .err_wb_o(err_wb),
      .err_cmo_o(err_cmo), .err_code_o(err_code),
      .m_arid(m_arid), .m_araddr(m_araddr), .m_arlen(m_arlen),
      .m_arsize(m_arsize), .m_arburst(m_arburst), .m_arlock(m_arlock),
      .m_arcache(m_arcache), .m_arprot(m_arprot), .m_ardomain(m_ardomain),
      .m_arsnoop(m_arsnoop), .m_arvalid(m_arvalid), .m_arready(m_arready),
      .m_rid(m_rid), .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast),
      .m_rvalid(m_rvalid), .m_rready(m_rready),
      .m_awid(m_awid), .m_awaddr(m_awaddr), .m_awlen(m_awlen),
      .m_awsize(m_awsize), .m_awburst(m_awburst), .m_awlock(m_awlock),
      .m_awcache(m_awcache), .m_awprot(m_awprot), .m_awbar(m_awbar),
      .m_awdomain(m_awdomain), .m_awsnoop(m_awsnoop), .m_awvalid(m_awvalid),
      .m_awready(m_awready),
      .m_wdata(m_wdata), .m_wstrb(m_wstrb), .m_wlast(m_wlast),
      .m_wvalid(m_wvalid), .m_wready(m_wready),
      .m_bid(m_bid), .m_bresp(m_bresp), .m_bvalid(m_bvalid),
      .m_bready(m_bready)
  );

  always #0.333 clk = ~clk;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  // 发一个 L1D 请求，返回 accept 拍之后的等待拍数（accept 拍 = 0）
task automatic l1d_issue(input logic [2:0] op, input logic [39:0] addr,
                         input logic [255:0] wd, input logic [31:0] ws,
                         input logic [3:0] id);
  int guard;
  @(negedge clk);
  l1d_req_valid = 1'b1;
  l1d_req_op    = op;
  l1d_req_addr  = addr;
  l1d_req_wdata = wd;
  l1d_req_wstrb = ws;
  l1d_req_id    = id;
  // 等组合 `ready` 在本时间步内稳定后再采样：首次采样若读到驱动前的旧值，会在
  // 握手已经发生（槽位已装载）之后继续等 ready，退化为对同一请求重复受理。
  #0.05;
  guard = 0;
  while (!l1d_req_ready && guard < 2000) begin
    @(negedge clk);
    guard++;
  end
  if (guard >= 2000) begin
    fail++;
    $display("FAIL: request never accepted (op=%0d addr=%h)", op, addr);
    l1d_req_valid = 1'b0;
    disable l1d_issue;
  end
  @(posedge clk);          // accept 拍（第 0 拍）
  #0.05;
  l1d_req_valid = 1'b0;
endtask

  task automatic wait_l1d_rsp(output int lat, output logic [511:0] data,
                              output logic err, output logic [3:0] id);
    int n;
    n = 0;
    while (!l1d_rsp_valid && n < 200) begin
      @(posedge clk);
      n++;
    end
    lat  = n;
    data = l1d_rsp_rdata;
    err  = l1d_rsp_err;
    id   = l1d_rsp_id;
    #0.05;
  endtask

  // 预测：整行 4 个 16 B beat 拼接（与 slave 模型同一函数定义）
  function automatic logic [127:0] beat_data_tb(input logic [39:0] a, input int b);
    beat_data_tb = {a[39:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction

  function automatic logic [511:0] line_data(input logic [39:0] a);
    line_data = {beat_data_tb(a, 3), beat_data_tb(a, 2),
                 beat_data_tb(a, 1), beat_data_tb(a, 0)};
  endfunction

  logic [511:0] rd, exp_line;
  logic         rerr;
  logic [3:0]   rid;
  int           lat;
  logic [39:0]  A;
  int           ar0;

  initial begin
    l1d_req_valid = 1'b0;
    l1d_req_op    = '0;
    l1d_req_addr  = '0;
    l1d_req_wdata = '0;
    l1d_req_wstrb = '0;
    l1d_req_id    = '0;
    l1d_rsp_ready = 1'b1;
    l1i_req_valid = 1'b0;
    l1i_req_addr  = '0;
    l1i_req_id    = '0;
    l1i_rsp_ready = 1'b1;
    ciu_req_valid = 1'b0;
    ciu_req_op    = '0;
    ciu_req_addr  = '0;
    ciu_rsp_ready = 1'b1;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;

    // ---- 1. 等 init 扫描完成 -------------------------------------------
    begin
      int n;
      n = 0;
      while (!init_done && n < 200000) begin
        @(negedge clk);
        n++;
      end
      chk(init_done === 1'b1, $sformatf("init_done within %0d cycles", n));
      // SI-B6：旁路档必须在复位释放当拍即 init_done（n==0），正常档必须真扫过
      chk((INIT_DISABLE || INIT_PIN) ? (n == 0) : (n > 0),
          $sformatf("INIT skip semantics (disable=%0d pin=%0d n=%0d)",
                    INIT_DISABLE, INIT_PIN, n));
      $display("[tb] init done after %0d cycles", n);
    end

    // ---- 2. 首次读 miss → refill → 响应 --------------------------------
    A = 40'h0000_0000_0000_1000;
    ar0 = u_slave.ar_cnt;
    l1d_issue(L2_OP_RD, A, '0, '0, 4'h3);
    wait_l1d_rsp(lat, rd, rerr, rid);
    exp_line = line_data(A);
    chk(rd === exp_line, "miss refill data matches bus model");
    chk(!rerr, "miss refill no error");
    chk(rid == 4'h3, "response id echo");
    chk(u_slave.ar_cnt == ar0 + 1, "exactly one AR for cold miss");
    $display("[tb] miss refill latency = %0d cycles", lat);

    // ---- 3. 同址再读：命中 10 拍 ---------------------------------------
    l1d_issue(L2_OP_RD, A, '0, '0, 4'h1);
    wait_l1d_rsp(lat, rd, rerr, rid);
    chk(rd === exp_line, "hit data matches");
    chk(rid == 4'h1, "hit id echo");
    chk(u_slave.ar_cnt == ar0 + 1, "hit must not issue AR");
    // 握手拍（valid&ready 的 posedge）= 第 0 拍 → 响应落在第 10 拍。文档 §5 的 10 拍
    // 命中模型以 FSM 的 L0 拍（握手后的槽位呈现拍）为第 0 拍，故这里按握手计数的
    // 0 基值比文档表多 1。旧 TB 首次 ready 采样有竞态（握手后仍在等 ready，把 accept
    // 记晚一拍）才把这个断言校成 9；采样改为「驱动后先 #0.05 再采」后为 10。
    chk(lat == 10, $sformatf("read hit: rsp at accept+%0d (expect 10 => 11 cycles)", lat));
    $display("[tb] read hit latency = %0d cycles (accept=cycle0)", lat + 1);

    // ---- 4. L1I 读同一行：命中 -----------------------------------------
    @(negedge clk);
    l1i_req_valid = 1'b1;
    l1i_req_addr  = A[39:6];
    l1i_req_id    = 3'd5;
    #0.05;                       // 同 l1d_issue：先让组合 ready 稳定再采样
    while (!l1i_req_ready) @(negedge clk);
    @(negedge clk);
    l1i_req_valid = 1'b0;
    begin
      int n;
      n = 0;
      while (!l1i_rsp_valid && n < 100) begin
        @(negedge clk);
        n++;
      end
      chk(l1i_rsp_valid === 1'b1, "L1I response");
      chk(l1i_rsp_rdata === exp_line, "L1I data matches");
      chk(l1i_rsp_id == 3'd5, "L1I id echo");
      chk(!l1i_rsp_err, "L1I no error");
      $display("[tb] L1I hit latency = %0d cycles", n);
    end

    // ---- 5. 写命中：32 B 合并，无 AW -----------------------------------
    begin
      logic [255:0] wd;
      logic [31:0]  ws;
      int           aw0;
      aw0 = u_slave.aw_cnt;
      // 覆盖地址 A 的低 32 B（addr[5]=0）
      for (int i = 0; i < 32; i++) wd[i*8+:8] = 8'h10 + 8'(i);
      ws = 32'hFFFF_FFFF;
      l1d_issue(L2_OP_WR, A, wd, ws, 4'h2);
      wait_l1d_rsp(lat, rd, rerr, rid);
      chk(!rerr, "write hit response no error");
      chk(lat <= 20, $sformatf("write ack latency %0d <= 20", lat));
      chk(u_slave.aw_cnt == aw0, "write hit must not issue AW");
      $display("[tb] write ack latency = %0d cycles", lat);

      // 读回验证合并
      l1d_issue(L2_OP_RD, A, '0, '0, 4'h0);
      wait_l1d_rsp(lat, rd, rerr, rid);
      chk(rd[31:0] == {8'h13, 8'h12, 8'h11, 8'h10}, "readback merge bytes 0-3");
      chk(rd[255:224] == {8'h2F, 8'h2E, 8'h2D, 8'h2C}, "readback merge bytes 28-31");
      chk(rd[511:256] == exp_line[511:256], "upper 32 B untouched");
      chk(u_slave.aw_cnt == aw0, "readback hit no AW");
    end


    // ---- 6. 同组多路：命中较老的一路必须返回该路数据 -------------------
    // 上面第 5 步之后 A 在 way0（组内第一条），B 填 way1。命中数据必须按
    // 本次比较出的路号读，不能用上一笔请求残留的 c_way（B-21）。
    begin
      logic [39:0]  Bx;
      logic [511:0] db, da;
      int           ar_b;
      Bx = A + 40'h0000_0000_0001_0000;       // 同 set/bank，不同 tag
      ar_b = u_slave.ar_cnt;
      l1d_issue(L2_OP_RD, Bx, '0, '0, 4'h4);
      wait_l1d_rsp(lat, db, rerr, rid);
      chk(!rerr && (db === line_data(Bx)), "second way filled");
      chk(u_slave.ar_cnt == ar_b + 1, "second way misses once");
      // 再读较老的 A：必须命中且数据来自 A 所在的 way
      l1d_issue(L2_OP_RD, A, '0, '0, 4'h5);
      wait_l1d_rsp(lat, da, rerr, rid);
      chk(!rerr, "old-way hit no error");
      // A 在步骤 5 被合并写过低 32 B，其余仍是总线行
      chk(da[511:256] == exp_line[511:256], "old-way hit returns its own line");
      chk(da[31:0] == {8'h13, 8'h12, 8'h11, 8'h10},
          "old-way hit sees its own merged bytes");
      chk(da !== db, "two ways hold different data");
      chk(u_slave.ar_cnt == ar_b + 1, "old-way hit issues no AR");
      // 写命中较老的 A：合并必须落到 A 的 way，B 路数据不受影响
      begin
        logic [255:0] wd2;
        logic [31:0]  ws2;
        int           aw_b;
        aw_b = u_slave.aw_cnt;
        for (int i = 0; i < 32; i++) wd2[i*8+:8] = 8'h70 + 8'(i);
        ws2 = 32'hFFFF_FFFF;
        l1d_issue(L2_OP_WR, A, wd2, ws2, 4'h6);
        wait_l1d_rsp(lat, da, rerr, rid);
        chk(!rerr, "old-way write hit ok");
        chk(u_slave.aw_cnt == aw_b, "old-way write hit no AW");
        l1d_issue(L2_OP_RD, A, '0, '0, 4'h7);
        wait_l1d_rsp(lat, da, rerr, rid);
        chk(da[31:0] == {8'h73, 8'h72, 8'h71, 8'h70},
            "write merge landed in the hit way");
        chk(da[511:256] == exp_line[511:256], "merge keeps upper half of A");
        chk(da[255:0] == {8'h8F, 8'h8E, 8'h8D, 8'h8C, 8'h8B, 8'h8A, 8'h89, 8'h88,
                          8'h87, 8'h86, 8'h85, 8'h84, 8'h83, 8'h82, 8'h81, 8'h80,
                          8'h7F, 8'h7E, 8'h7D, 8'h7C, 8'h7B, 8'h7A, 8'h79, 8'h78,
                          8'h77, 8'h76, 8'h75, 8'h74, 8'h73, 8'h72, 8'h71, 8'h70},
            "full second merge in A");
        l1d_issue(L2_OP_RD, Bx, '0, '0, 4'h8);
        wait_l1d_rsp(lat, db, rerr, rid);
        chk(db === line_data(Bx), "neighbour way untouched by merge");
      end
    end

    // ---- 7. 写 Miss 的 4 × 16 B 合并（F-3 回归）-------------------------
    //  L1D 脏行写回按 4 个 16 B beat 打到 L2。行不在 L2 时（换出后很常见），
    //  4 个 beat 必须落进**同一条**新 fill 的行：只发 1 次 AR、4 个 beat 全部
    //  保留。旧实现合并写的 tag 取比较拍的 `cmp_tags[c_way]`（被替换行的旧
    //  tag）⇒ 合并后的行走不到、后续 beat 继续 miss 并连踩多个 victim 路、
    //  最终回填旧数据（F-3 sha-ver 的静默数据破坏）。
    begin
      logic [39:0]  C;
      logic [255:0] wd;
      logic [31:0]  ws;
      logic [511:0] exp_c, got_c;
      int           ar_c;
      C = 40'h0000_0000_0100_1000;            // 未读过的行 → 首次写必 miss
      ar_c = u_slave.ar_cnt;
      for (int k = 0; k < 4; k++) begin
        logic [127:0] bd;
        for (int i = 0; i < 16; i++) bd[i*8+:8] = 8'(8'hA0 + k*16 + i);
        // 契约（I-83）：地址是 16 B beat 字节地址，addr[4] 选 32 B 半区内的高/低
        // 16 B，addr[5] 由 L2 选 64 B 行内的高/低半区。
        wd = (k[0]) ? {bd, 128'b0} : {128'b0, bd};
        ws = (k[0]) ? 32'hFFFF_0000 : 32'h0000_FFFF;
        l1d_issue(L2_OP_WR, C + 40'(k*16), wd, ws, 4'h9 + 4'(k));
        wait_l1d_rsp(lat, got_c, rerr, rid);
      end
      chk(u_slave.ar_cnt == ar_c + 1,
          $sformatf("write-miss 4-beat line fills once (AR +%0d)", u_slave.ar_cnt - ar_c));
      for (int k = 0; k < 4; k++)
        for (int i = 0; i < 16; i++) exp_c[k*128 + i*8 +: 8] = 8'(8'hA0 + k*16 + i);
      l1d_issue(L2_OP_RD, C, '0, '0, 4'hD);
      wait_l1d_rsp(lat, got_c, rerr, rid);
      chk(!rerr, "write-miss readback no error");
      chk(got_c === exp_c, "write-miss 4-beat merge keeps every beat");
    end

    chk(err_refill === 1'b0, "no refill error");
    chk(evt_ecc_uncorr === 1'b0, "no uncorrectable ecc");

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
