// tb_decode.sv — openpif_decode 单元测试（定向语料 + Go/ISS 交叉语料）
//
// 两段激励，同一比较器：
//   1. directed_vectors.txt：手写/由 temp/gen_directed.py 生成的定向语料，覆盖
//      RV64GC（含 F/D/Zfh）、Zba/Zbb/Zbc/Zbs/Zicond、全部 C.*、AMO/LR/SC、
//      SYSTEM/SFENCE/SINVAL/DRET、CBO/FENCE 家族与非法编码。期望值来自一份
//      独立实现（ISA 手册口径），与 RTL 不是同一份代码。
//   2. build/crosscheck.txt：`gen_crosscheck.go` 用 models/model_v2/isa 的 Go ISS 译码器
//      生成的 4400+ 向量；rd/rs1/rs2/imm/class/mem/amo/csr 以 ISS 为准。
//      该文件只在 go 可用时生成，缺失即跳过（run.sh 会打印提示）。
//
// 每行 42 个 token（`#` 之后是助记符注释）：
//   inst fu valid rd rs1 rs2 imm imm_chk is_load is_store mem_size mem_unsigned
//   amo_op amo_aq amo_rl csr_addr csr_op is_branch is_indirect is_call is_ret
//   btype fp_rm rvc len serializing is_wfi is_ebreak is_dret is_cmo cbo_op
//   fence_i fence_tso lat_class pred_lat
//   alu_op alu_b_sel br_op mdu_op fp_op fp_fmt dst_fmt
// 后 7 列是执行期操作选择子（编码见 openpif_types_pkg 的 UOP_* 表）。
// ISS 交叉语料仍是 35 列（ISS 不暴露微操作选择子），此时跳过选择子比较。
//
// 结构检查（第二段）：6 lane 并行独立性、dec_valid_o 前缀透传、ready 直通、
// uop_cnt/ftq_id 透传、预译码提示（is_call/is_ret 补充判定）与 pred_mismatch。
//
// @spec-ref spec/design/microarch/frontend.md §7 / §10 / §12
// @spec-ref spec/design/microarch/interface.md §4（uop_t 契约）

