// tb_align_equiv.sv — `openpif_fe_align` 的双实现**逐拍等价** TB（I-189）
//
// 做什么
//   同一组随机输入同时喂三个例化：
//     u_ref  ALIGN_IMPL_PREFIX=0, ALIGN_MUTANT=0   ← 参考（legacy）
//     u_dut  ALIGN_IMPL_PREFIX=DUT_IMPL, MUTANT=0  ← 被测（DUT_IMPL=0 时是自校验）
//     u_mut  ALIGN_IMPL_PREFIX=0, ALIGN_MUTANT=1   ← 变异体（行尾钳位 64→63）
//   每条随机向量比对 u_ref vs u_dut 的**全部 17 个 w_* 输出**；同时要求
//   u_ref vs u_mut **必须出现不一致**，否则说明本 TB 的比较逻辑是空壳（自校验）。
//
// 判据（runner 采 `PASS n, FAIL m`）
//   FAIL0：u_ref≠u_dut 的向量数（必须 0）
//   FAIL1：变异体"从未被抓到"（必须 0 —— 即必须至少抓到 1 次）
//   另打印累计向量数与被抓到的变异体次数，便于回归比对。
//
// 覆盖的语义面（stimulus 有意构造）
//   1 跨行 stitch 消费（stitch_valid_q + al_pc==stitch_pc+2 + off==0）
//   2 行尾 32 bit 跨界（数据末半字是 32 bit，产生 w_stitch_*）
//   3 `al_end_off` 钳 64（al_bytes 给到 > 剩余行宽）
//   4 分支点落在指令中间（al_branch_pc 取奇数偏移）
//   5 >12 条指令（RVC 密度 85% ⇒ 64 B 行内常见 >12 条）
//   6 fault 组（al_fault=1 ⇒ 单条目）
//   7 `al_more_i`（组尾收在分支上 / 12 条上限切分，由 4/5 共同覆盖）
//
// 不变量（DUT 的输入恒满足，TB 也照此生成）
//   `al_pc`/`al_start_off` 恒为 **2 B 对齐（偶）**：`f3_pc_q` 来自 pc_gen（组基址/
//   分支目标/重定向 PC，均 2 B 对齐），`grp_off_q` 来自 `w_next_off`（指令起点）。
//   奇数起点在真实核里不可达；它会让行尾 63 偏移的 `504+:16` 越界读，而那一半
//   字节本身是 don't-care（拼接指令的高半来自下一行），故不纳入等价判据。
//
// 用法
//   ./tb_align_equiv                 # 自校验（legacy vs legacy + 变异体必须被抓）
//   ./tb_align_equiv +nvec=1000000   # 指定向量数（默认 1e6）
//   ./tb_align_equiv +seed=123
`timescale 1ns/1ps
module tb_align_equiv
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
#(
    parameter bit DUT_IMPL = 1'b0
) ();

  // ---- 时钟/复位（纯组合 DUT；这里只用时钟做激励节拍）--------------------
  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  // ---- 激励 --------------------------------------------------------------
  logic                al_valid, al_bt, al_fault, grp_valid_q;
  logic                stitch_valid_q;
  logic [5:0]          grp_off_q;
  logic [5:0]          f3_pc_lo;
  logic [VA_W-1:0]     al_pc, al_branch_pc, al_btgt, stitch_pc_q;
  logic [15:0]         stitch_hi_q;
  logic [FTQ_ID_W-1:0] al_ftq, stitch_ftq_q;
  logic                stitch_page_q;
  logic [511:0]        al_data;
  logic [6:0]          al_bytes;
  logic [VA_W-1:0]     al_line_base;

  assign al_line_base = {al_pc[VA_W-1:6], 6'b0};

  // ---- 三个例化（只连输入；输出用层次引用比较）--------------------------
  openpif_fe_align #(.FE_BR_OFF6(1'b1), .ALIGN_IMPL_PREFIX(1'b0), .ALIGN_MUTANT(1'b0)) u_ref (
      .al_valid        (al_valid),
      .al_pc           (al_pc),
      .al_data         (al_data),
      .al_bytes        (al_bytes),
      .al_bt           (al_bt),
      .al_branch_pc    (al_branch_pc),
      .al_btgt         (al_btgt),
      .al_fault        (al_fault),
      .al_ftq          (al_ftq),
      .al_line_base    (al_line_base),
      .grp_valid_q     (grp_valid_q),
      .grp_off_q       (grp_off_q),
      .f3_pc_lo        (f3_pc_lo),
      .stitch_valid_q  (stitch_valid_q),
      .stitch_pc_q     (stitch_pc_q),
      .stitch_hi_q     (stitch_hi_q),
      .stitch_ftq_q    (stitch_ftq_q),
      .stitch_page_q   (stitch_page_q)
  );
  openpif_fe_align #(.FE_BR_OFF6(1'b1), .ALIGN_IMPL_PREFIX(DUT_IMPL), .ALIGN_MUTANT(1'b0)) u_dut (
      .al_valid        (al_valid),
      .al_pc           (al_pc),
      .al_data         (al_data),
      .al_bytes        (al_bytes),
      .al_bt           (al_bt),
      .al_branch_pc    (al_branch_pc),
      .al_btgt         (al_btgt),
      .al_fault        (al_fault),
      .al_ftq          (al_ftq),
      .al_line_base    (al_line_base),
      .grp_valid_q     (grp_valid_q),
      .grp_off_q       (grp_off_q),
      .f3_pc_lo        (f3_pc_lo),
      .stitch_valid_q  (stitch_valid_q),
      .stitch_pc_q     (stitch_pc_q),
      .stitch_hi_q     (stitch_hi_q),
      .stitch_ftq_q    (stitch_ftq_q),
      .stitch_page_q   (stitch_page_q)
  );
  openpif_fe_align #(.FE_BR_OFF6(1'b1), .ALIGN_IMPL_PREFIX(1'b0), .ALIGN_MUTANT(1'b1)) u_mut (
      .al_valid        (al_valid),
      .al_pc           (al_pc),
      .al_data         (al_data),
      .al_bytes        (al_bytes),
      .al_bt           (al_bt),
      .al_branch_pc    (al_branch_pc),
      .al_btgt         (al_btgt),
      .al_fault        (al_fault),
      .al_ftq          (al_ftq),
      .al_line_base    (al_line_base),
      .grp_valid_q     (grp_valid_q),
      .grp_off_q       (grp_off_q),
      .f3_pc_lo        (f3_pc_lo),
      .stitch_valid_q  (stitch_valid_q),
      .stitch_pc_q     (stitch_pc_q),
      .stitch_hi_q     (stitch_hi_q),
      .stitch_ftq_q    (stitch_ftq_q),
      .stitch_page_q   (stitch_page_q)
  );

  // ---- T-05 两级实现：scan（F2 拍）+ emit（F3 拍）串联 --------------------
  // 判据与 u_ref 逐位相同：这证明"把偏移扫描前移一拍、发射后移一拍"不改变语义。
  logic [5:0]       n_start_off;
  logic             n_consume;
  logic [31:0]      n_r_bm;
  logic [31:0][5:0] n_rank;
  logic [31:0]      n_r_bm_s;
  logic [31:0][5:0] n_rank_s;
  assign n_start_off = grp_valid_q ? grp_off_q : f3_pc_lo;
  assign n_consume   = stitch_valid_q && (n_start_off == 6'd0) &&
                       (al_pc == (stitch_pc_q + {{(VA_W-2){1'b0}}, 2'd2}));
  openpif_fe_scan u_scan (
      .start_off      (n_start_off),
      .line           (al_data),
      .r_bm           (n_r_bm),
      .rank           (n_rank),
      .r_bm_s         (n_r_bm_s),
      .rank_s         (n_rank_s)
  );
  openpif_fe_emit #(.FE_BR_OFF6(1'b1), .ALIGN_MUTANT(1'b0)) u_new (
      .r_bm            (n_r_bm),
      .rank            (n_rank),
      .r_bm_s          (n_r_bm_s),
      .rank_s          (n_rank_s),
      .lane_base       (6'd0),
      .al_valid        (al_valid),
      .al_pc           (al_pc),
      .al_data         (al_data),
      .al_bytes        (al_bytes),
      .al_bt           (al_bt),
      .al_branch_pc    (al_branch_pc),
      .al_btgt         (al_btgt),
      .al_fault        (al_fault),
      .grp_use_b       (1'b0),
      .al_ftq          (al_ftq),
      .al_line_base    (al_line_base),
      .stitch_valid_q  (stitch_valid_q),
      .stitch_pc_p2_i  (stitch_pc_q + VA_W'(2)),
      .stitch_pc_q     (stitch_pc_q),
      .stitch_hi_q     (stitch_hi_q),
      .stitch_ftq_q    (stitch_ftq_q),
      .stitch_page_q   (stitch_page_q),
      .w_use_b_o       ()
  );

  // 输出（三个例化各自的 w_*，用层次引用比较）
  longint unsigned nvec, bad_dut, bad_mut_cyc, n_mut_caught, bad_new;
  bit              dv;
  int              nprint;
  string           dname;
  logic [6:0]      al_start_off_eff, al_br_off6_eff;
  logic            al_same_eff;
  assign al_start_off_eff = grp_valid_q ? grp_off_q : f3_pc_lo;
  assign al_same_eff      = (al_branch_pc[VA_W-1:6] == al_line_base[VA_W-1:6]);
  assign al_br_off6_eff   = {1'b0, al_branch_pc[5:0]};
  int unsigned     seed;
  int unsigned     nvec_tgt;

  // 确定性 LFSR（避免 $urandom 的 inout seed 语义在函数内不可用）
  function automatic int unsigned lfsr(input int unsigned s);
    lfsr = s ^ (s << 13) ^ (s >> 17) ^ (s << 5);
  endfunction

  function automatic logic [511:0] gen_data(input int unsigned sd);
    logic [511:0] d;
    int unsigned  r;
    // 32 个 16 bit parcel：低 2 bit 以 85% 取 RVC（≠2'b11），其余随机 ⇒ 行内常见 >12 条
    d = '0;
    r = sd;
    for (int p = 0; p < 32; p++) begin
      r = lfsr(r);
      d[p*16 +: 16] = r[15:0];
      if ((r[17:16] % 100) >= 85) d[p*16 +: 2] = 2'b11;  // 32 bit 指令
      else                        d[p*16 +: 2] = (r[19:18] == 2'b11) ? 2'b01
                                                                : r[19:18];
    end
    return d;
  endfunction

  // 每拍生成一组随机输入，比一拍
  task automatic step();
    int unsigned r0, r1;
    logic [5:0]  off;
    logic [VA_W-1:0] base;
    seed = lfsr(seed);
    r0   = seed;
    r1   = lfsr(seed ^ 32'h9e37_79b9);
    // 起指 PC：60% 行首 / 40% 行内偶数偏移
    base = {32'h8000_0000 + {24'd0, r0[11:6]}, 6'b0};
    off  = (r0[13:12] == 2'b00) ? 6'd0 : {r0[5:1], 1'b0};
    al_pc          = base + {33'd0, off};
    // 行内可用字节：大多按行末算，20% 故意给更大（触发钳 64）
    al_bytes       = (r0[15:14] == 2'b00) ? 7'd64 : (7'd64 - {1'b0, al_pc[5:0]});
    al_data        = gen_data(seed);
    al_valid       = (nvec % 128 != 0);         // 极少数拍给 0（覆盖全 idle 面）
    al_fault       = (r1[2:0] == 3'd0);         // ~12.5% fault 组
    al_bt          = (r1[3] && !al_fault);
    // 分支 PC：70% 行内偶数偏移，30% 行内奇数（落在指令中间）
    al_branch_pc   = base + {33'd0, (r1[7] ? {r1[11:6]} : {r1[11:7], 1'b0})};
    // 跨行分支（25%）：分支 pc 落在**别的 64 B 行**（上一行 / 下一行）。
    // 覆盖 fe_emit 行号域判据的跨行腿（旧式 = 38 bit 全宽比较，新式 = 行号比较
    // × 行内 6 bit 偏移）：`line_base+64` 也命中 o=64 哨兵 lane 的边界情形。
    if (r1[8]) al_branch_pc = r1[9] ? (al_branch_pc + 40'd64) : (al_branch_pc - 40'd64);
    al_btgt        = base + {33'd0, r1[17:12], 2'b00};
    al_ftq         = r1[20:18];
    // grp（组后半）
    grp_valid_q    = r1[21];
    grp_off_q      = {r1[27:23], 1'b0};   // 组内指令起点恒为偶（2 B 对齐，见注释）
    f3_pc_lo       = {r0[29:25], 1'b0};   // 同上：F1 PC 恒 2 B 对齐
    // stitch（跨行指令前半）：30% 有效，其中一半让 al_pc 正好等于 stitch_pc+2
    stitch_valid_q = r1[22];
    stitch_pc_q    = base - {33'd0, (r1[23] ? 6'd2 : 6'd0)};
    stitch_hi_q    = r1[31:16];
    stitch_ftq_q   = r1[26:24];
    stitch_page_q  = r1[27];
    // ⇒ 触发 stitch 消费。合法域约束：跨行 32 bit 的低半必在行尾 62 偏移，
    // 因此"al_pc == stitch_pc+2 且组起点 offset 0"只在 stitch_pc[5:0]==62 时可达
    // （见 openpif_fe_emit 的 a_stitch_legal 断言与 fe_scan 的双链说明）。
    if (stitch_valid_q && r1[28] && (stitch_pc_q[5:0] == 6'd62))
      al_pc = stitch_pc_q + 2;
    // 反向约束：stitch_pc 偏移 ≠ 62 时不得出现"消费条件成立"的组合（真实核不可达）
    if (stitch_valid_q && (stitch_pc_q[5:0] != 6'd62) && (al_pc == stitch_pc_q + 2))
      al_pc = al_pc + 6'd4;
    #2;   // 组合稳定
    nvec = nvec + 1;
    dv = 1'b0; dname = "";
    if (u_ref.w_inst !== u_dut.w_inst) begin dv = 1'b1; if (dname == "") dname = "w_inst"; end
    if (u_ref.w_pc !== u_dut.w_pc) begin dv = 1'b1; if (dname == "") dname = "w_pc"; end
    // 零拍锥分解（TS-47 后续）：偏移域不变量
    //   `w_ofs[i] ≡ w_pc[i][7:0] − al_line_base[7:0]` (mod 256)
    // 这是 loop fill 用偏移域替代绝对 pc 比较的**前提**（组基址相消）。
    for (int wi = 0; wi < FETCH_INST; wi++) begin
      if (wi < int'(u_dut.w_cnt)) begin
        if (u_ref.w_ofs[wi] !== (u_ref.w_pc[wi][7:0] - al_line_base[7:0])) begin
          dv = 1'b1; if (dname == "") dname = "R.w_ofs_inv";
        end
        if (u_dut.w_ofs[wi] !== (u_dut.w_pc[wi][7:0] - al_line_base[7:0])) begin
          dv = 1'b1; if (dname == "") dname = "w_ofs_inv";
        end
        if (u_new.w_ofs[wi] !== (u_new.w_pc[wi][7:0] - al_line_base[7:0])) begin
          dv = 1'b1; if (dname == "") dname = "N.w_ofs_inv";
        end
      end
    end
    if (u_ref.w_len !== u_dut.w_len) begin dv = 1'b1; if (dname == "") dname = "w_len"; end
    if (u_ref.w_uop !== u_dut.w_uop) begin dv = 1'b1; if (dname == "") dname = "w_uop"; end
    if (u_ref.w_pred !== u_dut.w_pred) begin dv = 1'b1; if (dname == "") dname = "w_pred"; end
    if (u_ref.w_ptaken !== u_dut.w_ptaken) begin dv = 1'b1; if (dname == "") dname = "w_ptaken"; end
    if (u_ref.w_ptgt !== u_dut.w_ptgt) begin dv = 1'b1; if (dname == "") dname = "w_ptgt"; end
    if (u_ref.w_ftq !== u_dut.w_ftq) begin dv = 1'b1; if (dname == "") dname = "w_ftq"; end
    if (u_ref.w_cnt !== u_dut.w_cnt) begin dv = 1'b1; if (dname == "") dname = "w_cnt"; end
    if (u_ref.w_more !== u_dut.w_more) begin dv = 1'b1; if (dname == "") dname = "w_more"; end
    if (u_ref.w_next_off !== u_dut.w_next_off) begin dv = 1'b1; if (dname == "") dname = "w_next_off"; end
    if (u_ref.w_stitch_valid !== u_dut.w_stitch_valid) begin dv = 1'b1; if (dname == "") dname = "w_stitch_valid"; end
    if (u_ref.w_stitch_pc !== u_dut.w_stitch_pc) begin dv = 1'b1; if (dname == "") dname = "w_stitch_pc"; end
    if (u_ref.w_stitch_hi !== u_dut.w_stitch_hi) begin dv = 1'b1; if (dname == "") dname = "w_stitch_hi"; end
    if (u_ref.w_stitch_page !== u_dut.w_stitch_page) begin dv = 1'b1; if (dname == "") dname = "w_stitch_page"; end
    if (u_ref.w_page_cross_hit !== u_dut.w_page_cross_hit) begin dv = 1'b1; if (dname == "") dname = "w_page_cross_hit"; end
    if (u_ref.w_rvc_stitch_hit !== u_dut.w_rvc_stitch_hit) begin dv = 1'b1; if (dname == "") dname = "w_rvc_stitch_hit"; end
    // ---- 两级实现（scan→emit）与参考逐位比对 ----
    if (u_ref.w_inst  !== u_new.w_inst)  begin dv = 1'b1; if (dname == "") dname = "N.w_inst";  end
    if (u_ref.w_pc    !== u_new.w_pc)    begin dv = 1'b1; if (dname == "") dname = "N.w_pc";    end
    if (u_ref.w_len   !== u_new.w_len)   begin dv = 1'b1; if (dname == "") dname = "N.w_len";   end
    if (u_ref.w_uop   !== u_new.w_uop)   begin dv = 1'b1; if (dname == "") dname = "N.w_uop";   end
    if (u_ref.w_pred  !== u_new.w_pred)  begin dv = 1'b1; if (dname == "") dname = "N.w_pred";  end
    if (u_ref.w_ptaken!== u_new.w_ptaken)begin dv = 1'b1; if (dname == "") dname = "N.w_ptaken";end
    if (u_ref.w_ptgt  !== u_new.w_ptgt)  begin dv = 1'b1; if (dname == "") dname = "N.w_ptgt";  end
    if (u_ref.w_ftq   !== u_new.w_ftq)   begin dv = 1'b1; if (dname == "") dname = "N.w_ftq";   end
    if (u_ref.w_cnt   !== u_new.w_cnt)   begin dv = 1'b1; if (dname == "") dname = "N.w_cnt";   end
    if (u_ref.w_more  !== u_new.w_more)  begin dv = 1'b1; if (dname == "") dname = "N.w_more";  end
    if (u_ref.w_next_off !== u_new.w_next_off) begin dv = 1'b1; if (dname == "") dname = "N.w_next_off"; end
    if (u_ref.w_stitch_valid !== u_new.w_stitch_valid) begin dv = 1'b1; if (dname == "") dname = "N.w_stitch_valid"; end
    if (u_ref.w_stitch_pc  !== u_new.w_stitch_pc)  begin dv = 1'b1; if (dname == "") dname = "N.w_stitch_pc";  end
    if (u_ref.w_stitch_hi  !== u_new.w_stitch_hi)  begin dv = 1'b1; if (dname == "") dname = "N.w_stitch_hi";  end
    if (u_ref.w_stitch_page!== u_new.w_stitch_page)begin dv = 1'b1; if (dname == "") dname = "N.w_stitch_page";end
    if (u_ref.w_page_cross_hit !== u_new.w_page_cross_hit) begin dv = 1'b1; if (dname == "") dname = "N.w_page_cross_hit"; end
    if (u_ref.w_rvc_stitch_hit !== u_new.w_rvc_stitch_hit) begin dv = 1'b1; if (dname == "") dname = "N.w_rvc_stitch_hit"; end
    if (u_ref.w_cnt !== u_mut.w_cnt) n_mut_caught = n_mut_caught + 1;
    if (dv) begin
      if (dname.len() >= 2 && dname.substr(0,1) == "N.") bad_new = bad_new + 1;
      else bad_dut = bad_dut + 1;
      if (nprint < 5) begin
        nprint = nprint + 1;
        $display("[EQUIV] MISMATCH field=%0s @vec=%0d pc=%h bytes=%0d start=%0d bt=%b bpc=%h off6=%0d same=%b grp=%b/%0d st=%b/%h/%b | ref cnt=%0d sv=%b spc=%h shi=%h pg=%b rv=%b | dut cnt=%0d sv=%b spc=%h shi=%h pg=%b rv=%b",
                 dname, nvec, al_pc, al_bytes, al_start_off_eff, al_bt, al_branch_pc,
                 al_br_off6_eff, al_same_eff, grp_valid_q, grp_off_q, stitch_valid_q, stitch_pc_q, stitch_page_q,
                 u_ref.w_cnt, u_ref.w_stitch_valid, u_ref.w_stitch_pc, u_ref.w_stitch_hi, u_ref.w_page_cross_hit, u_ref.w_rvc_stitch_hit,
                 u_dut.w_cnt, u_dut.w_stitch_valid, u_dut.w_stitch_pc, u_dut.w_stitch_hi, u_dut.w_page_cross_hit, u_dut.w_rvc_stitch_hit);
        $display("        dbg data504=%h data496=%h ofs_ref? spc_ref=%h", al_data[504 +: 16], al_data[496 +: 16], u_ref.w_stitch_pc);
      end
    end
  endtask

  initial begin
    nvec = 0; bad_dut = 0; bad_mut_cyc = 0; n_mut_caught = 0; bad_new = 0; nprint = 0;
    seed = 32'h1234_5678;
    nvec_tgt = 1_000_000;
    void'($value$plusargs("nvec=%d", nvec_tgt));
    void'($value$plusargs("seed=%d", seed));
    rst_n = 1'b1;
    for (int unsigned i = 0; i < nvec_tgt; i++) step();
    // 判据：被测与参考完全一致；且变异体**必须**被抓到（否则 TB 是空壳）
    if (bad_dut == 0 && bad_new == 0 && n_mut_caught != 0)
      $display("PASS %0d, FAIL 0  (nvec=%0d, mutant_caught=%0d, two_stage_ok)",
               nvec, nvec, n_mut_caught);
    else
      $display("PASS 0, FAIL %0d  (nvec=%0d, dut_mismatch=%0d, new_mismatch=%0d, mutant_caught=%0d)",
               (bad_dut + bad_new != 0) ? (bad_dut + bad_new) : 1, nvec, bad_dut, bad_new,
               n_mut_caught);
    $finish;
  end
endmodule
