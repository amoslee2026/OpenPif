// tb_loop_fill_equiv.sv — loop 填充窗口「前缀化 vs 原串行」**逐位等价** TB（TS-23）
//
// 做什么
//   同一组随机激励同时喂两个实现：
//     u_ref  IMPL=0  原串行 walk（逐 lane 传播 win_next/len/prev_br）
//     u_dut  IMPL=1  前缀化（两两连续 + 前缀 AND/计数）
//   每拍比对**全部**输出（win_*_nxt 4 个 + fill_* 9 个），1e6 向量。
//
// 覆盖的语义面（stimulus 有意构造，对应 Main 要求的 5 类）
//   ① loop 体超过 128 条上限：`fill_win_len_q` 取 125..128+，且全部 lane 连续；
//   ② `prevbr` 边界：前一条是/不是 predicted-taken 分支 × 有/无回边；
//   ③ 单条 lane 回卷（回边闭合）：某 lane 的 pc 恰好等于体首，且前一条 ptaken；
//   ④ 跨页/跨 4K：PC 序列跨 VA[11:0] 回绕点；
//   ⑤ 组后续块（拼接组后半）的 PC 形态：从行内非零偏移继续、lane 数 <6、组尾落在分支。
//
// 判据（runner 采 `PASS n, FAIL m`）
//   FAIL = 任一向量任一输出不等的次数（必须 0）。变异体自校验：把 u_dut 的
//   `prevbr` 判据换成恒 0（MUTANT 参数）必须被抓到，否则说明比较是空壳。
//
// 用法：./tb_loop_fill_equiv [+nvec=1000000] [+seed=123]
`timescale 1ns/1ps
module tb_loop_fill_equiv
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
();

  logic clk = 1'b0;
  always #1 clk = ~clk;

  // ---- 激励 --------------------------------------------------------------
  logic [CORE_WIDTH-1:0]           rd_valid;
  logic [CORE_WIDTH-1:0][VA_W-1:0] rd_pc;
  logic [CORE_WIDTH-1:0][31:0]     rd_inst;
  logic [CORE_WIDTH-1:0][1:0]      rd_len;
  logic [CORE_WIDTH-1:0][5:0]      rd_pred;
  logic [CORE_WIDTH-1:0]           rd_ptaken;
  logic [CORE_WIDTH-1:0]           rd_exc;
  logic                            dec_ready;
  logic [3:0]                      dec_acc;
  logic                            flush_all;
  logic                            wa_q, wpb_q;
  logic [VA_W-1:0]                 wb_q, wn_q;
  logic [7:0]                      wl_q;
  logic                            cand_v, armed, overflow;
  logic [VA_W-1:0]                 cand_t;

  // ---- 两个实现 ----------------------------------------------------------
  logic           r_wa, r_wpb, d_wa, d_wpb;
  logic [VA_W-1:0] r_wb, r_wn, d_wb, d_wn;
  logic [7:0]      r_wl, d_wl;
  logic            r_fv, d_fv, r_fl, d_fl, r_fa, d_fa;
  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] r_fpc, d_fpc, r_fnx, d_fnx;
  logic [LOOP_WR_PORTS-1:0][31:0]     r_fin, d_fin;
  logic [LOOP_WR_PORTS-1:0][1:0]      r_fln, d_fln;
  logic [LOOP_WR_PORTS-1:0]           r_fib, d_fib;
  logic [2:0]                         r_fc, d_fc;
  logic [VA_W-1:0]                    r_fb, d_fb;

  openpif_loop_fill_win #(.IMPL(0)) u_ref (
      .ibuf_rd_valid_i(rd_valid), .ibuf_rd_pc_i(rd_pc), .ibuf_rd_inst_i(rd_inst),
      .ibuf_rd_len_i(rd_len), .ibuf_rd_pred_i(rd_pred), .ibuf_rd_ptaken_i(rd_ptaken),
      .ibuf_rd_exc_valid_i(rd_exc), .dec_ready_i(dec_ready), .dec_acc_num_i(dec_acc),
      .flush_all_i(flush_all),
      .fill_win_active_q(wa_q), .fill_win_base_q(wb_q), .fill_win_next_q(wn_q),
      .fill_win_len_q(wl_q), .fill_win_prev_br_q(wpb_q),
      .fill_cand_valid_q(cand_v), .fill_cand_target_q(cand_t),
      .loop_armed_i(armed), .loop_overflow_i(overflow),
      .win_active_nxt(r_wa), .win_prev_br_nxt(r_wpb), .win_base_nxt(r_wb),
      .win_next_nxt(r_wn), .win_len_nxt(r_wl),
      .fill_valid_o(r_fv), .fill_pc_o(r_fpc), .fill_inst_o(r_fin), .fill_len_o(r_fln),
      .fill_next_pc_o(r_fnx), .fill_is_branch_o(r_fib), .fill_cnt_o(r_fc),
      .fill_last_o(r_fl), .fill_base_o(r_fb), .fill_abort_o(r_fa));

  openpif_loop_fill_win #(.IMPL(1)) u_dut (
      .ibuf_rd_valid_i(rd_valid), .ibuf_rd_pc_i(rd_pc), .ibuf_rd_inst_i(rd_inst),
      .ibuf_rd_len_i(rd_len), .ibuf_rd_pred_i(rd_pred), .ibuf_rd_ptaken_i(rd_ptaken),
      .ibuf_rd_exc_valid_i(rd_exc), .dec_ready_i(dec_ready), .dec_acc_num_i(dec_acc),
      .flush_all_i(flush_all),
      .fill_win_active_q(wa_q), .fill_win_base_q(wb_q), .fill_win_next_q(wn_q),
      .fill_win_len_q(wl_q), .fill_win_prev_br_q(wpb_q),
      .fill_cand_valid_q(cand_v), .fill_cand_target_q(cand_t),
      .loop_armed_i(armed), .loop_overflow_i(overflow),
      .win_active_nxt(d_wa), .win_prev_br_nxt(d_wpb), .win_base_nxt(d_wb),
      .win_next_nxt(d_wn), .win_len_nxt(d_wl),
      .fill_valid_o(d_fv), .fill_pc_o(d_fpc), .fill_inst_o(d_fin), .fill_len_o(d_fln),
      .fill_next_pc_o(d_fnx), .fill_is_branch_o(d_fib), .fill_cnt_o(d_fc),
      .fill_last_o(d_fl), .fill_base_o(d_fb), .fill_abort_o(d_fa));

  // 变异体（prevbr 判据被丢掉）：比较逻辑**必须**抓到它，否则 TB 是空壳
  logic d2_fv, d2_fl, d2_fa;
  logic [2:0] d2_fc;
  logic [VA_W-1:0] d2_fb, d2_wn;
  logic [7:0] d2_wl;
  logic d2_wa, d2_wpb;
  logic [VA_W-1:0] d2_wb;
  openpif_loop_fill_win #(.IMPL(1), .LFW_MUTANT(1'b1)) u_mut (
      .ibuf_rd_valid_i(rd_valid), .ibuf_rd_pc_i(rd_pc), .ibuf_rd_inst_i(rd_inst),
      .ibuf_rd_len_i(rd_len), .ibuf_rd_pred_i(rd_pred), .ibuf_rd_ptaken_i(rd_ptaken),
      .ibuf_rd_exc_valid_i(rd_exc), .dec_ready_i(dec_ready), .dec_acc_num_i(dec_acc),
      .flush_all_i(flush_all),
      .fill_win_active_q(wa_q), .fill_win_base_q(wb_q), .fill_win_next_q(wn_q),
      .fill_win_len_q(wl_q), .fill_win_prev_br_q(wpb_q),
      .fill_cand_valid_q(cand_v), .fill_cand_target_q(cand_t),
      .loop_armed_i(armed), .loop_overflow_i(overflow),
      .win_active_nxt(d2_wa), .win_prev_br_nxt(d2_wpb), .win_base_nxt(d2_wb),
      .win_next_nxt(d2_wn), .win_len_nxt(d2_wl),
      .fill_valid_o(d2_fv), .fill_pc_o(), .fill_inst_o(), .fill_len_o(),
      .fill_next_pc_o(), .fill_is_branch_o(), .fill_cnt_o(d2_fc),
      .fill_last_o(d2_fl), .fill_base_o(d2_fb), .fill_abort_o(d2_fa));
  longint unsigned mut_caught;

  int unsigned seed;
  function automatic int unsigned lfsr(input int unsigned s);
    lfsr = s ^ (s << 13) ^ (s >> 17) ^ (s << 5);
  endfunction

  longint unsigned nvec, bad;
  int             nprint;
  string          dname;

  task automatic step();
    int unsigned r;
    logic [VA_W-1:0] base, cur;
    int   mode;
    logic [1:0] prev_len;
    automatic bit dv = 1'b0;
    automatic string dn = "";
    seed = lfsr(seed); r = seed;
    mode = r[2:0];
    // 体首：行对齐 + 随机页内位置
    base  = {24'h0, r[23:8], 6'b000000};
    // 窗口态
    wa_q   = r[3];
    wb_q   = base;
    wn_q   = base + {{(VA_W-8){1'b0}}, r[15:8]};
    wpb_q  = r[4];
    // 128 上限场景：125..131
    wl_q   = (r[6:5] == 2'b00) ? 8'd125 + 8'(r[4:0] % 7) : 8'(r[15:8] % 120);
    cand_v = r[7];
    cand_t = (r[9:8] == 2'b00) ? (base + {{(VA_W-8){1'b0}}, r[15:8]}) : wn_q;
    armed  = r[10];
    overflow = r[11];
    flush_all = (r[12:11] == 2'b11);
    dec_ready = r[13];
    dec_acc   = 4'(r[17:14] % (CORE_WIDTH + 1));

    // lane 序列：多数连续，偶尔回卷 / 跳变 / 跨 4K / 短组
    cur = (wa_q ? wn_q : base + {{(VA_W-8){1'b0}}, (r[22:20] << 1)});
    prev_len = 2'd2;
    for (int i = 0; i < CORE_WIDTH; i++) begin
      logic [VA_W-1:0] the_pc;
      rd_len[i]   = (r[i+3] ? 2'd0 : 2'd2);      // 0=4 字节
      rd_valid[i] = r[i+7];
      rd_exc[i]   = (r[i+13] == 1'b1) && (i == 1);
      // ⑤ 组后续块：从非零偏移起、lane 数不足 6 ⇒ 后面 valid=0
      if (mode == 3'd5 && i >= (CORE_WIDTH - 2)) rd_valid[i] = 1'b0;
      case (mode)
        3'd2: the_pc = base + {{(VA_W-8){1'b0}}, 2*((r[i+2] + i) % 8)};   // ③ 偶发回卷
        3'd3: the_pc = cur + {{(VA_W-8){1'b0}}, 8'(i)};                    // ② prevbr 边界：故意不连续
        3'd4: the_pc = {{(VA_W-16){1'b0}}, 16'h0ffe} + {{(VA_W-4){1'b0}}, 4'(i)};  // ④ 跨 4K
        default: the_pc = cur;
      endcase
      rd_pc[i]   = the_pc;
      // pred：bit5=is_branch, bit4=is_jalr, bit1=is_csr, bit0=is_fence_i
      rd_pred[i] = (r[i+19] ? 6'b100000 : 6'b000000) |
                   (r[i+2]  ? 6'b010000 : 6'b000000) |
                   ((mode == 3'd3 && i == 2) ? 6'b000010 : 6'b000000);
      rd_ptaken[i] = (mode == 3'd2 && i == 1) ? 1'b1 : r[i+11];
      // 指令：opcode 影响 legal（0x0f/0x73 非法）
      rd_inst[i] = {25'h0, (r[i+5] ? 7'h0f : (r[i+9] ? 7'h73 : 7'h03))};
      cur = cur + {{(VA_W-3){1'b0}}, fe_len_bytes(rd_len[i])};
      prev_len = rd_len[i];
    end
    #1;
    // ---- 逐输出比对 ----
    if (r_wa !== d_wa)   begin dv=1'b1; if (dn=="") dn="win_active"; end
    if (r_wpb !== d_wpb) begin dv=1'b1; if (dn=="") dn="win_prev_br"; end
    if (r_wb !== d_wb)   begin dv=1'b1; if (dn=="") dn="win_base"; end
    if (r_wn !== d_wn)   begin dv=1'b1; if (dn=="") dn="win_next"; end
    if (r_wl !== d_wl)   begin dv=1'b1; if (dn=="") dn="win_len"; end
    if (r_fv !== d_fv)   begin dv=1'b1; if (dn=="") dn="fill_valid"; end
    if (r_fc !== d_fc)   begin dv=1'b1; if (dn=="") dn="fill_cnt"; end
    if (r_fl !== d_fl)   begin dv=1'b1; if (dn=="") dn="fill_last"; end
    if (r_fb !== d_fb)   begin dv=1'b1; if (dn=="") dn="fill_base"; end
    if (r_fa !== d_fa)   begin dv=1'b1; if (dn=="") dn="fill_abort"; end
    if (r_fpc !== d_fpc) begin dv=1'b1; if (dn=="") dn="fill_pc"; end
    if (r_fin !== d_fin) begin dv=1'b1; if (dn=="") dn="fill_inst"; end
    if (r_fln !== d_fln) begin dv=1'b1; if (dn=="") dn="fill_len"; end
    if (r_fnx !== d_fnx) begin dv=1'b1; if (dn=="") dn="fill_next_pc"; end
    if (r_fib !== d_fib) begin dv=1'b1; if (dn=="") dn="fill_is_branch"; end
    if (r_fv !== d2_fv || r_fc !== d2_fc || r_fl !== d2_fl || r_fa !== d2_fa ||
        r_fb !== d2_fb || r_wn !== d2_wn || r_wl !== d2_wl || r_wa !== d2_wa ||
        r_wpb !== d2_wpb || r_wb !== d2_wb)
      mut_caught = mut_caught + 1;
    nvec = nvec + 1;
    if (dv) begin
      bad = bad + 1;
      if (nprint < 6) begin
        nprint = nprint + 1;
        $display("[LFW] MISMATCH field=%0s @vec=%0d mode=%0d act=%b cand=%b/%h armed=%b ovf=%b len_q=%0d acc=%0d ready=%b valid=%b",
                 dn, nvec, mode, wa_q, cand_v, cand_t, armed, overflow, wl_q, dec_acc,
                 dec_ready, rd_valid);
        $display("      ref: v=%b cnt=%0d last=%b abort=%b base=%h next=%h wl=%0d wa=%b wpb=%b",
                 r_fv, r_fc, r_fl, r_fa, r_fb, r_wn, r_wl, r_wa, r_wpb);
        $display("      dut: v=%b cnt=%0d last=%b abort=%b base=%h next=%h wl=%0d wa=%b wpb=%b",
                 d_fv, d_fc, d_fl, d_fa, d_fb, d_wn, d_wl, d_wa, d_wpb);
        $display("      pc0..5=%h %h %h %h %h %h ptaken=%b", rd_pc[0],rd_pc[1],rd_pc[2],
                 rd_pc[3],rd_pc[4],rd_pc[5], rd_ptaken);
      end
    end
  endtask

  initial begin
    nvec = 0; bad = 0; nprint = 0; mut_caught = 0; seed = 32'h5a17_2026;
    begin
      int unsigned nv; nv = 1_000_000;
      void'($value$plusargs("nvec=%d", nv));
      void'($value$plusargs("seed=%d", seed));
      for (int unsigned i = 0; i < nv; i++) step();
    end
    if (bad == 0 && mut_caught != 0)
      $display("PASS %0d, FAIL 0  (mutant_caught=%0d)", nvec, mut_caught);
    else if (bad == 0)
      $display("PASS 0, FAIL 1  (mutant never caught ⇒ TB 空壳)");
    else
      $display("PASS %0d, FAIL %0d", nvec - bad, bad);
    $finish;
  end
endmodule