`timescale 1ns/1ps

// 期望值都是精确值，chke() 的 64 bit 形参只为统一比较/打印；隐式扩位安全。
/* verilator lint_off WIDTHEXPAND */
module tb_decode
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_decode_pkg::*;
;

  // ---------------------------------------------------------------- DUT
  logic [CORE_WIDTH-1:0]           dec_valid_i;
  logic [CORE_WIDTH-1:0][VA_W-1:0] dec_pc_i;
  logic [CORE_WIDTH-1:0][31:0]     dec_inst_i;
  logic [CORE_WIDTH-1:0][1:0]      dec_len_i;
  logic [CORE_WIDTH-1:0][1:0]      dec_uop_cnt_i;
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0] dec_ftq_id_i;
  logic [CORE_WIDTH-1:0][5:0]      dec_pred_i;
  logic [CORE_WIDTH-1:0]           dec_exc_valid_i;
  logic [CORE_WIDTH-1:0][4:0]      dec_exc_cause_i;
  logic [CORE_WIDTH-1:0]           dec_exc_p2_i = '0;   // I-230：mtval = pc+2
  logic                            dec_ready_i;
  logic                            dec_ready_o;
  logic [CORE_WIDTH-1:0]           dec_valid_o;
  uop_t [CORE_WIDTH-1:0]           dec_uop_o;
  logic [CORE_WIDTH-1:0]           dec_pred_mismatch_o;
  // 厂商门控（I-130）：静态 CSR 位，默认 (ee=1, cop=0) = 复位值「厂商扩展开、协处理器关」
  logic                            xuante_ee;
  logic                            copin_ee;
  // fcsr.frm（I-150）：默认 RNE(0)；I-150 段里翻成保留值做负向
  logic [2:0]                      tb_frm;

  openpif_decode dut (
      .dec_valid_i          (dec_valid_i),
      .dec_pc_i             (dec_pc_i),
      .dec_inst_i           (dec_inst_i),
      .dec_len_i            (dec_len_i),
      .dec_uop_cnt_i        (dec_uop_cnt_i),
      .dec_ftq_id_i         (dec_ftq_id_i),
      .dec_pred_i           (dec_pred_i),
      .dec_exc_valid_i      (dec_exc_valid_i),
      .dec_exc_cause_i      (dec_exc_cause_i),
      .dec_exc_p2_i         (dec_exc_p2_i),
      .dec_ready_i          (dec_ready_i),
      .dec_ready_o          (dec_ready_o),
      .dec_valid_o          (dec_valid_o),
      .dec_uop_o            (dec_uop_o),
      .dec_pred_mismatch_o  (dec_pred_mismatch_o),
      .cust_isa_ee_i      (xuante_ee),
      .copin_ste_ee_i       (copin_ee),
      .frm_i                (tb_frm)
  );

  // ------------------------------------------------- D1 DUT（长度译码/边界）
  // frontend.md §2 的 `openpif_dec_ilen` 是独立模块（`D1` 长度译码 + 6 条边界聚合），
  // decode 内部只消费它的 ilen/rvc；这里直接例化，逐项核对它的判长与两个检查位。
  logic [CORE_WIDTH-1:0]               d1_valid;
  logic [CORE_WIDTH-1:0][VA_W-1:0]     d1_pc;
  logic [CORE_WIDTH-1:0][31:0]         d1_inst;
  logic [CORE_WIDTH-1:0]               d1_exc;
  logic [CORE_WIDTH-1:0][1:0]          d1_len_up;
  logic [CORE_WIDTH-1:0]               d1_ptaken;
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0] d1_ftq;
  logic [CORE_WIDTH-1:0][1:0]          d1_ilen;
  logic [CORE_WIDTH-1:0]               d1_rvc;
  logic [CORE_WIDTH-1:0]               d1_len_err;
  logic [CORE_WIDTH-1:0]               d1_gap;

  openpif_dec_ilen u_d1 (
      .valid_i      (d1_valid),
      .pc_i         (d1_pc),
      .inst_i       (d1_inst),
      .exc_valid_i  (d1_exc),
      .len_up_i     (d1_len_up),
      .pred_taken_i (d1_ptaken),
      .ftq_id_i     (d1_ftq),
      .ilen_o       (d1_ilen),
      .rvc_o        (d1_rvc),
      .len_err_o    (d1_len_err),
      .gap_o        (d1_gap)
  );

  // ------------------------------------------------------------- 计分
  int npass, nfail, nvec, nfail_print;
  string LINE;
  int    IDX;

  task automatic chk(input logic cond, input string what);
    if (cond) begin
      npass++;
    end else begin
      nfail++;
      if (nfail_print < 200) begin
        nfail_print++;
        $display("FAIL [%0d] %s  << %s", IDX, what, LINE);
      end
    end
  endtask

  task automatic chke(input logic [63:0] got, input logic [63:0] exp,
                     input string what);
    if (got === exp) begin
      npass++;
    end else begin
      nfail++;
      if (nfail_print < 200) begin
        nfail_print++;
        $display("FAIL [%0d] %s: got 0x%0h exp 0x%0h  << %s", IDX, what, got,
                 exp, LINE);
      end
    end
  endtask

  // -------------------------------------------------------------- 激励
  // 只驱动 lane 0；其余 lane 置无效（结构检查里另外驱动 6 lane）。
  task automatic drive_lane0(input logic [31:0] inst, input logic [1:0] len,
                             input logic [5:0] pred, input logic [FTQ_ID_W-1:0] ftq,
                             input logic [1:0] uc, input logic exc,
                             input logic [4:0] cause);
    dec_valid_i   = 6'b000001;
    dec_pc_i[0]   = 39'h8000_0000;
    dec_inst_i[0] = inst;
    dec_len_i[0]  = len;
    dec_uop_cnt_i[0] = uc;
    dec_ftq_id_i[0]  = ftq;
    dec_pred_i[0]    = pred;
    for (int l = 1; l < CORE_WIDTH; l++) begin
      dec_inst_i[l]    = 32'h0000_0013;   // nop，valid=0
      dec_len_i[l]     = 2'd0;
      dec_uop_cnt_i[l] = 2'd1;
      dec_ftq_id_i[l]  = '0;
      dec_pred_i[l]    = 6'd0;
      dec_pc_i[l]      = 39'h0;
    end
    dec_exc_valid_i = '0;
    dec_exc_cause_i = '0;
    dec_exc_valid_i[0] = exc;
    dec_exc_cause_i[0] = cause;
    dec_ready_i = 1'b1;
    #1;
  endtask

  // ------------------------------------------------------- 期望值寄存器
  logic [31:0] e_inst;
  int          e_fu, e_val, e_rd, e_rs1, e_rs2, e_chk;
  longint unsigned e_imm;
  int          e_ld, e_st, e_sz, e_uns, e_amo, e_aq, e_rl;
  int          e_csra, e_csrop, e_br, e_ind, e_call, e_ret, e_bt, e_rm;
  int          e_rvc, e_len, e_ser, e_wfi, e_ebrk, e_dret, e_cmo, e_cbo;
  int          e_fi, e_tso, e_lat, e_pl;
  int          e_aluop, e_bsel, e_brop, e_mduop, e_fpop, e_fpfmt, e_dstfmt;
  int          e_sel;   // 1 = 本行带选择子列（定向语料），0 = ISS 交叉语料

  task automatic compare_lane0;
    uop_t u;
    u = dec_uop_o[0];
    chke(u.valid, 64'd1, "valid");
    chke(u.inst, e_inst, "inst");
    chke(u.len, e_len[1:0], "len");
    chke(u.rvc, e_rvc != 0, "rvc");
    chke(u.uop_cnt, 64'd1, "uop_cnt");
    chke(u.uop_idx, 64'd0, "uop_idx");
    chke(u.ftq_id, 64'd5, "ftq_id");
    chke(u.fu, e_fu[3:0], "fu");
    if (e_sel) begin
      chke(u.alu_op, e_aluop[5:0], "alu_op");
      chke(u.alu_b_sel, e_bsel != 0, "alu_b_sel");
      chke(u.br_op, e_brop[3:0], "br_op");
      chke(u.mdu_op, e_mduop[4:0], "mdu_op");
      chke(u.fp_op, e_fpop[4:0], "fp_op");
      chke(u.fp_fmt, e_fpfmt[1:0], "fp_fmt");
      chke(u.dst_fmt, e_dstfmt[1:0], "dst_fmt");
    end
    chke(u.imm, e_imm, "imm");
    chke(u.dst_arch[0], e_rd[4:0], "dst_arch[0] (rd)");
    chke(u.src_preg[0][4:0], e_rs1[4:0], "src_preg[0] (rs1)");
    chke(u.src_preg[1][4:0], e_rs2[4:0], "src_preg[1] (rs2)");
    // FMA 的第三源 rs3 由 decode 写入 src_preg[2]（I-10）；MAC/CMOV 的第三源是
    // **rd 的旧值**（I-129/I-132，架构号 = rd，`uses_src2=1`）；其余恒 0。
    if (u.fu == FU_FMA)   chke(u.src_preg[2][4:0], u.inst[31:27], "src_preg[2] (rs3)");
    else if (u.uses_src2) chke(u.src_preg[2][4:0], e_rd[4:0], "src_preg[2] (rd 旧值)");
    else                  chke(u.src_preg[2], 11'd0, "src_preg[2]");
    // I-129/I-132：`uses_src2` 只允许在 MAC/CMOV（mdu_op 16..23）上置 1 —— 该标位
    // 决定 rename 是否把 rd 旧值接进第三读口，误置会让普通指令白读一个口、
    // 漏置会让 MAC/CMOV 拿不到累加数/兜底值。
    chke(u.uses_src2, (e_mduop >= 16) && (e_mduop <= 23), "uses_src2");
    chke(u.is_load, e_ld != 0, "is_load");
    chke(u.is_store, e_st != 0, "is_store");
    chke(u.mem_size, e_sz[1:0], "mem_size");
    chke(u.mem_unsigned, e_uns != 0, "mem_unsigned");
    chke(u.amo_op, e_amo[4:0], "amo_op");
    chke(u.amo_aq, e_aq != 0, "amo_aq");
    chke(u.amo_rl, e_rl != 0, "amo_rl");
    chke(u.csr_addr, e_csra[11:0], "csr_addr");
    chke(u.csr_op, e_csrop[1:0], "csr_op");
    chke(u.is_branch, e_br != 0, "is_branch");
    chke(u.is_indirect, e_ind != 0, "is_indirect");
    chke(u.is_call, e_call != 0, "is_call");
    chke(u.is_ret, e_ret != 0, "is_ret");
    chke(u.btype, e_bt[2:0], "btype");
    chke(u.fp_rm, e_rm[2:0], "fp_rm");
    chke(u.serializing, e_ser != 0, "serializing");
    chke(u.is_wfi, e_wfi != 0, "is_wfi");
    chke(u.is_ebreak, e_ebrk != 0, "is_ebreak");
    chke(u.is_dret, e_dret != 0, "is_dret");
    chke(u.is_cmo, e_cmo != 0, "is_cmo");
    chke(u.cbo_op, e_cbo[2:0], "cbo_op");
    chke(u.fence_i, e_fi != 0, "fence_i");
    chke(u.fence_tso, e_tso != 0, "fence_tso");
    chke(u.lat_class, e_lat[2:0], "lat_class");
    chke(u.pred_lat, e_pl[3:0], "pred_lat");
    // 非法编码必须显式上报，不许静默 NOP
    if (e_val == 0) begin
      chke(u.exc_valid, 64'd1, "exc_valid on illegal encoding");
      chke(u.exc_cause, EXC_ILLEGAL, "exc_cause");
      chke(u.exc_tval, {{(VA_W-32){1'b0}}, e_inst}, "exc_tval");
      chke(u.fu, FU_NOP, "illegal uop fu must be FU_NOP");
      chke(u.imm, 64'd0, "illegal uop imm must be 0");
      chke(u.serializing, 64'd0, "illegal uop not serializing");
      chke(u.alu_op, UOP_ALU_ADD, "illegal uop alu_op default");
      chke(u.alu_b_sel, 1'b0, "illegal uop alu_b_sel default");
      chke(u.br_op, UOP_BR_NONE, "illegal uop br_op default");
      chke(u.mdu_op, UOP_MDU_MUL, "illegal uop mdu_op default");
      chke(u.fp_op, UOP_FP_ADD, "illegal uop fp_op default");
      chke(u.fp_fmt, UOP_FMT_D, "illegal uop fp_fmt default");
      chke(u.dst_fmt, UOP_FMT_D, "illegal uop dst_fmt default");
    end else begin
      chke(u.exc_valid, 64'd0, "exc_valid on legal encoding");
    end
    // 其余 lane 无有效输入 → 无输出
    for (int l = 1; l < CORE_WIDTH; l++) begin
      chke(dec_valid_o[l], 64'd0, "unused lane valid must be 0");
      chke(dec_uop_o[l].valid, 64'd0, "unused lane uop.valid must be 0");
    end
    chke(dec_ready_o, dec_ready_i, "dec_ready_o follows dec_ready_i");
  endtask

  task automatic run_vec_file(input string path);
    int fd, rc, nb;
    fd = $fopen(path, "r");
    if (fd == 0) begin
      $display("TB decode: skip %s (not found)", path);
      return;
    end
    nb = 0;
    while (!$feof(fd)) begin
      rc = $fgets(LINE, fd);
      if (rc == 0) break;
      if (LINE.len() == 0) continue;
      if (LINE.getc(0) == "#") continue;
      rc = $sscanf(LINE,
                   "%h %d %d %d %d %d %h %d %d %d %d %d %d %d %d %h %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d", e_inst, e_fu, e_val, e_rd, e_rs1, e_rs2,
                   e_imm, e_chk, e_ld, e_st, e_sz, e_uns, e_amo, e_aq, e_rl,
                   e_csra, e_csrop, e_br, e_ind, e_call, e_ret, e_bt, e_rm,
                   e_rvc, e_len, e_ser, e_wfi, e_ebrk, e_dret, e_cmo, e_cbo,
                   e_fi, e_tso, e_lat, e_pl,
                   e_aluop, e_bsel, e_brop, e_mduop, e_fpop, e_fpfmt, e_dstfmt);
      IDX++;
      if ((rc != 42) && (rc != 35)) begin
        nfail++;
        $display("FAIL [%0d] parse rc=%0d << %s", IDX, rc, LINE);
        continue;
      end
      e_sel = (rc == 42);
      drive_lane0(e_inst, e_len[1:0], 6'd0, 3'd5, 2'd1, 1'b0, 5'd0);
      compare_lane0();
      nvec++;
      nb++;
    end
    $fclose(fd);
    $display("TB decode: %s -> %0d vectors", path, nb);
  endtask

  // ------------------------------------------------------------- 主流程
  string p_directed, p_cross;
  initial begin
    npass = 0; nfail = 0; nvec = 0; IDX = 0; nfail_print = 0;
    dec_ready_i = 1'b1;
    // I-130：定向/交叉语料都在「厂商扩展开」下比对（复位值），负向 sweep 里再翻。
    xuante_ee   = 1'b1;
    copin_ee    = 1'b0;
    tb_frm      = 3'd0;   // I-150：默认 RNE（与 fcsr 复位值一致）
    dec_valid_i = '0;
    dec_pred_i  = '0;
    dec_exc_valid_i = '0;
    dec_exc_cause_i = '0;
    #1;

    if (!$value$plusargs("directed=%s", p_directed))
      p_directed = "directed_vectors.txt";
    if (!$value$plusargs("cross=%s", p_cross))
      p_cross = "build/crosscheck.txt";
    run_vec_file(p_directed);
    run_vec_file(p_cross);

    // ---- 结构检查 1：6 lane 并行，互不干扰 -----------------------------
    begin
      logic [31:0] i6 [6];
      i6[0] = 32'h00b50533;  // add  x10,x10,x11
      i6[1] = 32'h40350533;  // sub  x10,x10,x3
      i6[2] = 32'h02b50533;  // mul  x10,x10,x11
      i6[3] = 32'h02b54533;  // div  x10,x10,x11
      i6[4] = 32'h00053503;  // ld   x10,0(x10)
      i6[5] = 32'h00053423;  // sd   x0,8(x10)
      dec_valid_i = 6'b111111;
      for (int l = 0; l < CORE_WIDTH; l++) begin
        dec_pc_i[l]      = 39'h1000 + l;
        dec_inst_i[l]    = i6[l];
        dec_len_i[l]     = 2'd0;
        dec_uop_cnt_i[l] = 2'd1;
        dec_ftq_id_i[l]  = l[2:0];
        dec_pred_i[l]    = 6'd0;
      end
      dec_ready_i = 1'b0;
      LINE = "structural: 6 lanes";
      #1;
      IDX++;
      chk(dec_valid_o == 6'b111111, "6 lanes all valid");
      chk(dec_ready_o == 1'b0, "ready passthrough 0");
      for (int l = 0; l < CORE_WIDTH; l++)
        chk(dec_uop_o[l].pc[7:0] == 8'(l), "per-lane pc");
      chk(dec_uop_o[0].fu == FU_ALU, "lane0 fu ALU");
      chk(dec_uop_o[2].fu == FU_MUL, "lane2 fu MUL");
      chk(dec_uop_o[3].fu == FU_DIV, "lane3 fu DIV");
      chk(dec_uop_o[4].fu == FU_LSU && dec_uop_o[4].is_load, "lane4 load");
      chk(dec_uop_o[5].fu == FU_LSU && dec_uop_o[5].is_store, "lane5 store");
      chk(dec_uop_o[3].ftq_id == 3'd3, "lane3 ftq_id");
      // 稀疏 valid 也按位透传
      dec_valid_i = 6'b001010;
      #1;
      chk(dec_valid_o == 6'b001010, "sparse valid passthrough");
      chk(dec_uop_o[1].valid == 1'b1 && dec_uop_o[2].valid == 1'b0,
          "sparse valid per lane");
      dec_ready_i = 1'b1;
      #1;
      chk(dec_ready_o == 1'b1, "ready passthrough 1");
    end

    // ---- 结构检查 2：uop_cnt / ftq_id 透传 ------------------------------
    IDX++;
    LINE = "structural: uop_cnt";
    drive_lane0(32'h0005352f, 2'd0, 6'd0, 3'd7, 2'd2, 1'b0, 5'd0); // amoadd.w
    chk(dec_uop_o[0].uop_cnt == 2'd2, "uop_cnt passthrough 2");
    chk(dec_uop_o[0].ftq_id == 3'd7, "ftq_id passthrough 7");
    drive_lane0(32'h0005352f, 2'd0, 6'd0, 3'd7, 2'd0, 1'b0, 5'd0); // uop_cnt=0 -> 1
    chk(dec_uop_o[0].uop_cnt == 2'd1, "uop_cnt 0 normalised to 1");

    // ---- 结构检查 2b：操作选择子（OP vs OP-IMM / LUI / AUIPC / FP 格式）----
    // OP-IMM 的 B 口取立即数，OP 的 B 口取 rs2 —— core_top 之前把两者都接成
    // rd_data[1]，这一组直接锁住 alu_b_sel 与 alu_op。
    IDX++;
    LINE = "sel: addi x11,x10,-1";
    drive_lane0(32'hfff50593, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].alu_op == UOP_ALU_ADD && dec_uop_o[0].alu_b_sel == 1'b1,
        "addi -> ALU_ADD + imm B");
    IDX++;
    LINE = "sel: slli x11,x10,3";
    drive_lane0(32'h00351593, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].alu_op == UOP_ALU_SLL && dec_uop_o[0].alu_b_sel == 1'b1,
        "slli -> ALU_SLL + imm B");
    IDX++;
    LINE = "sel: add x11,x10,x12";
    drive_lane0(32'h00c505b3, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].alu_op == UOP_ALU_ADD && dec_uop_o[0].alu_b_sel == 1'b0,
        "add -> ALU_ADD + rs2 B");
    IDX++;
    LINE = "sel: lui x5,0x12345";
    drive_lane0(32'h123452b7, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].alu_op == UOP_ALU_LUI && dec_uop_o[0].alu_b_sel == 1'b1,
        "lui -> ALU_LUI + imm B");
    IDX++;
    LINE = "sel: auipc x5,0x800";
    drive_lane0(32'h00800297, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].alu_op == UOP_ALU_AUIPC && dec_uop_o[0].alu_b_sel == 1'b1,
        "auipc -> ALU_AUIPC + imm B");
    IDX++;
    LINE = "sel: bne x1,x2,+16";
    drive_lane0(32'h00209463, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].br_op == UOP_BR_BNE, "bne -> BR_BNE");
    IDX++;
    LINE = "sel: mulhsu";
    drive_lane0(32'h02c525b3, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].mdu_op == UOP_MDU_MULHSU, "mulhsu -> MDU_MULHSU");
    // F/D/Zfh 格式：core_top 之前把 fpu_req.fmt/dst_fmt 都接成 FMT_D。
    IDX++;
    LINE = "sel: fadd.s";
    drive_lane0(32'h007302d3, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].fp_op == UOP_FP_ADD &&
        dec_uop_o[0].fp_fmt == UOP_FMT_S && dec_uop_o[0].dst_fmt == UOP_FMT_S,
        "fadd.s -> FP_ADD + S/S");
    IDX++;
    LINE = "sel: fadd.d";
    drive_lane0(32'h027312d3, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].fp_op == UOP_FP_ADD &&
        dec_uop_o[0].fp_fmt == UOP_FMT_D && dec_uop_o[0].dst_fmt == UOP_FMT_D,
        "fadd.d -> FP_ADD + D/D");
    IDX++;
    LINE = "sel: fsub.h";
    drive_lane0(32'h0c7372d3, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].fp_op == UOP_FP_SUB &&
        dec_uop_o[0].fp_fmt == UOP_FMT_H && dec_uop_o[0].dst_fmt == UOP_FMT_H,
        "fsub.h -> FP_SUB + H/H");
    IDX++;
    LINE = "sel: fcvt.s.d";
    drive_lane0(32'h401302d3, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].fp_op == UOP_FP_CVT_FF &&
        dec_uop_o[0].fp_fmt == UOP_FMT_D && dec_uop_o[0].dst_fmt == UOP_FMT_S,
        "fcvt.s.d -> CVT_FF + src D/dst S");
    IDX++;
    LINE = "sel: flw (fp load width)";
    drive_lane0(32'h01862287, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].fp_fmt == UOP_FMT_S && dec_uop_o[0].dst_fmt == UOP_FMT_S,
        "flw -> fp_fmt S");
    IDX++;
    LINE = "sel: fsd (fp store width)";
    drive_lane0(32'hfe563027, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].fp_fmt == UOP_FMT_D && dec_uop_o[0].dst_fmt == UOP_FMT_D,
        "fsd -> fp_fmt D");

    // ---- 结构检查 3：预译码提示与 pred_mismatch -------------------------
    // (a) JAL 的 call 提示与编码一致 → 无 mismatch
    IDX++;
    LINE = "hint: jal + call";
    drive_lane0(32'h008000ef, 2'd0, 6'b101000, 3'd0, 2'd1, 1'b0, 5'd0);  // jal x1,+8
    chk(dec_uop_o[0].is_call == 1'b1, "jal is_call");
    chk(dec_pred_mismatch_o[0] == 1'b0, "jal pred_mismatch 0");

    // (b) 非分支指令带 branch 提示 → mismatch 且提示被采纳
    IDX++;
    LINE = "hint: add + branch hint";
    drive_lane0(32'h00b50533, 2'd0, 6'b100000, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_pred_mismatch_o[0] == 1'b1, "add branch-hint mismatch");
    chk(dec_uop_o[0].is_branch == 1'b1, "branch hint adopted");

    // (c) jalr x5（非 ret 寄存器）带 ret 提示 → is_ret/btype 由提示补充
    IDX++;
    LINE = "hint: jalr x0,0(x5) + ret hint";
    drive_lane0(32'h00028067, 2'd0, 6'b110100, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].is_ret == 1'b1, "ret hint extends is_ret");
    chk(dec_uop_o[0].btype == BT_RET, "ret hint forces btype RET");
    chk(dec_pred_mismatch_o[0] == 1'b0, "ret hint is not a mismatch");

    // (d) 编码即 ret 且无提示 → 仍然 is_ret
    IDX++;
    LINE = "hint: jalr x0,0(x1) no hint";
    drive_lane0(32'h00008067, 2'd0, 6'b100000, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].is_ret == 1'b1 && dec_uop_o[0].btype == BT_RET,
        "encoded ret");

    // (e) fence.i / csr 提示与编码一致性
    IDX++;
    LINE = "hint: fence.i";
    drive_lane0(32'h0000100f, 2'd0, 6'b000001, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].fence_i == 1'b1, "fence.i flag");
    chk(dec_pred_mismatch_o[0] == 1'b0, "fence.i hint matches");

    IDX++;
    LINE = "hint: csrrw";
    drive_lane0(32'h300310f3, 2'd0, 6'b000010, 3'd0, 2'd1, 1'b0, 5'd0);
    chk(dec_uop_o[0].csr_op == CSR_RW, "csr_op RW");
    chk(dec_pred_mismatch_o[0] == 1'b0, "csr hint matches");

    // ---- 结构检查 4：取指异常（B-02）---------------------------------
    // (a) 单 lane 取指异常：inst 是**合法**的 sd 编码，但必须完全不可执行
    IDX++;
    LINE = "fetch-exc: lone lane, cause 12, untrusted legal store";
    drive_lane0(32'h00053423, 2'd0, 6'd0, 3'd2, 2'd1, 1'b1, 5'd12);
    begin : fault_lane_chk
      uop_t fu_chk;
      fu_chk = dec_uop_o[0];
      chke(fu_chk.valid, 1'b1, "fault lane still emits a valid uop");
      chke(fu_chk.exc_valid, 1'b1, "fault lane exc_valid");
      chke(fu_chk.exc_cause, 5'd12, "fault lane exc_cause = cause 12");
      chke(fu_chk.exc_tval, 39'h8000_0000, "fault lane exc_tval = faulting PC");
      chke(fu_chk.fu, FU_NOP, "fault lane fu = FU_NOP");
      chke(fu_chk.imm, 64'd0, "fault lane imm");
      chke(fu_chk.dst_arch[0], 5'd0, "fault lane dst");
      chke(fu_chk.src_preg[0][4:0], 5'd0, "fault lane rs1");
      chke(fu_chk.src_preg[1][4:0], 5'd0, "fault lane rs2");
      chke(fu_chk.is_load, 1'b0, "fault lane is_load");
      chke(fu_chk.is_store, 1'b0, "fault lane is_store (no side effect)");
      chke(fu_chk.mem_size, MEM_B, "fault lane mem_size");
      chke(fu_chk.csr_op, CSR_NOP, "fault lane csr_op");
      chke(fu_chk.amo_op, AMO_NONE, "fault lane amo_op");
      chke(fu_chk.is_branch, 1'b0, "fault lane is_branch");
      chke(fu_chk.is_indirect, 1'b0, "fault lane is_indirect");
      chke(fu_chk.is_call, 1'b0, "fault lane is_call");
      chke(fu_chk.is_ret, 1'b0, "fault lane is_ret");
      chke(fu_chk.btype, BT_NONE, "fault lane btype");
      chke(fu_chk.serializing, 1'b0, "fault lane serializing");
      chke(fu_chk.is_wfi, 1'b0, "fault lane is_wfi");
      chke(fu_chk.is_ebreak, 1'b0, "fault lane is_ebreak");
      chke(fu_chk.is_cmo, 1'b0, "fault lane is_cmo");
      chke(fu_chk.fence_i, 1'b0, "fault lane fence_i");
      chke(fu_chk.fp_rm, 3'd0, "fault lane fp_rm");
      chke(fu_chk.pc, 39'h8000_0000, "fault lane pc");
      chke(fu_chk.inst, 32'h00053423, "fault lane keeps inst for the trap log");
    end

    // (b) 故障 lane 夹在合法 lane 中间：邻居译码不受影响
    IDX++;
    LINE = "fetch-exc: fault lane 2 between legal lanes";
    begin : fault_mid
      dec_valid_i = 6'b111111;
      for (int l = 0; l < CORE_WIDTH; l++) begin
        dec_pc_i[l]      = 39'h2000 + 39'(l) * 4;
        dec_inst_i[l]    = 32'h00b50533;      // add x10,x10,x11
        dec_len_i[l]     = 2'd0;
        dec_uop_cnt_i[l] = 2'd1;
        dec_ftq_id_i[l]  = l[2:0];
        dec_pred_i[l]    = 6'd0;
      end
      dec_inst_i[2]       = 32'h00053423;    // sd x0,8(x10) — 不可信
      dec_exc_valid_i     = 6'b000100;
      dec_exc_cause_i     = 6'(1) << 10;     // lane2 = cause 1 (access fault)
      dec_ready_i         = 1'b1;
      #1;
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (l == 2) begin
          chke(dec_uop_o[l].exc_valid, 1'b1, "fault lane2 exc_valid");
          chke(dec_uop_o[l].exc_cause, 5'd1, "fault lane2 cause = 1");
          chke(dec_uop_o[l].exc_tval, 39'h2008, "fault lane2 tval = pc");
          chke(dec_uop_o[l].is_store, 1'b0, "fault lane2 no store side effect");
          chke(dec_uop_o[l].fu, FU_NOP, "fault lane2 fu NOP");
        end else begin
          chke(dec_uop_o[l].exc_valid, 1'b0, "legal neighbour exc_valid 0");
          chke(dec_uop_o[l].fu, FU_ALU, "legal neighbour fu ALU");
          chke(dec_uop_o[l].dst_arch[0], 5'd10, "legal neighbour rd");
          chke(dec_uop_o[l].src_preg[0][4:0], 5'd10, "legal neighbour rs1");
          chke(dec_uop_o[l].pc[11:0], 12'h000 + 12'(l) * 4, "legal neighbour pc");
        end
      end
      dec_exc_valid_i = '0;
      dec_exc_cause_i = '0;
    end

    // (c) 取指异常优先于编码非法：同一 lane 既“编码非法”又带取指异常时，
    //     cause 必须是取指 cause、tval 必须是 PC（而不是指令编码）。
    IDX++;
    LINE = "fetch-exc: overrides illegal encoding";
    drive_lane0(32'h0000007f, 2'd0, 6'd0, 3'd0, 2'd1, 1'b1, 5'd12);
    chke(dec_uop_o[0].exc_cause, 5'd12, "fetch cause wins over illegal");
    chke(dec_uop_o[0].exc_tval, 39'h8000_0000, "fetch fault tval is PC");
    chke(dec_uop_o[0].fu, FU_NOP, "fetch fault fu NOP");

    // (d) 对照：无取指异常的非法编码 → cause 2、tval = 指令编码
    IDX++;
    LINE = "illegal without fetch exception";
    drive_lane0(32'h0000007f, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chke(dec_uop_o[0].exc_valid, 1'b1, "illegal exc_valid");
    chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "illegal cause = 2");
    chke(dec_uop_o[0].exc_tval, 39'h7f, "illegal tval = instruction");

    // (e) 故障 lane 上的分支提示不得抬升 is_branch，也不产生 mismatch
    IDX++;
    LINE = "fetch-exc: pred hint suppressed";
    drive_lane0(32'h00000063, 2'd0, 6'b100000, 3'd0, 2'd1, 1'b1, 5'd12);
    chke(dec_uop_o[0].is_branch, 1'b0, "fault lane ignores branch hint");
    chke(dec_pred_mismatch_o[0], 1'b0, "fault lane no pred mismatch");

    // ---- I-66：RVC 的 FP load/store 按**展开后**的 opcode 打 FP 型 ---------
    // c.fld f8, 0(x8) = 0x2000（16 bit）；uop.inst 里仍是 16 bit 原文，
    // is_fp 必须取 expanded work_inst[6:0] = 07。
    IDX++;
    LINE = "I-66: c.fld must be typed as an FP load";
    drive_lane0(32'h0000_2000, 2'd2, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chke(dec_uop_o[0].rvc, 1'b1, "c.fld rvc");
    chke(dec_uop_o[0].is_fp, 1'b1, "c.fld is_fp (expanded opcode 07)");
    chke(dec_uop_o[0].is_load, 1'b1, "c.fld is_load");
    chke(dec_uop_o[0].is_store, 1'b0, "c.fld is_store=0");
    chke(dec_uop_o[0].mem_size, MEM_D, "c.fld mem_size = D");
    chke(dec_uop_o[0].dst_arch[0], 5'd8, "c.fld fd = f8");
    chke(dec_uop_o[0].src_preg[0][4:0], 5'd8, "c.fld base = x8");

    // c.fsd f9, 8(x8) = 0xa404；is_fp 必须是 1 且没有目的寄存器。
    IDX++;
    LINE = "I-66: c.fsd must be typed as an FP store";
    drive_lane0(32'h0000_a404, 2'd2, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chke(dec_uop_o[0].rvc, 1'b1, "c.fsd rvc");
    chke(dec_uop_o[0].is_fp, 1'b1, "c.fsd is_fp (expanded opcode 27)");
    chke(dec_uop_o[0].is_store, 1'b1, "c.fsd is_store");
    chke(dec_uop_o[0].dst_arch[0], 5'd0, "c.fsd has no destination");
    chke(dec_uop_o[0].src_preg[0][4:0], 5'd8, "c.fsd base = x8");
    chke(dec_uop_o[0].src_preg[1][4:0], 5'd9, "c.fsd fs2 = f9");

    // 对照：整数 store（sd t1, 0(x8) = 0x00643023）的 is_fp 必须为 0。
    IDX++;
    LINE = "I-66 control: integer store is not FP-typed";
    drive_lane0(32'h0064_3023, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chke(dec_uop_o[0].is_store, 1'b1, "sd is_store");
    chke(dec_uop_o[0].is_fp, 1'b0, "sd is_fp = 0");

    // ---- I-155：C.FLDSP 的 rd 是 fregidx（f0 合法）；对照 C.LUI rd=0 仍非法 ----
    // 这两条是「不用放宽 RTL 判据」的守门向量：m1_rvc 的 NEG16 从 0x2002（C.FLDSP
    // rd=0，合法）换成 0x6001（C.LUI rd=0，非法）后，必须在这里看到 RTL 的原始判据
    // 未动。判据来源：SAIL `C_FLDSP : fregidx` 无 `rd != zreg`，而 `C_LWSP` 有；
    // R3S1 §17.5.13；binutils 在官方 sleep 例里生成 72 处 `c.fldsp rd=0`。
    IDX++;
    LINE = "I-155: c.fldsp f0,0(sp) = 0x2002 must be LEGAL (fregidx)";
    drive_lane0(32'h0000_2002, 2'd2, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chke(dec_uop_o[0].rvc, 1'b1, "c.fldsp rvc");
    chke(dec_uop_o[0].exc_valid, 1'b0, "c.fldsp rd=0 合法");
    chke(dec_uop_o[0].is_fp, 1'b1, "c.fldsp is_fp");
    chke(dec_uop_o[0].is_load, 1'b1, "c.fldsp is_load");
    chke(dec_uop_o[0].mem_size, MEM_D, "c.fldsp mem_size = D");
    chke(dec_uop_o[0].src_preg[0][4:0], 5'd2, "c.fldsp base = sp");
    IDX++;
    LINE = "I-155: c.lui x0,0 = 0x6001 must be ILLEGAL (rd==0 reserved)";
    drive_lane0(32'h0000_6001, 2'd2, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
    chke(dec_uop_o[0].exc_valid, 1'b1, "c.lui rd=0 仍非法");
    chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "cause = 2");
    chke(dec_uop_o[0].exc_tval, {7'd0, 32'h0000_6001}, "mtval = 原始 16 位编码");
    chke(dec_uop_o[0].fu, FU_NOP, "非法 uop fu = NOP");

    // ---- I-130 厂商门控（MXSTATUS.CUSTISAEE / COPINSTEE）-------------
    // 语料 = legacy `m3_xt.S` 的 `xt_sweep` 表（26 条，rd=5/rs1=11/rs2=12/imm2=2）。
    //   ① (ee,cop) = (0,0)：26 条**逐条** illegal（cause=2、mtval=原始编码、fu=NOP）；
    //   ② (ee,cop) = (1,0)：26 条**全部**合法 —— XTheadBs 8 + CMO 7 +
    //      XTheadMemIdx 11（7 load：I-131；4 store：I-135）；
    //   ③ ee=0 时**标准** Zbb `ror/rori/rorw` 与 Zicbop `prefetch.i` 仍合法
    //      （门控只作用在 custom-0 分支，不能污染共用的 ALU 操作码）；
    //   ④ (ee,cop) = (0,1)：`ee^cop`=1 ⇒ Cache/同步类合法、算术类仍非法。
    begin
      logic [31:0] xs [34];
      logic        ximpl [34];
      xs[ 0] = 32'h1c45a28b; ximpl[ 0] = 1'b1;  // th.ext
      xs[ 1] = 32'h1c45b28b; ximpl[ 1] = 1'b1;  // th.extu
      xs[ 2] = 32'h8405928b; ximpl[ 2] = 1'b1;  // th.ff0
      xs[ 3] = 32'h8605928b; ximpl[ 3] = 1'b1;  // th.ff1
      xs[ 4] = 32'h8205928b; ximpl[ 4] = 1'b1;  // th.rev
      xs[ 5] = 32'h9005928b; ximpl[ 5] = 1'b1;  // th.revw
      xs[ 6] = 32'h8885928b; ximpl[ 6] = 1'b1;  // th.tst
      xs[ 7] = 32'h8005928b; ximpl[ 7] = 1'b1;  // th.tstnbz
      xs[ 8] = 32'h04c5c28b; ximpl[ 8] = 1'b1;  // th.lrb（I-131 已落地）
      xs[ 9] = 32'h24c5c28b; ximpl[ 9] = 1'b1;  // th.lrh
      xs[10] = 32'h44c5c28b; ximpl[10] = 1'b1;  // th.lrw
      xs[11] = 32'h64c5c28b; ximpl[11] = 1'b1;  // th.lrd
      xs[12] = 32'h84c5c28b; ximpl[12] = 1'b1;  // th.lrbu
      xs[13] = 32'ha4c5c28b; ximpl[13] = 1'b1;  // th.lrhu
      xs[14] = 32'hc4c5c28b; ximpl[14] = 1'b1;  // th.lrwu
      xs[15] = 32'h04c5d28b; ximpl[15] = 1'b1;  // th.srb（I-135 已落地）
      xs[16] = 32'h24c5d28b; ximpl[16] = 1'b1;  // th.srh
      xs[17] = 32'h44c5d28b; ximpl[17] = 1'b1;  // th.srw
      xs[18] = 32'h64c5d28b; ximpl[18] = 1'b1;  // th.srd
      xs[19] = 32'h0100000b; ximpl[19] = 1'b1;  // th.icache.iall
      xs[20] = 32'h0305800b; ximpl[20] = 1'b1;  // th.icache.iva
      xs[21] = 32'h0030000b; ximpl[21] = 1'b1;  // th.dcache.ciall
      xs[22] = 32'h0275800b; ximpl[22] = 1'b1;  // th.dcache.civa
      xs[23] = 32'h02b5800b; ximpl[23] = 1'b1;  // th.dcache.cipa
      xs[24] = 32'h0285800b; ximpl[24] = 1'b1;  // th.dcache.cpal1
      xs[25] = 32'h0245800b; ximpl[25] = 1'b1;  // th.dcache.cval1
      // I-129/I-132：8 条（MAC 6 + CMOV 2）同受 xt_arith_ok 门控
      xs[26] = 32'h20c5928b; ximpl[26] = 1'b1;  // th.mula   x5,x11,x12
      xs[27] = 32'h22c5928b; ximpl[27] = 1'b1;  // th.muls
      xs[28] = 32'h24c5928b; ximpl[28] = 1'b1;  // th.mulaw
      xs[29] = 32'h26c5928b; ximpl[29] = 1'b1;  // th.mulsw
      xs[30] = 32'h28c5928b; ximpl[30] = 1'b1;  // th.mulah
      xs[31] = 32'h2ac5928b; ximpl[31] = 1'b1;  // th.mulsh
      xs[32] = 32'h40c5928b; ximpl[32] = 1'b1;  // th.mveqz
      xs[33] = 32'h42c5928b; ximpl[33] = 1'b1;  // th.mvnez

      // ① ee=0, cop=0 → 34 条全非法
      xuante_ee = 1'b0; copin_ee = 1'b0;
      for (int k = 0; k < 34; k++) begin
        IDX++;
        LINE = $sformatf("I-130 gate off: XThead enc %08h illegal", xs[k]);
        drive_lane0(xs[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b1, "gate-off must be illegal");
        chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "gate-off cause = 2");
        chke(dec_uop_o[0].exc_tval, {7'd0, xs[k]}, "gate-off mtval = encoding");
        chke(dec_uop_o[0].fu, FU_NOP, "gate-off fu NOP");
      end

      // ② ee=1, cop=0 → 34 条全合法（MemIdx 11 条已随 I-131/I-135 落地）
      xuante_ee = 1'b1; copin_ee = 1'b0;
      for (int k = 0; k < 34; k++) begin
        IDX++;
        LINE = $sformatf("I-130 gate on: enc %08h (%s)", xs[k],
                         ximpl[k] ? "implemented" : "not implemented");
        drive_lane0(xs[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        if (ximpl[k]) begin
          chke(dec_uop_o[0].exc_valid, 1'b0, "gate-on must be legal");
          chke(dec_uop_o[0].valid, 1'b1, "gate-on valid");
        end else begin
          chke(dec_uop_o[0].exc_valid, 1'b1, "unimplemented stays illegal");
          chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "cause = 2");
          chke(dec_uop_o[0].exc_tval, {7'd0, xs[k]}, "mtval = encoding");
        end
      end

      // ③ ee=0 时标准 Zbb / Zicbop 不受影响
      xuante_ee = 1'b0; copin_ee = 1'b0;
      IDX++; LINE = "I-130 gate off: standard ror legal";
      drive_lane0(32'h60d655b3, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "ror unaffected by XThead gate");
      IDX++; LINE = "I-130 gate off: standard rori legal";
      drive_lane0(32'h63165593, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rori unaffected");
      IDX++; LINE = "I-130 gate off: standard rorw legal";
      drive_lane0(32'h60d655bb, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rorw unaffected");
      IDX++; LINE = "I-130 gate off: prefetch.i legal (Zicbop)";
      drive_lane0(32'h00066013, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "prefetch not gated");

      // ④ (ee,cop) = (0,1)：Cache/同步类合法（恰一），算术类非法
      xuante_ee = 1'b0; copin_ee = 1'b1;
      IDX++; LINE = "I-130 (ee,cop)=(0,1): CMO legal (exactly-one)";
      drive_lane0(32'h0100000b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "cache class legal when ee^cop=1");
      IDX++; LINE = "I-130 (ee,cop)=(0,1): arith illegal";
      drive_lane0(32'h8205928b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "arith illegal without ee");

      // ④b I-634：三个「整表」CMO 的维护类型（cmo_kind）
      xuante_ee = 1'b1; copin_ee = 1'b0;
      begin
        logic [31:0] ck [3];
        logic [1:0]  ke [3];
        ck[0] = 32'h0010000b; ke[0] = 2'b01;  // th.dcache.call
        ck[1] = 32'h0030000b; ke[1] = 2'b10;  // th.dcache.ciall
        ck[2] = 32'h0020000b; ke[2] = 2'b11;  // th.dcache.iall
        for (int k = 0; k < 3; k++) begin
          IDX++; LINE = $sformatf("I-634 CMO kind %08h -> %0d", ck[k], ke[k]);
          drive_lane0(ck[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          chke(dec_uop_o[0].exc_valid, 1'b0, "整表 CMO legal");
          chke(dec_uop_o[0].is_cmo, 1'b1, "is_cmo");
          // 维护类型由 core_top 从指令字重建（不占 uop 位宽）⇒ 直接测包函数。
          chke(openpif_decode_pkg::xth_cmo_kind(ck[k][31:20]), ke[k], "cmo_kind fn");
        end
        IDX++; LINE = "I-634 非整表 CMO（cpal1）kind=00";
        drive_lane0(32'h0215800b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "cpal1 legal");
        chke(dec_uop_o[0].is_cmo, 1'b1, "cpal1 is_cmo");
        chke(openpif_decode_pkg::xth_cmo_kind(12'h021), 2'b00, "非整表 kind=00");
      end

      // ⑤ I-129/I-132：XTheadMac 6 条 + XTheadCondMov 2 条的 8 条新编码
      //    （rd=5/rs1=11/rs2=12；f3=001、opcode=custom-0）
      //    ee=0 → 逐条 illegal；ee=1 → fu=FU_MUL、mdu_op 唯一、uses_src2=1、
      //    第三源架构号 = rd（下一级 rename 据此取 rd 的**旧**物理号）。
      begin
        logic [31:0] xm [8];
        logic [4:0]  xop[8];
        for (int k = 0; k < 8; k++) begin
          automatic logic [5:0] f6 = (k < 6) ? (6'h08 + 6'(k / 2)) : 6'h10;
          automatic logic       b25 = (k < 6) ? k[0] : (k == 7);
          xm[k]  = {f6, b25, 5'd12, 5'd11, 3'b001, 5'd5, 7'h0b};
          xop[k] = 5'(16 + k);
        end
        xuante_ee = 1'b0; copin_ee = 1'b0;
        for (int k = 0; k < 8; k++) begin
          IDX++;
          LINE = $sformatf("I-129/132 gate off: XThead enc %08h illegal", xm[k]);
          drive_lane0(xm[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          chke(dec_uop_o[0].exc_valid, 1'b1, "MAC/CMOV gate-off illegal");
          chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "gate-off cause = 2");
          chke(dec_uop_o[0].exc_tval, {7'd0, xm[k]}, "gate-off mtval = encoding");
          chke(dec_uop_o[0].fu, FU_NOP, "gate-off fu NOP");
        end
        xuante_ee = 1'b1; copin_ee = 1'b0;
        for (int k = 0; k < 8; k++) begin
          IDX++;
          LINE = $sformatf("I-129/132 gate on: XThead enc %08h mdu_op=%0d",
                           xm[k], xop[k]);
          drive_lane0(xm[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          chke(dec_uop_o[0].exc_valid, 1'b0, "MAC/CMOV gate-on legal");
          chke(dec_uop_o[0].fu, FU_MUL, "MAC/CMOV fu = FU_MUL（钉在 P4）");
          chke(dec_uop_o[0].mdu_op, xop[k], "MAC/CMOV mdu_op 唯一映射");
          chke(dec_uop_o[0].uses_src2, 1'b1, "uses_src2=1");
          chke(dec_uop_o[0].src_preg[2][4:0], 5'd5, "第三源架构号 = rd");
          chke(dec_uop_o[0].dst_arch[0], 5'd5, "目的 = rd");
          chke(dec_uop_o[0].src_preg[0][4:0], 5'd11, "rs1");
          chke(dec_uop_o[0].src_preg[1][4:0], 5'd12, "rs2");
        end
        // ee=1 但 cop=1（`ee && !cop` = 0）⇒ 算术类仍非法
        copin_ee = 1'b1;
        IDX++; LINE = "I-129/132 (ee,cop)=(1,1): MAC illegal (arith class)";
        drive_lane0(xm[0], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b1, "MAC illegal when cop=1");
      end

      // 恢复默认门控，后续结构检查按「厂商扩展开」跑
      xuante_ee = 1'b1; copin_ee = 1'b0;
    end

    // ---- I-135/I-156：XTheadMemIdx 的 LR*/SR*（完整索引）与 UR*/SUR*（zext 索引）
    // 编码取证：厂商 A V2.8.1 objdump 逐条反汇编（`lurb/lurh/lurw/lurd/lurbu/
    //   lurhu/lurwu` 与 `surb/surh/surw/surd`），与 ISS `xtEnt` 表逐位一致。
    // 判据（这是 marker 单一位段的唯一守门处）：
    //   * `imm = {1'b1, zx, 60'd0, imm2}`：`lsu_is_idx_imm` 只认这个图案，
    //     它同时驱动 AGU 的 `idx_en` 与 LSU 的被存值 mux —— 改任何一位都会
    //     让「索引当数据存」或「数据当地址算」；
    //   * load 的第三源**不选通**（uses_src2=0），store 的第三源 = rd 槽位（被存值）；
    //   * IA/IB（`f5[1:0]` 为奇数）与「无符号 64 位」（f5=11110）仍非法。
    begin
      logic [31:0] enc;
      // f3=4 load / f3=5 store；rd=5、rs1=11（base）、rs2=12（索引）
      for (int k = 0; k < 7; k++) begin
        automatic logic [4:0] f5 = 5'((k < 4) ? (k * 4 + 2) : ((k - 4) * 4 + 18));
        automatic logic [1:0] im2 = 2'(k % 3);
        enc = {f5, im2, 5'd12, 5'd11, 3'b100, 5'd5, 7'h0b};
        IDX++;
        LINE = $sformatf("I-156 UR load f5=%02h imm2=%0d", f5, im2);
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "UR load legal");
        chke(dec_uop_o[0].fu, FU_LSU, "UR load fu = LSU");
        chke(dec_uop_o[0].is_load, 1'b1, "UR load is_load");
        chke(dec_uop_o[0].is_store, 1'b0, "UR load is_store=0");
        chke(dec_uop_o[0].dst_arch[0], 5'd5, "UR load dst = rd");
        chke(dec_uop_o[0].mem_size, f5[3:2], "UR load mem_size = 宽度");
        chke(dec_uop_o[0].mem_unsigned, f5[4], "UR load 无符号位 = f5[4]");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd11, "UR load base = rs1");
        chke(dec_uop_o[0].src_preg[1][4:0], 5'd12, "UR load 索引 = rs2");
        chke(dec_uop_o[0].imm, {1'b1, 1'b1, 60'd0, im2},
             "UR load imm marker（含 zext 位）");
        chke(dec_uop_o[0].uses_src2, 1'b0, "UR load 不占第三源");
        chke(dec_uop_o[0].src_preg[2], 11'd0, "UR load src_preg[2]=0");
      end
      for (int k = 0; k < 4; k++) begin
        automatic logic [4:0] f5 = 5'(k * 4 + 2);
        automatic logic [1:0] im2 = 2'(k % 3);
        enc = {f5, im2, 5'd12, 5'd11, 3'b101, 5'd5, 7'h0b};
        IDX++;
        LINE = $sformatf("I-156 SUR store f5=%02h imm2=%0d", f5, im2);
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "SUR store legal");
        chke(dec_uop_o[0].fu, FU_LSU, "SUR store fu = LSU");
        chke(dec_uop_o[0].is_store, 1'b1, "SUR store is_store");
        chke(dec_uop_o[0].is_load, 1'b0, "SUR store is_load=0");
        chke(dec_uop_o[0].dst_arch[0], 5'd0, "SUR store 无目的");
        chke(dec_uop_o[0].mem_size, f5[3:2], "SUR store mem_size = 宽度");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd11, "SUR store base = rs1");
        chke(dec_uop_o[0].src_preg[1][4:0], 5'd12, "SUR store 索引 = rs2");
        chke(dec_uop_o[0].imm, {1'b1, 1'b1, 60'd0, im2},
             "SUR store imm marker（含 zext 位）");
        chke(dec_uop_o[0].uses_src2, 1'b1, "SUR store 第三源 = 被存值");
        chke(dec_uop_o[0].src_preg[2][4:0], 5'd5, "SUR store 被存值 = rd 槽位");
      end
      // SR*（完整索引）的 marker zext 位必须为 0 —— 与 UR 只差这一位
      for (int k = 0; k < 4; k++) begin
        automatic logic [4:0] f5 = 5'(k * 4);
        enc = {f5, 2'd1, 5'd12, 5'd11, 3'b101, 5'd5, 7'h0b};
        IDX++;
        LINE = $sformatf("I-135 SR store f5=%02h", f5);
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "SR store legal");
        chke(dec_uop_o[0].imm, {1'b1, 1'b0, 60'd0, 2'd1}, "SR store marker zx=0");
        chke(dec_uop_o[0].uses_src2, 1'b1, "SR store 第三源");
        chke(dec_uop_o[0].src_preg[2][4:0], 5'd5, "SR store 被存值 = rd");
      end
      // I-131：IA/IB（选择子奇数）已实现，正向覆盖见下面的 ``I-131`` 块；
      // 这里只保留「无符号 64 位」这一条仍未分配的编码。
      // 「无符号 64 位」的旧负向样本（f5 = 0x1C/0x1E）在 I-110 之后归
      // XTheadMemPair（`lwd/lwud`）；仍未分配的选择子是 11101（0x1D）。
      enc = {5'h1D, 2'd0, 5'd12, 5'd11, 3'b100, 5'd5, 7'h0b};
      IDX++; LINE = "I-110 之后仍未分配的 selector 11101 ⇒ illegal";
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "selector 11101 未分配 ⇒ illegal");

      // ---- I-131 XTheadMemIdx IA/IB（基址自增）：14 load + 8 store，逐字段钉死 ----
      //   编码 = {sel[4:0], imm2[1:0], rs1[4:0], f3, rd[4:0], 7'b0_1011}（bits19:15 = rs1、
      //   bits11:7 = rd1）；sel 为奇数：sel[4:1] = 选择子（LR*/SR*+1/+3）、sel[1] = 1 基址
      //   自增（IA）、0 访问后自增（IB）。宽度 sel[3:2]（0=B/1=H/2=W/3=D）、sel[4] = 无符号。
      //   增量 = sext5(imm5) << imm2（imm5 = inst[24:20]）；IA 访问偏移 = 0、IB = 增量。
      //   真实编码（厂商 A objdump 取证）：
      //     6d82428b ldib t0,(tp),-8,2   68f2428b ldib t0,(tp),15,0
      //     6a02428b ldib t0,(tp),0,1    6e82428b ldib t0,(tp),8,3
      //     6d82528b sdib t0,(tp),-8,2   7d82428b ldia t0,(tp),-8,2
      //     7d82528b sdia t0,(tp),-8,2   4a85c30b lwib t1,(a1),8,1
      //     7a85c30b ldia t1,(a1),8,1    8a85c30b lbuib t1,(a1),8,1
      //     7a85d30b sdia t1,(a1),8,1
      for (int k = 0; k < 22; k++) begin
        automatic logic [4:0] sel = 5'(  (k < 14) ? (2*k+1) : (2*(k-14)+1) );
        automatic logic       is_st = (k >= 14);
        automatic logic       ia    = sel[1];
        automatic logic [1:0] wid   = sel[3:2];
        automatic logic       uns   = sel[4];
        automatic logic [4:0] imm5  = 5'b11100;        // -4
        automatic logic [1:0] imm2  = 2'd2;
        automatic logic signed [10:0] inc11;
        automatic logic [38:0] aoff_exp;
        inc11 = (11'($signed({{6{imm5[4]}}, imm5})) <<< imm2);
        aoff_exp = ia ? 39'd0 : {{28{inc11[10]}}, inc11};
        // {sel, imm2, imm5, rs1, f3, rd, opcode}（bits24:20 = imm5，不是 rs1）
        enc = {sel, imm2, imm5, 5'd11, is_st ? 3'b101 : 3'b100, 5'd5, 7'h0b};
        IDX++; LINE = $sformatf("I-131 IA/IB sel=%02h (%s)", sel, is_st ? "store" : "load");
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "IA/IB 合法");
        chke(dec_uop_o[0].fu, 4'(FU_LSU), "IA/IB 走 LSU");
        chke(dec_uop_o[0].is_load,  64'(!is_st), "is_load");
        chke(dec_uop_o[0].is_store, 64'(is_st),  "is_store");
        chke(dec_uop_o[0].mem_size, 2'(wid), "宽度 = sel[3:2]（B/H/W/D）");
        chke(dec_uop_o[0].mem_unsigned, uns, "无符号 = sel[4]");
        chke(dec_uop_o[0].dst_arch[0], is_st ? 5'd0 : 5'd5, "load 目的 = rd1；store 无目的");
        chke(dec_uop_o[0].dst_arch[1], 5'd11, "第二目的 = rs1（基址回写，rs1!=rd 且 !=x0）");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd11, "基址 = rs1");
        chke(dec_uop_o[0].src_preg[1][4:0], is_st ? 5'd5 : 5'd0,
             is_st ? "被存值 = rd（rs2 槽位 → data 口）" : "load 无第二源");
        chke(dec_uop_o[0].imm[63], 1'b1, "marker imm[63] = 1");
        chke(dec_uop_o[0].imm[62], 1'b0, "imm[62] = 0（与成对 store marker 互斥）");
        chke(dec_uop_o[0].imm[61], 1'b1, "marker imm[61] = 1（与 MemIdx 索引 marker 互斥）");
        chke(dec_uop_o[0].imm[60], ia, "imm[60] = ia");
        chke(dec_uop_o[0].imm[47:40], 64'(inc11[7:0]), "imm[47:40] = (sext5(imm5)<<imm2)[7:0]");
        chke(dec_uop_o[0].imm[39], 1'b0, "imm[39] = 0（增量段与访问偏移段之间）");
        // imm[38:0] 是 39 bit 的 VA 段（39'b -16 = 0x7F_FFFF_FFF0，零扩展进 64）
        chke(dec_uop_o[0].imm[38:0], 64'(aoff_exp),
             ia ? "IA：访问偏移 0" : "IB：访问偏移 = 增量");
      end
      // 真实编码逐条：IB load / IA load / IB store / IA store（64 位一对：D 宽度）
      begin : iaib_real
        automatic logic [31:0] wds [0:3] = '{32'h6d82428b, 32'h7d82428b, 32'h6d82528b, 32'h7d82528b};
        for (int k = 0; k < 4; k++) begin
          automatic logic ia = wds[k][28];      // sel[1] = sel bit1 = 编码 bit28
          automatic logic st = (wds[k][14:12] == 3'b101);
          IDX++; LINE = $sformatf("I-131 真实编码 %08h", wds[k]);
          drive_lane0(wds[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          chke(dec_uop_o[0].exc_valid, 1'b0, "objdump 取证的编码合法");
          chke(dec_uop_o[0].is_store, st, "objdump：sdib/sdia 是 store");
          chke(dec_uop_o[0].dst_arch[0], st ? 5'd0 : 5'd5, "objdump：rd1 = t0");
          chke(dec_uop_o[0].dst_arch[1], 5'd4, "objdump：基址回写 = tp");
          chke(dec_uop_o[0].mem_size, 2'(MEM_D), "objdump：D 宽度");
          chke(dec_uop_o[0].imm[60], ia, "objdump：IB（4528b）/ IA（45828b）");
          chke(dec_uop_o[0].imm[47:40], 64'hE0, "objdump：-8<<2 = -32 ⇒ 低 8 位 0xE0");
          chke(dec_uop_o[0].imm[38:0], ia ? 64'd0 : 64'h0000_007F_FFFF_FFE0,
               "objdump：IA 偏移 0 / IB 偏移 = -32（39 bit VA 段）");
        end
      end
      // `lwib`（W 宽度、IB）真实编码 0x4a85c30b：rd=t1、rs1=a1、imm5=8、imm2=1 ⇒ +16
      IDX++; LINE = "I-131 lwib 真实编码 4a85c30b";
      drive_lane0(32'h4a85c30b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "lwib 合法");
      chke(dec_uop_o[0].mem_size, 2'(MEM_W), "lwib 宽度 W");
      chke(dec_uop_o[0].dst_arch[0], 5'd6, "lwib rd = t1");
      chke(dec_uop_o[0].dst_arch[1], 5'd11, "lwib 基址 = a1");
      chke(dec_uop_o[0].imm[60], 1'b0, "lwib 是 IB");
      chke(dec_uop_o[0].imm[38:0], 64'd16, "lwib 访问偏移 = +(8<<1) = 16");
      // 反例：rd == rs1 ⇒ 不分配第二目的
      IDX++; LINE = "I-131 rd == rs1 ⇒ 无第二目的";
      enc = {5'h0D, 2'd0, 5'd0, 5'd11, 3'b100, 5'd11, 7'h0b};   // ldib a1,(a1),...
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rd == rs1 合法（只写主目的）");
      chke(dec_uop_o[0].dst_arch[1], 5'd0, "rd == rs1 ⇒ 无第二目的");
      // 反例：rs1 == x0 ⇒ 无第二目的
      IDX++; LINE = "I-131 rs1 == x0 ⇒ 无第二目的";
      enc = {5'h0D, 2'd0, 5'd0, 5'd0, 3'b100, 5'd5, 7'h0b};
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rs1 == x0 合法");
      chke(dec_uop_o[0].dst_arch[1], 5'd0, "rs1 == x0 ⇒ 无第二目的");
      // 反例：sel 29（无符号 64 位）与 f3=101 且 sel[4]=1 必须非法
      IDX++; LINE = "I-131 sel=29（unsigned D）⇒ illegal";
      enc = {5'h1D, 2'd0, 5'd12, 5'd11, 3'b100, 5'd5, 7'h0b};
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "sel=29 未分配 ⇒ illegal");
      IDX++; LINE = "I-131 store sel[4]=1（17）⇒ illegal";
      enc = {5'h11, 2'd0, 5'd0, 5'd11, 3'b101, 5'd5, 7'h0b};
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "store 无无符号形态 ⇒ illegal");
      // 门控：ee=0 时全部非法
      xuante_ee = 1'b0;
      for (int k = 0; k < 2; k++) begin
        enc = {5'(2*k+1), 2'd1, 5'd0, 5'd12, k[0] ? 3'b101 : 3'b100, 5'd5, 7'h0b};
        IDX++; LINE = $sformatf("I-131 k=%0d 门控关闭 ⇒ illegal", k);
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b1, "IA/IB 受 CUSTISAEE 门控");
      end
      xuante_ee = 1'b1;

      // ---- I-131 FMemIdx（浮点索引访存，8 条）：真实编码逐条钉死 ----
      //   flrw 4001e78b / 4641e78b、flurw 5041e78b / 5641e78b、flrd 6001e78b /
      //   6441e78b / 6641e78b、flurd 7041e78b / 7241e78b、fsrw 4001f50b、
      //   fsrw 4641f50b、fsurw 5041f50b / 5641f50b、fsrd 6001f50b / 6641f50b、
      //   fsurd 7041f50b / 7241f50b（厂商 A objdump 取证）。
      //   位域同整数 LR*/UR*：bits24:20 = 索引 rs2、bits19:15 = 基址 rs1、
      //   bits11:7 = FPR 号（store 时是**被存数据源**）；f3 = 110(load)/111(store)。
      for (int k = 0; k < 4; k++) begin
        automatic logic [31:0] wd = (k == 0) ? 32'h4001_e78b :
                                     (k == 1) ? 32'h5041_e78b :
                                     (k == 2) ? 32'h6001_e78b : 32'h7041_e78b;
        automatic logic [4:0]  sel = 5'(k == 0 ? 8 : (k == 1 ? 10 : (k == 2 ? 12 : 14)));
        IDX++; LINE = $sformatf("I-131 FMemIdx load %08h", wd);
        drive_lane0(wd, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "FMemIdx load 合法");
        chke(dec_uop_o[0].fu, 4'(FU_LSU), "FMemIdx 走 LSU");
        chke(dec_uop_o[0].is_load, 1'b1, "is_load");
        chke(dec_uop_o[0].mem_size, (sel[3:2] == 2'd3) ? 2'(MEM_D) : 2'(MEM_W),
             "宽度 = sel[3:2]（W/D）");
        chke(dec_uop_o[0].dst_arch[0], 5'd15, "目的是 FPR（fa5 = inst[11:7]）");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd3, "基址 = rs1（gp）");
        chke(dec_uop_o[0].src_preg[1][4:0], 5'(wd[24:20]),
             "索引 = inst[24:20]（UR 样例为 tp=4、其余为 zero）");
        chke(dec_uop_o[0].imm[63], 1'b1, "索引 marker imm[63]");
        chke(dec_uop_o[0].imm[62], (sel[1:0] == 2'd2),
             "UR 族索引 zext.w（imm[62]）");
        chke(dec_uop_o[0].imm[1:0], 2'(0), "imm2 = inst[26:25]（本编码为 0）");
      end
      for (int k = 0; k < 4; k++) begin
        automatic logic [31:0] wd = (k == 0) ? 32'h4001_f50b :
                                     (k == 1) ? 32'h5041_f50b :
                                     (k == 2) ? 32'h6001_f50b : 32'h7041_f50b;
        automatic logic [4:0]  sel = 5'(k == 0 ? 8 : (k == 1 ? 10 : (k == 2 ? 12 : 14)));
        IDX++; LINE = $sformatf("I-131 FMemIdx store %08h", wd);
        drive_lane0(wd, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "FMemIdx store 合法");
        chke(dec_uop_o[0].is_store, 1'b1, "is_store");
        chke(dec_uop_o[0].dst_arch[0], 5'd0, "纯 store 无目的");
        chke(dec_uop_o[0].mem_size, (sel[3:2] == 2'd3) ? 2'(MEM_D) : 2'(MEM_W), "宽度 W/D");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd3, "基址 = rs1（gp）");
        chke(dec_uop_o[0].src_preg[1][4:0], 5'd10,
             "被存值 = rd 槽位的 FPR（fa0 = 10）→ fp 第 4 读口");
        chke(dec_uop_o[0].uses_src2, 1'b1, "索引走第三源");
        chke(dec_uop_o[0].src_preg[2][4:0], 5'(wd[24:20]),
             "索引 = inst[24:20]（UR 样例为 tp=4、其余为 zero）");
      end
      // 带索引的变体：0x4641_e78b（flrw，rs2=tp=4、imm2=3）与 0x4641_f50b（fsrw）
      IDX++; LINE = "I-131 flrw 4641e78b（索引 tp、imm2=3）";
      drive_lane0(32'h4641_e78b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "flrw 带索引合法");
      chke(dec_uop_o[0].src_preg[1][4:0], 5'd4, "索引 = tp（inst[24:20]）");
      chke(dec_uop_o[0].imm[1:0], 2'd3, "imm2 = 3");
      IDX++; LINE = "I-131 fsrw 4641f50b（索引 tp、数据 fa0）";
      drive_lane0(32'h4641_f50b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "fsrw 带索引合法");
      chke(dec_uop_o[0].src_preg[1][4:0], 5'd10, "被存值仍是 FPR fa0");
      chke(dec_uop_o[0].src_preg[2][4:0], 5'd4, "索引 = tp（第三源）");
      chke(dec_uop_o[0].imm[1:0], 2'd3, "imm2 = 3");
      // 反例：f3=110/111 但选择子不在 {8,10,12,14}（如 0/2/4/6）必须非法
      IDX++; LINE = "I-131 FMemIdx f3=110 选择子 0（未分配）⇒ illegal";
      enc = {5'h00, 2'd0, 5'd12, 5'd11, 3'b110, 5'd5, 7'h0b};
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "未分配选择子 ⇒ illegal");
      // 门控：ee=0 时非法
      xuante_ee = 1'b0;
      IDX++; LINE = "I-131 FMemIdx 门控关闭 ⇒ illegal";
      drive_lane0(32'h4001_e78b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "FMemIdx 受 CUSTISAEE 门控");
      xuante_ee = 1'b1;

      // ---- I-110 XTheadMemPair：load 三条 / store 两条，逐字段钉死 ----
      //   ldd  11111/100：2×64，imm2<<4，两个目的（dst_arch[0]=rd1, [1]=rd2）
      //   lwd  11100/100：2×32 **符号**扩展，imm2<<3
      //   lwud 11110/100：2×32 **零**扩展，imm2<<3
      //   sdd  11111/101：2×64 被存值（rd1→rs2/data 口，rd2→rs3/第三源）
      //   swd  11100/101：2×32
      // 编码：bits31:27=选择子、bits26:25=imm2、bits24:20=rd2、bits19:15=rs1、
      //   bits11:7=rd1、f3=100(load)/101(store)、opcode=0x0b。
      for (int k = 0; k < 3; k++) begin
        automatic logic [4:0] sel = (k == 0) ? 5'h1F : (k == 1) ? 5'h1C : 5'h1E;
        automatic logic       is64 = (k == 0);
        enc = {sel, 2'd1, 5'd12, 5'd11, 3'b100, 5'd5, 7'h0b};   // imm2 = 1
        IDX++; LINE = $sformatf("I-110 pair load sel=%02h", sel);
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "pair load 合法");
        chke(dec_uop_o[0].fu, 4'(FU_LSU), "pair load 走 LSU");
        chke(dec_uop_o[0].is_load, 1'b1, "pair load is_load");
        chke(dec_uop_o[0].is_store, 1'b0, "pair load 不是 store");
        chke(dec_uop_o[0].mem_size, is64 ? 2'(MEM_D) : 2'(MEM_W), "元素宽度 D/W");
        chke(dec_uop_o[0].mem_unsigned, (k == 2), "lwud 零扩展 / ldd、lwd 非零扩展位");
        chke(dec_uop_o[0].dst_arch[0], 5'd5, "rd1 = inst[11:7]");
        chke(dec_uop_o[0].dst_arch[1], 5'd12, "rd2 = inst[24:20]");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd11, "唯一源 = rs1（基址）");
        chke(dec_uop_o[0].src_preg[1][4:0], 5'd0, "rd2 槽位不是源");
        chke(dec_uop_o[0].imm, is64 ? 64'd16 : 64'd8, "地址位移 = imm2<<4 / imm2<<3");
      end
      // rd2 == x0：合法但单目的
      enc = {5'h1F, 2'd0, 5'd0, 5'd11, 3'b100, 5'd5, 7'h0b};
      IDX++; LINE = "I-110 ldd rd2=x0（单目的）";
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rd2=x0 合法");
      chke(dec_uop_o[0].dst_arch[1], 5'd0, "rd2=x0 ⇒ 无第二目的");
      // store 两条
      for (int k = 0; k < 2; k++) begin
        automatic logic [4:0] sel = (k == 0) ? 5'h1F : 5'h1C;
        automatic logic       is64 = (k == 0);
        enc = {sel, 2'd0, 5'd12, 5'd11, 3'b101, 5'd5, 7'h0b};
        IDX++; LINE = $sformatf("I-110 pair store sel=%02h", sel);
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "pair store 合法");
        chke(dec_uop_o[0].fu, 4'(FU_LSU), "pair store 走 LSU");
        chke(dec_uop_o[0].is_store, 1'b1, "pair store is_store");
        chke(dec_uop_o[0].is_load, 1'b0, "pair store 不是 load");
        chke(dec_uop_o[0].dst_arch[0], 5'd0, "纯 store 无目的");
        chke(dec_uop_o[0].mem_size, is64 ? 2'(MEM_D) : 2'(MEM_W), "元素宽度 D/W");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd11, "基址 = rs1");
        chke(dec_uop_o[0].src_preg[1][4:0], 5'd5, "第一笔被存值 = rd1（rs2 槽位 → data 口）");
        chke(dec_uop_o[0].uses_src2, 1'b1, "第二笔被存值走第三源");
        chke(dec_uop_o[0].src_preg[2][4:0], 5'd12, "第二笔被存值 = rd2（第三读口）");
        chke(dec_uop_o[0].imm[62], 1'b1, "成对 store marker（imm[62]）");
        chke(dec_uop_o[0].imm[63], 1'b0, "marker 与 MemIdx 索引位互斥");
        chke(dec_uop_o[0].imm[38:0], 64'd0, "imm2=0 ⇒ 位移 0（marker 不进地址）");
      end
      // swud 不存在（第 10 章/表 3.8 只有 sdd/swd）
      enc = {5'h1E, 2'd0, 5'd12, 5'd11, 3'b101, 5'd5, 7'h0b};
      IDX++; LINE = "I-110 th.swud 不存在 ⇒ illegal";
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "swud 未分配 ⇒ illegal");
      // 门控：ee=0 时五条全部非法
      xuante_ee = 1'b0;
      for (int k = 0; k < 5; k++) begin
        automatic logic [4:0] sel = (k == 0) ? 5'h1F : (k == 1) ? 5'h1C :
                                    (k == 2) ? 5'h1E : (k == 3) ? 5'h1F : 5'h1C;
        automatic logic [2:0] f3x = (k < 3) ? 3'b100 : 3'b101;
        enc = {sel, 2'd0, 5'd12, 5'd11, f3x, 5'd5, 7'h0b};
        IDX++; LINE = $sformatf("I-110 MemPair sel=%02h f3=%0d 门控关闭 ⇒ illegal", sel, f3x);
        drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b1, "MemPair 受 CUSTISAEE 门控");
      end
      xuante_ee = 1'b1;
      // 门控：ee=0 时 UR 族同样非法
      xuante_ee = 1'b0;
      enc = {5'h02, 2'd0, 5'd12, 5'd11, 3'b100, 5'd5, 7'h0b};
      IDX++; LINE = "I-156 UR load gated off ⇒ illegal";
      drive_lane0(enc, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "UR load 受 CUSTISAEE 门控");
      xuante_ee = 1'b1;
    end

    // ---- I-150：FP 保留舍入模式 ⇒ 译码期 illegal（ROB 派发即完成+异常）----
    // 判据与 `openpif_fpu_top.rm_illegal` 同口径：rm_eff = (rm==DYN) ? frm : rm，
    // rm_eff ∈ {5,6,7} 判非法。core_top 把 fcsr.frm 静态送进来（写 frm 会重取）。
    begin
      // ① frm=RNE：静态 rm 保留（5/6）仍非法；rm=DYN/静态合法值合法
      tb_frm = 3'd0;
      IDX++; LINE = "I-150 frm=RNE: fadd.s rm=5 illegal";
      drive_lane0(32'h0020d053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "rm=5 illegal");
      chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "rm=5 cause 2");
      chke(dec_uop_o[0].exc_tval, 39'h0020d053, "rm=5 mtval = inst");
      chke(dec_uop_o[0].fu, FU_NOP, "rm=5 fu NOP (no FPU dispatch)");
      IDX++; LINE = "I-150 frm=RNE: fadd.s rm=6 illegal";
      drive_lane0(32'h0020e053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "rm=6 illegal");
      IDX++; LINE = "I-150 frm=RNE: fadd.s rm=DYN legal";
      drive_lane0(32'h0020f053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "DYN + RNE legal");
      chke(dec_uop_o[0].fu, FU_FPU, "legal FP keeps FU_FPU");
      IDX++; LINE = "I-150 frm=RNE: fadd.s rm=RMM legal";
      drive_lane0(32'h0020c053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rm=4 legal");

      // ② frm=5（保留）：rm=DYN ⇒ 非法；静态 rm=0 不受 frm 影响
      tb_frm = 3'd5;
      IDX++; LINE = "I-150 frm=5: fadd.s rm=DYN illegal";
      drive_lane0(32'h0020f053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "DYN + frm=5 illegal");
      chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "DYN + frm=5 cause 2");
      chke(dec_uop_o[0].exc_tval, 39'h0020f053, "DYN + frm=5 mtval = inst");
      chke(dec_uop_o[0].fu, FU_NOP, "DYN + frm=5 fu NOP");
      IDX++; LINE = "I-150 frm=5: fadd.s rm=RNE legal (static rm)";
      drive_lane0(32'h00200053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "static rm ignores frm");
      IDX++; LINE = "I-150 frm=5: flw f0,0(x1) legal (LSU not FPU)";
      drive_lane0(32'h00012007, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "FP load not rm-gated");
      IDX++; LINE = "I-150 frm=5: fsw f0,0(x1) legal";
      drive_lane0(32'h00012027, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "FP store not rm-gated");

      // ③ frm=7（DYN 当 frm）⇒ 非法；FMA/FDIV 同口径
      tb_frm = 3'd7;
      IDX++; LINE = "I-150 frm=DYN: fadd.s rm=DYN illegal";
      drive_lane0(32'h0020f053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "DYN + frm=DYN illegal");
      IDX++; LINE = "I-150 frm=5: fmadd.s rm=DYN illegal";
      tb_frm = 3'd5;
      drive_lane0(32'h0020f043, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "FMA DYN + frm=5 illegal");
      IDX++; LINE = "I-150 frm=5: fdiv.s rm=DYN illegal";
      drive_lane0(32'h1a20f053, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "FDIV DYN + frm=5 illegal");

      tb_frm = 3'd0;
    end

    // ---- I-134 XTheadSync 四条：译码门控全矩阵（4 编码 × 4 门控组合）----
    // 语义/执行通道见 spec/ip/isa.md §2.11（执行级证据 = `m3_xt_sync`）：
    //   sync / sync.s     → serializing=1，走 ex_sys 的 SYNC 屏障通道（排空 SQ/LQ）
    //   sync.i / sync.is  → 额外 fence_i=1，走 fence.i 通道（L1D 整表 clean +
    //                       前端刷新 + L1I 失效；retire.sel_fence_i 同口径认这
    //                       两条编码）
    // 四条整条编码固定（bits24:20 是操作选择子，不编码寄存器）⇒ 只读 rs1=rs2=0。
    // 门控 = 「恰一为 1」（xt_cache_ok = ee ^ cop）：(0,1)/(1,0) 合法，
    // (0,0)/(1,1) 非法。(1,1) 实际被 CSR WARL 挡住，但译码仍按 XOR 判非法。
    begin
      logic [31:0] sy [4];
      logic        sy_fi [4];
      logic [1:0]  gate [4];
      sy[0] = 32'h0180_000b; sy_fi[0] = 1'b0;   // th.sync
      sy[1] = 32'h0190_000b; sy_fi[1] = 1'b0;   // th.sync.s
      sy[2] = 32'h01a0_000b; sy_fi[2] = 1'b1;   // th.sync.i
      sy[3] = 32'h01b0_000b; sy_fi[3] = 1'b1;   // th.sync.is
      gate[0] = 2'b00; gate[1] = 2'b01; gate[2] = 2'b10; gate[3] = 2'b11;
      for (int k = 0; k < 4; k++) begin
        for (int g = 0; g < 4; g++) begin
          automatic logic legal_exp = (gate[g] == 2'b01) || (gate[g] == 2'b10);
          xuante_ee = gate[g][1];
          copin_ee  = gate[g][0];
          IDX++;
          LINE = $sformatf("I-134 sync %08h gate(ee=%0b,cop=%0b)",
                           sy[k], gate[g][1], gate[g][0]);
          drive_lane0(sy[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          if (legal_exp) begin
            chke(dec_uop_o[0].exc_valid, 1'b0, "sync 恰一门控 ⇒ legal");
            chke(dec_uop_o[0].fu, 64'(FU_SYS), "sync fu = FU_SYS");
            chke(dec_uop_o[0].serializing, 1'b1, "sync serializing");
            chke(dec_uop_o[0].fence_i, sy_fi[k], "sync.i/is 置 fence_i");
            chke(dec_uop_o[0].dst_arch[0], 5'd0, "sync 无目的");
            chke(dec_uop_o[0].src_preg[0], '0, "sync 不读寄存器");
          end else begin
            chke(dec_uop_o[0].exc_valid, 1'b1, "sync 门控不满足 ⇒ illegal");
            chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
            chke(dec_uop_o[0].exc_tval, {7'd0, sy[k]}, "mtval = 原始编码");
            chke(dec_uop_o[0].fu, 64'(FU_NOP), "illegal fu = NOP");
            chke(dec_uop_o[0].serializing, 1'b0, "illegal 无副作用");
          end
        end
      end
      xuante_ee = 1'b1; copin_ee = 1'b0;
    end

    // ---- XTheadVdot 14 条：**未实现扩展**的显式登记与非法钉死 --------------
    // 手册口径：R3S1 第 3 章**无** vdot 条目（只在工具链 `-march` 串里出现
    // `xtheadvdot`，spec/ip/isa.md §2.14/§2.16）。编码取证 = LLVM
    // `llvm/test/MC/RISCV/XTHeadVdot-valid.s`（binutils XTheadVdot 同源）：
    //   opcode=custom-0(0x0b)、funct3=110、bits31:27 的选择子 bit4=1
    //   （因此与 f3=110 的 FMemIdx 分支 `!f5[4]` 以及 MemPair/MemIdx 的
    //   f3=100/101 分支都不相交）。
    // 判定：**需先有 RVV**（向量寄存器堆/vtype/vl/掩码），RTL 无向量状态 ⇒
    // 14 条在任何门控组合下都必须是非法指令（cause 2、mtval=编码、无副作用），
    // **不是**「静默误译成别的厂商指令」。依赖清单见 spec/ip/isa.md §2.16。
    begin
      logic [31:0] vd [14];
      logic [1:0]  gate [4];
      vd[ 0] = 32'h884a_640b;   // th.vmaqau.vv  v8,v20,v4,v0.t
      vd[ 1] = 32'h8a4a_640b;   // th.vmaqau.vv  v8,v20,v4
      vd[ 2] = 32'h8c45_640b;   // th.vmaqau.vx  v8,a0,v4,v0.t
      vd[ 3] = 32'h8e45_640b;   // th.vmaqau.vx  v8,a0,v4
      vd[ 4] = 32'h804a_640b;   // th.vmaqa.vv   v8,v20,v4,v0.t
      vd[ 5] = 32'h824a_640b;   // th.vmaqa.vv   v8,v20,v4
      vd[ 6] = 32'h8445_640b;   // th.vmaqa.vx   v8,a0,v4,v0.t
      vd[ 7] = 32'h8645_640b;   // th.vmaqa.vx   v8,a0,v4
      vd[ 8] = 32'h904a_640b;   // th.vmaqasu.vv v8,v20,v4,v0.t
      vd[ 9] = 32'h924a_640b;   // th.vmaqasu.vv v8,v20,v4
      vd[10] = 32'h9445_640b;   // th.vmaqasu.vx v8,a0,v4,v0.t
      vd[11] = 32'h9645_640b;   // th.vmaqasu.vx v8,a0,v4
      vd[12] = 32'h9c45_640b;   // th.vmaqaus.vx v8,a0,v4,v0.t
      vd[13] = 32'h9e45_640b;   // th.vmaqaus.vx v8,a0,v4
      gate[0] = 2'b00; gate[1] = 2'b01; gate[2] = 2'b10; gate[3] = 2'b11;
      for (int k = 0; k < 14; k++) begin
        for (int g = 0; g < 4; g++) begin
          xuante_ee = gate[g][1];
          copin_ee  = gate[g][0];
          IDX++;
          LINE = $sformatf("XTheadVdot(未实现) %08h gate(ee=%0b,cop=%0b)",
                           vd[k], gate[g][1], gate[g][0]);
          drive_lane0(vd[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          // 用户决策 1-02（ENABLE_RVV 默认 1）+ S4 接线后，vdot 是**已实现**的
          // 向量数据类（走第 9 口）⇒ 合法；`-DOPENPIF_RVV_DIS` 构建仍非法。
          // 期望跟随构建口径（与 tb_vdot_dec 同一判据），不再钉死单侧。
          if (ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY) begin
            chke(dec_uop_o[0].exc_valid, 1'b0, "接线完成 ⇒ vdot 合法（S4）");
            chke(dec_uop_o[0].fu, 64'(FU_VEC), "vdot fu = FU_VEC");
            chke(dec_uop_o[0].is_vec, 1'b1, "vdot is_vec");
            chke(dec_uop_o[0].dst_arch[0], 5'd0, "vd 不是 GPR 目的");
          end else begin
            chke(dec_uop_o[0].exc_valid, 1'b1, "vdot 未接线 ⇒ illegal");
            chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
            chke(dec_uop_o[0].exc_tval, {7'd0, vd[k]}, "mtval = 原始编码");
            chke(dec_uop_o[0].fu, 64'(FU_NOP), "illegal fu = NOP");
            chke(dec_uop_o[0].dst_arch[0], 5'd0, "无目的（不写 vd）");
          end
          chke(dec_uop_o[0].is_load, 1'b0, "不是 load");
          chke(dec_uop_o[0].is_store, 1'b0, "不是 store");
        end
      end
      xuante_ee = 1'b1; copin_ee = 1'b0;
    end

    // ---- 自研 th.crcu8（custom-3 0x7B，spec/ip/isa.md §2.18）-------------
    // 合法格：opcode=custom-3、funct3=000、funct7=0000000；无门控（不依赖
    // MXSTATUS）。期望 fu=FU_ALU、alu_op=UOP_ALU_CRCU8(58)、1 拍定长、
    // 两个源 = rs1/rs2、目的 = rd。
    // 保留格（funct3≠0 或 funct7≠0）必须非法：cause 2、mtval=原始编码、无副作用。
    begin
      logic [31:0] cw;
      logic [1:0]  cgate [4];
      cw = 32'h0073_02FB;   // th.crcu8 x5, x6, x7（funct7=0,f3=0,rd=5,rs1=6,rs2=7）
      cgate[0] = 2'b00; cgate[1] = 2'b01; cgate[2] = 2'b10; cgate[3] = 2'b11;
      // 门控四组合都必须合法（自研基础运算，无 MXSTATUS 依赖）。
      for (int g = 0; g < 4; g++) begin
        xuante_ee = cgate[g][1];
        copin_ee  = cgate[g][0];
        IDX++;
        LINE = $sformatf("th.crcu8 legal gate(ee=%0b,cop=%0b)", cgate[g][1], cgate[g][0]);
        drive_lane0(cw, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "th.crcu8 ⇒ legal");
        chke(dec_uop_o[0].fu, 64'(FU_ALU), "fu = FU_ALU");
        chke(dec_uop_o[0].dst_arch[0], 5'd5, "dst = rd");
        chke(dec_uop_o[0].src_preg[0][4:0], 5'd6, "src0 = rs1");
        chke(dec_uop_o[0].src_preg[1][4:0], 5'd7, "src1 = rs2");
        chke(dec_uop_o[0].alu_op, 64'(UOP_ALU_CRCU8), "alu_op = UOP_ALU_CRCU8");
        chke(dec_uop_o[0].alu_b_sel, 1'b0, "B 口 = rs2");
        chke(dec_uop_o[0].lat_class, 64'(LAT_FIX1), "1 拍定长");
        chke(dec_uop_o[0].pred_lat, 64'(PL_FIX1), "pred_lat = 1");
        chke(dec_uop_o[0].serializing, 1'b0, "非串行化");
        chke(dec_uop_o[0].is_load, 1'b0, "不是 load");
        chke(dec_uop_o[0].is_store, 1'b0, "不是 store");
      end
      // rd = x0 合法（HINT 语义在写回丢弃，不在译码判非法）。
      IDX++; LINE = "th.crcu8 rd=x0 ⇒ legal";
      drive_lane0(32'h0073_007B, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rd=x0 合法");
      chke(dec_uop_o[0].dst_arch[0], 5'd0, "rd=x0 无目的");
      // 保留格：同 opcode 的其它 funct3/funct7。
      for (int k = 0; k < 3; k++) begin
        automatic logic [31:0] bad = (k == 0) ? (cw | 32'h0000_1000) :
                                      (k == 1) ? (cw | 32'h0200_0000) :
                                                 (cw | 32'hFE00_0000);
        xuante_ee = 1'b1; copin_ee = 1'b0;
        IDX++;
        LINE = $sformatf("th.crcu8 reserved %08h ⇒ illegal", bad);
        drive_lane0(bad, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b1, "保留格 ⇒ illegal");
        chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
        chke(dec_uop_o[0].exc_tval, {7'd0, bad}, "mtval = 原始编码");
        chke(dec_uop_o[0].fu, 64'(FU_NOP), "illegal fu = NOP");
        chke(dec_uop_o[0].dst_arch[0], 5'd0, "无目的");
        chke(dec_uop_o[0].src_preg[0], 64'd0, "不读 rs1");
        chke(dec_uop_o[0].src_preg[1], 64'd0, "不读 rs2");
      end
      xuante_ee = 1'b1; copin_ee = 1'b0;
    end

    // ---- custom-1（0x2B）：CPX0–CPX10 空间，显式非法（FC-07 / IC-06）------
    // 判据（spec/ip/isa.md §2.13 as-built 段、frontend.md §7）：
    //   - 任意子编码（funct3 0..7 × funct7 0..127，rs1/rs2/rd 取非 0 值）⇒
    //     `exc_valid=1, exc_cause=2, exc_tval=原始 32 bit 编码`；
    //   - 无副作用：`fu=FU_NOP`、选择子复位、无目的/无源、不 load/store、
    //     不 serializing、无 CSR 操作——非法指令不得写任何架构状态；
    //   - 与门控无关：CUSTISAEE/COPINSTEE 四组合逐一遍历都非法（无 CPX 消费者，
    //     含手册要求的 (CUSTISAEE=0, COPINSTEE=1)）；
    //   - 相邻 custom-0/2/3 的合法格与普通 OP 码不受本分支影响。
    begin
      int c1_total;
      c1_total = 0;
      for (int g = 0; g < 4; g++) begin
        xuante_ee = g[1];
        copin_ee  = g[0];
        for (int f3x = 0; f3x < 8; f3x++) begin
          for (int f7x = 0; f7x < 128; f7x++) begin
            automatic logic [31:0] c1w =
                {7'(f7x), 5'(f3x + 5'd3), 5'(f7x[4:0]), 3'(f3x),
                 5'(f3x + 5'd1), 7'h2b};
            IDX++;
            LINE = $sformatf("custom-1 保留格 f3=%0d f7=%02h gate(%0b,%0b)",
                             f3x, f7x, g[1], g[0]);
            drive_lane0(c1w, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
            chke(dec_uop_o[0].exc_valid, 1'b1, "custom-1 ⇒ illegal");
            chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
            chke(dec_uop_o[0].exc_tval, {{(VA_W-32){1'b0}}, c1w}, "mtval = 原始编码");
            chke(dec_uop_o[0].fu, 64'(FU_NOP), "illegal fu = NOP");
            chke(dec_uop_o[0].dst_arch[0], 5'd0, "dst 复位");
            chke(dec_uop_o[0].dst_arch[1], 5'd0, "无第二目的");
            chke(dec_uop_o[0].dst_arch[2], 5'd0, "无第三目的");
            chke(dec_uop_o[0].src_preg[0], 64'd0, "不读 rs1");
            chke(dec_uop_o[0].src_preg[1], 64'd0, "不读 rs2");
            chke(dec_uop_o[0].is_load, 1'b0, "不是 load");
            chke(dec_uop_o[0].is_store, 1'b0, "不是 store");
            chke(dec_uop_o[0].serializing, 1'b0, "不串行化");
            chke(dec_uop_o[0].csr_op, 64'(CSR_NOP), "无 CSR 操作");
            chke(dec_uop_o[0].alu_op, 64'(UOP_ALU_ADD), "选择子复位");
            c1_total++;
          end
        end
      end
      chk(c1_total == 4 * 8 * 128, "custom-1 穷举覆盖 8×128×4 门控组合");

      // 相邻 opcode 反证：custom-1 分支不得吞掉/污染其它自研与基础编码。
      xuante_ee = 1'b1; copin_ee = 1'b0;
      IDX++; LINE = "custom-0 sync 仍合法（相邻 opcode 不受影响）";
      drive_lane0(32'h0180_000b, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "custom-0 sync legal");
      chke(dec_uop_o[0].fu, 64'(FU_SYS), "custom-0 fu = SYS");
      IDX++; LINE = "custom-2 th.fma.acc.s 仍合法";
      drive_lane0({5'd12, 2'b00, 5'd11, 5'd10, 3'b000, 5'd5, 7'h5b},
                  2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "custom-2 legal");
      chke(dec_uop_o[0].fu, 64'(FU_FMA), "custom-2 fu = FMA");
      IDX++; LINE = "custom-3 th.crcu8 仍合法";
      drive_lane0(32'h0073_02FB, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "custom-3 legal");
      chke(dec_uop_o[0].fu, 64'(FU_ALU), "custom-3 fu = ALU");
      IDX++; LINE = "OP add 仍合法";
      drive_lane0(32'h00b50533, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "OP legal");
      chke(dec_uop_o[0].fu, 64'(FU_ALU), "OP fu = ALU");
    end

    // ---- RVV 1.0 P1：vset 族识别 + 其余向量编码显式非法 -------------------
    // 判据（spec/ip/isa.md §2.6、§3.1「未实现扩展必须显式判非法」）：
    //   - vsetvli/vsetivli/vsetvl：**识别**（dec.is_vset=1、uop.is_vset=1），
    //     `VEC_EXEC_READY=0` 时仍判非法（cause 2、mtval=原始编码、无副作用）；
    //   - 其余向量编码（vadd/vle/vse…）：is_vset=0 但 dec_vec_space()=1，同样 cause 2；
    //   - 标量 flw/fld/fsw（0x07/0x27 的 funct3=001/010/011）不在向量空间。
    // 编码由手算给出（与 binutils 汇编结果逐位一致），不依赖 DUT 的译码函数。
    begin
      logic [31:0] vst [3];
      logic [1:0]  vkind [3];
      logic [31:0] vop [3];
      logic [31:0] vmem [3];
      vst[0] = 32'h0D05_F557; vkind[0] = 2'(VSET_VLI);   // vsetvli a0,a1,e32,m1,ta,ma
      vst[1] = 32'hC001_F557; vkind[1] = 2'(VSET_IVLI);  // vsetivli a0,3,e8,m1
      vst[2] = 32'h80C5_F557; vkind[2] = 2'(VSET_VL);    // vsetvl a0,a1,a2
      vop[0] = 32'h0221_80D7;   // vadd.vv v1,v2,v3（汇编器实测）
      vop[1] = 32'h5E00_8057;   // vmv.v.v v0,v1（汇编器实测）
      vop[2] = 32'h8205_F557;   // OP-V funct3=111 的保留编码（bits29:25≠0）
      vmem[0] = 32'h0205_6087;  // vle32.v v1,(a0)
      vmem[1] = 32'h0205_00A7;  // vse8.v  v1,(a0)
      vmem[2] = 32'h0005_2507;  // flw fa0,0(a0) —— 标量，不属向量空间

      for (int k = 0; k < 3; k++) begin
        IDX++;
        LINE = $sformatf("RVV vset kind=%0d %08h", vkind[k], vst[k]);
        drive_lane0(vst[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chk (dec_uop_o[0].is_vset === 1'b1, "vset 族被识别（uop.is_vset）");
        // S1（2026-12-02）：legal 门 = `ENABLE_RVV && VEC_EXEC_READY`。
        //   默认构建 ENABLE_RVV=0（D-RVV-03：misa.V=0 ⇒ vset 也非法），
        //   因此「接线完成 ⇒ 合法」分支只在 +define+OPENPIF_RVV 构建走。
        if (!(ENABLE_RVV && VEC_EXEC_READY)) begin
          chk (dec_uop_o[0].fu === FU_NOP, "未接线时 vset 不进执行单元");
          chke(dec_uop_o[0].exc_valid, 1'b1, "ENABLE_RVV=0 ⇒ vset 非法");
          chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
          chke(dec_uop_o[0].exc_tval, {7'd0, vst[k]}, "mtval = 原始编码");
          chke(dec_uop_o[0].dst_arch[0], 5'd0, "非法 ⇒ 无目的");
          chke(dec_uop_o[0].src_preg[0], 64'd0, "非法 ⇒ 不读 rs1");
          chke(dec_uop_o[0].src_preg[1], 64'd0, "非法 ⇒ 不读 rs2");
        end else begin
          chke(dec_uop_o[0].exc_valid, 1'b0, "接线完成 ⇒ vset 合法");
          chke(dec_uop_o[0].fu, 64'(FU_VEC), "vset fu = FU_VEC");
        end
      end

      // dec32 的族标记（与合法性解耦，非法路径同样保留）
      for (int k = 0; k < 3; k++) begin
        automatic dec_info_t d = dec32(vst[k]);
        IDX++;
        LINE = $sformatf("RVV dec32 vset %08h", vst[k]);
        chk (d.is_vset === 1'b1, "dec32.is_vset");
        chk (dec_vec_space(vst[k]) === 1'b1, "dec_vec_space(vset)=1");
        chke(2'(dec_vset_kind(vst[k])), 2'(vkind[k]), "dec_vset_kind");
      end

      // vop[0]=vadd.vv、vop[1]=vmv.v.v 是 S2 已接线的整型数据类；vop[2] 是 OP-V
      // funct3=111 的**保留编码**（不是 vset 族），任何构建都必须非法。
      for (int k = 0; k < 3; k++) begin
        automatic logic vec_legal = ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY;
        IDX++;
        LINE = $sformatf("RVV 数据类/保留编码 %08h", vop[k]);
        drive_lane0(vop[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chk (dec_uop_o[0].is_vset === 1'b0, "非 vset ⇒ is_vset=0");
        if ((k < 2) && vec_legal) begin
          chke(dec_uop_o[0].exc_valid, 1'b0, "数据类向量已接线 ⇒ 合法");
          chke(dec_uop_o[0].fu, 64'(FU_VEC), "fu = FU_VEC");
          chke(dec_uop_o[0].is_vec, 1'b1, "is_vec");
          chke(dec_uop_o[0].dst_arch[0], 5'd0, "vd 不是 GPR 目的");
        end else begin
          chke(dec_uop_o[0].exc_valid, 1'b1, "未实现/保留编码 ⇒ 非法");
          chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
          chke(dec_uop_o[0].exc_tval, {7'd0, vop[k]}, "mtval = 原始编码");
          chke(dec_uop_o[0].fu, 64'(FU_NOP), "illegal fu = NOP（不静默）");
          chke(dec_uop_o[0].dst_arch[0], 5'd0, "不写 vd");
        end
        begin
          automatic dec_info_t d = dec32(vop[k]);
          chk (dec_vec_space(vop[k]) === 1'b1, "dec_vec_space(vop)=1");
          chk (d.is_vset === 1'b0, "dec32.is_vset=0");
        end
      end

      for (int k = 0; k < 3; k++) begin
        IDX++;
        LINE = $sformatf("RVV 向量访存 %08h", vmem[k]);
        drive_lane0(vmem[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        if (k < 2) begin
          // S3 接线后 unit-stride 的 vle*/vse* 合法（元素定序器已入 vu_exec）；
          // `-DOPENPIF_RVV_DIS` 或 VEC_MEM_READY=0 的构建仍非法。
          if (ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY &&
              openpif_decode_pkg::VEC_MEM_READY) begin
            chke(dec_uop_o[0].exc_valid, 1'b0, "unit-stride 向量访存合法");
            chke(dec_uop_o[0].fu, 64'(FU_VEC), "fu = FU_VEC");
            chke(dec_uop_o[0].is_vec, 1'b1, "is_vec");
            chke(dec_uop_o[0].dst_arch[0], 5'd0, "vd 不是 GPR 目的");
            chke(dec_uop_o[0].is_load,  (k == 0) ? 1'b1 : 1'b0, "load 方向位");
            chke(dec_uop_o[0].is_store, (k == 1) ? 1'b1 : 1'b0, "store 方向位");
            // 宽度：vle32=MEM_W(2) / vse8=MEM_B(0)；EEW 同值进 imm[37:35]
            chke(dec_uop_o[0].mem_size[1:0], (k == 0) ? 2'd2 : 2'd0, "mem_size = EEW");
            chke(dec_uop_o[0].imm[37:35],   (k == 0) ? 3'd2 : 3'd0, "imm EEW");
            chke(dec_uop_o[0].imm[9:5], 5'd31, "imm op = OP_VMEM");
            chke(dec_uop_o[0].src_preg[0][4:0], 5'd10, "基址 rs1 = a0");
          end else begin
            chke(dec_uop_o[0].exc_valid, 1'b1, "向量访存未接线 ⇒ 非法");
            chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
            chke(dec_uop_o[0].exc_tval, {7'd0, vmem[k]}, "mtval = 原始编码");
          end
        end else begin
          chke(dec_uop_o[0].exc_valid, 1'b0, "flw 是标量 FP load ⇒ 合法");
          chke(dec_uop_o[0].is_load, 1'b1, "flw is_load");
          chke(dec_uop_o[0].is_fp, 1'b1, "flw 走 FP 目的域");
        end
        begin
          automatic dec_info_t d = dec32(vmem[k]);
          chk (dec_vec_space(vmem[k]) === ((k == 2) ? 1'b0 : 1'b1),
               (k == 2) ? "flw 不在向量空间" : "vle/vse 在向量空间");
        end
      end

      // ---- RVV 访存变体：strided / indexed / segment / FFO 的译码契约 -------
      // 每例钉住「形式合法 + 字段落位」：strided 的第二整数源（uses_src2 +
      // slot2 = 步长 GPR）、indexed 的 vs2 索引（slot2 原始 VR 号；funct3 是
      // **索引宽度**、数据宽度在运行期取 SEW）、segment 的 nf、FFO 的 imm[39]
      // （unit-stride load 的 lumop=0b10000）。
      begin
        logic [31:0] vm2 [4];
        vm2[0] = 32'h0AB5_6287;   // vlse32.v v5,(a0),a1    (mop=10, rs2=a1)
        vm2[1] = 32'h0615_6287;   // vluxei32.v v5,(a0),v1  (mop=01, vs2=v1)
        vm2[2] = 32'h2205_6287;   // vlseg2e32.v v5,(a0)    (nf=1)
        vm2[3] = 32'h0305_6287;   // vle32ff.v v5,(a0)      (lumop=0b10000)
        for (int k = 0; k < 4; k++) begin
          IDX++;
          LINE = $sformatf("RVV 访存变体 %08h", vm2[k]);
          drive_lane0(vm2[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          if (ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY &&
              openpif_decode_pkg::VEC_MEM_READY) begin
            chke(dec_uop_o[0].exc_valid, 1'b0, "变体形式合法");
            chke(dec_uop_o[0].fu, 64'(FU_VEC), "fu = FU_VEC");
            chke(dec_uop_o[0].is_vec, 1'b1, "is_vec");
            chke(dec_uop_o[0].imm[UOP_VEC_OP_LSB +: 5], 5'(OP_VMEM), "op = OP_VMEM");
            chke(dec_uop_o[0].imm[UOP_VEC_EEW_LSB +: 3], 3'd2, "funct3 = e32");
            chke(dec_uop_o[0].src_preg[0][4:0], 5'd10, "基址 rs1 = a0");
            chke(dec_uop_o[0].dst_arch[0], 5'd0, "vd 不是 GPR 目的");
            case (k)
              0: begin  // strided
                chke(dec_uop_o[0].imm[UOP_VEC_MOP_LSB +: 2], 2'b10, "mop = strided");
                chke(dec_uop_o[0].imm[UOP_VEC_MEM_STRIDE_BIT], 1'b1, "stride 位");
                chke(dec_uop_o[0].uses_src2, 1'b1, "uses_src2（步长 GPR 第三源）");
                chke(dec_uop_o[0].src_preg[2][4:0], 5'd11, "slot2 = rs2 (a1)");
              end
              1: begin  // indexed load
                chke(dec_uop_o[0].imm[UOP_VEC_MOP_LSB +: 2], 2'b01, "mop = indexed");
                chke(dec_uop_o[0].uses_src2, 1'b0, "索引不是整数第三源");
                chke(dec_uop_o[0].src_preg[2][4:0], 5'd1, "slot2 = vs2 (v1)");
                chke(dec_uop_o[0].src_preg[1][4:0], 5'd0, "load 无数据 VR");
                chke(dec_uop_o[0].is_load, 1'b1, "load 方向");
              end
              2: begin  // segment load
                chke(dec_uop_o[0].imm[UOP_VEC_NF_LSB +: 3], 3'd1, "nf = 1（NFIELDS=2）");
                chke(dec_uop_o[0].imm[UOP_VEC_MOP_LSB +: 2], 2'b00, "mop = unit");
                chke(dec_uop_o[0].imm[UOP_VEC_MEM_FFO_BIT], 1'b0, "非 FFO");
              end
              default: begin  // FFO load
                chke(dec_uop_o[0].imm[UOP_VEC_MEM_FFO_BIT], 1'b1, "FFO 位");
                chke(dec_uop_o[0].is_load, 1'b1, "FFO 是 load");
              end
            endcase
          end else begin
            chke(dec_uop_o[0].exc_valid, 1'b1, "未接线 ⇒ 非法");
            chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
            chke(dec_uop_o[0].exc_tval, {7'd0, vm2[k]}, "mtval = 原始编码");
          end
        end
      end
    end

    // ---- A-232：自研 th.fma.acc（CUSTOM-2，三条合法编码 + 负例）----------
    // 语义 = fmadd；编码 = opcode 0x5b + bits[26:25]=fmt + funct3=rm。
    begin
      automatic logic [31:0] fa_s  = {5'd12, 2'b00, 5'd11, 5'd10, 3'b000, 5'd5, 7'h5b};
      automatic logic [31:0] fa_d  = {5'd12, 2'b01, 5'd11, 5'd10, 3'b000, 5'd5, 7'h5b};
      automatic logic [31:0] fa_h  = {5'd12, 2'b10, 5'd11, 5'd10, 3'b000, 5'd5, 7'h5b};
      automatic logic [31:0] fa_q  = {5'd12, 2'b11, 5'd11, 5'd10, 3'b000, 5'd5, 7'h5b};
      automatic logic [31:0] fa_rm5 = {5'd12, 2'b00, 5'd11, 5'd10, 3'b101, 5'd5, 7'h5b};
      automatic logic [31:0] fa_rm6 = {5'd12, 2'b00, 5'd11, 5'd10, 3'b110, 5'd5, 7'h5b};
      automatic logic [31:0] fa_dyn = {5'd12, 2'b00, 5'd11, 5'd10, 3'b111, 5'd5, 7'h5b};
      tb_frm = 3'd0;
      IDX++; LINE = "A-232 th.fma.acc.s";
      drive_lane0(fa_s, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "acc.s legal");
      chke(dec_uop_o[0].fu, FU_FMA, "acc.s fu = FMA");
      chke(dec_uop_o[0].fp_op, UOP_FP_FMA_ACC, "acc.s fp_op = FMA_ACC");
      chke(dec_uop_o[0].fp_fmt, UOP_FMT_S, "acc.s fp_fmt = S");
      chke(dec_uop_o[0].dst_fmt, UOP_FMT_S, "acc.s dst_fmt = S");
      chke(dec_uop_o[0].fp_rm, 3'd0, "acc.s rm = RNE");
      chke(dec_uop_o[0].dst_arch[0], 5'd5, "acc.s rd");
      chke(dec_uop_o[0].src_preg[0][4:0], 5'd10, "acc.s rs1");
      chke(dec_uop_o[0].src_preg[1][4:0], 5'd11, "acc.s rs2");
      chke(dec_uop_o[0].src_preg[2][4:0], 5'd12, "acc.s rs3");
      chke(dec_uop_o[0].lat_class, LAT_FIXFP, "acc.s lat_class FIXFP");
      chke(dec_uop_o[0].pred_lat, PL_FMA, "acc.s pred_lat FMA");

      IDX++; LINE = "A-232 th.fma.acc.d";
      drive_lane0(fa_d, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "acc.d legal");
      chke(dec_uop_o[0].fu, FU_FMA, "acc.d fu = FMA");
      chke(dec_uop_o[0].fp_op, UOP_FP_FMA_ACC, "acc.d fp_op = FMA_ACC");
      chke(dec_uop_o[0].fp_fmt, UOP_FMT_D, "acc.d fp_fmt = D");
      chke(dec_uop_o[0].dst_fmt, UOP_FMT_D, "acc.d dst_fmt = D");

      IDX++; LINE = "A-232 th.fma.acc.h";
      drive_lane0(fa_h, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      if (ENABLE_ZFH) begin
        chke(dec_uop_o[0].exc_valid, 1'b0, "acc.h legal (ZFH on)");
        chke(dec_uop_o[0].fu, FU_FMA, "acc.h fu = FMA");
        chke(dec_uop_o[0].fp_op, UOP_FP_FMA_ACC, "acc.h fp_op = FMA_ACC");
        chke(dec_uop_o[0].fp_fmt, UOP_FMT_H, "acc.h fp_fmt = H");
      end else begin
        chke(dec_uop_o[0].exc_valid, 1'b1, "acc.h illegal (ZFH off)");
      end

      // 负例：fmt=11 保留
      IDX++; LINE = "A-232 th.fma.acc fmt=11 ⇒ illegal";
      drive_lane0(fa_q, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "fmt=11 illegal");
      chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "fmt=11 cause 2");
      chke(dec_uop_o[0].exc_tval, {7'd0, fa_q}, "fmt=11 mtval = inst");
      chke(dec_uop_o[0].fu, FU_NOP, "fmt=11 fu NOP");
      // 负例：rm=101 / 110 保留（与 fadd/fmadd 同一判据）
      IDX++; LINE = "A-232 th.fma.acc rm=101 ⇒ illegal";
      drive_lane0(fa_rm5, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "rm=5 illegal");
      chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "rm=5 cause 2");
      chke(dec_uop_o[0].exc_tval, {7'd0, fa_rm5}, "rm=5 mtval = inst");
      IDX++; LINE = "A-232 th.fma.acc rm=110 ⇒ illegal";
      drive_lane0(fa_rm6, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b1, "rm=6 illegal");
      chke(dec_uop_o[0].exc_cause, EXC_ILLEGAL, "rm=6 cause 2");
      // DYN（rm=111）在 frm=RNE 时合法
      IDX++; LINE = "A-232 th.fma.acc rm=DYN + frm=RNE ⇒ legal";
      drive_lane0(fa_dyn, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].exc_valid, 1'b0, "rm=DYN legal");
      chke(dec_uop_o[0].fp_op, UOP_FP_FMA_ACC, "DYN fp_op = FMA_ACC");
    end

    // ---- D1（openpif_dec_ilen）：编码判长 + 6 条边界聚合 ------------------
    //   证明 `dec_ilen` 是 `uop.len`/`uop.rvc` 的权威来源（不是上游 len 的透传），
    //   并覆盖两个检查位（len_err / gap）的正/负向。
    begin : d1_len
      IDX++;
      LINE = "D1: RVC 判长，上游 len 脱钩仍取编码";
      d1_valid = '0; d1_exc = '0; d1_ptaken = '0; d1_ftq = '0;
      d1_pc = '0; d1_inst = '0; d1_len_up = '0;
      d1_valid[0]  = 1'b1;
      d1_pc[0]     = 39'h8000_0000;
      d1_inst[0]   = 32'h0000_4501;   // c.li a0, 0（RVC）
      d1_len_up[0] = 2'd0;            // 上游谎报 4 B
      #1;
      chke(d1_ilen[0],    2'd2, "D1 判 RVC ⇒ 2 B");
      chke(d1_rvc[0],     1'b1, "D1 RVC 标志");
      chke(d1_len_err[0], 1'b1, "上游 len 脱钩上报");
      drive_lane0(32'h0000_4501, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].len, 2'd2, "uop.len 取 D1 判长（非上游 len）");
      chke(dec_uop_o[0].rvc, 1'b1, "uop.rvc 取 D1 判定");

      IDX++;
      LINE = "D1: 32 bit 判长";
      d1_inst[0]   = 32'h00b50533;    // add x10,x10,x11
      d1_len_up[0] = 2'd2;            // 上游谎报 2 B
      #1;
      chke(d1_ilen[0],    2'd0, "D1 判 32 bit ⇒ 4 B");
      chke(d1_rvc[0],     1'b0, "D1 非 RVC");
      chke(d1_len_err[0], 1'b1, "上游 len 脱钩上报（32 bit）");
      drive_lane0(32'h00b50533, 2'd2, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
      chke(dec_uop_o[0].len, 2'd0, "uop.len 取 D1 判长（32 bit）");
      chke(dec_uop_o[0].rvc, 1'b0, "uop.rvc 取 D1（32 bit）");

      IDX++;
      LINE = "D1: 取指异常 lane 长度取 fetch 侧";
      d1_inst[0]   = 32'h0000_0000;   // 编码不可信
      d1_len_up[0] = 2'd0;            // fetch 侧 4 B
      d1_exc[0]    = 1'b1;
      #1;
      chke(d1_ilen[0],    2'd0, "异常 lane 长度取 fetch 侧");
      chke(d1_len_err[0], 1'b0, "异常 lane 不比对上游");
      d1_exc[0] = 1'b0;
    end

    begin : d1_bnd
      logic [VA_W-1:0] acc;
      IDX++;
      LINE = "D1: 6 条边界聚合";
      d1_valid = '1; d1_exc = '0; d1_ptaken = '0; d1_ftq = '0;
      d1_len_up = '0;
      acc = 39'h8000_0000;
      for (int l = 0; l < CORE_WIDTH; l++) begin
        d1_inst[l] = (l % 2 == 0) ? 32'h0000_4501 : 32'h00b50533;   // RVC/32 bit 混排
        d1_len_up[l] = (l % 2 == 0) ? 2'd2 : 2'd0;                   // 与编码一致
        d1_pc[l]   = acc;
        acc        = acc + ((l % 2 == 0) ? 39'd2 : 39'd4);
      end
      #1;
      chke(d1_gap,     6'd0, "同组连续（RVC/32 bit 混排）⇒ 无 gap");
      chke(d1_len_err, 6'd0, "上游 len 与编码一致 ⇒ 无 err");
      chke(d1_ilen, {2'd0, 2'd2, 2'd0, 2'd2, 2'd0, 2'd2}, "混排 ilen 逐 lane");
      // 负向：lane3 的 pc 断链（其后 lane 重新按序接上，只留一处断点）
      d1_pc[3] = d1_pc[2] + 39'd8;
      d1_pc[4] = d1_pc[3] + 39'd4;
      d1_pc[5] = d1_pc[4] + 39'd2;
      #1;
      chke(d1_gap, 6'b001000, "lane3 pc 断链 ⇒ gap[3]");
      // 合法断点 1：lane2 是预测 taken 的分支（组内截断）
      d1_ptaken[2] = 1'b1;
      #1;
      chke(d1_gap, 6'd0, "taken 截断不算断链");
      // 合法断点 2：跨取指组
      d1_ptaken[2] = 1'b0;
      d1_ftq[3]    = FTQ_ID_W'(1);
      #1;
      chke(d1_gap, 6'd0, "跨组不算断链");
      // 合法断点 3：异常 lane（pc/len 由 fetch 侧定）
      d1_ftq[3] = d1_ftq[2];
      d1_exc[3] = 1'b1;
      #1;
      chke(d1_gap, 6'd0, "异常 lane 不算断链");
      d1_exc = '0;
    end

    // ===== FV-09：整型向量族译码（正/负向逐条）==========================
    //  编码 = Xuantie 工具链 objdump 实测（2026-12-11，见 FC-06 报告）。
    //  每例钉：legal + fu/is_vec + op（6 bit）+ vx/vi + vm 约束 + 关键源槽。
    begin
      // {funct6, vm, vs2, vs1/rs1, funct3, vd, 0x57}
      automatic logic [31:0] w;
      int k;
      // 正向表：{inst, op, red_sel, 期望 vx, 期望 vi, 说明}
      //   vd=1、vs2=2、vs1=3、rs1=a0(10) 统一。
      struct packed { logic [31:0] w; logic [5:0] op; logic [2:0] red; logic vx; logic vi; } pi [0:37];
      int n_pi;
      n_pi = 0;
      pi[n_pi++] = '{32'h9621_80D7, 6'(OP_SLL),   3'd0, 1'b0, 1'b0};  // vsll.vv
      pi[n_pi++] = '{32'ha225_40D7, 6'(OP_SRL),   3'd0, 1'b1, 1'b0};  // vsrl.vx
      pi[n_pi++] = '{32'ha623_b0D7, 6'(OP_SRA),   3'd0, 1'b0, 1'b1};  // vsra.vi
      pi[n_pi++] = '{32'h9621_a0D7, 6'(OP_MUL),   3'd0, 1'b0, 1'b0};  // vmul.vv
      pi[n_pi++] = '{32'h9625_60D7, 6'(OP_MUL),   3'd0, 1'b1, 1'b0};  // vmul.vx
      pi[n_pi++] = '{32'h9e21_a0D7, 6'(OP_MULH),  3'd0, 1'b0, 1'b0};  // vmulh.vv
      pi[n_pi++] = '{32'h9221_a0D7, 6'(OP_MULHU), 3'd0, 1'b0, 1'b0};  // vmulhu.vv
      pi[n_pi++] = '{32'h9a21_a0D7, 6'(OP_MULHSU),3'd0, 1'b0, 1'b0};  // vmulhsu.vv
      pi[n_pi++] = '{32'hb621_a0D7, 6'(OP_MACC),  3'd0, 1'b0, 1'b0};  // vmacc.vv（vm=1）
      pi[n_pi++] = '{32'hb421_a0D7, 6'(OP_MACC),  3'd0, 1'b0, 1'b0};  // vmacc.vv（v0.t）
      pi[n_pi++] = '{32'hb625_60D7, 6'(OP_MACC),  3'd0, 1'b1, 1'b0};  // vmacc.vx
      pi[n_pi++] = '{32'hbe21_a0D7, 6'(OP_NMSAC), 3'd0, 1'b0, 1'b0};  // vnmsac.vv
      pi[n_pi++] = '{32'ha621_a0D7, 6'(OP_MADD),  3'd0, 1'b0, 1'b0};  // vmadd.vv
      pi[n_pi++] = '{32'hac21_a0D7, 6'(OP_NMSUB), 3'd0, 1'b0, 1'b0};  // vnmsub.vv（v0.t）
      pi[n_pi++] = '{32'h4021_80D7, 6'(OP_VADC),  3'd0, 1'b0, 1'b0};  // vadc.vvm
      pi[n_pi++] = '{32'h4025_40D7, 6'(OP_VADC),  3'd0, 1'b1, 1'b0};  // vadc.vxm
      pi[n_pi++] = '{32'h4022_b0D7, 6'(OP_VADC),  3'd0, 1'b0, 1'b1};  // vadc.vim
      pi[n_pi++] = '{32'h4421_80D7, 6'(OP_VMADC), 3'd0, 1'b0, 1'b0};  // vmadc.vvm
      pi[n_pi++] = '{32'h4621_80D7, 6'(OP_VMADC), 3'd0, 1'b0, 1'b0};  // vmadc.vv
      pi[n_pi++] = '{32'h4425_40D7, 6'(OP_VMADC), 3'd0, 1'b1, 1'b0};  // vmadc.vxm
      pi[n_pi++] = '{32'h4622_b0D7, 6'(OP_VMADC), 3'd0, 1'b0, 1'b1};  // vmadc.vi
      pi[n_pi++] = '{32'h4821_80D7, 6'(OP_VSBC),  3'd0, 1'b0, 1'b0};  // vsbc.vvm
      pi[n_pi++] = '{32'h4825_40D7, 6'(OP_VSBC),  3'd0, 1'b1, 1'b0};  // vsbc.vxm
      pi[n_pi++] = '{32'h4c21_80D7, 6'(OP_VMSBC), 3'd0, 1'b0, 1'b0};  // vmsbc.vvm
      pi[n_pi++] = '{32'h4e21_80D7, 6'(OP_VMSBC), 3'd0, 1'b0, 1'b0};  // vmsbc.vv
      pi[n_pi++] = '{32'h4e25_40D7, 6'(OP_VMSBC), 3'd0, 1'b1, 1'b0};  // vmsbc.vx
      pi[n_pi++] = '{32'h8221_80D7, 6'(OP_SADDU), 3'd0, 1'b0, 1'b0};  // vsaddu.vv
      pi[n_pi++] = '{32'h8222_b0D7, 6'(OP_SADDU), 3'd0, 1'b0, 1'b1};  // vsaddu.vi
      pi[n_pi++] = '{32'h8a21_80D7, 6'(OP_SSUBU), 3'd0, 1'b0, 1'b0};  // vssubu.vv
      pi[n_pi++] = '{32'h8a25_40D7, 6'(OP_SSUBU), 3'd0, 1'b1, 1'b0};  // vssubu.vx
      pi[n_pi++] = '{32'h2621_a0D7, 6'(OP_AADD),  3'd0, 1'b0, 1'b0};  // vaadd.vv
      pi[n_pi++] = '{32'h2225_60D7, 6'(OP_AADDU), 3'd0, 1'b1, 1'b0};  // vaaddu.vx
      pi[n_pi++] = '{32'h9e21_80D7, 6'(OP_SMUL),  3'd0, 1'b0, 1'b0};  // vsmul.vv
      pi[n_pi++] = '{32'h9e25_40D7, 6'(OP_SMUL),  3'd0, 1'b1, 1'b0};  // vsmul.vx
      pi[n_pi++] = '{32'h5208_a0D7, 6'(OP_VID),   3'd0, 1'b0, 1'b0};  // vid.v
      pi[n_pi++] = '{32'h1e21_a0D7, 6'(OP_VRED),  3'd7, 1'b0, 1'b0};  // vredmax.vs
      pi[n_pi++] = '{32'h0621_a0D7, 6'(OP_VRED),  3'd1, 1'b0, 1'b0};  // vredand.vs

      for (k = 0; k < n_pi; k++) begin
        IDX++;
        LINE = $sformatf("FV-09 正向 %08h", pi[k].w);
        drive_lane0(pi[k].w, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "FV-09 编码合法");
        chke(dec_uop_o[0].fu, 64'(FU_VEC), "fu = FU_VEC");
        chke(dec_uop_o[0].is_vec, 1'b1, "is_vec");
        chke(dec_uop_o[0].dst_arch[0], 5'd0, "vd 不是 GPR 目的");
        chke(openpif_types_pkg::uop_vec_op6(dec_uop_o[0].imm), {58'd0, pi[k].op},
             "op 6 bit 落位");
        chke(dec_uop_o[0].imm[UOP_VEC_RED_SEL_LSB +: 3], {61'd0, pi[k].red},
             "red_sel = funct6[2:0]");
        chke(dec_uop_o[0].imm[UOP_VEC_VX_BIT], {63'd0, pi[k].vx}, "vx 位");
        chke(dec_uop_o[0].imm[UOP_VEC_VI_BIT], {63'd0, pi[k].vi}, ".vi 位");
        chke(dec_uop_o[0].imm[UOP_VEC_VD_LSB +: 5], 5'd1, "vd = 1");
        // 源槽：.vi ⇒ slot2 置 0（imm5 不是寄存器号）；vid ⇒ 两个源槽都置 0
        if (pi[k].vi || (pi[k].op == 6'(OP_VID)))
          chke(dec_uop_o[0].src_preg[2][4:0], 5'd0, "slot2 不指向 VR/imm5");
        else if (pi[k].vx)
          // 既有口径：.vx 的 slot2 镜像 rs1 域（不是 VR 号）；执行侧 .vx 不读 vs1，
          //   rename 对 lvec 的 slot2 恒 ready ⇒ 无假依赖（保留只为一处改动）。
          chke(dec_uop_o[0].src_preg[2][4:0], 5'd10, "slot2 = rs1 域（.vx 不读）");
        else
          chke(dec_uop_o[0].src_preg[2][4:0], 5'd3, "slot2 = vs1");
        chke(dec_uop_o[0].src_preg[1][4:0], (pi[k].op == 6'(OP_VID)) ? 5'd0 : 5'd2,
             "slot1 = vs2");
        if (pi[k].vx)
          chke(dec_uop_o[0].src_preg[0][4:0], 5'd10, "slot0 = GPR rs1 (a0)");
        else
          chke(dec_uop_o[0].src_preg[0][4:0], 5'd0, "非 .vx 无 GPR 源");
      end

      // 8 个归约子码逐条（red_sel 必须等于 funct6[2:0]）
      for (k = 0; k < 8; k++) begin
        IDX++;
        w = {6'(k), 1'b1, 5'd2, 5'd3, 3'b010, 5'd1, 7'h57};
        LINE = $sformatf("FV-09 vred 子码 %0d", k);
        drive_lane0(w, 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
        chke(dec_uop_o[0].exc_valid, 1'b0, "vred 子码合法");
        chke(openpif_types_pkg::uop_vec_op6(dec_uop_o[0].imm), 6'(OP_VRED), "op = OP_VRED");
        chke(dec_uop_o[0].imm[UOP_VEC_RED_SEL_LSB +: 3], {61'd0, 3'(k)}, "red_sel = 子码");
      end

      // 负向：保留/未定义形态必须**仍然非法**（不得放行）
      begin
        automatic logic [31:0] neg [0:15];
        int nn;
        nn = 0;
        neg[nn++] = {6'b010000, 1'b1, 5'd2, 5'd3, 3'b000, 5'd1, 7'h57}; // vadc.vv（不存在）
        neg[nn++] = {6'b010000, 1'b1, 5'd2, 5'd3, 3'b100, 5'd1, 7'h57}; // vadc.vx（不存在）
        neg[nn++] = {6'b010000, 1'b1, 5'd2, 5'd3, 3'b011, 5'd1, 7'h57}; // vadc.vi（不存在）
        neg[nn++] = {6'b010010, 1'b1, 5'd2, 5'd3, 3'b000, 5'd1, 7'h57}; // vsbc.vv（不存在）
        neg[nn++] = {6'b010010, 1'b1, 5'd2, 5'd3, 3'b100, 5'd1, 7'h57}; // vsbc.vx（不存在）
        neg[nn++] = {6'b010010, 1'b0, 5'd2, 5'd3, 3'b011, 5'd1, 7'h57}; // vsbc.vi（不存在）
        neg[nn++] = {6'b010011, 1'b0, 5'd2, 5'd3, 3'b011, 5'd1, 7'h57}; // vmsbc.vi（不存在）
        neg[nn++] = {6'b100010, 1'b1, 5'd2, 5'd3, 3'b011, 5'd1, 7'h57}; // vssubu.vi（不存在）
        neg[nn++] = {6'b100010, 1'b1, 5'd2, 5'd3, 3'b110, 5'd1, 7'h57}; // vssubu.vx? OPMVX 无此码
        neg[nn++] = {6'b001000, 1'b1, 5'd2, 5'd3, 3'b011, 5'd1, 7'h57}; // OPIVI funct6=001000 未定义
        neg[nn++] = {6'b100000, 1'b1, 5'd2, 5'd3, 3'b110, 5'd1, 7'h57}; // vsaddu@OPMVX（无）
        neg[nn++] = {6'b101000, 1'b1, 5'd2, 5'd3, 3'b110, 5'd1, 7'h57}; // OPMVX funct6=101000 未定义
        neg[nn++] = {6'b010100, 1'b1, 5'd2, 5'd3, 3'b000, 5'd1, 7'h57}; // vid.v@OPIVV（无）
        neg[nn++] = {6'b011110, 1'b1, 5'd2, 5'd3, 3'b010, 5'd1, 7'h57}; // vmsgtu.vv（规范无 .vv 形）
        neg[nn++] = {6'b100101, 1'b1, 5'd2, 5'd3, 3'b001, 5'd1, 7'h57}; // vmul@OPFVV（无）
        neg[nn++] = {6'b100011, 1'b1, 5'd2, 5'd3, 3'b011, 5'd1, 7'h57}; // vssub.vi（未实现）
        for (k = 0; k < nn; k++) begin
          IDX++;
          LINE = $sformatf("FV-09 负向 %08h", neg[k]);
          drive_lane0(neg[k], 2'd0, 6'd0, 3'd0, 2'd1, 1'b0, 5'd0);
          chke(dec_uop_o[0].exc_valid, 1'b1, "保留形态仍判非法");
          chke(dec_uop_o[0].exc_cause, 64'(EXC_ILLEGAL), "cause = 2");
          chke(dec_uop_o[0].exc_tval, {7'd0, neg[k]}, "mtval = 原始编码");
          chke(dec_uop_o[0].fu, 64'(FU_NOP), "非法不走执行单元");
        end
      end
      // 归约/掩码族仍在向量空间（dec_vec_space）
      chk(dec_vec_space(32'h5221_80D7) === 1'b1, "vsaddu.vv 在向量空间");
      chk(dec_vec_space(32'h1e21_a0D7) === 1'b1, "vredmax.vs 在向量空间");
    end

    // ---- 汇总 -----------------------------------------------------------
    $display("");
    $display("TB decode: vectors=%0d checks=%0d", nvec, npass + nfail);
    $display("TB decode: PASS %0d, FAIL %0d", npass, nfail);
    $finish;
  end

  initial begin
    #5_000_000;
    $display("TB decode: TIMEOUT");
    $finish;
  end

endmodule
/* verilator lint_on WIDTHEXPAND */
