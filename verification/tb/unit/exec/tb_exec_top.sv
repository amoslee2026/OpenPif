// tb_exec_top.sv — ALU 侧执行块顶层 TB（ALU/BR/AGU/PRF 连线 + WB + flush + 重定向）
//
// 覆盖
//   - ALU ×4 → `wb_pkt_t` 写回包（valid/data/dst/rob_tag/is_fp/fflags/exception）
//     与 PRF w0–w3 写口；PRF 读口回读验证；
//   - flush 门控（wrap-safe）：rob_younger(tag, flush_tag) 取消 WB 与 PRF 写；
//     更老者与相等者保留；覆盖 255→0 回绕窗口（flush_tag 附近的 tag 分布）；
//   - 外部写口 w4（MUL/DIV）/ w5（LSU load·AMO）经 bypass 总线透传并真正写入
//     PRF，且同样受 flush 门控；
//   - 分支 2 lane → 最老 mispredict 单点重定向（含 lane1 更老的情况）、异常透传；
//   - AGU 双 lane 地址/跨 4K/非对齐/is_store 透传；
//   - x0 写抑制在块级仍成立；7 组 14 读口全部连通；fp 2R2W 连通。
//
// 判据：TB exec_top: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_exec_top;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic clk = 1'b0;
  always #1 clk = ~clk;

  logic [3:0]                                 alu_valid;
  alu_op_e [3:0]                              alu_op;
  logic [3:0][63:0]                           alu_a, alu_b;
  logic [3:0][VA_W-1:0]                       alu_pc;
  logic [3:0][PREG_W-1:0]                     alu_dst;
  logic [3:0][ROB_W-1:0]                      alu_rob;

  logic [1:0]                                 br_valid;
  br_op_e [1:0]                               br_op;
  logic [1:0][63:0]                           br_a, br_b, br_imm;
  logic [1:0][VA_W-1:0]                       br_pc, br_pred_target;
  logic [1:0]                                 br_pred_taken;
  logic [1:0][BR_ID_W-1:0]                    br_id;
  logic [1:0][ROB_W-1:0]                      br_rob;
  logic [1:0][PREG_W-1:0]                     br_dst;
  logic [1:0][2:0]                            br_len;

  logic [1:0]                                 agu_valid;
  logic [1:0][63:0]                           agu_base, agu_offset;
  mem_size_e [1:0]                            agu_size;
  logic [1:0]                                 agu_is_store;

  logic                                       flush;
  logic [ROB_W-1:0]                           flush_tag;

  logic                                       mdu_wb_valid;
  wb_pkt_t                                    mdu_wb;
  logic                                       lsu_wb_valid;
  wb_pkt_t                                    lsu_wb;

  logic [PRF_RD_GROUPS-1:0]                   rd_en;
  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0]  rd_addr;
  logic [PRF_RD_GROUPS-1:0][1:0][63:0]        rd_data;

  logic [PRF_FP_RD_PORTS-1:0]                 fp_rd_en;
  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0]  fp_rd_addr;
  logic [PRF_FP_RD_PORTS-1:0][63:0]           fp_rd_data;
  logic [PRF_FP_WR_PORTS-1:0]                 fp_wr_en;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]  fp_wr_addr;
  logic [PRF_FP_WR_PORTS-1:0][63:0]           fp_wr_data;

  wb_pkt_t [3:0]                              wb;
  logic [1:0]                                 br_taken, br_misp, br_exc_valid;
  logic [1:0][VA_W-1:0]                       br_target, br_exc_tval;
  logic [1:0][BR_ID_W-1:0]                    br_id_o;
  logic [1:0][ROB_W-1:0]                      br_rob_o;
  exc_cause_e [1:0]                           br_exc_cause;

  logic                                       redirect_valid;
  logic [VA_W-1:0]                            redirect_pc;
  logic [BR_ID_W-1:0]                         redirect_br_id;
  logic [ROB_W-1:0]                           redirect_rob;

  logic [1:0]                                 agu_addr_valid, agu_cross4k, agu_misaligned, agu_is_store_o;
  logic [1:0][VA_W-1:0]                       agu_vaddr;
  // I-206 数据侧：本 TB 不覆盖（canon_en 恒 0 = Bare），只把端口接成常量
  logic [1:0]                                 agu_canon_fault;
  logic [1:0][63-VA_W:0]                      agu_vaddr_hi;

  logic [PRF_INT_WR_PORTS-1:0]                bypass_valid;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]    bypass_preg;
  logic [PRF_INT_WR_PORTS-1:0][63:0]          bypass_data;
  logic [PRF_FP_WR_PORTS-1:0]                 fp_bypass_valid;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]  fp_bypass_preg;
  logic [PRF_FP_WR_PORTS-1:0][63:0]           fp_bypass_data;

  logic [63:0] ra;   // PRF 回读临时值

  openpif_exec_top dut (
      .clk_i             (clk),
      .alu_valid_i       (alu_valid),
      .alu_op_i          (alu_op),
      .alu_a_i           (alu_a),
      .alu_b_i           (alu_b),
      .alu_pc_i          (alu_pc),
      .alu_dst_i         (alu_dst),
      .alu_rob_i         (alu_rob),
      .br_valid_i        (br_valid),
      .br_op_i           (br_op),
      .br_a_i            (br_a),
      .br_b_i            (br_b),
      .br_pc_i           (br_pc),
      .br_imm_i          (br_imm),
      .br_pred_taken_i   (br_pred_taken),
      .br_pred_target_i  (br_pred_target),
      .br_id_i           (br_id),
      .br_rob_i          (br_rob),
      .br_dst_i          (br_dst),
      .br_len_i          (br_len),
      .agu_valid_i       (agu_valid),
      .agu_base_i        (agu_base),
      .agu_offset_i      (agu_offset),
      .canon_en_i        (1'b1),
      .canon_en_mem_i    (1'b1),
      .agu_size_i        (agu_size),
      .agu_is_store_i    (agu_is_store),
      .flush_i           (flush),
      .flush_tag_i       (flush_tag),
      .mdu_wb_valid_i    (mdu_wb_valid),
      .mdu_wb_i          (mdu_wb),
      .lsu_wb_valid_i    (lsu_wb_valid),
      .lsu_wb_i          (lsu_wb),
      // E2 提前写回（load-use 3→2）：本 TB 不覆盖，恒无效
      .lsu_e2_wb_valid_i (2'd0),
      .lsu_e2_wb_preg_i  ('0),
      .lsu_e2_wb_data_i  ('0),
      .rd_en_i           (rd_en),
      .rd_addr_i         (rd_addr),
      .rd_data_o         (rd_data),
      .fp_rd_en_i        (fp_rd_en),
      .fp_rd_addr_i      (fp_rd_addr),
      .fp_rd_data_o      (fp_rd_data),
      .fp_wr_en_i        (fp_wr_en),
      .fp_wr_addr_i      (fp_wr_addr),
      .fp_wr_data_i      (fp_wr_data),
      .fp_wr_tag_i       ('0),
      .wb_o              (wb),
      .br_taken_o        (br_taken),
      .br_target_o       (br_target),
      .br_misp_o         (br_misp),
      .br_id_o           (br_id_o),
      .br_rob_o          (br_rob_o),
      .br_exc_valid_o    (br_exc_valid),
      .br_exc_cause_o    (br_exc_cause),
      .br_exc_tval_o     (br_exc_tval),
      .redirect_valid_o  (redirect_valid),
      .redirect_pc_o     (redirect_pc),
      .redirect_br_id_o  (redirect_br_id),
      .redirect_rob_o    (redirect_rob),
      .agu_addr_valid_o  (agu_addr_valid),
      .agu_vaddr_o       (agu_vaddr),
      .agu_canon_fault_o (agu_canon_fault),
      .agu_vaddr_hi_o    (agu_vaddr_hi),
      .agu_cross4k_o     (agu_cross4k),
      .agu_misaligned_o  (agu_misaligned),
      .agu_is_store_o    (agu_is_store_o),
      .bypass_valid_o    (bypass_valid),
      .bypass_preg_o     (bypass_preg),
      .bypass_data_o     (bypass_data),
      .fp_bypass_valid_o (fp_bypass_valid),
      .fp_bypass_preg_o  (fp_bypass_preg),
      .fp_bypass_data_o  (fp_bypass_data)
  );

  // ---- 清空激励 ----------------------------------------------------------
  task automatic idle_all();
    alu_valid = '0;
    alu_op    = '0;
    alu_a     = '0;
    alu_b     = '0;
    alu_pc    = '0;
    alu_dst   = '0;
    alu_rob   = '0;
    br_valid  = '0;
    br_op     = '0;
    br_a      = '0;
    br_b      = '0;
    br_imm    = '0;
    br_pc     = '0;
    br_pred_taken  = '0;
    br_pred_target = '0;
    br_id     = '0;
    br_rob    = '0;
    br_dst    = '0;
    br_len    = {3'd4, 3'd4};
    agu_valid = '0;
    agu_base  = '0;
    agu_offset = '0;
    agu_size  = '0;
    agu_is_store = '0;
    flush     = 1'b0;
    flush_tag = '0;
    mdu_wb_valid = 1'b0;
    mdu_wb    = '0;
    mdu_wb.exc_cause = EXC_NONE;   // int 写回契约（exec_top SIM 断言检查）
    lsu_wb_valid = 1'b0;
    lsu_wb    = '0;
    lsu_wb.exc_cause = EXC_NONE;
    rd_en     = '0;
    rd_addr   = '0;
    fp_rd_en  = '0;
    fp_rd_addr = '0;
    fp_wr_en  = '0;
    fp_wr_addr = '0;
    fp_wr_data = '0;
    #0.2;
  endtask

  // 读一个 int preg（经 group0 src0）
  task automatic read_int(input logic [PREG_W-1:0] addr, output logic [63:0] data);
    rd_en = 7'b000_0001;
    rd_addr[0][0] = addr;
    rd_addr[0][1] = '0;
    #0.2;
    data = rd_data[0][0];
  endtask

  initial begin
    idle_all();

    // ===================================================================
    // T1 ALU 四端口 → WB 包（字段全检）
    // ===================================================================
    @(negedge clk);
    alu_valid = 4'b1111;
    alu_op[0] = ALU_ADD;
    alu_a[0]  = 64'd100;
    alu_b[0]  = 64'd23;
    alu_dst[0] = PREG_W'(11);
    alu_rob[0] = 8'd1;

    alu_op[1] = ALU_SLL;
    alu_a[1]  = 64'd1;
    alu_b[1]  = 64'd63;
    alu_dst[1] = PREG_W'(12);
    alu_rob[1] = 8'd2;

    alu_op[2] = ALU_SLT;
    alu_a[2]  = 64'hFFFF_FFFF_FFFF_FFFF;
    alu_b[2]  = 64'd0;
    alu_dst[2] = PREG_W'(13);
    alu_rob[2] = 8'd3;

    alu_op[3] = ALU_SUBW;
    alu_a[3]  = 64'h0000_0000_8000_0000;
    alu_b[3]  = 64'd1;
    alu_dst[3] = PREG_W'(14);
    alu_rob[3] = 8'd4;
    #0.2;

    chk(wb[0].valid == 1'b1 && wb[0].data == 64'd123, "T1 w0 add");
    chk(wb[0].dst_preg == PREG_W'(11) && wb[0].rob_tag == 8'd1, "T1 w0 tag");
    chk(wb[0].is_fp == 1'b0 && wb[0].fflags == 5'd0, "T1 w0 int/fflags");
    chk(wb[0].exception == 1'b0 && wb[0].exc_cause == EXC_NONE, "T1 w0 no exc");
    chk(wb[1].data == 64'h8000_0000_0000_0000, "T1 w1 sll 63");
    chk(wb[2].data == 64'd1, "T1 w2 slt -1<0");
    chk(wb[3].data == 64'h0000_0000_7FFF_FFFF, "T1 w3 subw");

    // 边沿写 PRF：下一拍读回
    @(posedge clk);
    @(negedge clk);
    alu_valid = '0;
    #0.2;
    read_int(PREG_W'(11), ra);
    chk(ra == 64'd123, "T1 w0 written to PRF");
    read_int(PREG_W'(12), ra);
    chk(ra == 64'h8000_0000_0000_0000, "T1 w1 written to PRF");
    read_int(PREG_W'(13), ra);
    chk(ra == 64'd1, "T1 w2 written to PRF");
    read_int(PREG_W'(14), ra);
    chk(ra == 64'h0000_0000_7FFF_FFFF, "T1 w3 written to PRF");

    // ===================================================================
    // T2 flush 门控：> flush_tag 取消，<= 保留
    // ===================================================================
    // 预置 20..23 为哨兵：被 kill 的 lane 必须保持哨兵值（阵列无复位，
    // 不能靠"读到 0"判断未写入）。
    @(negedge clk);
    idle_all();
    alu_valid = 4'b0011;
    alu_op[0]  = ALU_ADD;
    alu_a[0]   = 64'hC0DE_0000_0000_0016;
    alu_dst[0] = PREG_W'(22);
    alu_op[1]  = ALU_ADD;
    alu_a[1]   = 64'hC0DE_0000_0000_0017;
    alu_dst[1] = PREG_W'(23);
    mdu_wb_valid = 1'b1;
    mdu_wb.valid    = 1'b1;
    mdu_wb.dst_preg = PREG_W'(20);
    mdu_wb.data     = 64'hC0DE_0000_0000_0014;
    mdu_wb.rob_tag  = 8'd18;
    lsu_wb_valid = 1'b1;
    lsu_wb.valid    = 1'b1;
    lsu_wb.dst_preg = PREG_W'(21);
    lsu_wb.data     = 64'hC0DE_0000_0000_0015;
    lsu_wb.rob_tag  = 8'd19;
    @(posedge clk);

    @(negedge clk);
    idle_all();
    alu_valid = 4'b1111;
    for (int g = 0; g < 4; g++) begin
      alu_op[g]  = ALU_ADD;
      alu_a[g]   = 64'd1000 + 64'(g);
      alu_b[g]   = 64'd0;
      alu_dst[g] = PREG_W'(20 + g);
    end
    alu_rob[0] = 8'd19;   // older -> 保留
    alu_rob[1] = 8'd20;   // 等于 flush_tag -> 保留
    alu_rob[2] = 8'd21;   // younger -> 取消
    alu_rob[3] = 8'd120;  // younger（模差 +100，仍在 ROB 窗口内）-> 取消
    flush     = 1'b1;
    flush_tag = 8'd20;
    #0.2;
    chk(wb[0].valid == 1'b1, "T2 older survives flush");
    chk(wb[1].valid == 1'b1, "T2 equal tag survives flush");
    chk(wb[2].valid == 1'b0, "T2 younger killed");
    chk(wb[3].valid == 1'b0, "T2 far younger (in-window) killed");
    chk(bypass_valid[2] == 1'b0 && bypass_valid[3] == 1'b0,
        "T2 killed lanes suppress bypass");

    @(posedge clk);
    @(negedge clk);
    idle_all();
    read_int(PREG_W'(20), ra);
    chk(ra == 64'd1000, "T2 older wrote PRF");
    read_int(PREG_W'(21), ra);
    chk(ra == 64'd1001, "T2 equal-tag lane wrote PRF");
    read_int(PREG_W'(22), ra);
    chk(ra == 64'hC0DE_0000_0000_0016, "T2 killed lane kept sentinel");
    read_int(PREG_W'(23), ra);
    chk(ra == 64'hC0DE_0000_0000_0017, "T2 far-killed lane kept sentinel");

    // ===================================================================
    // T2b flush 门控跨 255→0 回绕（wrap-safe 年龄序）
    // ===================================================================
    // 预置 24..29 为哨兵。
    @(negedge clk);
    idle_all();
    alu_valid  = 4'b1111;
    for (int g = 0; g < 4; g++) begin
      alu_op[g]  = ALU_ADD;
      alu_a[g]   = 64'hC0DE_0000_0000_0100 + 64'(g);
      alu_b[g]   = 64'd0;
      alu_dst[g] = PREG_W'(24 + g);
      alu_rob[g] = 8'd240 + 8'(g);
    end
    mdu_wb_valid = 1'b1;
    mdu_wb.valid    = 1'b1;
    mdu_wb.dst_preg = PREG_W'(28);
    mdu_wb.data     = 64'hC0DE_0000_0000_0104;
    mdu_wb.rob_tag  = 8'd244;
    lsu_wb_valid = 1'b1;
    lsu_wb.valid    = 1'b1;
    lsu_wb.dst_preg = PREG_W'(29);
    lsu_wb.data     = 64'hC0DE_0000_0000_0105;
    lsu_wb.rob_tag  = 8'd245;
    @(posedge clk);

    @(negedge clk);
    idle_all();
    // flush_tag = 250：环上顺序 …248,249,250,251,…255,0,…5…
    //   tag 248 → 模差 -2  → 更老 → 保留
    //   tag 250 → 模差  0  → 相等 → 保留
    //   tag 251 → 模差 +1  → 更年轻 → 取消
    //   tag   5 → 模差 +11 → 更年轻（跨回绕）→ 取消；裸无符号比较会判成保留
    alu_valid = 4'b1111;
    for (int g = 0; g < 4; g++) begin
      alu_op[g]  = ALU_ADD;
      alu_a[g]   = 64'd7000 + 64'(g);
      alu_b[g]   = 64'd0;
    end
    alu_dst[0] = PREG_W'(24); alu_rob[0] = 8'd248;
    alu_dst[1] = PREG_W'(25); alu_rob[1] = 8'd250;
    alu_dst[2] = PREG_W'(26); alu_rob[2] = 8'd251;
    alu_dst[3] = PREG_W'(27); alu_rob[3] = 8'd5;
    mdu_wb_valid = 1'b1;
    mdu_wb.valid    = 1'b1;
    mdu_wb.dst_preg = PREG_W'(28);
    mdu_wb.data     = 64'h7777_0000_0000_0001;
    mdu_wb.rob_tag  = 8'd5;     // 跨回绕的 younger → 必须在 w4 被拦下
    lsu_wb_valid = 1'b1;
    lsu_wb.valid    = 1'b1;
    lsu_wb.dst_preg = PREG_W'(29);
    lsu_wb.data     = 64'h7777_0000_0000_0002;
    lsu_wb.rob_tag  = 8'd248;   // 更老 → w5 正常写
    flush     = 1'b1;
    flush_tag = 8'd250;
    #0.2;
    chk(wb[0].valid == 1'b1, "T2b tag 248 (older) survives wrap flush");
    chk(wb[1].valid == 1'b1, "T2b tag 250 (equal) survives wrap flush");
    chk(wb[2].valid == 1'b0, "T2b tag 251 (younger) killed");
    chk(wb[3].valid == 1'b0, "T2b tag 5 (younger across wrap) killed");
    chk(bypass_valid[4] == 1'b0, "T2b mdu w4 wb suppressed across wrap");
    chk(bypass_valid[5] == 1'b1 && bypass_data[5] == 64'h7777_0000_0000_0002,
        "T2b lsu w5 wb kept across wrap");

    @(posedge clk);
    @(negedge clk);
    idle_all();
    read_int(PREG_W'(24), ra);
    chk(ra == 64'd7000, "T2b older lane wrote PRF");
    read_int(PREG_W'(25), ra);
    chk(ra == 64'd7001, "T2b equal-tag lane wrote PRF");
    read_int(PREG_W'(26), ra);
    chk(ra == 64'hC0DE_0000_0000_0102, "T2b younger lane kept sentinel");
    read_int(PREG_W'(27), ra);
    chk(ra == 64'hC0DE_0000_0000_0103, "T2b wrapped-younger lane kept sentinel");
    read_int(PREG_W'(28), ra);
    chk(ra == 64'hC0DE_0000_0000_0104, "T2b w4 wrapped-younger kept sentinel");
    read_int(PREG_W'(29), ra);
    chk(ra == 64'h7777_0000_0000_0002, "T2b w5 older written");

    // ===================================================================
    // T3 外部写口 w4/w5 与 bypass 总线
    // ===================================================================
    @(negedge clk);
    idle_all();
    mdu_wb_valid = 1'b1;
    mdu_wb.valid    = 1'b1;
    mdu_wb.dst_preg = PREG_W'(30);
    mdu_wb.data     = 64'h4444_4444_4444_4444;
    mdu_wb.rob_tag  = 8'd50;
    lsu_wb_valid = 1'b1;
    lsu_wb.valid    = 1'b1;
    lsu_wb.dst_preg = PREG_W'(31);
    lsu_wb.data     = 64'h5555_5555_5555_5555;
    lsu_wb.rob_tag  = 8'd51;
    #0.2;
    chk(bypass_valid[4] == 1'b1 && bypass_preg[4] == PREG_W'(30), "T3 w4 bypass");
    chk(bypass_data[5] == 64'h5555_5555_5555_5555, "T3 w5 bypass data");

    @(posedge clk);
    @(negedge clk);
    idle_all();
    read_int(PREG_W'(30), ra);
    chk(ra == 64'h4444_4444_4444_4444, "T3 w4 written to PRF");
    read_int(PREG_W'(31), ra);
    chk(ra == 64'h5555_5555_5555_5555, "T3 w5 written to PRF");

    // ===================================================================
    // T4 x0 写抑制在块级成立
    // ===================================================================
    @(negedge clk);
    idle_all();
    alu_valid = 4'b0001;
    alu_op[0] = ALU_ADD;
    alu_a[0]  = 64'd5;
    alu_b[0]  = 64'd7;
    alu_dst[0] = '0;
    alu_rob[0] = 8'd60;
    #0.2;
    chk(wb[0].valid == 1'b1, "T4 x0 WB still completes");
    chk(bypass_valid[0] == 1'b0, "T4 x0 write suppressed");
    chk(dut.int_wr_en[0] == 1'b0, "T4 ALU dst=0 PRF write enable suppressed");
    @(posedge clk);
    @(negedge clk);
    idle_all();
    read_int('0, ra);
    chk(ra == 64'd0, "T4 x0 stays zero");

    // ---- T4b dst_preg==0 在 w4(MDU) / w5(LSU) 上也必须被抑制 --------------
    // （store / 无目的 op 的 dst_preg 都是 0；写进去会破坏 x0 恒零语义。）
    @(negedge clk);
    idle_all();
    mdu_wb_valid    = 1'b1;
    mdu_wb.valid    = 1'b1;
    mdu_wb.dst_preg = '0;
    mdu_wb.data     = 64'hDEAD_0000_0000_0004;
    mdu_wb.rob_tag  = 8'd61;
    lsu_wb_valid    = 1'b1;
    lsu_wb.valid    = 1'b1;
    lsu_wb.dst_preg = '0;
    lsu_wb.data     = 64'hDEAD_0000_0000_0005;
    lsu_wb.rob_tag  = 8'd62;
    #0.2;
    chk(dut.int_wr_en[4] == 1'b0, "T4b MDU dst=0 write enable suppressed");
    chk(dut.int_wr_en[5] == 1'b0, "T4b LSU dst=0 write enable suppressed");
    chk(bypass_valid[4] == 1'b0 && bypass_valid[5] == 1'b0,
        "T4b dst=0 not on bypass bus");
    // w4/w5 的完成包不进 wb_o（exec 只输出 w0..w3）；core_top 直接把 mdu_wb/
    // lsu_wb_pkt 送 wb_arb/ROB，故 retire 不受 int_wr_en 门控影响。
    @(posedge clk);
    @(negedge clk);
    idle_all();
    read_int('0, ra);
    chk(ra == 64'd0, "T4b x0 stays zero after w4/w5 dst=0 writes");

    // ===================================================================
    // T5 分支：最老 mispredict 仲裁 + 异常透传
    // ===================================================================
    @(negedge clk);
    idle_all();
    br_valid = 2'b11;
    // lane0：beq not taken 但预测 taken -> misp，tag=200
    br_op[0]    = BR_BEQ;
    br_a[0]     = 64'd1;
    br_b[0]     = 64'd2;
    br_pc[0]    = 39'h0000_0000_1000;
    br_imm[0]   = 64'd8;
    br_pred_taken[0]  = 1'b1;
    br_pred_target[0] = 39'h0000_0000_1008;
    br_id[0]    = 2'd1;
    br_rob[0]   = 8'd200;
    // lane1：jal 正确预测 -> 无 misp，tag=5
    br_op[1]    = BR_JAL;
    br_pc[1]    = 39'h0000_0000_2000;
    br_imm[1]   = 64'd16;
    br_pred_taken[1]  = 1'b1;
    br_pred_target[1] = 39'h0000_0000_2010;
    br_id[1]    = 2'd2;
    br_rob[1]   = 8'd190;
    #0.2;
    chk(br_misp[0] == 1'b1 && br_misp[1] == 1'b0, "T5 misp per lane");
    chk(redirect_valid == 1'b1, "T5 redirect raised");
    // 预测 taken、实际 not-taken ⇒ 恢复点是顺序后继 pc+len（不是分支目标）
    chk(redirect_pc == 39'h0000_0000_1004, "T5 not-taken misp redirects to pc+len lane0");
    chk(redirect_br_id == 2'd1 && redirect_rob == 8'd200, "T5 redirect tags lane0");

    // lane1 也 misp 且更老（模差 190-200 = -10）⇒ lane1 胜
    br_op[1]   = BR_BNE;
    br_a[1]    = 64'd3;
    br_b[1]    = 64'd3;
    br_pc[1]   = 39'h0000_0000_2000;
    br_imm[1]  = 64'd32;
    br_pred_taken[1]  = 1'b1;
    br_pred_target[1] = 39'h0000_0000_2020;
    #0.2;
    chk(br_misp[0] == 1'b1 && br_misp[1] == 1'b1, "T5 both lanes misp");
    chk(redirect_rob == 8'd190, "T5 oldest (lane1) wins");
    chk(redirect_pc == 39'h0000_0000_2004, "T5 lane1 not-taken misp -> pc+len");
    chk(redirect_br_id == 2'd2, "T5 lane1 br_id");

    // 跨回绕仲裁：lane0 tag=5（更年轻），lane1 tag=250（更老，模差 -11）⇒ lane1 胜
    br_rob[0] = 8'd5;
    br_rob[1] = 8'd250;
    #0.2;
    chk(redirect_valid == 1'b1 && redirect_rob == 8'd250,
        "T5 wrap: older lane1 (250) beats lane0 (5)");
    br_rob[0] = 8'd200;
    br_rob[1] = 8'd190;
    #0.2;

    // 仅 lane0 misp
    br_op[1]   = BR_JAL;
    br_pred_taken[1]  = 1'b1;
    br_pred_target[1] = 39'h0000_0000_2010;
    br_imm[1]  = 64'd16;
    #0.2;
    chk(redirect_rob == 8'd200 && redirect_pc == 39'h0000_0000_1004,
        "T5 only lane0 misp -> pc+len");

    // 都不 misp
    br_pred_taken[0] = 1'b0;
    #0.2;
    chk(redirect_valid == 1'b0, "T5 no redirect when no misp");

    // JALR bit1=1：IALIGN=16（本核 misa.C=1）下合法，不产生异常
    @(negedge clk);
    idle_all();
    br_valid = 2'b01;
    br_op[0] = BR_JALR;
    br_a[0]  = 64'h2;
    br_pc[0] = 39'h0000_0000_1000;
    br_imm[0] = '0;
    br_pred_taken[0]  = 1'b1;
    br_pred_target[0] = 39'h0000_0000_0002;
    #0.2;
    chk(br_taken[0] == 1'b1, "T5 jalr taken");
    chk(br_exc_valid[0] == 1'b0, "T5 jalr bit1 no exc (IALIGN=16)");
    chk(br_target[0] == 39'h0000_0000_0002, "T5 jalr target keeps bit1");
    chk(redirect_valid == 1'b0, "T5 correctly predicted jalr, no redirect");

    // 方向两侧的恢复点必须分开（I-30）：taken 的 mispredict 恢复到**分支目标**，
    // not-taken 的 mispredict 恢复到**顺序后继** pc+len（含 RVC len=2）。
    br_op[0] = BR_BEQ;
    br_a[0]  = 64'd5;
    br_b[0]  = 64'd5;                    // taken
    br_pc[0] = 39'h0000_0000_4000;
    br_imm[0]= 64'd32;                   // -> 0x4020
    br_pred_taken[0]  = 1'b0;            // 预测 not-taken ⇒ misp
    br_pred_target[0] = '0;
    br_len[0] = 3'd4;
    #0.2;
    chk(redirect_valid == 1'b1 && redirect_pc == 39'h0000_0000_4020,
        "T5 taken-but-predicted-not-taken redirects to branch target");

    br_b[0]  = 64'd6;                    // not taken
    br_pred_taken[0]  = 1'b1;            // 预测 taken ⇒ misp
    br_pred_target[0] = 39'h0000_0000_4020;
    br_len[0] = 3'd2;                    // RVC：顺序后继 = pc + 2
    #0.2;
    chk(redirect_valid == 1'b1 && redirect_pc == 39'h0000_0000_4002,
        "T5 not-taken RVC misp redirects to pc+2");
    br_len[0] = 3'd4;

    // ===================================================================
    // T5b 分支写回包：完成项 + 链接值 + 异常 + flush 门控
    //   （没有完成项 → ROB 头永远不完成；没有链接值 → jal 的 rd 永远没人写）
    // ===================================================================
    @(negedge clk);
    idle_all();
    // (a) 条件分支：dst=0 → 不给 PRF 写，但必须给 ROB 一个完成项
    br_valid = 2'b01;
    br_op[0] = BR_BEQ;
    br_a[0]  = 64'd5;
    br_b[0]  = 64'd5;
    br_pc[0] = 39'h0000_0000_3000;
    br_imm[0]= 64'd16;
    br_pred_taken[0]  = 1'b1;
    br_pred_target[0] = 39'h0000_0000_3010;
    br_rob[0]= 8'd200;
    br_dst[0] = '0;
    br_len[0] = 3'd4;
    #0.2;
    chk(wb[3].valid == 1'b1 && wb[3].rob_tag == 8'd200,
        "T5b conditional branch still completes in ROB");
    chk(dut.int_wr_en[3] == 1'b0, "T5b conditional branch writes no PRF preg");
    chk(wb[3].data == 64'h0000_0000_3004, "T5b completion data = pc + 4");

    // (b) RVC jal：链接值 = pc + 2，写 rd=7
    br_op[0] = BR_JAL;
    br_pc[0] = 39'h0000_0000_3000;
    br_imm[0]= 64'd32;
    br_pred_taken[0]  = 1'b1;
    br_pred_target[0] = 39'h0000_0000_3020;
    br_rob[0]= 8'd201;
    br_dst[0] = PREG_W'(9'd7);
    br_len[0] = 3'd2;
    #0.2;
    chk(dut.int_wr_en[3] == 1'b1 && dut.int_wr_addr[3] == PREG_W'(9'd7),
        "T5b RVC jal writes its link register");
    chk(wb[3].data == 64'h0000_0000_3002, "T5b RVC jal link = pc + 2");
    chk(wb[3].valid == 1'b1 && wb[3].rob_tag == 8'd201, "T5b jal completion tag");

    // (c) 常规 jal：链接值 = pc + 4，写 rd=8
    br_pc[0] = 39'h0000_0000_4000;
    br_rob[0]= 8'd202;
    br_dst[0] = PREG_W'(9'd8);
    br_len[0] = 3'd4;
    #0.2;
    chk(dut.int_wr_en[3] == 1'b1 && dut.int_wr_addr[3] == PREG_W'(9'd8),
        "T5b jal writes its link register");
    chk(wb[3].data == 64'h0000_0000_4004, "T5b jal link = pc + 4");
    @(posedge clk);
    @(negedge clk);

    // (d) jalr 目标 bit1=1（IALIGN=16 合法）：正常完成项 + 写链接值，不带异常
    idle_all();
    br_valid = 2'b01;
    br_op[0] = BR_JALR;
    br_a[0]  = 64'h2;
    br_pc[0] = 39'h0000_0000_5000;
    br_rob[0]= 8'd203;
    br_dst[0]= PREG_W'(9'd9);
    br_len[0]= 3'd4;
    #0.2;
    chk(br_exc_valid[0] == 1'b0, "T5b jalr bit1 legal, no exc");
    chk(wb[3].valid == 1'b1 && wb[3].exception == 1'b0 && wb[3].rob_tag == 8'd203,
        "T5b jalr completion without exception");
    chk(dut.int_wr_en[3] == 1'b1 && dut.int_wr_addr[3] == PREG_W'(9'd9),
        "T5b jalr writes its link preg");
    chk(wb[3].data == 64'h0000_0000_5004, "T5b jalr link = pc + 4");

    // (e) flush 门控：只有**比 flush 点年轻**的分支被取消
    idle_all();
    br_valid = 2'b01;
    br_op[0] = BR_JAL;
    br_pc[0] = 39'h0000_0000_6000;
    br_pred_taken[0]  = 1'b1;
    br_pred_target[0] = 39'h0000_0000_6020;
    br_rob[0]= 8'd210;
    br_dst[0]= PREG_W'(9'd10);
    br_len[0]= 3'd4;
    flush_tag = 8'd200;        // 分支比 flush 点年轻 → 取消
    flush     = 1'b1;
    #0.2;
    chk(dut.int_wr_en[3] == 1'b0 && wb[3].valid == 1'b0,
        "T5b younger-than-flush branch cancelled");
    flush_tag = 8'd220;        // 分支比 flush 点老 → 保留
    #0.2;
    chk(dut.int_wr_en[3] == 1'b1 && wb[3].valid == 1'b1 &&
        wb[3].data == 64'h0000_0000_6004,
        "T5b older-than-flush branch keeps its link write");
    flush_tag = 8'd210;        // 分支自身触发重定向：tag 相等 → 必须保留
    #0.2;
    chk(dut.int_wr_en[3] == 1'b1 && wb[3].valid == 1'b1,
        "T5b resolving branch (tag == flush_tag) still completes");
    flush = 1'b0;
    idle_all();
    #0.2;

    // ===================================================================
    // T6 AGU 透传
    // ===================================================================
    @(negedge clk);
    idle_all();
    agu_valid = 2'b11;
    agu_base[0]   = 64'h0FF8;
    agu_offset[0] = 64'd0;
    agu_size[0]   = MEM_D;
    agu_is_store[0] = 1'b0;
    agu_base[1]   = 64'h2000;
    agu_offset[1] = 64'hFFC;
    agu_size[1]   = MEM_D;
    agu_is_store[1] = 1'b1;
    #0.2;
    chk(agu_addr_valid == 2'b11, "T6 agu valid");
    chk(agu_vaddr[0] == 39'h0FF8 && agu_cross4k[0] == 1'b0,
        "T6 lane0 fits page");
    chk(agu_vaddr[1] == 39'h2FFC && agu_cross4k[1] == 1'b1,
        "T6 lane1 crosses page");
    chk(agu_misaligned[1] == 1'b1, "T6 lane1 misaligned");
    chk(agu_is_store_o == 2'b10, "T6 is_store passthrough");

    // ===================================================================
    // T7 全部双源读组（PRF_RD_GROUPS 组）连通（两拍写 100..111，共 12 个 preg）
    // ===================================================================
    @(negedge clk);
    idle_all();
    alu_valid    = 4'b1111;
    mdu_wb_valid = 1'b1;
    lsu_wb_valid = 1'b1;
    for (int g = 0; g < 4; g++) begin
      alu_op[g]  = ALU_ADD;
      alu_a[g]   = 64'hB000_0000_0000_0000 + 64'(100 + g);
      alu_b[g]   = 64'd0;
      alu_dst[g] = PREG_W'(100 + g);
    end
    mdu_wb.valid    = 1'b1;
    mdu_wb.dst_preg = PREG_W'(104);
    mdu_wb.data     = 64'hB000_0000_0000_0000 + 64'd104;
    mdu_wb.rob_tag  = 8'd70;
    lsu_wb.valid    = 1'b1;
    lsu_wb.dst_preg = PREG_W'(105);
    lsu_wb.data     = 64'hB000_0000_0000_0000 + 64'd105;
    lsu_wb.rob_tag  = 8'd71;
    @(posedge clk);

    @(negedge clk);
    for (int g = 0; g < 4; g++) begin
      alu_a[g]   = 64'hB000_0000_0000_0000 + 64'(106 + g);
      alu_dst[g] = PREG_W'(106 + g);
    end
    mdu_wb.dst_preg = PREG_W'(110);
    mdu_wb.data     = 64'hB000_0000_0000_0000 + 64'd110;
    mdu_wb.rob_tag  = 8'd72;
    lsu_wb.dst_preg = PREG_W'(111);
    lsu_wb.data     = 64'hB000_0000_0000_0000 + 64'd111;
    lsu_wb.rob_tag  = 8'd73;
    @(posedge clk);

    @(negedge clk);
    alu_valid    = '0;
    mdu_wb_valid = 1'b0;
    lsu_wb_valid = 1'b0;
    rd_en        = '1;   // 全部读组（PRF_RD_GROUPS 组，含 P5 整数源的 rp7）
    for (int g = 0; g < PRF_RD_GROUPS; g++) begin
      rd_addr[g][0] = PREG_W'(100 + ((2*g) % 12));
      rd_addr[g][1] = PREG_W'(100 + ((2*g + 1) % 12));
    end
    #0.2;
    for (int g = 0; g < PRF_RD_GROUPS; g++) begin
      for (int s = 0; s < 2; s++) begin
        chk(rd_data[g][s] == 64'hB000_0000_0000_0000 + 64'(rd_addr[g][s]),
            $sformatf("T7 group%0d src%0d preg%0d", g, s, rd_addr[g][s]));
      end
    end

    // ===================================================================
    // T8 fp 2R2W 连通
    // ===================================================================
    @(negedge clk);
    idle_all();
    fp_wr_en[0]   = 1'b1;
    fp_wr_addr[0] = 8'd3;
    fp_wr_data[0] = 64'hDEAD_0000_0000_0003;
    fp_wr_en[1]   = 1'b1;
    fp_wr_addr[1] = 8'd4;
    fp_wr_data[1] = 64'hDEAD_0000_0000_0004;
    @(posedge clk);
    @(negedge clk);
    idle_all();
    fp_rd_en = 2'b11;
    fp_rd_addr[0] = 8'd3;
    fp_rd_addr[1] = 8'd4;
    #0.2;
    chk(fp_rd_data[0] == 64'hDEAD_0000_0000_0003, "T8 fp read port0");
    chk(fp_rd_data[1] == 64'hDEAD_0000_0000_0004, "T8 fp read port1");
    chk(fp_bypass_valid == 2'b00, "T8 fp bypass idle");

    // ===================================================================
    // T9 I-206：非 canonical 取指目标 → w3 带 EXC_INST_PAGE_FAULT
    //    （exec_top 只把 lane0 的异常装进 w3；lane1 恒无分支，见模块内断言）
    //    参考模型把该 fault 归到**目标取指**（跳转指令本身已完成）⇒ 链接寄存器
    //    **照常写**（PRF 写使能 + dst_preg 都保留），epc 由 exc_epc_from_tval
    //    指示取 {exc_tval_hi, exc_tval}。
    // ===================================================================
    @(negedge clk);
    idle_all();
    br_valid[0]      = 1'b1;
    br_op[0]         = BR_JALR;
    br_a[0]          = 64'h8000_0001_4080_2000;   // ACT Sv_sv39_canonical_* 的 va
    br_imm[0]        = 64'd0;
    br_pc[0]         = 39'h0000_0000_1000;
    br_pred_taken[0] = 1'b1;
    br_pred_target[0]= 39'h0;
    br_dst[0]        = PREG_W'(77);
    br_rob[0]        = 8'd10;
    br_len[0]        = 3'd4;
    #0.2;
    chk(br_exc_valid[0] == 1'b1, "T9 br exc_valid");
    chk(wb[3].valid == 1'b1 && wb[3].exception == 1'b1, "T9 w3 valid+exception");
    chk(wb[3].exc_cause == EXC_INST_PAGE_FAULT, "T9 w3 cause=12");
    chk(wb[3].exc_tval == 39'h01_4080_2000, "T9 w3 tval low39");
    chk(wb[3].dst_preg == PREG_W'(77), "T9 w3 dst kept (jump completes, ra written)");
    chk(dut.int_wr_en[3] == 1'b1 && dut.int_wr_addr[3] == PREG_W'(77),
        "T9 w3 PRF link write enabled");
    chk(wb[3].exc_epc_from_tval == 1'b1, "T9 w3 epc from tval (fault on target fetch)");
    chk(wb[3].exc_tval_hi == 25'h100_0000, "T9 w3 tval hi = target[63:39]");

    // 同一目标但 canonical（高半区下界）⇒ 无异常、链接值照常写
    @(negedge clk);
    idle_all();
    br_valid[0]      = 1'b1;
    br_op[0]         = BR_JALR;
    br_a[0]          = 64'hFFFF_FFC0_0000_0000;
    br_imm[0]        = 64'd0;
    br_pc[0]         = 39'h0000_0000_1000;
    br_pred_taken[0] = 1'b1;
    br_pred_target[0]= 39'h40_0000_0000;
    br_dst[0]        = PREG_W'(78);
    br_rob[0]        = 8'd11;
    br_len[0]        = 3'd4;
    #0.2;
    chk(br_exc_valid[0] == 1'b0, "T9b canonical: no exc");
    chk(br_misp[0] == 1'b0, "T9b canonical: no misp");
    chk(wb[3].dst_preg == PREG_W'(78), "T9b canonical: link dst kept");

    @(negedge clk);
    idle_all();

    // --- T10：MULW4 断言自检（I-8 前递互斥判据）--------------------------
    // 2026-12-01 把该断言从 always_comb 改为 @(posedge) 采样（VCS 参考 TB 19 修复）。
    // 这里直接验判据本身：同拍双源必须判非法（否则改采样会掩盖真双生产者），
    // 单源/无源必须判合法。
    chk(dut.mulw4_hits_ok(1'b1, 1'b0, 1'b1) == 1'b0, "T10 mulw4_hits_ok flags e2+w5");
    chk(dut.mulw4_hits_ok(1'b1, 1'b1, 1'b0) == 1'b0, "T10 mulw4_hits_ok flags e2+w4");
    chk(dut.mulw4_hits_ok(1'b0, 1'b1, 1'b1) == 1'b0, "T10 mulw4_hits_ok flags w4+w5");
    chk(dut.mulw4_hits_ok(1'b1, 1'b0, 1'b0) == 1'b1, "T10 mulw4_hits_ok allows single e2");
    chk(dut.mulw4_hits_ok(1'b0, 1'b0, 1'b0) == 1'b1, "T10 mulw4_hits_ok allows none");

    $display("TB exec_top: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_exec_top");
    else             $display("FAILED tb_exec_top");
    $finish;
  end

endmodule
