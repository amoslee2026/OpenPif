// openpif_core_dut_rtl.sv — 真核 wrapper：openpif_core_top ↔ verification/tb/core 端口契约
//
// 职责
//   1. 把 core_top 的 ACE-lite（带 lock/cache/prot/domain/snoop、bar、4-bit RRESP）
//      收窄成 TB 的 AXI4（2-bit RRESP）主口；
//   2. 把 core_top 的 6-lane 退休向量串行化成一个每拍最多一条的 trace 流；
//   3. 把 TB 的 `boot_pc_i`（ELF e_entry）接到 core_top 的复位向量引脚（I-03）。
//
// trace 的 retire_wdata 来自 core_top 的仿真侧写回影子表（ROB 本身不保存写回数据）。
//
// mtime（CLINT 计时器）
//   core_top 的 `mtime_i` 是**平台**输入（SoC 侧的 CLINT/MTIMER），本 TB 用自由
//   计数器代替（每拍 +1）。三点口径：
//     1) 只服务 `rdtime`/`time`/`timeh`（CSR 0xC01/0xC81）的单调性；ISS 侧同样是
//        递增的，legacy 用例（如 m2_trap_su 的 A-152 判据）依赖"两次 rdtime 严格
//        递增"；
//     2) 不参与中断：MTIP/STIP 由 `irq_src_i` 注入，`stimecmp` 的比较发生在 CSR
//        内部（`i_mtime` 只作为比较输入，本 TB 不因此产生中断）；
//     3) 任何用例都不得断言精确时间差（tick 频率是平台属性）——只做区间/单调判据。

`timescale 1ns/1ps
module openpif_core_dut
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
(
    input  logic         clk_i,
    input  logic         rst_n,
    input  logic [63:0]  boot_pc_i,

    output logic [3:0]   m_arid,
    output logic [63:0]  m_araddr,
    output logic [7:0]   m_arlen,
    output logic [2:0]   m_arsize,
    output logic [1:0]   m_arburst,
    output logic         m_arvalid,
    input  logic         m_arready,
    input  logic [3:0]   m_rid,
    input  logic [127:0] m_rdata,
    input  logic [1:0]   m_rresp,
    input  logic         m_rlast,
    input  logic         m_rvalid,
    output logic         m_rready,

    output logic [3:0]   m_awid,
    output logic [63:0]  m_awaddr,
    output logic [7:0]   m_awlen,
    output logic [2:0]   m_awsize,
    output logic [1:0]   m_awburst,
    output logic         m_awvalid,
    input  logic         m_awready,
    output logic [127:0] m_wdata,
    output logic [15:0]  m_wstrb,
    output logic         m_wlast,
    output logic         m_wvalid,
    input  logic         m_wready,
    input  logic [3:0]   m_bid,
    input  logic [1:0]   m_bresp,
    input  logic         m_bvalid,
    output logic         m_bready,

    // 退休 trace：每拍一整组（lane 0 = 程序序最旧），无串行化、无 FIFO ⇒ 无损。
    // retire_vec_valid[l] 为 0 的 lane 的载荷无意义。
    output logic [5:0]        retire_vec_valid,
    output logic [5:0][63:0]  retire_pc,
    output logic [5:0][31:0]  retire_inst,
    output logic [5:0][4:0]   retire_rd,
    output logic [5:0][63:0]  retire_wdata,
    output logic [1:0]        retire_priv,

    output logic [63:0]  instret_o,
    output logic         halted_o,
    output logic [63:0]  mcause_o,

    // PMU 事件总线（bit[n] = 事件号 n 本拍发生一次），TB 侧自行累计
    output logic [63:0]  pmu_evt_o
);

  logic [PA_W-1:0]         ct_araddr;
  logic [PA_W-1:0]         ct_awaddr;
  logic [3:0]              ct_rresp;
  logic [5:0]              ct_rv;
  logic [5:0][VA_W-1:0]    ct_pc;
  logic [5:0][31:0]        ct_inst;
  logic [5:0][4:0]         ct_rd;
  logic [5:0][63:0]        ct_wdata;
  logic [1:0]              ct_priv;

  logic [63:0]             ct_instret;
  logic [63:0]             ct_mcause;
  logic                    ct_halted;

  assign m_araddr = 64'(ct_araddr);
  assign m_awaddr = 64'(ct_awaddr);
  assign ct_rresp = {2'b00, m_rresp};

  // CLINT mtime 替身（见文件头）：自由递增，复位为 0。
  logic [63:0] mtime_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) mtime_q <= 64'd0;
    else        mtime_q <= mtime_q + 64'd1;
  end

  openpif_core_top u_core (
      .clk_i             (clk_i),
      .sys_clk_i         (clk_i),
      .rst_n             (rst_n),
      .boot_pc_i         (boot_pc_i),
      .hartid_i          ('0),
      .lpmd_b_o           (),
      .l2_busy_o          (),
      .l2cache_flush_req_i (1'b0),
      .l2cache_flush_done_o (),
      .l2cache_init_disable_i (1'b0),
      .mdbgen_i           (1'b1),
      .zdbgen_i           (16'hFFFF),
      .zoneid_o           (),
      .par_violation_o    (),
      .irq_src_i         ('0),
      .mtime_i           (mtime_q),
      .dbg_req_i         (1'b0),
      .dbg_halt_i        (1'b0),
      // ---- 调试 hook（phase 2）：本 harness 不跑调试用例，输入全 tie 0。
      //      `dbg_halted_o` 现在 = 调试 halted（原来的 WFI 睡眠语义已移除）。
      .dbg_halt_req_i     (1'b0),
      .dbg_resume_req_i   (1'b0),
      .dbg_resethaltreq_i (1'b0),
      .dbg_step_i         (1'b0),
      .dbg_reg_vld_i      (1'b0),
      .dbg_reg_wr_i       (1'b0),
      .dbg_reg_is_csr_i   (1'b0),
      .dbg_reg_addr_i     (16'd0),
      .dbg_reg_wdata_i    (64'd0),
      .dbg_reg_size_i     (2'd0),
      .dbg_reg_rsp_vld_o  (),
      .dbg_reg_err_o      (),
      .dbg_reg_rdata_o    (),
      .dbg_pb_vld_i       (1'b0),
      .dbg_pb_insn_i      (32'd0),
      .dbg_pb_itr_i       (1'b0),
      .dbg_pb_idx_o       (),
      .dbg_pb_done_o      (),
      .dbg_pb_err_o       (),
      .dbg_halted_o       (),
      .dbg_mode_o         (),
      .dbg_halt_cause_o   (),
      .dbg_dpc_o          (),
      .dbg_dcsr_prv_o     (),
      .dbg_dcsr_step_o    (),

      .m_arid            (m_arid),
      .m_araddr          (ct_araddr),
      .m_arlen           (m_arlen),
      .m_arsize          (m_arsize),
      .m_arburst         (m_arburst),
      .m_arlock          (),
      .m_arcache         (),
      .m_arprot          (),
      .m_ardomain        (),
      .m_arsnoop         (),
      .m_arvalid         (m_arvalid),
      .m_arready         (m_arready),
      .m_rid             (m_rid),
      .m_rdata           (m_rdata),
      .m_rresp           (ct_rresp),
      .m_rlast           (m_rlast),
      .m_rvalid          (m_rvalid),
      .m_rready          (m_rready),

      .m_awid            (m_awid),
      .m_awaddr          (ct_awaddr),
      .m_awlen           (m_awlen),
      .m_awsize          (m_awsize),
      .m_awburst         (m_awburst),
      .m_awlock          (),
      .m_awcache         (),
      .m_awprot          (),
      .m_awbar           (),
      .m_awdomain        (),
      .m_awsnoop         (),
      .m_awvalid         (m_awvalid),
      .m_awready         (m_awready),
      .m_wdata           (m_wdata),
      .m_wstrb           (m_wstrb),
      .m_wlast           (m_wlast),
      .m_wvalid          (m_wvalid),
      .m_wready          (m_wready),
      .m_bid             (m_bid),
      .m_bresp           (m_bresp),
      .m_bvalid          (m_bvalid),
      .m_bready          (m_bready),

      .retire_valid_o    (ct_rv),
      .retire_pc_o       (ct_pc),
      .retire_inst_o     (ct_inst),
      .retire_rd_o       (ct_rd),
      .retire_wdata_o    (ct_wdata),
      .retire_priv_o     (ct_priv),
      .instret_o         (ct_instret),
      .mcause_o          (ct_mcause),
      .halted_o          (ct_halted),
      .o_pmu_evt_pulse   (pmu_evt_o)
  );


  // ---- 临时诊断（+qy_debug）：AXI 请求与退休事件 -------------------------
`ifndef SYNTHESIS
  bit dbg_en;
  initial dbg_en = $test$plusargs("qy_debug");
  always_ff @(posedge clk_i) begin
    if (dbg_en) begin
      if (m_arvalid && m_arready)
        $display("[QYDBG R %0t] ar addr=%h", $time, m_araddr);
      if (m_awvalid && m_awready)
        $display("[QYDBG W %0t] aw addr=%h", $time, m_awaddr);
      if (m_rvalid && m_rready)
        $display("[QYDBG RSP %0t] r data=%h last=%0b", $time, m_rdata[31:0], m_rlast);
      if (ct_rv != 0)
        $display("[QYDBG RET %0t] n=%0d pc0=%h inst0=%h", $time, $countones(ct_rv), ct_pc[0], ct_inst[0]);
    end
  end
