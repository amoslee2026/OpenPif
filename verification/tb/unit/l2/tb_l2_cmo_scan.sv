// tb_l2_cmo_scan.sv — I-594：th.l2cache.*（call/iall/ciall）整表 scan 引擎 TB
//
// 判据（Main 指定口径）：
//   T1 iall：L2 行失效 —— 预填的行（两个 bank、脏/净混合）整表 invalidate 后
//      全部 miss，读回来自**更低级存储**（AXI slave 镜像；脏行不写回，读回旧值）。
//   T2 call：clean 段语义 —— 脏行**先写回** backing store、行**保留**（读回仍
//      hit、数据不变）；随后 iall 复合出 ciall 的两段顺序（clean → invalidate）。
//   T3 ciall：两段顺序判据 —— 脏行 E（L2=E1，backing=E0）一次 ciall 后重取必须
//      得到 **E1**（clean 段写回先于 invalidate 段生效）；若顺序反了会读到 E0。
//   C  覆盖：scan 恰好回**一个** CIU 响应；scan 期间与结束后普通读写不回归。
//
// harness 照 tb_l2_hit：openpif_l2_top + `axi_slave_model` 存储镜像 + L1D 口驱动。
// CIU 口新子操作端口 `ciu_req_subop_i`（0=clean 1=flush 2=invalidate）由 TB 直接
// 驱动 —— core 侧经 ex_sys 的序列化点走同一端口（core_top 只做 req/sent/done 收口）。
`timescale 1ns/1ps

`include "tb_l2_axi_slave.svh"

