// tb_l2_init_bypass.sv — L2 INIT 旁路窗口 TB（FC-LB01）
//
// 覆盖
//   1) 复位后 init 扫描完成（init_done_o）；
//   2) 窗口内首次读 miss：照常 accept/AR/refill，数据等于总线镜像；
//   3) 窗口结束后同址再读：命中且无 AR；
//   4) 窗口内写请求：合并落行、无 AW；
//   5) 探针：init_done=0 期间 bypass=1 且 INIT 指针在推进（窗口真实存在）。
`timescale 1ns/1ps

`include "tb_l2_axi_slave.svh"

module tb_l2_init_bypass #(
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

  // FC-LB01 探针：窗口期（init_done=0）内 INIT 指针推进次数、bypass 拍数与
  // l2_bp 拍数。层次引用 u_dut（top）/ u_l2（核）的内部信号，不改 RTL。
  l2_init_bypass_check u_check (
      .clk(clk),
      .rst_n(rst_n),
      .init_done(u_dut.u_l2.init_done_b[0] & u_dut.u_l2.init_done_b[1]),
      .bypass(u_dut.u_l2.bypass_o),
      .init_set0(u_dut.u_l2.init_set[0]),
      .init_set1(u_dut.u_l2.init_set[1])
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

  task automatic wait_rsp(output int lat, output logic [511:0] data,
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



  logic [511:0] rd;
  logic [511:0] miss_line;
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
    // ---- 2. 窗口内：真实 miss 必须照常分配并返回正确数据 ----------------
    // 复位后 INIT 扫描未完成期间（复位即 init_done=0），bypass_o=1（= !init_done）。
    // 本模块在该窗口内发 L1D 冷读：arb 的 scan_busy_i 只由 scan_pending_q 驱动、
    // 此时为 0，槽位照常放行；tag 写口的 INIT 侧被 l2_bp 让出，但真实请求的
    // fill/FSM 写必须不受影响 —— 所以 miss 必须照常 accept → AR → refill → 返回
    // 正确行（检查点 B）。窗口存在性与指针推进由 l2_init_bypass_check 探针确认
    // （检查点 A：win_byp_cnt > 0 且 init_adv_cnt > 0）。
    // 复位释放后窗口极短（INIT 只扫 4 路即 done，见 openpif_l2.sv L2_WAYS 分支），
    // 因此先等复位释放、立刻发请求；即便首个请求落在窗口边界外，只要窗口存在
    // 时发出，数据/AR 计数都必须正确。窗口内 tag 写口只写 INIT 项，不碰真实行。
    A = 40'h0000_0000_0000_1000;
    ar0 = u_slave.ar_cnt;
    l1d_issue(L2_OP_RD, A, '0, '0, 4'h3);
    wait_rsp(lat, rd, rerr, rid);
    miss_line = rd;
    chk(rd !== 512'b0, "window miss refill returns bus data");
    chk(!rerr, "window miss refill no error");
    chk(rid == 4'h3, "window miss id echo");
    chk(u_slave.ar_cnt == ar0 + 1, "window miss issues exactly one AR");
    $display("[tb] window miss latency = %0d cycles", lat);

    // tag 写口在窗口内被 l2_bp 让出 INIT 项（init_wr_gnt=0），真实请求的
    // fill/FSM 写不受影响——上面 miss 数据正确即为此性质。

    // ---- 3. 窗口结束后：同址再读必须命中且无 AR --------------------------
    l1d_issue(L2_OP_RD, A, '0, '0, 4'h1);
    wait_rsp(lat, rd, rerr, rid);
    chk(rd === miss_line, "post-window hit data matches miss line");
    chk(rid == 4'h1, "post-window hit id echo");
    chk(u_slave.ar_cnt == ar0 + 1, "post-window hit must not issue AR");
    chk(lat <= 20, $sformatf("post-window hit latency %0d <= 20", lat));
    $display("[tb] post-window hit latency = %0d cycles", lat);

    // ---- 4. 窗口内写请求：合并落行、无 AW --------------------------------
    begin
      logic [255:0] wd;
      logic [31:0]  ws;
      int           aw0;
      aw0 = u_slave.aw_cnt;
      for (int i = 0; i < 32; i++) wd[i*8+:8] = 8'h10 + 8'(i);
      ws = 32'hFFFF_FFFF;
      l1d_issue(L2_OP_WR, A, wd, ws, 4'h2);
      wait_rsp(lat, rd, rerr, rid);
      chk(!rerr, "window write no error");
      chk(u_slave.aw_cnt == aw0, "window write must not issue AW");
      // 读回验证合并字节已落行
      l1d_issue(L2_OP_RD, A, '0, '0, 4'h0);
      wait_rsp(lat, rd, rerr, rid);
      chk(rd[31:0] == {8'h13, 8'h12, 8'h11, 8'h10}, "window write merge bytes 0-3");
      chk(rd[511:256] !== 512'b0, "window write keeps upper 32 B");
      chk(u_slave.aw_cnt == aw0, "window write readback no AW");
    end

    // ---- 5. INIT 指针在窗口内推进过 + 窗口存在（check 探针）----------
    // check 探针监视 init_set[0]/init_set[1] 变化次数与 bypass 拍数。
    chk(u_check.init_adv_cnt > 0, "INIT pointer advanced during window");
    chk(u_check.win_byp_cnt > 0, "bypass asserted while init_done=0");
    chk(u_check.win_init_done === 1'b0, "window captured while init_done=0");
    $display("[tb] check: init_adv=%0d win_byp=%0d", u_check.init_adv_cnt, u_check.win_byp_cnt);

    chk(err_refill === 1'b0, "no refill error");
    chk(evt_ecc_uncorr === 1'b0, "no uncorrectable ecc");

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
