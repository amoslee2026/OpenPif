// tb_l1d_cmo.sv — openpif_l1d 的 XTheadCmo 整表维护定向 TB
//
// 覆盖（spec/isa.md §2.10：dcache.call / ciall / iall）：
//   T1 iall  ：整表置 INVALID 后，先前命中的行必须 miss（不写回、旧数据丢弃）
//   T2 call  ：脏行被 clean（TB 的 memory model 上可见 4 拍写回 + 数据正确），
//              且行保持有效（call 之后同地址 load 仍命中）
//   T3 ciall ：clean 段与 invalidate 段**严格串行** —— 首个扫表写之前，
//              被 clean 的行已完成全部 4 拍写回；最终全表无效（读回 miss）
//   T4 互锁  ：cm_o req 保持期间 load/store 一律不被授予（ready=0），
//              req 撤销/序列完成后恢复正常授予
//
// 内存模型：mem[line]（64 B/行）由本 TB 持有。L2 读 fill 从 mem 取数据；
//   L1D 的 posted 写回（l2_wr_valid）按 16 B 写到 mem 对应位置，并逐行计数
//   ├─ 这样 call/ciall 的写回在 TB 侧是**可观测的写**（不只数拍数）。
//
// 判据：所有 check 为真 + 最后一行 "PASS n, FAIL 0"。
`timescale 1ns/1ps

module tb_l1d_cmo;
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 端口 -----------------------------------------------------------
  logic [1:0]        ld_req_valid = '0;
  logic [1:0]        ld_req_ready;
  logic [1:0][PA_W-1:0] ld_req_pa = '0;
  logic [1:0][3:0]   ld_req_off = '0;
  logic [1:0][3:0]   ld_req_nbytes = '0;
  logic [1:0]        ld_rsp_valid, ld_rsp_hit, ld_rsp_miss, ld_rsp_full;
  logic [1:0][3:0]   ld_rsp_off, ld_rsp_nbytes;
  logic [1:0][255:0] ld_rsp_win;

  logic        st_valid = 1'b0;
  logic        st_ready;
  logic [PA_W-1:0] st_pa = '0;
  logic [127:0] st_data = '0;
  logic [15:0]  st_be = '0;
  logic         st_done, st_miss;

  logic         l2_req_valid;
  logic         l2_req_ready = 1'b1;
  logic [2:0]   l2_req_type;
  logic [PA_W-1:0] l2_req_pa;
  logic [3:0]   l2_req_id;
  logic         l2_rsp_valid = 1'b0;
  logic [3:0]   l2_rsp_id = '0;
  logic [511:0] l2_rsp_data = '0;
  logic [1:0]   l2_rsp_err = '0;
  logic         l2_wr_valid, l2_wr_ready = 1'b1;
  logic [PA_W-1:0] l2_wr_pa;
  logic [127:0] l2_wr_data;
  logic         fill_done_valid, mshr_full, evt_miss, l2_rsp_err_o, parity_err;
  logic [3:0]   fill_done_id;
  logic         probe_req_valid = 1'b0;
  logic [PA_W-1:0] probe_req_pa = '0;
  logic         probe_req_ready, probe_hit, probe_miss, probe_err;
  logic [63:0]  probe_data;
  logic         clean_req = 1'b0, clean_done, dirty_any;
  // XTheadCmo
  logic         cmo_req = 1'b0, cmo_done;
  logic [1:0]   cmo_kind = 2'b00;
  // XTheadCmo 按行（I-595）
  logic         line_req = 1'b0, line_done;
  logic [1:0]   line_op = 2'b00;
  logic         line_sw = 1'b0;
  logic [PA_W-1:0] line_pa = '0;

  openpif_l1d dut (
      .clk_i              (clk),
      .rst_n_i            (rst_n),
      .ld_req_valid_i     (ld_req_valid),
      .ld_req_ready_o     (ld_req_ready),
      .ld_req_pa_i        (ld_req_pa),
      .ld_req_off_i       (ld_req_off),
      .ld_req_nbytes_i    (ld_req_nbytes),
      .ld_rsp_valid_o     (ld_rsp_valid),
      .ld_rsp_hit_o       (ld_rsp_hit),
      .ld_rsp_miss_o      (ld_rsp_miss),
      .ld_rsp_mshr_full_o (ld_rsp_full),
      .ld_rsp_off_o       (ld_rsp_off),
      .ld_rsp_nbytes_o    (ld_rsp_nbytes),
      .ld_rsp_win_o       (ld_rsp_win),
      .st_valid_i         (st_valid),
      .st_ready_o         (st_ready),
      .st_pa_i            (st_pa),
      .st_data_i          (st_data),
      .st_be_i            (st_be),
      .st_done_o          (st_done),
      .st_miss_o          (st_miss),
      .l2_req_valid_o     (l2_req_valid),
      .l2_req_ready_i     (l2_req_ready),
      .l2_req_type_o      (l2_req_type),
      .l2_req_pa_o        (l2_req_pa),
      .l2_req_id_o        (l2_req_id),
      .l2_rsp_valid_i     (l2_rsp_valid),
      .l2_rsp_id_i        (l2_rsp_id),
      .l2_rsp_data_i      (l2_rsp_data),
      .l2_rsp_err_i       (l2_rsp_err),
      .l2_wr_valid_o      (l2_wr_valid),
      .l2_wr_ready_i      (l2_wr_ready),
      .l2_wr_pa_o         (l2_wr_pa),
      .l2_wr_data_o       (l2_wr_data),
      .probe_req_valid_i  (probe_req_valid),
      .probe_req_ready_o  (probe_req_ready),
      .probe_req_pa_i     (probe_req_pa),
      .probe_hit_o        (probe_hit),
      .probe_miss_o       (probe_miss),
      .probe_data_o       (probe_data),
      .probe_err_o        (probe_err),
      .clean_all_req_i    (clean_req),
      .clean_all_done_o   (clean_done),
      .dirty_any_o        (dirty_any),
      .cmo_req_i          (cmo_req),
      .cmo_kind_i         (cmo_kind),
      .cmo_done_o         (cmo_done),
      .line_cmo_req_i     (line_req),
      .line_cmo_op_i      (line_op),
      .line_cmo_sw_i      (line_sw),
      .line_cmo_pa_i      (line_pa),
      .line_cmo_done_o    (line_done),
      .fill_done_valid_o  (fill_done_valid),
      .fill_done_id_o     (fill_done_id),
      .mshr_full_o        (mshr_full),
      .evt_miss_o         (evt_miss),
      .l2_rsp_err_o       (l2_rsp_err_o),
      .parity_err_o       (parity_err),
      // Phase-2 一致性端口：本 TB 不启用（COH_EN 缺省 0）
      .coh_own_req_o      (),
      .coh_own_addr_o     (),
      .coh_own_gnt_i      (1'b0),
      .snp_valid_i        (1'b0),
      .snp_ready_o        (),
      .snp_addr_i         ('0),
      .snp_op_i           ('0),
      .snp_done_o         (),
      .snp_hit_o          (),
      // DVM（sfence.vma 广播）：本 TB 不启用（COH_EN 缺省 0）
      .dvm_valid_i        (1'b0),
      .dvm_ready_o        (),
      .dvm_op_i           (2'd0),
      .dvm_asid_i         (16'd0),
      .dvm_va_i           ('0),
      .dvm_done_o         ()
  );

  // ---- 内存模型 -----------------------------------------------------------
  localparam int MEM_LINES = 4096;      // 256 KiB @ 0x8000_0000
  localparam int RSP_DLY   = 3;

  logic [511:0] mem [0:MEM_LINES-1];
  int           wb_cnt [0:MEM_LINES-1];  // 每行累计的 16 B 写回 beat 数

  function automatic logic [7:0] mbyte(input logic [PA_W-1:0] pa);
    mbyte = 8'(pa[7:0]) ^ 8'hA5;
  endfunction

  function automatic int line_idx(input logic [PA_W-1:0] pa);
    line_idx = int'(pa[17:6]);
  endfunction

  initial begin
    for (int i = 0; i < MEM_LINES; i++) begin
      mem[i]    = '0;
      wb_cnt[i] = 0;
      for (int j = 0; j < 64; j++) begin
        mem[i][j*8 +: 8] = mbyte(PA_W'(64'h8000_0000) + PA_W'(i*64 + j));
      end
    end
  end

  // L2 读 fill：受理时锁存该行，延迟 RSP_DLY 拍后回 512 bit
  logic        rsp_pend_q;
  logic [2:0]  rsp_cnt_q;
  logic [511:0] rsp_data_q;
  logic [3:0]   rsp_id_q;
  int          l2_req_cnt = 0;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rsp_pend_q  <= 1'b0;
      rsp_cnt_q   <= '0;
      rsp_data_q  <= '0;
      rsp_id_q    <= '0;
      l2_rsp_valid <= 1'b0;
    end else begin
      l2_rsp_valid <= 1'b0;
      if (l2_req_valid && l2_req_ready && !rsp_pend_q) begin
        rsp_pend_q <= 1'b1;
        rsp_cnt_q  <= 3'(RSP_DLY);
        rsp_data_q <= mem[line_idx(l2_req_pa)];
        rsp_id_q   <= l2_req_id;
        l2_req_cnt <= l2_req_cnt + 1;
      end else if (rsp_pend_q) begin
        if (rsp_cnt_q == 3'd0) begin
          rsp_pend_q   <= 1'b0;
          l2_rsp_valid <= 1'b1;
          l2_rsp_id    <= rsp_id_q;
          l2_rsp_data  <= rsp_data_q;
        end else begin
          rsp_cnt_q <= rsp_cnt_q - 3'd1;
        end
      end
    end
  end

  // 写回（posted 写）：按 16 B 写进 mem，并逐行计数（call/ciall 的可观测证据）
  int wb_total = 0;
  always_ff @(posedge clk) begin
    if (rst_n && l2_wr_valid && l2_wr_ready) begin
      for (int b = 0; b < 16; b++) begin
        mem[line_idx(l2_wr_pa)][(int'(l2_wr_pa[5:0]) + b)*8 +: 8] <= l2_wr_data[b*8 +: 8];
      end
      wb_cnt[line_idx(l2_wr_pa)] <= wb_cnt[line_idx(l2_wr_pa)] + 1;
      wb_total <= wb_total + 1;
    end
  end

  // ---- 维护序列观测（negedge 采样，避开时钟沿竞争）------------------------
  int  inval_cnt = 0;
  bit  inval_seen = 1'b0;
  bit  clean_seen = 1'b0;
  int  inval_first_wb_beats = -1;

  localparam int LC_IDX = 2;   // 场景 3 使用 line 2（0x8000_0080）

  always @(negedge clk) begin
    if (rst_n) begin
      if (dut.u_l1d_inval_all.st_q == 3'd2) clean_seen = 1'b1;  // ICM_CLEAN
      if (dut.u_l1d_inval_all.inval_en_o) begin
        if (!inval_seen) begin
          inval_seen             = 1'b1;
          inval_first_wb_beats   = wb_cnt[LC_IDX];
        end
        inval_cnt = inval_cnt + 1;
      end
    end
  end

  task automatic clr_mon();
    inval_cnt             = 0;
    inval_seen            = 1'b0;
    clean_seen            = 1'b0;
    inval_first_wb_beats  = -1;
  endtask

  // ---- 访问任务 -----------------------------------------------------------
  task automatic do_load(input logic [PA_W-1:0] pa, input logic [3:0] off,
                         input logic [3:0] nbytes,
                         output logic hit, output logic miss, output logic full,
                         output logic [255:0] win);
    int guard;
    @(negedge clk);
    ld_req_valid[0] = 1'b1;
    ld_req_pa[0]    = pa;
    ld_req_off[0]   = off;
    ld_req_nbytes[0]= nbytes;
    #0.1;
    guard = 0;
    while (!ld_req_ready[0] && guard < 60) begin
      @(negedge clk); #0.1; guard++;
    end
    check(ld_req_ready[0], "load 请求被授予（ld_req_ready）");
    @(posedge clk);
    #0.1;
    ld_req_valid[0] = 1'b0;
    guard = 0;
    @(negedge clk);
    while (!ld_rsp_valid[0] && guard < 40) begin
      guard++; @(negedge clk);
    end
    hit  = ld_rsp_hit[0];
    miss = ld_rsp_miss[0];
    full = ld_rsp_full[0];
    win  = ld_rsp_win[0];
    @(negedge clk);
  endtask

  task automatic do_store(input logic [PA_W-1:0] pa, input logic [127:0] data,
                          input logic [15:0] be, output logic done, output logic miss);
    int guard;
    @(negedge clk);
    st_valid = 1'b1;
    st_pa    = pa;
    st_data  = data;
    st_be    = be;
    #0.1;
    guard = 0;
    while (!st_ready && guard < 40) begin
      @(negedge clk); #0.1; guard++;
    end
    check(st_ready, "store 请求被授予（st_ready）");
    @(posedge clk);
    #0.1;
    st_valid = 1'b0;
    done = 1'b0;
    miss = 1'b0;
    guard = 0;
    @(negedge clk);
    while (!st_done && !st_miss && guard < 40) begin
      guard++; @(negedge clk);
    end
    done = st_done;
    miss = st_miss;
    @(negedge clk);
  endtask

  // 等 L1D 完全静止（fill 完成、无 MSHR/写回/流水）
  task automatic wait_quiet(input int maxc);
    int c;
    c = 0;
    while (!dut.array_quiet && c < maxc) begin
      @(negedge clk);
      c++;
    end
  endtask

  // 发起一次 CMO 并保持 req 到 done（电平协议）
  task automatic do_cmo(input logic [1:0] kind, output int cyc);
    int guard;
    @(negedge clk);
    cmo_req  = 1'b1;
    cmo_kind = kind;
    #0.1;
    guard = 0;
    cyc = 0;
    while (!cmo_done && guard < 4000) begin
      @(negedge clk); #0.1; guard++; cyc++;
    end
    check(cmo_done, $sformatf("cmo kind=%0d 在期限内完成（cyc=%0d）", kind, cyc));
    if (!cmo_done) begin
      $display("DBG cmo timeout: st_q=%0d req=%0b kind_q=%0b quiet=%0b wr_free=%0b cln_done=%0b",
               dut.u_l1d_inval_all.st_q, dut.cmo_req_i, dut.u_l1d_inval_all.kind_q,
               dut.array_quiet,
               !dut.fill_busy_q && !dut.st_pend_q && !dut.scrub_vld_q && !dut.poison_vld_q,
               dut.cln_all_done);
      $display("DBG l1d: ms_vld=%0b ms_sent=%0b fill=%0b wb_busy=%0b cln_st=%0d st_pend=%0b scrub=%0b poison=%0b cmp=%0b%0b cmp_st=%0b cmp_ptw=%0b m1=%0b%0b ptw_vld=%0b pb=%0d",
               dut.ms_any, dut.ms_occ_full, dut.fill_busy_q, dut.wb_busy, dut.cln_state_q,
               dut.st_pend_q, dut.scrub_vld_q, dut.poison_vld_q,
               dut.cmp_vld_q[0], dut.cmp_vld_q[1], dut.cmp_st_q, dut.cmp_ptw_q,
               dut.m1_vld_q[0], dut.m1_vld_q[1], dut.ptw_dat_vld_q, dut.pb_st_q);
    end
    @(negedge clk);
    cmo_req  = 1'b0;
    cmo_kind = 2'b00;
    #0.1;
    repeat (2) @(negedge clk);
  endtask

  // 发起一次按行 CMO 并保持 req 到 done（电平协议；I-595）
  task automatic do_line_cmo(input logic [1:0] op, input logic [PA_W-1:0] pa,
                             output int cyc);
    int guard;
    @(negedge clk);
    line_req = 1'b1;
    line_op  = op;
    line_pa  = pa;
    #0.1;
    guard = 0;
    cyc = 0;
    while (!line_done && guard < 4000) begin
      @(negedge clk); #0.1; guard++; cyc++;
    end
    check(line_done, $sformatf("line cmo op=%0d pa=%h 在期限内完成（cyc=%0d）", op, pa, cyc));
    @(negedge clk);
    line_req = 1'b0;
    line_op  = 2'b00;
    #0.1;
    repeat (2) @(negedge clk);
  endtask

  // 发起一次按 set/way 的 CMO（dcache.csw/cisw/isw）：rs1 = {way=bit31, set=[13:6]}
  task automatic do_sw_cmo(input logic [1:0] op, input logic [7:0] set_i,
                           input logic way, output int cyc);
    int guard;
    @(negedge clk);
    line_req = 1'b1;
    line_sw  = 1'b1;
    line_op  = op;
    line_pa  = '0;
    line_pa[13:6] = set_i;
    line_pa[31]   = way;
    #0.1;
    guard = 0;
    cyc = 0;
    while (!line_done && guard < 4000) begin
      @(negedge clk); #0.1; guard++; cyc++;
    end
    check(line_done, $sformatf("sw cmo op=%0d set=%0d way=%0d 在期限内完成（cyc=%0d）",
                               op, set_i, way, cyc));
    @(negedge clk);
    line_req = 1'b0;
    line_sw  = 1'b0;
    line_op  = 2'b00;
    line_pa  = '0;
    #0.1;
    repeat (2) @(negedge clk);
  endtask

  // ---- 主流程 -------------------------------------------------------------
  logic        hit, miss, full, st_done_r, st_miss_r;
  logic [255:0] win;
  logic [63:0] got;
  int          cyc;
  int          wb_before;
  logic [127:0] st_data_v;

  localparam logic [PA_W-1:0] LA = PA_W'(64'h8000_0000);   // line 0（set 0）
  localparam logic [PA_W-1:0] LB = PA_W'(64'h8000_0040);   // line 1（set 1）
  localparam logic [PA_W-1:0] LC = PA_W'(64'h8000_0080);   // line 2（set 2）
  localparam logic [PA_W-1:0] LD = PA_W'(64'h8000_00C0);   // line 3（set 3）
  // P 段（I-595）：全新 set；PA1B 与 PA1 同 set（64）、bit13 ⇒ 不同 tag/way
  localparam logic [PA_W-1:0] PA1  = PA_W'(64'h8000_1000);
  localparam logic [PA_W-1:0] PA1B = PA_W'(64'h8000_3000);
  localparam logic [PA_W-1:0] PA2  = PA_W'(64'h8000_1040);
  localparam logic [PA_W-1:0] PA3  = PA_W'(64'h8000_1080);
  localparam logic [PA_W-1:0] PA4  = PA_W'(64'h8000_10C0);
  // S 段（G1，set/way）：4 个全新 set（80..83）
  localparam logic [PA_W-1:0] PA5  = PA_W'(64'h8000_1400);
  localparam logic [PA_W-1:0] PA6  = PA_W'(64'h8000_1440);
  localparam logic [PA_W-1:0] PA7  = PA_W'(64'h8000_1480);

  initial begin
    rst_n = 1'b0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // =====================================================================
    // T1：iall —— 命中过的行在整表无效化后必须 miss（不写回、旧副本被丢弃）
    // =====================================================================
    $display("---- T1 iall: 整表 invalidate 后旧数据必须 miss ----");
    do_load(LA, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "T1 首次访问 LA miss（行未缓存）");
    wait_quiet(200);
    do_load(LA, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss, "T1 第二次访问 LA 命中（行已缓存）");

    wb_before = wb_cnt[line_idx(LA)];
    clr_mon();
    do_cmo(2'b11, cyc);
    check(inval_cnt == L1D_SETS, $sformatf("T1 iall 扫表写次数 = %0d（期望 %0d）", inval_cnt, L1D_SETS));
    check(clean_seen == 1'b0, "T1 iall 不含 clean 段");
    check(wb_cnt[line_idx(LA)] == wb_before, "T1 iall 不产生写回");

    do_load(LA, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "T1 iall 之后 LA 读回必须 miss（旧副本已失效）");
    wait_quiet(200);

    // ---- T1b：iall 不写回 —— 脏行被直接丢弃，读回的是 memory model 的旧值 ----
    //   这正是 spec/isa.md §2.10 的 iall 语义（部署上要求调用方先 clean；见报告
    //   “未覆盖项”：m3_cmo §9 的 store→iall→ld 模式依赖旧核的每 store 写回）。
    do_store(LA, 128'hAAAA_5555_1234_5678_9ABC_DEF0_0FED_CBA9, 16'hFFFF,
             st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "T1b store 命中 LA 并置 dirty");
    wb_before = wb_cnt[line_idx(LA)];
    do_cmo(2'b11, cyc);
    check(wb_cnt[line_idx(LA)] == wb_before, "T1b iall 对脏行不写回");
    do_load(LA, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "T1b iall 之后 LA 读回 miss");
    check(win[7:0] == mbyte(LA), "T1b 读回的是 memory model 的旧值（脏数据已丢弃）");
    wait_quiet(200);

    // =====================================================================
    // T2：call —— 脏行写回下一级（memory model 可见写），行保持有效
    // =====================================================================
    $display("---- T2 call: 脏行写回且行保持有效 ----");
    do_load(LB, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "T2 首次访问 LB miss");
    wait_quiet(200);
    do_load(LB, 4'd0, 4'd8, hit, miss, full, win);
    check(hit, "T2 缓存后访问 LB 命中");

    st_data_v = 128'h1122_3344_5566_7788_99AA_BBCC_DDEE_F00F;
    do_store(LB, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "T2 store 命中并写入 L1D（dirty）");

    wb_before = wb_cnt[line_idx(LB)];
    clr_mon();
    do_cmo(2'b01, cyc);
    check(wb_cnt[line_idx(LB)] - wb_before == 4,
          $sformatf("T2 call 写回 4 拍（实得 %0d）", wb_cnt[line_idx(LB)] - wb_before));
    check(mem[line_idx(LB)][0 +: 128] == st_data_v,
          "T2 call 之后 memory model 里已是 store 的新数据");
    check(inval_cnt == 0, "T2 call 不做整表 invalidate");

    do_load(LB, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss, "T2 call 之后 LB 仍命中（clean 保留行有效）");
    check(win[63:0] == st_data_v[63:0], "T2 call 之后读回仍是新数据");
    wait_quiet(200);

    // =====================================================================
    // T3：ciall —— clean 段完成后才扫表（两段严格串行）
    // =====================================================================
    $display("---- T3 ciall: clean → invalidate 两段串行 ----");
    do_load(LC, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "T3 首次访问 LC miss");
    wait_quiet(200);
    do_load(LC, 4'd0, 4'd8, hit, miss, full, win);
    check(hit, "T3 缓存后访问 LC 命中");

    st_data_v = 128'hDEAD_BEEF_0123_4567_89AB_CDEF_0000_1111;
    do_store(LC, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "T3 store 命中并写入 L1D（dirty）");

    wb_before = wb_cnt[line_idx(LC)];
    clr_mon();
    do_cmo(2'b10, cyc);
    check(clean_seen, "T3 ciall 出现 clean 段");
    check(inval_first_wb_beats >= 0 &&
          inval_first_wb_beats - wb_before == 4,
          $sformatf("T3 首个扫表写之前 LC 已完成 4 拍写回（实得 %0d）",
                    inval_first_wb_beats - wb_before));
    check(inval_cnt == L1D_SETS, $sformatf("T3 ciall 扫表写次数 = %0d", inval_cnt));
    check(mem[line_idx(LC)][0 +: 128] == st_data_v,
          "T3 ciall 的 clean 段把新数据写回 memory model");

    do_load(LC, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "T3 ciall 之后 LC 读回必须 miss（已整体失效）");
    wait_quiet(200);

    // =====================================================================
    // T4：互锁 —— CMO 期间 load/store 不被授予；结束后恢复
    // =====================================================================
    $display("---- T4 interlock: CMO 期间 load/store 阻塞，结束后恢复 ----");
    do_load(LD, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "T4 首次访问 LD miss");
    wait_quiet(200);
    do_load(LD, 4'd0, 4'd8, hit, miss, full, win);
    check(hit, "T4 缓存后访问 LD 命中");

    clr_mon();
    @(negedge clk);
    cmo_req  = 1'b1;
    cmo_kind = 2'b11;
    #0.1;
    // CMO 进行中持续摆出 load + store 请求：ready 必须恒 0（不得被受理）
    for (int i = 0; i < 16; i++) begin
      @(negedge clk);
      ld_req_valid[0] = 1'b1;
      ld_req_pa[0]    = LD;
      ld_req_off[0]   = 4'd0;
      ld_req_nbytes[0]= 4'd8;
      st_valid        = 1'b1;
      st_pa           = LD;
      st_data         = 128'hFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF;
      st_be           = 16'hFFFF;
      #0.1;
      check(ld_req_ready[0] == 1'b0 && st_ready == 1'b0 && !ld_rsp_valid[0] && !st_done,
            $sformatf("T4 CMO 第 %0d 拍 load/store 均被阻塞", i));
    end
    ld_req_valid[0] = 1'b0;
    st_valid        = 1'b0;
    // 等序列完成（期间不再摆请求）
    cyc = 0;
    while (!cmo_done && cyc < 4000) begin
      @(negedge clk); cyc++;
    end
    check(cmo_done, $sformatf("T4 CMO 在期限内完成（cyc=%0d）", cyc));
    check(inval_cnt == L1D_SETS, $sformatf("T4 iall 扫表写次数 = %0d", inval_cnt));
    @(negedge clk);
    cmo_req  = 1'b0;
    cmo_kind = 2'b00;
    #0.1;
    repeat (2) @(negedge clk);

    // 结束后恢复：先 load（全表已失效 ⇒ miss 并回填），再 store（命中并写入）
    do_load(LD, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "T4 CMO 结束后 load 正常执行且全表已失效（miss）");
    wait_quiet(400);
    do_store(LD, 128'h0123_4567_89AB_CDEF_0123_4567_89AB_CDEF, 16'hFFFF,
             st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "T4 CMO 结束后 store 重新被受理并写入");

    // =====================================================================
    // P：I-595 按行 dcache CMO（引擎级判据；地址组取全新 set 64/65/66/67）
    //    PA1=0x8000_1000（set64）、PA1B=0x8000_3000（同 set64、bit13 ⇒ 另一 tag）
    //    PA2=0x8000_1040（set65）、PA3=0x8000_1080（set66）、PA4=0x8000_10C0（set67）
    // =====================================================================
    $display("---- P ipa: 单行失效（脏数据丢弃），同 set 邻行保持 hit ----");
    do_load(PA1, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "P1 首次访问 PA1 miss");
    wait_quiet(200);
    do_load(PA1B, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "P1 首次访问 PA1B（同 set 邻行）miss");
    wait_quiet(200);
    do_load(PA1, 4'd0, 4'd8, hit, miss, full, win);
    check(hit, "P1 PA1 已缓存命中");
    do_store(PA1, 128'hFEED_FEED_0BAD_B00D_1234_5678_9ABC_DEF0, 16'hFFFF,
             st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "P1 store PA1 置 dirty");
    wb_before = wb_cnt[line_idx(PA1)];
    do_line_cmo(2'b01, PA1, cyc);          // ipa：单行 invalidate，不写回
    check(wb_cnt[line_idx(PA1)] == wb_before, "P1 ipa 对脏行不写回");
    // 只清命中行：同 set 邻行（失效后立刻验证，未被 refill 打扰）
    do_load(PA1B, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss, "P1 同 set 邻行 PA1B 仍命中（只清命中行）");
    // 目标行失效：重取 miss；refill 来自 memory（脏数据已丢弃 ⇒ 二次访问 =
    //   memory 旧值，确定性判据；miss 响应的 win 是陈旧窗口读，不可作判据）
    do_load(PA1, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "P1 ipa 之后 PA1 读回 miss（单行已失效）");
    wait_quiet(400);
    do_load(PA1, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss && win[7:0] == mbyte(PA1),
          "P1 ipa 脏数据被丢弃：refill 后读回 memory 旧值");
    wait_quiet(200);

    $display("---- P cpa: 单行 clean（脏行写回、行保留）----");
    do_load(PA2, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "P2 首次访问 PA2 miss");
    wait_quiet(200);
    st_data_v = 128'hC0FE_0001_C0FE_0002_C0FE_0003_C0FE_0004;
    do_store(PA2, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "P2 store PA2 置 dirty");
    wb_before = wb_cnt[line_idx(PA2)];
    do_line_cmo(2'b00, PA2, cyc);          // cpa：单行 clean，行保留
    check(wb_cnt[line_idx(PA2)] - wb_before == 4,
          $sformatf("P2 cpa 写回 4 拍（实得 %0d）", wb_cnt[line_idx(PA2)] - wb_before));
    check(mem[line_idx(PA2)][0 +: 128] == st_data_v,
          "P2 cpa 之后 memory model 已是新数据");
    do_load(PA2, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss, "P2 cpa 之后 PA2 仍命中（行保留）");
    check(win[63:0] == st_data_v[63:0], "P2 cpa 之后读回仍是新数据");
    wait_quiet(200);

    $display("---- P cipa: 先写回后失效（两段顺序）----");
    do_load(PA3, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "P3 首次访问 PA3 miss");
    wait_quiet(200);
    st_data_v = 128'hC1FA_0001_C1FA_0002_C1FA_0003_C1FA_0004;
    do_store(PA3, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "P3 store PA3 置 dirty");
    wb_before = wb_cnt[line_idx(PA3)];
    do_line_cmo(2'b10, PA3, cyc);          // cipa：先写回后失效
    check(wb_cnt[line_idx(PA3)] - wb_before == 4,
          $sformatf("P3 cipa 写回 4 拍（实得 %0d）", wb_cnt[line_idx(PA3)] - wb_before));
    check(mem[line_idx(PA3)][0 +: 128] == st_data_v,
          "P3 cipa 先把新数据写回 memory（顺序判据：先写回后失效）");
    do_load(PA3, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "P3 cipa 之后 PA3 读回 miss");
    check(win[63:0] == st_data_v[63:0], "P3 cipa 重取拿到写回后的新数据（非旧值）");
    wait_quiet(200);

    $display("---- P cpal1: 单行 clean（行保留，不失效）----");
    do_load(PA4, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "P4 首次访问 PA4 miss");
    wait_quiet(200);
    st_data_v = 128'hA17E_0001_A17E_0002_A17E_0003_A17E_0004;
    do_store(PA4, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "P4 store PA4 置 dirty");
    wb_before = wb_cnt[line_idx(PA4)];
    do_line_cmo(2'b00, PA4, cyc);          // cpal1：引擎级与 cpa 同为单行 clean
    check(wb_cnt[line_idx(PA4)] - wb_before == 4,
          $sformatf("P4 cpal1 写回 4 拍（实得 %0d）", wb_cnt[line_idx(PA4)] - wb_before));
    do_load(PA4, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss, "P4 cpal1 之后 PA4 仍命中");
    check(win[63:0] == st_data_v[63:0], "P4 cpal1 之后读回仍是新数据");
    wait_quiet(200);

    // =====================================================================
    // S 段（G1）：按 set/way 的 csw / isw / cisw（rs1 = {way,set}）
    //   行在哪个 way 由回填策略决定 ⇒ 同一 set 的 way0/way1 各发一次，
    //   未占用 way 是 INVALID（立即 done），被占用 way 做 clean/invalidate。
    // =====================================================================
    $display("---- S csw: 单 set/way clean（写回、行保留）----");
    do_load(PA5, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "S1 首次访问 PA5 miss");
    wait_quiet(200);
    st_data_v = 128'hC5A0_0001_C5A0_0002_C5A0_0003_C5A0_0004;
    do_store(PA5, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "S1 store PA5 置 dirty");
    wb_before = wb_cnt[line_idx(PA5)];
    do_sw_cmo(2'b00, 8'(PA5[13:6]), 1'b0, cyc);   // csw set/way0
    do_sw_cmo(2'b00, 8'(PA5[13:6]), 1'b1, cyc);   // csw set/way1（被占用者生效）
    check(wb_cnt[line_idx(PA5)] - wb_before == 4,
          $sformatf("S1 csw 写回 4 拍（实得 %0d）", wb_cnt[line_idx(PA5)] - wb_before));
    check(mem[line_idx(PA5)][0 +: 128] == st_data_v,
          "S1 csw 之后 memory model 已是新数据");
    do_load(PA5, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss, "S1 csw 之后 PA5 仍命中（行保留）");
    check(win[63:0] == st_data_v[63:0], "S1 csw 之后读回仍是新数据");
    wait_quiet(200);

    // S1b 负例：作用在**别的 set** 上不得动 PA5 的行
    $display("---- S1b csw 不得动别的 set ----");
    st_data_v = 128'hC5B0_0001_C5B0_0002_C5B0_0003_C5B0_0004;
    do_store(PA5, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "S1b store PA5 再次置 dirty");
    wb_before = wb_cnt[line_idx(PA5)];
    do_sw_cmo(2'b00, 8'(PA5[13:6] + 8'd10), 1'b0, cyc);  // 错误 set
    do_sw_cmo(2'b00, 8'(PA5[13:6] + 8'd10), 1'b1, cyc);
    check(wb_cnt[line_idx(PA5)] == wb_before, "S1b 错误 set 的 csw 不写回 PA5");
    do_load(PA5, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && !miss && win[63:0] == st_data_v[63:0],
          "S1b 错误 set 的 csw 未影响 PA5（仍命中、脏数据仍在）");
    // 收尾：把 PA5 的脏行清掉，避免污染后续
    do_sw_cmo(2'b00, 8'(PA5[13:6]), 1'b0, cyc);
    do_sw_cmo(2'b00, 8'(PA5[13:6]), 1'b1, cyc);
    wait_quiet(200);

    $display("---- S isw: 单 set/way invalidate（不写回）----");
    do_load(PA6, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "S2 首次访问 PA6 miss");
    wait_quiet(200);
    st_data_v = 128'hC5E0_0001_C5E0_0002_C5E0_0003_C5E0_0004;
    do_store(PA6, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "S2 store PA6 置 dirty");
    wb_before = wb_cnt[line_idx(PA6)];
    do_sw_cmo(2'b01, 8'(PA6[13:6]), 1'b0, cyc);   // isw
    do_sw_cmo(2'b01, 8'(PA6[13:6]), 1'b1, cyc);
    check(wb_cnt[line_idx(PA6)] == wb_before, "S2 isw 对脏行不写回");
    do_load(PA6, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "S2 isw 之后 PA6 读回 miss（单 set/way 已失效）");
    wait_quiet(400);
    do_load(PA6, 4'd0, 4'd8, hit, miss, full, win);
    check(hit && win[7:0] == mbyte(PA6),
          "S2 isw 脏数据被丢弃：refill 后读回 memory 旧值");
    wait_quiet(200);

    $display("---- S cisw: 单 set/way clean+invalidate（先写回后失效）----");
    do_load(PA7, 4'd0, 4'd8, hit, miss, full, win);
    check(miss, "S3 首次访问 PA7 miss");
    wait_quiet(200);
    st_data_v = 128'hC5C0_0001_C5C0_0002_C5C0_0003_C5C0_0004;
    do_store(PA7, st_data_v, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "S3 store PA7 置 dirty");
    wb_before = wb_cnt[line_idx(PA7)];
    do_sw_cmo(2'b10, 8'(PA7[13:6]), 1'b0, cyc);   // cisw
    do_sw_cmo(2'b10, 8'(PA7[13:6]), 1'b1, cyc);
    check(wb_cnt[line_idx(PA7)] - wb_before == 4,
          $sformatf("S3 cisw 写回 4 拍（实得 %0d）", wb_cnt[line_idx(PA7)] - wb_before));
    check(mem[line_idx(PA7)][0 +: 128] == st_data_v,
          "S3 cisw 先把新数据写回 memory（顺序判据）");
    do_load(PA7, 4'd0, 4'd8, hit, miss, full, win);
    check(miss && !hit, "S3 cisw 之后 PA7 读回 miss");
    check(win[63:0] == st_data_v[63:0], "S3 cisw 重取拿到写回后的新数据（非旧值）");
    wait_quiet(200);

    repeat (10) @(negedge clk);
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  // 超时看门狗
  initial begin
    #500000;
    $display("FAIL: timeout");
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt + 1);
    $finish;
  end

endmodule