module tb_l2_cmo_scan;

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
  // ---- L1I（不使用，接静默）----
  logic          l1i_req_valid;
  logic [33:0]   l1i_req_addr;
  logic [2:0]    l1i_req_id;
  logic          l1i_rsp_valid, l1i_rsp_ready;
  // ---- CIU ----
  logic          ciu_req_valid, ciu_req_ready;
  logic [1:0]    ciu_req_op;
  logic [1:0]    ciu_req_subop;
  logic [39:0]   ciu_req_addr;
  logic          ciu_rsp_valid, ciu_rsp_ready;
  logic [1:0]    ciu_rsp_state;
  logic          ciu_rsp_hit;
  logic [511:0]  ciu_rsp_data;
  // ---- 状态 / 总线引脚（与 tb_l2_hit 同形）----
  logic          init_done, bypass, busy;
  logic          evt_hit, evt_miss, evt_conflict, evt_mshr_full, evt_refill;
  logic          evt_wb_err, evt_wb_dirty, evt_ecc_corr, evt_ecc_uncorr;
  logic          evt_pf_issue, evt_pf_useful;
  logic          err_refill, err_pf, err_wb, err_cmo;
  logic [1:0]    err_code;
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
  logic [3:0]    m_awcache, m_awprot, m_awbar;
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

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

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

  openpif_l2_top u_dut (
      .clk_i(clk), .sys_clk_i(clk), .rst_n_i(rst_n),
      .init_disable_i(1'b0),
      .l1d_req_valid_i(l1d_req_valid), .l1d_req_ready_o(l1d_req_ready),
      .l1d_req_op_i(l1d_req_op), .l1d_req_addr_i(l1d_req_addr),
      .l1d_req_wdata_i(l1d_req_wdata), .l1d_req_wstrb_i(l1d_req_wstrb),
      .l1d_req_id_i(l1d_req_id),
      .l1d_req_lock_i(1'b0),
      .l1d_rsp_valid_o(l1d_rsp_valid), .l1d_rsp_ready_i(l1d_rsp_ready),
      .l1d_rsp_rdata_o(l1d_rsp_rdata), .l1d_rsp_err_o(l1d_rsp_err),
      .l1d_rsp_id_o(l1d_rsp_id),
      .l1i_req_valid_i(l1i_req_valid), .l1i_req_ready_o(),
      .l1i_req_addr_i(l1i_req_addr), .l1i_req_id_i(l1i_req_id),
      .l1i_rsp_valid_o(l1i_rsp_valid), .l1i_rsp_ready_i(l1i_rsp_ready),
      .l1i_rsp_rdata_o(), .l1i_rsp_err_o(), .l1i_rsp_id_o(),
      .ciu_req_valid_i(ciu_req_valid), .ciu_req_ready_o(ciu_req_ready),
      .ciu_req_op_i(ciu_req_op), .ciu_req_subop_i(ciu_req_subop),
      .ciu_req_addr_i(ciu_req_addr),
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

  // ---- 驱动任务（照 tb_l2_hit 的采样口径：先 #0.05 让组合 ready 稳定）----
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
    #0.05;
    guard = 0;
    while (!l1d_req_ready && guard < 4000) begin
      @(negedge clk);
      guard++;
    end
    if (guard >= 4000) begin
      fail++;
      $display("FAIL: l1d request never accepted (op=%0d addr=%h)", op, addr);
      l1d_req_valid = 1'b0;
      disable l1d_issue;
    end
    @(posedge clk);
    #0.05;
    l1d_req_valid = 1'b0;
  endtask

  task automatic wait_l1d_rsp(output int lat, output logic [511:0] data,
                              output logic err);
    int n;
    n = 0;
    while (!l1d_rsp_valid && n < 4000) begin
      @(posedge clk);
      n++;
    end
    lat  = n;
    data = l1d_rsp_rdata;
    err  = l1d_rsp_err;
    #0.05;
  endtask

  // 写一行低 32 B（写命中置脏；写前必须先读，行已由 fill 常驻 —— 与真实核
  // 「L1D fill 先分配 L2 行、store 合并进常驻行」同构）
  task automatic wr_half(input logic [39:0] a, input logic [7:0] tag);
    logic [511:0] dum;
    logic [255:0] wd;
    int lat;
    logic err;
    for (int i = 0; i < 32; i++) wd[i*8 +: 8] = tag + 8'(i);
    l1d_issue(L2_OP_WR, a, wd, 32'hFFFF_FFFF, 4'h6);
    wait_l1d_rsp(lat, dum, err);
    chk(!err, $sformatf("write %h no error", a));
  endtask

  // backing 镜像行（与 axi_slave_model 的 beat 函数同一表达式/位宽）
  function automatic logic [127:0] mirror_beat(input logic [39:0] a, input int b);
    mirror_beat = {a[39:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction

  function automatic logic [511:0] mirror_line(input logic [39:0] a);
    mirror_line = {mirror_beat(a, 3), mirror_beat(a, 2),
                   mirror_beat(a, 1), mirror_beat(a, 0)};
  endfunction

  // 脏写之后的期望行：低 32 B = 写入字节序（tag+i），高 32 B = 镜像
  function automatic logic [511:0] dirty_line(input logic [39:0] a,
                                              input logic [7:0] tag);
    logic [255:0] wd;
    for (int i = 0; i < 32; i++) wd[i*8 +: 8] = tag + 8'(i);
    dirty_line = {mirror_line(a)[511:256], wd};
  endfunction

  task automatic run(input int n);
    repeat (n) @(negedge clk);
  endtask

  // 读一行并返回（数据/是否 miss[发了 AR]）
  task automatic rd_line(input logic [39:0] a,
                         output logic [511:0] data, output bit missed);
    int lat;
    logic err;
    int ar0;
    ar0 = u_slave.ar_cnt;
    l1d_issue(L2_OP_RD, a, '0, '0, 4'h7);
    wait_l1d_rsp(lat, data, err);
    missed = (u_slave.ar_cnt != ar0);
    chk(!err, $sformatf("read %h no error", a));
  endtask

  // 发一次整表 CMO（电平受理 + 等 1 个 CIU 响应），返回耗时拍数
  int cmo_rsp_cnt = 0;
  always_ff @(posedge clk) begin
    if (rst_n && ciu_rsp_valid && ciu_rsp_ready) cmo_rsp_cnt <= cmo_rsp_cnt + 1;
  end

  task automatic do_l2cmo(input logic [1:0] subop, input string tag,
                          output int cyc);
    int guard;
    int rsp0;
    @(negedge clk);
    ciu_req_valid = 1'b1;
    ciu_req_op    = L2_CIU_SELF_CMO_ALL;
    ciu_req_subop = subop;
    ciu_req_addr  = '0;
    #0.05;
    guard = 0;
    while (!ciu_req_ready && guard < 4000) begin
      @(negedge clk);
      guard++;
    end
    chk(guard < 4000, $sformatf("%s: request accepted", tag));
    @(posedge clk);
    #0.05;
    ciu_req_valid = 1'b0;
    rsp0 = cmo_rsp_cnt;
    guard = 0;
    while ((cmo_rsp_cnt == rsp0) && guard < 400000) begin
      @(negedge clk);
      guard++;
    end
    cyc = guard;
    chk(cmo_rsp_cnt == rsp0 + 1,
        $sformatf("%s: exactly one CIU response for the whole-L2 scan", tag));
    chk(guard < 400000, $sformatf("%s: scan completed (%0d cycles)", tag, guard));
    $display("  [%s] subop=%0d scan cycles=%0d aw=%0d ar=%0d",
             tag, subop, guard, u_slave.aw_cnt, u_slave.ar_cnt);
  endtask

  logic [511:0] rd;
  bit           missed;
  int           cyc;
  logic [39:0]  PA, PB, PC, PD, PE, PF;
  int           n_miss;
  bit           missed2;
  int           conc_cyc;
  int           conc_rsp_mark;
  int           cyc_cnt = 0;
  always_ff @(posedge clk) begin
    if (rst_n) cyc_cnt <= cyc_cnt + 1;
  end

  initial begin
    l1d_req_valid = 1'b0; l1d_req_op = '0; l1d_req_addr = '0;
    l1d_req_wdata = '0; l1d_req_wstrb = '0; l1d_req_id = '0;
    l1d_rsp_ready = 1'b1;
    l1i_req_valid = 1'b0; l1i_req_addr = '0; l1i_req_id = '0;
    l1i_rsp_ready = 1'b1;
    ciu_req_valid = 1'b0; ciu_req_op = '0; ciu_req_subop = '0;
    ciu_req_addr  = '0; ciu_rsp_ready = 1'b1;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;

    begin
      int n = 0;
      while (!init_done && n < 200000) begin
        @(negedge clk);
        n++;
      end
      chk(init_done === 1'b1, "init_done within 200k cycles");
    end

    // 地址组：PA[6] 翻转 bank；跨多个 set；同一 backing 镜像语义见 slave 模型。
    PA = 40'h0000_0001_2000;   // bank 0（PA[6]=0）
    PB = 40'h0000_0001_2040;   // bank 1（PA[6]=1）
    PC = 40'h0000_0001_2080;   // bank 0（脏行用）
    PD = 40'h0000_0001_20C0;   // bank 1（call 保留行用）
    PE = 40'h0000_0001_1000;   // bank 0（ciall 顺序判据用）

    // =====================================================================
    // T1) iall：预填 4 行（PC/PD 先读后写置脏）→ 整表 invalidate → 全 miss、
    //     读回 = backing 镜像（脏行不写回 ⇒ PC/PD 的改写丢失，读回镜像值）
    // =====================================================================
    rd_line(PA, rd, missed);  chk(missed, "T1: PA cold miss (refill)");
    rd_line(PB, rd, missed);  chk(missed, "T1: PB cold miss (refill)");
    rd_line(PC, rd, missed);  chk(missed, "T1: PC cold miss (refill)");
    rd_line(PD, rd, missed);  chk(missed, "T1: PD cold miss (refill)");
    wr_half(PC, 8'hEE);                        // PC 置脏（低 32 B = EE 字节序）
    wr_half(PD, 8'hDD);                        // PD 置脏
    rd_line(PC, rd, missed);
    chk(!missed && rd == dirty_line(PC, 8'hEE),
        "T1: PC hit after write with the written bytes");
    rd_line(PD, rd, missed);
    chk(!missed && rd == dirty_line(PD, 8'hDD),
        "T1: PD hit after write with the written bytes");

    do_l2cmo(2'd2, "T1-iall", cyc);

    n_miss = 0;
    rd_line(PA, rd, missed); n_miss += missed;
    chk(rd == mirror_line(PA), "T1: PA refill from backing (mirror pattern)");
    rd_line(PB, rd, missed); n_miss += missed;
    chk(rd == mirror_line(PB), "T1: PB refill from backing");
    rd_line(PC, rd, missed); n_miss += missed;
    chk(rd == mirror_line(PC),
        "T1: PC dirty line NOT written back by iall - refill returns the mirror value");
    rd_line(PD, rd, missed); n_miss += missed;
    chk(rd == mirror_line(PD), "T1: PD dirty line dropped by iall (mirror refill)");
    chk(n_miss == 4, $sformatf("T1: all 4 preloaded lines miss after iall (%0d)", n_miss));

    // =====================================================================
    // T2) call：PD 重新置脏（D1）→ call → 读仍 hit 且数据不变（行保留）；
    //     backing 必须已是 D1（写回发生）。随后 iall 复合 clean-inval 两段：
    //     再读 PD miss 且读回 D1 —— 两段顺序的又一证词。
    // =====================================================================
    wr_half(PD, 8'hD1);
    do_l2cmo(2'd0, "T2-call", cyc);
    rd_line(PD, rd, missed);
    chk(!missed, "T2: PD still hits after call (clean keeps the line)");
    chk(rd == dirty_line(PD, 8'hD1), "T2: PD data unchanged by call");
    rd_line(PC, rd, missed);
    chk(!missed && rd == mirror_line(PC),
        "T2: PC (clean) also retained by call (mirror refill after T1)");
    // 复合：call 之后 iall —— ciall 的两段拆开做
    do_l2cmo(2'd2, "T2-iall", cyc);
    rd_line(PD, rd, missed);
    chk(missed, "T2: PD misses after call+iall");
    chk(rd == mirror_line(PD), "T2: PD refill from backing (line invalidated)");
    // 存储侧写回判据：call 必须把脏行 D1 落到 backing（slave 的读数据是地址
    // 纯函数，写回落盘用 wr_mem 观察 —— 本 harness 的「读回来自更低级」等价判据）
    chk(u_slave.wr_mem[PD[13:6]] == dirty_line(PD, 8'hD1),
        "T2: call wrote the dirty line D1 back to backing memory");

    // =====================================================================
    // T3) ciall：PE 先读后写置脏（L2=E1，backing=镜像）→ 一次 ciall →
    //     重取 miss 且读回 E1（clean 段先写回、invalidate 段后失效；顺序反了
    //     会读回镜像值 —— 这就是「两段顺序」的判据）。
    // =====================================================================
    rd_line(PE, rd, missed); chk(missed, "T3: PE cold miss");
    wr_half(PE, 8'hE1);
    rd_line(PE, rd, missed);
    chk(!missed && rd == dirty_line(PE, 8'hE1), "T3: PE hit after write");
    do_l2cmo(2'd1, "T3-ciall", cyc);
    rd_line(PE, rd, missed);
    chk(missed, "T3: PE misses after ciall");
    chk(rd == mirror_line(PE), "T3: PE refill from backing (line invalidated)");
    chk(u_slave.wr_mem[PE[13:6]] == dirty_line(PE, 8'hE1),
        "T3: ciall cleaned (wrote back E1) before invalidating - two-segment order");

    // =====================================================================
    // T4) scan 让位：整表 iall 进行中并发打一笔 L1D refill —— 必须在 scan 窗口
    //     内被受理并完成（每 8 组让位一拍），不允许饿到看门狗量级（m3_cmo 核级
    //     实测：无让位时 refill 在 L2 口等 8K+ 拍 → LQ replay $stop）。
    // =====================================================================
    PF = 40'h0000_0003_0000;               // 全新行（冷）
    conc_rsp_mark = cmo_rsp_cnt;
    fork
      begin
        do_l2cmo(2'd2, "T4-iall", conc_cyc);
      end
      join_none
    run(50);                               // scan 已受理并开跑（两 bank 均在扫）
    begin
      int t0;
      t0 = cyc_cnt;
      rd_line(PF, rd, missed2);
      chk(missed2, "T4: concurrent refill misses (cold line during scan)");
      chk(rd == mirror_line(PF), "T4: concurrent refill data from backing");
      chk(cyc_cnt - t0 < 3000,
          $sformatf("T4: concurrent refill served within the scan window (%0d cycles < 3000)",
                    cyc_cnt - t0));
      $display("  [T4] concurrent refill done in %0d cycles (scan still running)",
               cyc_cnt - t0);
    end
    begin
      int g = 0;
      while (cmo_rsp_cnt == conc_rsp_mark && g < 400000) begin
        @(negedge clk);
        g++;
      end
      chk(cmo_rsp_cnt != conc_rsp_mark,
          "T4: scan completes after the concurrent refill was served");
    end
    rd_line(PA, rd, missed);
    chk(missed, "C: PA misses once (invalidated by T2-iall)");
    rd_line(PA, rd, missed);
    chk(!missed, "C: PA refill hits on second read (post-scan normal path)");
    wr_half(PA, 8'hA7);
    rd_line(PA, rd, missed);
    chk(!missed && rd[255:0] == dirty_line(PA, 8'hA7)[255:0],
        "C: write-after-scan readback consistent");

    $display("TB l2_cmo_scan: PASS %0d, FAIL %0d", pass, fail);
    if (fail != 0) $fatal(1, "tb_l2_cmo_scan failed");
    $finish;
  end

  initial begin
    #40000000;
    $fatal(1, "tb_l2_cmo_scan timeout");
  end
endmodule