`endif

  // ---- 流水延迟探针（+qy_lat=FILE）：仅仿真，默认关闭，不改架构--------------
  // 只读层次引用，逐事件打点；离线脚本（verification/tb/core/lat/analyze.py）配对算延迟。
  // 周期号 lat_cyc 是"已过拍数"，同一拍的事件共享同一个号。
`ifndef SYNTHESIS
  int             lat_fd;
  string          lat_path;
  longint unsigned lat_cyc;
  initial begin
    lat_fd = 0;
    if ($value$plusargs("qy_lat=%s", lat_path)) begin
      lat_fd = $fopen(lat_path, "w");
      if (lat_fd == 0) $display("QYLAT: cannot open %s", lat_path);
    end
  end
  final begin
    if (lat_fd != 0) $fclose(lat_fd);
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n) lat_cyc <= 0;
    else        lat_cyc <= lat_cyc + 1;
  end

  always_ff @(posedge clk_i) begin
    if (lat_fd != 0 && rst_n) begin
      // ---- 发射（真实 grant，redirect 拍已由 issue_top 挡住）----------------
      for (int p = 0; p < 8; p++) begin
        if (u_core.issue_valid[p])
          $fwrite(lat_fd,
                  "ISS %0d p=%0d pc=%016x fu=%0d ld=%0d st=%0d dst=%0d s0=%0d s1=%0d s2=%0d rob=%0d\n",
                  lat_cyc, p, u_core.issue_uop[p].pc, int'(u_core.issue_uop[p].fu),
                  u_core.issue_uop[p].is_load, u_core.issue_uop[p].is_store,
                  u_core.issue_uop[p].dst_preg[0],
                  u_core.issue_uop[p].src_preg[0], u_core.issue_uop[p].src_preg[1],
                  u_core.issue_uop[p].src_preg[2], u_core.issue_uop[p].rob_tag);
      end
      // ---- dispatch（进入 IQ）---------------------------------------------
      for (int p = 0; p < 6; p++) begin
        if (u_core.u_issue_top.disp_valid_i[p])
          $fwrite(lat_fd, "DSP %0d p=%0d pc=%016x dst=%0d s0=%0d s1=%0d s2=%0d rob=%0d\n",
                  lat_cyc, p, u_core.u_issue_top.disp_uop_i[p].pc,
                  u_core.u_issue_top.disp_uop_i[p].dst_preg[0],
                  u_core.u_issue_top.disp_uop_i[p].src_preg[0],
                  u_core.u_issue_top.disp_uop_i[p].src_preg[1],
                  u_core.u_issue_top.disp_uop_i[p].src_preg[2],
                  u_core.u_issue_top.disp_uop_i[p].rob_tag);
      end
      // ---- 取指 / L1I ------------------------------------------------------
      if (u_core.u_fetch_top.u_fetch_pipe.f1_valid_i &&
          u_core.u_fetch_top.u_fetch_pipe.f1_ready_o)
        $fwrite(lat_fd, "F1 %0d pc=%016x\n", lat_cyc,
                u_core.u_fetch_top.u_fetch_pipe.f1_pc_i);
      if (u_core.u_fetch_top.u_fetch_pipe.f2_valid_q)
        $fwrite(lat_fd, "F2 %0d pc=%016x hit=%0d miss=%0d\n", lat_cyc,
                u_core.u_fetch_top.u_fetch_pipe.f2_pc_q,
                u_core.u_fetch_top.u_fetch_pipe.f2_hit,
                u_core.u_fetch_top.u_fetch_pipe.f2_miss_q);
      if (u_core.u_fetch_top.u_fetch_pipe.l1i_req_valid_o &&
          u_core.u_fetch_top.u_fetch_pipe.l1i_req_ready_i)
        $fwrite(lat_fd, "L1IQ %0d pa=%016x\n", lat_cyc,
                {u_core.u_fetch_top.u_fetch_pipe.l1i_req_pa_o[PA_W-1:6], 6'b0});
      if (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_valid_o &&
          u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ready_i)
        $fwrite(lat_fd, "IB %0d pc=%016x cnt=%0d\n", lat_cyc,
                u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_pc_o[0],
                u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_cnt_o);
      if (u_core.l1i_fill_tag_we)
        $fwrite(lat_fd, "IF %0d pa=%016x set=%0d way=%0d\n", lat_cyc,
                {u_core.l1i_out_pa_q[PA_W-1:6], 6'b0},
                u_core.l1i_fill_tag_addr[6:0], u_core.l1i_fill_tag_addr[9:7]);
      // ---- L1D：请求（A 级）/ 响应（C 级）/ 填充完成 ------------------------
      for (int l = 0; l < 2; l++) begin
        if (u_core.u_lsu.ld_req_v[l] && u_core.u_lsu.ld_req_r[l])
          $fwrite(lat_fd, "LQ %0d l=%0d pc=%016x pa=%016x off=%0d nb=%0d\n",
                  lat_cyc, l, u_core.u_lsu.op_e1[l].pc, u_core.u_lsu.op_e1[l].pa,
                  u_core.u_lsu.op_e1[l].off, u_core.u_lsu.op_e1[l].nbytes);
        if (u_core.u_lsu.ld_rsp_v[l])
          $fwrite(lat_fd, "LR %0d l=%0d hit=%0d miss=%0d full=%0d off=%0d nb=%0d\n",
                  lat_cyc, l, u_core.u_lsu.ld_rsp_hit[l], u_core.u_lsu.ld_rsp_miss[l],
                  u_core.u_lsu.ld_rsp_full[l], u_core.u_lsu.ld_rsp_off[l],
                  u_core.u_lsu.ld_rsp_nbytes[l]);
        if (u_core.u_lsu.m1_vld[l] && u_core.u_lsu.m1_wb[l] &&
            u_core.u_lsu.op_m1[l].is_load)
          $fwrite(lat_fd, "LW %0d l=%0d pc=%016x data=%016x fwd=%0d tag=%0d\n",
                  lat_cyc, l, u_core.u_lsu.op_m1[l].pc, u_core.u_lsu.m1_data[l],
                  u_core.u_lsu.fwd_hit_m1[l], u_core.u_lsu.op_m1[l].rob_tag);
      end
      if (u_core.u_lsu.l1d_fill_v)
        $fwrite(lat_fd, "LF %0d id=%0d\n", lat_cyc, u_core.u_lsu.l1d_fill_id);
      // ---- L2 口（L1D / L1I 请求与响应）------------------------------------
      if (u_core.l2_l1d_req_valid && u_core.l2_l1d_req_ready)
        $fwrite(lat_fd, "DQ %0d op=%0d addr=%016x id=%0d\n", lat_cyc,
                u_core.l2_l1d_req_op, u_core.l2_l1d_req_addr, u_core.l2_l1d_req_id);
      if (u_core.l2_l1d_rsp_valid)
        $fwrite(lat_fd, "DR %0d id=%0d err=%0d\n", lat_cyc,
                u_core.l2_l1d_rsp_id, u_core.l2_l1d_rsp_err);
      if (u_core.l2_l1i_req_valid && u_core.l2_l1i_req_ready)
        $fwrite(lat_fd, "IQ %0d addr=%016x id=%0d\n", lat_cyc,
                {u_core.l2_l1i_req_addr, 6'b0}, u_core.l2_l1i_req_id);
      if (u_core.l2_l1i_rsp_valid)
        $fwrite(lat_fd, "IR %0d id=%0d err=%0d\n", lat_cyc,
                u_core.l2_l1i_rsp_id, u_core.l2_l1i_rsp_err);
      // ---- 唤醒广播（PRF 写使能口径）--------------------------------------
      for (int w = 0; w < 8; w++) begin
        if (u_core.issue_wb_valid[w])
          $fwrite(lat_fd, "WB %0d w=%0d preg=%0d data=%016x\n", lat_cyc, w,
                  u_core.issue_wb_tag[w], u_core.wb8_data[w]);
      end
      // ---- 重定向 ----------------------------------------------------------
      if (u_core.fe_redirect_valid)
        $fwrite(lat_fd, "RD %0d pc=%016x\n", lat_cyc, u_core.fe_redirect_pc);
      if (u_core.exec_redirect_valid)
        $fwrite(lat_fd, "RX %0d pc=%016x rob=%0d\n", lat_cyc,
                u_core.exec_redirect_pc, u_core.exec_redirect_rob);
    end
  end
`endif

  assign instret_o = ct_instret;
  assign halted_o  = ct_halted;
  assign mcause_o  = ct_mcause;

  // ---- 6-lane 退休向量 → 逐拍整组 trace --------------------------------------
  // 每拍把整组 6 lane 直接送出去（lane 0 = 程序序最旧）。不再做"每拍一条"的
  // 串行化，因此不存在 6 条/拍 > 1 条/拍 的溢出可能；TB 逐拍按 lane 顺序展开。
  always_comb begin
    for (int l = 0; l < 6; l++) begin
      retire_pc[l]    = 64'(ct_pc[l]);
      retire_inst[l]  = ct_inst[l];
      retire_rd[l]    = ct_rd[l];
      retire_wdata[l] = ct_wdata[l];
    end
  end
  assign retire_vec_valid = ct_rv;
  assign retire_priv      = ct_priv;

`ifndef SYNTHESIS
  // 契约：有效 lane 必须是低位连续的 0..n-1（core_top 的 ret_num 语义），
  // 否则 TB 的 lane 展开顺序就不再等于程序序。
  always_ff @(posedge clk_i) begin
    if (rst_n && (ct_rv != '0) && ((ct_rv & (ct_rv + 6'd1)) != '0))
      $error("OPENPIF_CORE_DUT: retire_vec_valid=%b 不是低位连续 mask", ct_rv);
  end
`endif

`ifndef SYNTHESIS
  // I-03：core_top 已接 `boot_pc_i`（复位向量引脚 rvba），ELF 可以链在任意
  // 16 MiB DRAM 基址内；这里只在入口落在仿真 DRAM 之外时报错。
  always_ff @(posedge clk_i) begin
    if (rst_n && (ct_instret == 0) &&
        ((boot_pc_i < 64'h8000_0000) || (boot_pc_i >= 64'h8100_0000)))
      $display("OPENPIF_CORE_DUT: WARNING boot_pc_i=%h 不在仿真 DRAM [0x8000_0000,0x8100_0000)",
               boot_pc_i);
  end
`endif

`ifndef SYNTHESIS
  // ---------------------------------------------------------------------
  // 取指流水排障窗口（与 `+fe_chk_wr_from` / `+qy_debug` 同一类钩子）：
  //   +fe_dbg_lo=<n> +fe_dbg_hi=<n>  在拍号窗口内逐拍打印取指流水关键信号
  //   （重定向来源 / F1 接收 / ibuf 写口 / F2·F3·F4 的状态与决策）。
  // 拍号与 fe_stream_check 内部的 `cyc` 同源（同一复位、同拍递增），因此
  // "检查器报某拍违规 ⇒ 打开该拍窗口"可以直接看到现场。默认关闭，零输出。
  // ---------------------------------------------------------------------
  int unsigned dbg_lo, dbg_hi;
  bit          fd_en;
  logic [63:0] dbg_cyc;
  initial begin
    fd_en = $value$plusargs("fe_dbg_lo=%d", dbg_lo) &
            $value$plusargs("fe_dbg_hi=%d", dbg_hi);
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) dbg_cyc <= '0;
    else        dbg_cyc <= dbg_cyc + 64'd1;
  end
  always_ff @(posedge clk_i) begin
    if (rst_n && fd_en &&
        (dbg_cyc >= 64'(dbg_lo)) && (dbg_cyc <= 64'(dbg_hi)))
      $display("[dbg] c=%0d fl=%b e1=%b/%h trp=%b/%h f3r=%b/%h fen=%b flush=%b | f1v=%b f1rdy=%b f1pc=%h lp=%b lwr=%b | wrv=%b wrdy=%b cnt=%0d wpc0=%h | f2v=%b f3v=%b f3pc=%h done=%b lat=%b pend=%b dm=%b al=%b sel=%b need=%b | f4ld=%b grpv=%b grppc=%h grpseq=%0d",
               dbg_cyc, u_core.u_fetch_top.flush_all,
               u_core.fe_redirect_valid, u_core.fe_redirect_pc,
               u_core.fe_trap_redirect_valid, u_core.fe_trap_redirect_pc,
               u_core.fe_f3_redirect, u_core.fe_f3_redirect_pc,
               u_core.fe_fence_i_flush, u_core.u_fetch_top.flush_all,
               u_core.u_fetch_top.u_fetch_pipe.f1_valid_i,
               u_core.u_fetch_top.u_fetch_pipe.f1_ready_o,
               u_core.u_fetch_top.u_fetch_pipe.f1_pc_i,
               u_core.u_fetch_top.f1_loop_hit, u_core.u_fetch_top.loop_wr_fire,
               u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_valid_o,
               u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ready_i,
               u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_cnt_o,
               u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_pc_o[0],
               u_core.u_fetch_top.u_fetch_pipe.f2_valid_q,
               u_core.u_fetch_top.u_fetch_pipe.f3_valid_q,
               u_core.u_fetch_top.u_fetch_pipe.f3_pc_q,
               u_core.u_fetch_top.u_fetch_pipe.f3_grp_done_q,
               u_core.u_fetch_top.u_fetch_pipe.f3_lat_q,
               u_core.u_fetch_top.u_fetch_pipe.f3_redir_pend_q,
               u_core.u_fetch_top.u_fetch_pipe.f3_done_match,
               u_core.u_fetch_top.u_fetch_pipe.f3_align,
               u_core.u_fetch_top.u_fetch_pipe.f3_sel,
               u_core.u_fetch_top.u_fetch_pipe.f3_need_redir,
               u_core.u_fetch_top.u_fetch_pipe.f4_ld,
               u_core.u_fetch_top.u_fetch_pipe.grp_valid_q,
               u_core.u_fetch_top.u_fetch_pipe.grp_pc_q,
               u_core.u_fetch_top.u_fetch_pipe.grp_seq_q);
  end

  // ---------------------------------------------------------------------
  // ITLB 响应归属 / trap 归属排障探针（`+itlbdbg`，可配窗口
  // `+itlbdbg_lo=<n> +itlbdbg_hi=<n>`）。默认关闭、零输出。
  // 关注点：ITLB 端口的在途请求 (`pend_q`/`pend_va_q`) 与 F2 当前组
  // (`f2_pc_q`) 是否仍是同一个 VA；以及 trap 现场 (cause/epc/tval)。
  // 用来判定"redirect 之后到达的 ITLB 缺页响应是否被挂到新 PC 上"。
  // ---------------------------------------------------------------------
  bit          it_dbg;
  int          it_lo, it_hi;
  initial begin
    it_dbg = $test$plusargs("itlbdbg");
    if (!$value$plusargs("itlbdbg_lo=%d", it_lo)) it_lo = 0;
    if (!$value$plusargs("itlbdbg_hi=%d", it_hi)) it_hi = 32'h7fff_ffff;
  end
  always_ff @(posedge clk_i) begin
    if (rst_n && it_dbg &&
        (dbg_cyc >= 64'(it_lo)) && (dbg_cyc <= 64'(it_hi))) begin
      if (u_core.itlb_req_valid || u_core.itlb_resp_valid ||
          u_core.u_mmu_top.u_itlb.pend_q)
        $display("[ITLB c=%0d] rqv=%b rdy=%b va=%h | rspv=%b own=%b flt=%0d cau=%0d ppn=%h perm=%b | pend=%b pva=%h walk=%b wvpn=%h | f2v=%b f2pc=%h done=%b hit=%b res=%b fltd=%b miss=%b | fl=%b trp=%b/%h e1=%b/%h f3r=%b",
                 dbg_cyc, u_core.itlb_req_valid, u_core.itlb_req_ready,
                 u_core.itlb_req_va,
                 u_core.itlb_resp_valid,
                 u_core.u_fetch_top.u_fetch_pipe.itlb_resp_own,
                 u_core.itlb_resp_fault,
                 u_core.itlb_resp_cause, u_core.itlb_resp_ppn,
                 u_core.itlb_resp_perm,
                 u_core.u_mmu_top.u_itlb.pend_q,
                 u_core.u_mmu_top.u_itlb.pend_va_q,
                 u_core.u_fetch_top.u_fetch_pipe.itlb_walk_q,
                 u_core.u_fetch_top.u_fetch_pipe.itlb_walk_vpn_q,
                 u_core.u_fetch_top.u_fetch_pipe.f2_valid_q,
                 u_core.u_fetch_top.u_fetch_pipe.f2_pc_q,
                 u_core.u_fetch_top.u_fetch_pipe.f2_itlb_req_done_q,
                 u_core.u_fetch_top.u_fetch_pipe.f2_hit,
                 u_core.u_fetch_top.u_fetch_pipe.f2_resolved,
                 u_core.u_fetch_top.u_fetch_pipe.f2_faulted,
                 u_core.u_fetch_top.u_fetch_pipe.f2_miss_q,
                 u_core.u_fetch_top.flush_all,
                 u_core.fe_trap_redirect_valid, u_core.fe_trap_redirect_pc,
                 u_core.fe_redirect_valid, u_core.fe_redirect_pc,
                 u_core.fe_f3_redirect);
      if (u_core.trap_valid) begin
        $display("[TRAP c=%0d] cause=%0d epc=%h tval=%h to_s=%b intr=%b | trpr=%b/%h | f3flt=%b/%h f4flt=%b/%h wr=%b/%0d/%h/%b",
                 dbg_cyc, u_core.trap_cause, u_core.trap_epc, u_core.trap_tval,
                 u_core.trap_to_s, u_core.trap_intr,
                 u_core.fe_trap_redirect_valid, u_core.fe_trap_redirect_pc,
                 u_core.u_fetch_top.u_fetch_pipe.f3_fault_q,
                 u_core.u_fetch_top.u_fetch_pipe.f3_pc_q,
                 u_core.u_fetch_top.u_fetch_pipe.f4_fault_q,
                 u_core.u_fetch_top.u_fetch_pipe.f4_exc_pc_q,
                 u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_valid_o,
                 u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_cnt_o,
                 u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_pc_o[0],
                 u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_exc_valid_o[0]);
      end
    end
  end

  // ---------------------------------------------------------------------
  // 取指流不变量检查（判据，永久回归，见 fe_stream_check.sv）
  // 事件环转储/调试打印在下面的 openpif_fe_stream_probe（I-567 拆分）。
  logic fe_chk_dump_req;
  // 取指流不变量检查（永久回归，见 fe_stream_check.sv）
  // 逐拍核对 ibuf 写流的单调/连续、交付块不越过截断点、跨行拼接不被丢弃、
  // 相邻 F1 组边界自洽。违规即 $error（带 F3 决策与最近事件环形缓冲）。
  // ---------------------------------------------------------------------
  openpif_fe_stream_check u_fe_stream_check (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n),
      // 只认**真进度**（被 F2 收下）。旧实现把 `flush_all` 吞掉的组也算"采信"，
      // 于是被 flush 杀掉的组会把游标推到它的 pc 上（那不是流进度）⇒ trap 密集的
      // 用例里后续组被判成"不连续"，只能靠 stale credit 遮住（I-567）。
      // 被 flush 杀掉的组由 flush_i 分支处理（清 f1_have，等重定向重新锚定）。
      .f1_acc_i         (u_core.u_fetch_top.u_fetch_pipe.f1_valid_i &&
                         u_core.u_fetch_top.u_fetch_pipe.f1_ready_o),
      .f1_pc_i          (u_core.u_fetch_top.u_fetch_pipe.f1_pc_i),
      .f1_bytes_i       (u_core.u_fetch_top.u_fetch_pipe.f1_bytes_valid_i),
      .f1_bt_i          (u_core.u_fetch_top.u_fetch_pipe.f1_branch_taken_i),
      .f1_btgt_i        (u_core.u_fetch_top.u_fetch_pipe.f1_branch_target_i),
      .f1_loop_hit_i    (u_core.u_fetch_top.f1_loop_hit),
      // F4 直通装载（step 1 优化）：F4 空、或正被 ibuf 接收时都可装载。
      .al_ld_i          (u_core.u_fetch_top.u_fetch_pipe.f4_ld &&
                         !u_core.u_fetch_top.flush_all),
      .al_cnt_i         (u_core.u_fetch_top.u_fetch_pipe.w_cnt),
      .al_lane_pc_i     (u_core.u_fetch_top.u_fetch_pipe.w_pc),
      .al_lane_len_i    (u_core.u_fetch_top.u_fetch_pipe.w_len),
      .al_bt_i          (u_core.u_fetch_top.u_fetch_pipe.al_bt),
      .al_bpc_i         (u_core.u_fetch_top.u_fetch_pipe.al_branch_pc),
      .al_more_i        (u_core.u_fetch_top.u_fetch_pipe.w_more),
      .al_fault_i       (u_core.u_fetch_top.u_fetch_pipe.al_fault),
      // 拼接寄存器只在 F4 装载拍更新（`f4_ld`）：对齐扫描的组合产物在 F4 被
      // 反压时会连续多拍出现，但那只表示"本组真被装载时将要保存的半条指令"。
      // 检查器必须看**寄存事件**，否则会把"更老组仍在 F4 里等 ibuf"的那几拍
      // 误判成 stitch 已经产生、随后被跳过（step 1 直通装载后必现）。
      .w_stitch_valid_i (u_core.u_fetch_top.u_fetch_pipe.w_stitch_valid &&
                         u_core.u_fetch_top.u_fetch_pipe.f4_ld),
      .w_stitch_pc_i    (u_core.u_fetch_top.u_fetch_pipe.w_stitch_pc),
      .wr_valid_i       (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_valid_o),
      .wr_ready_i       (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ready_i),
      .wr_cnt_i         (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_cnt_o),
      .wr_pc_i          (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_pc_o),
      .wr_len_i         (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_len_o),
      .wr_ptaken_i      (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ptaken_o),
      .wr_ptgt_i        (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ptarget_o),
      .wr_ftq_i         (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ftq_id_o),
      .wr_exc_i         (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_exc_valid_o),
      .loop_wr_i        (u_core.u_fetch_top.loop_wr_fire),
      .e1_valid_i       (u_core.fe_redirect_valid),
      .e1_pc_i          (u_core.fe_redirect_pc),
      .trap_valid_i     (u_core.fe_trap_redirect_valid),
      .trap_pc_i        (u_core.fe_trap_redirect_pc),
      .fence_i          (u_core.fe_fence_i_flush),
      .f3_redir_i       (u_core.fe_f3_redirect),
      .f3_redir_pc_i    (u_core.fe_f3_redirect_pc),
      .flush_i          (u_core.u_fetch_top.flush_all),
      .f3_align_i       (u_core.u_fetch_top.u_fetch_pipe.f3_align),
      .f3_sel_i         (u_core.u_fetch_top.u_fetch_pipe.f3_sel),
      .f3_need_redir_i  (u_core.u_fetch_top.u_fetch_pipe.f3_need_redir),
      .f3_lat_i         (u_core.u_fetch_top.u_fetch_pipe.f3_lat_q),
      .f3_pc_i          (u_core.u_fetch_top.u_fetch_pipe.f3_pc_q),
      .f3_sel_pc_i      (u_core.u_fetch_top.u_fetch_pipe.f3_sel_pc),
      .f3_sel_tgt_i     (u_core.u_fetch_top.u_fetch_pipe.f3_sel_tgt),
      .f3_bm_i          (u_core.u_fetch_top.u_fetch_pipe.f3_br_mask_i),
      .f3_dir_i         (u_core.u_fetch_top.u_fetch_pipe.f3_dir_i),
      .f3_slots_i       (u_core.u_fetch_top.u_fetch_pipe.f3_br_slots_i),
      .stitch_valid_i   (u_core.u_fetch_top.u_fetch_pipe.stitch_valid_q),
      .stitch_pc_i      (u_core.u_fetch_top.u_fetch_pipe.stitch_pc_q),
      .o_dump_req       (fe_chk_dump_req)
  );

  // 事件环转储 + 调试打印（I-567 拆分：判据在 u_fe_stream_check，这里只观测/打印）。
  // 只读 DUT 信号与检查器的 `fe_chk_dump_req` 脉冲，不参与任何判定。
  openpif_fe_stream_probe u_fe_stream_probe (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n),
      .i_dump_req_i     (fe_chk_dump_req),
      .f1_acc_i         (u_core.u_fetch_top.u_fetch_pipe.f1_valid_i &&
                         u_core.u_fetch_top.u_fetch_pipe.f1_ready_o),
      .f1_pc_i          (u_core.u_fetch_top.u_fetch_pipe.f1_pc_i),
      .f1_bytes_i       (u_core.u_fetch_top.u_fetch_pipe.f1_bytes_valid_i),
      .f1_bt_i          (u_core.u_fetch_top.u_fetch_pipe.f1_branch_taken_i),
      .f1_btgt_i        (u_core.u_fetch_top.u_fetch_pipe.f1_branch_target_i),
      .f1_loop_hit_i    (u_core.u_fetch_top.f1_loop_hit),
      .al_ld_i          (u_core.u_fetch_top.u_fetch_pipe.f4_ld &&
                         !u_core.u_fetch_top.flush_all),
      .al_fault_i       (u_core.u_fetch_top.u_fetch_pipe.al_fault),
      .al_cnt_i         (u_core.u_fetch_top.u_fetch_pipe.w_cnt),
      .al_lane_pc_i     (u_core.u_fetch_top.u_fetch_pipe.w_pc),
      .al_lane_len_i    (u_core.u_fetch_top.u_fetch_pipe.w_len),
      .al_bt_i          (u_core.u_fetch_top.u_fetch_pipe.al_bt),
      .al_bpc_i         (u_core.u_fetch_top.u_fetch_pipe.al_branch_pc),
      .al_more_i        (u_core.u_fetch_top.u_fetch_pipe.w_more),
      .w_stitch_valid_i (u_core.u_fetch_top.u_fetch_pipe.w_stitch_valid &&
                         u_core.u_fetch_top.u_fetch_pipe.f4_ld),
      .w_stitch_pc_i    (u_core.u_fetch_top.u_fetch_pipe.w_stitch_pc),
      .wr_valid_i       (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_valid_o),
      .wr_ready_i       (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ready_i),
      .wr_cnt_i         (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_cnt_o),
      .wr_pc_i          (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_pc_o),
      .wr_len_i         (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_len_o),
      .wr_ptaken_i      (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ptaken_o),
      .wr_ptgt_i        (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ptarget_o),
      .wr_ftq_i         (u_core.u_fetch_top.u_fetch_pipe.ibuf_wr_ftq_id_o),
      .loop_wr_i        (u_core.u_fetch_top.loop_wr_fire),
      .e1_valid_i       (u_core.fe_redirect_valid),
      .e1_pc_i          (u_core.fe_redirect_pc),
      .trap_valid_i     (u_core.fe_trap_redirect_valid),
      .trap_pc_i        (u_core.fe_trap_redirect_pc),
      .fence_i          (u_core.fe_fence_i_flush),
      .f3_redir_i       (u_core.fe_f3_redirect),
      .f3_redir_pc_i    (u_core.fe_f3_redirect_pc),
      .flush_i          (u_core.u_fetch_top.flush_all),
      .f3_align_i       (u_core.u_fetch_top.u_fetch_pipe.f3_align),
      .f3_pc_i          (u_core.u_fetch_top.u_fetch_pipe.f3_pc_q),
      .f3_sel_pc_i      (u_core.u_fetch_top.u_fetch_pipe.f3_sel_pc),
      .f3_sel_i         (u_core.u_fetch_top.u_fetch_pipe.f3_sel),
      .f3_need_redir_i  (u_core.u_fetch_top.u_fetch_pipe.f3_need_redir),
      .f3_lat_i         (u_core.u_fetch_top.u_fetch_pipe.f3_lat_q)
  );
`endif

  // =========================================================================
  // [issprobe] 发射侧利用率探针（**只读**：只采样 DUT 内部信号并累加本模块自己的
  // 计数器；不驱动任何 DUT 信号）
  //
  // 把「有发射但不满宽」拆成：
  //   ① 每拍发射条数直方图（0..8）；
  //   ② 每个 IQ 分区（ALU3 / MULDIV1 / BR1 / FP1 / MEM2）的
  //        v_cyc 有 uop 驻留 / c_cyc 有就绪候选（含 ely 同拍唤醒）/
  //        g_cyc 有候选却没选满（min(cand,RP) > sel）——**选择器/端口受限**；
  //   ③ IQ 非空但发射 <6 条的拍（any_valid ∧ issue<6）。
  // 口径：cand = |{valid_q & (rdy|ely) 三位与}|；sel = |sel_valid|；
  //       iss = |issue_valid_o & issue_ready_i|（redirect 拍 issue_ready 被 issue_top 挡住）。
  // 复现：`CORE_MARK_OUT=<dir> bash utils/run_coremark.sh --dut rtl --iters 10 \
  //          --plusarg +perfmon --plusarg +issprobe`；锚点 `grep -n "\[issprobe\]" sim.log`
  // 只读证据：同 ELF 下 +issprobe 开/关两次运行 cycles 逐位相同（报告里给）。
  // =========================================================================
  localparam int ISSP_NP = 5;
  localparam int ISSP_RP [ISSP_NP] = '{3, 1, 1, 1, 2};   // ALU / MULDIV / BR / FP / MEM

  logic [63:0] issp_hist   [0:8];
  logic [63:0] issp_lt6_q;
  logic [63:0] issp_av_lt6_q;
  logic [63:0] issp_v_cyc  [0:4];
  logic [63:0] issp_c_cyc  [0:4];
  logic [63:0] issp_g_cyc  [0:4];
  logic [63:0] issp_c_sum  [0:4];
  logic [63:0] issp_s_sum  [0:4];
  logic [63:0] issp_i_sum  [0:4];
  logic [63:0] issp_o_sum  [0:4];
  logic [63:0] issp_n_iss;
  logic        issp_any_v;
  logic [63:0] issp_n_v [0:4];
  logic [63:0] issp_n_c [0:4];
  logic [63:0] issp_n_s [0:4];
  logic [63:0] issp_n_i [0:4];

  always_comb begin
    issp_n_iss = 64'($countones(u_core.issue_valid));
    // ALU 分区（RP=3）
    issp_n_v[0] = 64'($countones(u_core.u_issue_top.u_iq.u_alu.valid_q));
    issp_n_c[0] = 64'($countones(u_core.u_issue_top.u_iq.u_alu.valid_q &
                                (u_core.u_issue_top.u_iq.u_alu.rdy0_q | u_core.u_issue_top.u_iq.u_alu.ely0) &
                                (u_core.u_issue_top.u_iq.u_alu.rdy1_q | u_core.u_issue_top.u_iq.u_alu.ely1) &
                                (u_core.u_issue_top.u_iq.u_alu.rdy2_q | u_core.u_issue_top.u_iq.u_alu.ely2)));
    issp_n_s[0] = 64'($countones(u_core.u_issue_top.u_iq.u_alu.sel_valid));
    issp_n_i[0] = 64'($countones(u_core.u_issue_top.u_iq.u_alu.issue_valid_o &
                                u_core.u_issue_top.u_iq.u_alu.issue_ready_i));
    // MULDIV（RP=1）
    issp_n_v[1] = 64'($countones(u_core.u_issue_top.u_iq.u_muldiv.valid_q));
    issp_n_c[1] = 64'($countones(u_core.u_issue_top.u_iq.u_muldiv.valid_q &
                                (u_core.u_issue_top.u_iq.u_muldiv.rdy0_q | u_core.u_issue_top.u_iq.u_muldiv.ely0) &
                                (u_core.u_issue_top.u_iq.u_muldiv.rdy1_q | u_core.u_issue_top.u_iq.u_muldiv.ely1) &
                                (u_core.u_issue_top.u_iq.u_muldiv.rdy2_q | u_core.u_issue_top.u_iq.u_muldiv.ely2)));
    issp_n_s[1] = 64'($countones(u_core.u_issue_top.u_iq.u_muldiv.sel_valid));
    issp_n_i[1] = 64'($countones(u_core.u_issue_top.u_iq.u_muldiv.issue_valid_o &
                                u_core.u_issue_top.u_iq.u_muldiv.issue_ready_i));
    // BR（RP=1）
    issp_n_v[2] = 64'($countones(u_core.u_issue_top.u_iq.u_br.valid_q));
    issp_n_c[2] = 64'($countones(u_core.u_issue_top.u_iq.u_br.valid_q &
                                (u_core.u_issue_top.u_iq.u_br.rdy0_q | u_core.u_issue_top.u_iq.u_br.ely0) &
                                (u_core.u_issue_top.u_iq.u_br.rdy1_q | u_core.u_issue_top.u_iq.u_br.ely1) &
                                (u_core.u_issue_top.u_iq.u_br.rdy2_q | u_core.u_issue_top.u_iq.u_br.ely2)));
    issp_n_s[2] = 64'($countones(u_core.u_issue_top.u_iq.u_br.sel_valid));
    issp_n_i[2] = 64'($countones(u_core.u_issue_top.u_iq.u_br.issue_valid_o &
                                u_core.u_issue_top.u_iq.u_br.issue_ready_i));
    // FP（RP=1）
    issp_n_v[3] = 64'($countones(u_core.u_issue_top.u_iq.u_fp.valid_q));
    issp_n_c[3] = 64'($countones(u_core.u_issue_top.u_iq.u_fp.valid_q &
                                (u_core.u_issue_top.u_iq.u_fp.rdy0_q | u_core.u_issue_top.u_iq.u_fp.ely0) &
                                (u_core.u_issue_top.u_iq.u_fp.rdy1_q | u_core.u_issue_top.u_iq.u_fp.ely1) &
                                (u_core.u_issue_top.u_iq.u_fp.rdy2_q | u_core.u_issue_top.u_iq.u_fp.ely2)));
    issp_n_s[3] = 64'($countones(u_core.u_issue_top.u_iq.u_fp.sel_valid));
    issp_n_i[3] = 64'($countones(u_core.u_issue_top.u_iq.u_fp.issue_valid_o &
                                u_core.u_issue_top.u_iq.u_fp.issue_ready_i));
    // MEM（RP=2）
    issp_n_v[4] = 64'($countones(u_core.u_issue_top.u_iq.u_mem.valid_q));
    issp_n_c[4] = 64'($countones(u_core.u_issue_top.u_iq.u_mem.valid_q &
                                (u_core.u_issue_top.u_iq.u_mem.rdy0_q | u_core.u_issue_top.u_iq.u_mem.ely0) &
                                (u_core.u_issue_top.u_iq.u_mem.rdy1_q | u_core.u_issue_top.u_iq.u_mem.ely1) &
                                (u_core.u_issue_top.u_iq.u_mem.rdy2_q | u_core.u_issue_top.u_iq.u_mem.ely2)));
    issp_n_s[4] = 64'($countones(u_core.u_issue_top.u_iq.u_mem.sel_valid));
    issp_n_i[4] = 64'($countones(u_core.u_issue_top.u_iq.u_mem.issue_valid_o &
                                u_core.u_issue_top.u_iq.u_mem.issue_ready_i));
    issp_any_v = (issp_n_v[0] | issp_n_v[1] | issp_n_v[2] | issp_n_v[3] | issp_n_v[4]) != 0;
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n) begin
      issp_lt6_q    <= '0;
      issp_av_lt6_q <= '0;
      for (int b = 0; b <= 8; b++) issp_hist[b] <= '0;
      for (int p = 0; p < ISSP_NP; p++) begin
        issp_v_cyc[p] <= '0; issp_c_cyc[p] <= '0; issp_g_cyc[p] <= '0;
        issp_c_sum[p] <= '0; issp_s_sum[p] <= '0; issp_i_sum[p] <= '0; issp_o_sum[p] <= '0;
      end
    end else begin
      issp_hist[issp_n_iss[3:0]] <= issp_hist[issp_n_iss[3:0]] + 64'd1;
      if (issp_n_iss != 0 && issp_n_iss < 6) issp_lt6_q    <= issp_lt6_q + 64'd1;
      if (issp_any_v && issp_n_iss < 6)      issp_av_lt6_q <= issp_av_lt6_q + 64'd1;
      for (int p = 0; p < ISSP_NP; p++) begin
        if (issp_n_v[p] != 0) issp_v_cyc[p] <= issp_v_cyc[p] + 64'd1;
        if (issp_n_c[p] != 0) issp_c_cyc[p] <= issp_c_cyc[p] + 64'd1;
        if (((issp_n_c[p] > 64'(ISSP_RP[p])) ? 64'(ISSP_RP[p]) : issp_n_c[p]) > issp_n_s[p])
          issp_g_cyc[p] <= issp_g_cyc[p] + 64'd1;
        issp_c_sum[p] <= issp_c_sum[p] + issp_n_c[p];
        issp_s_sum[p] <= issp_s_sum[p] + issp_n_s[p];
        issp_i_sum[p] <= issp_i_sum[p] + issp_n_i[p];
        issp_o_sum[p] <= issp_o_sum[p] + issp_n_v[p];
      end
    end
  end

  final begin
    if ($test$plusargs("issprobe")) begin
      $display("[issprobe] tag=final hist0..8=%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d",
               issp_hist[0], issp_hist[1], issp_hist[2], issp_hist[3], issp_hist[4],
               issp_hist[5], issp_hist[6], issp_hist[7], issp_hist[8]);
      $display("[issprobe] lt6=%0d any_valid_lt6=%0d", issp_lt6_q, issp_av_lt6_q);
      for (int p = 0; p < ISSP_NP; p++)
        $display("[issprobe] part%0d v_cyc=%0d c_cyc=%0d g_cyc=%0d occ_sum=%0d cand_sum=%0d sel_sum=%0d iss_sum=%0d",
                 p, issp_v_cyc[p], issp_c_cyc[p], issp_g_cyc[p],
                 issp_o_sum[p], issp_c_sum[p], issp_s_sum[p], issp_i_sum[p]);
    end
  end

  // =========================================================================
  // [histprobe] GHR/ih 回滚原子性探针（**只读**；C 方案 Stage-1 的前置量化）
  //   统计每次 `i_restore_valid` 时历史快照的可用性：
  //     ok      快照有效 ⇒ 原子恢复（正确）
  //     stale   快照无效 ⇒ 保持当前历史（**不精确**，旧机制）
  //     race    其中"本拍正被 D2 写入同一 br_id"（读口看不到当拍写）⇒ 竞态丢失
  //   复现：`--plusarg +histprobe`，锚点 `grep -n "\[histprobe\]" sim.log`
  // =========================================================================
  logic [63:0] hp_rest_q;        // i_restore_valid 次数
  logic [63:0] hp_ok_q;          // 快照有效
  logic [63:0] hp_stale_q;       // 快照无效（保持当前 = 不精确）
  logic [63:0] hp_race_q;        // stale 且本拍 D2 正在写同 br_id
  logic [63:0] hp_chk_q;         // D2 checkpoint 分配次数（分母参照）
  logic        hp_hit, hp_race_now;
  always_comb begin
    hp_hit      = u_core.u_bpu_top.u_hist.chk_vld_q[u_core.u_bpu_top.u_hist.i_restore_br_id];
    hp_race_now = u_core.u_bpu_top.u_hist.i_chk_valid[0] &&
                  (u_core.u_bpu_top.u_hist.i_chk_br_id[0] ==
                   u_core.u_bpu_top.u_hist.i_restore_br_id);
  end
  always_ff @(posedge clk_i) begin
    if (!rst_n) begin
      hp_rest_q <= '0; hp_ok_q <= '0; hp_stale_q <= '0; hp_race_q <= '0; hp_chk_q <= '0;
    end else begin
      if (u_core.u_bpu_top.u_hist.i_restore_valid) begin
        hp_rest_q <= hp_rest_q + 64'd1;
        if (hp_hit) hp_ok_q <= hp_ok_q + 64'd1;
        else begin
          hp_stale_q <= hp_stale_q + 64'd1;
          if (hp_race_now) hp_race_q <= hp_race_q + 64'd1;
        end
      end
      if (u_core.u_bpu_top.u_hist.i_chk_valid[0]) hp_chk_q <= hp_chk_q + 64'd1;
    end
  end
  final begin
    if ($test$plusargs("histprobe"))
      $display("[histprobe] rest=%0d ok=%0d stale=%0d race=%0d chk_alloc=%0d",
               hp_rest_q, hp_ok_q, hp_stale_q, hp_race_q, hp_chk_q);
  end

  // =========================================================================
  // [eadprobe] store 早期地址（has_ead）覆盖率 + `ord_ne` 挡拍归因（**只读**）
  //   1) 覆盖率：store 首次"全部源就绪"的那一拍，`has_ead_q==1` 的比例（按 is_amo / 基址来源分桶）
  //   2) 地址等待分布：每笔 store 从"进入 IQ 且地址未知"到"has_ead 置 1"的等待拍数直方图
  //   3) `ord_ne` 挡拍：本拍存在"更老且地址未知的 store"、且存在被它挡住的就绪 load 的拍数，
  //      并按"该 store 的总等待 ≤2 拍"细分（真正可回收）
  //   4) redirect 掩码拍（不可回收部分）
  //  复现：`--plusarg +eadprobe`，锚点 `grep -n "\[eadprobe\]" sim.log`
  // =========================================================================
  localparam int EADP_N = 96;      // MEM 分区深度
  logic [63:0] ep_v_cyc;           // store 驻留拍
  logic [63:0] ep_ready_ev;        // store 首次全就绪事件
  logic [63:0] ep_ready_ead;       // 其中 has_ead 已是 1
  logic [63:0] ep_ready_ead_amo;   // AMO 子集
  logic [63:0] ep_ready_ead_prf;   // 基址: rdq0_q 直接就绪（PRF）
  logic [63:0] ep_ready_ead_ld;    // 基址: 生产者是 in-flight load（ld0_q）
  logic [63:0] ep_ready_ead_ely;   // 基址: 本拍同拍唤醒（ely0）
  logic [63:0] ep_wait_hist [0:3]; // 地址等待直方图：<=2 / <=4 / <=8 / >8
  logic [63:0] ep_ne_cyc;          // ord_ne_v==1 的拍
  logic [63:0] ep_ne_blk_cyc;      // 且有被挡住的就绪 load（= (a) 的上界）
  logic [63:0] ep_ne_blk_short;    // 其中被挡 store 的等待 ≤2 拍（可回收）
  logic [63:0] ep_redir_cyc;       // issue_ready & redirect（掩码拍）
  logic [63:0] ep_wr_cyc;          // 有 store 在等地址（valid&store&!has_ead）
  logic [63:0] ep_wait_q [0:EADP_N-1];
  logic        ep_seen [0:EADP_N-1];
  logic [63:0] ep_ne_po_q;         // 影子：上一拍 ord_ne_po（用于等待桶）
  logic        ep_have;
  logic [63:0] ep_n_ne, ep_n_blk, ep_n_short, ep_n_wr, ep_n_redir;
  logic [63:0] ep_n_v, ep_n_ready, ep_n_ready_ead, ep_n_amo, ep_n_prf, ep_n_ld, ep_n_ely;
  logic [63:0] ep_wbin [0:3];

  always_comb begin
    ep_n_v = 0; ep_n_ready = 0; ep_n_ready_ead = 0; ep_n_amo = 0;
    ep_n_prf = 0; ep_n_ld = 0; ep_n_ely = 0;
    for (int b = 0; b < 4; b++) ep_wbin[b] = 0;
    ep_n_wr = 0;
    for (int i = 0; i < EADP_N; i++) begin
      if (u_core.u_issue_top.u_iq.u_mem.valid_q[i] && u_core.u_issue_top.u_iq.u_mem.is_store_q[i]) begin
        ep_n_v++;
        if (!u_core.u_issue_top.u_iq.u_mem.has_ead_q[i]) ep_n_wr++;
        if (!ep_seen[i] &&
            (u_core.u_issue_top.u_iq.u_mem.rdy0_q[i] || u_core.u_issue_top.u_iq.u_mem.ely0[i]) &&
            (u_core.u_issue_top.u_iq.u_mem.rdy1_q[i] || u_core.u_issue_top.u_iq.u_mem.ely1[i]) &&
            (u_core.u_issue_top.u_iq.u_mem.rdy2_q[i] || u_core.u_issue_top.u_iq.u_mem.ely2[i])) begin
          ep_n_ready++;
          if (u_core.u_issue_top.u_iq.u_mem.has_ead_q[i]) begin
            ep_n_ready_ead++;
            if (u_core.u_issue_top.u_iq.u_mem.is_amo_q[i]) ep_n_amo++;
            else if (u_core.u_issue_top.u_iq.u_mem.ld0_q[i])  ep_n_ld++;
            else if (u_core.u_issue_top.u_iq.u_mem.ely0[i])   ep_n_ely++;
            else                                              ep_n_prf++;
          end
        end
      end
      // 等待直方图：地址未知的每拍累加；置 1 的那拍归档
      if (u_core.u_issue_top.u_iq.u_mem.valid_q[i] && u_core.u_issue_top.u_iq.u_mem.is_store_q[i]) begin
        if (u_core.u_issue_top.u_iq.u_mem.has_ead_q[i] && (ep_wait_q[i] != 0)) begin
          if (ep_wait_q[i] <= 2)      ep_wbin[0]++;
          else if (ep_wait_q[i] <= 4) ep_wbin[1]++;
          else if (ep_wait_q[i] <= 8) ep_wbin[2]++;
          else                        ep_wbin[3]++;
        end
      end
    end
    // ord_ne 挡拍：存在被"更老且地址未知 store"挡住的就绪 load
    ep_n_ne    = u_core.u_issue_top.u_iq.u_mem.ord_ne_v ? 64'd1 : 64'd0;
    ep_n_blk   = 0;
    ep_n_short = 0;
    if (u_core.u_issue_top.u_iq.u_mem.ord_ne_v) begin
      automatic logic found_blk = 1'b0;
      automatic logic found_sh  = 1'b0;
      for (int i = 0; i < EADP_N; i++) begin
        automatic logic [15:0] dpo;
        dpo = u_core.u_issue_top.u_iq.u_mem.po_q[i] - u_core.u_issue_top.u_iq.u_mem.ord_ne_po;
        if (!found_blk &&
            u_core.u_issue_top.u_iq.u_mem.valid_q[i] &&
            !u_core.u_issue_top.u_iq.u_mem.is_store_q[i] &&
            (u_core.u_issue_top.u_iq.u_mem.rdy0_q[i] || u_core.u_issue_top.u_iq.u_mem.ely0[i]) &&
            (u_core.u_issue_top.u_iq.u_mem.rdy1_q[i] || u_core.u_issue_top.u_iq.u_mem.ely1[i]) &&
            (u_core.u_issue_top.u_iq.u_mem.rdy2_q[i] || u_core.u_issue_top.u_iq.u_mem.ely2[i]) &&
            (dpo < 16'h8000)) begin
          found_blk = 1'b1;
        end
        if (!found_sh && ep_wait_q[i] <= 2 && (dpo == 16'h0) &&
            u_core.u_issue_top.u_iq.u_mem.valid_q[i] &&
            u_core.u_issue_top.u_iq.u_mem.is_store_q[i] &&
            !u_core.u_issue_top.u_iq.u_mem.has_ead_q[i]) begin
          found_sh = 1'b1;
        end
      end
      ep_n_blk   = found_blk ? 64'd1 : 64'd0;
      ep_n_short = found_sh  ? 64'd1 : 64'd0;
    end
    ep_n_redir = (u_core.u_issue_top.issue_ready_i == '0) &&
                 (u_core.exec_redirect_valid) ? 64'd1 : 64'd0;
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n) begin
      ep_v_cyc <= '0; ep_ready_ev <= '0; ep_ready_ead <= '0; ep_ready_ead_amo <= '0;
      ep_ready_ead_prf <= '0; ep_ready_ead_ld <= '0; ep_ready_ead_ely <= '0;
      ep_ne_cyc <= '0; ep_ne_blk_cyc <= '0; ep_ne_blk_short <= '0;
      ep_redir_cyc <= '0; ep_wr_cyc <= '0;
      for (int b = 0; b < 4; b++) ep_wait_hist[b] <= '0;
      for (int i = 0; i < EADP_N; i++) begin ep_wait_q[i] <= '0; ep_seen[i] <= 1'b0; end
    end else begin
      ep_v_cyc         <= ep_v_cyc + ep_n_v;
      ep_ready_ev      <= ep_ready_ev + ep_n_ready;
      ep_ready_ead     <= ep_ready_ead + ep_n_ready_ead;
      ep_ready_ead_amo <= ep_ready_ead_amo + ep_n_amo;
      ep_ready_ead_prf <= ep_ready_ead_prf + ep_n_prf;
      ep_ready_ead_ld  <= ep_ready_ead_ld + ep_n_ld;
      ep_ready_ead_ely <= ep_ready_ead_ely + ep_n_ely;
      ep_ne_cyc        <= ep_ne_cyc + ep_n_ne;
      ep_ne_blk_cyc    <= ep_ne_blk_cyc + ep_n_blk;
      ep_ne_blk_short  <= ep_ne_blk_short + ep_n_short;
      ep_redir_cyc     <= ep_redir_cyc + ep_n_redir;
      ep_wr_cyc        <= ep_wr_cyc + ep_n_wr;
      for (int b = 0; b < 4; b++) ep_wait_hist[b] <= ep_wait_hist[b] + ep_wbin[b];
      for (int i = 0; i < EADP_N; i++) begin
        if (!u_core.u_issue_top.u_iq.u_mem.valid_q[i]) begin
          ep_seen[i]   <= 1'b0;
          ep_wait_q[i] <= '0;
        end else begin
          if (!u_core.u_issue_top.u_iq.u_mem.is_store_q[i]) ep_seen[i] <= 1'b0;
          if (u_core.u_issue_top.u_iq.u_mem.is_store_q[i] &&
              !u_core.u_issue_top.u_iq.u_mem.has_ead_q[i])
            ep_wait_q[i] <= ep_wait_q[i] + 64'd1;
        end
      end
    end
  end

  final begin
    if ($test$plusargs("eadprobe")) begin
      $display("[eadprobe] st_res_cyc=%0d ready_ev=%0d ready_ead=%0d amo=%0d prf=%0d ld=%0d ely=%0d",
               ep_v_cyc, ep_ready_ev, ep_ready_ead, ep_ready_ead_amo,
               ep_ready_ead_prf, ep_ready_ead_ld, ep_ready_ead_ely);
      $display("[eadprobe] wait_hist le2=%0d le4=%0d le8=%0d gt8=%0d",
               ep_wait_hist[0], ep_wait_hist[1], ep_wait_hist[2], ep_wait_hist[3]);
      $display("[eadprobe] ne_cyc=%0d ne_blk_cyc=%0d ne_blk_short=%0d redir_cyc=%0d wr_cyc=%0d",
               ep_ne_cyc, ep_ne_blk_cyc, ep_ne_blk_short, ep_redir_cyc, ep_wr_cyc);
    end
  end

endmodule
